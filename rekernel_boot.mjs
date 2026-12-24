import { createKernel, loadTailscale, serveJsPrograms, serveWasiPrograms, opfsAvailable, dataDiskInfo, encodeKwsparse, browserDirFs, pickHostDirectory, hostDirectoryPickerAvailable } from "./web.mjs?v=12";

const BASE_PREFIX = "/rekernel";
const MAIN_ENTRY = "./assets/index-CpcPuO6o.js";

const progressPanel = document.getElementById("boot-shell-progress");
const progressTitle = document.getElementById("boot-shell-progress-title");
const progressDone = document.getElementById("boot-shell-progress-done");
const progressStep = document.getElementById("boot-shell-progress-step");
const progressCount = document.getElementById("boot-shell-progress-count");

function setProgress(title, detail, pct) {
  if (progressPanel && progressPanel.isConnected) {
    progressPanel.hidden = false;
    if (progressTitle) progressTitle.textContent = title;
    if (progressCount) progressCount.textContent = detail || "";
    if (progressDone && typeof pct === "number") progressDone.style.width = pct + "%";
    if (progressStep && typeof pct === "number") progressStep.style.width = Math.min(100, pct + 12) + "%";
  }
  console.log("[rekernel-t3]", title, detail || "");
}

function stripBase(pathname) {
  if (!BASE_PREFIX) return pathname;
  if (pathname === BASE_PREFIX) return "/";
  if (pathname.startsWith(BASE_PREFIX + "/")) return pathname.slice(BASE_PREFIX.length);
  return pathname;
}

const enc = new TextEncoder();
const dec = new TextDecoder();

