#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// End-to-end Cloudflare SQLite Durable Object test in real `workerd` (`wrangler dev`).
//
// Usage:
//   node cloudflare/test/workerd-e2e.mjs <path-to-workerGuest-out-dir>
//
// Verifies inside a real SQLite DO with R2 binding:
//   1. Linux 7.4 (`--mode separate`) boots to PID 1 (`kwexecd`) at 48 MiB RAM.
//   2. Static `.wasm` imports execute real `bash`, `fork()`, pipes, subshells, and `coreutils`
//      with ZERO `WebAssembly.compile()` calls.
//   3. The root is the disk in DO SQLite + R2: files anywhere persist across a flush & VM reboot, and a disk that used
//      to be the home directory becomes one, also if that was interrupted.
//   4. `hotbed` `HostCommand` runs inside `bash` over vsock port 1020 against a mock ConnectRPC endpoint.
//   5. `curl` reaches a server over TCP, with TLS of its own.
//   6. A program that computes lets others run although the clock stands still meanwhile, as Cloudflare's does.

import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import https from "node:https";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "../..");
const guestDir = process.argv[2];
if (!guestDir || !fs.existsSync(path.join(guestDir, "kernel.wasm"))) {
	console.error("usage: node cloudflare/test/workerd-e2e.mjs <workerGuest-dir>");
	process.exit(2);
}

// Start a local mock Hotbed ConnectRPC server to verify `/run/kw/bin/hotbed` end-to-end.
const mockCalls = [];
const mockHotbed = http.createServer((req, res) => {
	const chunks = [];
	req.on("data", (c) => chunks.push(c));
	req.on("end", () => {
		const body = Buffer.concat(chunks).toString("utf8");
		mockCalls.push({ url: req.url, auth: req.headers.authorization, body });
		res.setHeader("Content-Type", "application/json");
		if (req.url === "/hotbed.v1.SessionService/StartSession") {
			res.end(JSON.stringify({ id: "do-test-session", project: "rekernel" }));
			return;
		}
		res.statusCode = 404;
		res.end(JSON.stringify({ code: "not_found", message: req.url }));
	});
});
await new Promise((r) => mockHotbed.listen(0, "127.0.0.1", r));
const hotbedPort = mockHotbed.address().port;

const workDir = fs.mkdtempSync(path.join(os.tmpdir(), "rekernel-do-e2e-"));

// A server with a certificate of its own, which the guest finds at any address.
const [keyFile, certFile] = ["key.pem", "cert.pem"].map((name) => path.join(workDir, name));
execFileSync("openssl", [
	...["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-days", "2"],
	...["-subj", "/CN=e2e.test", "-addext", "subjectAltName=DNS:e2e.test", "-keyout", keyFile, "-out", certFile],
], { stdio: "ignore" });
const certificate = fs.readFileSync(certFile, "utf8");
const download = crypto.randomBytes(3_000_000);
const sha256 = (bytes) => crypto.createHash("sha256").update(bytes).digest("hex");
const secureServer = https.createServer({ key: fs.readFileSync(keyFile), cert: certificate }, (req, res) => {
	if (req.method === "GET") return res.end(download);
	const hash = crypto.createHash("sha256");
	req.on("data", (chunk) => hash.update(chunk));
	req.on("end", () => res.end(`${req.headers["user-agent"]} ${hash.digest("hex")}`));
});
await new Promise((r) => secureServer.listen(0, "127.0.0.1", r));
const securePort = secureServer.address().port;
// Copy built guest artifacts into the Wrangler bundle dir so static `.wasm` imports resolve cleanly.
fs.cpSync(guestDir, path.join(workDir, "guest"), { recursive: true, dereference: true });

const toolsKwsparse = fs.readFileSync(path.join(guestDir, "tools.kwsparse.gz"));
fs.writeFileSync(path.join(workDir, "tools.kwsparse.gz.b64.ts"), `export default ${JSON.stringify(toolsKwsparse.toString("base64"))};\n`);

// Two disks of 16 MiB that were the home directory, if mke2fs is there to make them. With `cut`, the power was cut while
// the disk was made a root.
const e2fsprogs = [...process.env.PATH.split(path.delimiter), "/opt/homebrew/opt/e2fsprogs/sbin", "/usr/local/opt/e2fsprogs/sbin", "/usr/sbin", "/sbin"]
	.find((dir) => fs.existsSync(path.join(dir, "mke2fs")));
