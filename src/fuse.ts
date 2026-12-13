// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Multicall bitcode fusion engine: links multiple C/C++/Rust/bitcode programs
// into a single CONFIG_KW_UNIKERNEL Linux 7.3 kernel with:
//   - `-fembed-bitcode` / `.llvmbc` / `rekernel.bc` extraction + whole-program IR LTO
//   - per-program `kw_prog_<name>_*` symbol localization & `main` -> `kw_prog_<name>_main`
//   - C multicall dispatch table wired into `kw_unikernel_main` + in-guest `execve`
//   - closed-world `kw_uk_syscall(NR, ...)` reachability scan & `sys_call_table` pruning
//   - Binaryen `wasm-opt -O3 --converge --remove-unused-module-elements --dae`
//   - `wasm2c` AOT + host ThinLTO + PGO (`PROFILE`) + BusyBox `argv[0]` host runner

import { execFileSync, spawnSync } from "node:child_process";
import {
	chmodSync,
	copyFileSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	rmSync,
	statSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { gzipSync } from "node:zlib";
import {
	discoverEmbeddedBitcodeBinaries,
	findExecutable,
	resolveToolchain,
	WASM64_FEATURE_FLAGS,
} from "./cc-wrapper.ts";
import { RootfsOverlay } from "./cpio.ts";
import { generateMulticallDispatchC, type MulticallProgramSpec } from "./multicall.ts";
import {
	createWasmCustomSection,
	extractEmbeddedBitcode,
	generateCtorsRunnerAsm,
	generatePrunedSyscallTableC,
	isBitcodeBytes,
	isWasmBytes,
	KERNEL_BOOT_SYSCALLS,
	localizeProgramObject,
	pruneKernelSyscallTable,
	sanitizeProgId,
	scanReachableSyscalls,
	scanSyscallsInLlvmIr,
} from "./wasm-obj.ts";

export interface ProgramSourceConfig {
	sources: string[];
	cflags?: string[];
	includeDirs?: string[];
}

export type ProgramInput = string | string[] | ProgramSourceConfig;

export interface FuseOptions {
	/** Map of guest path (e.g. "/usr/bin/a") to source/object/bitcode input(s). */
	programs?: Record<string, ProgramInput>;
	/** Optional host rootfs/layer directory to scan for bitcode-embedded binaries (`rekernel-cc`). */
	bitcodeLayerDir?: string;
	/** Output native binary path (or `.a` archive when `lib: true`). */
	output: string;
	/** Path to CONFIG_KW_UNIKERNEL link kit (`kernel/` + `sysroot/`). */
	kitDir?: string;
	/** Optional LLVM bitcode kernel (`vmlinux.bc`) for cross-kernel ThinLTO. */
	vmlinuxBc?: string;
	/** Optional guest rootfs directory or cpio overlay to embed in initrd. */
	rootfsDir?: string;
	baseInitrd?: string;
	/** Extra COPY entries into embedded rootfs. */
	copies?: { sources: string[]; dest: string }[];
	/** Base directory for resolving relative COPY / source paths. */
	contextDir?: string;
	/** Default ENTRYPOINT + CMD args. */
	entrypoint?: string[];
	cmd?: string[];
	/** Baked guest environment variables. */
	env?: Record<string, string>;
	/** Guest RAM in MiB (default: 64). */
	memoryMiB?: number;
	/** Kernel command line (default: "console=hvc0 quiet"). */
	cmdline?: string;
	/** Enable closed-world syscall pruning (default: true). */
	pruneSyscalls?: boolean;
	/** Prune even if a dynamic syscall callsite is detected (default: false). */
	forcePruneSyscalls?: boolean;
	/** Additional syscall numbers to keep alongside statically discovered ones. */
	keepSyscalls?: number[];
	/** Optional path to write the generated pruned `sys_call_table` C file. */
	emitPrunedSyscallTable?: string;
	/** Enable whole-program bitcode IR optimization (`llvm-link` + `opt -O3`, default: true). */
	wholeProgramBitcodeLto?: boolean;
	/** Enable Binaryen `wasm-opt -O3 --converge --remove-unused-module-elements --dae` (default: true). */
	wasmOpt?: boolean;
	/** Optional path to also save the sealed `.wasm` module. */
	emitWasm?: string;
	/** Emit a static library `.a` + `unkernel_w2c.h` instead of a standalone executable. */
	lib?: boolean;
	/** Enable host ThinLTO across wasm2c shards (default: true). */
	lto?: boolean;
	/** Enable PGO using `profile` workload commands. */
	pgo?: boolean;
	/** Representative PROFILE workload command(s) (separated by `&&` or `;`). */
	profile?: string;
	/** Host C optimization level (default: "O3"). */
	opt?: "O0" | "O1" | "O2" | "O3";
	/** Number of wasm2c C shards. */
	shards?: number;
	/** Override path to wasm2c binary. */
	wasm2c?: string;
	/** Override path to host C compiler. */
	cc?: string;
	/** Override path to wasm-opt binary. */
	wasmOptBin?: string;
	/** Skip native wasm2c compilation (only emit `.wasm` to `output`). */
	wasmOnly?: boolean;
}

export interface FuseProgramReport {
	guestPath: string;
	name: string;
	id: string;
	entrySymbol: string;
	entryArity: number;
	localizedSymbols: number;
	ctorCount: number;
	usedBitcodeFusion: boolean;
}

export interface FuseResult {
	outputPath: string;
	headerPath?: string;
	wasmPath?: string;
	binaryBytes: number;
	rawWasmBytes: number;
	optimizedWasmBytes: number;
	wasmBytesSaved: number;
	initrdBytes: number;
	programs: FuseProgramReport[];
	syscallsScannedFunctions: number;
	reachableSyscalls: number[];
	dynamicSyscallSites: string[];
	syscallsPruned: number;
	syscallsKept: number;
	syscallsTotal: number;
	bitcodeFusedPrograms: number;
	wasmOptUsed: boolean;
	ltoUsed: boolean;
	pgoUsed: boolean;
	elapsedMs: number;
}

interface KernelLinkKit {
	version: number;
	lds: string;
	inputs: string[];
	flags: string[];
}

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..");
const unkernelLocalizeMjs = path.join(repoRoot, "unkernel/unikernel/tools/localize-wasm-obj.mjs");
const unkernelNativeTs = path.join(repoRoot, "unkernel/unikernel/tools/native.ts");
const unkernelIncludeDir = path.join(repoRoot, "unkernel/unikernel/include");
const rekernelHostSrc = path.join(here, "host/rekernel-host.c");

const WASM_OPT_FEATURE_FLAGS: readonly string[] = [
	"--enable-memory64",
	"--enable-simd",
	"--enable-relaxed-simd",
	"--enable-tail-call",
	"--enable-extended-const",
	"--enable-exception-handling",
	"--enable-multivalue",
	"--enable-bulk-memory",
	"--enable-sign-ext",
	"--enable-nontrapping-float-to-int",
	"--enable-mutable-globals",
	"--enable-reference-types",
];

function stripCustomSections(wasm: Uint8Array, shouldDrop: (name: string) => boolean): Buffer[] {
	if (!isWasmBytes(wasm)) throw new Error("not a WebAssembly module");
	const parts: Buffer[] = [Buffer.from(wasm.subarray(0, 8))];
	let p = 8;
	const leb = () => {
		let v = 0;
		let s = 1;
		let c = 0;
		do {
			c = wasm[p++]!;
			v += (c & 0x7f) * s;
			s *= 128;
		} while (c & 0x80);
		return v;
	};
	while (p < wasm.length) {
		const start = p;
		const id = wasm[p++]!;
		const size = leb();
		const body = p;
		let name: string | undefined;
		if (id === 0) {
			const n = leb();
			name = Buffer.from(wasm.buffer, wasm.byteOffset + p, n).toString("utf8");
		}
		p = body + size;
		if (!(id === 0 && name !== undefined && shouldDrop(name))) {
			parts.push(Buffer.from(wasm.subarray(start, p)));
		}
	}
	return parts;
}

function attachUnkernelSections(
	wasmBytes: Uint8Array,
	initrd: Uint8Array | undefined,
	cmdline: string,
	memoryMiB: number,
	name: string,
): Buffer {
	const enc = new TextEncoder();
	const parts = stripCustomSections(wasmBytes, (n) => n.startsWith("unkernel."));
	if (initrd && initrd.length > 0) {
		parts.push(createWasmCustomSection("unkernel.initrd", initrd));
	}
	parts.push(createWasmCustomSection("unkernel.cmdline", enc.encode(cmdline)));
	const meta = { version: 1, name, memoryMiB, net: false, cmdline };
	parts.push(createWasmCustomSection("unkernel.unikernel", enc.encode(JSON.stringify(meta))));
	return Buffer.concat(parts);
}

function findLlvmProfdata(clangPath: string): string | undefined {
	const clangDir = path.isAbsolute(clangPath) ? path.dirname(clangPath) : "";
	const found = findExecutable(["LLVM_PROFDATA"], [
		clangDir ? path.join(clangDir, "llvm-profdata") : "",
		"/usr/lib/llvm-22/bin/llvm-profdata",
		"/opt/homebrew/opt/llvm/bin/llvm-profdata",
		"llvm-profdata-22",
		"llvm-profdata",
	]);
	if (found) return found;
	if (process.platform === "darwin") {
		try {
			const p = execFileSync("xcrun", ["-f", "llvm-profdata"], {
				encoding: "utf8",
				stdio: ["ignore", "pipe", "ignore"],
			}).trim();
			if (p && existsSync(p)) return p;
		} catch {}
	}
	return undefined;
}

function findHostCompiler(override?: string): string {
	if (override) return override;
	if (process.env.REKERNEL_CC) return process.env.REKERNEL_CC;
	if (process.env.UNKERNEL_NATIVE_CC) return process.env.UNKERNEL_NATIVE_CC;
	return findExecutable([], [
		"/usr/lib/llvm-22/bin/clang",
		"/opt/homebrew/opt/llvm/bin/clang",
		"clang",
		"gcc",
		"cc",
	]) ?? "cc";
}

function splitProfileCommands(profile: string): string[][] {
	// Split `cmd1 arg1 && cmd2 arg2` into argv arrays for direct execution against the multicall binary
	const segments = profile
		.split(/\s*(?:&&|;)\s*/)
		.map((s) => s.trim())
		.filter(Boolean);
	return segments.map((seg) => {
		const args: string[] = [];
		let cur = "";
		let quote: "'" | '"' | null = null;
		for (let i = 0; i < seg.length; i++) {
			const ch = seg[i]!;
			if (quote) {
				if (ch === "\\" && quote === '"' && i + 1 < seg.length) cur += seg[++i]!;
				else if (ch === quote) quote = null;
				else cur += ch;
			} else if (ch === "'" || ch === '"') {
				quote = ch;
			} else if (/\s/.test(ch)) {
				if (cur.length > 0) { args.push(cur); cur = ""; }
			} else {
				cur += ch;
			}
		}
		if (cur.length > 0) args.push(cur);
		return args;
	}).filter((a) => a.length > 0);
}

function normalizeProgramInput(input: ProgramInput, baseDir: string): ProgramSourceConfig {
	if (typeof input === "string") {
		return { sources: [path.resolve(baseDir, input)] };
	}
	if (Array.isArray(input)) {
		return { sources: input.map((s) => path.resolve(baseDir, s)) };
	}
	return {
		sources: input.sources.map((s) => path.resolve(baseDir, s)),
		cflags: input.cflags,
		includeDirs: input.includeDirs?.map((d) => path.resolve(baseDir, d)),
	};
}

function getClangResourceDir(clang: string): string {
	try {
		return execFileSync(clang, ["--print-resource-dir"], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "ignore"],
		}).trim();
	} catch {
		return "";
	}
}

