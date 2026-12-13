// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
//
// Native Full-SMP (`--mode fast`) Mach-O/ELF sealing backend.
// Links a prebuilt native-SMP Linux 7.3 kernel bitcode kit + musl bitcode +
// native-smp-init multicall runtime + optional user C/bitcode apps with
// Cross-Kernel LTO, splits into contiguous __UKTEXT/__UKKDATA/__UKUDATA
// segments, embeds the initrd, and compiles/links runtime/native-smp-host.c
// into a standalone native Mach-O (macOS arm64) or ELF (Linux x86_64/arm64) binary.

import { execFileSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import type { RekernelSpec } from "./dockerfile.ts";

export type NativeSmpArch = "arm64" | "x86_64";

export interface NativeSmpKitManifest {
	version: number;
	arch: NativeSmpArch;
	triple: string;
	kernelBc: string;
	kernelObj: string;
	builtinsObj: string;
	layoutLd: string;
	sysroot: string;
	libcBc?: string;
	libcAsm?: string;
}

export interface NativeSmpApp {
	/** Multicall command name (e.g. "smp-bench" or "/usr/local/bin/mytool"). */
	name: string;
	/** Source file (.c) or precompiled LLVM bitcode (.bc) path. */
	source: string;
	/** Entry C symbol name in source (default: "main"). */
	entrySymbol?: string;
}

export interface NativeSmpSealOptions {
	spec: RekernelSpec;
	initrdBytes: Uint8Array;
	output: string;
	/** Path to native-SMP kit directory (containing kit.json) or kernel.bc. */
	kitDir?: string;
	/** Optional compiled-in C or LLVM bitcode multicall apps. */
	apps?: NativeSmpApp[];
	/** Optimization level (default: "O2" for fast seal, "O3" when --opt O3). */
	opt?: "O0" | "O1" | "O2" | "O3";
	/** Enable ThinLTO/whole-program cross-kernel optimization (default: true). */
	lto?: boolean;
	/** Host C compiler override for native-smp-host.c. */
	cc?: string;
	/** Target architecture override (default: host process.arch). */
	arch?: NativeSmpArch;
	/** Target platform override (default: process.platform). */
	platform?: "darwin" | "linux";
}

export interface NativeSmpSealResult {
	outputPath: string;
	binaryBytes: number;
	textBytes: number;
	kdataBytes: number;
	udataBytes: number;
	relocCount: number;
	elapsedMs: number;
}

export interface SplitElfResult {
	textBin: Uint8Array;
	kdataBin: Uint8Array;
	udataBin: Uint8Array;
	kdataOff: bigint;
	udataOff: bigint;
	totalSz: bigint;
	relocs: Array<{ off: bigint; add: bigint }>;
	symbols: Record<string, bigint>;
}

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..");
const hostRuntimeSrc = path.join(repoRoot, "runtime/native-smp-host.c");
const initRuntimeSrc = path.join(repoRoot, "runtime/native-smp-init.c");

const R_X86_64_RELATIVE = 8;
const R_AARCH64_RELATIVE = 1027;

export function hostNativeArch(): NativeSmpArch {
	if (process.arch === "arm64") return "arm64";
	if (process.arch === "x64") return "x86_64";
	throw new Error(`unsupported host architecture for --mode fast: ${process.arch}`);
}

function which(cmd: string): string | undefined {
	try {
		return execFileSync("which", [cmd], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "ignore"],
		}).trim() || undefined;
	} catch {
		return undefined;
	}
}

function findLlvmTool(name: string): string {
	const candidates = [
		`/usr/lib/llvm-22/bin/${name}`,
		`/opt/homebrew/opt/llvm@22/bin/${name}`,
		`/opt/homebrew/opt/llvm/bin/${name}`,
		`/opt/homebrew/opt/lld/bin/${name}`,
		`/opt/homebrew/bin/${name}`,
		`${name}-22`,
		name,
	];
	for (const c of candidates) {
		if (c.startsWith("/")) {
			if (existsSync(c)) return c;
		} else {
			const found = which(c);
			if (found) return found;
		}
	}
	throw new Error(`required LLVM tool not found: ${name}`);
}