const disks = {};
if (e2fsprogs) {
	const moved = { "workspace/a": "a", ".home-abcdef/agent/e": "e" };
	const unmoved = { "home/agent/b": "b", ".c": "c", "lost+found/d": "d", "usr/bin/f": "f" };
	const underAgent = Object.fromEntries(Object.entries(moved).map(([name, content]) => [`.home-Ab12Cd/agent/${name}`, content]));
	for (const [disk, files] of Object.entries({ old: { ...moved, ...unmoved }, cut: { ...underAgent, ...unmoved } })) {
		const image = path.join(workDir, `${disk}.img`), home = path.join(workDir, disk);
		for (const [name, content] of Object.entries(files)) {
			fs.mkdirSync(path.dirname(path.join(home, name)), { recursive: true });
			fs.writeFileSync(path.join(home, name), `${content}\n`);
		}
		fs.writeFileSync(image, Buffer.alloc(0));
		fs.truncateSync(image, 16 * 1024 * 1024);
		execFileSync(path.join(e2fsprogs, "mke2fs"), ["-q", "-F", "-t", "ext4", "-b", "4096", "-m", "0", "-L", "rkdata", "-O", "^metadata_csum,^orphan_file", "-d", home, image]);
		const debugfs = (command) => execFileSync(path.join(e2fsprogs, "debugfs"), ["-w", "-R", command, image], { stdio: "ignore" });
		debugfs("set_inode_field / mode 040700");
		if (disk === "cut") {
			debugfs("set_inode_field /.home-Ab12Cd/agent mode 040700");
			debugfs("ea_set / trusted.rekernel.home .home-Ab12Cd");
		}
		const raw = fs.readFileSync(image), zero = Buffer.alloc(4096);
		disks[disk] = [];
		for (let i = 0; i < raw.length / 4096; i++) {
			const blk = raw.subarray(i * 4096, (i + 1) * 4096);
			if (!blk.equals(zero)) disks[disk].push([i, blk.toString("base64")]);
		}
		fs.unlinkSync(image);
	}
}
fs.writeFileSync(path.join(workDir, "disks.ts"), `export const DISKS: Record<string, Array<[number, string]>> = ${JSON.stringify(disks)};\n`);

