// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Real Linux 7.3 builder execution for Rekernelfile RUN instructions via
// unkernel's Node wasm64 runtime + sparse in-memory kwblk status/export disks.

import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { diffRootfs, type LayerDelta, RootfsOverlay } from "./cpio.ts";

export interface RunExecutionRequest {
	overlay: RootfsOverlay;
	command: string;
	env: Record<string, string>;
	workdir: string;
}

export interface RunExecutionResult {
	delta: LayerDelta;
	output: string;
	elapsedMs: number;
}

export interface RunExecutor {
	executeRun(req: RunExecutionRequest): Promise<RunExecutionResult>;
}

export interface UnkernelRunnerOptions {
	kernelWasm: string;
	memoryMiB?: number;
	exportCapacityMiB?: number;
	timeoutMs?: number;
}

interface UnkernelBlockDevice {
	size: number;
	blockSize?: number;
	flags?: number;
	read(off: number, views: Uint8Array[]): void;
	write(off: number, views: Uint8Array[]): void;
	flush?(): void;
}

interface UnkernelInstance {
	onOutput(cb: (chunk: Uint8Array) => void): () => void;
	exited: Promise<{ code: number; reason: string; kind: string }>;
	terminate?(): void;
}

interface UnkernelNodeModule {
	F_FLUSH: number;
	loadKernelModule(src: string): Promise<WebAssembly.Module>;
	createKernel(opts: {
		kernel: WebAssembly.Module | string;
		initrd: Uint8Array;
		cmdline: string;
		memoryMiB?: number;
		disks?: UnkernelBlockDevice[];
	}): Promise<UnkernelInstance>;
}

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..");
const unkernelNodeTs = path.join(repoRoot, "unkernel/js/node.ts");

const RUN_INIT_PATH = ".rekernel-run-init";
const RUN_CMD_PATH = ".rekernel-run-cmd";
const STATUS_MAGIC = "REKERNEL_RUN_V1";

/** Virtual mounts and builder helper paths excluded from rootfs layer deltas. */
export const BUILDER_IGNORED_PATHS: readonly string[] = [
	"dev",
	"proc",
	"sys",
	RUN_INIT_PATH,
	RUN_CMD_PATH,
];

const CHUNK_SIZE = 64 * 1024;

/**
 * Sparse in-memory kwblk device: allocates 64 KiB chunks lazily on write,
 * allowing large virtual capacities (e.g. 512 MiB) with near-zero idle RAM.
 */
export class MemoryBlockDevice implements UnkernelBlockDevice {
	readonly size: number;
	readonly blockSize = 512;
	readonly flags: number;
	#chunks = new Map<number, Uint8Array>();
	#maxWritten = 0;

	constructor(sizeBytes: number, flushFlag: number) {
		this.size = Math.max(4096, sizeBytes & ~511);
		this.flags = flushFlag;
	}

	get maxWritten(): number {
		return this.#maxWritten;
	}

	read(off: number, views: Uint8Array[]): void {
		let pos = off;
		for (const view of views) {
			let done = 0;
			while (done < view.length) {
				const chunkIdx = Math.floor(pos / CHUNK_SIZE);
				const chunkOff = pos - chunkIdx * CHUNK_SIZE;
				const take = Math.min(view.length - done, CHUNK_SIZE - chunkOff);
				const chunk = this.#chunks.get(chunkIdx);
				if (chunk) {
					view.set(chunk.subarray(chunkOff, chunkOff + take), done);
				} else {
					view.fill(0, done, done + take);
				}
				done += take;
				pos += take;
			}
		}
	}