function compileHostExecutable(opts: {
	cc: string;
	libPath: string;
	headerDir: string;
	outputPath: string;
	binaryName: string;
	opt: string;
	lto: boolean;
	pgoGenerate?: string;
	pgoUse?: string;
}): void {
	const ccDir = path.isAbsolute(opts.cc) ? path.dirname(opts.cc) : "";
	const llvmRanlib = findExecutable(["LLVM_RANLIB"], [
		ccDir ? path.join(ccDir, "llvm-ranlib") : "",
		"/usr/lib/llvm-22/bin/llvm-ranlib",
		"/opt/homebrew/opt/llvm/bin/llvm-ranlib",
		"llvm-ranlib-22",
		"llvm-ranlib",
	]);
	if (opts.lto && llvmRanlib) {
		// Ensure ThinLTO archive symbol index is recognized by lld/ld64
		spawnSync(llvmRanlib, [opts.libPath], { stdio: ["ignore", "ignore", "pipe"] });
	}

	const args = [
		`-${opts.opt}`,
		`-I${opts.headerDir}`,
		`-I${unkernelIncludeDir}`,
		`-DREKERNEL_BIN_NAME=${JSON.stringify(opts.binaryName)}`,
		"-fstack-protector-strong",
		"-ftrivial-auto-var-init=zero",
	];
	if (process.platform === "darwin") args.push("-Wno-deprecated-declarations");
	if (opts.lto) {
		args.push("-flto=thin");
		const matchingLld = findExecutable([], [
			ccDir ? path.join(ccDir, "ld.lld") : "",
			"ld.lld",
		]);
		if (matchingLld && process.platform === "linux") {
			args.push(`-fuse-ld=${matchingLld}`, "-Wl,--lto-O3", "-Wl,--icf=safe");
		}
	}
	if (opts.pgoGenerate) {
		args.push(`-fprofile-generate=${path.resolve(opts.pgoGenerate)}`);
	} else if (opts.pgoUse) {
		args.push(
			`-fprofile-use=${path.resolve(opts.pgoUse)}`,
			"-Wno-profile-instr-out-of-date",
			"-Wno-profile-instr-unprofiled",
		);
	}
	mkdirSync(path.dirname(opts.outputPath), { recursive: true });
	args.push(rekernelHostSrc, opts.libPath, "-lm", "-lpthread", "-o", opts.outputPath);
	execFileSync(opts.cc, args, { stdio: "inherit" });
	chmodSync(opts.outputPath, 0o755);
}

