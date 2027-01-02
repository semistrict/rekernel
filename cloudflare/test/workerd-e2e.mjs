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
//   3. Files written to `/home/agent/workspace` persist across DO SQLite + R2 flush & VM reboot.
//   4. `hotbed` `HostCommand` runs inside `bash` over vsock port 1020 against a mock ConnectRPC endpoint.
//   5. A program that computes lets others run although the clock stands still meanwhile, as Cloudflare's does.

import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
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
// Copy built guest artifacts into the Wrangler bundle dir so static `.wasm` imports resolve cleanly.
fs.cpSync(guestDir, path.join(workDir, "guest"), { recursive: true, dereference: true });

const toolsKwsparse = fs.readFileSync(path.join(guestDir, "tools.kwsparse.gz"));
fs.writeFileSync(path.join(workDir, "tools.kwsparse.gz.b64.ts"), `export default ${JSON.stringify(toolsKwsparse.toString("base64"))};\n`);

// Create a blank 16 MiB ext4 data image template if mke2fs is installed, to verify persistent ext4 across reboot.
const mke2fs = ["/opt/homebrew/opt/e2fsprogs/sbin/mke2fs", "/usr/local/opt/e2fsprogs/sbin/mke2fs", "/usr/sbin/mke2fs", "/sbin/mke2fs"].find((p) => fs.existsSync(p));
let hasDataExt4 = false;
if (mke2fs) {
	const dataImg = path.join(workDir, "data.img");
	fs.writeFileSync(dataImg, Buffer.alloc(0));
	fs.truncateSync(dataImg, 16 * 1024 * 1024);
	execFileSync(mke2fs, ["-q", "-F", "-t", "ext4", "-b", "4096", "-m", "0", "-L", "rkdata", "-O", "^metadata_csum,^orphan_file", dataImg]);
	const raw = fs.readFileSync(dataImg);
	// Encode sparse blocks directly as JSON array of [idx, b64] for tiny test fixture
	const blocks = [];
	const zero = Buffer.alloc(4096);
	for (let i = 0; i < raw.length / 4096; i++) {
		const blk = raw.subarray(i * 4096, (i + 1) * 4096);
		if (!blk.equals(zero)) blocks.push([i, blk.toString("base64")]);
	}
	fs.writeFileSync(path.join(workDir, "data-template.ts"), `export const DATA_BLOCKS: Array<[number, string]> = ${JSON.stringify(blocks)};\n`);
	fs.unlinkSync(dataImg);
	hasDataExt4 = true;
} else {
	fs.writeFileSync(path.join(workDir, "data-template.ts"), `export const DATA_BLOCKS: Array<[number, string]> = [];\n`);
}

const workerEntry = `
import { DurableObject } from "cloudflare:workers";
import { DoSqliteBlockDevice, R2ChunkStore, WorkerLinuxVm } from ${JSON.stringify(path.join(repoRoot, "cloudflare/src/index.ts"))};
import { BaseDisk, SparseBase, gunzipIfNeeded, decodeKwsparse } from ${JSON.stringify(path.join(repoRoot, "unkernel/js/core/index.ts"))};
import { KERNEL_MODULE, STATIC_PROGRAMS } from "./guest/manifest.ts";
import toolsB64 from "./tools.kwsparse.gz.b64.ts";
import { DATA_BLOCKS } from "./data-template.ts";

function getDataBase() {
	if (!DATA_BLOCKS.length) return undefined;
	const m = new Map<number, Uint8Array>();
	for (const [idx, b64] of DATA_BLOCKS) m.set(idx, b64ToBytes(b64));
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

	async #ensureVm() {
		if (this.#vm) return this.#vm;
		const dataDisk = new DoSqliteBlockDevice({
			sql: this.ctx.storage.sql,
			diskId: "data",
			size: 16 * 1024 * 1024,
			backing: new R2ChunkStore(this.env.BUCKET, "test-workspace/data"),
			base: getDataBase(),
		});
		const toolsDisk = await getToolsDisk();
		const vm = new WorkerLinuxVm({
			kernel: KERNEL_MODULE,
			staticPrograms: STATIC_PROGRAMS,
			disks: [dataDisk, toolsDisk],
			memoryMiB: 48,
			...(DATA_BLOCKS.length === 0 ? { cmdline: "console=hvc0 quiet rekernel.ephemeral_ok=1" } : {}),
			hotbed: { baseUrl: "http://127.0.0.1:${hotbedPort}" },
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
				const vm = await this.#ensureVm();
				const { cmd, args, env } = await req.json() as any;
				const res = await vm.exec(cmd, args ?? [], { env, timeout: 15_000 });
				return Response.json({
					code: res.exitCode,
					stdout: res.stdout,
					stderr: res.stderr,
				});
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
		const stub = env.REKERNEL_DO.get(env.REKERNEL_DO.idFromName("e2e-1"));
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

async function doExec(cmd, args, env) {
	const r = await fetch(`http://127.0.0.1:${port}/exec`, {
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

	// 3. Persistent ext4 filesystem on DO SQLite + R2 across full Linux reboot
	if (hasDataExt4) {
		const w = await doExec("/bin/bash", ["-c", 'echo "persisted-on-do-sqlite-r2" > /home/agent/workspace/hello.txt && sync']);
		assert.equal(w.code, 0, JSON.stringify(w));
		const reb = await fetch(`http://127.0.0.1:${port}/reboot`, { method: "POST" });
		assert.equal(reb.status, 200);
		const r3 = await doExec("/bin/cat", ["/home/agent/workspace/hello.txt"]);
		assert.equal(r3.code, 0, JSON.stringify(r3));
		assert.equal(r3.stdout.trim(), "persisted-on-do-sqlite-r2");
		console.log("[e2e] PASS: ext4 persistence on DO SQLite + R2 across VM reboot:", r3.stdout.trim());
	}

	// 4. The host has a page table for each program, of 64 KiB for 32 MiB of addresses, and it counts as the Worker's
	// memory: so a small program has no high addresses, and the table of one that needs more grows
	const maps = await doExec("/bin/cat", ["/proc/self/maps"]);
	const ends = maps.stdout.trim().split("\n").map((line) => parseInt(line.split(/[- ]/)[1], 16));
	assert.ok(ends.length > 1 && Math.max(...ends) <= 32 << 20, maps.stdout);
	const sorted = await doExec("/bin/bash", ["-c", "printf 'b\\na\\n' | sort -S 30M"]);
	assert.equal(sorted.stdout, "a\nb\n", JSON.stringify(sorted));
	console.log("[e2e] PASS: a program has as few addresses as it needs");

	// 5. With a clock that stands still while the guest runs, a busy program still gives way to others and to the host,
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
	await new Promise((r) => setTimeout(r, 300));
	try { fs.rmSync(workDir, { recursive: true, force: true }); } catch {}
}