	write(off: number, views: Uint8Array[]): void {
		let pos = off;
		for (const view of views) {
			let done = 0;
			while (done < view.length) {
				const chunkIdx = Math.floor(pos / CHUNK_SIZE);
				const chunkOff = pos - chunkIdx * CHUNK_SIZE;
				const take = Math.min(view.length - done, CHUNK_SIZE - chunkOff);
				let chunk = this.#chunks.get(chunkIdx);
				if (!chunk) {
					chunk = new Uint8Array(CHUNK_SIZE);
					this.#chunks.set(chunkIdx, chunk);
				}
				chunk.set(view.subarray(done, done + take), chunkOff);
				done += take;
				pos += take;
			}
		}
		if (pos > this.#maxWritten) this.#maxWritten = pos;
	}

	flush(): void {
		// In-memory writes are immediately durable.
	}

	toUint8Array(length = this.#maxWritten): Uint8Array {
		const outLen = Math.min(length, this.size);
		const out = new Uint8Array(outLen);
		let pos = 0;
		while (pos < outLen) {
			const chunkIdx = Math.floor(pos / CHUNK_SIZE);
			const chunkOff = pos - chunkIdx * CHUNK_SIZE;
			const take = Math.min(outLen - pos, CHUNK_SIZE - chunkOff);
			const chunk = this.#chunks.get(chunkIdx);
			if (chunk) {
				out.set(chunk.subarray(chunkOff, chunkOff + take), pos);
			}
			pos += take;
		}
		return out;
	}
}

function shSingleQuote(s: string): string {
	return `'${s.replace(/'/g, `'\\''`)}'`;
}

function tryParseExecForm(command: string): string[] | undefined {
	const trimmed = command.trim();
	if (!trimmed.startsWith("[")) return undefined;
	try {
		const parsed: unknown = JSON.parse(trimmed);
		if (Array.isArray(parsed) && parsed.length > 0 && parsed.every((x) => typeof x === "string")) {
			return parsed;
		}
	} catch {
		// Shell form command starting with '[' (e.g. `[ -f /etc/foo ] && ...`).
	}
	return undefined;
}

function buildRunCmdScript(command: string): string {
	const execArgs = tryParseExecForm(command);
	if (execArgs) {
		return `#!/bin/sh\nexec ${execArgs.map(shSingleQuote).join(" ")}\n`;
	}
	return `#!/bin/sh\n${command}\n`;
}

function buildBuilderInitScript(env: Record<string, string>, workdir: string): string {
	const envLines = Object.entries(env)
		.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
		.map(([k, v]) => `export ${k}=${shSingleQuote(v)}`);

	const normWorkdir = workdir && workdir.startsWith("/") ? workdir : `/${workdir || ""}`;
	const workdirLines = normWorkdir !== "/"
		? [`mkdir -p ${shSingleQuote(normWorkdir)}`, `cd ${shSingleQuote(normWorkdir)}`]
		: ["cd /"];

	return [
		"#!/bin/sh",
		"export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
		"mkdir -p /proc /sys /dev",
		"mount -t devtmpfs devtmpfs /dev 2>/dev/null || true",
		"mount -t proc proc /proc 2>/dev/null || true",
		"mount -t sysfs sysfs /sys 2>/dev/null || true",
		...envLines,
		...workdirLines,
		`/bin/sh /${RUN_CMD_PATH}`,
		"rc=$?",
		'if [ "$rc" -ne 0 ]; then',
		`  printf '${STATUS_MAGIC}\\nEXIT=%s\\nEXPORT=0\\n' "$rc" > /dev/wda`,
		"  sync",
		"  exec poweroff -f",
		"fi",
		"cd /",
		"if [ ! -b /dev/wdb ]; then",
		"  mkdir -p /dev",
		"  mount -t devtmpfs devtmpfs /dev 2>/dev/null || true",
		"fi",
		`find . -xdev \\( -path ./proc -o -path ./sys -o -path ./dev -o -path ./${RUN_INIT_PATH} -o -path ./${RUN_CMD_PATH} \\) -prune -o -print > /dev/.rekernel-files`,
		"find_rc=$?",
		'if [ "$find_rc" -eq 0 ]; then',
		"  cpio -o -H newc < /dev/.rekernel-files > /dev/wdb 2>/dev/null",
		"  export_rc=$?",
		"else",
		"  export_rc=$find_rc",
		"fi",
		`printf '${STATUS_MAGIC}\\nEXIT=0\\nEXPORT=%s\\n' "$export_rc" > /dev/wda`,
		"sync",
		"exec poweroff -f",
		"",
	].join("\n");
}

function parseStatusDisk(raw: Uint8Array): { exitCode: number; exportCode: number } | undefined {
	let end = raw.indexOf(0);
	if (end === -1) end = raw.length;
	const text = new TextDecoder().decode(raw.subarray(0, end)).trim();
	const lines = text.split(/\r?\n/);
	if (lines[0] !== STATUS_MAGIC) return undefined;
	let exitCode: number | undefined;
	let exportCode: number | undefined;
	for (const line of lines.slice(1)) {
		if (line.startsWith("EXIT=")) exitCode = Number.parseInt(line.slice(5), 10);
		else if (line.startsWith("EXPORT=")) exportCode = Number.parseInt(line.slice(7), 10);
	}
	if (exitCode === undefined || Number.isNaN(exitCode) || exportCode === undefined || Number.isNaN(exportCode)) {
		return undefined;
	}
	return { exitCode, exportCode };
}

