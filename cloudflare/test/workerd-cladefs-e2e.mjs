#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// End-to-end Cloudflare SQLite Durable Object + REAL CladeFS (`Kind::Disk` + `Kind::Memory`)
// test in real `workerd` (`wrangler dev`).
//
// Usage:
//   node cloudflare/test/workerd-cladefs-e2e.mjs <workerGuest-dir> <cladefs-wasm-pkg-dir>
//
// Verifies inside real `workerd` with SQLite DO + R2:
//   1. `cladefs_wasm` initializes via static `.wasm` import (zero `WebAssembly.compile`).
//   2. Linux 7.4 (`--mode separate`) mounts ext4 backed by `DoSqliteBlockDevice` -> `CladefsCellStore`
//      (real encrypted, format-40 CladeFS `Kind::Disk` cell in R2).
//   3. Real GNU `bash` + `fork()` writes a file -> flushes to CladeFS segment + epoch state in R2.
//   4. Raw R2 objects contain `metadata.json`, `tenants/.../kek`, `head`, `seg`, `state`, and ZERO
//      plaintext leakage of the written file contents.
//   5. `makeVersion()` + O(1) `forkVersion()` boots a fresh VM on the forked cell with a cold DO
//      SQLite cache and reads the exact persisted file back.
//   6. `CladefsMemorySnapshotStore` saves and restores a `Kind::Memory` snapshot cell in R2.

import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "../..");
const guestDir = process.argv[2];
const cladefsPkgDir = process.argv[3];

if (
	!guestDir ||
	!cladefsPkgDir ||
	!fs.existsSync(path.join(guestDir, "kernel.wasm")) ||
	!fs.existsSync(path.join(cladefsPkgDir, "cladefs_wasm_bg.wasm"))
) {
	console.error("usage: node cloudflare/test/workerd-cladefs-e2e.mjs <workerGuest-dir> <cladefs-wasm-pkg-dir>");
	process.exit(2);
}

const workDir = fs.mkdtempSync(path.join(os.tmpdir(), "rekernel-cladefs-do-e2e-"));
fs.cpSync(guestDir, path.join(workDir, "guest"), { recursive: true, dereference: true });
fs.cpSync(cladefsPkgDir, path.join(workDir, "cladefs"), { recursive: true, dereference: true });

const toolsKwsparse = fs.readFileSync(path.join(guestDir, "tools.kwsparse.gz"));
fs.writeFileSync(
	path.join(workDir, "tools.kwsparse.gz.b64.ts"),
	`export default ${JSON.stringify(toolsKwsparse.toString("base64"))};\n`,
);

// Build blank 16 MiB ext4 template
const mke2fs = [
	"/opt/homebrew/opt/e2fsprogs/sbin/mke2fs",
	"/usr/local/opt/e2fsprogs/sbin/mke2fs",
	"/usr/sbin/mke2fs",
	"/sbin/mke2fs",
].find((p) => fs.existsSync(p));
if (!mke2fs) throw new Error("mke2fs not found");
const dataImg = path.join(workDir, "data.img");
fs.writeFileSync(dataImg, Buffer.alloc(0));
fs.truncateSync(dataImg, 16 * 1024 * 1024);
execFileSync(mke2fs, ["-q", "-F", "-t", "ext4", "-b", "4096", "-m", "0", "-L", "rkdata", "-O", "^metadata_csum,^orphan_file", dataImg]);
const rawData = fs.readFileSync(dataImg);
const blocks = [];
const zero = Buffer.alloc(4096);
for (let i = 0; i < rawData.length / 4096; i++) {
	const blk = rawData.subarray(i * 4096, (i + 1) * 4096);
	if (!blk.equals(zero)) blocks.push([i, blk.toString("base64")]);
}
fs.writeFileSync(
	path.join(workDir, "data-template.ts"),
	`export const DATA_BLOCKS: Array<[number, string]> = ${JSON.stringify(blocks)};\n`,
);
fs.unlinkSync(dataImg);

// Deterministic test CLADEFS_MASTER_KEY (format: `v1:<64 hex chars>`)
const testMasterKey = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