// Full RFC 6455 client WebSocket over vm.connect(3773)
function createGuestWebSocketClass(vm, getCookie) {
  const NativeWebSocket = window.WebSocket;
  const GUEST_ORIGIN = "http://127.0.0.1:3773";

  return class GuestWebSocket extends EventTarget {
    static CONNECTING = 0;
    static OPEN = 1;
    static CLOSING = 2;
    static CLOSED = 3;
    CONNECTING = 0;
    OPEN = 1;
    CLOSING = 2;
    CLOSED = 3;

    readyState = 0;
    url = "";
    protocol = "";
    extensions = "";
    bufferedAmount = 0;
    binaryType = "blob";
    onopen = null;
    onmessage = null;
    onerror = null;
    onclose = null;

    #writer = null;
    #reader = null;
    #conn = null;
    #closed = false;

    constructor(url, protocols) {
      super();
      const u = new URL(String(url), location.href);
      const isSameOrigin = (u.host === location.host || u.hostname === "127.0.0.1" || u.hostname === "localhost") && !u.pathname.startsWith("/wisp") && !u.pathname.startsWith("/__wisp");
      if (!isSameOrigin) {
        return new NativeWebSocket(url, protocols);
      }
      this.url = u.href;
      const reqProtocols = protocols ? (Array.isArray(protocols) ? protocols : [protocols]) : [];
      const guestPath = stripBase(u.pathname) + u.search;
      void this.#connect(guestPath, reqProtocols);
    }

    #emit(type, evt) {
      const handler = this["on" + type];
      if (typeof handler === "function") {
        try { handler.call(this, evt); } catch (e) { console.error(e); }
      }
      this.dispatchEvent(evt);
    }

    async #connect(pathAndQuery, reqProtocols) {
      try {
        const conn = await vm.connect(3773);
        this.#conn = conn;
        this.#writer = conn.writable.getWriter();
        this.#reader = conn.readable.getReader();

        const keyBytes = new Uint8Array(16);
        crypto.getRandomValues(keyBytes);
        const wsKey = btoa(String.fromCharCode(...keyBytes));
        const hdrs = [
          "GET " + pathAndQuery + " HTTP/1.1",
          "Host: 127.0.0.1:3773",
          "Upgrade: websocket",
          "Connection: Upgrade",
          "Sec-WebSocket-Key: " + wsKey,
          "Sec-WebSocket-Version: 13",
          "Origin: " + GUEST_ORIGIN,
        ];
        if (reqProtocols.length > 0) hdrs.push("Sec-WebSocket-Protocol: " + reqProtocols.join(", "));
        const cookie = getCookie();
        if (cookie) hdrs.push("Cookie: " + cookie);
        await this.#writer.write(enc.encode(hdrs.join("\r\n") + "\r\n\r\n"));

        let buf = new Uint8Array(0);
        const append = (chunk) => {
          const next = new Uint8Array(buf.length + chunk.length);
          next.set(buf, 0);
          next.set(chunk, buf.length);
          buf = next;
        };
        const findCrlf2 = (b) => {
          for (let i = 0; i + 3 < b.length; i++) {
            if (b[i] === 13 && b[i + 1] === 10 && b[i + 2] === 13 && b[i + 3] === 10) return i;
          }
          return -1;
        };

        let sep = -1;
        while (sep < 0) {
          const r = await this.#reader.read();
          if (r.done) throw new Error("WebSocket closed before handshake");
          append(r.value);
          sep = findCrlf2(buf);
        }
        const headText = dec.decode(buf.subarray(0, sep));
        buf = buf.subarray(sep + 4);
        const statusLine = headText.split("\r\n")[0] || "";
        if (!statusLine.includes(" 101 ")) {
          throw new Error("WebSocket handshake failed: " + statusLine);
        }
        const protoMatch = /sec-websocket-protocol:\s*([^\r\n]+)/i.exec(headText);
        if (protoMatch) this.protocol = protoMatch[1].trim();

        if (this.#closed) return;
        this.readyState = 1;
        this.#emit("open", new Event("open"));

        let fragOp = 0;
        let fragParts = [];
        const consumeFrames = () => {
          while (buf.length >= 2) {
            const b0 = buf[0], b1 = buf[1];
            const fin = (b0 & 0x80) !== 0;
            const opcode = b0 & 0x0f;
            const masked = (b1 & 0x80) !== 0;
            let len = b1 & 0x7f;
            let off = 2;
            if (len === 126) {
              if (buf.length < 4) return;
              len = (buf[2] << 8) | buf[3];
              off = 4;
            } else if (len === 127) {
              if (buf.length < 10) return;
              const dv = new DataView(buf.buffer, buf.byteOffset + 2, 8);
              len = Number(dv.getBigUint64(0, false));
              off = 10;
            }
            const maskLen = masked ? 4 : 0;
            if (buf.length < off + maskLen + len) return;
            let payload = buf.subarray(off + maskLen, off + maskLen + len);
            if (masked) {
              const mask = buf.subarray(off, off + 4);
              const unmasked = new Uint8Array(len);
              for (let i = 0; i < len; i++) unmasked[i] = payload[i] ^ mask[i & 3];
              payload = unmasked;
            } else {
              payload = payload.slice();
            }
            buf = buf.subarray(off + maskLen + len);

            if (opcode === 0x8) {
              let code = 1000, reason = "";
              if (payload.length >= 2) {
                code = (payload[0] << 8) | payload[1];
                reason = dec.decode(payload.subarray(2));
              }
              this.#finishClose(code, reason, true);
              return;
            }
            if (opcode === 0x9) {
              this.#sendFrame(0xA, payload);
              continue;
            }
            if (opcode === 0xA) continue;

            if (opcode !== 0) {
              fragOp = opcode;
              fragParts = [payload];
            } else {
              fragParts.push(payload);
            }
            if (fin) {
              let total = 0;
              for (const p of fragParts) total += p.length;
              const full = fragParts.length === 1 ? fragParts[0] : new Uint8Array(total);
              if (fragParts.length > 1) {
                let at = 0;
                for (const p of fragParts) { full.set(p, at); at += p.length; }
              }
              fragParts = [];
              const data = fragOp === 1
                ? dec.decode(full)
                : (this.binaryType === "arraybuffer" ? full.buffer.slice(full.byteOffset, full.byteOffset + full.byteLength) : new Blob([full]));
              this.#emit("message", new MessageEvent("message", { data, origin: location.origin }));
            }
          }
        };

        consumeFrames();
        while (!this.#closed) {
          const r = await this.#reader.read();
          if (r.done) break;
          append(r.value);
          consumeFrames();
        }
        this.#finishClose(1006, "", false);
      } catch (err) {
        console.error("[rekernel-ws]", err);
        if (!this.#closed) {
          this.#emit("error", new Event("error"));
          this.#finishClose(1006, String(err?.message || err), false);
        }
      }
    }

    #sendFrame(opcode, payload) {
      if (!this.#writer || this.#closed) return;
      const len = payload.length;
      let hdrLen = 2;
      if (len >= 126 && len < 65536) hdrLen = 4;
      else if (len >= 65536) hdrLen = 10;
      const frame = new Uint8Array(hdrLen + 4 + len);
      frame[0] = 0x80 | (opcode & 0x0f);
      if (len < 126) {
        frame[1] = 0x80 | len;
      } else if (len < 65536) {
        frame[1] = 0x80 | 126;
        frame[2] = (len >> 8) & 0xff;
        frame[3] = len & 0xff;
      } else {
        frame[1] = 0x80 | 127;
        const dv = new DataView(frame.buffer, 2, 8);
        dv.setBigUint64(0, BigInt(len), false);
      }
      const mask = frame.subarray(hdrLen, hdrLen + 4);
      crypto.getRandomValues(mask);
      const dst = frame.subarray(hdrLen + 4);
      for (let i = 0; i < len; i++) dst[i] = payload[i] ^ mask[i & 3];
      void this.#writer.write(frame).catch(() => {});
    }

    send(data) {
      if (this.readyState !== 1) throw new DOMException("WebSocket is not open", "InvalidStateError");
      if (typeof data === "string") {
        this.#sendFrame(0x1, enc.encode(data));
      } else if (data instanceof ArrayBuffer) {
        this.#sendFrame(0x2, new Uint8Array(data));
      } else if (ArrayBuffer.isView(data)) {
        this.#sendFrame(0x2, new Uint8Array(data.buffer, data.byteOffset, data.byteLength));
      } else if (data instanceof Blob) {
        void data.arrayBuffer().then((ab) => this.#sendFrame(0x2, new Uint8Array(ab)));
      } else {
        this.#sendFrame(0x1, enc.encode(String(data)));
      }
    }

    close(code = 1000, reason = "") {
      if (this.#closed || this.readyState === 2 || this.readyState === 3) return;
      this.readyState = 2;
      const rBytes = enc.encode(reason);
      const payload = new Uint8Array(2 + rBytes.length);
      payload[0] = (code >> 8) & 0xff;
      payload[1] = code & 0xff;
      payload.set(rBytes, 2);
      this.#sendFrame(0x8, payload);
      this.#finishClose(code, reason, true);
    }

    #finishClose(code, reason, wasClean) {
      if (this.#closed) return;
      this.#closed = true;
      this.readyState = 3;
      this.#writer?.close().catch(() => {});
      this.#reader?.cancel().catch(() => {});
      this.#emit("close", new CloseEvent("close", { code, reason, wasClean }));
    }
  };
}

// Raw HTTP/1.1 request helper over vm.connect(3773) preserving Set-Cookie
async function guestHttpFetch(vm, pathAndQuery, init, cookieJar) {
  const method = (init?.method || "GET").toUpperCase();
  const hdrs = new Headers(init?.headers || {});
  hdrs.set("host", "127.0.0.1:3773");
  hdrs.set("origin", "http://127.0.0.1:3773");
  const cookieStr = [...cookieJar.entries()].map(([k, v]) => k + "=" + v).join("; ");
  if (cookieStr && !hdrs.has("cookie")) hdrs.set("cookie", cookieStr);

  let bodyBytes = new Uint8Array(0);
  if (init?.body != null) {
    if (typeof init.body === "string") bodyBytes = enc.encode(init.body);
    else if (init.body instanceof Uint8Array) bodyBytes = init.body;
    else if (init.body instanceof ArrayBuffer) bodyBytes = new Uint8Array(init.body);
    else if (init.body instanceof Blob) bodyBytes = new Uint8Array(await init.body.arrayBuffer());
    else if (init.body instanceof URLSearchParams) bodyBytes = enc.encode(init.body.toString());
    else bodyBytes = enc.encode(String(init.body));
  }
  if (bodyBytes.length > 0 || method === "POST" || method === "PUT" || method === "PATCH") {
    hdrs.set("content-length", String(bodyBytes.length));
  }
  hdrs.set("connection", "close");

  let reqHead = method + " " + pathAndQuery + " HTTP/1.1\r\n";
  for (const [k, v] of hdrs.entries()) reqHead += k + ": " + v + "\r\n";
  reqHead += "\r\n";

  const conn = await vm.connect(3773);
  const w = conn.writable.getWriter();
  const rd = conn.readable.getReader();
  const headBytes = enc.encode(reqHead);
  const fullReq = new Uint8Array(headBytes.length + bodyBytes.length);
  fullReq.set(headBytes, 0);
  fullReq.set(bodyBytes, headBytes.length);
  await w.write(fullReq);

  const chunks = [];
  let totalLen = 0;
  for (;;) {
    const r = await rd.read();
    if (r.done) break;
    chunks.push(r.value);
    totalLen += r.value.length;
  }
  w.close().catch(() => {});

  const raw = new Uint8Array(totalLen);
  let at = 0;
  for (const c of chunks) { raw.set(c, at); at += c.length; }

  let sep = -1;
  for (let i = 0; i + 3 < raw.length; i++) {
    if (raw[i] === 13 && raw[i + 1] === 10 && raw[i + 2] === 13 && raw[i + 3] === 10) { sep = i; break; }
  }
  if (sep < 0) throw new Error("Malformed HTTP response from guest server");

  const headLines = dec.decode(raw.subarray(0, sep)).split("\r\n");
  const statusLine = headLines.shift() || "HTTP/1.1 500 Error";
  const sm = /^HTTP\/\d\.\d\s+(\d+)\s*(.*)$/.exec(statusLine);
  const status = sm ? Number(sm[1]) : 500;
  const statusText = sm ? sm[2] : "";
  const resHeaders = new Headers();
  let isChunked = false;

  for (const line of headLines) {
    const idx = line.indexOf(":");
    if (idx <= 0) continue;
    const k = line.slice(0, idx).trim();
    const v = line.slice(idx + 1).trim();
    const lk = k.toLowerCase();
    if (lk === "set-cookie") {
      const pair = v.split(";")[0];
      const eq = pair.indexOf("=");
      if (eq > 0) cookieJar.set(pair.slice(0, eq).trim(), pair.slice(eq + 1).trim());
    } else {
      if (lk === "transfer-encoding" && v.toLowerCase().includes("chunked")) isChunked = true;
      resHeaders.append(k, v);
    }
  }

  let resBody = raw.subarray(sep + 4);
  if (isChunked) {
    const outParts = [];
    let p = 0;
    while (p < resBody.length) {
      let crlf = -1;
      for (let j = p; j + 1 < resBody.length; j++) {
        if (resBody[j] === 13 && resBody[j + 1] === 10) { crlf = j; break; }
      }
      if (crlf < 0) break;
      const sz = parseInt(dec.decode(resBody.subarray(p, crlf)).split(";")[0].trim(), 16);
      if (!sz) break;
      outParts.push(resBody.subarray(crlf + 2, crlf + 2 + sz));
      p = crlf + 2 + sz + 2;
    }
    let sum = 0;
    for (const x of outParts) sum += x.length;
    const merged = new Uint8Array(sum);
    let o = 0;
    for (const x of outParts) { merged.set(x, o); o += x.length; }
    resBody = merged;
  }

  const nullBody = status === 204 || status === 205 || status === 304;
  return new Response(nullBody ? null : resBody, { status, statusText, headers: resHeaders });
}

async function ensureCrossOriginIsolated() {
  if (window.crossOriginIsolated) {
    try { sessionStorage.removeItem("rekernel_coi_reloaded"); } catch {}
    return true;
  }
  if (!("serviceWorker" in navigator)) {
    throw new Error("Cross-Origin Isolation (SharedArrayBuffer) is required and Service Workers are unavailable in this browser.");
  }
  const attempts = Number(sessionStorage.getItem("rekernel_coi_reloaded") || "0");
  if (attempts >= 2) {
    throw new Error("Could not enable Cross-Origin Isolation via Service Worker. Try a hard reload.");
  }
  setProgress("Enabling WebAssembly threads", "Activating COOP/COEP Service Worker...", 10);
  const reg = await navigator.serviceWorker.register("./coi-serviceworker.js", { scope: "./" });
  await navigator.serviceWorker.ready;
  if (!navigator.serviceWorker.controller) {
    await new Promise((resolve) => {
      const done = () => resolve();
      navigator.serviceWorker.addEventListener("controllerchange", done, { once: true });
      setTimeout(done, 2000);
    });
  }
  if (reg.active || navigator.serviceWorker.controller) {
    sessionStorage.setItem("rekernel_coi_reloaded", String(attempts + 1));
    location.reload();
    return false;
  }
  return false;
}

async function fetchWithProgress(origFetch, url, label, pctStart, pctEnd) {
  const res = await origFetch(url);
  if (!res.ok) throw new Error(`Failed to fetch ${url}: HTTP ${res.status}`);
  const total = Number(res.headers.get("content-length") || "0");
  if (!res.body || !total) {
    return new Uint8Array(await res.arrayBuffer());
  }
  const reader = res.body.getReader();
  const out = new Uint8Array(total);
  let loaded = 0;
  let lastReport = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    out.set(value, loaded);
    loaded += value.length;
    const now = performance.now();
    if (now - lastReport > 120 || loaded === total) {
      lastReport = now;
      const mb = (loaded / 1048576).toFixed(1);
      const totMb = (total / 1048576).toFixed(1);
      const pct = Math.round(pctStart + (pctEnd - pctStart) * (loaded / total));
      setProgress(label, `${mb} / ${totMb} MiB`, pct);
    }
  }
  return loaded === total ? out : out.subarray(0, loaded);
}

