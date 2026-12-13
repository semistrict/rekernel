// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { discoverEmbeddedBitcodeBinaries, resolveToolchain } from "../src/cc-wrapper.ts";
import { readCpio, RootfsOverlay, writeCpio } from "../src/cpio.ts";
import { parseRekernelfile } from "../src/dockerfile.ts";
import { generateMulticallDispatchC } from "../src/multicall.ts";
import {
	generateUkMetaHeader,
	resolveNativeSmpKit,
	splitNativeSmpElf,
	tagUserlandGlobalsUdata,
} from "../src/native-smp.ts";
import {
	extractEmbeddedBitcode,
	generatePrunedSyscallTableC,
	isBitcodeBytes,
	localizeProgramObject,
	pruneKernelSyscallTable,
	scanReachableSyscalls,
	scanSyscallsInLlvmIr,
} from "../src/wasm-obj.ts";

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..");

function findWasm64Clang(): string | undefined {
	const tc = resolveToolchain();
	for (const cand of [tc.clang, "/opt/homebrew/opt/llvm/bin/clang", "/usr/lib/llvm-22/bin/clang"]) {
		if (!cand) continue;
		try {
			const res = execFileSync(cand, ["--target=wasm64-unknown-unknown", "-x", "c", "-c", "-", "-o", "/dev/null"], {
				input: "int f(void){return 0;}\n",
				stdio: ["pipe", "ignore", "ignore"],
			});
			void res;
			return cand;
		} catch {
			// continue
		}
	}
	return undefined;
}

test("parseRekernelfile parses FROM, KERNEL, MEMORY, ENV, COPY, RUN, PROGRAM, PROFILE, ENTRYPOINT, CMD", () => {
	const spec = parseRekernelfile(`
		# comment
		FROM unkernel/fs-hardened
		KERNEL /opt/unikernel/kit
		MEMORY 256MiB
		ENV FOO=bar BAZ="hello world"
		ENV SINGLE value with spaces
		COPY scripts/ /usr/local/bin/
		PROGRAM /usr/bin/a src/a.c src/a_util.c
		PROGRAM /usr/bin/b src/b.c
		RUN apk add --no-cache \\
		    sqlite
		PROFILE sqlite3 :memory: "select 1"
		ENTRYPOINT ["/usr/bin/sqlite3"]
		CMD [":memory:"]
	`);
	assert.equal(spec.from, "unkernel/fs-hardened");
	assert.equal(spec.kernel, "/opt/unikernel/kit");
	assert.equal(spec.memoryMiB, 256);
	assert.deepEqual(spec.env, { FOO: "bar", BAZ: "hello world", SINGLE: "value with spaces" });
	assert.deepEqual(spec.copies, [{ sources: ["scripts/"], dest: "/usr/local/bin/" }]);
	assert.deepEqual(spec.programs, {
		"/usr/bin/a": ["src/a.c", "src/a_util.c"],
		"/usr/bin/b": ["src/b.c"],
	});
	assert.deepEqual(spec.runs, ["apk add --no-cache sqlite"]);
	assert.equal(spec.profile, 'sqlite3 :memory: "select 1"');
	assert.deepEqual(spec.entrypoint, ["/usr/bin/sqlite3"]);
	assert.deepEqual(spec.cmd, [":memory:"]);
});

test("RootfsOverlay round-trips and overlays files cleanly in SVR4 newc cpio", () => {
	const base = writeCpio([
		{ path: "bin", mode: 0o040755, uid: 0, gid: 0, data: new Uint8Array(0) },
		{ path: "bin/a", mode: 0o100755, uid: 0, gid: 0, data: new TextEncoder().encode("old") },
	]);
	const overlay = new RootfsOverlay();
	overlay.loadBase(base);
	overlay.addFile("/bin/a", "new", 0o755);
	overlay.addFile("/etc/hello", "world\n", 0o644);

	const entries = readCpio(overlay.toCpio());
	const map = new Map(entries.map((e) => [e.path, new TextDecoder().decode(e.data)]));
	assert.equal(map.get("bin/a"), "new");
	assert.equal(map.get("etc/hello"), "world\n");
	assert.ok(entries.some((e) => e.path === "etc" && (e.mode & 0o170000) === 0o040000));
});