const workerEntry = `
import { connect } from "cloudflare:sockets";
import { DurableObject } from "cloudflare:workers";
import { DoSqliteBlockDevice, R2ChunkStore, WorkerLinuxVm } from ${JSON.stringify(path.join(repoRoot, "cloudflare/src/index.ts"))};
import { BaseDisk, SparseBase, gunzipIfNeeded, decodeKwsparse } from ${JSON.stringify(path.join(repoRoot, "unkernel/js/core/index.ts"))};
import { KERNEL_MODULE, STATIC_PROGRAMS } from "./guest/manifest.ts";
import toolsB64 from "./tools.kwsparse.gz.b64.ts";
import { DISKS } from "./disks.ts";

function getDataBase(disk: string) {
	if (!DISKS[disk]) return undefined;
	const m = new Map<number, Uint8Array>();
	for (const [idx, b64] of DISKS[disk]) m.set(idx, b64ToBytes(b64));
	return new SparseBase(16 * 1024 * 1024, m);
}

function b64ToBytes(s: string): Uint8Array {
	const bin = atob(s);
	const out = new Uint8Array(bin.length);
	for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
	return out;
}

let cachedToolsImage: ReturnType<typeof decodeKwsparse> | null = null;
async function getToolsDisk() {
	if (!cachedToolsImage) {
		const raw = await gunzipIfNeeded(b64ToBytes(toolsB64));
		cachedToolsImage = decodeKwsparse(raw);
	}
	return new BaseDisk(SparseBase.fromKwsparse(cachedToolsImage));
}

const diskOf = (url: URL) => url.searchParams.get("disk") ?? "old";

// workerd lets the clock run on while JavaScript runs. Cloudflare does not: as measured there, only a timer is sure to
// move it, to when it was due. It also catches up with the real time now and then, but not for seconds at times.
function stopClock() {
	const real = performance.now.bind(performance), ahead = Date.now() - real(), { setTimeout: timer } = globalThis;
	let now = real();
	performance.now = () => now;
	Date.now = () => Math.floor(now + ahead);
	globalThis.setTimeout = ((run: (...args: any[]) => void, ms = 0, ...args: any[]) => {
		ms = Math.trunc(ms);
		const due = now + ms;
		return timer(() => {
			now = Math.max(now, due);
			run(...args);
		}, ms && Math.max(1, due - real()));
	}) as typeof setTimeout;
}

export class RekernelTestDO extends DurableObject<{ BUCKET: R2Bucket }> {
	#vm: WorkerLinuxVm | null = null;
	#dataDisk: DoSqliteBlockDevice | null = null;

	async #ensureVm(disk: string) {
		if (this.#vm) return this.#vm;
		const dataDisk = new DoSqliteBlockDevice({
			sql: this.ctx.storage.sql,
			diskId: "data",
			size: 16 * 1024 * 1024,
			backing: new R2ChunkStore(this.env.BUCKET, \`\${disk}/data\`),
			base: getDataBase(disk),
		});
		const toolsDisk = await getToolsDisk();
		const vm = new WorkerLinuxVm({
			kernel: KERNEL_MODULE,
			staticPrograms: STATIC_PROGRAMS,
			disks: [dataDisk, toolsDisk],
			memoryMiB: 48,
			...(!DISKS[disk] ? { cmdline: "console=hvc0 quiet rekernel.ephemeral_ok=1" } : {}),
			hotbed: { baseUrl: "http://127.0.0.1:${hotbedPort}" },
			net: { connect: ({ port }, options) => connect({ hostname: "127.0.0.1", port }, options) },
		});
		await vm.boot();
		this.#vm = vm;
		this.#dataDisk = dataDisk;
		return vm;
	}

	async fetch(req: Request): Promise<Response> {
		const url = new URL(req.url);
		try {
			if (url.pathname === "/exec") {
				const vm = await this.#ensureVm(diskOf(url));
				const { cmd, args, env } = await req.json() as any;
				const res = await vm.exec(cmd, args ?? [], { env, timeout: 15_000 });
				return Response.json({
					code: res.exitCode,
					stdout: res.stdout,
					stderr: res.stderr,
				});
			}
			if (url.pathname === "/boot-without-disk") {
				const disks = [new BaseDisk(new SparseBase(16 * 1024 * 1024, new Map())), await getToolsDisk()];
				await new WorkerLinuxVm({ kernel: KERNEL_MODULE, staticPrograms: STATIC_PROGRAMS, disks, net: false }).boot();
				return Response.json({ ok: true });
			}
			if (url.pathname === "/stop-clock") {
				stopClock();
				return Response.json({ ok: true });
			}
			if (url.pathname === "/flush") {
				await this.#vm?.sync(5_000);
				await this.#dataDisk?.flush();
				return Response.json({ ok: true });
			}
			if (url.pathname === "/reboot") {
				await this.#vm?.sync(5_000);
				await this.#dataDisk?.flush();
				await this.#vm?.stop("reboot");
				this.#vm = null;
				this.#dataDisk = null;
				return Response.json({ ok: true });
			}
			return new Response("not found", { status: 404 });
		} catch (e: any) {
			return Response.json({ error: String(e), stack: e?.stack, console: this.#vm?.consoleText }, { status: 500 });
		}
	}
}

export default {
	async fetch(req: Request, env: any) {
		const stub = env.REKERNEL_DO.get(env.REKERNEL_DO.idFromName(diskOf(new URL(req.url))));
		return stub.fetch(req);
	},
};
`;

fs.writeFileSync(path.join(workDir, "entry.ts"), workerEntry);
fs.writeFileSync(
	path.join(workDir, "wrangler.jsonc"),
	JSON.stringify(
		{
			name: "rekernel-do-e2e",
			main: "entry.ts",
			compatibility_date: "2026-11-25",
			durable_objects: { bindings: [{ name: "REKERNEL_DO", class_name: "RekernelTestDO" }] },
			migrations: [{ tag: "v1", new_sqlite_classes: ["RekernelTestDO"] }],
			r2_buckets: [{ binding: "BUCKET", bucket_name: "rekernel-do-e2e" }],
		},
		null,
		2,
	),
);

