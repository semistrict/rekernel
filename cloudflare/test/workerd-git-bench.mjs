#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Times git on a large repository in a Worker guest: 48 MiB of memory, a 32 GiB ext4 disk on a Durable Object's
// SQLite and R2, swap in that SQLite, and git's transport on the host. It needs `wrangler`, `mke2fs` and `git` on the PATH.
//
// Usage: node cloudflare/test/workerd-git-bench.mjs <workerGuest-dir> <bare-repository> <steps.json>
//   steps.json: [["name", "shell command in the guest"], ...]; $REPOSITORY is the URL of the repository.
//   MEMORY_MIB and SWAP_MIB are the guest's, 48 and 512 if not given.

import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const [guestDir, bareRepository, stepsFile] = process.argv.slice(2);
if (!stepsFile) {
	console.error("usage: node cloudflare/test/workerd-git-bench.mjs <workerGuest-dir> <bare-repository> <steps.json>");
	process.exit(2);
}
const steps = JSON.parse(fs.readFileSync(stepsFile, "utf8"));
const DISK_BYTES = 32 * 1024 ** 3;
const MEMORY_MIB = Number(process.env.MEMORY_MIB ?? 48);
const SWAP_MIB = Number(process.env.SWAP_MIB ?? 512);
const workDir = fs.mkdtempSync(path.join(os.tmpdir(), "rekernel-git-bench-"));

/** Serves the bare repository with git's own CGI program. */
function serveRepository() {
	const server = http.createServer((req, res) => {
		const url = new URL(req.url, "http://localhost");
		const cgi = spawn("git", ["http-backend"], {
			env: {
				...process.env,
				GIT_PROJECT_ROOT: path.dirname(path.resolve(bareRepository)),
				GIT_HTTP_EXPORT_ALL: "1",
				GIT_PROTOCOL: req.headers["git-protocol"] ?? "",
				PATH_INFO: url.pathname,
				QUERY_STRING: url.search.slice(1),
				REQUEST_METHOD: req.method,
				CONTENT_TYPE: req.headers["content-type"] ?? "",
				...(req.headers["content-length"] ? { CONTENT_LENGTH: req.headers["content-length"] } : {}),
				...(req.headers["content-encoding"] ? { HTTP_CONTENT_ENCODING: req.headers["content-encoding"] } : {}),
			},
			stdio: ["pipe", "pipe", "inherit"],
		});
		req.pipe(cgi.stdin);
		let head = Buffer.alloc(0);
		cgi.stdout.on("data", function onHead(chunk) {
			head = Buffer.concat([head, chunk]);
			const end = head.indexOf("\r\n\r\n");
			if (end < 0) return;
			cgi.stdout.off("data", onHead);
			for (const line of head.subarray(0, end).toString().split("\r\n")) {
				const [name, value] = line.split(/: (.*)/s);
				if (name === "Status") res.statusCode = Number.parseInt(value, 10);
				else res.setHeader(name, value);
			}
			res.write(head.subarray(end + 4));
			cgi.stdout.pipe(res);
		});
	});
	return new Promise((resolve) => server.listen(0, "127.0.0.1", () => resolve(server)));
}

/** The blocks of a new file system that are not zero. */
function diskTemplate() {
	const image = path.join(workDir, "data.img");
	fs.writeFileSync(image, "");
	fs.truncateSync(image, DISK_BYTES);
	execFileSync("mke2fs", ["-q", "-F", "-t", "ext4", "-b", "4096", "-m", "0", "-L", "rkdata", "-O", "^metadata_csum,^orphan_file", "-E", "nodiscard", image]);
	// Only what is allocated: reading 32 GiB of holes takes long.
	const extents = execFileSync("python3", ["-c", `
import os, sys
fd = os.open(sys.argv[1], os.O_RDONLY); size = os.fstat(fd).st_size; at = 0
while at < size:
    try: at = os.lseek(fd, at, os.SEEK_DATA)
    except OSError: break
    end = os.lseek(fd, at, os.SEEK_HOLE); print(at, end); at = end
`, image], { encoding: "utf8" }).trim().split("\n").map((line) => line.split(" ").map(Number));
	const fd = fs.openSync(image, "r");
	const blocks = [];
	for (const [start, end] of extents) {
		for (let at = start; at < end; at += 4096) {
			const block = Buffer.alloc(4096);
			fs.readSync(fd, block, 0, 4096, at);
			if (block.some((byte) => byte !== 0)) blocks.push([at / 4096, block.toString("base64")]);
		}
	}
	fs.closeSync(fd);
	fs.unlinkSync(image);
	return blocks;
}

