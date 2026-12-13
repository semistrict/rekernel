// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Seal a Rekernelfile + Linux 7.3 kernel into a single multicall native binary
// (or static C library) via unkernel's wasm2c AOT pipeline.

import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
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
import { type RunExecutor, UnkernelBuilderRunner } from "./runner.ts";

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
	kernelWasm: string;
	baseInitrd: string;
	cacheDir?: string;
	noCache?: boolean;
	runner?: RunExecutor;
	mode?: "sandbox" | "fast";
	lib?: boolean;
	pgo?: boolean;
	lto?: boolean;
	opt?: "O0" | "O1" | "O2" | "O3";
	shards?: number;
	wasm2c?: string;
	cc?: string;
}

export interface SealResult {
	outputPath: string;
	headerPath?: string;
	binaryBytes: number;
	initrdBytes: number;
	rootfsEntries: number;
	pgoUsed: boolean;
	layers: LayerBuildRecord[];
	cacheHits: number;
	cacheMisses: number;
	runsExecuted: number;
	layerElapsedMs: number;
	elapsedMs: number;
}

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..");
const unkernelNativeTs = path.join(repoRoot, "unkernel/unikernel/tools/native.ts");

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

export async function sealRekernel(opts: SealOptions): Promise<SealResult> {
	const t0 = performance.now();
	const mode = opts.mode ?? "sandbox";
	if (mode !== "sandbox") {
		throw new Error(`mode "${mode}" is not yet wired in v0.1 (use --mode sandbox)`);
	}

	const contextDir = path.resolve(opts.contextDir);
	const filePath = opts.file
		? path.resolve(opts.file)
		: (existsSync(path.join(contextDir, "Rekernelfile"))
			? path.join(contextDir, "Rekernelfile")
			: path.join(contextDir, "Dockerfile"));
	if (!existsSync(filePath)) {
		throw new Error(`Rekernelfile/Dockerfile not found in ${contextDir}`);
	}
	if (!existsSync(opts.kernelWasm)) {
		throw new Error(`kernel wasm not found: ${opts.kernelWasm}`);
	}
	if (!existsSync(opts.baseInitrd)) {
		throw new Error(`base initrd not found: ${opts.baseInitrd}`);
	}

	const spec = loadRekernelfile(filePath);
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
	overlay.addFile("sbin/rekernel-init", generateMulticallInit(spec), 0o755);

	const initrdBytes = overlay.toCpio();
	const cmdline = "console=hvc0 quiet rdinit=/sbin/rekernel-init";

	// 2. Attach initrd + cmdline + memory metadata to a temporary sealed .wasm
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-seal-"));
	try {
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
			// Run the PROFILE command inside the instrumented binary
			execFileSync(instBin, ["--", "sh", "-c", spec.profile], {
				stdio: "inherit",
				env: { ...process.env, LLVM_PROFILE_FILE: path.join(pgoDir, "rekernel-%p.profraw") },
			});
			pgoProfile = path.join(tmp, "rekernel.profdata");
			execFileSync(profdataTool, ["merge", "-output", pgoProfile, pgoDir], { stdio: "inherit" });
		}

		const built = await nativeMod.buildNativeUnikernel({
			input: sealedWasm,
			output: path.resolve(opts.output),
			opt: opts.opt ?? "O3",
			shards: opts.shards,
			lto: opts.lto,
			lib: Boolean(opts.lib),
			harden: true,
			pgoUse: pgoProfile,
			wasm2c: opts.wasm2c,
			cc: opts.cc,
		});

		return {
			outputPath: built.outputPath,
			headerPath: built.headerPath,
			binaryBytes: built.binaryBytes,
			initrdBytes: initrdBytes.length,
			rootfsEntries: overlay.size,
			pgoUsed: Boolean(pgoProfile),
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
