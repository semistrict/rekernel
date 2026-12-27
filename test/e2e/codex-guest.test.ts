// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// End-to-end 4-CPU SMP guest tests for pure-wasm64 Codex CLI,
// Codex app-server JSON-RPC, host-JS (kwjs) proxy-process socket stdio,
// and T3 Code server provider probing against a deterministic local
// fake OpenAI Responses API server (`test/e2e/fake-responses-server.py`).
//
// nix build .#checks.<system>.browser runs it (nix/checks.nix). With a kernel and disks of your own:
//   REKERNEL_E2E_KERNEL=path/to/rekernel-browser-wasm64.wasm \
//   REKERNEL_E2E_TOOLS_DISK=path/to/tools-wasm64.img \
//   [REKERNEL_E2E_T3_DISK=path/to/t3-server.img] \
//   node --test test/e2e/codex-guest.test.ts

import assert from "node:assert/strict";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { after, before, describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import {
	createKernel,
	nodeFs,
	serveJsPrograms,
	serveWasiPrograms,
	type KernelHandle,
} from "../../unkernel/js/node.ts";

const here = path.dirname(fileURLToPath(import.meta.url));
const kernelPath = process.env.REKERNEL_E2E_KERNEL ? path.resolve(process.env.REKERNEL_E2E_KERNEL) : "";
const toolsDisk = process.env.REKERNEL_E2E_TOOLS_DISK ? path.resolve(process.env.REKERNEL_E2E_TOOLS_DISK) : "";
const t3Disk = process.env.REKERNEL_E2E_T3_DISK ? path.resolve(process.env.REKERNEL_E2E_T3_DISK) : "";

const skipReason =
	(!kernelPath && "set REKERNEL_E2E_KERNEL") ||
	(!existsSync(kernelPath) && `missing ${kernelPath}`) ||
	(!toolsDisk && "set REKERNEL_E2E_TOOLS_DISK") ||
	(!existsSync(toolsDisk) && `missing ${toolsDisk}`) ||
	false;

function makeEmptyExt4OrTmpfs(dir: string): string {
	const p = path.join(dir, "empty.img");
	// 1 MiB zero file -> guest init gracefully falls back to tmpfs /data if not ext4
	writeFileSync(p, Buffer.alloc(1024 * 1024));
	return p;
}

describe("pure-wasm64 4-CPU SMP Codex + host-JS + T3 E2E (fake Responses API)", { skip: skipReason }, () => {
	let tmpDir: string;
	let vm: KernelHandle;
	let jsSrv: { close(): void };
	let wasiSrv: { close(): void };
	let consoleOut = "";

	const sh = (script: string, timeoutMs = 45_000) =>
		vm.exec("/usr/bin/bash", ["-c", `export PATH=/opt/w64/bin:/usr/bin:/bin\n${script}`], { timeoutMs });

	before(async () => {
		tmpDir = mkdtempSync(path.join(tmpdir(), "rekernel-e2e-"));
		const dataImg = makeEmptyExt4OrTmpfs(tmpDir);
		const disks: Array<{ kind: "file"; path: string; readOnly?: boolean }> = [
			{ kind: "file", path: dataImg },
			{ kind: "file", path: t3Disk && existsSync(t3Disk) ? t3Disk : dataImg, readOnly: true },
			{ kind: "file", path: toolsDisk, readOnly: true },
		];
		const dec = new TextDecoder();
		vm = await createKernel({
			kernel: kernelPath,
			cpus: 4,
			worker: true,
			memoryMiB: 1536,
			cmdline: "console=hvc0 kw.smp=boot",
			disks,
			mounts: { "/mnt/e2e": { fs: nodeFs(here), readOnly: true } },
			onOutput: (b) => {
				consoleOut += dec.decode(b, { stream: true });
			},
			log: () => {},
		});
		jsSrv = serveJsPrograms(vm.vsock!);
		wasiSrv = serveWasiPrograms(vm.vsock!);

		// Wait until /opt/w64/bin/codex is mounted by init (or mount it if custom kernel)
		const ready = await sh(
			`for i in $(seq 1 60); do
				[ -x /opt/w64/bin/codex ] && break
				mkdir -p /opt/w64
				mount -t ext4 -o ro /dev/wdc /opt/w64 2>/dev/null || true
				sleep 0.2
			done
			[ -x /opt/w64/bin/codex ] && echo TOOLS_READY`,
			20_000,
		);
		assert.equal(ready.exitCode, 0, ready.stderr + ready.stdout);
		assert.match(ready.stdout, /TOOLS_READY/);
	});

	after(async () => {
		jsSrv?.close();
		wasiSrv?.close();
		await vm?.stop();
		if (tmpDir) rmSync(tmpDir, { recursive: true, force: true });
	});

	it("boots T3 Code server and probes Codex cleanly without input-stream-ended error", {
		skip: !t3Disk || !existsSync(t3Disk) ? "set REKERNEL_E2E_T3_DISK to test T3 server" : false,
	}, async () => {
		// Wait for init's T3 server to print pairingUrl and write caches/codex.json
		const deadline = Date.now() + 25_000;
		while (Date.now() < deadline && !consoleOut.includes("pairingUrl")) {
			await new Promise((r) => setTimeout(r, 250));
		}
		assert.match(consoleOut, /pairingUrl/, `T3 server did not start:\n${consoleOut.slice(-1500)}`);

		let codexStatus: Record<string, any> | null = null;
		for (let i = 0; i < 30; i++) {
			const r = await sh("cat /data/t3-home/caches/codex.json 2>/dev/null || true", 5_000);
			if (r.stdout.trim().startsWith("{")) {
				codexStatus = JSON.parse(r.stdout.trim());
				break;
			}
			await new Promise((r) => setTimeout(r, 500));
		}
		assert.ok(codexStatus, "T3 server never wrote /data/t3-home/caches/codex.json");
		assert.equal(codexStatus.installed, true, JSON.stringify(codexStatus));
		assert.ok(codexStatus.version, `missing codex version: ${JSON.stringify(codexStatus)}`);
		assert.doesNotMatch(
			String(codexStatus.message ?? ""),
			/input stream ended/i,
			`Codex app-server probe failed via proxy process: ${JSON.stringify(codexStatus)}`,
		);
		assert.equal(codexStatus.compatibilityAdvisory?.status, "supported", JSON.stringify(codexStatus));

		const vcsTimeouts = await sh(
			"grep -E 'VcsProcessTimeoutError|Git did not answer' /data/t3-home/userdata/logs/server.trace.ndjson 2>/dev/null | head -n 5 || true",
			5_000,
		);
		assert.equal(vcsTimeouts.stdout.trim(), "", `T3 server recorded VCS/git timeouts:\n${vcsTimeouts.stdout}`);
	});

	it("boots 4 CPUs, passes Python CoW fork(), and passes Effect proxy-process socket stdio", async () => {
		const r = await sh(`
			set -e
			ONLINE=$(cat /sys/devices/system/cpu/online)
			CPUS=$(grep -c '^processor' /proc/cpuinfo)
			echo "ONLINE=$ONLINE CPUS=$CPUS"
			test "$ONLINE" = "0-3"
			test "$CPUS" -eq 4

			# Python CoW fork() isolation
			python3 -c '
import os
buf = bytearray(b"parent-initial")
pid = os.fork()
if pid == 0:
    buf[:] = b"child-mutated!"
    os._exit(0)
_, st = os.waitpid(pid, 0)
assert os.waitstatus_to_exitcode(st) == 0
assert bytes(buf) == b"parent-initial"
print("PY_COW_FORK_OK")
'

			# Host-JS (kwjs) proxy-process Unix socket stdio inheritance,
			# _handle.setBlocking(true), sized Readable.read(24), and finished()
			/opt/w64/bin/kwjs -e '
const assert = require("node:assert/strict");
const net = require("node:net");
const fs = require("node:fs");
const util = require("node:util");
const { spawn } = require("node:child_process");
const { PassThrough, finished } = require("node:stream");

assert.equal(util.getSystemErrorName(-9), "EBADF");
const pt = new PassThrough();
let ended = false;
finished(pt, { readable: true, writable: false }, () => { ended = true; });
pt.write("x");
assert.equal(ended, false);

// 0-byte PassThrough with "readable" listener must emit "readable" on push(null)
const ptEmpty = new PassThrough();
let emptyEnded = false;
ptEmpty.on("readable", () => { ptEmpty.read(); });
ptEmpty.on("end", () => { emptyEnded = true; });
assert.equal(ptEmpty.read(), null);
ptEmpty.end();

const sockPath = "/tmp/e2e-proxy-stdio.sock";
try { fs.unlinkSync(sockPath); } catch {}
const pending = new Map();
const srv = net.createServer((s) => {
  const onR = () => {
    const hdr = s.read(24);
    if (!hdr) return;
    s.off("readable", onR);
    assert.equal(hdr.length, 24);
    const id = hdr.readUInt32BE(16);
    const fd = hdr.readUInt32BE(20);
    pending.get(id)?.attach(fd, s);
  };
  s.on("readable", onR);
});
const collectFromReadable = (src) => {
  const pt = new PassThrough();
  src.pipe(pt);
  return new Promise((resolve) => {
    let done = false;
    const chunks = [];
    const check = () => {
      let c;
      while ((c = pt.read()) !== null) chunks.push(c);
      if (done || pt.readableEnded) { pt.off("readable", check); resolve(Buffer.concat(chunks).toString("utf8")); }
    };
    pt.on("readable", check);
    finished(pt, { readable: true, writable: false }, () => { done = true; check(); });
    check();
  });
};
const connectFd = (id, fd) => new Promise((res, rej) => {
  const c = net.connect(sockPath);
  c.pause();
  c.once("error", rej);
  c.once("connect", () => {
    const h = Buffer.alloc(24);
    h.write("HDR_0123456789ab", 0, "utf8");
    h.writeUInt32BE(id, 16);
    h.writeUInt32BE(fd, 20);
    c.write(h, (err) => err ? rej(err) : res(c));
  });
});
const runProxied = (id, cmd, args) => new Promise((resolve, reject) => {
  const st = { fds: [null, null, null], pid: null, started: false, exitP: null, resExit: null };
  st.exitP = new Promise((r) => { st.resExit = r; });
  const timer = setTimeout(() => reject(new Error("proxied cmd timed out id=" + id)), 4000);
  const maybeStart = () => {
    if (st.started || st.pid === null || st.fds.some((x) => !x)) return;
    st.started = true;
    Promise.all([collectFromReadable(st.fds[1]), collectFromReadable(st.fds[2]), st.exitP]).then(([out, err, code]) => {
      clearTimeout(timer);
      resolve({ out: out.trim(), err: err.trim(), code });
    });
  };
  pending.set(id, { attach(fd, s) { st.fds[fd] = s; maybeStart(); } });
  Promise.all([0, 1, 2].map((fd) => connectFd(id, fd))).then((socks) => {
    for (const s of socks) assert.equal(s._handle.setBlocking(true), 0);
    const ch = spawn(cmd, args, { cwd: "/tmp", stdio: socks });
    for (const s of socks) s.destroy();
    ch.on("error", reject);
    ch.on("spawn", () => { st.pid = ch.pid; maybeStart(); });
    ch.on("exit", (code) => st.resExit(code));
  }, reject);
});
srv.listen(sockPath, async () => {
  try {
    const r0 = await runProxied(1, "/usr/bin/bash", ["-c", "echo PROXY_STDIO_E2E_OK"]);
    assert.equal(r0.code, 0);
    assert.equal(r0.out, "PROXY_STDIO_E2E_OK");
    // 10 consecutive 0-byte-stdout git runs (regression for PassThrough/pipe EOF hang)
    for (let i = 2; i <= 11; i++) {
      const rg = await runProxied(i, "/opt/w64/bin/git", ["rev-parse", "--show-toplevel"]);
      assert.equal(rg.code, 128);
      assert.equal(rg.out, "");
      assert.match(rg.err, /not a git repository/i);
    }
    // Verify /run/rekernel/direct_tls strips REKERNEL_FETCH_PROXY from child processes
    // (regression for Codex "workspace routing discovery timed out" under Tailscale exit node)
    const { spawnSync } = require("node:child_process");
    fs.mkdirSync("/run/rekernel", { recursive: true });
    fs.writeFileSync("/run/rekernel/direct_tls", "");
    const withDirect = spawnSync("/usr/bin/bash", ["-c", "printenv REKERNEL_FETCH_PROXY || true"], {
      env: { ...process.env, REKERNEL_FETCH_PROXY: "http://10.0.3.1:8080" },
      encoding: "utf8",
    });
    assert.equal(withDirect.stdout.trim(), "", "REKERNEL_FETCH_PROXY must be stripped when direct_tls exists");
    const withForce = spawnSync("/usr/bin/bash", ["-c", "printenv REKERNEL_FETCH_PROXY || true"], {
      env: { ...process.env, REKERNEL_FETCH_PROXY: "http://10.0.3.1:8080", REKERNEL_FORCE_HTTP_PROXY: "1" },
      encoding: "utf8",
    });
    assert.equal(withForce.stdout.trim(), "http://10.0.3.1:8080");
    fs.unlinkSync("/run/rekernel/direct_tls");
    const withoutDirect = spawnSync("/usr/bin/bash", ["-c", "printenv REKERNEL_FETCH_PROXY || true"], {
      env: { ...process.env, REKERNEL_FETCH_PROXY: "http://10.0.3.1:8080" },
      encoding: "utf8",
    });
    assert.equal(withoutDirect.stdout.trim(), "http://10.0.3.1:8080");
    srv.close();
    try { fs.unlinkSync(sockPath); } catch {}
    console.log("PROXY_STDIO_E2E_OK");
  } catch (e) {
    console.error(e);
    process.exit(1);
  }
});
'
		`);
		assert.equal(r.exitCode, 0, r.stderr + r.stdout);
		assert.match(r.stdout, /ONLINE=0-3 CPUS=4/);
		assert.match(r.stdout, /PY_COW_FORK_OK/);
		assert.match(r.stdout, /PROXY_STDIO_E2E_OK/);
	});

	it("runs codex exec multi-turn tool execution against the fake Responses API", async () => {
		const r = await sh(`
			set -e
			mkdir -p /data/e2e-codex-home /data/e2e-ws
			python3 /mnt/e2e/fake-responses-server.py --port 18081 --quiet >/tmp/fake-api-1.out 2>/tmp/fake-api-1.err &
			APIPID=$!
			trap 'kill $APIPID 2>/dev/null || true' EXIT
			for i in $(seq 1 40); do
				grep -q "READY " /tmp/fake-api-1.out 2>/dev/null && break
				sleep 0.1
			done
			cat > /data/e2e-codex-home/config.toml <<'EOF'
model = "gpt-5.2"
model_provider = "fake_local"

[model_providers.fake_local]
name = "fake_local"
base_url = "http://127.0.0.1:18081/v1"
wire_api = "responses"
env_key = "FAKE_OPENAI_KEY"
EOF
			CODEX_HOME=/data/e2e-codex-home FAKE_OPENAI_KEY=sk-fake-e2e \
				/opt/w64/bin/codex exec \
				--skip-git-repo-check \
				--dangerously-bypass-approvals-and-sandbox \
				-C /data/e2e-ws \
				"run a shell check"
		`, 45_000);
		assert.equal(r.exitCode, 0, `stdout:\n${r.stdout}\nstderr:\n${r.stderr}`);
		assert.match(r.stdout + r.stderr, /FAKE_TOOL_RAN_wasm64/);
		assert.match(r.stdout + r.stderr, /E2E_CODEX_OK tool_verified=True/);
	});

	it("drives codex app-server JSON-RPC through Unix socket stdio (initialize, account/read, thread/start, turn/start)", async () => {
		const driverPath = path.join(tmpDir, "app-server-driver.cjs");
		writeFileSync(
			driverPath,
			`
const assert = require("node:assert/strict");
const net = require("node:net");
const fs = require("node:fs");
const { spawn } = require("node:child_process");

const sockPath = "/tmp/e2e-codex-rpc.sock";
try { fs.unlinkSync(sockPath); } catch {}

const fds = new Map();
const srv = net.createServer((s) => {
  const onR = () => {
    const hdr = s.read(24);
    if (!hdr) return;
    s.off("readable", onR);
    const fd = hdr.readUInt32BE(20);
    fds.set(fd, s);
    if (fds.has(0) && fds.has(1)) startRpc(fds.get(0), fds.get(1));
  };
  s.on("readable", onR);
});

let child;
let finished = false;
const done = (err) => {
  if (finished) return;
  finished = true;
  try { child?.kill(); } catch {}
  try { srv.close(); } catch {}
  try { fs.unlinkSync(sockPath); } catch {}
  if (err) { console.error(err); process.exit(1); }
  process.exit(0);
};

setTimeout(() => done(new Error("codex app-server JSON-RPC timed out")), 30000);

function startRpc(stdinSock, stdoutSock) {
  let buf = "";
  let threadId = null;
  let sawAssistantOk = false;

  const send = (msg) => stdinSock.write(JSON.stringify(msg) + "\\n");
  stdoutSock.on("data", (chunk) => {
    buf += chunk.toString("utf8");
    let nl;
    while ((nl = buf.indexOf("\\n")) >= 0) {
      const line = buf.slice(0, nl).trim();
      buf = buf.slice(nl + 1);
      if (!line) continue;
      let msg;
      try { msg = JSON.parse(line); } catch { continue; }
      if (msg.id === 1 && msg.result) {
        assert.ok(msg.result.userAgent, "initialize missing userAgent");
        console.log("RPC_INIT_OK:" + msg.result.userAgent);
        send({ method: "initialized" });
        send({ id: 2, method: "account/read", params: {} });
      } else if (msg.id === 2) {
        assert.ok("result" in msg, "account/read failed: " + line);
        console.log("RPC_ACCOUNT_OK");
        send({
          id: 3,
          method: "thread/start",
          params: { cwd: "/data/e2e-ws", approvalPolicy: "never", sandbox: "danger-full-access" },
        });
      } else if (msg.id === 3) {
        threadId = msg.result?.thread?.id || msg.result?.threadId;
        assert.ok(threadId, "thread/start missing thread id: " + line);
        console.log("RPC_THREAD_OK:" + threadId);
        send({
          id: 4,
          method: "turn/start",
          params: {
            threadId,
            input: [{ type: "text", text: "run a shell check" }],
          },
        });
      } else if (msg.method) {
        const s = JSON.stringify(msg);
        if (s.includes("E2E_CODEX_OK tool_verified=True")) sawAssistantOk = true;
        if (msg.method === "turn/completed") {
          assert.ok(sawAssistantOk, "turn/completed without E2E_CODEX_OK tool_verified=True");
          console.log("RPC_TURN_COMPLETED_OK");
          done(null);
        }
      }
    }
  });
  stdoutSock.on("end", () => {
    if (!finished) done(new Error("codex app-server stdout ended prematurely"));
  });

  send({
    id: 1,
    method: "initialize",
    params: {
      clientInfo: { name: "rekernel-e2e", title: "rekernel-e2e", version: "0.1.0" },
      capabilities: { experimentalApi: true },
    },
  });
}

const connectFd = (fd) => new Promise((resolve, reject) => {
  const s = net.connect(sockPath);
  s.pause();
  s.once("error", reject);
  s.once("connect", () => {
    const hdr = Buffer.alloc(24);
    hdr.write("REKERNEL_E2E_HDR", 0, "utf8");
    hdr.writeUInt32BE(fd, 20);
    s.write(hdr, (e) => e ? reject(e) : resolve(s));
  });
});

srv.listen(sockPath, async () => {
  try {
    const [s0, s1] = await Promise.all([connectFd(0), connectFd(1)]);
    assert.equal(s0._handle.setBlocking(true), 0);
    assert.equal(s1._handle.setBlocking(true), 0);
    child = spawn("/opt/w64/bin/codex", ["app-server", "-c", "thread_unload_delay_secs=0"], {
      stdio: [s0, s1, "pipe"],
      env: { ...process.env, CODEX_HOME: "/data/e2e-codex-rpc", FAKE_OPENAI_KEY: "sk-fake-e2e" },
    });
    s0.destroy();
    s1.destroy();
    child.stderr.on("data", (d) => process.stderr.write(d));
    child.on("error", done);
  } catch (e) {
    done(e);
  }
});
`,
		);

		// Copy driver script into guest via base64 so no extra mount is needed
		const b64 = Buffer.from(
			await import("node:fs").then((m) => m.readFileSync(driverPath, "utf8")),
		).toString("base64");
		const r = await sh(`
			set -e
			mkdir -p /data/e2e-codex-rpc /data/e2e-ws
			python3 /mnt/e2e/fake-responses-server.py --port 18082 --quiet >/tmp/fake-api-2.out 2>/tmp/fake-api-2.err &
			APIPID=$!
			trap 'kill $APIPID 2>/dev/null || true' EXIT
			for i in $(seq 1 40); do
				grep -q "READY " /tmp/fake-api-2.out 2>/dev/null && break
				sleep 0.1
			done
			cat > /data/e2e-codex-rpc/config.toml <<'EOF'
model = "gpt-5.2"
model_provider = "fake_local"

[model_providers.fake_local]
name = "fake_local"
base_url = "http://127.0.0.1:18082/v1"
wire_api = "responses"
env_key = "FAKE_OPENAI_KEY"
EOF
			echo "${b64}" | base64 -d > /tmp/app-server-driver.cjs
			/opt/w64/bin/kwjs /tmp/app-server-driver.cjs
		`, 45_000);
		assert.equal(r.exitCode, 0, `stdout:\n${r.stdout}\nstderr:\n${r.stderr}`);
		assert.match(r.stdout, /RPC_INIT_OK:/);
		assert.match(r.stdout, /RPC_ACCOUNT_OK/);
		assert.match(r.stdout, /RPC_THREAD_OK:/);
		assert.match(r.stdout, /RPC_TURN_COMPLETED_OK/);
		// Regression guard for order:13 (32 MiB) contiguous stack allocation failures in tokio-rt-worker
		const kmsgCheck = await sh(
			`python3 -c 'import os\nfd=os.open("/dev/kmsg", os.O_RDONLY|os.O_NONBLOCK)\nfails=[]\ntry:\n while True:\n  s=os.read(fd,4096).decode(errors="ignore").strip()\n  if "page allocation failure" in s: fails.append(s)\nexcept BlockingIOError: pass\nprint("\\n".join(fails))'`,
			5_000,
		);
		assert.equal(kmsgCheck.stdout.trim(), "", `Kernel reported page allocation failures:\n${kmsgCheck.stdout}`);
	});
});