fs.cpSync(guestDir, path.join(workDir, "guest"), { recursive: true, dereference: true });
// What comes from a Nix store is read-only, its directories too.
execFileSync("chmod", ["-R", "u+w", workDir]);
fs.writeFileSync(
	path.join(workDir, "tools.ts"),
	`export default ${JSON.stringify(fs.readFileSync(path.join(guestDir, "tools.kwsparse.gz")).toString("base64"))};\n`,
);
const template = diskTemplate();
console.log(`[bench] the 32 GiB template has ${template.length} blocks`);
fs.writeFileSync(path.join(workDir, "template.ts"), `export const BLOCKS: Array<[number, string]> = ${JSON.stringify(template)};\n`);

fs.writeFileSync(path.join(workDir, "worker.ts"), `
import { DurableObject } from "cloudflare:workers";
import { DoSqliteBlockDevice, R2ChunkStore, SqliteSwapDevice, WorkerLinuxVm } from ${JSON.stringify(path.join(repoRoot, "cloudflare/src/index.ts"))};
import { BaseDisk, SparseBase, gunzipIfNeeded, decodeKwsparse } from ${JSON.stringify(path.join(repoRoot, "unkernel/js/core/index.ts"))};
import { KERNEL_MODULE, STATIC_PROGRAMS } from "./guest/manifest.ts";
import tools from "./tools.ts";
import { BLOCKS } from "./template.ts";

const bytes = (text: string) => Uint8Array.from(atob(text), (c) => c.charCodeAt(0));

/** Counts what the disk asks of R2. */
class CountingStore {
	readonly id: string;
	gets = 0; puts = 0;
	constructor(readonly inner: R2ChunkStore) { this.id = inner.id; }
	getChunk(index: number) { this.gets++; return this.inner.getChunk(index); }
	putChunk(index: number, chunk: Uint8Array) { this.puts++; return this.inner.putChunk(index, chunk); }
	deleteChunk(index: number) { return this.inner.deleteChunk(index); }
}

export class Bench extends DurableObject<{ BUCKET: R2Bucket }> {
	#vm?: WorkerLinuxVm;
	#disk?: DoSqliteBlockDevice;
	#store = new CountingStore(new R2ChunkStore(this.env.BUCKET, "bench"));

	async #start() {
		if (this.#vm) return this.#vm;
		this.#disk = new DoSqliteBlockDevice({
			sql: this.ctx.storage.sql, diskId: "data", size: ${DISK_BYTES}, deferBackingFlush: true, backing: this.#store,
			base: new SparseBase(${DISK_BYTES}, new Map(BLOCKS.map(([at, data]) => [at, bytes(data)]))),
		});
		const vm = new WorkerLinuxVm({
			kernel: KERNEL_MODULE, staticPrograms: STATIC_PROGRAMS, memoryMiB: ${MEMORY_MIB}, hotbed: false,
			swap: ${SWAP_MIB} ? new SqliteSwapDevice({ sql: this.ctx.storage.sql, size: ${SWAP_MIB} * 2 ** 20 }) : undefined,
			disks: [this.#disk, new BaseDisk(SparseBase.fromKwsparse(decodeKwsparse(await gunzipIfNeeded(bytes(tools)))))],
		});
		await vm.boot();
		return (this.#vm = vm);
	}

	async fetch(req: Request) {
		const { action, command, env } = await req.json() as any;
		try {
			const vm = await this.#start();
			let result = {};
			if (action === "exec") {
				const r = await vm.exec("/bin/bash", ["-ec", command], { env, timeout: 1_800_000 });
				result = { code: r.exitCode, stdout: r.stdout, stderr: r.stderr };
			} else {
				await vm.sync(60_000);
				await this.#disk!.flushBacking();
				if (action === "restart") {
					await vm.stop("reboot");
					this.#vm = undefined;
					// As on another machine after a fork: nothing is in the cache.
					this.ctx.storage.sql.exec("DELETE FROM rk_blk_blocks");
				}
			}
			const { gets, puts } = this.#store;
			this.#store.gets = this.#store.puts = 0;
			return Response.json({ ...result, gets, puts, sqliteMiB: Math.round(this.ctx.storage.sql.databaseSize / 2 ** 20), console: vm.consoleText.slice(-3000) });
		} catch (error: any) {
			return Response.json({ code: -1, stdout: "", stderr: String(error?.stack ?? error), console: this.#vm?.consoleText.slice(-3000) });
		}
	}
}

export default {
	fetch: (req: Request, env: any) => env.BENCH.get(env.BENCH.idFromName("bench")).fetch(req),
};
`);
fs.writeFileSync(path.join(workDir, "wrangler.jsonc"), JSON.stringify({
	name: "rekernel-git-bench",
	main: "worker.ts",
	compatibility_date: "2026-11-25",
	durable_objects: { bindings: [{ name: "BENCH", class_name: "Bench" }] },
	migrations: [{ tag: "v1", new_sqlite_classes: ["Bench"] }],
	r2_buckets: [{ binding: "BUCKET", bucket_name: "bench" }],
}));

