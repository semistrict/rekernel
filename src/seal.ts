// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Seal a Rekernelfile + Linux 7.3 kernel into a single multicall native binary
// (or static C library) via unkernel's wasm2c AOT pipeline, with optional
// Wizer-style post-boot snapshot baking + whole-module kernel DCE.

import { execFileSync, spawn } from "node:child_process";
import {
	chmodSync,
	copyFileSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readdirSync,
	readFileSync,
	rmSync,
	statSync,
	writeFileSync,
} from "node:fs";
import { cpus, tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import {
	computeBaseLayerKey,
	computeLayerKey,
	hashCanonicalEnv,
	hashCopyInputs,
	LayerCache,
	sha256Bytes,
	sha256Tuple,
} from "./cache.ts";
import { diffRootfs, RootfsOverlay } from "./cpio.ts";
import { loadRekernelfile, type RekernelSpec } from "./dockerfile.ts";
import { fuseUnikernel, type FuseResult, type ProgramInput } from "./fuse.ts";
import { type NativeSmpApp, type NativeSmpArch, sealNativeSmp } from "./native-smp.ts";
import { type RunExecutor, UnkernelBuilderRunner } from "./runner.ts";
import {
	capturePostBootSnapshot,
	encodeSnapshotBlob,
	optimizeSnapshotWasm,
} from "./snapshot.ts";

export interface LayerBuildRecord {
	index: number;
	kind: "env" | "workdir" | "copy" | "run";
	instruction: string;
	key: string;
	cached: boolean;
	upserts: number;
	deletes: number;
	elapsedMs: number;
}

export interface BuildLayersOptions {
	spec: RekernelSpec;
	contextDir: string;
	kernelWasm: string;
	baseInitrd: string;
	cacheDir?: string;
	noCache?: boolean;
	runner?: RunExecutor;
	kernelWasmBytes?: Uint8Array;
	baseInitrdBytes?: Uint8Array;
}

export interface BuildLayersResult {
	overlay: RootfsOverlay;
	finalLayerKey: string;
	layers: LayerBuildRecord[];
	cacheHits: number;
	cacheMisses: number;
	runsExecuted: number;
	elapsedMs: number;
}

export interface SealOptions {
	contextDir: string;
	file?: string;
	output: string;
	kernelWasm?: string;
	baseInitrd?: string;
	cacheDir?: string;
	noCache?: boolean;
	runner?: RunExecutor;
	/** Optional multicall programs to fuse directly into CONFIG_KW_UNIKERNEL. */
	programs?: Record<string, ProgramInput>;
	/** Optional layer/rootfs directory containing bitcode-embedded binaries (`rekernel-cc`). */
	bitcodeLayerDir?: string;
	/** Path to CONFIG_KW_UNIKERNEL link kit (`kernel/` + `sysroot/`) or native-SMP kit (`--mode fast`). */
	kitDir?: string;
	/** Optional compiled-in C/bitcode apps for `--mode fast`. */
	apps?: NativeSmpApp[];
	/** Target architecture override for `--mode fast` (default: host). */
	arch?: NativeSmpArch;
	/** Optional kernel LLVM bitcode (`vmlinux.bc`) for cross-kernel ThinLTO. */
	vmlinuxBc?: string;
	/** Enable closed-world syscall pruning in fused mode (default: true). */
	pruneSyscalls?: boolean;
	forcePruneSyscalls?: boolean;
	keepSyscalls?: number[];
	emitPrunedSyscallTable?: string;
	/** Enable/disable Binaryen `wasm-opt` (boolean) or pass path to `wasm-opt` binary (string). */
	wasmOpt?: boolean | string;
	wasmOptBin?: string;
	emitWasm?: string;
	wasmOnly?: boolean;
	mode?: "sandbox" | "fast";
	lib?: boolean;
	pgo?: boolean;
	lto?: boolean;
	snapshot?: boolean;
	warmup?: string;
	strip?: boolean;
	opt?: "O0" | "O1" | "O2" | "O3";
	shards?: number;
	wasm2c?: string;
	cc?: string;
}

export interface SnapshotSealStats {
	captureMs: number;
	dceMs: number;
	origFuncs: number;
	dceFuncs: number;
	origWasmBytes: number;
	dceWasmBytes: number;
	numSpans: number;
	nonZeroPages: number;
	rawMemoryBytes: number;
	snapshotBlobBytes: number;
}

export interface SealResult {
	outputPath: string;
	headerPath?: string;
	mode: "sandbox" | "fast";
	binaryBytes: number;
	initrdBytes: number;
	rootfsEntries: number;
	pgoUsed: boolean;
	snapshotUsed: boolean;
	snapshotStats?: SnapshotSealStats;
	layers: LayerBuildRecord[];
	cacheHits: number;
	cacheMisses: number;
	runsExecuted: number;
	layerElapsedMs: number;
	elapsedMs: number;
	fusion?: FuseResult;
}

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..");
const unkernelRoot = path.join(repoRoot, "unkernel");
const unkernelNativeTs = path.join(unkernelRoot, "unikernel/tools/native.ts");
const wabtDir = path.join(unkernelRoot, "unikernel/wabt");
const wabtBuildDir = path.join(unkernelRoot, "vendor/build/wabt");
const unkernelIncludeDir = path.join(unkernelRoot, "unikernel/include");
const unkernelPublicHeader = path.join(unkernelIncludeDir, "unkernel_w2c.h");
const snapshotHostSrc = path.join(repoRoot, "runtime/rekernel-snapshot-host.c");

function uleb(n: number): Uint8Array {
	const out: number[] = [];
	do {
		let b = n & 0x7f;
		n = Math.floor(n / 128);
		if (n) b |= 0x80;
		out.push(b);
	} while (n);
	return Uint8Array.from(out);
}

function customSection(name: string, payload: Uint8Array): Uint8Array {
	const nm = new TextEncoder().encode(name);
	const bodyLen = uleb(nm.length).length + nm.length + payload.length;
	const sizeBytes = uleb(bodyLen);
	const nmLenBytes = uleb(nm.length);
	const out = new Uint8Array(1 + sizeBytes.length + nmLenBytes.length + nm.length + payload.length);
	let p = 0;
	out[p++] = 0;
	out.set(sizeBytes, p); p += sizeBytes.length;
	out.set(nmLenBytes, p); p += nmLenBytes.length;
	out.set(nm, p); p += nm.length;
	out.set(payload, p);
	return out;
}

function attachUnkernelSections(
	vmlinuxBytes: Uint8Array,
	initrd: Uint8Array,
	cmdline: string,
	memoryMiB: number,
): Uint8Array {
	const enc = new TextEncoder();
	const meta = enc.encode(JSON.stringify({ version: 1, name: "rekernel", memoryMiB, cmdline }));
	const sections = [
		vmlinuxBytes,
		customSection("unkernel.initrd", initrd),
		customSection("unkernel.cmdline", enc.encode(cmdline)),
		customSection("unkernel.unikernel", meta),
	];
	let total = 0;
	for (const s of sections) total += s.length;
	const out = new Uint8Array(total);
	let off = 0;
	for (const s of sections) {
		out.set(s, off);
		off += s.length;
	}
	return out;
}

function shSingleQuote(s: string): string {
	return `'${s.replace(/'/g, `'\\''`)}'`;
}

function resolveCopyDest(dest: string, workdir: string): string {
	if (dest.startsWith("/")) return dest;
	const trailingSlash = dest.endsWith("/") || dest === "." || dest === "./";
	const resolved = path.posix.resolve(workdir, dest);
	if (trailingSlash && !resolved.endsWith("/")) return `${resolved}/`;
	return resolved;
}

/**
 * Execute all Rekernelfile build steps (ENV, WORKDIR, COPY, RUN) in order with
 * content-addressed layer caching under `.rekernel/cache/`.
 */
export async function buildRootfsLayers(opts: BuildLayersOptions): Promise<BuildLayersResult> {
	const tTotal = performance.now();
	const contextDir = path.resolve(opts.contextDir);
	const baseInitrdBytes = opts.baseInitrdBytes ?? new Uint8Array(readFileSync(opts.baseInitrd));
	const kernelWasmBytes = opts.kernelWasmBytes ?? new Uint8Array(readFileSync(opts.kernelWasm));

	const baseInitrdHash = sha256Bytes(baseInitrdBytes);
	const kernelHash = sha256Bytes(kernelWasmBytes);

	const overlay = new RootfsOverlay();
	overlay.loadBase(baseInitrdBytes);

	const cacheDir = opts.cacheDir
		? path.resolve(opts.cacheDir)
		: path.join(contextDir, ".rekernel", "cache");
	const cache = new LayerCache(cacheDir);
	const runner = opts.runner ?? new UnkernelBuilderRunner({
		kernelWasm: opts.kernelWasm,
		memoryMiB: opts.spec.memoryMiB,
	});

	let parentKey = computeBaseLayerKey(baseInitrdHash, opts.spec.from);
	const activeEnv: Record<string, string> = {};
	let activeWorkdir = "/";
	const layers: LayerBuildRecord[] = [];
	let cacheHits = 0;
	let cacheMisses = 0;
	let runsExecuted = 0;

	for (let i = 0; i < opts.spec.steps.length; i++) {
		const step = opts.spec.steps[i]!;
		const tStep = performance.now();

		if (step.kind === "env") {
			Object.assign(activeEnv, step.env);
			const envDesc = Object.keys(step.env)
				.sort()
				.map((k) => `${k}=${step.env[k] ?? ""}`)
				.join(" ");
			const instruction = `ENV ${envDesc}`;
			const key = computeLayerKey(parentKey, instruction, hashCanonicalEnv(step.env));
			parentKey = key;
			layers.push({
				index: i,
				kind: "env",
				instruction,
				key,
				cached: true,
				upserts: 0,
				deletes: 0,
				elapsedMs: Math.round(performance.now() - tStep),
			});
			continue;
		}

		if (step.kind === "workdir") {
			activeWorkdir = step.dir;
			overlay.ensureDir(step.dir);
			const instruction = `WORKDIR ${step.dir}`;
			const key = computeLayerKey(parentKey, instruction, "");
			parentKey = key;
			layers.push({
				index: i,
				kind: "workdir",
				instruction,
				key,
				cached: true,
				upserts: 0,
				deletes: 0,
				elapsedMs: Math.round(performance.now() - tStep),
			});
			continue;
		}

		if (step.kind === "copy") {
			const resolvedDest = resolveCopyDest(step.dest, activeWorkdir);
			const instruction = `COPY ${step.sources.join(" ")} ${resolvedDest}`;
			const inputHash = hashCopyInputs(contextDir, step.sources);
			const key = computeLayerKey(parentKey, instruction, inputHash);

			const cachedDelta = opts.noCache ? undefined : cache.get(key);
			if (cachedDelta) {
				overlay.applyDelta(cachedDelta);
				cacheHits++;
				layers.push({
					index: i,
					kind: "copy",
					instruction,
					key,
					cached: true,
					upserts: cachedDelta.upserts.length,
					deletes: cachedDelta.deletes.length,
					elapsedMs: Math.round(performance.now() - tStep),
				});
			} else {
				const before = overlay.clone();
				for (const srcRel of step.sources) {
					const srcAbs = path.resolve(contextDir, srcRel);
					if (!existsSync(srcAbs)) {
						throw new Error(`COPY source not found: ${srcAbs}`);
					}
					overlay.copyHostPath(srcAbs, resolvedDest);
				}
				const delta = diffRootfs(before, overlay);
				cache.put({ key, parentKey, kind: "copy", instruction, delta });
				cacheMisses++;
				layers.push({
					index: i,
					kind: "copy",
					instruction,
					key,
					cached: false,
					upserts: delta.upserts.length,
					deletes: delta.deletes.length,
					elapsedMs: Math.round(performance.now() - tStep),
				});
			}
			parentKey = key;
			continue;
		}

		// step.kind === "run"
		const instruction = `RUN ${step.command}`;
		const runInputHash = sha256Tuple([kernelHash, hashCanonicalEnv(activeEnv), activeWorkdir]);
		const key = computeLayerKey(parentKey, instruction, runInputHash);

		const cachedDelta = opts.noCache ? undefined : cache.get(key);
		if (cachedDelta) {
			overlay.applyDelta(cachedDelta);
			cacheHits++;
			layers.push({
				index: i,
				kind: "run",
				instruction,
				key,
				cached: true,
				upserts: cachedDelta.upserts.length,
				deletes: cachedDelta.deletes.length,
				elapsedMs: Math.round(performance.now() - tStep),
			});
		} else {
			const runRes = await runner.executeRun({
				overlay,
				command: step.command,
				env: { ...activeEnv },
				workdir: activeWorkdir,
			});
			overlay.applyDelta(runRes.delta);
			cache.put({ key, parentKey, kind: "run", instruction, delta: runRes.delta });
			cacheMisses++;
			runsExecuted++;
			layers.push({
				index: i,
				kind: "run",
				instruction,
				key,
				cached: false,
				upserts: runRes.delta.upserts.length,
				deletes: runRes.delta.deletes.length,
				elapsedMs: Math.round(performance.now() - tStep),
			});
		}
		parentKey = key;
	}

	return {
		overlay,
		finalLayerKey: parentKey,
		layers,
		cacheHits,
		cacheMisses,
		runsExecuted,
		elapsedMs: Math.round(performance.now() - tTotal),
	};
}

/**
 * Generate the BusyBox-style multicall /sbin/rekernel-init dispatcher.
 * - Mounts /proc, /sys, /dev (devtmpfs)
 * - Exports baked ENV variables
 * - Enters WORKDIR if configured
 * - If host arguments were passed after `--`, dispatches the first arg as a
 *   subcommand anywhere on PATH (or executable path)
 * - Otherwise executes ENTRYPOINT + CMD
 * - Powers off cleanly when the command finishes
 */
function generateMulticallInit(spec: RekernelSpec): string {
	const envLines = Object.entries(spec.env)
		.map(([k, v]) => `export ${k}=${shSingleQuote(v)}`)
		.join("\n");

	const workdirLine = spec.workdir && spec.workdir !== "/"
		? `cd ${shSingleQuote(spec.workdir)} 2>/dev/null || true`
		: "";

	const defaultCmd = [...spec.entrypoint, ...spec.cmd];
	const defaultExec = defaultCmd.length > 0
		? defaultCmd.map(shSingleQuote).join(" ")
		: "/bin/sh";

	return [
		"#!/bin/sh",
		"export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
		"mkdir -p /proc /sys /dev /tmp /mnt",
		"mount -t devtmpfs devtmpfs /dev || true",
		"mount -t proc proc /proc || true",
		"mount -t sysfs sysfs /sys || true",
		envLines,
		workdirLine,
		'if [ "$#" -gt 0 ]; then',
		'  "$@"',
		"  rc=$?",
		"else",
		`  ${defaultExec}`,
		"  rc=$?",
		"fi",
		"sync",
		"exec poweroff -f",
		"",
	].filter((line, idx, arr) => line !== "" || idx === arr.length - 1).join("\n");
}

/**
 * Generate the snapshot-aware /sbin/rekernel-init dispatcher:
 * - Boots through mounts, baked ENV, and optional warmup at seal time
 * - Disables console echo, signals readiness (`\033]rekernel:ready\007`), and
 *   blocks on `IFS= read -r _rk_cmd` (a shell builtin, zero forks on resume)
 * - Upon `kw_resume()`, immediately receives the runtime command line (or an
 *   empty line for `_rk_default`), runs it, and powers off cleanly.
 */
function generateSnapshotInit(spec: RekernelSpec, warmup?: string): string {
	const envLines = Object.entries(spec.env)
		.map(([k, v]) => `export ${k}=${shSingleQuote(v)}`)
		.join("\n");

	const workdirLine = spec.workdir && spec.workdir !== "/"
		? `cd ${shSingleQuote(spec.workdir)} 2>/dev/null || true`
		: "";

	const defaultCmd = [...spec.entrypoint, ...spec.cmd];
	const defaultExec = defaultCmd.length > 0
		? defaultCmd.map(shSingleQuote).join(" ")
		: "/bin/sh";

	const lines = [
		"#!/bin/sh",
		"export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
		"mkdir -p /proc /sys /dev /tmp /mnt",
		"mount -t devtmpfs devtmpfs /dev || true",
		"mount -t proc proc /proc || true",
		"mount -t sysfs sysfs /sys || true",
		envLines,
		workdirLine,
		"_rk_default() {",
		`  ${defaultExec}`,
		"}",
	];
	if (warmup && warmup.trim().length > 0) {
		lines.push(`( ${warmup.trim()} ) >/dev/null 2>&1 || true`);
	}
	lines.push(
		"stty -echo 2>/dev/null || true",
		"printf '\\033]rekernel:ready\\007'",
		"IFS= read -r _rk_cmd",
		'if [ -n "$_rk_cmd" ]; then',
		'  eval "$_rk_cmd"',
		"  rc=$?",
		"else",
		"  _rk_default",
		"  rc=$?",
		"fi",
		"exec poweroff -f",
		"",
	);
	return lines.filter((line, idx, arr) => line !== "" || idx === arr.length - 1).join("\n");
}

function which(cmd: string): string | undefined {
	try {
		return execFileSync("which", [cmd], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim() || undefined;
	} catch {
		return undefined;
	}
}

function findCompiler(override?: string): string {
	if (override) return override;
	if (process.env.UNKERNEL_NATIVE_CC) return process.env.UNKERNEL_NATIVE_CC;
	for (const candidate of ["/usr/lib/llvm-22/bin/clang", "clang", "gcc", "cc"]) {
		if (candidate.startsWith("/") ? existsSync(candidate) : which(candidate)) return candidate;
	}
	throw new Error("no host C compiler found (install clang or gcc, or pass --cc PATH)");
}

function findWasm2c(override?: string): { wasm2cBin: string; runtimeDir: string; simdeDir?: string } {
	const runtimeDir = path.join(wabtDir, "wasm2c");
	const defaultSimde = path.join(wabtDir, "third_party/simde");
	const simdeDir = existsSync(path.join(defaultSimde, "simde")) ? defaultSimde : undefined;

	if (override) {
		if (!existsSync(override)) throw new Error(`wasm2c not found at ${override}`);
		return {
			wasm2cBin: override,
			runtimeDir: existsSync(runtimeDir) ? runtimeDir : path.resolve(path.dirname(override), "../share/wabt/wasm2c"),
			simdeDir,
		};
	}
	if (process.env.UNKERNEL_WASM2C && existsSync(process.env.UNKERNEL_WASM2C)) {
		return { wasm2cBin: process.env.UNKERNEL_WASM2C, runtimeDir, simdeDir };
	}
	const builtWasm2c = path.join(wabtBuildDir, "wasm2c");
	if (existsSync(builtWasm2c)) {
		return { wasm2cBin: builtWasm2c, runtimeDir, simdeDir };
	}
	const pathWasm2c = which("wasm2c");
	if (pathWasm2c) {
		return {
			wasm2cBin: pathWasm2c,
			runtimeDir: existsSync(runtimeDir) ? runtimeDir : path.resolve(path.dirname(pathWasm2c), "../share/wabt/wasm2c"),
			simdeDir,
		};
	}
	throw new Error("wasm2c not found: pass --wasm2c PATH or set REKERNEL_WASM2C");
}

function findLlvmProfdata(): string | undefined {
	for (const cand of ["xcrun", "llvm-profdata", "/usr/lib/llvm-22/bin/llvm-profdata"]) {
		try {
			if (cand === "xcrun") {
				const p = execFileSync("xcrun", ["-f", "llvm-profdata"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
				if (p && existsSync(p)) return p;
			} else {
				const p = cand.startsWith("/") ? cand : execFileSync("which", [cand], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
				if (p && existsSync(p)) return p;
			}
		} catch {
			// continue
		}
	}
	return undefined;
}

function runCommandAsync(cmd: string, args: string[]): Promise<void> {
	return new Promise((resolve, reject) => {
		const child = spawn(cmd, args, { stdio: ["ignore", "pipe", "pipe"] });
		let stderr = "";
		child.stderr.on("data", (chunk: Buffer) => { stderr += chunk.toString("utf8"); });
		child.on("error", reject);
		child.on("close", (code) => {
			if (code === 0) resolve();
			else reject(new Error(`${cmd} ${args.slice(-2).join(" ")} failed (exit ${code}):\n${stderr.trim()}`));
		});
	});
}

async function runPool<T>(items: T[], concurrency: number, fn: (item: T) => Promise<void>): Promise<void> {
	let idx = 0;
	const workers = Array.from({ length: Math.min(concurrency, items.length) }, async () => {
		while (idx < items.length) {
			const i = idx++;
			await fn(items[i]!);
		}
	});
	await Promise.all(workers);
}

interface SnapshotNativeBuildOptions {
	wasmPath: string;
	snapshotBlob: Uint8Array;
	memoryMiB: number;
	binaryName: string;
	outputPath: string;
	opt: "O0" | "O1" | "O2" | "O3";
	shards?: number;
	lto?: boolean;
	lib: boolean;
	harden: boolean;
	pgoGenerate?: string;
	pgoUse?: string;
	wasm2c?: string;
	cc?: string;
}

async function buildSnapshotNativeBinary(
	opts: SnapshotNativeBuildOptions,
): Promise<{ outputPath: string; headerPath?: string; binaryBytes: number }> {
	const cc = findCompiler(opts.cc);
	const { wasm2cBin, runtimeDir, simdeDir } = findWasm2c(opts.wasm2c);
	const wasmSize = statSync(opts.wasmPath).size;
	const defaultShards = wasmSize >= 12 * 1024 * 1024 ? 32 : wasmSize >= 4 * 1024 * 1024 ? 16 : 8;
	const shards = Math.max(1, opts.shards ?? defaultShards);
	const jobs = Math.max(1, cpus().length);
	const isClang = path.basename(cc).includes("clang");
	const useSegue = !opts.lib && process.platform === "linux" && process.arch === "x64" && isClang;

	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-snap-native-"));
	try {
		// 1. Transpile post-DCE wasm64 -> sharded C via wasm2c
		const ukC = path.join(tmp, "uk.c");
		execFileSync(wasm2cBin, [
			opts.wasmPath,
			"--no-debug-names",
			"--module-name=uk",
			`--num-outputs=${shards}`,
			"-o", ukC,
		], { stdio: ["ignore", "pipe", "inherit"] });

		// 2. Embed compact sparse/LZ4 snapshot blob in .rodata / __TEXT,__const
		const snapBin = path.join(tmp, "snapshot.bin");
		writeFileSync(snapBin, opts.snapshotBlob);
		const snapAsm = path.join(tmp, "uk_embedded_snapshot.S");
		const asm = process.platform === "darwin"
			? [
				".section __TEXT,__const",
				".globl _uk_embedded_snapshot",
				".p2align 4",
				"_uk_embedded_snapshot:",
				`\t.incbin ${JSON.stringify(snapBin)}`,
				"",
			].join("\n")
			: [
				".section .rodata",
				".globl uk_embedded_snapshot",
				".p2align 4",
				"uk_embedded_snapshot:",
				`\t.incbin ${JSON.stringify(snapBin)}`,
				".section .note.GNU-stack,\"\",@progbits",
				"",
			].join("\n");
		writeFileSync(snapAsm, asm);

		const metaC = path.join(tmp, "uk_embedded_meta.c");
		writeFileSync(metaC, [
			"#include <stddef.h>",
			`const size_t uk_embedded_snapshot_len = ${opts.snapshotBlob.length}ULL;`,
			`const size_t uk_embedded_mem_mib = ${opts.memoryMiB}ULL;`,
			`const char uk_embedded_binary_name[] = ${JSON.stringify(opts.binaryName)};`,
			"",
		].join("\n"));

		// 3. Compile runtime, snapshot host, embedded snapshot, and C shards in parallel
		const baseFlags = [`-${opts.opt}`];
		if (opts.harden) {
			baseFlags.push("-fstack-protector-strong", "-ftrivial-auto-var-init=zero");
			if (process.arch === "arm64" && process.platform === "linux") {
				baseFlags.push("-mbranch-protection=standard");
			}
		}
		if (opts.lib) {
			baseFlags.push("-DKW_W2C_LIB=1", "-DWASM_RT_SKIP_SIGNAL_RECOVERY=1");
		}
		if (useSegue) {
			baseFlags.push("-mfsgsbase", "-DWASM_RT_USE_SEGUE=1", "-DWASM_RT_SEGUE_FREE_SEGMENT=1");
		}

		const cOnlyFlags: string[] = [];
		const linkOnlyFlags: string[] = [];
		if (opts.lto) {
			cOnlyFlags.push("-flto=thin");
			linkOnlyFlags.push("-flto=thin");
			const ccDir = path.isAbsolute(cc) ? path.dirname(cc) : "";
			const matchingLld = ccDir && existsSync(path.join(ccDir, "ld.lld"))
				? path.join(ccDir, "ld.lld")
				: which("ld.lld");
			if (matchingLld && process.platform === "linux") {
				linkOnlyFlags.push(`-fuse-ld=${matchingLld}`, "-Wl,--lto-O3", `-Wl,--thinlto-jobs=${jobs}`, "-Wl,--icf=safe");
			}
		}
		if (opts.pgoGenerate) {
			const pgoDir = path.resolve(opts.pgoGenerate);
			mkdirSync(pgoDir, { recursive: true });
			cOnlyFlags.push(`-fprofile-generate=${pgoDir}`);
			linkOnlyFlags.push(`-fprofile-generate=${pgoDir}`);
		} else if (opts.pgoUse) {
			const pgoFile = path.resolve(opts.pgoUse);
			cOnlyFlags.push(`-fprofile-use=${pgoFile}`, "-Wno-profile-instr-out-of-date", "-Wno-profile-instr-unprofiled");
			linkOnlyFlags.push(`-fprofile-use=${pgoFile}`);
		}

		const incFlags = [`-I${runtimeDir}`, `-I${unkernelIncludeDir}`, `-I${tmp}`];
		if (simdeDir && existsSync(simdeDir)) incFlags.push(`-I${simdeDir}`);
		const darwinWarn = process.platform === "darwin" ? ["-Wno-deprecated-declarations"] : [];

		const shardFiles = readdirSync(tmp)
			.filter((f) => /^uk(_\d+)?\.c$/.test(f))
			.sort()
			.map((f) => path.join(tmp, f));

		const rtFiles = [
			path.join(runtimeDir, "wasm-rt-impl.c"),
			path.join(runtimeDir, "wasm-rt-mem-impl.c"),
			path.join(runtimeDir, "wasm-rt-exceptions-impl.c"),
		];

		interface CompileJob { src: string; obj: string; extra: string[] }
		const compileJobs: CompileJob[] = [
			...rtFiles.map((src, i) => ({
				src,
				obj: path.join(tmp, `rt_${i}.o`),
				extra: [...cOnlyFlags, ...darwinWarn],
			})),
			{
				src: snapshotHostSrc,
				obj: path.join(tmp, "host.o"),
				extra: [...cOnlyFlags, "-Wall", "-Wextra", ...darwinWarn],
			},
			{
				src: metaC,
				obj: path.join(tmp, "emb_meta.o"),
				extra: [...cOnlyFlags],
			},
			{
				src: snapAsm,
				obj: path.join(tmp, "emb_snap.o"),
				extra: [],
			},
			...shardFiles.map((src, i) => ({
				src,
				obj: path.join(tmp, `shard_${i}.o`),
				extra: [...cOnlyFlags, "-Wno-everything"],
			})),
		];

		await runPool(compileJobs, jobs, async (job) => {
			await runCommandAsync(cc, [...baseFlags, ...incFlags, ...job.extra, "-c", job.src, "-o", job.obj]);
		});

		// 4. Archive static library or link standalone executable
		mkdirSync(path.dirname(opts.outputPath), { recursive: true });
		let headerPath: string | undefined;
		if (opts.lib) {
			rmSync(opts.outputPath, { force: true });
			const ar = which("ar") ?? "ar";
			await runCommandAsync(ar, ["rcs", opts.outputPath, ...compileJobs.map((j) => j.obj)]);
			headerPath = path.join(path.dirname(opts.outputPath), "unkernel_w2c.h");
			copyFileSync(unkernelPublicHeader, headerPath);
		} else {
			const linkArgs = [
				...baseFlags,
				...linkOnlyFlags,
				...compileJobs.map((j) => j.obj),
				"-lm",
				"-lpthread",
				"-o", opts.outputPath,
			];
			await runCommandAsync(cc, linkArgs);
			chmodSync(opts.outputPath, 0o755);
		}

		return {
			outputPath: opts.outputPath,
			headerPath,
			binaryBytes: statSync(opts.outputPath).size,
		};
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
}

export async function sealRekernel(opts: SealOptions): Promise<SealResult> {
	const t0 = performance.now();
	const mode = opts.mode ?? "sandbox";
	if (mode !== "sandbox" && mode !== "fast") {
		throw new Error(`unknown mode "${mode}" (expected "sandbox" or "fast")`);
	}

	const contextDir = path.resolve(opts.contextDir);
	const filePath = opts.file
		? path.resolve(opts.file)
		: (existsSync(path.join(contextDir, "Rekernelfile"))
			? path.join(contextDir, "Rekernelfile")
			: path.join(contextDir, "Dockerfile"));

	const hasSpec = existsSync(filePath);
	const spec: RekernelSpec = hasSpec
		? loadRekernelfile(filePath)
		: {
			from: "unkernel/unikernel",
			memoryMiB: 64,
			env: {},
			copies: [],
			runs: [],
			steps: [],
			programs: {},
			entrypoint: [],
			cmd: [],
		};

	// Merged multicall programs (explicit opts.programs overrides Rekernelfile PROGRAM lines)
	const mergedPrograms: Record<string, ProgramInput> = {
		...spec.programs,
		...(opts.programs ?? {}),
	};
	const useFusion =
		Object.keys(mergedPrograms).length > 0 ||
		Boolean(opts.bitcodeLayerDir) ||
		Boolean(opts.vmlinuxBc);

	const resolvedWasmOptBin = opts.wasmOptBin ?? (typeof opts.wasmOpt === "string" ? opts.wasmOpt : undefined);

	if (useFusion) {
		const fusion = await fuseUnikernel({
			programs: Object.keys(mergedPrograms).length > 0 ? mergedPrograms : undefined,
			bitcodeLayerDir: opts.bitcodeLayerDir,
			output: opts.output,
			kitDir: opts.kitDir ?? spec.kernel,
			vmlinuxBc: opts.vmlinuxBc,
			baseInitrd: opts.baseInitrd,
			copies: spec.copies,
			contextDir,
			entrypoint: spec.entrypoint,
			cmd: spec.cmd,
			env: spec.env,
			memoryMiB: spec.memoryMiB,
			pruneSyscalls: opts.pruneSyscalls,
			forcePruneSyscalls: opts.forcePruneSyscalls,
			keepSyscalls: opts.keepSyscalls,
			emitPrunedSyscallTable: opts.emitPrunedSyscallTable,
			wasmOpt: opts.wasmOpt === false ? false : true,
			wasmOptBin: resolvedWasmOptBin,
			emitWasm: opts.emitWasm,
			wasmOnly: opts.wasmOnly,
			lib: opts.lib,
			lto: opts.lto,
			pgo: opts.pgo,
			profile: spec.profile,
			opt: opts.opt,
			shards: opts.shards,
			wasm2c: opts.wasm2c,
			cc: opts.cc,
		});
		return {
			outputPath: fusion.outputPath,
			headerPath: fusion.headerPath,
			mode,
			binaryBytes: fusion.binaryBytes,
			initrdBytes: fusion.initrdBytes,
			rootfsEntries: fusion.programs.length,
			pgoUsed: fusion.pgoUsed,
			snapshotUsed: false,
			layers: [],
			cacheHits: 0,
			cacheMisses: 0,
			runsExecuted: 0,
			layerElapsedMs: 0,
			elapsedMs: fusion.elapsedMs,
			fusion,
		};
	}

	if (!hasSpec) {
		throw new Error(`Rekernelfile/Dockerfile not found in ${contextDir}`);
	}

	const outputPath = path.resolve(opts.output);

	if (mode === "fast") {
		if (opts.lib) {
			throw new Error("--lib is currently supported only with --mode sandbox");
		}
		const overlay = new RootfsOverlay();
		if (opts.baseInitrd) {
			if (!existsSync(opts.baseInitrd)) {
				throw new Error(`base initrd not found: ${opts.baseInitrd}`);
			}
			overlay.loadBase(new Uint8Array(readFileSync(opts.baseInitrd)));
		}
		for (const step of spec.copies) {
			for (const srcRel of step.sources) {
				const srcAbs = path.resolve(contextDir, srcRel);
				if (!existsSync(srcAbs)) {
					throw new Error(`COPY source not found: ${srcAbs}`);
				}
				overlay.copyHostPath(srcAbs, step.dest);
			}
		}
		overlay.addFile("etc/rekernel-release", `REKERNEL_FROM=${spec.from}\nREKERNEL_MODE=${mode}\n`, 0o644);
		const initrdBytes = overlay.toCpio();

		const kitDir = opts.kitDir ?? (opts.kernelWasm && existsSync(opts.kernelWasm) ? opts.kernelWasm : undefined);
		const built = await sealNativeSmp({
			spec,
			initrdBytes,
			output: opts.output,
			kitDir,
			apps: opts.apps,
			opt: opts.opt,
			lto: opts.lto,
			cc: opts.cc,
			arch: opts.arch,
		});
		return {
			outputPath: built.outputPath,
			mode,
			binaryBytes: built.binaryBytes,
			initrdBytes: initrdBytes.length,
			rootfsEntries: overlay.size,
			pgoUsed: false,
			snapshotUsed: false,
			layers: [],
			cacheHits: 0,
			cacheMisses: 0,
			runsExecuted: 0,
			layerElapsedMs: 0,
			elapsedMs: Math.round(performance.now() - t0),
		};
	}

	if (!opts.kernelWasm || !existsSync(opts.kernelWasm)) {
		throw new Error(`kernel wasm not found: ${opts.kernelWasm ?? "(not specified)"}`);
	}
	if (!opts.baseInitrd || !existsSync(opts.baseInitrd)) {
		throw new Error(`base initrd not found: ${opts.baseInitrd ?? "(not specified)"}`);
	}

	const vmlinuxBytes = new Uint8Array(readFileSync(opts.kernelWasm));
	const baseInitrdBytes = new Uint8Array(readFileSync(opts.baseInitrd));

	// 1. Assemble overlaid initrd (base + ordered ENV/WORKDIR/COPY/RUN layers with caching)
	const builtLayers = await buildRootfsLayers({
		spec,
		contextDir,
		kernelWasm: opts.kernelWasm,
		baseInitrd: opts.baseInitrd,
		cacheDir: opts.cacheDir,
		noCache: opts.noCache,
		runner: opts.runner,
		kernelWasmBytes: vmlinuxBytes,
		baseInitrdBytes,
	});
	const overlay = builtLayers.overlay;

	overlay.addFile("etc/rekernel-release", `REKERNEL_FROM=${spec.from}\nREKERNEL_MODE=${mode}\n`, 0o644);
	overlay.addFile(
		"sbin/rekernel-init",
		opts.snapshot ? generateSnapshotInit(spec, opts.warmup) : generateMulticallInit(spec),
		0o755,
	);

	const initrdBytes = overlay.toCpio();

	const cmdline = "console=hvc0 quiet rdinit=/sbin/rekernel-init";

	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-seal-"));
	try {
		if (opts.snapshot) {
			// 2a. Boot kernel to clean post-init ready point and park/capture memory via WASM_IRQ_SNAPSHOT
			const captured = await capturePostBootSnapshot({
				kernelWasmBytes: vmlinuxBytes,
				initrdBytes,
				memoryMiB: spec.memoryMiB,
				cmdline,
			});

			// 2b. Encode compact sparse/LZ4 post-boot memory image
			const encoded = encodeSnapshotBlob(captured.memory, captured.monotonicNs);

			// 2c. Rewrite entry to kw_resume (removing _start & boot data) and run Binaryen DCE
			const dce = optimizeSnapshotWasm(vmlinuxBytes, tmp, resolvedWasmOptBin);
			const dceWasmPath = path.join(tmp, "kernel-post-boot-dce.wasm");
			writeFileSync(dceWasmPath, dce.wasm);

			const binaryName = path.basename(outputPath);
			let pgoProfile: string | undefined;
			if (opts.pgo && spec.profile && !opts.lib) {
				const profdataTool = findLlvmProfdata();
				if (!profdataTool) {
					throw new Error("--pgo requested but llvm-profdata was not found");
				}
				const pgoDir = path.join(tmp, "pgo-raw");
				const instBin = path.join(tmp, "sealed-pgo-inst");
				mkdirSync(pgoDir, { recursive: true });
				await buildSnapshotNativeBinary({
					wasmPath: dceWasmPath,
					snapshotBlob: encoded.blob,
					memoryMiB: spec.memoryMiB,
					binaryName,
					outputPath: instBin,
					opt: opts.opt ?? "O3",
					shards: opts.shards,
					lto: opts.lto,
					lib: false,
					harden: true,
					pgoGenerate: pgoDir,
					wasm2c: opts.wasm2c,
					cc: opts.cc,
				});
				execFileSync(instBin, ["--", "sh", "-c", spec.profile], {
					stdio: "inherit",
					env: { ...process.env, LLVM_PROFILE_FILE: path.join(pgoDir, "rekernel-%p.profraw") },
				});
				pgoProfile = path.join(tmp, "rekernel.profdata");
				execFileSync(profdataTool, ["merge", "-output", pgoProfile, pgoDir], { stdio: "inherit" });
			}

			const built = await buildSnapshotNativeBinary({
				wasmPath: dceWasmPath,
				snapshotBlob: encoded.blob,
				memoryMiB: spec.memoryMiB,
				binaryName,
				outputPath,
				opt: opts.opt ?? "O3",
				shards: opts.shards,
				lto: opts.lto,
				lib: Boolean(opts.lib),
				harden: true,
				pgoUse: pgoProfile,
				wasm2c: opts.wasm2c,
				cc: opts.cc,
			});

			let finalBytes = built.binaryBytes;
			if (opts.strip && !opts.lib) {
				const stripBin = which("strip");
				if (stripBin) {
					execFileSync(stripBin, [outputPath], { stdio: "inherit" });
					finalBytes = statSync(outputPath).size;
				}
			}

			return {
				outputPath: built.outputPath,
				headerPath: built.headerPath,
				mode,
				binaryBytes: finalBytes,
				initrdBytes: initrdBytes.length,
				rootfsEntries: overlay.size,
				pgoUsed: Boolean(pgoProfile),
				snapshotUsed: true,
				snapshotStats: {
					captureMs: captured.captureMs,
					dceMs: dce.stats.elapsedMs,
					origFuncs: dce.stats.origFuncs,
					dceFuncs: dce.stats.dceFuncs,
					origWasmBytes: dce.stats.origBytes,
					dceWasmBytes: dce.stats.dceBytes,
					numSpans: encoded.numSpans,
					nonZeroPages: encoded.nonZeroPages,
					rawMemoryBytes: encoded.rawBytes,
					snapshotBlobBytes: encoded.compressedBytes,
				},
				layers: builtLayers.layers,
				cacheHits: builtLayers.cacheHits,
				cacheMisses: builtLayers.cacheMisses,
				runsExecuted: builtLayers.runsExecuted,
				layerElapsedMs: builtLayers.elapsedMs,
				elapsedMs: Math.round(performance.now() - t0),
			};
		}

		// Standard cold-boot sealing path (no --snapshot)
		const sealedWasm = path.join(tmp, "sealed.wasm");
		writeFileSync(sealedWasm, attachUnkernelSections(vmlinuxBytes, initrdBytes, cmdline, spec.memoryMiB));

		const nativeMod = await import(pathToFileURL(unkernelNativeTs).href) as {
			buildNativeUnikernel: (o: Record<string, unknown>) => Promise<{
				outputPath: string;
				headerPath?: string;
				binaryBytes: number;
			}>;
		};

		let pgoProfile: string | undefined;
		if (opts.pgo && spec.profile && !opts.lib) {
			const profdataTool = findLlvmProfdata();
			if (!profdataTool) {
				throw new Error("--pgo requested but llvm-profdata was not found");
			}
			const pgoDir = path.join(tmp, "pgo-raw");
			const instBin = path.join(tmp, "sealed-pgo-inst");
			mkdirSync(pgoDir, { recursive: true });
			await nativeMod.buildNativeUnikernel({
				input: sealedWasm,
				output: instBin,
				opt: opts.opt ?? "O3",
				shards: opts.shards,
				lto: opts.lto,
				harden: true,
				pgoGenerate: pgoDir,
				wasm2c: opts.wasm2c,
				cc: opts.cc,
			});
			execFileSync(instBin, ["--", "sh", "-c", spec.profile], {
				stdio: "inherit",
				env: { ...process.env, LLVM_PROFILE_FILE: path.join(pgoDir, "rekernel-%p.profraw") },
			});
			pgoProfile = path.join(tmp, "rekernel.profdata");
			execFileSync(profdataTool, ["merge", "-output", pgoProfile, pgoDir], { stdio: "inherit" });
		}

		const built = await nativeMod.buildNativeUnikernel({
			input: sealedWasm,
			output: outputPath,
			opt: opts.opt ?? "O3",
			shards: opts.shards,
			lto: opts.lto,
			lib: Boolean(opts.lib),
			harden: true,
			pgoUse: pgoProfile,
			wasm2c: opts.wasm2c,
			cc: opts.cc,
		});

		let finalBytes = built.binaryBytes;
		if (opts.strip && !opts.lib) {
			const stripBin = which("strip");
			if (stripBin) {
				execFileSync(stripBin, [outputPath], { stdio: "inherit" });
				finalBytes = statSync(outputPath).size;
			}
		}

		return {
			outputPath: built.outputPath,
			headerPath: built.headerPath,
			mode,
			binaryBytes: finalBytes,
			initrdBytes: initrdBytes.length,
			rootfsEntries: overlay.size,
			pgoUsed: Boolean(pgoProfile),
			snapshotUsed: false,
			layers: builtLayers.layers,
			cacheHits: builtLayers.cacheHits,
			cacheMisses: builtLayers.cacheMisses,
			runsExecuted: builtLayers.runsExecuted,
			layerElapsedMs: builtLayers.elapsedMs,
			elapsedMs: Math.round(performance.now() - t0),
		};
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
}
