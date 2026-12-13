#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// wllvm-style `-fembed-bitcode` compiler wrapper (`rekernel-cc` / `rekernel-c++`).
//
// Compiles normally (either host ELF/Mach-O or wasm64-unkernel objects) AND
// embeds/saves LLVM bitcode (`.llvmbc` / `rekernel.bc`) alongside objects and
// linked executables so `RUN make` / `RUN cargo build` layers can automatically
// fuse their binaries into a single CONFIG_KW_UNIKERNEL kernel at `seal` time.
//
// Environment variables:
//   REKERNEL_TARGET       "wasm64" (default when REKERNEL_KIT/KW_UK_KIT set) or "host"
//   REKERNEL_KIT          Path to unkernel link kit (contains kernel/ and sysroot/)
//   REKERNEL_CLANG        Path to clang binary
//   REKERNEL_LLVM_BIN     Directory containing llvm-link / llvm-objcopy / llvm-ar
//   REKERNEL_WASM_LD      Path to patched wasm-ld
//   REKERNEL_REAL_CC      Underlying host C compiler in "host" mode (default: clang)
//   REKERNEL_BC_STORE     Optional directory to also index/save whole-program .bc files
//   REKERNEL_SAVE_BC      "1" to also write sidecar <output>.bc files

import { execFileSync, spawnSync } from "node:child_process";
import {
	chmodSync,
	copyFileSync,
	existsSync,
	lstatSync,
	mkdirSync,
	mkdtempSync,
	readdirSync,
	readFileSync,
	rmSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
	appendWasmCustomSection,
	extractEmbeddedBitcode,
	isBitcodeBytes,
	isElfBytes,
	isWasmBytes,
} from "./wasm-obj.ts";

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..");

export const WASM64_FEATURE_FLAGS: readonly string[] = [
	"-msimd128",
	"-mrelaxed-simd",
	"-mtail-call",
	"-mextended-const",
	"-mexception-handling",
	"-mllvm", "-wasm-enable-sjlj",
	"-mllvm", "-wasm-use-legacy-eh=false",
];

export interface ToolchainPaths {
	clang: string;
	clangxx: string;
	llvmLink?: string;
	llvmObjcopy?: string;
	llvmDis?: string;
	opt?: string;
	wasmLd?: string;
	wasmOpt?: string;
	kitDir?: string;
	sysrootDir?: string;
	kernelDir?: string;
}

function which(cmd: string): string | undefined {
	try {
		const out = execFileSync("which", [cmd], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "ignore"],
		}).trim();
		return out || undefined;
	} catch {
		return undefined;
	}
}

export function findExecutable(envVars: string[], candidates: string[]): string | undefined {
	for (const v of envVars) {
		const p = process.env[v];
		if (p && existsSync(p)) return p;
	}
	for (const c of candidates) {
		if (!c) continue;
		if (c.includes("/")) {
			if (existsSync(c)) return c;
		} else {
			const found = which(c);
			if (found && existsSync(found)) return found;
		}
	}
	return undefined;
}

