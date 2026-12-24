#!/usr/bin/env python3
"""Minimal deterministic OpenAI Responses API mock server for rekernel E2E tests.

Modeled on Codex's own mock fixtures (`codex-rs/core/tests/common/responses.rs`
and `scripts/mock_responses_websocket_server.py`) using only the Python 3
standard library so it runs unmodified both on the host and inside the pure-
wasm64 Linux guest.

Supports:
  - GET  /v1/models       (model catalog)
  - POST /v1/responses    (HTTP SSE wire_api = "responses")
  - GET  /v1/responses    (RFC 6455 WebSocket upgrade, wire_api = "responses_websocket")
  - GET  /_health         (readiness probe)
  - GET  /_requests       (recorded request bodies for test assertions)
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import socket
import struct
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def default_usage() -> dict[str, Any]:
    return {
        "input_tokens": 16,
        "input_tokens_details": None,
        "output_tokens": 8,
        "output_tokens_details": None,
        "total_tokens": 24,
    }


def sse_bytes(events: list[dict[str, Any]]) -> bytes:
    chunks = []
    for ev in events:
        chunks.append(f"event: {ev['type']}\ndata: {json.dumps(ev, separators=(',', ':'))}\n\n")
    return "".join(chunks).encode("utf-8")


def has_tool_output(payload: Any) -> bool:
    if not isinstance(payload, dict):
        return False
    items = payload.get("input")
    if not isinstance(items, list):
        return False
    return any(
        isinstance(item, dict) and item.get("type") in ("function_call_output", "custom_tool_call_output")
        for item in items
    )


def build_turn_events(
    payload: Any,
    raw_bytes: bytes,
    turn_index: int,
    *,
    tool_cmd: str,
    expect_marker: str,
    final_prefix: str,
    websocket_mode: bool = False,
) -> list[dict[str, Any]]:
    resp_id = f"resp-{turn_index}"
    if not has_tool_output(payload):
        end_ev: dict[str, Any] = (
            {"type": "response.done", "response": {"usage": default_usage()}}
            if websocket_mode
            else {"type": "response.completed", "response": {"id": resp_id, "usage": default_usage()}}
        )
        return [
            {"type": "response.created", "response": {"id": resp_id}},
            {
                "type": "response.output_item.done",
                "item": {
                    "type": "function_call",
                    "call_id": f"call_{turn_index}",
                    "name": "exec_command",
                    "arguments": json.dumps({"cmd": tool_cmd}, separators=(",", ":")),
                },
            },
            end_ev,
        ]

    verified = expect_marker.encode("utf-8") in raw_bytes
    text = f"{final_prefix} tool_verified={verified}"
    return [
        {"type": "response.created", "response": {"id": resp_id}},
        {
            "type": "response.output_item.done",
            "item": {
                "type": "message",
                "role": "assistant",
                "id": f"msg-{turn_index}",
                "content": [{"type": "output_text", "text": text}],
            },
        },
        {"type": "response.completed", "response": {"id": resp_id, "usage": default_usage()}},
    ]


def ws_recv_text(conn: socket.socket) -> str | None:
    def recv_exact(n: int) -> bytes | None:
        buf = bytearray()
        while len(buf) < n:
            chunk = conn.recv(n - len(buf))
            if not chunk:
                return None
            buf.extend(chunk)
        return bytes(buf)

    while True:
        hdr = recv_exact(2)
        if hdr is None:
            return None
        opcode = hdr[0] & 0x0F
        masked = bool(hdr[1] & 0x80)
        length = hdr[1] & 0x7F
        if length == 126:
            ext = recv_exact(2)
            if ext is None:
                return None
            length = struct.unpack("!H", ext)[0]
        elif length == 127:
            ext = recv_exact(8)
            if ext is None:
                return None
            length = struct.unpack("!Q", ext)[0]
        mask_key = recv_exact(4) if masked else b""
        if masked and mask_key is None:
            return None
        payload = recv_exact(length) if length > 0 else b""
        if payload is None:
            return None
        if masked and mask_key:
            payload = bytes(b ^ mask_key[i % 4] for i, b in enumerate(payload))
        if opcode == 0x8:  # close
            return None
        if opcode == 0x9:  # ping -> pong
            ws_send_frame(conn, 0xA, payload)
            continue
        if opcode in (0x1, 0x2):
            return payload.decode("utf-8", "replace")


def ws_send_frame(conn: socket.socket, opcode: int, payload: bytes) -> None:
    out = bytearray([0x80 | (opcode & 0x0F)])
    n = len(payload)
    if n < 126:
        out.append(n)
    elif n < 65536:
        out.append(126)
        out.extend(struct.pack("!H", n))
    else:
        out.append(127)
        out.extend(struct.pack("!Q", n))
    out.extend(payload)
    conn.sendall(out)


def make_handler(
    *,
    tool_cmd: str,
    expect_marker: str,
    final_prefix: str,
    quiet: bool,
):
    lock = threading.Lock()
    state: dict[str, Any] = {"turns": 0, "requests": []}

    class FakeResponsesHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args: Any) -> None:
            if not quiet:
                sys.stderr.write("[fake-responses] " + (fmt % args) + "\n")
                sys.stderr.flush()

        def _send_json(self, code: int, obj: Any) -> None:
            body = json.dumps(obj).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:
            path_only = self.path.split("?", 1)[0]
            if path_only == "/_health":
                self._send_json(200, {"ok": True, "turns": state["turns"]})
                return
            if path_only == "/_requests":
                with lock:
                    snap = list(state["requests"])
                self._send_json(200, {"turns": state["turns"], "requests": snap})
                return
            if path_only.endswith("/models"):
                self._send_json(
                    200,
                    {
                        "models": [
                            {"slug": "gpt-5.2", "display_name": "GPT-5.2"},
                            {"slug": "gpt-5.3-codex", "display_name": "GPT-5.3 Codex"},
                        ]
                    },
                )
                return
            if path_only.endswith("/responses") and self.headers.get("Upgrade", "").lower() == "websocket":
                key = self.headers.get("Sec-WebSocket-Key", "")
                accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode("ascii")).digest()).decode("ascii")
                resp = (
                    "HTTP/1.1 101 Switching Protocols\r\n"
                    "Upgrade: websocket\r\n"
                    "Connection: Upgrade\r\n"
                    f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
                )
                self.connection.sendall(resp.encode("ascii"))
                self.close_connection = True
                while True:
                    msg = ws_recv_text(self.connection)
                    if msg is None:
                        break
                    raw = msg.encode("utf-8")
                    try:
                        payload = json.loads(msg)
                    except Exception:
                        payload = {}
                    with lock:
                        state["turns"] += 1
                        turn_idx = state["turns"]
                        state["requests"].append({"transport": "ws", "path": self.path, "body": payload})
                    events = build_turn_events(
                        payload,
                        raw,
                        turn_idx,
                        tool_cmd=tool_cmd,
                        expect_marker=expect_marker,
                        final_prefix=final_prefix,
                        websocket_mode=True,
                    )
                    for ev in events:
                        ws_send_frame(self.connection, 0x1, json.dumps(ev, separators=(",", ":")).encode("utf-8"))
                    if has_tool_output(payload):
                        ws_send_frame(self.connection, 0x8, b"")
                        break
                return
            self._send_json(404, {"error": "not found", "path": self.path})

        def do_POST(self) -> None:
            path_only = self.path.split("?", 1)[0]
            if not path_only.endswith("/responses"):
                self._send_json(404, {"error": "not found", "path": self.path})
                return
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b""
            try:
                payload = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception:
                payload = {}
            with lock:
                state["turns"] += 1
                turn_idx = state["turns"]
                state["requests"].append({"transport": "sse", "path": self.path, "body": payload})
            events = build_turn_events(
                payload,
                raw,
                turn_idx,
                tool_cmd=tool_cmd,
                expect_marker=expect_marker,
                final_prefix=final_prefix,
                websocket_mode=False,
            )
            body = sse_bytes(events)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

    return FakeResponsesHandler


def main() -> int:
    parser = argparse.ArgumentParser(description="Fake OpenAI Responses API server (HTTP SSE + WebSocket)")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=18080)
    parser.add_argument("--tool-cmd", default="echo FAKE_TOOL_RAN_$(uname -m)")
    parser.add_argument("--expect-marker", default="FAKE_TOOL_RAN_wasm64")
    parser.add_argument("--final-prefix", default="E2E_CODEX_OK")
    parser.add_argument("--quiet", action="store_true")
    args = parser.parse_args()

    handler = make_handler(
        tool_cmd=args.tool_cmd,
        expect_marker=args.expect_marker,
        final_prefix=args.final_prefix,
        quiet=args.quiet,
    )
    server = ThreadingHTTPServer((args.host, args.port), handler)
    bound_port = server.server_address[1]
    sys.stdout.write(f"READY http://{args.host}:{bound_port}/v1\n")
    sys.stdout.flush()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        return 0
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