const workerEntry = `
import { DurableObject } from "cloudflare:workers";
import {
	CladefsCellStore,
	CladefsMemorySnapshotStore,
	DoSqliteBlockDevice,
	WorkerLinuxVm,
} from ${JSON.stringify(path.join(repoRoot, "cloudflare/src/index.ts"))};
import { BaseDisk, SparseBase, gunzipIfNeeded, decodeKwsparse } from ${JSON.stringify(path.join(repoRoot, "unkernel/js/core/index.ts"))};
import { KERNEL_MODULE, STATIC_PROGRAMS } from "./guest/manifest.ts";
import toolsB64 from "./tools.kwsparse.gz.b64.ts";
import { DATA_BLOCKS } from "./data-template.ts";
import * as cladefsWasm from "./cladefs/cladefs_wasm.js";
import cladefsWasmMod from "./cladefs/cladefs_wasm_bg.wasm";

function b64ToBytes(s: string): Uint8Array {
	const bin = atob(s);
	const out = new Uint8Array(bin.length);
	for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
	return out;
}

function getDataBase() {
	const m = new Map<number, Uint8Array>();
	for (const [idx, b64] of DATA_BLOCKS) m.set(idx, b64ToBytes(b64));
	return new SparseBase(16 * 1024 * 1024, m);
}

let cachedTools: ReturnType<typeof decodeKwsparse> | null = null;
async function getToolsDisk() {
	if (!cachedTools) {
		cachedTools = decodeKwsparse(await gunzipIfNeeded(b64ToBytes(toolsB64)));
	}
	return new BaseDisk(SparseBase.fromKwsparse(cachedTools));
}

export class CladefsTestDO extends DurableObject<{ BUCKET: R2Bucket; CLADEFS_MASTER_KEY: string }> {
	#store: CladefsCellStore | null = null;
	#disk: DoSqliteBlockDevice | null = null;
	#vm: WorkerLinuxVm | null = null;
	#cellId = "0000000000001/0000000000001";
	#token = 1;

	async #openVm(cellId: string, diskId: string, withTemplate: boolean) {
		if (this.#vm) {
			await this.#vm.stop("reboot").catch(() => {});
			this.#vm = null;
		}
		if (this.#store) {
			await this.#store.close().catch(() => {});
			this.#store = null;
		}
		this.#token += 1;
		const store = await CladefsCellStore.openOrCreate({
			wasm: cladefsWasm,
			wasmModule: cladefsWasmMod,
			bucket: this.env.BUCKET as any,
			masterKeysText: this.env.CLADEFS_MASTER_KEY,
			cellId,
			sizeBytes: 16 * 1024 * 1024,
			holder: "1001",
			token: String(this.#token),
		});
		const dataDisk = new DoSqliteBlockDevice({
			sql: this.ctx.storage.sql,
			diskId,
			size: 16 * 1024 * 1024,
			backing: store,
			...(withTemplate ? { base: getDataBase() } : {}),
		});
		const toolsDisk = await getToolsDisk();
		const vm = new WorkerLinuxVm({
			kernel: KERNEL_MODULE,
			staticPrograms: STATIC_PROGRAMS,
			disks: [dataDisk, toolsDisk],
			memoryMiB: 48,
			hotbed: false,
		});
		await vm.boot();
		this.#cellId = cellId;
		this.#store = store;
		this.#disk = dataDisk;
		this.#vm = vm;
	}

	async fetch(req: Request): Promise<Response> {
		const url = new URL(req.url);
		try {
			if (url.pathname === "/boot") {
				const cellId = url.searchParams.get("cell") ?? "0000000000001/0000000000001";
				const diskId = url.searchParams.get("diskId") ?? "disk-1";
				const template = url.searchParams.get("template") !== "0";
				await this.#openVm(cellId, diskId, template);
				return Response.json({ ok: true, cellId: this.#cellId });
			}
			if (url.pathname === "/exec") {
				if (!this.#vm) throw new Error("not booted");
				const { cmd, args } = (await req.json()) as any;
				const r = await this.#vm.exec(cmd, args ?? [], { timeout: 15_000 });
				return Response.json({ code: r.exitCode, stdout: r.stdout, stderr: r.stderr });
			}
			if (url.pathname === "/flush") {
				await this.#vm?.sync(5_000);
				await this.#disk?.flush();
				return Response.json({ ok: true });
			}
			if (url.pathname === "/version-and-fork") {
				const childCell = url.searchParams.get("child") ?? "0000000000001/0000000000002";
				await this.#vm?.sync(5_000);
				await this.#disk?.flush();
				const ver = await this.#store!.makeVersion();
				const forked = await this.#store!.forkVersion(ver.id, childCell);
				return Response.json({ version: ver, forked });
			}
			if (url.pathname === "/inspect-r2") {
				const list = await this.env.BUCKET.list({ limit: 1000 });
				const keys = list.objects.map((o) => o.key).sort();
				const needle = new TextEncoder().encode("cladefs-r2-encrypted-ok");
				let leaked = false;
				for (const o of list.objects) {
					const body = await this.env.BUCKET.get(o.key);
					if (!body) continue;
					const buf = new Uint8Array(await body.arrayBuffer());
					outer: for (let i = 0; i <= buf.length - needle.length; i++) {
						for (let j = 0; j < needle.length; j++) {
							if (buf[i + j] !== needle[j]) continue outer;
						}
						leaked = true;
						break;
					}
				}
				return Response.json({ count: keys.length, keys, leaked });
			}
			if (url.pathname === "/test-memory-cell") {
				const memCell = "0000000000001/0000000000009";
				const store = await CladefsMemorySnapshotStore.openOrCreate({
					wasm: cladefsWasm,
					wasmModule: cladefsWasmMod,
					bucket: this.env.BUCKET as any,
					masterKeysText: this.env.CLADEFS_MASTER_KEY,
					cellId: memCell,
					holder: "2001",
					token: "1",
				});
				const ram = new Uint8Array(256 * 1024);
				for (let i = 0; i < ram.length; i++) ram[i] = (i * 31 + 7) & 0xff;
				const saved = await store.save({ guestRamMiB: 48, pc: 12345 }, ram);
				await store.close();

				// Re-open cold and verify exact round-trip!
				const store2 = await CladefsMemorySnapshotStore.openOrCreate({
					wasm: cladefsWasm,
					wasmModule: cladefsWasmMod,
					bucket: this.env.BUCKET as any,
					masterKeysText: this.env.CLADEFS_MASTER_KEY,
					cellId: memCell,
					holder: "2001",
					token: "2",
				});
				const loaded = await store2.load();
				await store2.close();
				let match = Boolean(loaded && loaded.ram.byteLength === ram.byteLength);
				if (match && loaded) {
					for (let i = 0; i < ram.length; i++) {
						if (loaded.ram[i] !== ram[i]) {
							match = false;
							break;
						}
					}
				}
				return Response.json({ saved, metadata: loaded?.metadata, ramBytes: loaded?.ram.byteLength, match });
			}
			return new Response("not found", { status: 404 });
		} catch (err) {
			return Response.json({ error: err instanceof Error ? err.stack || err.message : String(err) }, { status: 500 });
		}
	}
}

export default {
	async fetch(req: Request, env: { DO: DurableObjectNamespace }) {
		return env.DO.get(env.DO.idFromName("cladefs-e2e")).fetch(req);
	},
};
`;
fs.writeFileSync(path.join(workDir, "worker.ts"), workerEntry);