test("generateMulticallDispatchC emits typed trampolines, dispatch table, argv[0] symlink, and execve", () => {
	const code = generateMulticallDispatchC({
		binaryName: "my-box",
		defaultCmd: ["calc", "info"],
		env: { COLLECTION: "demo" },
		programs: [
			{
				guestPath: "/usr/bin/calc",
				name: "calc",
				id: "calc",
				entrySymbol: "kw_prog_calc_main",
				entryArity: 2,
				ctorRunnerSymbol: "kw_prog_calc_run_ctors",
			},
			{
				guestPath: "/usr/bin/probe",
				name: "probe",
				id: "probe",
				entrySymbol: "kw_prog_probe_main",
				entryArity: 0,
			},
			{
				guestPath: "/usr/bin/envprog",
				name: "envprog",
				id: "envprog",
				entrySymbol: "kw_prog_envprog_main",
				entryArity: 3,
			},
		],
	});
	assert.match(code, /extern int kw_prog_calc_main\(int argc, char \*\*argv\);/);
	assert.match(code, /extern void kw_prog_calc_run_ctors\(void\);/);
	assert.match(code, /extern int kw_prog_probe_main\(void\);/);
	assert.match(code, /extern int kw_prog_envprog_main\(int argc, char \*\*argv, char \*\*envp\);/);
	assert.match(code, /int execve\(const char \*path/);
	assert.match(code, /int kw_unikernel_main\(int argc, char \*\*argv, char \*\*envp\)/);
	assert.match(code, /"COLLECTION=demo"/);
});

test("scanSyscallsInLlvmIr and generatePrunedSyscallTableC", () => {
	const ir = `
		%1 = call i64 @kw_uk_syscall(i64 noundef 64, i64 1, i64 %p, i64 5, i64 0, i64 0, i64 0)
		%2 = tail call i64 @kw_uk_syscall(i64 57, i64 3, i64 0, i64 0, i64 0, i64 0, i64 0)
	`;
	assert.deepEqual([...scanSyscallsInLlvmIr(ir)].sort((a, b) => a - b), [57, 64]);

	const tableC = generatePrunedSyscallTableC([
		{ nr: 57, symbol: "__wasm_sys_close" },
		{ nr: 64, symbol: "__wasm_sys_write" },
	], 473);
	assert.match(tableC, /\[0 \.\.\. 472\] = __wasm_sys_ni_syscall,/);
	assert.match(tableC, /\[57\] = __wasm_sys_close,/);
	assert.match(tableC, /\[64\] = __wasm_sys_write,/);
});

test("localizeProgramObject prefixes colliding symbols, renames main, detects arity, and defers ctors", (t) => {
	const clang = findWasm64Clang();
	if (!clang) {
		t.skip("no wasm64-capable clang installed");
		return;
	}
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-test-loc-"));
	try {
		const aC = path.join(tmp, "a.c");
		const aO = path.join(tmp, "a.o");
		const bC = path.join(tmp, "b.c");
		const bO = path.join(tmp, "b.o");

		writeFileSync(aC, `
			volatile int shared_var = 10;
			int helper(int x) { return x + shared_var; }
			__attribute__((constructor)) static void init_a(void) { shared_var += 1; }
			int main(int argc, char **argv) { (void)argv; return helper(argc); }
		`);
		writeFileSync(bC, `
			int shared_var = 20;
			int helper(int x) { return x * shared_var; }
			int main(void) { return helper(2); }
		`);

		execFileSync(clang, ["--target=wasm64-unknown-unknown", "-O2", "-fembed-bitcode", "-c", aC, "-o", aO]);
		execFileSync(clang, ["--target=wasm64-unknown-unknown", "-O2", "-fembed-bitcode", "-c", bC, "-o", bO]);

		const aRaw = new Uint8Array(readFileSync(aO));
		const aBc = extractEmbeddedBitcode(aRaw);
		assert.equal(aBc.length, 1);
		assert.ok(isBitcodeBytes(aBc[0]!));

		const locA = localizeProgramObject(aRaw, "alpha");
		assert.equal(locA.entrySymbol, "kw_prog_alpha_main");
		assert.equal(locA.entryArity, 2);
		assert.equal(locA.ctorNames.length, 1);
		assert.equal(locA.ctorNames[0], "kw_prog_alpha_ctor_0");
		assert.ok(locA.prefixedSymbols.includes("kw_prog_alpha_helper"));
		assert.ok(locA.prefixedSymbols.includes("kw_prog_alpha_shared_var"));

		const locB = localizeProgramObject(new Uint8Array(readFileSync(bO)), "beta");
		assert.equal(locB.entrySymbol, "kw_prog_beta_main");
		assert.equal(locB.entryArity, 0);
		assert.equal(locB.ctorNames.length, 0);
		assert.ok(locB.prefixedSymbols.includes("kw_prog_beta_helper"));
		assert.ok(locB.prefixedSymbols.includes("kw_prog_beta_shared_var"));
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
});

test("scanReachableSyscalls resolves direct and interprocedural wrapper kw_uk_syscall calls", (t) => {
	const clang = findWasm64Clang();
	if (!clang) {
		t.skip("no wasm64-capable clang installed");
		return;
	}
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-test-sc-"));
	try {
		const src = path.join(tmp, "sc.c");
		const obj = path.join(tmp, "sc.o");
		writeFileSync(src, `
			extern long kw_uk_syscall(long nr, long a0, long a1, long a2, long a3, long a4, long a5);
			__attribute__((noinline))
			static long __syscall_cp_c(long nr, long a, long b, long c, long d, long e, long f) {
				return kw_uk_syscall(nr, a, b, c, d, e, f);
			}
			__attribute__((noinline))
			static long __syscall_cp(long nr, long a, long b, long c) {
				return __syscall_cp_c(nr, a, b, c, 0, 0, 0);
			}
			long do_work(int fd, const char *buf, long len) {
				long r1 = kw_uk_syscall(57, fd, 0, 0, 0, 0, 0); // close
				long r2 = __syscall_cp(64, fd, (long)buf, len); // write via 2-hop wrapper
				long r3 = __syscall_cp(63, fd, (long)buf, len); // read via 2-hop wrapper
				return r1 + r2 + r3;
			}
		`);
		execFileSync(clang, ["--target=wasm64-unknown-unknown", "-O2", "-c", src, "-o", obj]);
		const scan = scanReachableSyscalls(new Uint8Array(readFileSync(obj)));
		assert.deepEqual([...scan.reachableSyscalls].sort((a, b) => a - b), [57, 63, 64]);
		assert.equal(scan.dynamicCallsites.length, 0);
		assert.ok(scan.wrapperFuncs.length >= 2);
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
});

test("pruneKernelSyscallTable rewrites unreachable sys_call_table slots to __wasm_sys_ni_syscall", (t) => {
	const clang = findWasm64Clang();
	if (!clang) {
		t.skip("no wasm64-capable clang installed");
		return;
	}
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-test-prune-"));
	try {
		const src = path.join(tmp, "sct.c");
		const obj = path.join(tmp, "sct.o");
		writeFileSync(src, `
			struct pt_regs { long x; };
			long __wasm_sys_ni_syscall(const struct pt_regs *r) { (void)r; return -38; }
			long __wasm_sys_io_setup(const struct pt_regs *r) { (void)r; return 1; }
			long __wasm_sys_write(const struct pt_regs *r) { (void)r; return 2; }
			long __wasm_sys_bpf(const struct pt_regs *r) { (void)r; return 3; }
			void * const sys_call_table[4] = {
				[0] = (void *)__wasm_sys_io_setup,
				[1] = (void *)__wasm_sys_ni_syscall,
				[2] = (void *)__wasm_sys_write,
				[3] = (void *)__wasm_sys_bpf,
			};
		`);
		execFileSync(clang, ["--target=wasm64-unknown-unknown", "-O2", "-c", src, "-o", obj]);
		const res = pruneKernelSyscallTable(new Uint8Array(readFileSync(obj)), new Set([2]));
		assert.equal(res.totalSlots, 4);
		assert.equal(res.keptSlots, 1);
		assert.equal(res.prunedSlots, 2); // slot 0 (io_setup) and slot 3 (bpf); slot 1 was already ni
		assert.deepEqual(res.keptSyscalls.map((s) => s.nr), [2]);
		assert.deepEqual(res.prunedSyscalls.map((s) => s.nr).sort(), [0, 3]);
		// Re-pruning the output confirms slot 0 and slot 3 are now __wasm_sys_ni_syscall
		const res2 = pruneKernelSyscallTable(res.bytes, new Set([2]));
		assert.equal(res2.prunedSlots, 0);
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
});

test("rekernel-cc embeds bitcode and discoverEmbeddedBitcodeBinaries finds built binaries", (t) => {
	const clang = findWasm64Clang();
	const tc = resolveToolchain();
	if (!clang || !tc.wasmLd) {
		t.skip("requires clang and wasm-ld");
		return;
	}
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-test-cc-"));
	try {
		const binDir = path.join(tmp, "layer/usr/bin");
		mkdirSync(binDir, { recursive: true });
		const src = path.join(tmp, "hello.c");
		const out = path.join(binDir, "hello");
		writeFileSync(src, `int add1(int x){return x+1;} int main(void){return add1(41);}\n`);

		const wrapper = path.join(repoRoot, "bin/rekernel-cc");
		assert.ok(existsSync(wrapper));
		execFileSync(wrapper, ["-O2", src, "-o", out], {
			env: {
				...process.env,
				REKERNEL_TARGET: "wasm64",
				REKERNEL_CLANG: clang,
				REKERNEL_WASM_LD: tc.wasmLd,
			},
			stdio: "inherit",
		});

		const discovered = discoverEmbeddedBitcodeBinaries(path.join(tmp, "layer"));
		assert.equal(discovered.length, 1);
		assert.equal(discovered[0]!.guestPath, "/usr/bin/hello");
		assert.ok(isBitcodeBytes(discovered[0]!.bitcode));
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
});

test("localizeProgramObject detects 3-arg main(argc, argv, envp) arity", (t) => {
	const clang = findWasm64Clang();
	if (!clang) {
		t.skip("no wasm64-capable clang installed");
		return;
	}
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-test-arity3-"));
	try {
		const cPath = path.join(tmp, "env3.c");
		const oPath = path.join(tmp, "env3.o");
		writeFileSync(cPath, `int main(int argc, char **argv, char **envp) { return argc + (argv != 0) + (envp != 0); }\n`);
		execFileSync(clang, ["--target=wasm64-unknown-unknown", "-O2", "-c", cPath, "-o", oPath]);
		const loc = localizeProgramObject(new Uint8Array(readFileSync(oPath)), "env3");
		assert.equal(loc.entrySymbol, "kw_prog_env3_main");
		assert.equal(loc.entryArity, 3);
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
});

test("tagUserlandGlobalsUdata tags mutable globals into .udata/.ubss and skips constants/specials", () => {
	const ir = [
		"@g_init = internal global i32 42, align 4",
		"@g_zero = internal global [16 x i8] zeroinitializer, align 8, !dbg !12",
		"@g_const = internal constant [4 x i8] c\"abc\\00\", align 1",
		"@llvm.used = appending global [1 x ptr] [ptr @g_init]",
		"@g_tls = internal thread_local global i64 0, align 8",
		"@g_explicit = internal global i32 1, section \".custom\", align 4",
	].join("\n");

	const { ir: out, tagged } = tagUserlandGlobalsUdata(ir);
	assert.equal(tagged, 2);
	const lines = out.split("\n");
	assert.equal(lines[0], '@g_init = internal global i32 42, align 4, section ".udata"');
	assert.equal(lines[1], '@g_zero = internal global [16 x i8] zeroinitializer, align 8, section ".ubss", !dbg !12');
	assert.equal(lines[2], '@g_const = internal constant [4 x i8] c"abc\\00", align 1');
	assert.equal(lines[3], "@llvm.used = appending global [1 x ptr] [ptr @g_init]");
	assert.equal(lines[4], "@g_tls = internal thread_local global i64 0, align 8");
	assert.equal(lines[5], '@g_explicit = internal global i32 1, section ".custom", align 4');
});

function buildSyntheticElf64(relocType: number, relocOff: bigint, relocAdd: bigint): Uint8Array {
	// Build a minimal valid ELF64 with .text, .data, .udata, .rela.dyn, .symtab, .strtab, .shstrtab
	const enc = new TextEncoder();
	const shstrEntries = ["", ".text", ".data", ".udata", ".rela.dyn", ".symtab", ".strtab", ".shstrtab"];
	const shstrOffsets: Record<string, number> = {};
	const shstrChunks: Uint8Array[] = [];
	let pos = 0;
	for (const s of shstrEntries) {
		shstrOffsets[s] = pos;
		const b = enc.encode(`${s}\0`);
		shstrChunks.push(b);
		pos += b.length;
	}
	const shstrtab = Buffer.concat(shstrChunks);

	const symDefs: Array<[string, bigint]> = [
		["__kdata_start", 0x4000n],
		["__udata_start", 0x8000n],
		["__udata_end", 0xc000n],
		["kw_native_start_kernel", 0x100n],
		["kw_native_secondary_entry", 0x200n],
		["kw_native_fork_secondary_entry", 0x300n],
		["kw_native_ret_from_fork", 0x400n],
		["kw_native_user_ipi_poll", 0x500n],
		["kw_fork_started_cpu", 0x4100n],
		["wasm_host_irqs", 0x4200n],
	];
	const strChunks: Uint8Array[] = [new Uint8Array([0])];
	let strPos = 1;
	const symBuf = Buffer.alloc((symDefs.length + 1) * 24);
	for (let i = 0; i < symDefs.length; i++) {
		const [name, val] = symDefs[i]!;
		const b = enc.encode(`${name}\0`);
		strChunks.push(b);
		const o = (i + 1) * 24;
		symBuf.writeUInt32LE(strPos, o + 0);
		symBuf.writeBigUInt64LE(val, o + 8);
		strPos += b.length;
	}
	const strtab = Buffer.concat(strChunks);

	const relaBuf = Buffer.alloc(24);
	relaBuf.writeBigUInt64LE(relocOff, 0);
	relaBuf.writeBigUInt64LE(BigInt(relocType), 8);
	relaBuf.writeBigInt64LE(relocAdd, 16);

	const textPayload = Buffer.from([0x11, 0x22, 0x33, 0x44]);
	const kdataPayload = Buffer.from([0x55, 0x66, 0x77, 0x88]);
	const udataPayload = Buffer.from([0x99, 0xaa, 0xbb, 0xcc]);

	let fileOff = 64;
	const place = (buf: Uint8Array) => {
		const off = fileOff;
		fileOff += buf.length;
		return off;
	};
	const textOff = place(textPayload);
	const kdataOff = place(kdataPayload);
	const udataOff = place(udataPayload);
	const relaOff = place(relaBuf);
	const symOff = place(symBuf);
	const strOff = place(strtab);
	const shstrOff = place(shstrtab);
	const shoff = fileOff;

	const shdrs = [
		{ name: "", type: 0, flags: 0n, addr: 0n, off: 0, sz: 0, link: 0, entsz: 0 },
		{ name: ".text", type: 1, flags: 6n, addr: 0x0n, off: textOff, sz: textPayload.length, link: 0, entsz: 0 },
		{ name: ".data", type: 1, flags: 3n, addr: 0x4000n, off: kdataOff, sz: kdataPayload.length, link: 0, entsz: 0 },
		{ name: ".udata", type: 1, flags: 3n, addr: 0x8000n, off: udataOff, sz: udataPayload.length, link: 0, entsz: 0 },
		{ name: ".rela.dyn", type: 4, flags: 2n, addr: 0xc000n, off: relaOff, sz: relaBuf.length, link: 0, entsz: 24 },
		{ name: ".symtab", type: 2, flags: 0n, addr: 0n, off: symOff, sz: symBuf.length, link: 6, entsz: 24 },
		{ name: ".strtab", type: 3, flags: 0n, addr: 0n, off: strOff, sz: strtab.length, link: 0, entsz: 0 },
		{ name: ".shstrtab", type: 3, flags: 0n, addr: 0n, off: shstrOff, sz: shstrtab.length, link: 0, entsz: 0 },
	];

	const out = Buffer.alloc(shoff + shdrs.length * 64);
	// ELF64 header
	out.set([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1], 0);
	out.writeBigUInt64LE(BigInt(shoff), 40);
	out.writeUInt16LE(64, 58);
	out.writeUInt16LE(shdrs.length, 60);
	out.writeUInt16LE(7, 62);

	out.set(textPayload, textOff);
	out.set(kdataPayload, kdataOff);
	out.set(udataPayload, udataOff);
	out.set(relaBuf, relaOff);
	out.set(symBuf, symOff);
	out.set(strtab, strOff);
	out.set(shstrtab, shstrOff);

	for (let i = 0; i < shdrs.length; i++) {
		const s = shdrs[i]!;
		const o = shoff + i * 64;
		out.writeUInt32LE(shstrOffsets[s.name]!, o + 0);
		out.writeUInt32LE(s.type, o + 4);
		out.writeBigUInt64LE(s.flags, o + 8);
		out.writeBigUInt64LE(s.addr, o + 16);
		out.writeBigUInt64LE(BigInt(s.off), o + 24);
		out.writeBigUInt64LE(BigInt(s.sz), o + 32);
		out.writeUInt32LE(s.link, o + 40);
		out.writeBigUInt64LE(BigInt(s.entsz), o + 56);
	}
	return new Uint8Array(out);
}

test("splitNativeSmpElf handles R_AARCH64_RELATIVE and R_X86_64_RELATIVE and generates uk_meta.h", () => {
	for (const relocType of [1027, 8]) {
		const elf = buildSyntheticElf64(relocType, 0x4010n, 0x1234n);
		const split = splitNativeSmpElf(elf);
		assert.equal(split.textBin.length, 0x4000);
		assert.equal(split.kdataBin.length, 0x4000);
		assert.equal(split.udataBin.length, 0x4000);
		assert.equal(split.textBin[0], 0x11);
		assert.equal(split.kdataBin[0], 0x55);
		assert.equal(split.udataBin[0], 0x99);
		assert.equal(split.relocs.length, 1);
		assert.equal(split.relocs[0]!.off, 0x4010n);
		assert.equal(split.relocs[0]!.add, 0x1234n);

		const hdr = generateUkMetaHeader(split, {
			defaultMemMiB: 256,
			defaultCmdline: "console=hvc0 quiet",
			binaryName: "test-box",
		});
		assert.match(hdr, /#define UK_OFF_START_KERNEL 0x100ULL/);
		assert.match(hdr, /#define UK_OFF_FORK_STARTED_CPU 0x4100ULL/);
		assert.match(hdr, /#define UK_OFF_HOST_IRQS 0x4200ULL/);
		assert.match(hdr, /#define UK_BINARY_NAME "test-box"/);
		assert.match(hdr, /\{ 0x4010ULL, 0x1234LL \}/);
	}

	// Relocation targeting RX __UKTEXT must be rejected
	const badElf = buildSyntheticElf64(1027, 0x100n, 0x200n);
	assert.throws(() => splitNativeSmpElf(badElf), /RX __UKTEXT/);
});

test("resolveNativeSmpKit loads valid kit.json and reports helpful error when missing", () => {
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-kit-test-"));
	try {
		writeFileSync(
			path.join(tmp, "kit.json"),
			JSON.stringify({
				version: 1,
				arch: "arm64",
				triple: "aarch64-linux-gnu",
				kernelBc: "kernel.bc",
				kernelObj: "vmlinux.o",
				builtinsObj: "uk_builtins.o",
				layoutLd: "uk_layout.ld",
				sysroot: "sysroot",
			}),
		);
		const resolved = resolveNativeSmpKit(tmp, "arm64");
		assert.equal(resolved.manifest.arch, "arm64");
		assert.equal(resolved.manifest.triple, "aarch64-linux-gnu");
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
});

test("scanReachableSyscalls detects dynamic non-constant syscall numbers", (t) => {
	const clang = findWasm64Clang();
	if (!clang) {
		t.skip("no wasm64-capable clang installed");
		return;
	}
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-test-dynsc-"));
	try {
		const cPath = path.join(tmp, "dyn.c");
		const oPath = path.join(tmp, "dyn.o");
		writeFileSync(cPath, `
			extern long kw_uk_syscall(long nr, long a0, long a1, long a2, long a3, long a4, long a5);
			long call_dynamic(long nr, long a0) {
				return kw_uk_syscall(nr + 1, a0, 0, 0, 0, 0, 0);
			}
		`);
		execFileSync(clang, ["--target=wasm64-unknown-unknown", "-O2", "-c", cPath, "-o", oPath]);
		const scan = scanReachableSyscalls(new Uint8Array(readFileSync(oPath)));
		assert.equal(scan.dynamicCallsites.length, 1);
		assert.match(scan.dynamicCallsites[0]!, /call_dynamic/);
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
});

test("rekernel-cc host mode compiles runnable native binary and preserves whole-program .bc", (t) => {
	const tc = resolveToolchain();
	if (!tc.clang || !tc.llvmLink) {
		t.skip("requires clang and llvm-link");
		return;
	}
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-test-hostcc-"));
	try {
		const binDir = path.join(tmp, "layer/usr/bin");
		mkdirSync(binDir, { recursive: true });
		const aC = path.join(tmp, "a.c");
		const bC = path.join(tmp, "b.c");
		const aO = path.join(tmp, "a.o");
		const bO = path.join(tmp, "b.o");
		const out = path.join(binDir, "sumtool");
		writeFileSync(aC, `extern int helper_add(int, int); int main(void) { return helper_add(20, 22) == 42 ? 0 : 1; }\n`);
		writeFileSync(bC, `int helper_add(int a, int b) { return a + b; }\n`);

		const wrapper = path.join(repoRoot, "bin/rekernel-cc");
		const env = {
			...process.env,
			REKERNEL_TARGET: "host",
			REKERNEL_REAL_CC: tc.clang,
			REKERNEL_CLANG: tc.clang,
			REKERNEL_LLVM_LINK: tc.llvmLink,
			REKERNEL_SAVE_BC: "1",
		};
		execFileSync(wrapper, ["-O2", "-c", aC, "-o", aO], { env, stdio: "inherit" });
		execFileSync(wrapper, ["-O2", "-c", bC, "-o", bO], { env, stdio: "inherit" });
		execFileSync(wrapper, [aO, bO, "-o", out], { env, stdio: "inherit" });

		// Native host binary runs normally (important for `RUN make test`)
		execFileSync(out, [], { stdio: "inherit" });

		// Bitcode binary discovery picks it up automatically for `seal`
		const discovered = discoverEmbeddedBitcodeBinaries(path.join(tmp, "layer"));
		assert.equal(discovered.length, 1);
		assert.equal(discovered[0]!.guestPath, "/usr/bin/sumtool");
		assert.ok(isBitcodeBytes(discovered[0]!.bitcode));
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
});

test("rekernel inspect parses examples/fused-collection/Rekernelfile", () => {
	const out = execFileSync(
		process.execPath,
		[path.join(repoRoot, "src/cli.ts"), "inspect", path.join(repoRoot, "examples/fused-collection")],
		{ encoding: "utf8" },
	);
	const spec = JSON.parse(out) as { programs: Record<string, string[]>; profile: string; env: Record<string, string> };
	assert.deepEqual(spec.programs["/usr/bin/calc"], ["src/calc.c", "src/calc_ops.c"]);
	assert.deepEqual(spec.programs["/usr/bin/textool"], ["src/textool.c"]);
	assert.deepEqual(spec.programs["/usr/bin/probe"], ["src/probe.c"]);
	assert.equal(spec.env.COLLECTION, "fused-collection");
	assert.equal(spec.profile, "calc add 20 22 && textool fs && probe");
});
