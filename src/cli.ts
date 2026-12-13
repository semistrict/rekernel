#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors

import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { loadRekernelfile } from "./dockerfile.ts";
import { fuseUnikernel, type ProgramInput } from "./fuse.ts";
import type { NativeSmpApp, NativeSmpArch } from "./native-smp.ts";
import { sealRekernel } from "./seal.ts";

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..");

const USAGE = `Usage:
  rekernel build [context-dir] -o <out> [--kernel <vmlinux> --initrd <base.cpio> | --kit <dir>] [options]
  rekernel fuse -o <out> --kit <dir> --program /usr/bin/a=a.c [--program /usr/bin/b=b.c ...] [options]
  rekernel kit [--arch arm64|x86_64] [--out DIR] [--linux-src DIR]
  rekernel inspect [context-dir|Rekernelfile]

Options:
  -f, --file PATH               Path to Rekernelfile/Dockerfile
  -o, --output PATH             Output executable (or .a archive with --lib)
  --mode sandbox|fast           Execution profile (default: sandbox)
  --kernel PATH                 Wasm64 Linux kernel (vmlinux) for initrd overlay mode (or native-SMP kit dir in fast mode)
  --initrd PATH                 Base initrd cpio archive (required for sandbox, optional for fast)
  --kit DIR                     Link kit dir (CONFIG_KW_UNIKERNEL for fuse, or native-SMP kit dir for --mode fast)
  --app NAME=PATH               Fuse compiled C/bitcode multicall app into --mode fast (repeatable)
  --arch arm64|x86_64           Target architecture for --mode fast (default: host)
  --vmlinux-bc PATH             Optional kernel LLVM bitcode (vmlinux.bc) for cross-kernel ThinLTO
  --program PATH=SRC[,SRC2...]  Program to fuse into multicall unikernel (repeatable)
  --bitcode-dir DIR             Scan rootfs/layer dir for rekernel-cc bitcode-embedded binaries
  --no-prune-syscalls           Disable closed-world sys_call_table pruning
  --force-prune-syscalls        Prune sys_call_table even if dynamic syscall sites exist
  --keep-syscall NR             Keep an extra Linux syscall number (repeatable)
  --emit-syscall-table PATH     Write generated pruned sys_call_table C source to PATH
  --no-wasm-opt                 Skip Binaryen wasm-opt -O3 --converge --remove-unused-module-elements --dae
  --wasm-opt PATH               Override path to Binaryen wasm-opt binary
  --emit-wasm PATH              Also write the sealed fused .wasm module to PATH
  --wasm-only                   Emit only the fused .wasm module (skip wasm2c native build)
  --profile CMD                 Representative PROFILE workload command(s) for PGO
  --cache-dir PATH              Layer cache directory (default: <context>/.rekernel/cache)
  --no-cache                    Bypass layer cache and re-execute all COPY/RUN layers
  --snapshot                    Capture post-boot snapshot, bake into binary, and run kernel DCE
  --warmup CMD                  Optional shell warmup command to run before taking the snapshot
  --strip                       Strip symbols from the output executable
  --lib                         Emit static C library (.a + unkernel_w2c.h)
  --pgo                         Run PROFILE step to build PGO-optimized binary
  --lto / --no-lto              Enable/disable ThinLTO across wasm2c shards / cross-kernel LTO
  --opt O0|O1|O2|O3             C compiler optimization level (default: O3 sandbox / O2 fast)
  --shards N                    Number of wasm2c C shards
  --wasm2c PATH                 Path to wasm2c binary
  --cc PATH                     Host C compiler`;