function findHostCompiler(override?: string): string {
	if (override) return override;
	if (process.env.REKERNEL_CC) return process.env.REKERNEL_CC;
	for (const c of [
		process.platform === "darwin" ? "/usr/bin/clang" : "/usr/lib/llvm-22/bin/clang",
		"clang",
		"cc",
	]) {
		if (c.startsWith("/")) {
			if (existsSync(c)) return c;
		} else {
			const found = which(c);
			if (found) return found;
		}
	}
	throw new Error("no host C compiler found (pass --cc PATH)");
}

/**
 * Pure-TypeScript LLVM IR pass: move all mutable userland globals into
 * `.udata` / `.ubss` so host COW `fork()` keeps per-process userland state
 * strictly MAP_PRIVATE while Linux kernel globals stay MAP_SHARED.
 */
export function tagUserlandGlobalsUdata(llvmIr: string): { ir: string; tagged: number } {
	const gvRe = /^(@(?:"[^"]+"|[^\s=]+)\s*=\s*(?:(?:internal|private|dso_local|linkonce|linkonce_odr|weak|weak_odr|common|appending|extern_weak|available_externally|unnamed_addr|local_unnamed_addr|hidden|protected|thread_local(?:\([^)]*\))?|addrspace\([^)]*\))\s+)*)(global\b.*)$/;
	const lines = llvmIr.split("\n");
	let tagged = 0;
	for (let i = 0; i < lines.length; i++) {
		const line = lines[i]!;
		if (!line.startsWith("@")) continue;
		const m = gvRe.exec(line);
		if (!m) continue;
		const prefix = m[1]!;
		const rest = m[2]!;
		const name = line.slice(0, line.indexOf("=")).trim();
		if (name.startsWith("@llvm.") || prefix.includes("thread_local")) continue;
		if (rest.includes(', section "')) continue;
		const sec = rest.includes("zeroinitializer") ? ".ubss" : ".udata";
		const trimmed = rest.replace(/\r$/, "");
		const metaIdx = trimmed.indexOf(", !");
		lines[i] = metaIdx !== -1
			? `${prefix}${trimmed.slice(0, metaIdx)}, section "${sec}"${trimmed.slice(metaIdx)}`
			: `${prefix}${trimmed}, section "${sec}"`;
		tagged++;
	}
	return { ir: lines.join("\n"), tagged };
}

/**
 * Pure-TypeScript ELF64 PIE splitter: extracts contiguous RX __UKTEXT,
 * MAP_SHARED __UKKDATA, MAP_PRIVATE __UKUDATA slices, relative relocations
 * (R_AARCH64_RELATIVE and R_X86_64_RELATIVE), and kernel entry symbol offsets.
 */
export function splitNativeSmpElf(elfData: Uint8Array): SplitElfResult {
	const view = new DataView(elfData.buffer, elfData.byteOffset, elfData.byteLength);
	if (elfData.length < 64 || elfData[0] !== 0x7f || elfData[1] !== 0x45 || elfData[2] !== 0x4c || elfData[3] !== 0x46) {
		throw new Error("not a valid ELF64 file");
	}
	if (elfData[4] !== 2) throw new Error("expected 64-bit ELF (ELFCLASS64)");

	const eShoff = Number(view.getBigUint64(40, true));
	const eShentsize = view.getUint16(58, true);
	const eShnum = view.getUint16(60, true);
	const eShstrndx = view.getUint16(62, true);

	interface Shdr {
		nameOff: number;
		type: number;
		flags: bigint;
		addr: bigint;
		offset: bigint;
		size: bigint;
		link: number;
		entsize: bigint;
	}

	const readSh = (idx: number): Shdr => {
		const o = eShoff + idx * eShentsize;
		return {
			nameOff: view.getUint32(o + 0, true),
			type: view.getUint32(o + 4, true),
			flags: view.getBigUint64(o + 8, true),
			addr: view.getBigUint64(o + 16, true),
			offset: view.getBigUint64(o + 24, true),
			size: view.getBigUint64(o + 32, true),
			link: view.getUint32(o + 40, true),
			entsize: view.getBigUint64(o + 56, true),
		};
	};

	const dec = new TextDecoder();
	const readCstr = (tableOff: number, strOff: number): string => {
		const start = tableOff + strOff;
		let end = start;
		while (end < elfData.length && elfData[end] !== 0) end++;
		return dec.decode(elfData.subarray(start, end));
	};

	const shstrOff = Number(readSh(eShstrndx).offset);
	const secs: Array<{ name: string; hdr: Shdr }> = [];
	const syms: Record<string, bigint> = {};
	const relocs: Array<{ off: bigint; add: bigint }> = [];

	for (let i = 0; i < eShnum; i++) {
		const hdr = readSh(i);
		const name = readCstr(shstrOff, hdr.nameOff);
		secs.push({ name, hdr });

		if (name === ".rela.dyn") {
			const off = Number(hdr.offset);
			const sz = Number(hdr.size);
			const entsz = Number(hdr.entsize);
			for (let p = off; p < off + sz; p += entsz) {
				const rOff = view.getBigUint64(p, true);
				const rInfo = view.getBigUint64(p + 8, true);
				const rAdd = view.getBigInt64(p + 16, true);
				const rType = Number(rInfo & 0xffffffffn);
				if (rType !== R_AARCH64_RELATIVE && rType !== R_X86_64_RELATIVE) {
					throw new Error(`unsupported dynamic relocation type ${rType} at 0x${rOff.toString(16)}`);
				}
				relocs.push({ off: rOff, add: rAdd });
			}
		} else if (name === ".symtab") {
			const strtabOff = Number(readSh(hdr.link).offset);
			const off = Number(hdr.offset);
			const sz = Number(hdr.size);
			const entsz = Number(hdr.entsize);
			for (let p = off; p < off + sz; p += entsz) {
				const stName = view.getUint32(p, true);
				if (stName === 0) continue;
				const stVal = view.getBigUint64(p + 8, true);
				syms[readCstr(strtabOff, stName)] = stVal;
			}
		}
	}

	const kdataOff = syms["__kdata_start"];
	const udataOff = syms["__udata_start"];
	const totalSz = syms["__udata_end"];
	if (kdataOff === undefined || udataOff === undefined || totalSz === undefined) {
		throw new Error("ELF missing required layout symbols (__kdata_start/__udata_start/__udata_end)");
	}

	for (const r of relocs) {
		if (r.off < kdataOff) {
			throw new Error(`relocation writes into RX __UKTEXT at 0x${r.off.toString(16)} -> 0x${r.add.toString(16)}`);
		}
	}

	const img = new Uint8Array(Number(totalSz));
	for (const { hdr } of secs) {
		const SHF_ALLOC = 2n;
		const SHT_NOBITS = 8;
		if ((hdr.flags & SHF_ALLOC) !== 0n && hdr.type !== SHT_NOBITS && hdr.size > 0n && hdr.addr < totalSz) {
			const dst = Number(hdr.addr);
			const src = Number(hdr.offset);
			const len = Number(hdr.size);
			img.set(elfData.subarray(src, src + len), dst);
		}
	}

	return {
		textBin: img.subarray(0, Number(kdataOff)),
		kdataBin: img.subarray(Number(kdataOff), Number(udataOff)),
		udataBin: img.subarray(Number(udataOff), Number(totalSz)),
		kdataOff,
		udataOff,
		totalSz,
		relocs,
		symbols: syms,
	};
}

export function generateUkMetaHeader(
	split: SplitElfResult,
	opts: { defaultMemMiB: number; defaultCmdline: string; binaryName: string },
): string {
	const reqSyms: Array<[string, string]> = [
		["UK_OFF_START_KERNEL", "kw_native_start_kernel"],
		["UK_OFF_SECONDARY_ENTRY", "kw_native_secondary_entry"],
		["UK_OFF_FORK_SECONDARY_ENTRY", "kw_native_fork_secondary_entry"],
		["UK_OFF_RET_FROM_FORK", "kw_native_ret_from_fork"],
		["UK_OFF_USER_IPI_POLL", "kw_native_user_ipi_poll"],
	];
	const lines: string[] = [
		"#pragma once",
		"#include <stdint.h>",
		`#define UK_DEFAULT_MEM_MIB ${opts.defaultMemMiB}ULL`,
		`#define UK_DEFAULT_CMDLINE ${JSON.stringify(opts.defaultCmdline)}`,
		`#define UK_BINARY_NAME ${JSON.stringify(opts.binaryName)}`,
	];
	for (const [macro, sym] of reqSyms) {
		const val = split.symbols[sym];
		if (val === undefined) throw new Error(`missing required kernel symbol: ${sym}`);
		lines.push(`#define ${macro} 0x${val.toString(16)}ULL`);
	}
	const optSyms: Array<[string, string]> = [
		["UK_OFF_FORK_STARTED_CPU", "kw_fork_started_cpu"],
		["UK_OFF_HOST_IRQS", "wasm_host_irqs"],
	];
	for (const [macro, sym] of optSyms) {
		const val = split.symbols[sym] ?? 0n;
		lines.push(`#define ${macro} 0x${val.toString(16)}ULL`);
	}
	lines.push(`#define UK_KDATA_OFF 0x${split.kdataOff.toString(16)}ULL`);
	lines.push(`#define UK_UDATA_OFF 0x${split.udataOff.toString(16)}ULL`);
	lines.push(`#define UK_TOTAL_SZ  0x${split.totalSz.toString(16)}ULL`);
	lines.push(`#define UK_NUM_RELOCS ${split.relocs.length}ULL`);
	lines.push("static const struct { uint64_t off; int64_t add; } uk_relocs[] = {");
	for (const r of split.relocs) {
		const addHex = r.add < 0n ? `-0x${(-r.add).toString(16)}LL` : `0x${r.add.toString(16)}LL`;
		lines.push(`  { 0x${r.off.toString(16)}ULL, ${addHex} },`);
	}
	lines.push("};", "");
	return lines.join("\n");
}

function generateUkEmbedAsm(
	platform: "darwin" | "linux",
	paths: { textBin: string; kdataBin: string; udataBin: string; initrdBin: string },
): string {
	if (platform === "darwin") {
		return [
			".section __UKTEXT,__uktext,regular,pure_instructions",
			".p2align 14",
			".globl _uk_text_bin",
			"_uk_text_bin:",
			`.incbin ${JSON.stringify(paths.textBin)}`,
			"",
			".section __UKKDATA,__ukkdata",
			".p2align 14",
			".globl _uk_kdata_bin",
			"_uk_kdata_bin:",
			`.incbin ${JSON.stringify(paths.kdataBin)}`,
			"",
			".section __UKUDATA,__ukudata",
			".p2align 14",
			".globl _uk_udata_bin",
			"_uk_udata_bin:",
			`.incbin ${JSON.stringify(paths.udataBin)}`,
			"",
			".section __DATA,__ukinitrd",
			".p2align 4",
			".globl _uk_initrd_bin",
			"_uk_initrd_bin:",
			`.incbin ${JSON.stringify(paths.initrdBin)}`,
			".globl _uk_initrd_bin_end",
			"_uk_initrd_bin_end:",
			"",
		].join("\n");
	}
	return [
		".section .rodata",
		".p2align 14",
		".globl uk_text_bin",
		"uk_text_bin:",
		`.incbin ${JSON.stringify(paths.textBin)}`,
		"",
		".p2align 14",
		".globl uk_kdata_bin",
		"uk_kdata_bin:",
		`.incbin ${JSON.stringify(paths.kdataBin)}`,
		"",
		".p2align 14",
		".globl uk_udata_bin",
		"uk_udata_bin:",
		`.incbin ${JSON.stringify(paths.udataBin)}`,
		"",
		".p2align 4",
		".globl uk_initrd_bin",
		"uk_initrd_bin:",
		`.incbin ${JSON.stringify(paths.initrdBin)}`,
		".globl uk_initrd_bin_end",
		"uk_initrd_bin_end:",
		'.section .note.GNU-stack,"",@progbits',
		"",
	].join("\n");
}

function generateCollectionMetaC(
	spec: RekernelSpec,
	appEntries: Array<{ name: string; wrapperSym: string; mainSym: string }>,
): string {
	const lines: string[] = [
		"#include <stddef.h>",
		"extern int kw_uk_run_app(int (*main_fn)(int, char **), int argc, char **argv, char **envp);",
		"",
	];
	for (const app of appEntries) {
		lines.push(`extern int ${app.mainSym}(int argc, char **argv);`);
		lines.push(`static int ${app.wrapperSym}(int argc, char **argv, char **envp) {`);
		lines.push(`\treturn kw_uk_run_app(${app.mainSym}, argc, argv, envp);`);
		lines.push("}", "");
	}

	const envPairs = Object.entries(spec.env).map(([k, v]) => `${k}=${v}`);
	lines.push('__attribute__((visibility("default")))');
	lines.push("const char *const rekernel_default_env[] = {");
	for (const kv of envPairs) lines.push(`\t${JSON.stringify(kv)},`);
	lines.push("\tNULL", "};", "");

	const defaultArgv = [...spec.entrypoint, ...spec.cmd];
	lines.push('__attribute__((visibility("default")))');
	lines.push("const char *const rekernel_default_argv[] = {");
	for (const a of defaultArgv) lines.push(`\t${JSON.stringify(a)},`);
	lines.push("\tNULL", "};", "");

	lines.push("struct uk_app_entry { const char *name; int (*entry)(int, char **, char **); };");
	lines.push('__attribute__((visibility("default")))');
	lines.push("const struct uk_app_entry kw_uk_app_table[] = {");
	for (const app of appEntries) {
		lines.push(`\t{ ${JSON.stringify(app.name)}, ${app.wrapperSym} },`);
		const base = path.posix.basename(app.name);
		if (base !== app.name) {
			lines.push(`\t{ ${JSON.stringify(base)}, ${app.wrapperSym} },`);
		}
	}
	lines.push("\t{ NULL, NULL }", "};", "");
	return lines.join("\n");
}

export function resolveNativeSmpKit(explicitDir: string | undefined, arch: NativeSmpArch): {
	dir: string;
	manifest: NativeSmpKitManifest;
} {
	const candidates = [
		explicitDir,
		process.env.REKERNEL_NATIVE_KIT,
		path.join(repoRoot, "build/native-smp-kit", arch),
	].filter((x): x is string => Boolean(x));

	for (const cand of candidates) {
		const abs = path.resolve(cand);
		const manifestPath = abs.endsWith("kit.json") ? abs : path.join(abs, "kit.json");
		if (existsSync(manifestPath)) {
			const dir = path.dirname(manifestPath);
			const manifest = JSON.parse(readFileSync(manifestPath, "utf8")) as NativeSmpKitManifest;
			return { dir, manifest };
		}
	}

	throw new Error(
		`native-SMP kernel kit not found for arch "${arch}".\n` +
		`Build it once with:\n` +
		`  scripts/build-native-smp-kit.sh --arch ${arch}\n` +
		`or pass --kit DIR (or REKERNEL_NATIVE_KIT=DIR).`,
	);
}

export async function sealNativeSmp(opts: NativeSmpSealOptions): Promise<NativeSmpSealResult> {
	const t0 = performance.now();
	const arch = opts.arch ?? hostNativeArch();
	const platform = opts.platform ?? (process.platform === "darwin" ? "darwin" : "linux");
	const optLevel = opts.opt ?? "O2";

	const { dir: kitDir, manifest } = resolveNativeSmpKit(opts.kitDir, arch);
	if (manifest.arch !== arch) {
		throw new Error(`native-SMP kit arch mismatch: kit is "${manifest.arch}", target is "${arch}"`);
	}

	const kernelBcPath = path.join(kitDir, manifest.kernelBc);
	const builtinsObjPath = path.join(kitDir, manifest.builtinsObj);
	const layoutLdPath = path.join(kitDir, manifest.layoutLd);
	const sysrootDir = path.join(kitDir, manifest.sysroot);
	const libcBcPath = path.join(kitDir, manifest.libcBc ?? "sysroot/lib/libc.bc");
	const libcAsmPath = path.join(kitDir, manifest.libcAsm ?? "sysroot/lib/libc_asm.a");

	for (const req of [kernelBcPath, builtinsObjPath, layoutLdPath, libcBcPath]) {
		if (!existsSync(req)) throw new Error(`native-SMP kit file missing: ${req}`);
	}

	const llvmClang = findLlvmTool("clang");
	const llvmLink = findLlvmTool("llvm-link");
	const llvmOpt = findLlvmTool("opt");
	const llvmDis = findLlvmTool("llvm-dis");
	const llvmAs = findLlvmTool("llvm-as");
	const llvmObjcopy = findLlvmTool("llvm-objcopy");
	const ldLld = findLlvmTool("ld.lld");
	const hostCc = findHostCompiler(opts.cc);

	const triple = manifest.triple;
	const archCflags = arch === "arm64"
		? ["-march=armv8.2-a", "-mno-outline-atomics", "-ffixed-x18", "-ffixed-x28"]
		: ["-mno-red-zone"];
	const hostArchFlags = arch === "arm64" ? ["-ffixed-x28"] : [];

	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-fast-"));
	try {
		const userBcs: string[] = [];

		const commonUserFlags = [
			`--target=${triple}`,
			`-${optLevel}`,
			"-flto=thin",
			"-fPIE",
			"-fvisibility=hidden",
			...archCflags,
			"-fno-stack-protector",
			`--sysroot=${sysrootDir}`,
			"-isystem", path.join(sysrootDir, "include"),
		];

		// 1. Compile native-smp-init.c -> init.bc
		const initBc = path.join(tmp, "native_smp_init.bc");
		execFileSync(llvmClang, [...commonUserFlags, "-c", initRuntimeSrc, "-o", initBc], {
			stdio: ["ignore", "pipe", "inherit"],
		});
		userBcs.push(initBc);

		// 2. Compile optional user multicall C / bitcode apps with isolated entry symbols
		const appEntries: Array<{ name: string; wrapperSym: string; mainSym: string }> = [];
		const apps = opts.apps ?? [];
		for (let i = 0; i < apps.length; i++) {
			const app = apps[i]!;
			const srcAbs = path.resolve(app.source);
			if (!existsSync(srcAbs)) throw new Error(`app source not found: ${srcAbs}`);
			const mainSym = `rekernel_app_main_${i}`;
			const wrapperSym = `rekernel_app_entry_${i}`;
			const origSym = app.entrySymbol ?? "main";
			const appBc = path.join(tmp, `app_${i}.bc`);
			if (srcAbs.endsWith(".bc")) {
				// Rename entry symbol in bitcode IR if needed
				if (origSym !== mainSym) {
					const ir = execFileSync(llvmDis, [srcAbs, "-o", "-"], {
						encoding: "utf8",
						maxBuffer: 256 * 1024 * 1024,
					});
					const renamed = ir.replace(new RegExp(`@${origSym}\\b`, "g"), `@${mainSym}`);
					const renamedLl = path.join(tmp, `app_${i}.ll`);
					writeFileSync(renamedLl, renamed);
					execFileSync(llvmAs, [renamedLl, "-o", appBc], { stdio: ["ignore", "pipe", "inherit"] });
				} else {
					writeFileSync(appBc, readFileSync(srcAbs));
				}
			} else {
				execFileSync(
					llvmClang,
					[...commonUserFlags, `-D${origSym}=${mainSym}`, "-c", srcAbs, "-o", appBc],
					{ stdio: ["ignore", "pipe", "inherit"] },
				);
			}
			// Internalize app symbols except its entry mainSym so multiple apps never collide
			const appIntBc = path.join(tmp, `app_${i}_int.bc`);
			execFileSync(
				llvmOpt,
				["-passes=internalize", `-internalize-public-api-list=${mainSym}`, appBc, "-o", appIntBc],
				{ stdio: ["ignore", "pipe", "inherit"] },
			);
			userBcs.push(appIntBc);
			appEntries.push({ name: app.name, wrapperSym, mainSym });
		}

		// 3. Generate & compile collection metadata (ENV, ENTRYPOINT/CMD, kw_uk_app_table[])
		const metaSrc = path.join(tmp, "rekernel_collection_meta.c");
		const metaBc = path.join(tmp, "rekernel_collection_meta.bc");
		writeFileSync(metaSrc, generateCollectionMetaC(opts.spec, appEntries));
		execFileSync(llvmClang, [...commonUserFlags, "-c", metaSrc, "-o", metaBc], {
			stdio: ["ignore", "pipe", "inherit"],
		});
		userBcs.push(metaBc);

		// 4. Link userland + musl libc.bc -> internalize + globaldce -> tag .udata/.ubss
		const userRawBc = path.join(tmp, "user_raw.bc");
		const userIntBc = path.join(tmp, "user_internal.bc");
		const userUdataBc = path.join(tmp, "user_udata.bc");
		execFileSync(llvmLink, [...userBcs, libcBcPath, "-o", userRawBc], {
			stdio: ["ignore", "pipe", "inherit"],
		});
		execFileSync(
			llvmOpt,
			[
				"-passes=internalize,globaldce",
				"-internalize-public-api-list=kw_unikernel_entry,kw_uk_app_table,kw_uk_run_app,__sigsetjmp_tail,setjmp,longjmp,_setjmp,_longjmp,sigsetjmp",
				userRawBc,
				"-o", userIntBc,
			],
			{ stdio: ["ignore", "pipe", "inherit"] },
		);

		const userIr = execFileSync(llvmDis, [userIntBc, "-o", "-"], {
			encoding: "utf8",
			maxBuffer: 256 * 1024 * 1024,
		});
		const { ir: taggedIr } = tagUserlandGlobalsUdata(userIr);
		const taggedLl = path.join(tmp, "user_udata.ll");
		writeFileSync(taggedLl, taggedIr);
		execFileSync(llvmAs, [taggedLl, "-o", userUdataBc], {
			stdio: ["ignore", "pipe", "inherit"],
		});

		// 5. Cross-Kernel LTO merge: Linux 7.3 kernel.bc + user_udata.bc -> merged.o -> PIE ELF
		const mergedBc = path.join(tmp, "merged.bc");
		const mergedObj = path.join(tmp, "merged.o");
		const mergedCleanObj = path.join(tmp, "merged_clean.o");
		const pieElf = path.join(tmp, "sealed.elf");

		execFileSync(llvmLink, [kernelBcPath, userUdataBc, "-o", mergedBc], {
			stdio: ["ignore", "pipe", "inherit"],
		});

		const codegenOpt = opts.lto === false ? "O1" : optLevel;
		execFileSync(
			llvmClang,
			[
				`--target=${triple}`,
				`-${codegenOpt}`,
				"-fPIE",
				"-fvisibility=hidden",
				...archCflags,
				"-c", mergedBc,
				"-o", mergedObj,
			],
			{ stdio: ["ignore", "pipe", "inherit"] },
		);
		execFileSync(llvmObjcopy, ["--remove-section=.export_symbol", mergedObj, mergedCleanObj], {
			stdio: ["ignore", "pipe", "inherit"],
		});

		const lldArgs = [
			"-pie",
			"--no-dynamic-linker",
			"-T", layoutLdPath,
			"-z", "max-page-size=0x4000",
			"-z", "common-page-size=0x4000",
			mergedCleanObj,
		];
		if (existsSync(libcAsmPath)) lldArgs.push(libcAsmPath);
		lldArgs.push(builtinsObjPath, "-o", pieElf);
		execFileSync(ldLld, lldArgs, { stdio: ["ignore", "pipe", "inherit"] });

		// 6. Split PIE ELF into contiguous uk_text.bin / uk_kdata.bin / uk_udata.bin + uk_meta.h
		const split = splitNativeSmpElf(new Uint8Array(readFileSync(pieElf)));
		const textBinPath = path.join(tmp, "uk_text.bin");
		const kdataBinPath = path.join(tmp, "uk_kdata.bin");
		const udataBinPath = path.join(tmp, "uk_udata.bin");
		const initrdBinPath = path.join(tmp, "uk_initrd.bin");
		const metaHeaderPath = path.join(tmp, "uk_meta.h");
		const embedAsmPath = path.join(tmp, "uk_embed.S");

		writeFileSync(textBinPath, split.textBin);
		writeFileSync(kdataBinPath, split.kdataBin);
		writeFileSync(udataBinPath, split.udataBin);
		writeFileSync(initrdBinPath, opts.initrdBytes);

		const outputPath = path.resolve(opts.output);
		writeFileSync(
			metaHeaderPath,
			generateUkMetaHeader(split, {
				defaultMemMiB: opts.spec.memoryMiB,
				defaultCmdline: "console=hvc0 quiet",
				binaryName: path.basename(outputPath),
			}),
		);
		writeFileSync(
			embedAsmPath,
			generateUkEmbedAsm(platform, {
				textBin: textBinPath,
				kdataBin: kdataBinPath,
				udataBin: udataBinPath,
				initrdBin: initrdBinPath,
			}),
		);

		// 7. Compile and link native-smp-host.c + uk_embed.S into final Mach-O or ELF executable
		mkdirSync(path.dirname(outputPath), { recursive: true });
		const hostArgs = [
			"-O2",
			"-Wall",
			"-Wextra",
			...hostArchFlags,
			`-I${tmp}`,
		];
		if (platform === "darwin") {
			hostArgs.push("-Wno-deprecated-declarations", "-Wl,-segprot,__UKTEXT,rx,rx");
		}
		hostArgs.push(hostRuntimeSrc, embedAsmPath, "-o", outputPath, "-lpthread");
		execFileSync(hostCc, hostArgs, { stdio: ["ignore", "pipe", "inherit"] });
		chmodSync(outputPath, 0o755);

		return {
			outputPath,
			binaryBytes: statSync(outputPath).size,
			textBytes: split.textBin.length,
			kdataBytes: split.kdataBin.length,
			udataBytes: split.udataBin.length,
			relocCount: split.relocs.length,
			elapsedMs: Math.round(performance.now() - t0),
		};
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
}
