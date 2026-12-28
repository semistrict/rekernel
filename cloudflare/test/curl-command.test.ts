// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { createCurlCommand } from "../src/curl-command.ts";
import type { HostCommandContext } from "../../unkernel/js/core/commands.ts";

function makeReq(args: string[], cwd = "/home/agent/workspace") {
	const out: Uint8Array[] = [];
	const err: Uint8Array[] = [];
	const enc = new TextEncoder();
	const dec = new TextDecoder();
	const req: HostCommandContext = {
		name: "curl",
		args,
		cwd,
		env: {},
		pid: 10,
		uid: 0,
		gid: 0,
		isTTY: { stdin: false, stdout: false, stderr: false },
		cols: 80,
		rows: 24,
		stdin: new ReadableStream<Uint8Array>({ start(c) { c.close(); } }),
		stdout: new WritableStream<Uint8Array | string>({
			write(chunk) {
				out.push(typeof chunk === "string" ? enc.encode(chunk) : chunk.slice());
			},
		}),
		stderr: new WritableStream<Uint8Array | string>({
			write(chunk) {
				err.push(typeof chunk === "string" ? enc.encode(chunk) : chunk.slice());
			},
		}),
		signal: new AbortController().signal,
	};
	return {
		req,
		stdout: () => out.map((b) => dec.decode(b)).join(""),
		stderr: () => err.map((b) => dec.decode(b)).join(""),
	};
}

describe("createCurlCommand", () => {
	it("fetches GET/POST requests with headers, redirects, -w, and -o file output over WritableStream", async () => {
		const calls: Array<{ url: string; method: string; headers: Record<string, string>; body?: Uint8Array; redirect?: string }> = [];
		const written = new Map<string, Uint8Array>();

		const cmd = createCurlCommand({
			fetch: async (input, init) => {
				const h: Record<string, string> = {};
				new Headers(init?.headers).forEach((v, k) => { h[k] = v; });
				calls.push({
					url: String(input),
					method: init?.method ?? "GET",
					headers: h,
					body: init?.body instanceof Uint8Array ? init.body.slice() : undefined,
					redirect: init?.redirect,
				});
				if (String(input).includes("/fail")) {
					return new Response("not found", { status: 404, statusText: "Not Found" });
				}
				return new Response("hello world", {
					status: 200,
					statusText: "OK",
					headers: { "content-type": "text/plain" },
				});
			},
			writeFile: async (path, data) => {
				written.set(path, data.slice());
			},
		});

		const r1 = makeReq(["-fsSL", "-H", "X-Test: 1", "https://example.com/ok"]);
		assert.equal(await cmd(r1.req), 0);
		assert.equal(r1.stdout(), "hello world");
		assert.equal(calls[0]?.method, "GET");
		assert.equal(calls[0]?.headers["x-test"], "1");
		assert.equal(calls[0]?.redirect, "follow");

		const r2 = makeReq(["-s", "-X", "POST", "-d", "a=1", "-o", "out.txt", "-w", "%{http_code}", "https://example.com/post"]);
		assert.equal(await cmd(r2.req), 0);
		assert.equal(r2.stdout(), "200");
		assert.equal(new TextDecoder().decode(written.get("/home/agent/workspace/out.txt")), "hello world");
		assert.equal(calls[1]?.method, "POST");
		assert.equal(new TextDecoder().decode(calls[1]?.body), "a=1");

		const r3 = makeReq(["-fsS", "https://example.com/fail"]);
		assert.equal(await cmd(r3.req), 22);
		assert.match(r3.stderr(), /404/);
	});

	it("preserves raw binary bytes for --data-binary @file without UTF-8 corruption", async () => {
		const rawBinary = new Uint8Array([0x00, 0xff, 0xfe, 0x80, 0x81, 0xde, 0xad, 0xbe, 0xef]);
		let receivedBody: Uint8Array | null = null;

		const cmd = createCurlCommand({
			readFile: async (path) => (path === "/home/agent/workspace/blob.bin" ? rawBinary : null),
			fetch: async (_input, init) => {
				receivedBody = init?.body instanceof Uint8Array ? init.body.slice() : null;
				return new Response("ok", { status: 200 });
			},
		});

		const r = makeReq(["--data-binary", "@blob.bin", "https://example.com/upload"]);
		assert.equal(await cmd(r.req), 0, r.stderr());
		assert.deepEqual(receivedBody, rawBinary);
	});

	it("enforces maxResponseBytes and applies --max-time across slow body streaming", async () => {
		const cmdSizeCap = createCurlCommand({
			maxResponseBytes: 10,
			fetch: async () =>
				new Response(
					new ReadableStream({
						start(c) {
							c.enqueue(new Uint8Array(6).fill(0x61));
							c.enqueue(new Uint8Array(6).fill(0x62));
							c.close();
						},
					}),
					{ status: 200 },
				),
		});
		const rCap = makeReq(["-sS", "https://example.com/big"]);
		assert.equal(await cmdSizeCap(rCap.req), 63);
		assert.match(rCap.stderr(), /Maximum file size exceeded/);

		const cmdTimeout = createCurlCommand({
			fetch: async () =>
				new Response(
					new ReadableStream({
						start(c) {
							c.enqueue(new TextEncoder().encode("first-chunk"));
							// Never close — simulates stalled body after headers
						},
					}),
					{ status: 200 },
				),
		});
		const rTime = makeReq(["-sS", "--max-time", "0.05", "https://example.com/slow"]);
		assert.equal(await cmdTimeout(rTime.req), 28);
		assert.match(rTime.stderr(), /timed out/i);
	});

	it("rejects unknown long and short options with exit code 2", async () => {
		const cmd = createCurlCommand({
			fetch: async () => new Response("should not fetch", { status: 200 }),
		});

		const rLong = makeReq(["--retry", "3", "https://example.com"]);
		assert.equal(await cmd(rLong.req), 2);
		assert.match(rLong.stderr(), /option --retry: is unknown/);

		const rShort = makeReq(["-sZ", "https://example.com"]);
		assert.equal(await cmd(rShort.req), 2);
		assert.match(rShort.stderr(), /option -Z: is unknown/);
	});
});