const port = 18793;
const wrangler = spawn(
	"wrangler",
	["dev", "--port", String(port), "--local", "--show-interactive-dev-session=false"],
	{ cwd: workDir, stdio: ["ignore", "pipe", "pipe"] },
);
let wranglerOut = "";
wrangler.stdout.on("data", (d) => (wranglerOut += d.toString()));
wrangler.stderr.on("data", (d) => (wranglerOut += d.toString()));

async function waitForReady() {
	for (let i = 0; i < 60; i++) {
		if (wranglerOut.includes(`http://localhost:${port}`)) return;
		await new Promise((r) => setTimeout(r, 500));
	}
	throw new Error(`wrangler dev did not become ready:\n${wranglerOut}`);
}

async function doExec(cmd, args, env, disk = "old") {
	const r = await fetch(`http://127.0.0.1:${port}/exec?disk=${disk}`, {
		method: "POST",
		headers: { "Content-Type": "application/json" },
		body: JSON.stringify({ cmd, args, env }),
	});
	const data = await r.json();
	assert.equal(r.status, 200, `exec failed: ${JSON.stringify(data)}`);
	return data;
}

try {
	await waitForReady();
	console.log("[e2e] wrangler dev ready, booting Linux 7.4 in SQLite DO...");

	// 1. Real bash + fork() + pipes + subshell + coreutils (all via static .wasm imports, zero WebAssembly.compile!)
	const r1 = await doExec("/bin/bash", ["-c", 'echo "hello $(echo fork_ok)" | tr a-z A-Z']);
	assert.equal(r1.code, 0, JSON.stringify(r1));
	assert.equal(r1.stdout.trim(), "HELLO FORK_OK");
	console.log("[e2e] PASS: real bash + fork() + pipe + subshell + coreutils:", r1.stdout.trim());

	// A guest that cannot start says why, and nobody waits for it
	const broken = await (await fetch(`http://127.0.0.1:${port}/boot-without-disk`)).json();
	assert.match(broken.error ?? "", /stopped while it booted.*cannot mount the persistent disk/s, JSON.stringify(broken));

	// 2. HostCommand `hotbed` inside real bash over vsock port 1020
	const r2 = await doExec(
		"/bin/bash",
		["-c", "hotbed session start -p rekernel | tr a-z A-Z"],
		{ HOTBED_TOKEN: "test-tok" },
	);
	assert.equal(r2.code, 0, JSON.stringify(r2));
	assert.match(r2.stdout, /DO-TEST-SESSION/);
	assert.equal(mockCalls[0]?.auth, "Bearer test-tok");
	console.log("[e2e] PASS: hotbed HostCommand in bash pipe:", r2.stdout.trim());

	// 3. The root is the persistent ext4 filesystem on DO SQLite + R2, with what the disk had as the home directory
	if (e2fsprogs) {
		const sh = async (command, disk) => {
			const r = await doExec("/bin/bash", ["-ec", command], undefined, disk);
			assert.equal(r.code, 0, JSON.stringify(r));
			return r.stdout.trim();
		};
		const home = "cd /home/agent; grep -r . . | sort; stat -c %a . /; ls -A . /";
		const was = await sh(home);
		assert.match(was, /^.\/.c:c\n.\/.home-abcdef\/agent\/e:e\n.\/home\/agent\/b:b\n.\/lost\+found\/d:d\n.\/usr\/bin\/f:f\n.\/workspace\/a:a\n700\n755\n/);
		assert.equal(await sh(home, "cut"), was);
		assert.match(await sh("df --output=source,target / /tmp /home/agent /etc /usr | sort -u"), /^\/dev\/wda +\/\nFilesystem/);
		const mine = ["/tmp/mine", "/etc/mine", "/usr/bin/mine", "/var/mine"];
		await sh(`for f in ${mine.join(" ")}; do echo "echo $f" > $f; done; chmod +x /usr/bin/mine; rm /usr/bin/grep`);
		await sh("echo agent2:x:1001:1001::/:/bin/sh >> /etc/passwd; echo mine > /etc/resolv.conf; : > /etc/hosts; chmod 700 /tmp");
		await sh("ln -s /run/w64/bin/gone /usr/bin/gone; ln -s /run/w64/bin/other /usr/bin/own; sync");
		const reb = await fetch(`http://127.0.0.1:${port}/reboot`, { method: "POST" });
		assert.equal(reb.status, 200);
		assert.equal(await sh(home), was);
		assert.equal(await sh(`cat ${mine.join(" ")}`), mine.map((f) => `echo ${f}`).join("\n"));
		// Tools are there again, for they are not the user's, and not those that the new tools disk does not have.
		assert.equal(await sh("mine; grep -c agent /etc/passwd; cat /etc/resolv.conf /etc/hosts; stat -c %a /tmp; ls /usr/bin | grep -x -e gone -e own"), "/usr/bin/mine\n2\nmine\n700\nown");
		console.log("[e2e] PASS: the root is on DO SQLite + R2 and persists across VM reboot");
	} else {
		console.log("[e2e] SKIPPED: the root on the disk, for there is no mke2fs to make one with");
	}

	// 4. The host has a page table for each program, of 64 KiB for 32 MiB of addresses, and it counts as the Worker's
	// memory: so a small program has no high addresses, and the table of one that needs more grows
	const maps = await doExec("/bin/cat", ["/proc/self/maps"]);
	const ends = maps.stdout.trim().split("\n").map((line) => parseInt(line.split(/[- ]/)[1], 16));
	assert.ok(ends.length > 1 && Math.max(...ends) <= 32 << 20, maps.stdout);
	const sorted = await doExec("/bin/bash", ["-c", "printf 'b\\na\\n' | sort -S 30M"]);
	assert.equal(sorted.stdout, "a\nb\n", JSON.stringify(sorted));
	console.log("[e2e] PASS: a program has as few addresses as it needs");

	// 5. Upstream's curl, over the guest's own TCP, which trusts only whom it should
	await doExec("/bin/bash", ["-c", 'echo "$0" > /tmp/ca.pem', certificate]);
	const url = `--resolve e2e.test:${securePort}:198.51.100.1 https://e2e.test:${securePort}/`;
	const curl = (args) => doExec("/bin/bash", ["-o", "pipefail", "-c", `curl -sS ${args}`]);
	const untrusted = await curl(url);
	assert.equal(untrusted.code, 60, JSON.stringify(untrusted));
	const begun = performance.now();
	const fetched = await curl(`--cacert /tmp/ca.pem ${url} | sha256sum`);
	assert.equal(fetched.stdout, `${sha256(download)}  -\n`, JSON.stringify(fetched));
	const took = Math.round(performance.now() - begun);
	await doExec("/bin/bash", ["-c", "seq 100000 > /tmp/upload"]);
	const sent = await curl(`--cacert /tmp/ca.pem --data-binary @/tmp/upload ${url}`);
	const upload = Array.from({ length: 100_000 }, (_, i) => `${i + 1}\n`).join("");
	assert.match(sent.stdout, new RegExp(`^curl/[\\d.]+ ${sha256(upload)}$`), JSON.stringify(sent));
	console.log(`[e2e] PASS: curl with TLS over TCP, 3 MB in ${took} ms`);

	// 6. With a clock that stands still while the guest runs, a busy program still gives way to others and to the host,
	// and the guest's time goes on: without ticks, what RCU has to free stays in memory
	await fetch(`http://127.0.0.1:${port}/stop-clock`);
	let busy = true;
	const uptime = async (exec) => parseFloat((await exec).stdout);
	const start = await uptime(doExec("/bin/cat", ["/proc/uptime"]));
	const loop = doExec("/bin/bash", ["-c", "for ((i = 0; i < 500000; i++)); do :; done; cat /proc/uptime"]).finally(() => (busy = false));
	await new Promise((r) => setTimeout(r, 1000));
	const other = await doExec("/bin/bash", ["-c", "echo other"]);
	assert.equal(other.stdout.trim(), "other", JSON.stringify(other));
	assert.ok(busy, "the busy program let the other one run only when it was done");
	const passed = (await uptime(loop)) - start;
	assert.ok(passed > 0.3, `${passed} s went by in the guest`);
	console.log("[e2e] PASS: a busy program lets others run although the clock stands still");

	console.log("[e2e] ALL CHECKS PASSED!");
} catch (err) {
	console.error("[e2e] FAILED:", err);
	console.error("[e2e] wrangler output:\n", wranglerOut);
	process.exitCode = 1;
} finally {
	wrangler.kill();
	mockHotbed.close();
	secureServer.close();
	await new Promise((r) => setTimeout(r, 300));
	try { fs.rmSync(workDir, { recursive: true, force: true }); } catch {}
}
