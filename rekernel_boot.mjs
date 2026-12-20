import { createKernel, serveJsPrograms, opfsAvailable } from "./web.mjs";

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
      const isSameOrigin = (u.host === location.host || u.hostname === "127.0.0.1" || u.hostname === "localhost") && !u.pathname.startsWith("/__wisp");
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

(async () => {
  try {
    const isolated = await ensureCrossOriginIsolated();
    if (!isolated) return;

    const origFetch = window.fetch.bind(window);
    setProgress("Booting Linux 7.3 in WebAssembly", "Loading kernel, OPFS & host-JS bridge...", 22);
    const hasOpfs = await opfsAvailable();
    const kwjsBytes = new Uint8Array(await (await origFetch("./kwjs")).arrayBuffer());

    const tBoot0 = performance.now();
    const disks = [];
    if (hasOpfs) {
      disks.push({ kind: "data", backend: "opfs", name: "t3code-ghpages-opfs", template: "bundled" });
    }
    disks.push({ kind: "http", url: new URL("./tools.img", location.href).href, readOnly: true });
    disks.push({ kind: "http", url: new URL("./t3-server.img", location.href).href, readOnly: true });

    const params = new URLSearchParams(location.search);
    const wispUrl = params.get("wisp");
    const kernelOpts = {
      kernel: new URL("./unkernel.wasm", location.href),
      distro: new URL("./alpine.erofs", location.href),
      memory: 1024,
      cpus: 2,
      worker: true,
      disks,
      mounts: { "/mnt/kwjs": { kwjs: kwjsBytes } },
    };
    if (wispUrl) {
      kernelOpts.net = { kind: "net", backend: { kind: "wisp", servers: wispUrl } };
    }

    const vm = await createKernel(kernelOpts);
    const bootMs = Math.round(performance.now() - tBoot0);
    console.log("[rekernel-t3] Linux 7.3 booted in", bootMs, "ms (OPFS=" + hasOpfs + ")");

    const jsSrv = serveJsPrograms(vm.vsock, { log: (m) => console.log("[kwjs]", m) });
    window.__rekernel = { vm, jsSrv, bootMs, hasOpfs };

    setProgress("Mounting tools & workspace", "Python 3.14, Git 2.54, Bash 5.3 & T3 Code server...", 48);
    const policyB64 = btoa(JSON.stringify({ schemaVersion: 1, organization: "rekernel", limits: { connect: false, telemetry: false } }) + "\n");
    const toolsDev = hasOpfs ? "/dev/wdc" : "/dev/wdb";
    const t3Dev = hasOpfs ? "/dev/wdd" : "/dev/wdc";
    await vm.exec("sh", ["-c",
      "chmod 755 /mnt/kwjs/kwjs && cp /mnt/kwjs/kwjs /usr/bin/node && chmod 755 /usr/bin/node && " +
      "mkdir -p /etc/t3code /mnt/tools /mnt/t3 /data/t3-home /data/workspace /usr/libexec && " +
      "mount -t ext2 -o ro " + toolsDev + " /mnt/tools && " +
      "mount -t ext2 -o ro " + t3Dev + " /mnt/t3 && " +
      "ln -sf /mnt/tools/bin/bash /bin/bash && " +
      "for f in /mnt/tools/usr/bin/*; do ln -sf \"$f\" \"/usr/bin/$(basename \"$f\")\"; done && " +
      "ln -sf /usr/bin/python3 /usr/bin/python && " +
      "for f in /mnt/tools/usr/lib/*; do [ -e \"/usr/lib/$(basename \"$f\")\" ] || ln -sf \"$f\" \"/usr/lib/$(basename \"$f\")\"; done && " +
      "ln -sfn /mnt/tools/usr/libexec/git-core /usr/libexec/git-core && " +
      "for d in /mnt/tools/usr/share/*; do [ -e \"/usr/share/$(basename \"$d\")\" ] || ln -sf \"$d\" \"/usr/share/$(basename \"$d\")\"; done && " +
      "echo " + policyB64 + " | base64 -d > /etc/t3code/policy.json && " +
      "if [ ! -f /data/workspace/README.md ]; then printf '# Browser Workspace (Linux 7.3 + OPFS)\n\nRunning unmodified T3 Code in your browser via rekernel Wasm Linux 7.3 + Host-JS Node 22+ + SQLite Wasm + node-pty + Python 3.14 + Git 2.54 + Bash 5.3.\n' > /data/workspace/README.md; fi"
    ], { user: "root" });

    setProgress("Starting T3 Code server", "Host-JS Node 22+ & SQLite Wasm on OPFS...", 68);
    const tSrv = performance.now();
    const srv = await vm.spawn("/usr/bin/node", [
      "/mnt/t3/dist/bin.mjs",
      "--port", "3773", "--host", "127.0.0.1",
      "--base-dir", "/data/t3-home",
      "--auto-bootstrap-project-from-cwd",
      "--no-browser",
      "/data/workspace",
    ], {
      user: "root",
      pty: false,
      env: {
        HOME: "/root",
        SHELL: "/bin/bash",
        TERM: "xterm-256color",
        TERMINFO: "/usr/share/terminfo",
        PATH: "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        SSL_CERT_FILE: "/etc/ssl/certs/ca-certificates.crt",
      },
    });
    window.__rekernel.t3Server = srv;

    let t3Out = "", t3Err = "", token = "";
    window.__rekernel.logs = { get out() { return t3Out; }, get err() { return t3Err; } };
    const tokenRe = /(?:Token:\s*|#token=)([A-Z0-9]+)\r?\n/;
    (async () => {
      const r = srv.stdout.getReader();
      for (;;) {
        const c = await r.read(); if (c.done) break;
        const s = dec.decode(c.value);
        t3Out += s;
        const m = tokenRe.exec(t3Out);
        if (m && !token) token = m[1];
      }
    })();
    (async () => {
      const r = srv.stderr.getReader();
      for (;;) {
        const c = await r.read(); if (c.done) break;
        const s = dec.decode(c.value);
        t3Err += s;
        console.warn("[t3-server]", s);
      }
    })();

    const cookieJar = new Map();
    const deadline = Date.now() + 45000;
    let ready = false;
    while (Date.now() < deadline && srv.exitCode === null) {
      try {
        const r = await guestHttpFetch(vm, "/api/auth/session", { method: "GET" }, cookieJar);
        if (r.status === 200) { ready = true; break; }
      } catch {}
      await new Promise((r) => setTimeout(r, 50));
    }
    if (!ready) {
      await new Promise((r) => setTimeout(r, 150));
      throw new Error("T3 Code server exited(" + srv.exitCode + "): " + t3Err.slice(-600) + " | OUT: " + t3Out.slice(-400));
    }
    const serverReadyMs = Math.round(performance.now() - tSrv);
    window.__rekernel.serverReadyMs = serverReadyMs;
    console.log("[rekernel-t3] T3 Code server ready in", serverReadyMs, "ms");

    setProgress("Authenticating local session", "Connecting UI to in-browser Linux...", 86);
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
        if (!u.pathname.startsWith(BASE_PREFIX + "/") && (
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

    setProgress("Launching T3 Code", "Linux 7.3 (" + bootMs + " ms) · Server (" + serverReadyMs + " ms)", 96);
    await import(MAIN_ENTRY);
    window.__T3_BROWSER_BOOTED__ = { ok: true, bootMs, serverReadyMs, hasOpfs };
  } catch (err) {
    console.error("[rekernel-t3] Boot failed:", err);
    setProgress("Boot failed", String(err?.message || err), 100);
    window.__T3_BROWSER_BOOTED__ = { ok: false, error: String(err?.stack || err) };
  }
})();