fs.writeFileSync(
	path.join(workDir, "wrangler.toml"),
	`
name = "rekernel-cladefs-e2e"
main = "worker.ts"
compatibility_date = "2026-04-01"
compatibility_flags = ["nodejs_compat"]

[vars]
CLADEFS_MASTER_KEY = "${testMasterKey}"

[[durable_objects.bindings]]
name = "DO"
class_name = "CladefsTestDO"

[[migrations]]
tag = "v1"
new_sqlite_classes = ["CladefsTestDO"]

[[r2_buckets]]
binding = "BUCKET"
bucket_name = "cladefs-e2e-bucket"

[[rules]]
type = "CompiledWasm"
globs = ["**/*.wasm"]
fallthrough = false
`,
);

const port = 18796;
const proc = spawn(
	"wrangler",
	["dev", "--local", "--port", String(port), "--ip", "127.0.0.1", "--show-interactive-dev-session=false"],
	{ cwd: workDir, stdio: ["ignore", "pipe", "pipe"] },
);

let readyResolve;
const readyP = new Promise((r) => (readyResolve = r));
proc.stdout.on("data", (d) => {
	const s = d.toString();
	process.stdout.write(`[wrangler] ${s}`);
	if (s.includes(`http://127.0.0.1:${port}`) || s.includes("Ready on")) readyResolve();
});
proc.stderr.on("data", (d) => process.stderr.write(`[wrangler:err] ${d.toString()}`));