const server = await serveRepository();
const repositoryUrl = `http://127.0.0.1:${server.address().port}/${path.basename(path.resolve(bareRepository))}`;
const port = 18000 + (process.pid % 1000);
const wrangler = spawn("wrangler", ["dev", "--port", String(port), "--inspector-port", String(port + 1000), "--local", "--show-interactive-dev-session=false"], {
	cwd: workDir,
	stdio: ["ignore", "pipe", "pipe"],
	// A group of its own, for it does not end workerd when it ends.
	detached: true,
	env: { ...process.env, WRANGLER_SEND_METRICS: "false" },
});
let log = "";
const ready = new Promise((resolve, reject) => {
	const onData = (data) => {
		log += data;
		if (log.includes(`http://localhost:${port}`)) resolve();
	};
	wrangler.stdout.on("data", onData);
	wrangler.stderr.on("data", onData);
	wrangler.on("exit", (code) => reject(new Error(`wrangler ended with ${code}:\n${log}`)));
});

const call = (body) =>
	// fetch() gives up on an answer after five minutes.
	new Promise((resolve, reject) => {
		const req = http.request({ host: "127.0.0.1", port, method: "POST" }, (res) => {
			let text = "";
			res.on("data", (data) => (text += data));
			res.on("end", () => {
				try {
					resolve(JSON.parse(text));
				} catch {
					reject(new Error(text.slice(0, 2000)));
				}
			});
		});
		req.on("error", reject);
		req.end(JSON.stringify({ ...body, env: { REPOSITORY: repositoryUrl, HOME: "/home/agent" } }));
	});

try {
	await ready;
	for (const [name, command] of steps) {
		const action = command === "flush" || command === "restart" ? command : "exec";
		const started = performance.now();
		const r = await call({ action, command });
		const seconds = ((performance.now() - started) / 1000).toFixed(1);
		console.log(`\n## ${name}: ${seconds}s, exit ${r.code ?? 0}, R2 ${r.gets} gets ${r.puts} puts, SQLite ${r.sqliteMiB} MiB`);
		if (r.stdout) console.log(r.stdout.trimEnd().slice(-6000));
		if (r.stderr) console.log(r.stderr.replace(/[^\n]*\r(?!\n)/g, "").trimEnd().slice(-1500));
		if (r.code) {
			console.log(`console:\n${r.console}`);
			process.exitCode = 1;
			break;
		}
	}
} catch (error) {
	console.error(error, log.slice(-3000));
	process.exitCode = 1;
} finally {
	process.kill(-wrangler.pid, "SIGKILL");
	fs.rmSync(workDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
	process.exit();
}