/**
 * Fuse multiple C/C++/object/bitcode programs into a single CONFIG_KW_UNIKERNEL
 * Linux 7.3 unikernel binary (or static library) with multicall dispatch,
 * whole-program bitcode LTO, closed-world syscall pruning, Binaryen DCE, and
 * optional PGO indirect-call promotion.
 */
export async function fuseUnikernel(opts: FuseOptions): Promise<FuseResult> {
	const t0 = performance.now();
	const contextDir = path.resolve(opts.contextDir ?? ".");
	const tc = resolveToolchain(opts.kitDir);
	if (!tc.kernelDir || !tc.sysrootDir) {
		throw new Error(
			"unikernel link kit not found: pass --kit DIR or set REKERNEL_KIT / KW_UK_KIT",
		);
	}
	const kitJsonPath = path.join(tc.kernelDir, "link-kit.json");
	if (!existsSync(kitJsonPath)) {
		throw new Error(
			`unikernel link-kit.json not found at ${kitJsonPath} (build once with: kernel/build.sh unikernel-base)`,
		);
	}
	if (!tc.wasmLd) {
		throw new Error("patched wasm-ld not found: set REKERNEL_WASM_LD / KW_UK_WASM_LD");
	}
	const libcPath = path.join(tc.sysrootDir, "lib/libc.a");
	if (!existsSync(libcPath)) {
		throw new Error(`unikernel musl sysroot libc.a not found at ${libcPath}`);
	}

	const kit = JSON.parse(readFileSync(kitJsonPath, "utf8")) as KernelLinkKit;
	const outPath = path.resolve(opts.output);
	const binaryName = path.basename(outPath).replace(/\.(wasm|a)$/, "") || "rekernel-box";
	const memoryMiB = opts.memoryMiB ?? 64;
	const cmdline = opts.cmdline ?? "console=hvc0 quiet";
	const doBitcodeLto = opts.wholeProgramBitcodeLto !== false;
	const doPruneSyscalls = opts.pruneSyscalls !== false;
	const doWasmOpt = opts.wasmOpt !== false;
	const useLto = opts.lto !== false;
	const hostOpt = opts.opt ?? "O3";
	const wasmOptBin = opts.wasmOptBin ?? tc.wasmOpt;

	const work = mkdtempSync(path.join(tmpdir(), "rekernel-fuse-"));
	try {
		// 1. Collect all programs (explicit map + auto-discovered bitcode binaries from layer dir)
		const programEntries: { guestPath: string; config: ProgramSourceConfig }[] = [];
		const seenPaths = new Set<string>();

		if (opts.programs) {
			for (const [rawGuest, input] of Object.entries(opts.programs)) {
				const guestPath = rawGuest.startsWith("/") ? rawGuest : `/usr/bin/${rawGuest}`;
				seenPaths.add(guestPath);
				programEntries.push({
					guestPath,
					config: normalizeProgramInput(input, contextDir),
				});
			}
		}

		if (opts.bitcodeLayerDir && existsSync(opts.bitcodeLayerDir)) {
			const discovered = discoverEmbeddedBitcodeBinaries(path.resolve(opts.bitcodeLayerDir));
			for (let i = 0; i < discovered.length; i++) {
				const d = discovered[i]!;
				if (seenPaths.has(d.guestPath)) continue;
				const extractedBc = path.join(work, `discovered_${i}_${sanitizeProgId(d.guestPath)}.bc`);
				writeFileSync(extractedBc, d.bitcode);
				seenPaths.add(d.guestPath);
				programEntries.push({
					guestPath: d.guestPath,
					config: { sources: [extractedBc] },
				});
			}
		}

		if (programEntries.length === 0) {
			throw new Error("no programs provided or discovered with embedded bitcode");
		}

		// Assign unique sanitized C identifiers per program
		const usedIds = new Set<string>();
		const allocateId = (guestPath: string): string => {
			const base = sanitizeProgId(guestPath);
			if (!usedIds.has(base)) {
				usedIds.add(base);
				return base;
			}
			let n = 2;
			while (usedIds.has(`${base}_${n}`)) n++;
			const id = `${base}_${n}`;
			usedIds.add(id);
			return id;
		};

		const clangRes = getClangResourceDir(tc.clang);
		const baseIncludeFlags = [
			"-nostdinc",
			"-isystem", path.join(tc.sysrootDir, "include"),
			...(clangRes ? ["-isystem", path.join(clangRes, "include")] : []),
		];

		const multicallSpecs: MulticallProgramSpec[] = [];
		const programReports: FuseProgramReport[] = [];
		const programLinkObjs: string[] = [];
		const irDiscoveredSyscalls = new Set<number>();
		let bitcodeFusedPrograms = 0;

		// 2. Compile / fuse bitcode / localize each program under kw_prog_<id>_*
		for (let pIdx = 0; pIdx < programEntries.length; pIdx++) {
			const { guestPath, config } = programEntries[pIdx]!;
			const progName = path.posix.basename(guestPath);
			const progId = allocateId(guestPath);
			const progWork = path.join(work, `prog_${pIdx}_${progId}`);
			mkdirSync(progWork, { recursive: true });

			const progBcFiles: string[] = [];
			const progObjFiles: string[] = [];
			const progIncludeFlags = [
				...baseIncludeFlags,
				...(config.includeDirs ?? []).flatMap((d) => ["-I", d]),
			];

			for (let sIdx = 0; sIdx < config.sources.length; sIdx++) {
				const src = config.sources[sIdx]!;
				if (!existsSync(src)) {
					throw new Error(`program "${guestPath}" input not found: ${src}`);
				}
				const ext = path.extname(src).toLowerCase();
				if (ext === ".c" || ext === ".cc" || ext === ".cpp" || ext === ".cxx") {
					const isCpp = ext !== ".c";
					const compiler = isCpp ? tc.clangxx : tc.clang;
					const commonArgs = [
						"--target=wasm64-unknown-unknown",
						"-O2",
						...WASM64_FEATURE_FLAGS,
						"-D__linux__=1",
						"-D__unix__=1",
						"-D__unkernel__=1",
						...progIncludeFlags,
						...(isCpp ? ["-fno-exceptions", "-fno-rtti"] : []),
						...(config.cflags ?? []),
					];
					if (doBitcodeLto && tc.llvmLink && tc.opt) {
						const bcPath = path.join(progWork, `s${sIdx}_${path.basename(src, ext)}.bc`);
						execFileSync(compiler, [...commonArgs, "-emit-llvm", "-c", src, "-o", bcPath], {
							stdio: "inherit",
						});
						progBcFiles.push(bcPath);
					} else {
						const obj = path.join(progWork, `s${sIdx}_${path.basename(src, ext)}.o`);
						execFileSync(compiler, [...commonArgs, "-c", src, "-o", obj], { stdio: "inherit" });
						progObjFiles.push(obj);
					}
				} else if (ext === ".bc") {
					progBcFiles.push(src);
				} else {
					const raw = new Uint8Array(readFileSync(src));
					const embedded = extractEmbeddedBitcode(raw);
					if (doBitcodeLto && embedded.length > 0 && tc.llvmLink && tc.opt) {
						for (let k = 0; k < embedded.length; k++) {
							const bcPath = path.join(progWork, `emb_${sIdx}_${k}.bc`);
							writeFileSync(bcPath, embedded[k]!);
							progBcFiles.push(bcPath);
						}
					} else if (isBitcodeBytes(raw)) {
						progBcFiles.push(src);
					} else {
						progObjFiles.push(src);
					}
				}
			}

			let usedBitcodeFusion = false;
			if (progBcFiles.length > 0) {
				usedBitcodeFusion = true;
				bitcodeFusedPrograms++;
				const mergedBc = path.join(progWork, `${progId}_merged.bc`);
				if (progBcFiles.length === 1) {
					copyFileSync(progBcFiles[0]!, mergedBc);
				} else {
					if (!tc.llvmLink) throw new Error("llvm-link not found (required for bitcode fusion)");
					execFileSync(tc.llvmLink, [...progBcFiles, "-o", mergedBc], { stdio: "inherit" });
				}

				// Run whole-program LLVM IR optimization across all TUs of this program
				let optBc = mergedBc;
				if (tc.opt) {
					optBc = path.join(progWork, `${progId}_opt.bc`);
					execFileSync(tc.opt, ["-O3", mergedBc, "-o", optBc], { stdio: "inherit" });
				}

				// Optionally scan LLVM IR text for direct kw_uk_syscall() constants
				if (tc.llvmDis) {
					try {
						const irText = execFileSync(tc.llvmDis, [optBc, "-o", "-"], {
							encoding: "utf8",
							maxBuffer: 64 * 1024 * 1024,
							stdio: ["ignore", "pipe", "ignore"],
						});
						for (const nr of scanSyscallsInLlvmIr(irText)) irDiscoveredSyscalls.add(nr);
					} catch {}
				}

				// Lower optimized whole-program bitcode to wasm64 relocatable object
				const bcObj = path.join(progWork, `${progId}_bc.o`);
				execFileSync(tc.clang, [
					"--target=wasm64-unknown-unknown",
					"-O3",
					...WASM64_FEATURE_FLAGS,
					"-Wno-override-module",
					"-c", optBc,
					"-o", bcObj,
				], { stdio: "inherit" });
				progObjFiles.unshift(bcObj);
			}

			// Combine program's objects into a single relocatable wasm64 object (WITHOUT libc)
			const progReloc = path.join(progWork, `${progId}_reloc.o`);
			if (progObjFiles.length === 1 && isWasmBytes(new Uint8Array(readFileSync(progObjFiles[0]!)))) {
				copyFileSync(progObjFiles[0]!, progReloc);
			} else {
				execFileSync(tc.wasmLd, ["-mwasm64", "-r", ...progObjFiles, "-o", progReloc], {
					stdio: "inherit",
				});
			}

			// Localize all defined symbols as `kw_prog_<id>_*` and rename entry to `kw_prog_<id>_main`
			const localized = localizeProgramObject(new Uint8Array(readFileSync(progReloc)), progId);
			const progLocalPath = path.join(work, `prog_${progId}_local.o`);
			writeFileSync(progLocalPath, localized.bytes);
			programLinkObjs.push(progLocalPath);

			let ctorRunnerSymbol: string | undefined;
			if (localized.ctorNames.length > 0) {
				ctorRunnerSymbol = `kw_prog_${progId}_run_ctors`;
				const ctorAsm = path.join(work, `prog_${progId}_ctors.S`);
				const ctorObj = path.join(work, `prog_${progId}_ctors.o`);
				writeFileSync(ctorAsm, generateCtorsRunnerAsm(ctorRunnerSymbol, localized.ctorNames));
				execFileSync(tc.clang, ["--target=wasm64-unknown-unknown", "-c", ctorAsm, "-o", ctorObj], {
					stdio: "inherit",
				});
				programLinkObjs.push(ctorObj);
			}

			multicallSpecs.push({
				guestPath,
				name: progName,
				id: progId,
				entrySymbol: localized.entrySymbol,
				entryArity: localized.entryArity,
				ctorRunnerSymbol,
			});

			programReports.push({
				guestPath,
				name: progName,
				id: progId,
				entrySymbol: localized.entrySymbol,
				entryArity: localized.entryArity,
				localizedSymbols: localized.localizedCount,
				ctorCount: localized.ctorNames.length,
				usedBitcodeFusion,
			});
		}

		// 3. Generate & compile C multicall dispatch table (wired into kw_unikernel_main + execve)
		const defaultCmd = [...(opts.entrypoint ?? []), ...(opts.cmd ?? [])];
		const dispatchC = path.join(work, "rekernel_multicall.c");
		const dispatchObj = path.join(work, "rekernel_multicall.o");
		writeFileSync(
			dispatchC,
			generateMulticallDispatchC({
				programs: multicallSpecs,
				binaryName,
				defaultCmd,
				env: opts.env,
			}),
		);
		execFileSync(tc.clang, [
			"--target=wasm64-unknown-unknown",
			"-O2",
			...WASM64_FEATURE_FLAGS,
			"-D__linux__=1",
			"-D__unix__=1",
			"-D__unkernel__=1",
			...baseIncludeFlags,
			"-c", dispatchC,
			"-o", dispatchObj,
		], { stdio: "inherit" });

		// 4. Relocatable link: multicall dispatcher + all localized programs + shared musl libc.a
		const collectionReloc = path.join(work, "collection.o");
		const relocInputs = [dispatchObj, ...programLinkObjs, libcPath];
		const compilerRt = path.join(tc.sysrootDir, "lib/libcompiler_rt.a");
		if (existsSync(compilerRt)) relocInputs.push(compilerRt);
		execFileSync(tc.wasmLd, ["-mwasm64", "-r", ...relocInputs, "-o", collectionReloc], {
			stdio: "inherit",
		});

		// 5. Closed-world constant kw_uk_syscall(NR, ...) scan on fused collection + libc
		const collectionBytes = new Uint8Array(readFileSync(collectionReloc));
		const scan = scanReachableSyscalls(collectionBytes);
		const keepSyscalls = new Set<number>([
			...KERNEL_BOOT_SYSCALLS,
			...scan.reachableSyscalls,
			...irDiscoveredSyscalls,
			...(opts.keepSyscalls ?? []),
		]);

		// 6. Isolate collection symbols from Linux vmlinux (keep only kw_unikernel_entry)
		const localizeMod = await import(pathToFileURL(unkernelLocalizeMjs).href) as {
			localizeWasmObject: (buf: Buffer, keep: Set<string>) => {
				bytes: Buffer;
				kept: string[];
				strongUndefinedSyms: string[];
				ctorNames: string[];
			};
			generateUserCtorsAsm: (ctorNames: string[]) => string;
		};
		const colLocal = localizeMod.localizeWasmObject(
			Buffer.from(collectionBytes),
			new Set(["kw_unikernel_entry"]),
		);
		if (!colLocal.kept.includes("kw_unikernel_entry")) {
			throw new Error("internal error: generated multicall dispatcher did not define kw_unikernel_entry");
		}
		const colLocalPath = path.join(work, "collection_local.o");
		writeFileSync(colLocalPath, colLocal.bytes);

		const finalUserObjs = [colLocalPath];
		if (colLocal.strongUndefinedSyms.includes("__uk_run_user_ctors") || colLocal.ctorNames.length > 0) {
			const ctorsAsm = path.join(work, "global_ctors.S");
			const ctorsObj = path.join(work, "global_ctors.o");
			writeFileSync(ctorsAsm, localizeMod.generateUserCtorsAsm(colLocal.ctorNames));
			execFileSync(tc.clang, ["--target=wasm64-unknown-unknown", "-c", ctorsAsm, "-o", ctorsObj], {
				stdio: "inherit",
			});
			finalUserObjs.push(ctorsObj);
		}

		// 7. Prune unreachable sys_call_table slots in vmlinux.o (or link vmlinux.bc with ThinLTO)
		const kernelInputs = kit.inputs.map((inp) =>
			inp.startsWith("-") || path.isAbsolute(inp) ? inp : path.join(tc.kernelDir!, inp),
		);
		const ldsPath = path.isAbsolute(kit.lds) ? kit.lds : path.join(tc.kernelDir, kit.lds);

		let syscallsPruned = 0;
		let syscallsKept = 0;
		let syscallsTotal = 0;

		const canPrune = doPruneSyscalls && (scan.dynamicCallsites.length === 0 || Boolean(opts.forcePruneSyscalls));
		if (opts.vmlinuxBc && existsSync(opts.vmlinuxBc)) {
			// Replace vmlinux.o with bitcode kernel for cross-kernel ThinLTO
			const vmIdx = kernelInputs.findIndex((p) => path.basename(p) === "vmlinux.o");
			if (vmIdx >= 0) kernelInputs[vmIdx] = path.resolve(opts.vmlinuxBc);
		} else if (canPrune) {
			const vmIdx = kernelInputs.findIndex((p) => path.basename(p) === "vmlinux.o");
			if (vmIdx >= 0 && existsSync(kernelInputs[vmIdx]!)) {
				const pruned = pruneKernelSyscallTable(
					new Uint8Array(readFileSync(kernelInputs[vmIdx]!)),
					keepSyscalls,
				);
				const prunedVmPath = path.join(work, "vmlinux_pruned.o");
				writeFileSync(prunedVmPath, pruned.bytes);
				kernelInputs[vmIdx] = prunedVmPath;
				syscallsTotal = pruned.totalSlots;
				syscallsKept = pruned.keptSlots;
				syscallsPruned = pruned.prunedSlots;

				if (opts.emitPrunedSyscallTable) {
					const tableC = generatePrunedSyscallTableC(pruned.keptSyscalls, pruned.totalSlots);
					mkdirSync(path.dirname(path.resolve(opts.emitPrunedSyscallTable)), { recursive: true });
					writeFileSync(path.resolve(opts.emitPrunedSyscallTable), tableC);
				}
			}
		} else if (doPruneSyscalls && scan.dynamicCallsites.length > 0) {
			console.warn(
				`rekernel: dynamic syscall callsite(s) detected (${scan.dynamicCallsites.join(", ")}); ` +
				`skipping sys_call_table pruning (pass --force-prune-syscalls to override)`,
			);
		}

		// 8. Final wasm-ld link into single fused Linux 7.3 + multicall userland module
		const rawWasm = path.join(work, "raw.wasm");
		const linkFlags = [...kit.flags];
		if (opts.vmlinuxBc) linkFlags.push("--lto-O3");
		execFileSync(tc.wasmLd, [
			"-mwasm64",
			`--script=${ldsPath}`,
			...linkFlags,
			...kernelInputs,
			...finalUserObjs,
			"-o", rawWasm,
		], { stdio: "inherit" });

		const rawWasmBytes = statSync(rawWasm).size;
		let optWasmPath = rawWasm;
		let wasmOptUsed = false;

		// 9. Binaryen closed-world optimization & DCE (eliminates pruned syscall handlers & dead kernel code)
		if (doWasmOpt && wasmOptBin && existsSync(wasmOptBin)) {
			// Strip the debug `name` section before invoking Binaryen: LLVM 22 can emit extended
			// name subsections that Binaryen rejects, and wasm2c always runs with `--no-debug-names`.
			const preOptWasm = path.join(work, "pre_opt.wasm");
			writeFileSync(
				preOptWasm,
				Buffer.concat(stripCustomSections(new Uint8Array(readFileSync(rawWasm)), (n) => n === "name")),
			);
			const optWasm = path.join(work, "opt.wasm");
			execFileSync(wasmOptBin, [
				preOptWasm,
				"-O3",
				"--converge",
				"--remove-unused-module-elements",
				"--dae",
				...WASM_OPT_FEATURE_FLAGS,
				"-o", optWasm,
			], { stdio: "inherit" });
			optWasmPath = optWasm;
			wasmOptUsed = true;
		}
		const optimizedWasmBytes = statSync(optWasmPath).size;

		// 10. Optional embedded rootfs overlay (initrd)
		let initrdBytes: Uint8Array | undefined;
		const hasOverlay = Boolean(opts.baseInitrd || opts.rootfsDir || (opts.copies && opts.copies.length > 0));
		if (hasOverlay) {
			const overlay = new RootfsOverlay();
			if (opts.baseInitrd && existsSync(opts.baseInitrd)) {
				overlay.loadBase(new Uint8Array(readFileSync(opts.baseInitrd)));
			}
			if (opts.rootfsDir && existsSync(opts.rootfsDir)) {
				overlay.copyHostPath(path.resolve(opts.rootfsDir), "/");
			}
			for (const step of opts.copies ?? []) {
				for (const srcRel of step.sources) {
					const srcAbs = path.resolve(contextDir, srcRel);
					if (!existsSync(srcAbs)) throw new Error(`COPY source not found: ${srcAbs}`);
					overlay.copyHostPath(srcAbs, step.dest);
				}
			}
			if (overlay.size > 0) {
				initrdBytes = new Uint8Array(gzipSync(overlay.toCpio(), { level: 9 }));
			}
		}

		// 11. Attach unkernel.* custom sections
		const sealedWasmBytes = attachUnkernelSections(
			new Uint8Array(readFileSync(optWasmPath)),
			initrdBytes,
			cmdline,
			memoryMiB,
			binaryName,
		);
		const sealedWasmPath = path.join(work, "sealed.wasm");
		writeFileSync(sealedWasmPath, sealedWasmBytes);

		let savedWasmPath: string | undefined;
		if (opts.emitWasm || opts.wasmOnly) {
			const targetWasm = path.resolve(opts.wasmOnly ? outPath : opts.emitWasm!);
			mkdirSync(path.dirname(targetWasm), { recursive: true });
			writeFileSync(targetWasm, sealedWasmBytes);
			savedWasmPath = targetWasm;
		}

		if (opts.wasmOnly) {
			return {
				outputPath: savedWasmPath!,
				wasmPath: savedWasmPath,
				binaryBytes: sealedWasmBytes.length,
				rawWasmBytes,
				optimizedWasmBytes,
				wasmBytesSaved: Math.max(0, rawWasmBytes - optimizedWasmBytes),
				initrdBytes: initrdBytes?.length ?? 0,
				programs: programReports,
				syscallsScannedFunctions: scan.scannedFunctions,
				reachableSyscalls: [...keepSyscalls].sort((a, b) => a - b),
				dynamicSyscallSites: scan.dynamicCallsites,
				syscallsPruned,
				syscallsKept,
				syscallsTotal,
				bitcodeFusedPrograms,
				wasmOptUsed,
				ltoUsed: useLto,
				pgoUsed: false,
				elapsedMs: Math.round(performance.now() - t0),
			};
		}

		// 12. wasm2c AOT + Host ThinLTO + optional PGO (`PROFILE`) + BusyBox multicall host binary
		const nativeMod = await import(pathToFileURL(unkernelNativeTs).href) as {
			buildNativeUnikernel: (o: Record<string, unknown>) => Promise<{
				outputPath: string;
				headerPath?: string;
				binaryBytes: number;
			}>;
		};
		const hostCc = findHostCompiler(opts.cc);

		if (opts.lib) {
			const built = await nativeMod.buildNativeUnikernel({
				input: sealedWasmPath,
				output: outPath,
				opt: hostOpt,
				shards: opts.shards,
				lto: useLto,
				lib: true,
				harden: true,
				wasm2c: opts.wasm2c,
				cc: hostCc,
			});
			return {
				outputPath: built.outputPath,
				headerPath: built.headerPath,
				wasmPath: savedWasmPath,
				binaryBytes: built.binaryBytes,
				rawWasmBytes,
				optimizedWasmBytes,
				wasmBytesSaved: Math.max(0, rawWasmBytes - optimizedWasmBytes),
				initrdBytes: initrdBytes?.length ?? 0,
				programs: programReports,
				syscallsScannedFunctions: scan.scannedFunctions,
				reachableSyscalls: [...keepSyscalls].sort((a, b) => a - b),
				dynamicSyscallSites: scan.dynamicCallsites,
				syscallsPruned,
				syscallsKept,
				syscallsTotal,
				bitcodeFusedPrograms,
				wasmOptUsed,
				ltoUsed: useLto,
				pgoUsed: false,
				elapsedMs: Math.round(performance.now() - t0),
			};
		}

		let pgoProfile: string | undefined;
		if (opts.pgo && opts.profile) {
			const profdataTool = findLlvmProfdata(hostCc);
			if (!profdataTool) {
				throw new Error("--pgo requested but llvm-profdata was not found");
			}
			const pgoDir = path.join(work, "pgo-raw");
			const instLib = path.join(work, "libuk_inst.a");
			const instBin = path.join(work, binaryName);
			mkdirSync(pgoDir, { recursive: true });

			await nativeMod.buildNativeUnikernel({
				input: sealedWasmPath,
				output: instLib,
				opt: hostOpt,
				shards: opts.shards,
				lto: false,
				lib: true,
				harden: true,
				pgoGenerate: pgoDir,
				wasm2c: opts.wasm2c,
				cc: hostCc,
			});
			compileHostExecutable({
				cc: hostCc,
				libPath: instLib,
				headerDir: work,
				outputPath: instBin,
				binaryName,
				opt: hostOpt,
				lto: false,
				pgoGenerate: pgoDir,
			});

			const profileCmds = splitProfileCommands(opts.profile);
			for (let k = 0; k < profileCmds.length; k++) {
				execFileSync(instBin, profileCmds[k]!, {
					stdio: "inherit",
					env: {
						...process.env,
						LLVM_PROFILE_FILE: path.join(pgoDir, `rekernel-${k}-%p.profraw`),
					},
				});
			}

			pgoProfile = path.join(work, "rekernel.profdata");
			execFileSync(profdataTool, ["merge", "-output", pgoProfile, pgoDir], { stdio: "inherit" });
		}

		const finalLib = path.join(work, "libuk_final.a");
		await nativeMod.buildNativeUnikernel({
			input: sealedWasmPath,
			output: finalLib,
			opt: hostOpt,
			shards: opts.shards,
			lto: useLto,
			lib: true,
			harden: true,
			pgoUse: pgoProfile,
			wasm2c: opts.wasm2c,
			cc: hostCc,
		});
		compileHostExecutable({
			cc: hostCc,
			libPath: finalLib,
			headerDir: work,
			outputPath: outPath,
			binaryName,
			opt: hostOpt,
			lto: useLto,
			pgoUse: pgoProfile,
		});

		const binaryBytes = statSync(outPath).size;
		return {
			outputPath: outPath,
			wasmPath: savedWasmPath,
			binaryBytes,
			rawWasmBytes,
			optimizedWasmBytes,
			wasmBytesSaved: Math.max(0, rawWasmBytes - optimizedWasmBytes),
			initrdBytes: initrdBytes?.length ?? 0,
			programs: programReports,
			syscallsScannedFunctions: scan.scannedFunctions,
			reachableSyscalls: [...keepSyscalls].sort((a, b) => a - b),
			dynamicSyscallSites: scan.dynamicCallsites,
			syscallsPruned,
			syscallsKept,
			syscallsTotal,
			bitcodeFusedPrograms,
			wasmOptUsed,
			ltoUsed: useLto,
			pgoUsed: Boolean(pgoProfile),
			elapsedMs: Math.round(performance.now() - t0),
		};
	} finally {
		rmSync(work, { recursive: true, force: true });
	}
}