async function main(argv: string[]): Promise<void> {
	const sub = argv[0];
	if (!sub || sub === "-h" || sub === "--help") {
		console.log(USAGE);
		return;
	}

	if (sub === "inspect") {
		const target = path.resolve(argv[1] ?? ".");
		const file = existsSync(path.join(target, "Rekernelfile"))
			? path.join(target, "Rekernelfile")
			: existsSync(path.join(target, "Dockerfile"))
				? path.join(target, "Dockerfile")
				: target;
		const spec = loadRekernelfile(file);
		console.log(JSON.stringify(spec, null, 2));
		return;
	}

	if (sub === "kit") {
		const script = path.join(repoRoot, "scripts/build-native-smp-kit.sh");
		execFileSync("bash", [script, ...argv.slice(1)], { stdio: "inherit" });
		return;
	}

	if (sub !== "build" && sub !== "seal" && sub !== "fuse") {
		throw new Error(`unknown command: ${sub}`);
	}

	let contextDir = ".";
	let file: string | undefined;
	let output = "";
	let kernelWasm = process.env.REKERNEL_KERNEL;
	let baseInitrd = process.env.REKERNEL_INITRD;
	let cacheDir = process.env.REKERNEL_CACHE_DIR;
	let noCache = false;
	let kitDir = process.env.REKERNEL_KIT ?? process.env.KW_UK_KIT ?? process.env.REKERNEL_NATIVE_KIT;
	let vmlinuxBc = process.env.REKERNEL_VMLINUX_BC;
	let bitcodeLayerDir: string | undefined;
	const programs: Record<string, ProgramInput> = {};
	let pruneSyscalls: boolean | undefined;
	let forcePruneSyscalls = false;
	const keepSyscalls: number[] = [];
	let emitPrunedSyscallTable: string | undefined;
	let wasmOptEnabled: boolean | undefined;
	let wasmOptBin = process.env.REKERNEL_WASM_OPT ?? process.env.WASM_OPT;
	let emitWasm: string | undefined;
	let wasmOnly = false;
	let profileOverride: string | undefined;
	let mode: "sandbox" | "fast" = "sandbox";
	let arch: NativeSmpArch | undefined;
	const apps: NativeSmpApp[] = [];
	let lib = false;
	let pgo = false;
	let lto: boolean | undefined;
	let snapshot = false;
	let warmup: string | undefined;
	let strip = false;
	let opt: "O0" | "O1" | "O2" | "O3" | undefined;
	let shards: number | undefined;
	let wasm2c = process.env.REKERNEL_WASM2C;
	let cc = process.env.REKERNEL_CC;

	const rest = argv.slice(1);
	for (let i = 0; i < rest.length; i++) {
		const a = rest[i]!;
		const next = () => {
			if (i + 1 >= rest.length) throw new Error(`missing value for ${a}`);
			return rest[++i]!;
		};
		if (a === "-f" || a === "--file") file = next();
		else if (a === "-o" || a === "--output") output = next();
		else if (a === "--kernel") kernelWasm = next();
		else if (a === "--kit") kitDir = next();
		else if (a === "--initrd") baseInitrd = next();
		else if (a === "--cache-dir") cacheDir = next();
		else if (a === "--no-cache") noCache = true;
		else if (a === "--vmlinux-bc") vmlinuxBc = next();
		else if (a === "--bitcode-dir") bitcodeLayerDir = next();
		else if (a === "--program") {
			const spec = next();
			const eq = spec.indexOf("=");
			if (eq <= 0) throw new Error(`invalid --program ${spec} (expected /usr/bin/name=src1[,src2...])`);
			const guestPath = spec.slice(0, eq);
			const srcs = spec.slice(eq + 1).split(",").filter(Boolean);
			const existing = programs[guestPath];
			programs[guestPath] = existing
				? [...(Array.isArray(existing) ? existing : [existing as string]), ...srcs]
				: srcs;
		} else if (a === "--no-prune-syscalls") pruneSyscalls = false;
		else if (a === "--force-prune-syscalls") forcePruneSyscalls = true;
		else if (a === "--keep-syscall") keepSyscalls.push(Number.parseInt(next(), 10));
		else if (a === "--emit-syscall-table") emitPrunedSyscallTable = next();
		else if (a === "--no-wasm-opt") wasmOptEnabled = false;
		else if (a === "--wasm-opt") wasmOptBin = next();
		else if (a === "--emit-wasm") emitWasm = next();
		else if (a === "--wasm-only") wasmOnly = true;
		else if (a === "--profile") profileOverride = next();
		else if (a === "--mode") mode = next() as "sandbox" | "fast";
		else if (a === "--snapshot") snapshot = true;
		else if (a === "--warmup") warmup = next();
		else if (a === "--strip") strip = true;
		else if (a === "--arch") arch = next() as NativeSmpArch;
		else if (a === "--app") {
			const spec = next();
			const eq = spec.indexOf("=");
			if (eq <= 0) throw new Error(`invalid --app value "${spec}" (expected NAME=PATH)`);
			apps.push({ name: spec.slice(0, eq), source: spec.slice(eq + 1) });
		}
		else if (a === "--lib") lib = true;
		else if (a === "--pgo") pgo = true;
		else if (a === "--lto") lto = true;
		else if (a === "--no-lto") lto = false;
		else if (a === "--opt") opt = next() as "O0" | "O1" | "O2" | "O3";
		else if (a === "--shards") shards = Number(next());
		else if (a === "--wasm2c") wasm2c = next();
		else if (a === "--cc") cc = next();
		else if (!a.startsWith("-")) contextDir = a;
		else throw new Error(`unknown option: ${a}`);
	}

	if (!output) throw new Error("missing -o/--output path");
	const mib = (n: number) => `${(n / 1048576).toFixed(2)} MiB`;

	if (sub === "fuse") {
		const res = await fuseUnikernel({
			programs: Object.keys(programs).length > 0 ? programs : undefined,
			bitcodeLayerDir,
			output,
			kitDir,
			vmlinuxBc,
			baseInitrd,
			contextDir,
			pruneSyscalls,
			forcePruneSyscalls,
			keepSyscalls: keepSyscalls.length > 0 ? keepSyscalls : undefined,
			emitPrunedSyscallTable,
			wasmOpt: wasmOptEnabled,
			wasmOptBin,
			emitWasm,
			wasmOnly,
			lib,
			lto,
			pgo,
			profile: profileOverride,
			opt,
			shards,
			wasm2c,
			cc,
		});
		console.log(
			`rekernel: fused ${res.outputPath} (${mib(res.binaryBytes)}, ` +
			`${res.programs.length} programs, wasm ${mib(res.rawWasmBytes)} -> ${mib(res.optimizedWasmBytes)}, ` +
			`syscalls ${res.syscallsKept}/${res.syscallsTotal} kept / ${res.syscallsPruned} pruned` +
			`${res.ltoUsed ? ", LTO" : ""}${res.pgoUsed ? ", PGO" : ""}, ${res.elapsedMs} ms)`,
		);
		if (res.headerPath) console.log(`  header: ${res.headerPath}`);
		if (res.wasmPath && res.wasmPath !== res.outputPath) console.log(`  wasm:   ${res.wasmPath}`);
		return;
	}

	const res = await sealRekernel({
		contextDir,
		file,
		output,
		kernelWasm,
		baseInitrd,
		cacheDir,
		noCache,
		programs: Object.keys(programs).length > 0 ? programs : undefined,
		bitcodeLayerDir,
		kitDir,
		apps: apps.length ? apps : undefined,
		arch,
		vmlinuxBc,
		pruneSyscalls,
		forcePruneSyscalls,
		keepSyscalls: keepSyscalls.length > 0 ? keepSyscalls : undefined,
		emitPrunedSyscallTable,
		wasmOpt: wasmOptEnabled,
		wasmOptBin,
		emitWasm,
		wasmOnly,
		mode,
		lib,
		pgo,
		lto,
		snapshot,
		warmup,
		strip,
		opt,
		shards,
		wasm2c,
		cc,
	});
	if (res.fusion) {
		const f = res.fusion;
		console.log(
			`rekernel: fused ${f.outputPath} (${mib(f.binaryBytes)}, ` +
			`${f.programs.length} programs, wasm ${mib(f.rawWasmBytes)} -> ${mib(f.optimizedWasmBytes)}, ` +
			`syscalls ${f.syscallsKept}/${f.syscallsTotal} kept / ${f.syscallsPruned} pruned` +
			`${f.ltoUsed ? ", LTO" : ""}${f.pgoUsed ? ", PGO" : ""}, ${f.elapsedMs} ms)`,
		);
	} else {
		const layerSummary = res.layers.length > 0
			? `, layers ${res.cacheHits} cached/${res.cacheMisses} built (${res.runsExecuted} RUN, ${res.layerElapsedMs} ms)`
			: "";
		console.log(
			`rekernel: sealed [${res.mode}] ${res.outputPath} (${mib(res.binaryBytes)}, ` +
			`initrd ${mib(res.initrdBytes)} / ${res.rootfsEntries} entries` +
			`${layerSummary}${res.snapshotUsed ? ", snapshot+DCE" : ""}` +
			`${res.pgoUsed ? ", PGO" : ""}, ${res.elapsedMs} ms)`,
		);
		if (res.snapshotStats) {
			const s = res.snapshotStats;
			const pct = (((s.origFuncs - s.dceFuncs) / s.origFuncs) * 100).toFixed(1);
			console.log(
				`  snapshot: ${s.nonZeroPages} pages (${mib(s.rawMemoryBytes)} -> ${mib(s.snapshotBlobBytes)} LZ4, ` +
				`${s.numSpans} spans, capture ${s.captureMs} ms)`,
			);
			console.log(
				`  dce: ${s.origFuncs} -> ${s.dceFuncs} funcs (-${pct}%), ` +
				`${mib(s.origWasmBytes)} -> ${mib(s.dceWasmBytes)} wasm (${s.dceMs} ms)`,
			);
		}
	}
	if (res.headerPath) console.log(`  header: ${res.headerPath}`);
}

main(process.argv.slice(2)).catch((e: Error) => {
	console.error(`rekernel: ${e.message}`);
	process.exit(1);
});