export function resolveToolchain(kitOverride?: string): ToolchainPaths {
	const unkernelRoot = path.join(repoRoot, "unkernel");
	const kitDir = kitOverride ??
		process.env.REKERNEL_KIT ??
		process.env.KW_UK_KIT ??
		process.env.KW_UNIKERNEL_OUT ??
		(existsSync(path.join(unkernelRoot, "vendor/build/unikernel/kernel/link-kit.json"))
			? path.join(unkernelRoot, "vendor/build/unikernel")
			: undefined);

	const clang = findExecutable(["REKERNEL_CLANG", "KW_UK_CLANG", "CLANG"], [
		path.join(unkernelRoot, "vendor/toolchain/bin/clang"),
		"/usr/lib/llvm-22/bin/clang",
		"/opt/homebrew/opt/llvm/bin/clang",
		"clang-22",
		"clang",
	]) ?? "clang";

	const clangDir = path.isAbsolute(clang) ? path.dirname(clang) : "";
	const llvmBin = process.env.REKERNEL_LLVM_BIN ?? process.env.KW_UK_LLVM_BIN ?? clangDir;

	const clangxx = clang.replace(/clang([^/]*)$/, "clang++$1");
	const llvmLink = findExecutable(["REKERNEL_LLVM_LINK", "LLVM_LINK"], [
		llvmBin ? path.join(llvmBin, "llvm-link") : "",
		"/usr/lib/llvm-22/bin/llvm-link",
		"/opt/homebrew/opt/llvm/bin/llvm-link",
		"llvm-link-22",
		"llvm-link",
	]);
	const llvmObjcopy = findExecutable(["REKERNEL_LLVM_OBJCOPY", "LLVM_OBJCOPY"], [
		llvmBin ? path.join(llvmBin, "llvm-objcopy") : "",
		"/usr/lib/llvm-22/bin/llvm-objcopy",
		"/opt/homebrew/opt/llvm/bin/llvm-objcopy",
		"llvm-objcopy-22",
		"llvm-objcopy",
		"objcopy",
	]);
	const llvmDis = findExecutable(["REKERNEL_LLVM_DIS", "LLVM_DIS"], [
		llvmBin ? path.join(llvmBin, "llvm-dis") : "",
		"/usr/lib/llvm-22/bin/llvm-dis",
		"/opt/homebrew/opt/llvm/bin/llvm-dis",
		"llvm-dis-22",
		"llvm-dis",
	]);
	const opt = findExecutable(["REKERNEL_LLVM_OPT", "LLVM_OPT"], [
		llvmBin ? path.join(llvmBin, "opt") : "",
		"/usr/lib/llvm-22/bin/opt",
		"/opt/homebrew/opt/llvm/bin/opt",
		"opt-22",
		"opt",
	]);
	const wasmLd = findExecutable(["REKERNEL_WASM_LD", "KW_UK_WASM_LD", "WASM_LD"], [
		path.join(unkernelRoot, "vendor/toolchain/bin/wasm-ld"),
		path.join(unkernelRoot, "vendor/build/lld22/bin/lld"),
		llvmBin ? path.join(llvmBin, "wasm-ld") : "",
		"/opt/homebrew/opt/llvm/bin/wasm-ld",
		"wasm-ld",
	]);
	const wasmOpt = findExecutable(["REKERNEL_WASM_OPT", "WASM_OPT"], [
		path.join(unkernelRoot, "vendor/toolchain/binaryen/bin/wasm-opt"),
		"wasm-opt",
	]);

	const sysrootDir = process.env.KW_UK_SYSROOT ?? (kitDir ? path.join(kitDir, "sysroot") : undefined);
	const kernelDir = process.env.KW_UK_KERNEL_DIR ?? (kitDir ? path.join(kitDir, "kernel") : undefined);

	return {
		clang,
		clangxx,
		llvmLink,
		llvmObjcopy,
		llvmDis,
		opt,
		wasmLd,
		wasmOpt,
		kitDir,
		sysrootDir,
		kernelDir,
	};
}

function getClangResourceDir(compiler: string): string {
	try {
		return execFileSync(compiler, ["--print-resource-dir"], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "ignore"],
		}).trim();
	} catch {
		return "";
	}
}

function runSubprocess(bin: string, args: string[]): number {
	const r = spawnSync(bin, args, { stdio: "inherit" });
	if (r.error) throw r.error;
	return r.status ?? 1;
}

function sidecarBcPath(filePath: string): string {
	return `${filePath}.bc`;
}