export class UnkernelBuilderRunner implements RunExecutor {
	readonly #kernelWasm: string;
	readonly #memoryMiB: number;
	readonly #exportCapacityBytes: number;
	readonly #timeoutMs: number;
	#unkernelMod?: Promise<UnkernelNodeModule>;
	#compiledKernel?: Promise<WebAssembly.Module>;

	constructor(opts: UnkernelRunnerOptions) {
		this.#kernelWasm = path.resolve(opts.kernelWasm);
		this.#memoryMiB = opts.memoryMiB ?? 128;
		this.#exportCapacityBytes = (opts.exportCapacityMiB ?? 512) * 1024 * 1024;
		this.#timeoutMs = opts.timeoutMs ?? 5 * 60 * 1000;
	}

	async #loadRuntime(): Promise<{ mod: UnkernelNodeModule; kernel: WebAssembly.Module }> {
		if (!this.#unkernelMod) {
			this.#unkernelMod = import(pathToFileURL(unkernelNodeTs).href) as Promise<UnkernelNodeModule>;
		}
		const mod = await this.#unkernelMod;
		if (!this.#compiledKernel) {
			this.#compiledKernel = mod.loadKernelModule(this.#kernelWasm);
		}
		const kernel = await this.#compiledKernel;
		return { mod, kernel };
	}

	async executeRun(req: RunExecutionRequest): Promise<RunExecutionResult> {
		const t0 = performance.now();
		const { mod, kernel } = await this.#loadRuntime();

		// Clone overlay so builder helper scripts never leak into the caller's overlay.
		const builderOverlay = req.overlay.clone();
		builderOverlay.addFile(RUN_CMD_PATH, buildRunCmdScript(req.command), 0o755);
		builderOverlay.addFile(RUN_INIT_PATH, buildBuilderInitScript(req.env, req.workdir), 0o755);

		const initrdBytes = builderOverlay.toCpio();
		const statusDisk = new MemoryBlockDevice(4096, mod.F_FLUSH);
		const exportDisk = new MemoryBlockDevice(this.#exportCapacityBytes, mod.F_FLUSH);

		const vm = await mod.createKernel({
			kernel,
			initrd: initrdBytes,
			cmdline: `console=hvc0 quiet rdinit=/${RUN_INIT_PATH}`,
			memoryMiB: this.#memoryMiB,
			disks: [statusDisk, exportDisk],
		});

		const dec = new TextDecoder();
		let output = "";
		const unsub = vm.onOutput((chunk) => {
			output += dec.decode(chunk, { stream: true });
		});

		let timer: ReturnType<typeof setTimeout> | undefined;
		try {
			const timeoutPromise = new Promise<never>((_, reject) => {
				timer = setTimeout(() => {
					try {
						vm.terminate?.();
					} catch {
						// best effort
					}
					reject(new Error(`RUN timed out after ${this.#timeoutMs}ms: ${req.command}`));
				}, this.#timeoutMs);
			});
			await Promise.race([vm.exited, timeoutPromise]);
		} finally {
			if (timer) clearTimeout(timer);
			unsub();
			output += dec.decode();
		}

		const status = parseStatusDisk(statusDisk.toUint8Array());
		if (!status) {
			throw new Error(
				`RUN builder kernel exited without writing status for: ${req.command}\n--- guest output ---\n${output.trim()}`,
			);
		}
		if (status.exitCode !== 0) {
			throw new Error(
				`RUN command failed (exit ${status.exitCode}): ${req.command}\n--- guest output ---\n${output.trim()}`,
			);
		}
		if (status.exportCode !== 0) {
			throw new Error(
				`RUN rootfs export failed (exit ${status.exportCode}) after: ${req.command}\n--- guest output ---\n${output.trim()}`,
			);
		}
		if (exportDisk.maxWritten === 0) {
			throw new Error(`RUN rootfs export produced empty archive after: ${req.command}`);
		}

		const afterOverlay = new RootfsOverlay();
		afterOverlay.loadBase(exportDisk.toUint8Array());
		if (afterOverlay.size === 0) {
			throw new Error(`RUN rootfs export contained zero entries after: ${req.command}`);
		}

		const delta = diffRootfs(req.overlay, afterOverlay, BUILDER_IGNORED_PATHS);
		return {
			delta,
			output,
			elapsedMs: Math.round(performance.now() - t0),
		};
	}
}