try {
	await Promise.race([
		readyP,
		new Promise((_, rej) => setTimeout(() => rej(new Error("wrangler startup timeout")), 45_000)),
	]);
	const base = `http://127.0.0.1:${port}`;
	const postJson = async (p, body) => {
		const res = await fetch(`${base}${p}`, {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify(body),
		});
		const j = await res.json();
		if (!res.ok) throw new Error(`${p} failed (${res.status}): ${JSON.stringify(j)}`);
		return j;
	};
	const getJson = async (p) => {
		const res = await fetch(`${base}${p}`);
		const j = await res.json();
		if (!res.ok) throw new Error(`${p} failed (${res.status}): ${JSON.stringify(j)}`);
		return j;
	};

	// 1. Boot Linux 7.4 on CladeFS Kind::Disk cell 1 (formatted with ext4 template)
	console.log("[e2e] 1. Booting Linux 7.4 on CladeFS Kind::Disk cell 1...");
	await getJson("/boot?cell=0000000000001/0000000000001&diskId=disk-cell-1&template=1");

	// 2. Write file in real bash + fork(), flush to CladeFS encrypted segment in R2
	const writeRes = await postJson("/exec", {
		cmd: "/bin/bash",
		args: [
			"-c",
			'echo "cladefs-r2-encrypted-ok" > /home/agent/cladefs_proof.txt && echo "fork:$(echo cladefs | tr a-z A-Z)"',
		],
	});
	console.log("[e2e] 2. bash write:", writeRes);
	assert.equal(writeRes.code, 0);
	assert.equal(writeRes.stdout.trim(), "fork:CLADEFS");

	// 3. Flush ext4 -> CladeFS segment + epoch state, cut version, and O(1) fork into cell 2!
	const vf = await getJson("/version-and-fork?child=0000000000001/0000000000002");
	console.log("[e2e] 3. version + O(1) fork:", JSON.stringify(vf));
	assert.ok(vf.version?.id, "expected version id");
	assert.equal(vf.forked?.cell, "1/2");

	// 4. Inspect raw R2 objects: real CladeFS layout & ZERO plaintext leakage!
	const r2 = await getJson("/inspect-r2");
	console.log("[e2e] 4. R2 CladeFS objects:", r2.count, r2.keys);
	assert.equal(r2.leaked, false, "plaintext leaked into R2 object!");
	assert.ok(r2.keys.includes("metadata.json"), "missing metadata.json");
	assert.ok(r2.keys.some((k) => k.endsWith("/kek")), "missing tenant KEK");
	assert.ok(r2.keys.some((k) => k.includes("/seg/")), "missing CladeFS segment");
	assert.ok(r2.keys.some((k) => k.includes("/state/")), "missing format-40 epoch state");
	assert.ok(r2.keys.some((k) => k.includes("/ckpt/")), "missing version checkpoint");
	assert.ok(r2.keys.some((k) => k.includes("/refs/")), "missing fork reference");

	// 5. Boot a BRAND NEW Linux 7.4 VM on FORKED cell 2 with a COLD DO SQLite cache (no template)!
	console.log("[e2e] 5. Booting fresh Linux 7.4 VM on FORKED CladeFS cell 2 (cold SQLite cache)...");
	await getJson("/boot?cell=0000000000001/0000000000002&diskId=disk-cell-2-cold&template=0");
	const readRes = await postJson("/exec", {
		cmd: "/bin/bash",
		args: ["-c", "cat /home/agent/cladefs_proof.txt"],
	});
	console.log("[e2e] 5. read from forked CladeFS cell:", readRes);
	assert.equal(readRes.code, 0);
	assert.equal(readRes.stdout.trim(), "cladefs-r2-encrypted-ok");

	// 6. Test CladeFS Kind::Memory snapshot cell round-trip in R2!
	const mem = await getJson("/test-memory-cell");
	console.log("[e2e] 6. Kind::Memory KernelSnapshot cell:", JSON.stringify(mem));
	assert.equal(mem.match, true);
	assert.equal(mem.ramBytes, 256 * 1024);
	assert.equal(mem.metadata.guestRamMiB, 48);

	console.log("\n=== CLADEFS KIND::DISK + O(1) FORK + ENCRYPTION + KIND::MEMORY WORKERD E2E PASSED ===");
} finally {
	proc.kill("SIGTERM");
	await new Promise((r) => setTimeout(r, 400));
	try {
		fs.rmSync(workDir, { recursive: true, force: true });
	} catch {}
}