(async () => {
  try {
    // Pure-wasm64 only: do not support browsers without WebAssembly memory64 + SharedArrayBuffer
    const isolated = await ensureCrossOriginIsolated();
    if (!isolated) return;

    try {
      new WebAssembly.Memory({ initial: 1n, maximum: 2n, shared: true, address: "i64" });
    } catch {
      throw new Error("This app requires a WebAssembly memory64 (Wasm64) browser (Chrome 133+ or Firefox 134+).");
    }

    const hasOpfs = await opfsAvailable();
    if (!hasOpfs) {
      throw new Error("Origin Private File System (OPFS) is required for persistent storage.");
    }

    // Single-tab OPFS ownership guard: OPFS SyncAccessHandles are exclusive per origin.
    // If another tab already owns the VM, tell the user clearly and offer one-click takeover
    // (or resume automatically if the other tab closes).
    let activeVm = null;
    let tabYielded = false;
    const showMovedOverlay = () => {
      let el = document.getElementById("rekernel-tab-moved");
      if (el) return;
      el = document.createElement("div");
      el.id = "rekernel-tab-moved";
      el.style.cssText = "position:fixed;inset:0;z-index:999999;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:12px;background:#0a0a0c;color:#e4e4e7;font-family:system-ui,-apple-system,sans-serif;text-align:center;padding:24px;";
      el.innerHTML = `<div style="font-size:18px;font-weight:600">Moved to another tab</div>
        <div style="font-size:13px;color:#a1a1aa;max-width:420px;line-height:1.5">Dockyard 7 was taken over in another tab so your OPFS disk stays safe.</div>
        <button id="rekernel-tab-reload" style="margin-top:8px;padding:8px 16px;border-radius:8px;border:1px solid #3f3f46;background:#18181b;color:#f4f4f5;font-size:13px;font-weight:500;cursor:pointer">Take back in this tab</button>`;
      document.body.appendChild(el);
      el.querySelector("#rekernel-tab-reload")?.addEventListener("click", () => location.reload());
    };

    if (typeof navigator !== "undefined" && navigator.locks && typeof BroadcastChannel === "function") {
      const LOCK_NAME = "rekernel-opfs-owner-v1";
      const tabId = (typeof crypto !== "undefined" && crypto.randomUUID) ? crypto.randomUUID() : String(Math.random());
      const bc = new BroadcastChannel(LOCK_NAME);
      let releaseLock = null;
      const holdLock = (onReady) => {
        navigator.locks.request(LOCK_NAME, () => new Promise((resolve) => {
          releaseLock = resolve;
          onReady();
        }));
      };
      const yieldToOtherTab = async () => {
        if (tabYielded) return;
        tabYielded = true;
        try {
          if (activeVm && typeof activeVm.stop === "function") {
            await activeVm.stop({ code: 0, reason: "taken over by another tab" }).catch(() => {});
          }
        } finally {
          releaseLock?.();
          releaseLock = null;
          bc.close();
          showMovedOverlay();
        }
      };

      const gotImmediate = await new Promise((resolve) => {
        navigator.locks.request(LOCK_NAME, { ifAvailable: true }, (lock) => {
          if (!lock) {
            resolve(false);
            return;
          }
          return new Promise((rel) => {
            releaseLock = rel;
            resolve(true);
          });
        });
      });

      if (!gotImmediate) {
        setProgress(
          "Already open in another tab",
          "Browser disk storage (OPFS) allows one active tab at a time. Close the other tab or take over here.",
          10,
        );
        let btn = null;
        if (progressPanel && progressPanel.isConnected) {
          btn = document.createElement("button");
          btn.type = "button";
          btn.textContent = "Take over in this tab";
          btn.style.cssText = "margin-top:12px;padding:8px 16px;border-radius:8px;border:1px solid #3f3f46;background:#27272a;color:#f4f4f5;font-size:13px;font-weight:500;cursor:pointer";
          btn.addEventListener("click", () => {
            btn.disabled = true;
            btn.textContent = "Releasing disk from other tab…";
            bc.postMessage({ type: "takeover", from: tabId });
          });
          progressPanel.appendChild(btn);
        }
        await new Promise((resolve) => holdLock(resolve));
        if (btn && btn.isConnected) btn.remove();
      }

      bc.onmessage = (ev) => {
        if (ev?.data?.type === "takeover" && ev.data.from !== tabId) {
          void yieldToOtherTab();
        }
      };
      window.addEventListener("pagehide", () => {
        if (activeVm && typeof activeVm.stop === "function") {
          void activeVm.stop({ code: 0, reason: "pagehide" }).catch(() => {});
        }
        releaseLock?.();
        releaseLock = null;
        bc.close();
      });
    }

    const origFetch = window.fetch.bind(window);
    const DATA_DISK_NAME = "t3code-w64-data";
    const TOOLS_DISK_NAME = "rekernel-tools-w64";
    const DATA_DISK_VER = "v3-32g";
    const TOOLS_DISK_VER = "v23";

    setProgress("Checking OPFS storage", "Inspecting cached pure-wasm64 disks...", 16);
    const [dataInfo, toolsInfo] = await Promise.all([
      dataDiskInfo({ backend: "opfs", name: DATA_DISK_NAME, version: DATA_DISK_VER }),
      dataDiskInfo({ backend: "opfs", name: TOOLS_DISK_NAME, version: TOOLS_DISK_VER }),
    ]);

    const dataTemplate = (dataInfo.exists && dataInfo.complete && dataInfo.size)
      ? encodeKwsparse({ size: dataInfo.size, blockSize: 4096, blocks: [] })
      : new Uint8Array(await (await origFetch("https://d7mini.semistrict.com/images/data-template-32g.kwsparse.gz")).arrayBuffer());

    let toolsTemplate;
    if (toolsInfo.exists && toolsInfo.complete && toolsInfo.size) {
      setProgress("Pure-wasm64 tools ready", "Loaded from OPFS cache (0 B downloaded)", 48);
      toolsTemplate = encodeKwsparse({ size: toolsInfo.size, blockSize: 4096, blocks: [] });
    } else {
      toolsTemplate = await fetchWithProgress(
        origFetch,
        `https://d7mini.semistrict.com/images/tools-wasm64.kwsparse.gz?v=${TOOLS_DISK_VER}`,
        "Downloading pure-wasm64 toolchain (Codex, Python 3.14, Git, GNU tools)",
        18,
        52,
      );
    }

    setProgress("Booting pure-wasm64 Linux 7.4", "Zero ARM emulator · Memory64 SMP + 32 GiB OPFS + Wisp...", 58);
    const tBoot0 = performance.now();
    const disks = [
      { kind: "data", backend: "opfs", name: DATA_DISK_NAME, version: DATA_DISK_VER, template: dataTemplate },
      { kind: "http", url: "https://d7mini.semistrict.com/images/t3-server.img?v=linux74-2", readOnly: true, ignoreValidator: true },
      { kind: "data", backend: "opfs", name: TOOLS_DISK_NAME, version: TOOLS_DISK_VER, template: toolsTemplate },
    ];

    const TS_KEY = "rekernel_tailscale_v1";
    function readTailscaleCfg() {
      try {
        const raw = localStorage.getItem(TS_KEY);
        const parsed = raw ? JSON.parse(raw) : {};
        return parsed && typeof parsed === "object" ? parsed : {};
      } catch {
        return {};
      }
    }
    function writeTailscaleCfg(cfg) {
      try {
        localStorage.setItem(TS_KEY, JSON.stringify(cfg));
      } catch {}
    }

    const params = new URLSearchParams(location.search);
    const tsCfg = readTailscaleCfg();
    if (params.get("tailscale") === "1") tsCfg.enabled = true;
    else if (params.get("tailscale") === "0") tsCfg.enabled = false;
    if (params.get("ts-only") === "1") tsCfg.only = true;
    else if (params.get("ts-only") === "0") tsCfg.only = false;
    if (params.get("ts-exit")) tsCfg.exitNode = params.get("ts-exit");

    const tsEnabled = Boolean(tsCfg.enabled);
    const tsOnly = tsEnabled && Boolean(tsCfg.only);

    const defaultWisp = "wss://d7mini.semistrict.com/wisp/";
    const wispParam = params.get("wisp");
    const wispUrl = (wispParam === "0" || wispParam === "off" || tsOnly) ? null : (wispParam || defaultWisp);
    const kernelOpts = {
      kernel: new URL("https://d7mini.semistrict.com/images/rekernel-browser-wasm64.wasm?v=linux74-2"),
      worker: true,
      cpus: Math.min(4, Math.max(1, (typeof navigator !== "undefined" && navigator.hardwareConcurrency) || 2)),
      disks,
    };

    const tsUiState = {
      enabled: tsEnabled,
      only: tsOnly,
      authUrl: "",
      status: null,
      error: "",
      listeners: new Set(),
    };
    const notifyTsUi = () => { for (const fn of tsUiState.listeners) { try { fn(); } catch {} } };

    let tailscaleSpec = null;
    if (tsEnabled) {
      try {
        setProgress("Loading Tailscale client", "Pure-JS WireGuard + DERP over WebSocket...", 54);
        await loadTailscale();
        const savedState = tsCfg.state && typeof tsCfg.state === "object" ? tsCfg.state : undefined;
        const alreadyAuth = Boolean(savedState?.authorized);
        tailscaleSpec = {
          hostname: tsCfg.hostname || "d7mini",
          acceptRoutes: true,
          ...(savedState ? { state: savedState } : {}),
          ...(!alreadyAuth && tsCfg.authKey ? { authKey: tsCfg.authKey } : {}),
          ...(tsCfg.exitNode ? { exitNode: tsCfg.exitNode } : {}),
          ...(tsCfg.controlURL ? { controlURL: tsCfg.controlURL } : {}),
          ...(tsCfg.controlPublicKey ? { controlPublicKey: tsCfg.controlPublicKey } : {}),
        };
        kernelOpts.onTailscale = (ev) => {
          if (ev.type === "state") {
            const cur = readTailscaleCfg();
            cur.enabled = true;
            cur.state = ev.state;
            if (ev.state?.authorized && cur.authKey) delete cur.authKey;
            writeTailscaleCfg(cur);
            notifyTsUi();
          } else if (ev.type === "authurl") {
            tsUiState.authUrl = ev.url || "";
            console.log("[rekernel-ts] Login URL:", tsUiState.authUrl);
            notifyTsUi();
          } else if (ev.type === "status") {
            tsUiState.status = ev.status;
            if (ev.status?.state === "running") tsUiState.authUrl = "";
            if (ev.status?.error) tsUiState.error = ev.status.error;
            notifyTsUi();
          }
        };
      } catch (e) {
        tsUiState.error = String(e?.message || e);
        console.warn("[rekernel-ts] Failed to load Tailscale chunk:", e);
      }
    }

    if (wispUrl || tailscaleSpec) {
      kernelOpts.net = {
        kind: "net",
        backend: wispUrl ? { kind: "wisp", servers: wispUrl } : { kind: "none" },
        ...(tailscaleSpec ? { tailscale: tailscaleSpec } : {}),
      };
    }

    let diskInUseError = "";
    kernelOpts.log = (msg) => {
      if (typeof msg === "string" && msg.includes("DiskInUseError")) {
        diskInUseError = msg;
      }
      console.error(msg);
    };

    const vm = await createKernel(kernelOpts);
    activeVm = vm;
    if (tabYielded) {
      await vm.stop?.({ code: 0, reason: "taken over during boot" }).catch(() => {});
      return;
    }
    if (diskInUseError) {
      await vm.stop?.({ code: 1, reason: "OPFS disk in use" }).catch(() => {});
      throw new Error("Already open in another tab (OPFS disk lock held). Close the other tab on this site and reload.");
    }
    const bootMs = Math.round(performance.now() - tBoot0);
    console.log("[rekernel-t3] Pure-wasm64 Linux 7.4 booted in", bootMs, "ms (ZERO kwemu, OPFS=true, tailscale=" + tsEnabled + ", wisp=" + Boolean(wispUrl) + ")");

    // Dynamically switch kwjs HTTPS + native children (codex) to direct rustls TLS 1.3
    // whenever Tailscale Exit Node or Tailscale-only is active.
    let lastDirectTls = null;
    const syncDirectTlsFlag = () => {
      const st = vm.tailscale?.status?.() ?? tsUiState.status;
      const wantDirect = Boolean(tsOnly || st?.exitNode);
      if (wantDirect === lastDirectTls) return Promise.resolve();
      lastDirectTls = wantDirect;
      const cmd = wantDirect
        ? "mkdir -p /run/rekernel && touch /run/rekernel/direct_tls"
        : "rm -f /run/rekernel/direct_tls";
      return vm.exec("/bin/sh", ["-c", cmd]).catch(() => {});
    };
    tsUiState.listeners.add(() => { void syncDirectTlsFlag(); });
    // Ensure /run/rekernel/direct_tls is created BEFORE serveJsPrograms starts T3 Code
    // whenever Tailscale-only mode is enabled, so the initial Codex probe uses direct TLS.
    if (tsOnly) {
      await Promise.race([syncDirectTlsFlag(), new Promise((r) => setTimeout(r, 3000))]);
    } else {
      void syncDirectTlsFlag();
    }

    let consoleOut = "";
    let token = "";
    const tokenRe = /(?:Token:\s*|#token=)([A-Z0-9]+)/;
    vm.onOutput((b) => {
      const s = typeof b === "string" ? b : dec.decode(b);
      consoleOut += s;
      if (!token) {
        const clean = consoleOut.replace(/\x1b\[[0-9;]*m/g, "");
        const m = tokenRe.exec(clean);
        if (m) token = m[1];
      }
      if (s.includes("ERROR") || s.includes("WARN") || s.includes("[init]")) {
        console.log("[guest]", s.trimEnd());
      }
    });

    const jsSrv = serveJsPrograms(vm.vsock, { log: (m) => console.log("[kwjs]", m) });
    const wasiSrv = serveWasiPrograms(vm.vsock, { log: (m) => console.log("[kwwasi]", m) });

    // --- Host directory mounting over 9P2000.L (AF_VSOCK port 564) ---
    const HOST_BASE_KEY = "rekernel_host_mount_base";
    const HOST_PATH_MAP_KEY = "rekernel_host_mount_paths";
    const HOST_MOUNTS_DB = "rekernel_host_mounts_v1";
    const HOST_MOUNTS_STORE = "mounts";
    const mountedHostDirs = new Map();
    const pendingHostDirs = new Map();
    const mountListeners = new Set();
    const notifyMounts = () => { for (const fn of mountListeners) { try { fn(); } catch {} } };

    function openHostMountsDb() {
      if (typeof indexedDB === "undefined") return Promise.resolve(null);
      return new Promise((resolve) => {
        try {
          const req = indexedDB.open(HOST_MOUNTS_DB, 1);
          req.onupgradeneeded = () => {
            const db = req.result;
            if (!db.objectStoreNames.contains(HOST_MOUNTS_STORE)) {
              db.createObjectStore(HOST_MOUNTS_STORE, { keyPath: "path" });
            }
          };
          req.onsuccess = () => resolve(req.result);
          req.onerror = () => resolve(null);
        } catch {
          resolve(null);
        }
      });
    }

    async function idbLoadHostMounts() {
      const db = await openHostMountsDb();
      if (!db) return [];
      return new Promise((resolve) => {
        try {
          const tx = db.transaction(HOST_MOUNTS_STORE, "readonly");
          const req = tx.objectStore(HOST_MOUNTS_STORE).getAll();
          req.onsuccess = () => resolve(Array.isArray(req.result) ? req.result : []);
          req.onerror = () => resolve([]);
          tx.oncomplete = () => { try { db.close(); } catch {} };
          tx.onerror = () => { try { db.close(); } catch {} };
        } catch {
          try { db.close(); } catch {}
          resolve([]);
        }
      });
    }

    async function idbSaveHostMount(rec) {
      const db = await openHostMountsDb();
      if (!db) return;
      await new Promise((resolve) => {
        try {
          const tx = db.transaction(HOST_MOUNTS_STORE, "readwrite");
          tx.objectStore(HOST_MOUNTS_STORE).put({
            path: rec.path,
            name: rec.name,
            readOnly: !!rec.readOnly,
            handle: rec.handle,
            savedAt: Date.now(),
          });
          tx.oncomplete = () => { try { db.close(); } catch {} resolve(); };
          tx.onerror = () => { try { db.close(); } catch {} resolve(); };
          tx.onabort = () => { try { db.close(); } catch {} resolve(); };
        } catch {
          try { db.close(); } catch {}
          resolve();
        }
      });
    }

    async function idbDeleteHostMount(mountPath) {
      const db = await openHostMountsDb();
      if (!db) return;
      await new Promise((resolve) => {
        try {
          const tx = db.transaction(HOST_MOUNTS_STORE, "readwrite");
          tx.objectStore(HOST_MOUNTS_STORE).delete(mountPath);
          tx.oncomplete = () => { try { db.close(); } catch {} resolve(); };
          tx.onerror = () => { try { db.close(); } catch {} resolve(); };
          tx.onabort = () => { try { db.close(); } catch {} resolve(); };
        } catch {
          try { db.close(); } catch {}
          resolve();
        }
      });
    }

    async function queryHandlePermission(handle, readOnly) {
      if (!handle) return "denied";
      if (typeof handle.queryPermission !== "function") return "granted";
      try {
        return await handle.queryPermission({ mode: readOnly ? "read" : "readwrite" });
      } catch {
        return "prompt";
      }
    }

    async function requestHandlePermission(handle, readOnly) {
      if (!handle) return "denied";
      if (typeof handle.requestPermission !== "function") return "granted";
      try {
        return await handle.requestPermission({ mode: readOnly ? "read" : "readwrite" });
      } catch {
        return "denied";
      }
    }

    function defaultHostBaseDir() {
      try {
        const saved = localStorage.getItem(HOST_BASE_KEY);
        if (saved && saved.startsWith("/")) return saved.replace(/\/+$/, "") || "/";
      } catch {}
      const ua = navigator.userAgent || "";
      return /Mac OS X|Macintosh/i.test(ua) ? "/Users" : "/home";
    }

    function saveHostBaseDir(dir) {
      const clean = normalizeGuestPath(dir);
      try { localStorage.setItem(HOST_BASE_KEY, clean); } catch {}
      return clean;
    }

    function loadRememberedPaths() {
      try {
        const raw = localStorage.getItem(HOST_PATH_MAP_KEY);
        const parsed = raw ? JSON.parse(raw) : {};
        return parsed && typeof parsed === "object" ? parsed : {};
      } catch {
        return {};
      }
    }

    function rememberFolderPath(name, fullPath) {
      if (!name || !fullPath) return;
      try {
        const map = loadRememberedPaths();
        map[name] = fullPath;
        localStorage.setItem(HOST_PATH_MAP_KEY, JSON.stringify(map));
        const parent = fullPath.slice(0, fullPath.lastIndexOf("/")) || "/";
        if (parent !== "/") localStorage.setItem(HOST_BASE_KEY, parent);
      } catch {}
    }

    function normalizeGuestPath(p) {
      let s = String(p || "").trim();
      if (!s) return defaultHostBaseDir();
      if (!s.startsWith("/")) s = "/" + s;
      s = s.replace(/\/+/g, "/");
      if (s.length > 1 && s.endsWith("/")) s = s.slice(0, -1);
      return s;
    }

    function resolveHostMountPath(folderName, explicitOrBase) {
      const safeName = String(folderName || "workspace").replace(/[\/]+/g, "-").trim() || "workspace";
      const remembered = loadRememberedPaths()[safeName];
      let target;
      if (explicitOrBase && String(explicitOrBase).trim()) {
        const norm = normalizeGuestPath(explicitOrBase);
        if (norm.endsWith("/" + safeName)) target = norm;
        else target = norm === "/" ? "/" + safeName : norm + "/" + safeName;
      } else if (remembered && remembered.startsWith("/")) {
        target = normalizeGuestPath(remembered);
      } else {
        const base = defaultHostBaseDir();
        target = base === "/" ? "/" + safeName : base + "/" + safeName;
      }
      let p = target;
      let n = 2;
      while (mountedHostDirs.has(p)) {
        p = `${target}-${n++}`;
      }
      return p;
    }

    async function attachHostMount(mountPath, handle, opts = {}) {
      const readOnly = !!opts.readOnly;
      const name = opts.name || handle.name || mountPath.split("/").pop();
      // Everything here runs as root, and git trusts only its own user's repositories.
      const fs = browserDirFs(handle, { readOnly, uid: 0, gid: 0 });
      const mount = await vm.mount(mountPath, fs, {
        readOnly,
        inodes: "path",
        ...(opts.timeout ? { timeout: opts.timeout } : {}),
      });
      const entry = { path: mountPath, name, readOnly, handle, mount };
      pendingHostDirs.delete(mountPath);
      mountedHostDirs.set(mountPath, entry);
      rememberFolderPath(entry.name, mountPath);
      if (opts.persist !== false) {
        await idbSaveHostMount(entry);
      }
      if (mount.closed && typeof mount.closed.then === "function") {
        mount.closed.then(() => {
          if (mountedHostDirs.get(mountPath) === entry) {
            mountedHostDirs.delete(mountPath);
            notifyMounts();
          }
        });
      }
      notifyMounts();
      console.log(`[rekernel-t3] Mounted host folder "${entry.name}" at ${mountPath} (${readOnly ? "ro" : "rw"})`);
      return { path: mountPath, name: entry.name, readOnly };
    }

    async function mountHostFolder(opts = {}) {
      const readOnly = !!opts.readOnly;
      const handle = opts.handle || await pickHostDirectory({
        mode: readOnly ? "read" : "readwrite",
        startIn: opts.startIn,
      });
      const mountPath = opts.path
        ? normalizeGuestPath(opts.path)
        : resolveHostMountPath(handle.name, opts.baseDir);
      return attachHostMount(mountPath, handle, { readOnly, name: handle.name, persist: opts.persist !== false });
    }

    async function reconnectHostFolder(mountPath) {
      const pending = pendingHostDirs.get(mountPath);
      if (!pending) {
        const existing = mountedHostDirs.get(mountPath);
        if (existing) return { path: existing.path, name: existing.name, readOnly: existing.readOnly };
        throw new Error(`No saved host folder for ${mountPath}`);
      }
      const perm = await requestHandlePermission(pending.handle, pending.readOnly);
      if (perm !== "granted") {
        pending.permState = perm;
        pending.error = "Permission not granted";
        notifyMounts();
        throw new Error(`Permission ${perm} for ${mountPath}`);
      }
      try {
        return await attachHostMount(mountPath, pending.handle, {
          readOnly: pending.readOnly,
          name: pending.name,
          persist: true,
        });
      } catch (e) {
        pending.error = String(e?.message || e);
        notifyMounts();
        throw e;
      }
    }

    async function reconnectAllHostFolders() {
      const targets = [...pendingHostDirs.values()];
      const mounted = [];
      const failed = [];
      for (const item of targets) {
        try {
          mounted.push(await reconnectHostFolder(item.path));
        } catch (e) {
          failed.push({ path: item.path, error: String(e?.message || e) });
        }
      }
      return { mounted, failed };
    }

    async function forgetHostFolder(mountPath) {
      const existed = pendingHostDirs.delete(mountPath);
      await idbDeleteHostMount(mountPath);
      if (existed) notifyMounts();
      return existed;
    }

    async function unmountHostFolder(mountPath) {
      const entry = mountedHostDirs.get(mountPath);
      const hadPending = pendingHostDirs.delete(mountPath);
      await idbDeleteHostMount(mountPath);
      if (!entry) {
        if (hadPending) notifyMounts();
        return hadPending;
      }
      await entry.mount.unmount();
      mountedHostDirs.delete(mountPath);
      notifyMounts();
      return true;
    }

    function listHostMounts() {
      return [...mountedHostDirs.values()].map((e) => ({
        path: e.path,
        name: e.name,
        readOnly: e.readOnly,
        state: e.mount.state,
      }));
    }

    function listPendingHostMounts() {
      return [...pendingHostDirs.values()].map((e) => ({
        path: e.path,
        name: e.name,
        readOnly: e.readOnly,
        permState: e.permState,
        error: e.error || "",
      }));
    }

    async function restoreSavedHostMounts() {
      const saved = await idbLoadHostMounts();
      if (!saved.length) return;
      await Promise.allSettled(saved.map(async (item) => {
        if (!item || !item.path || !item.handle) return;
        const mountPath = normalizeGuestPath(item.path);
        const readOnly = !!item.readOnly;
        const name = item.name || item.handle.name || mountPath.split("/").pop();
        if (mountedHostDirs.has(mountPath)) return;
        const perm = await queryHandlePermission(item.handle, readOnly);
        if (perm === "granted") {
          try {
            await attachHostMount(mountPath, item.handle, {
              readOnly,
              name,
              persist: false,
              timeout: 30000,
            });
            return;
          } catch (e) {
            console.warn(`[rekernel-t3] Auto-mount failed for ${mountPath}:`, e);
            pendingHostDirs.set(mountPath, {
              path: mountPath,
              name,
              readOnly,
              handle: item.handle,
              permState: perm,
              error: String(e?.message || e),
            });
            return;
          }
        }
        pendingHostDirs.set(mountPath, {
          path: mountPath,
          name,
          readOnly,
          handle: item.handle,
          permState: perm,
          error: "",
        });
      }));
      notifyMounts();
      if (pendingHostDirs.size > 0) {
        console.log(`[rekernel-t3] ${pendingHostDirs.size} saved host folder(s) waiting for permission reconnect`);
      }
    }

    const restoreMountsPromise = restoreSavedHostMounts().catch((e) => {
      console.warn("[rekernel-t3] Failed to restore saved host mounts:", e);
    });

    window.__rekernel = {
      vm, jsSrv, bootMs, hasOpfs, arch: "wasm64",
      browserDirFs, pickHostDirectory, hostDirectoryPickerAvailable,
      mountHostFolder, unmountHostFolder, forgetHostFolder,
      reconnectHostFolder, reconnectAllHostFolders,
      listHostMounts, listPendingHostMounts,
      tailscale: {
        get client() { return vm.tailscale; },
        get status() { return vm.tailscale?.status?.() ?? tsUiState.status; },
        get authUrl() { return tsUiState.authUrl; },
        get enabled() { return tsEnabled; },
        get only() { return tsOnly; },
        setExitNode(choice) {
          const clean = choice ? String(choice).trim() : "";
          const cur = readTailscaleCfg();
          if (clean) cur.exitNode = clean;
          else delete cur.exitNode;
          writeTailscaleCfg(cur);
          vm.tailscale?.setExitNode?.(clean || null);
          notifyTsUi();
        },
        enable(opts = {}) {
          const cur = { ...readTailscaleCfg(), ...opts, enabled: true };
          writeTailscaleCfg(cur);
          location.reload();
        },
        async disable({ logout = false } = {}) {
          if (logout) {
            try { await vm.tailscale?.logout?.(); } catch {}
          }
          const cur = readTailscaleCfg();
          cur.enabled = false;
          if (logout) {
            delete cur.state;
            delete cur.authKey;
          }
          writeTailscaleCfg(cur);
          location.reload();
        },
      },
      logs: { get out() { return consoleOut; } },
    };

    setProgress("Starting T3 Code server", "Host-JS Node 22+ · SQLite Wasm · Pure-wasm64 Codex...", 74);
    const tSrv = performance.now();

    const cookieJar = new Map();
    const deadline = Date.now() + 60000;
    let ready = false;
    while (Date.now() < deadline) {
      try {
        const r = await guestHttpFetch(vm, "/api/auth/session", { method: "GET" }, cookieJar);
        if (r.status === 200) { ready = true; break; }
      } catch {}
      await new Promise((r) => setTimeout(r, 100));
    }
    if (!ready) {
      throw new Error("T3 Code server did not become ready within 60s. Console: " + consoleOut.slice(-800));
    }
    const serverReadyMs = Math.round(performance.now() - tSrv);
    window.__rekernel.serverReadyMs = serverReadyMs;
    console.log("[rekernel-t3] T3 Code server ready in", serverReadyMs, "ms");

    setProgress("Authenticating local session", "Connecting UI to pure-wasm64 Linux 7.4...", 88);
    for (let i = 0; i < 60 && !token; i++) await new Promise((r) => setTimeout(r, 50));
    if (token) {
      const authRes = await guestHttpFetch(vm, "/api/auth/browser-session", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ credential: token }),
      }, cookieJar);
      const authBody = await authRes.text();
      window.__rekernel.authDiag = { token, status: authRes.status, body: authBody, cookies: [...cookieJar.keys()] };
    } else {
      window.__rekernel.authDiag = { token: null };
    }

    const trace = [];
    window.__rekernel.trace = trace;
    const pushTrace = (entry) => { trace.push(entry); if (trace.length > 80) trace.shift(); };

    window.fetch = async (input, init) => {
      const urlStr = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
      const u = new URL(urlStr, location.href);
      if (u.origin === location.origin) {
        const stripped = stripBase(u.pathname);
        const isGuestApi = (
          stripped.startsWith("/.well-known/") ||
          stripped.startsWith("/api/") ||
          stripped.startsWith("/oauth/") ||
          stripped.startsWith("/attachments/") ||
          stripped.startsWith("/rpc") ||
          stripped.startsWith("/ws") ||
          stripped.startsWith("/helper/") ||
          stripped === "/health" ||
          stripped === "/mcp"
        );
        if (isGuestApi) {
          let effectiveInit = init;
          if (input instanceof Request) {
            const hdrs = new Headers(input.headers);
            if (init?.headers) new Headers(init.headers).forEach((v, k) => hdrs.set(k, v));
            const body = init?.body !== undefined ? init.body : (input.method !== "GET" && input.method !== "HEAD" ? await input.clone().arrayBuffer() : undefined);
            effectiveInit = { method: init?.method || input.method, headers: hdrs, body };
          }
          const r = await guestHttpFetch(vm, stripped + u.search, effectiveInit, cookieJar);
          pushTrace({ kind: "fetch", method: effectiveInit?.method || "GET", url: stripped + u.search, status: r.status });
          return r;
        }
        // Rewrite any stray root-relative static asset fetch to BASE_PREFIX
        if (BASE_PREFIX && !u.pathname.startsWith(BASE_PREFIX + "/") && (
          u.pathname.startsWith("/assets/") ||
          u.pathname.startsWith("/dockyard/") ||
          u.pathname === "/manifest.webmanifest" ||
          u.pathname === "/favicon.ico"
        )) {
          const rewritten = u.origin + BASE_PREFIX + u.pathname + u.search;
          return origFetch(input instanceof Request ? new Request(rewritten, input) : rewritten, init);
        }
      }
      return origFetch(input, init);
    };

    const BaseGuestWs = createGuestWebSocketClass(
      vm,
      () => [...cookieJar.entries()].map(([k, v]) => k + "=" + v).join("; "),
    );
    window.WebSocket = class TracedGuestWebSocket extends BaseGuestWs {
      constructor(url, protocols) {
        super(url, protocols);
        pushTrace({ kind: "ws-new", url: String(url), protocols });
        this.addEventListener("open", () => pushTrace({ kind: "ws-open", url: String(url) }));
        this.addEventListener("close", (e) => pushTrace({ kind: "ws-close", code: e.code, reason: e.reason }));
      }
    };

    await Promise.race([restoreMountsPromise, new Promise((r) => setTimeout(r, 15000))]);
    setProgress("Launching T3 Code", "Linux 7.4 (" + bootMs + " ms) · Server (" + serverReadyMs + " ms)", 96);
    await import(MAIN_ENTRY);

    // Floating bottom-right toolbar: Tailscale (BYO exit node / tailnet) + Host Folders (9P)
    if (typeof document !== "undefined") {
      const bar = document.createElement("div");
      bar.id = "rekernel-toolbar";
      bar.style.cssText = "position:fixed;right:14px;bottom:14px;z-index:2147483000;display:flex;align-items:flex-end;gap:8px;font-family:ui-sans-serif,-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;font-size:12px;color:#e4e4e7;";

      // --- Tailscale Pill & Popover ---
      const tsWrap = document.createElement("div");
      tsWrap.id = "rekernel-tailscale";
      tsWrap.style.cssText = "position:relative;display:flex;flex-direction:column;align-items:flex-end;";

      const tsPanel = document.createElement("div");
      tsPanel.id = "rekernel-tailscale-panel";
      tsPanel.style.cssText = "display:none;margin-bottom:8px;width:310px;background:#141519;border:1px solid rgba(255,255,255,0.14);border-radius:10px;box-shadow:0 12px 32px rgba(0,0,0,0.45);padding:10px;";

      const tsPill = document.createElement("button");
      tsPill.type = "button";
      tsPill.id = "rekernel-tailscale-pill";
      tsPill.style.cssText = "display:inline-flex;align-items:center;gap:6px;padding:6px 11px;border-radius:999px;border:1px solid rgba(255,255,255,0.15);background:rgba(20,21,25,0.92);backdrop-filter:blur(8px);color:#e4e4e7;cursor:pointer;font-size:12px;font-weight:500;box-shadow:0 4px 16px rgba(0,0,0,0.35);";

      const tsHead = document.createElement("div");
      tsHead.style.cssText = "display:flex;align-items:center;justify-content:space-between;margin-bottom:8px;";
      const tsBadge = document.createElement("span");
      tsBadge.style.cssText = "font-size:11px;color:#a1a1aa;";
      tsHead.innerHTML = `<span style="font-weight:600;color:#f4f4f5;">Tailscale (BYO Network)</span>`;
      tsHead.appendChild(tsBadge);

      const tsInfo = document.createElement("div");
      tsInfo.style.cssText = "font-size:11px;color:#a1a1aa;margin-bottom:8px;line-height:1.45;word-break:break-word;";

      const tsLoginBtn = document.createElement("a");
      tsLoginBtn.target = "_blank";
      tsLoginBtn.rel = "noopener noreferrer";
      tsLoginBtn.textContent = "Sign in to Tailscale →";
      tsLoginBtn.style.cssText = "display:none;text-align:center;text-decoration:none;width:100%;box-sizing:border-box;padding:7px 10px;margin-bottom:8px;border-radius:7px;background:#2563eb;color:#ffffff;font-weight:600;font-size:12px;";

      const tsExitLabel = document.createElement("label");
      tsExitLabel.style.cssText = "display:block;font-size:11px;color:#a1a1aa;margin-bottom:4px;";
      tsExitLabel.textContent = "Exit node (routes all traffic via your device):";

      const tsExitSelect = document.createElement("select");
      tsExitSelect.id = "rekernel-tailscale-exit";
      tsExitSelect.style.cssText = "width:100%;box-sizing:border-box;padding:5px 8px;margin-bottom:8px;border-radius:6px;border:1px solid rgba(255,255,255,0.14);background:#09090b;color:#f4f4f5;font-size:11px;outline:none;";
      tsExitSelect.onchange = () => {
        window.__rekernel.tailscale.setExitNode(tsExitSelect.value);
      };

      const tsOnlyRow = document.createElement("label");
      tsOnlyRow.style.cssText = "display:flex;align-items:center;gap:6px;font-size:11px;color:#d4d4d8;margin-bottom:8px;cursor:pointer;user-select:none;";
      const tsOnlyCheck = document.createElement("input");
      tsOnlyCheck.type = "checkbox";
      tsOnlyCheck.checked = Boolean(readTailscaleCfg().only);
      tsOnlyCheck.onchange = () => {
        const cur = readTailscaleCfg();
        cur.only = tsOnlyCheck.checked;
        writeTailscaleCfg(cur);
        renderTailscale();
      };
      const tsOnlyText = document.createElement("span");
      tsOnlyText.textContent = "Tailscale-only (disable Cloudflare proxy on reload)";
      tsOnlyRow.append(tsOnlyCheck, tsOnlyText);

      const tsAdvDetails = document.createElement("details");
      tsAdvDetails.style.cssText = "margin-bottom:8px;";
      const tsAdvSummary = document.createElement("summary");
      tsAdvSummary.textContent = "Advanced (auth key / Headscale)";
      tsAdvSummary.style.cssText = "font-size:11px;color:#71717a;cursor:pointer;user-select:none;";
      const tsAuthInput = document.createElement("input");
      tsAuthInput.type = "password";
      tsAuthInput.placeholder = "Optional tskey-auth-... (leave blank for browser login)";
      tsAuthInput.value = readTailscaleCfg().authKey || "";
      tsAuthInput.style.cssText = "width:100%;box-sizing:border-box;padding:5px 8px;margin-top:6px;border-radius:6px;border:1px solid rgba(255,255,255,0.14);background:#09090b;color:#f4f4f5;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:11px;outline:none;";
      const tsCtrlInput = document.createElement("input");
      tsCtrlInput.type = "text";
      tsCtrlInput.placeholder = "Optional Headscale URL (e.g. https://hs.example.com)";
      tsCtrlInput.value = readTailscaleCfg().controlURL || "";
      tsCtrlInput.style.cssText = "width:100%;box-sizing:border-box;padding:5px 8px;margin-top:5px;border-radius:6px;border:1px solid rgba(255,255,255,0.14);background:#09090b;color:#f4f4f5;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:11px;outline:none;";
      const tsPubInput = document.createElement("input");
      tsPubInput.type = "text";
      tsPubInput.placeholder = "Optional Headscale public key (mkey:...)";
      tsPubInput.value = readTailscaleCfg().controlPublicKey || "";
      tsPubInput.style.cssText = "width:100%;box-sizing:border-box;padding:5px 8px;margin-top:5px;border-radius:6px;border:1px solid rgba(255,255,255,0.14);background:#09090b;color:#f4f4f5;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:11px;outline:none;";
      tsAdvDetails.append(tsAdvSummary, tsAuthInput, tsCtrlInput, tsPubInput);

      const tsActions = document.createElement("div");
      tsActions.style.cssText = "display:flex;gap:6px;";

      const tsPrimaryBtn = document.createElement("button");
      tsPrimaryBtn.type = "button";
      tsPrimaryBtn.style.cssText = "flex:1;padding:6px 10px;border-radius:7px;border:1px solid rgba(255,255,255,0.16);background:#27272a;color:#f4f4f5;cursor:pointer;font-size:12px;font-weight:500;";

      const tsLogoutBtn = document.createElement("button");
      tsLogoutBtn.type = "button";
      tsLogoutBtn.textContent = "Log out";
      tsLogoutBtn.style.cssText = "display:none;padding:6px 10px;border-radius:7px;border:1px solid rgba(248,113,113,0.35);background:none;color:#fca5a5;cursor:pointer;font-size:12px;";

      tsPrimaryBtn.onclick = () => {
        const cur = readTailscaleCfg();
        const ak = tsAuthInput.value.trim();
        const cu = tsCtrlInput.value.trim();
        const pk = tsPubInput.value.trim();
        if (ak) cur.authKey = ak; else delete cur.authKey;
        if (cu) cur.controlURL = cu; else delete cur.controlURL;
        if (pk) cur.controlPublicKey = pk; else delete cur.controlPublicKey;
        cur.only = tsOnlyCheck.checked;
        if (!tsEnabled) {
          cur.enabled = true;
          writeTailscaleCfg(cur);
          location.reload();
        } else {
          writeTailscaleCfg(cur);
          location.reload();
        }
      };
      tsLogoutBtn.onclick = () => {
        void window.__rekernel.tailscale.disable({ logout: true });
      };
      tsActions.append(tsPrimaryBtn, tsLogoutBtn);
      tsPanel.append(tsHead, tsInfo, tsLoginBtn, tsExitLabel, tsExitSelect, tsOnlyRow, tsAdvDetails, tsActions);

      function renderTailscale() {
        const st = vm.tailscale?.status?.() ?? tsUiState.status;
        const cur = readTailscaleCfg();
        const savedExit = cur.exitNode || "";
        const ip = st?.addresses?.[0] || "";
        const stateStr = !tsEnabled ? "off" : (st?.state || (tsUiState.authUrl ? "needs-login" : "connecting"));
        let dotColor = "#71717a";
        let label = "Tailscale";
        if (tsEnabled) {
          if (tsUiState.authUrl) {
            dotColor = "#f59e0b";
            label = "Tailscale · Sign in";
          } else if (stateStr === "running" && ip) {
            dotColor = st?.exitNode?.usable ? "#22c55e" : (savedExit ? "#f59e0b" : "#38bdf8");
            label = st?.exitNode?.usable ? `Tailscale · Exit: ${st.exitNode.name || savedExit}` : `Tailscale · ${ip}`;
          } else if (tsUiState.error || st?.error) {
            dotColor = "#ef4444";
            label = "Tailscale · Error";
          } else {
            dotColor = "#f59e0b";
            label = "Tailscale · Connecting";
          }
        }
        tsPill.innerHTML = `<span style="width:7px;height:7px;border-radius:999px;background:${dotColor};display:inline-block;"></span><span>${label}</span>`;
        tsBadge.textContent = !tsEnabled ? "off" : (tsOnly ? `${stateStr} · no proxy` : stateStr);

        if (!tsEnabled) {
          tsInfo.textContent = "Connect your Tailscale tailnet and choose an Exit Node to route all Linux + Node/OpenCode TLS traffic through your own network instead of Cloudflare.";
          tsLoginBtn.style.display = "none";
          tsExitLabel.style.display = "none";
          tsExitSelect.style.display = "none";
          tsPrimaryBtn.textContent = "Connect Tailscale & Reload";
          tsLogoutBtn.style.display = "none";
        } else {
          const lines = [];
          if (ip) lines.push(`IP: ${ip}${st?.relay ? ` · DERP ${st.relay}` : ""}`);
          if (st?.exitNode) {
            lines.push(st.exitNode.usable
              ? `Exit node active: ${st.exitNode.name || savedExit} (all traffic encrypted via WireGuard)`
              : `Exit node '${savedExit}' unavailable: ${st.exitNode.reason || "offline"} (internet blocked)`);
          } else if (stateStr === "running") {
            lines.push(tsOnly
              ? "Connected to tailnet (Cloudflare proxy disabled). Pick an Exit Node below for internet access."
              : "Connected to tailnet. Pick an Exit Node below to route all internet traffic through your own device.");
          } else if (tsUiState.authUrl) {
            lines.push("Click below to authorize this browser session on your Tailscale account.");
          } else {
            lines.push("Connecting to Tailscale control plane over WebSocket...");
          }
          if (tsUiState.error || st?.error) lines.push(`Error: ${tsUiState.error || st.error}`);
          tsInfo.textContent = lines.join(" ");

          if (tsUiState.authUrl) {
            tsLoginBtn.href = tsUiState.authUrl;
            tsLoginBtn.style.display = "block";
          } else {
            tsLoginBtn.style.display = "none";
          }

          tsExitLabel.style.display = "block";
          tsExitSelect.style.display = "block";
          const exitNodes = Array.isArray(st?.exitNodes) ? st.exitNodes : [];
          const prevVal = savedExit;
          tsExitSelect.innerHTML = "";
          const noneOpt = document.createElement("option");
          noneOpt.value = "";
          noneOpt.textContent = "None (tailnet peers only)";
          tsExitSelect.appendChild(noneOpt);
          let seenSaved = !prevVal;
          for (const n of exitNodes) {
            const val = n.name || n.dnsName || n.addresses?.[0] || "";
            if (!val) continue;
            if (val === prevVal) seenSaved = true;
            const opt = document.createElement("option");
            opt.value = val;
            opt.textContent = `${val}${n.online === false ? " (offline)" : ""}`;
            tsExitSelect.appendChild(opt);
          }
          if (prevVal && !seenSaved) {
            const opt = document.createElement("option");
            opt.value = prevVal;
            opt.textContent = `${prevVal} (saved)`;
            tsExitSelect.appendChild(opt);
          }
          tsExitSelect.value = prevVal;

          tsPrimaryBtn.textContent = cur.only !== tsOnly ? "Apply & Reload" : "Reconnect";
          tsLogoutBtn.style.display = "inline-block";
        }
      }

      tsPill.onclick = () => {
        const opening = tsPanel.style.display === "none";
        tsPanel.style.display = opening ? "block" : "none";
        if (opening) renderTailscale();
      };
      tsUiState.listeners.add(renderTailscale);
      renderTailscale();
      tsWrap.append(tsPanel, tsPill);
      bar.appendChild(tsWrap);

      // --- Host Folder Mount Pill & Popover (9P2000.L over AF_VSOCK) ---
      if (hostDirectoryPickerAvailable()) {
      const wrap = document.createElement("div");
      wrap.id = "rekernel-host-mounts";
      wrap.style.cssText = "position:relative;display:flex;flex-direction:column;align-items:flex-end;";

      const panel = document.createElement("div");
      panel.style.cssText = "display:none;margin-bottom:8px;width:290px;background:#141519;border:1px solid rgba(255,255,255,0.14);border-radius:10px;box-shadow:0 12px 32px rgba(0,0,0,0.45);padding:10px;";

      const listEl = document.createElement("div");
      listEl.style.cssText = "display:flex;flex-direction:column;gap:6px;margin-bottom:8px;";

      const statusEl = document.createElement("div");
      statusEl.style.cssText = "font-size:11px;color:#a1a1aa;margin-top:6px;word-break:break-word;display:none;";

      const pathLabel = document.createElement("label");
      pathLabel.style.cssText = "display:block;font-size:11px;color:#a1a1aa;margin-bottom:4px;";
      pathLabel.textContent = "Host parent dir (browsers hide full paths):";

      const pathInput = document.createElement("input");
      pathInput.type = "text";
      pathInput.id = "rekernel-mount-base-input";
      pathInput.value = defaultHostBaseDir();
      pathInput.placeholder = "/Users/you/src";
      pathInput.style.cssText = "width:100%;box-sizing:border-box;padding:5px 8px;margin-bottom:8px;border-radius:6px;border:1px solid rgba(255,255,255,0.14);background:#09090b;color:#f4f4f5;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:11px;outline:none;";
      pathInput.onchange = () => {
        pathInput.value = saveHostBaseDir(pathInput.value);
      };

      const addBtn = document.createElement("button");
      addBtn.type = "button";
      addBtn.textContent = "+ Mount local folder";
      addBtn.style.cssText = "width:100%;padding:6px 10px;border-radius:7px;border:1px solid rgba(255,255,255,0.16);background:#27272a;color:#f4f4f5;cursor:pointer;font-size:12px;font-weight:500;";
      addBtn.onclick = async () => {
        statusEl.style.display = "block";
        statusEl.style.color = "#a1a1aa";
        statusEl.textContent = "Choose a folder to mount read-write at its host path...";
        try {
          const baseDir = saveHostBaseDir(pathInput.value);
          pathInput.value = baseDir;
          const res = await mountHostFolder({ baseDir });
          statusEl.style.color = "#4ade80";
          statusEl.textContent = `Mounted ${res.path}`;
        } catch (e) {
          if (e && e.name === "AbortError") {
            statusEl.style.display = "none";
          } else {
            statusEl.style.color = "#f87171";
            statusEl.textContent = String(e?.message || e);
          }
        }
      };

      const headerEl = document.createElement("div");
      headerEl.style.cssText = "display:flex;align-items:center;justify-content:space-between;margin-bottom:8px;";
      headerEl.innerHTML = `<span style="font-weight:600;color:#f4f4f5;">Host Folders (9P)</span><span style="font-size:11px;color:#71717a;">live rw</span>`;

      panel.append(headerEl, listEl, pathLabel, pathInput, addBtn, statusEl);

      const pill = document.createElement("button");
      pill.type = "button";
      pill.id = "rekernel-mount-pill";
      pill.style.cssText = "display:inline-flex;align-items:center;gap:6px;padding:6px 11px;border-radius:999px;border:1px solid rgba(255,255,255,0.15);background:rgba(20,21,25,0.92);backdrop-filter:blur(8px);color:#e4e4e7;cursor:pointer;font-size:12px;font-weight:500;box-shadow:0 4px 16px rgba(0,0,0,0.35);";
      pill.onclick = () => {
        panel.style.display = panel.style.display === "none" ? "block" : "none";
      };

      function renderMounts() {
        const items = listHostMounts();
        const pending = listPendingHostMounts();
        if (pending.length > 0 && items.length > 0) {
          pill.innerHTML = `<span style="width:7px;height:7px;border-radius:999px;background:#f59e0b;display:inline-block;"></span><span>Host Folders (${items.length} · ${pending.length} paused)</span>`;
        } else if (pending.length > 0) {
          pill.innerHTML = `<span style="width:7px;height:7px;border-radius:999px;background:#f59e0b;display:inline-block;"></span><span>Reconnect Folders (${pending.length})</span>`;
        } else if (items.length > 0) {
          pill.innerHTML = `<span style="width:7px;height:7px;border-radius:999px;background:#22c55e;display:inline-block;"></span><span>Host Folders (${items.length})</span>`;
        } else {
          pill.textContent = "Mount Folder";
        }
        listEl.innerHTML = "";
        if (!items.length && !pending.length) {
          const empty = document.createElement("div");
          empty.style.cssText = "font-size:11px;color:#71717a;padding:4px 2px;";
          empty.textContent = "No host folders mounted yet.";
          listEl.appendChild(empty);
          return;
        }
        for (const item of items) {
          const row = document.createElement("div");
          row.style.cssText = "display:flex;align-items:center;justify-content:space-between;gap:6px;padding:5px 7px;border-radius:6px;background:rgba(255,255,255,0.04);border:1px solid rgba(255,255,255,0.08);";
          const pathBtn = document.createElement("button");
          pathBtn.type = "button";
          pathBtn.title = "Copy mount path";
          pathBtn.textContent = item.path;
          pathBtn.style.cssText = "background:none;border:none;color:#93c5fd;cursor:pointer;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:11px;padding:0;text-align:left;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1;";
          pathBtn.onclick = async () => {
            try { await navigator.clipboard?.writeText(item.path); } catch {}
            statusEl.style.display = "block";
            statusEl.style.color = "#93c5fd";
            statusEl.textContent = `Copied ${item.path}`;
          };
          const umBtn = document.createElement("button");
          umBtn.type = "button";
          umBtn.textContent = "Unmount";
          umBtn.style.cssText = "background:none;border:1px solid rgba(248,113,113,0.35);border-radius:5px;color:#fca5a5;cursor:pointer;font-size:11px;padding:2px 6px;";
          umBtn.onclick = async () => {
            try {
              await unmountHostFolder(item.path);
              statusEl.style.display = "block";
              statusEl.style.color = "#a1a1aa";
              statusEl.textContent = `Unmounted ${item.path}`;
            } catch (e) {
              statusEl.style.display = "block";
              statusEl.style.color = "#f87171";
              statusEl.textContent = String(e?.message || e);
            }
          };
          row.append(pathBtn, umBtn);
          listEl.appendChild(row);
        }
        if (pending.length > 0) {
          const hint = document.createElement("div");
          hint.style.cssText = "font-size:11px;color:#fbbf24;padding:4px 2px 2px;line-height:1.35;";
          hint.textContent = "Saved from last session — click Reconnect (choose “Allow on every visit” to auto-mount on reload):";
          listEl.appendChild(hint);

          if (pending.length > 1) {
            const allBtn = document.createElement("button");
            allBtn.type = "button";
            allBtn.textContent = `Reconnect all (${pending.length})`;
            allBtn.style.cssText = "width:100%;padding:5px 8px;border-radius:6px;border:1px solid rgba(251,191,36,0.4);background:rgba(251,191,36,0.12);color:#fde68a;cursor:pointer;font-size:11px;font-weight:600;";
            allBtn.onclick = async () => {
              allBtn.disabled = true;
              statusEl.style.display = "block";
              statusEl.style.color = "#a1a1aa";
              statusEl.textContent = "Requesting folder permission...";
              try {
                const res = await reconnectAllHostFolders();
                if (res.failed.length === 0) {
                  statusEl.style.color = "#4ade80";
                  statusEl.textContent = `Reconnected ${res.mounted.length} folder(s)`;
                } else {
                  statusEl.style.color = "#fbbf24";
                  statusEl.textContent = `Reconnected ${res.mounted.length}, ${res.failed.length} failed`;
                }
              } finally {
                allBtn.disabled = false;
              }
            };
            listEl.appendChild(allBtn);
          }

          for (const item of pending) {
            const row = document.createElement("div");
            row.style.cssText = "display:flex;align-items:center;justify-content:space-between;gap:5px;padding:5px 7px;border-radius:6px;background:rgba(251,191,36,0.06);border:1px solid rgba(251,191,36,0.22);";
            const pathSpan = document.createElement("span");
            pathSpan.title = item.error ? `${item.path} (${item.error})` : item.path;
            pathSpan.textContent = item.path;
            pathSpan.style.cssText = "color:#fde68a;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:11px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1;";

            const recBtn = document.createElement("button");
            recBtn.type = "button";
            recBtn.textContent = "Reconnect";
            recBtn.style.cssText = "background:rgba(37,99,235,0.25);border:1px solid rgba(96,165,250,0.45);border-radius:5px;color:#bfdbfe;cursor:pointer;font-size:11px;font-weight:500;padding:2px 7px;";
            recBtn.onclick = async () => {
              recBtn.disabled = true;
              statusEl.style.display = "block";
              statusEl.style.color = "#a1a1aa";
              statusEl.textContent = `Reconnecting ${item.path}...`;
              try {
                const res = await reconnectHostFolder(item.path);
                statusEl.style.color = "#4ade80";
                statusEl.textContent = `Reconnected ${res.path}`;
              } catch (e) {
                statusEl.style.color = "#f87171";
                statusEl.textContent = String(e?.message || e);
              } finally {
                recBtn.disabled = false;
              }
            };

            const delBtn = document.createElement("button");
            delBtn.type = "button";
            delBtn.title = "Forget saved folder";
            delBtn.textContent = "×";
            delBtn.style.cssText = "background:none;border:1px solid rgba(255,255,255,0.14);border-radius:5px;color:#a1a1aa;cursor:pointer;font-size:12px;line-height:1;padding:2px 6px;";
            delBtn.onclick = async () => {
              await forgetHostFolder(item.path);
              statusEl.style.display = "block";
              statusEl.style.color = "#a1a1aa";
              statusEl.textContent = `Forgot ${item.path}`;
            };

            row.append(pathSpan, recBtn, delBtn);
            listEl.appendChild(row);
          }
        }
      }

      mountListeners.add(renderMounts);
      renderMounts();
      wrap.append(panel, pill);
      bar.appendChild(wrap);
      }
      document.body.appendChild(bar);
    }

    window.__T3_BROWSER_BOOTED__ = { ok: true, bootMs, serverReadyMs, hasOpfs };
  } catch (err) {
    console.error("[rekernel-t3] Boot failed:", err);
    setProgress("Boot failed", String(err?.message || err), 100);
    window.__T3_BROWSER_BOOTED__ = { ok: false, error: String(err?.stack || err) };
  }
})();