function recordInBcStore(outPath: string, bcPath: string): void {
	const storeDir = process.env.REKERNEL_BC_STORE;
	if (!storeDir) return;
	mkdirSync(storeDir, { recursive: true });
	const absOut = path.resolve(outPath);
	const safeName = absOut.replace(/[^a-zA-Z0-9._-]/g, "_").replace(/^_+/, "");
	const storedBc = path.join(storeDir, `${safeName}.bc`);
	copyFileSync(bcPath, storedBc);

	const manifestPath = path.join(storeDir, "manifest.json");
	let manifest: Record<string, string> = {};
	if (existsSync(manifestPath)) {
		try {
			manifest = JSON.parse(readFileSync(manifestPath, "utf8")) as Record<string, string>;
		} catch {
			manifest = {};
		}
	}
	manifest[absOut] = storedBc;
	writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`);
}

function embedBitcodeIntoBinary(
	binaryPath: string,
	bcBytes: Uint8Array,
	tc: ToolchainPaths,
): boolean {
	if (!existsSync(binaryPath) || !isBitcodeBytes(bcBytes)) return false;
	const raw = new Uint8Array(readFileSync(binaryPath));
	if (isWasmBytes(raw)) {
		const updated = appendWasmCustomSection(raw, "rekernel.bc", bcBytes);
		writeFileSync(binaryPath, updated);
		return true;
	}
	if (isElfBytes(raw) && tc.llvmObjcopy) {
		const tmpBc = `${binaryPath}.rkbc.${process.pid}.tmp`;
		try {
			writeFileSync(tmpBc, bcBytes);
			const r = spawnSync(
				tc.llvmObjcopy,
				["--add-section", `.rekernel.bc=${tmpBc}`, binaryPath],
				{ stdio: ["ignore", "ignore", "pipe"] },
			);
			return r.status === 0;
		} finally {
			rmSync(tmpBc, { force: true });
		}
	}
	return false;
}

function collectBitcodeFilesFromInputs(
	inputPaths: string[],
	workDir: string,
): string[] {
	const bcFiles: string[] = [];
	let idx = 0;
	for (const p of inputPaths) {
		if (!existsSync(p)) continue;
		const buf = new Uint8Array(readFileSync(p));
		const extracted = extractEmbeddedBitcode(buf);
		if (extracted.length > 0) {
			for (const bc of extracted) {
				const out = path.join(workDir, `in_${idx++}.bc`);
				writeFileSync(out, bc);
				bcFiles.push(out);
			}
			continue;
		}
		const sidecar = sidecarBcPath(p);
		if (existsSync(sidecar)) {
			bcFiles.push(sidecar);
		}
	}
	return bcFiles;
}

function linkBitcodeModules(
	bcFiles: string[],
	outBcPath: string,
	tc: ToolchainPaths,
): boolean {
	if (bcFiles.length === 0) return false;
	if (bcFiles.length === 1) {
		copyFileSync(bcFiles[0]!, outBcPath);
		return true;
	}
	if (!tc.llvmLink) return false;
	const r = spawnSync(tc.llvmLink, [...bcFiles, "-o", outBcPath], {
		stdio: ["ignore", "pipe", "pipe"],
	});
	return r.status === 0 && existsSync(outBcPath);
}

interface ParsedCcArgs {
	compileOnly: boolean;
	preprocessOnly: boolean;
	assemblyOnly: boolean;
	relocatable: boolean;
	outputPath: string | null;
	srcFiles: string[];
	objFiles: string[];
	flags: string[];
	passthroughOnly: boolean;
}

function parseCcArgs(argv: string[]): ParsedCcArgs {
	let compileOnly = false;
	let preprocessOnly = false;
	let assemblyOnly = false;
	let relocatable = false;
	let outputPath: string | null = null;
	const srcFiles: string[] = [];
	const objFiles: string[] = [];
	const flags: string[] = [];

	const passthroughOnly =
		argv.length === 0 ||
		argv.includes("--version") ||
		argv.includes("-dumpversion") ||
		argv.includes("-dumpmachine") ||
		(argv.length === 1 && argv[0] === "-v") ||
		argv.some((a) =>
			a.startsWith("-print-") ||
			a.startsWith("--print-"),
		);

	const TWO_ARG = new Set([
		"-I", "-isystem", "-iquote", "-idirafter", "-include", "-imacros",
		"-D", "-U", "-MT", "-MQ", "-MF", "-Xpreprocessor", "-Xclang", "-mllvm",
		"-target", "--target", "-isysroot", "--sysroot", "-B", "-x", "-L", "-l",
		"-u", "-Xlinker", "-arch",
	]);

	for (let i = 0; i < argv.length; i++) {
		const a = argv[i]!;
		if (a === "-c") { compileOnly = true; flags.push(a); continue; }
		if (a === "-S") { compileOnly = true; assemblyOnly = true; flags.push(a); continue; }
		if (a === "-E" || a === "-M" || a === "-MM" || a === "-fsyntax-only") {
			compileOnly = true;
			preprocessOnly = true;
			flags.push(a);
			continue;
		}
		if (a === "-r" || a === "--relocatable") { relocatable = true; flags.push(a); continue; }
		if (a === "-o") {
			outputPath = argv[++i] ?? null;
			continue;
		}
		if (a.startsWith("-o") && a.length > 2) {
			outputPath = a.slice(2);
			continue;
		}
		if (TWO_ARG.has(a)) {
			flags.push(a);
			if (i + 1 < argv.length) flags.push(argv[++i]!);
			continue;
		}
		if (!a.startsWith("-")) {
			const ext = path.extname(a).toLowerCase();
			if (ext === ".o" || ext === ".a" || ext === ".lo" || ext === ".obj" || ext === ".bc" || ext === ".rlib") {
				objFiles.push(a);
			} else {
				srcFiles.push(a);
			}
			continue;
		}
		flags.push(a);
	}

	return {
		compileOnly,
		preprocessOnly,
		assemblyOnly,
		relocatable,
		outputPath,
		srcFiles,
		objFiles,
		flags,
		passthroughOnly,
	};
}

function defaultObjectName(srcPath: string): string {
	const base = path.basename(srcPath);
	const ext = path.extname(base);
	return `${ext ? base.slice(0, -ext.length) : base}.o`;
}

/**
 * Main entrypoint for `rekernel-cc` / `rekernel-c++`.
 */
export function runCcWrapper(mode: "cc" | "c++", argv: string[]): number {
	const tc = resolveToolchain();
	const targetMode = process.env.REKERNEL_TARGET ?? (tc.kitDir ? "wasm64" : "host");
	const compiler = targetMode === "host"
		? (mode === "c++"
			? (process.env.REKERNEL_REAL_CXX ?? tc.clangxx)
			: (process.env.REKERNEL_REAL_CC ?? tc.clang))
		: (mode === "c++" ? tc.clangxx : tc.clang);

	const parsed = parseCcArgs(argv);
	if (parsed.passthroughOnly) {
		if (targetMode === "wasm64" && argv.includes("-dumpmachine")) {
			process.stdout.write("wasm64-unknown-linux-musl\n");
			return 0;
		}
		return runSubprocess(compiler, argv);
	}

	const saveSidecar = process.env.REKERNEL_SAVE_BC === "1" || Boolean(process.env.REKERNEL_BC_STORE);
	const resDir = getClangResourceDir(compiler);

	const wasmBaseFlags = targetMode === "wasm64"
		? [
			"--target=wasm64-unknown-unknown",
			...WASM64_FEATURE_FLAGS,
			"-D__linux__=1",
			"-D__unix__=1",
			"-D__unkernel__=1",
			...(mode === "c++" ? ["-fno-exceptions"] : []),
			...(tc.sysrootDir
				? [
					"-nostdinc",
					"-isystem", path.join(tc.sysrootDir, "include"),
					...(resDir ? ["-isystem", path.join(resDir, "include")] : []),
				]
				: []),
			"-Qunused-arguments",
		]
		: [];

	// Preprocess / assembly-only / syntax-only: pass directly through
	if (parsed.preprocessOnly || parsed.assemblyOnly) {
		return runSubprocess(compiler, [...wasmBaseFlags, ...argv]);
	}

	// ---- Compile-only (`-c`): compile with embedded bitcode + optional sidecar `.bc` ----
	if (parsed.compileOnly) {
		const isAsm = parsed.srcFiles.some((s) => /\.[sS]$/.test(s));
		const filteredFlags = parsed.flags.filter((f) => f !== "-fembed-bitcode" && f !== "-fembed-bitcode-marker");
		const hasMllvm = [...wasmBaseFlags, ...filteredFlags].includes("-mllvm");
		const outArgs = parsed.outputPath ? ["-o", parsed.outputPath] : [];

		if (!isAsm && hasMllvm && parsed.srcFiles.length === 1) {
			// Clang rejects `-fembed-bitcode` combined with `-mllvm`: compile to bitcode first,
			// lower to `.o`, and embed `.llvmbc` custom section directly.
			const objPath = parsed.outputPath ?? defaultObjectName(parsed.srcFiles[0]!);
			const work = mkdtempSync(path.join(tmpdir(), "rekernel-bc-"));
			try {
				const bcTmp = path.join(work, "unit.bc");
				const cFlagsNoC = filteredFlags.filter((f) => f !== "-c");
				const r1 = runSubprocess(compiler, [
					...wasmBaseFlags,
					...cFlagsNoC,
					"-emit-llvm",
					"-c", parsed.srcFiles[0]!,
					"-o", bcTmp,
				]);
				if (r1 !== 0) return r1;

				const codegenFlags = cFlagsNoC.filter((f) =>
					f.startsWith("-O") || f.startsWith("-g") || f.startsWith("-m") || f.startsWith("-f"),
				);
				const r2 = runSubprocess(compiler, [
					...wasmBaseFlags.filter((f, idx, arr) =>
						f !== "-nostdinc" && f !== "-isystem" && arr[idx - 1] !== "-isystem" && !f.startsWith("-D"),
					),
					...codegenFlags,
					"-Wno-override-module",
					"-c", bcTmp,
					"-o", objPath,
				]);
				if (r2 !== 0) return r2;

				const bcBytes = new Uint8Array(readFileSync(bcTmp));
				const rawObj = new Uint8Array(readFileSync(objPath));
				if (isWasmBytes(rawObj)) {
					writeFileSync(objPath, appendWasmCustomSection(rawObj, ".llvmbc", bcBytes));
				} else {
					embedBitcodeIntoBinary(objPath, bcBytes, tc);
				}
				if (saveSidecar) {
					const bcPath = sidecarBcPath(objPath);
					writeFileSync(bcPath, bcBytes);
					recordInBcStore(objPath, bcPath);
				}
				return 0;
			} finally {
				rmSync(work, { recursive: true, force: true });
			}
		}

		const embedFlag = isAsm || hasMllvm ? [] : ["-fembed-bitcode"];
		const code = runSubprocess(compiler, [
			...wasmBaseFlags,
			...embedFlag,
			...filteredFlags,
			...parsed.srcFiles,
			...parsed.objFiles,
			...outArgs,
		]);
		if (code !== 0) return code;

		// Save sidecar .bc if requested or if host compiler didn't embed `.llvmbc`
		if (!isAsm && parsed.srcFiles.length === 1) {
			const objPath = parsed.outputPath ?? defaultObjectName(parsed.srcFiles[0]!);
			if (existsSync(objPath)) {
				const embedded = extractEmbeddedBitcode(new Uint8Array(readFileSync(objPath)));
				if (embedded.length > 0) {
					if (saveSidecar) {
						const bcPath = sidecarBcPath(objPath);
						writeFileSync(bcPath, embedded[0]!);
						recordInBcStore(objPath, bcPath);
					}
				} else {
					const bcPath = sidecarBcPath(objPath);
					const emitFlags = filteredFlags.filter((f) => f !== "-c");
					const r = spawnSync(
						compiler,
						[...wasmBaseFlags, ...emitFlags, "-emit-llvm", "-c", parsed.srcFiles[0]!, "-o", bcPath],
						{ stdio: ["ignore", "ignore", "pipe"] },
					);
					if (r.status === 0 && existsSync(bcPath)) {
						embedBitcodeIntoBinary(objPath, new Uint8Array(readFileSync(bcPath)), tc);
						if (!saveSidecar) rmSync(bcPath, { force: true });
						else recordInBcStore(objPath, bcPath);
					}
				}
			}
		}
		return 0;
	}

	// ---- Compile + Link (executable or relocatable `-r`) ----
	const outPath = parsed.outputPath ?? "a.out";
	const work = mkdtempSync(path.join(tmpdir(), "rekernel-cc-"));
	try {
		const compiledObjs: string[] = [];
		const linkFlags = parsed.flags.filter(
			(f) => f !== "-fembed-bitcode" && f !== "-fembed-bitcode-marker" && f !== "-r" && f !== "--relocatable",
		);
		const compileOnlyFlags = linkFlags.filter(
			(f) => !f.startsWith("-Wl,") && !f.startsWith("-L") && !f.startsWith("-l") && !f.startsWith("-u"),
		);
		const hasMllvm = [...wasmBaseFlags, ...compileOnlyFlags].includes("-mllvm");

		for (let i = 0; i < parsed.srcFiles.length; i++) {
			const src = parsed.srcFiles[i]!;
			const obj = path.join(work, `s${i}_${defaultObjectName(src)}`);
			const isAsm = /\.[sS]$/.test(src);
			if (!isAsm && hasMllvm) {
				const bcTmp = path.join(work, `s${i}.bc`);
				const r1 = runSubprocess(compiler, [
					...wasmBaseFlags,
					...compileOnlyFlags,
					"-emit-llvm",
					"-c", src,
					"-o", bcTmp,
				]);
				if (r1 !== 0) return r1;
				const r2 = runSubprocess(compiler, [
					...wasmBaseFlags.filter((f, idx, arr) =>
						f !== "-nostdinc" && f !== "-isystem" && arr[idx - 1] !== "-isystem" && !f.startsWith("-D"),
					),
					...compileOnlyFlags.filter((f) => f.startsWith("-O") || f.startsWith("-g") || f.startsWith("-m") || f.startsWith("-f")),
					"-Wno-override-module",
					"-c", bcTmp,
					"-o", obj,
				]);
				if (r2 !== 0) return r2;
				const bcBytes = new Uint8Array(readFileSync(bcTmp));
				const rawObj = new Uint8Array(readFileSync(obj));
				if (isWasmBytes(rawObj)) {
					writeFileSync(obj, appendWasmCustomSection(rawObj, ".llvmbc", bcBytes));
				} else {
					embedBitcodeIntoBinary(obj, bcBytes, tc);
				}
			} else {
				const code = runSubprocess(compiler, [
					...wasmBaseFlags,
					...(isAsm ? [] : ["-fembed-bitcode"]),
					...compileOnlyFlags,
					"-c", src,
					"-o", obj,
				]);
				if (code !== 0) return code;
			}
			compiledObjs.push(obj);
		}

		const allObjInputs = [...compiledObjs, ...parsed.objFiles];

		if (targetMode === "wasm64") {
			if (!tc.wasmLd) {
				console.error("rekernel-cc: wasm-ld not found (set REKERNEL_WASM_LD)");
				return 1;
			}
			// Produce a relocatable wasm64 object containing all program TUs (ready for multicall fusion!)
			const ldFlags: string[] = [];
			for (let i = 0; i < linkFlags.length; i++) {
				const f = linkFlags[i]!;
				if (f === "-L" || f === "-l" || f === "-u") {
					ldFlags.push(f, linkFlags[++i]!);
				} else if (f.startsWith("-L") || f.startsWith("-l") || f.startsWith("-u")) {
					ldFlags.push(f);
				}
			}
			const r = spawnSync(tc.wasmLd, ["-mwasm64", "-r", ...allObjInputs, ...ldFlags, "-o", outPath], {
				stdio: "inherit",
			});
			if (r.status !== 0) return r.status ?? 1;
			try { chmodSync(outPath, 0o755); } catch {}
		} else {
			// Host mode: link normally so `RUN make` / `make test` executes natively
			const code = runSubprocess(compiler, [...allObjInputs, ...linkFlags, "-o", outPath]);
			if (code !== 0) return code;
		}

		// Collect + link all LLVM bitcode from input objects/archives and embed into `outPath`
		const outBase = path.basename(outPath);
		const isConftest = outBase === "conftest" || outBase === "conftest.exe";
		if (!isConftest && existsSync(outPath)) {
			const bcFiles = collectBitcodeFilesFromInputs(allObjInputs, work);
			if (bcFiles.length > 0) {
				const mergedBc = path.join(work, "merged.bc");
				if (linkBitcodeModules(bcFiles, mergedBc, tc)) {
					const bcBytes = new Uint8Array(readFileSync(mergedBc));
					const embedded = embedBitcodeIntoBinary(outPath, bcBytes, tc);
					if (saveSidecar || !embedded) {
						const sidecar = sidecarBcPath(outPath);
						writeFileSync(sidecar, bcBytes);
						recordInBcStore(outPath, sidecar);
					} else {
						recordInBcStore(outPath, mergedBc);
					}
				}
			}
		}

		return 0;
	} finally {
		rmSync(work, { recursive: true, force: true });
	}
}

export interface DiscoveredBitcodeBinary {
	/** Guest path, e.g. "/usr/bin/mytool" */
	guestPath: string;
	/** Host file path to the binary or .bc file */
	hostPath: string;
	/** Extracted whole-program LLVM bitcode */
	bitcode: Uint8Array;
	/** Source format ("wasm" | "elf" | "bc" | "sidecar") */
	format: "wasm" | "elf" | "bc" | "sidecar";
}

/**
 * Scan a rootfs/layer directory (e.g. output of `RUN make install DESTDIR=...`)
 * for binaries carrying embedded LLVM bitcode (`.rekernel.bc` / `.llvmbc`) or
 * companion `.bc` sidecars, so `seal` can fuse them automatically.
 */
export function discoverEmbeddedBitcodeBinaries(
	rootDir: string,
	searchSubdirs: readonly string[] = ["usr/local/bin", "usr/bin", "bin", "usr/local/sbin", "usr/sbin", "sbin"],
): DiscoveredBitcodeBinary[] {
	const found: DiscoveredBitcodeBinary[] = [];
	const seenGuest = new Set<string>();

	const scanDir = (absDir: string, guestPrefix: string) => {
		if (!existsSync(absDir)) return;
		for (const name of readdirSync(absDir).sort()) {
			if (name.endsWith(".bc")) continue;
			const full = path.join(absDir, name);
			const st = lstatSync(full);
			if (!st.isFile()) continue;
			const guestPath = `/${guestPrefix}/${name}`.replace(/\/+/g, "/");
			if (seenGuest.has(guestPath)) continue;

			const raw = new Uint8Array(readFileSync(full));
			const embedded = extractEmbeddedBitcode(raw);
			if (embedded.length > 0) {
				const format = isBitcodeBytes(raw) ? "bc" : isWasmBytes(raw) ? "wasm" : "elf";
				found.push({ guestPath, hostPath: full, bitcode: embedded[0]!, format });
				seenGuest.add(guestPath);
				continue;
			}
			const sidecar = sidecarBcPath(full);
			if (existsSync(sidecar)) {
				const bcRaw = new Uint8Array(readFileSync(sidecar));
				if (isBitcodeBytes(bcRaw)) {
					found.push({ guestPath, hostPath: full, bitcode: bcRaw, format: "sidecar" });
					seenGuest.add(guestPath);
				}
			}
		}
	};

	for (const sub of searchSubdirs) {
		scanDir(path.join(rootDir, sub), sub);
	}
	return found;
}

if (import.meta.url === `file://${process.argv[1]}`) {
	const invoked = path.basename(process.argv[1] ?? "rekernel-cc");
	const modeArg = process.argv[2];
	if (modeArg === "--mode=cc" || modeArg === "--mode=c++") {
		const m = modeArg === "--mode=c++" ? "c++" : "cc";
		process.exit(runCcWrapper(m, process.argv.slice(3)));
	}
	const mode = invoked.includes("++") ? "c++" : "cc";
	process.exit(runCcWrapper(mode, process.argv.slice(2)));
}
