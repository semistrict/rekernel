// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Wasm64 relocatable object manipulation, multicall symbol localization/prefixing,
// embedded LLVM bitcode extraction, constant kw_uk_syscall() reachability scanning,
// and closed-world sys_call_table pruning.

import { readFileSync } from "node:fs";

const WASM_MAGIC = [0x00, 0x61, 0x73, 0x6d] as const;
const ELF_MAGIC = [0x7f, 0x45, 0x4c, 0x46] as const;

const WASM_SYM_BINDING_WEAK = 0x01;
const WASM_SYM_BINDING_LOCAL = 0x02;
const WASM_SYM_VISIBILITY_HIDDEN = 0x04;
const WASM_SYM_UNDEFINED = 0x10;
const WASM_SYM_EXPORTED = 0x20;
const WASM_SYM_EXPLICIT_NAME = 0x40;

const SYMTAB_FUNCTION = 0;
const SYMTAB_DATA = 1;
const SYMTAB_GLOBAL = 2;
const SYMTAB_SECTION = 3;
const SYMTAB_EVENT = 4;
const SYMTAB_TABLE = 5;

const LINKING_SEGMENT_INFO = 5;
const LINKING_INIT_FUNCS = 6;
const LINKING_SYMBOL_TABLE = 8;

const WASM_SEG_FLAG_TLS = 0x02;

const SECTION_CUSTOM = 0;
const SECTION_TYPE = 1;
const SECTION_IMPORT = 2;
const SECTION_FUNCTION = 3;
const SECTION_CODE = 10;
const SECTION_DATA = 11;

// Wasm relocation types carrying a signed LEB128 addend (LLVM BinaryFormat/Wasm.h)
const RELOC_TYPES_WITH_ADDEND = new Set<number>([
	3,  // R_WASM_MEMORY_ADDR_LEB
	4,  // R_WASM_MEMORY_ADDR_SLEB
	5,  // R_WASM_MEMORY_ADDR_I32
	8,  // R_WASM_FUNCTION_OFFSET_I32
	9,  // R_WASM_SECTION_OFFSET_I32
	11, // R_WASM_MEMORY_ADDR_REL_SLEB
	14, // R_WASM_MEMORY_ADDR_LEB64
	15, // R_WASM_MEMORY_ADDR_SLEB64
	16, // R_WASM_MEMORY_ADDR_I64
	17, // R_WASM_MEMORY_ADDR_REL_SLEB64
	21, // R_WASM_MEMORY_ADDR_TLS_SLEB
	22, // R_WASM_FUNCTION_OFFSET_I64
	23, // R_WASM_MEMORY_ADDR_LOCREL_I32
	25, // R_WASM_MEMORY_ADDR_TLS_SLEB64
]);

const R_WASM_TABLE_INDEX_I32 = 2;
const R_WASM_TABLE_INDEX_I64 = 19;

// Syscalls invoked internally by arch/wasm/kernel/unikernel.c (uk_setup_fs, uk_setup_net)
// and crt0/multicall runtime (arm64 / asm-generic syscall numbers).
export const KERNEL_BOOT_SYSCALLS: readonly number[] = [
	29,  // ioctl (uk_setup_net)
	34,  // mkdirat (uk_setup_fs)
	40,  // mount (uk_setup_fs)
	56,  // openat (uk_setup_net)
	57,  // close (uk_setup_net)
	64,  // write (uk_setup_net)
	93,  // exit
	94,  // exit_group
	96,  // set_tid_address
	98,  // futex
	99,  // set_robust_list
	100, // get_robust_list
	132, // sigaltstack
	134, // rt_sigaction
	198, // socket (uk_setup_net)
	214, // brk
	215, // munmap
	216, // mremap
	222, // mmap
	226, // mprotect
	233, // madvise
	278, // getrandom (crt0)
];

// ---- LEB128 & Wasm binary helpers ----

export function readUleb(buf: Uint8Array, pos: number): [number, number] {
	let v = 0;
	let mul = 1;
	let byte = 0;
	do {
		if (pos >= buf.length) throw new Error("truncated ULEB128");
		byte = buf[pos++]!;
		v += (byte & 0x7f) * mul;
		mul *= 128;
	} while (byte & 0x80);
	return [v, pos];
}

export function readSleb(buf: Uint8Array, pos: number): [number, number] {
	let v = 0n;
	let shift = 0n;
	let byte = 0;
	do {
		if (pos >= buf.length) throw new Error("truncated SLEB128");
		byte = buf[pos++]!;
		v |= BigInt(byte & 0x7f) << shift;
		shift += 7n;
	} while (byte & 0x80);
	if ((byte & 0x40) !== 0) {
		v |= (~0n) << shift;
	}
	return [Number(v), pos];
}

export function skipLeb(buf: Uint8Array, pos: number): number {
	let byte = 0;
	do {
		if (pos >= buf.length) throw new Error("truncated LEB128");
		byte = buf[pos++]!;
	} while (byte & 0x80);
	return pos;
}

export function writeUleb(n: number): Buffer {
	const out: number[] = [];
	do {
		let b = n & 0x7f;
		n = Math.floor(n / 128);
		if (n) b |= 0x80;
		out.push(b);
	} while (n);
	return Buffer.from(out);
}

export function readStr(buf: Uint8Array, pos: number): [string, number] {
	const [len, start] = readUleb(buf, pos);
	const end = start + len;
	if (end > buf.length) throw new Error("truncated Wasm string");
	return [Buffer.from(buf.buffer, buf.byteOffset + start, len).toString("utf8"), end];
}

export function writeStr(s: string): Buffer {
	const b = Buffer.from(s, "utf8");
	return Buffer.concat([writeUleb(b.length), b]);
}

export function isWasmBytes(buf: Uint8Array): boolean {
	return buf.length >= 8 &&
		buf[0] === WASM_MAGIC[0] &&
		buf[1] === WASM_MAGIC[1] &&
		buf[2] === WASM_MAGIC[2] &&
		buf[3] === WASM_MAGIC[3];
}

export function isElfBytes(buf: Uint8Array): boolean {
	return buf.length >= 16 &&
		buf[0] === ELF_MAGIC[0] &&
		buf[1] === ELF_MAGIC[1] &&
		buf[2] === ELF_MAGIC[2] &&
		buf[3] === ELF_MAGIC[3];
}

export function isBitcodeBytes(buf: Uint8Array): boolean {
	if (buf.length < 4) return false;
	// Raw LLVM bitcode: 'B' 'C' 0xC0 0xDE
	if (buf[0] === 0x42 && buf[1] === 0x43 && buf[2] === 0xc0 && buf[3] === 0xde) return true;
	// Bitcode wrapper (Darwin / clang): 0xDE 0xC0 0x17 0x0B (little-endian 0x0B17C0DE)
	if (buf[0] === 0xde && buf[1] === 0xc0 && buf[2] === 0x17 && buf[3] === 0x0b) return true;
	return false;
}

export function isArchiveBytes(buf: Uint8Array): boolean {
	if (buf.length < 8) return false;
	return buf[0] === 0x21 && buf[1] === 0x3c && buf[2] === 0x61 && buf[3] === 0x72 &&
		buf[4] === 0x63 && buf[5] === 0x68 && buf[6] === 0x3e && buf[7] === 0x0a;
}

export function sanitizeProgId(name: string): string {
	const base = name.replace(/^.*\//, "").replace(/[^a-zA-Z0-9_]/g, "_").replace(/^_+/, "");
	if (!base) return "prog";
	return /^[0-9]/.test(base) ? `p_${base}` : base;
}

// ---- Wasm custom sections & embedded bitcode helpers ----

export function createWasmCustomSection(name: string, payload: Uint8Array): Buffer {
	const nm = writeStr(name);
	const bodyLen = nm.length + payload.length;
	return Buffer.concat([Buffer.from([SECTION_CUSTOM]), writeUleb(bodyLen), nm, Buffer.from(payload)]);
}

export function appendWasmCustomSection(wasm: Uint8Array, name: string, payload: Uint8Array): Buffer {
	if (!isWasmBytes(wasm)) throw new Error("not a WebAssembly module");
	return Buffer.concat([Buffer.from(wasm), createWasmCustomSection(name, payload)]);
}

export function readWasmCustomSection(wasm: Uint8Array, targetName: string): Uint8Array | null {
	if (!isWasmBytes(wasm)) return null;
	let p = 8;
	while (p < wasm.length) {
		const id = wasm[p++]!;
		let size: number;
		[size, p] = readUleb(wasm, p);
		const bodyStart = p;
		const bodyEnd = p + size;
		if (bodyEnd > wasm.length) break;
		if (id === SECTION_CUSTOM) {
			const [name, payloadStart] = readStr(wasm, bodyStart);
			if (name === targetName) {
				return wasm.subarray(payloadStart, bodyEnd);
			}
		}
		p = bodyEnd;
	}
	return null;
}

/**
 * Extract a named section from a 64-bit little-endian ELF object or executable
 * (used to read `.llvmbc` / `.rekernel.bc` embedded by `rekernel-cc`).
 */
export function readElfSection(elf: Uint8Array, sectionName: string): Uint8Array | null {
	if (!isElfBytes(elf) || elf.length < 64) return null;
	const eiClass = elf[4]; // 1 = 32-bit, 2 = 64-bit
	const eiData = elf[5];  // 1 = little-endian
	if (eiClass !== 2 || eiData !== 1) return null;

	const view = new DataView(elf.buffer, elf.byteOffset, elf.byteLength);
	const shoff = Number(view.getBigUint64(40, true));
	const shentsize = view.getUint16(58, true);
	const shnum = view.getUint16(60, true);
	const shstrndx = view.getUint16(62, true);
	if (!shoff || !shnum || shstrndx >= shnum) return null;
	if (shoff + shnum * shentsize > elf.length) return null;

	const strHdrOff = shoff + shstrndx * shentsize;
	const strTabOff = Number(view.getBigUint64(strHdrOff + 24, true));
	const strTabSize = Number(view.getBigUint64(strHdrOff + 32, true));
	if (strTabOff + strTabSize > elf.length) return null;

	const readCString = (off: number): string => {
		let end = off;
		while (end < strTabOff + strTabSize && elf[end] !== 0) end++;
		return Buffer.from(elf.buffer, elf.byteOffset + off, end - off).toString("utf8");
	};

	for (let i = 0; i < shnum; i++) {
		const hdr = shoff + i * shentsize;
		const nameOff = view.getUint32(hdr, true);
		const name = readCString(strTabOff + nameOff);
		if (name === sectionName) {
			const secOff = Number(view.getBigUint64(hdr + 24, true));
			const secSize = Number(view.getBigUint64(hdr + 32, true));
			if (secOff + secSize <= elf.length) {
				return elf.subarray(secOff, secOff + secSize);
			}
		}
	}
	return null;
}

/**
 * Parse a standard Unix `ar` archive (`!<arch>\n`) and return its member buffers.
 */
export function readArMembers(archive: Uint8Array): { name: string; data: Uint8Array }[] {
	if (!isArchiveBytes(archive)) return [];
	const members: { name: string; data: Uint8Array }[] = [];
	const dec = new TextDecoder();
	let longNames = "";
	let pos = 8;

	while (pos + 60 <= archive.length) {
		const rawName = dec.decode(archive.subarray(pos, pos + 16));
		const sizeStr = dec.decode(archive.subarray(pos + 48, pos + 58)).trim();
		const size = Number.parseInt(sizeStr, 10);
		if (!Number.isFinite(size) || size < 0) break;
		const dataStart = pos + 60;
		const dataEnd = dataStart + size;
		if (dataEnd > archive.length) break;

		const data = archive.subarray(dataStart, dataEnd);
		let name = rawName.trim();
		if (name === "//") {
			longNames = dec.decode(data);
		} else if (name === "/" || name === "/SYM64/" || name === "__.SYMDEF" || name === "__.SYMDEF SORTED") {
			// symbol table member, skip
		} else {
			if (name.startsWith("#1/")) {
				const nameLen = Number.parseInt(name.slice(3), 10);
				if (Number.isFinite(nameLen) && nameLen <= data.length) {
					const actualName = dec.decode(data.subarray(0, nameLen)).replace(/\0+$/, "");
					members.push({ name: actualName, data: data.subarray(nameLen) });
				}
			} else {
				if (name.startsWith("/") && longNames) {
					const off = Number.parseInt(name.slice(1), 10);
					const nl = longNames.indexOf("\n", off);
					name = (nl >= 0 ? longNames.slice(off, nl) : longNames.slice(off)).replace(/\/$/, "");
				} else {
					name = name.replace(/\/$/, "");
				}
				members.push({ name, data });
			}
		}
		pos = dataEnd + (size & 1);
	}
	return members;
}

/**
 * Extract one or more LLVM bitcode modules from:
 *  - a raw `.bc` file
 *  - a Wasm `.o` / executable containing `.llvmbc` or `rekernel.bc` custom section
 *  - an ELF `.o` / executable containing `.rekernel.bc` or `.llvmbc` section
 *  - a `.a` archive containing bitcode or bitcode-embedded `.o` members
 */
export function extractEmbeddedBitcode(input: Uint8Array): Uint8Array[] {
	if (isBitcodeBytes(input)) return [input];
	if (isWasmBytes(input)) {
		const rk = readWasmCustomSection(input, "rekernel.bc");
		if (rk && rk.length > 0 && isBitcodeBytes(rk)) return [rk];
		const llvm = readWasmCustomSection(input, ".llvmbc");
		if (llvm && llvm.length > 0 && isBitcodeBytes(llvm)) return [llvm];
		return [];
	}
	if (isElfBytes(input)) {
		const rk = readElfSection(input, ".rekernel.bc");
		if (rk && rk.length > 0 && isBitcodeBytes(rk)) return [rk];
		const llvm = readElfSection(input, ".llvmbc");
		if (llvm && llvm.length > 0 && isBitcodeBytes(llvm)) return [llvm];
		return [];
	}
	if (isArchiveBytes(input)) {
		const out: Uint8Array[] = [];
		for (const member of readArMembers(input)) {
			out.push(...extractEmbeddedBitcode(member.data));
		}
		return out;
	}
	return [];
}

// ---- Wasm TYPE / IMPORT / FUNCTION parsers ----

interface WasmFuncType {
	params: number[];
	results: number[];
}

interface ParsedImports {
	importedFuncs: { name: string; typeIdx: number }[];
	importedTables: string[];
	importedGlobals: string[];
	importedEvents: string[];
}

function parseTypeSection(buf: Uint8Array, start: number, end: number): WasmFuncType[] {
	const types: WasmFuncType[] = [];
	let p = start;
	let count: number;
	[count, p] = readUleb(buf, p);
	for (let i = 0; i < count && p < end; i++) {
		const form = buf[p++]!;
		if (form !== 0x60) throw new Error(`unsupported Wasm type form 0x${form.toString(16)}`);
		let nParams: number;
		[nParams, p] = readUleb(buf, p);
		const params: number[] = [];
		for (let j = 0; j < nParams; j++) params.push(buf[p++]!);
		let nResults: number;
		[nResults, p] = readUleb(buf, p);
		const results: number[] = [];
		for (let j = 0; j < nResults; j++) results.push(buf[p++]!);
		types.push({ params, results });
	}
	return types;
}

function parseImportSection(buf: Uint8Array, start: number, end: number): ParsedImports {
	const importedFuncs: { name: string; typeIdx: number }[] = [];
	const importedTables: string[] = [];
	const importedGlobals: string[] = [];
	const importedEvents: string[] = [];
	let p = start;
	let count: number;
	[count, p] = readUleb(buf, p);
	for (let i = 0; i < count && p < end; i++) {
		[, p] = readStr(buf, p); // module
		let field: string;
		[field, p] = readStr(buf, p);
		const kind = buf[p++]!;
		if (kind === 0x00) {
			let typeIdx: number;
			[typeIdx, p] = readUleb(buf, p);
			importedFuncs.push({ name: field, typeIdx });
		} else if (kind === 0x01) {
			p++; // elemtype
			const flags = buf[p++]!;
			p = skipLeb(buf, p);
			if (flags & 0x01) p = skipLeb(buf, p);
			importedTables.push(field);
		} else if (kind === 0x02) {
			const flags = buf[p++]!;
			p = skipLeb(buf, p);
			if (flags & 0x01) p = skipLeb(buf, p);
		} else if (kind === 0x03) {
			p += 2; // valtype + mut
			importedGlobals.push(field);
		} else if (kind === 0x04) {
			p++; // attr
			p = skipLeb(buf, p); // typeIdx
			importedEvents.push(field);
		} else {
			throw new Error(`unknown Wasm import kind ${kind}`);
		}
	}
	return { importedFuncs, importedTables, importedGlobals, importedEvents };
}

function parseFunctionSection(buf: Uint8Array, start: number, end: number): number[] {
	const typeIndices: number[] = [];
	let p = start;
	let count: number;
	[count, p] = readUleb(buf, p);
	for (let i = 0; i < count && p < end; i++) {
		let ti: number;
		[ti, p] = readUleb(buf, p);
		typeIndices.push(ti);
	}
	return typeIndices;
}

// ---- Per-program multicall symbol localization & prefixing ----

export type MainArity = 0 | 2 | 3;

export interface LocalizeProgramResult {
	bytes: Buffer;
	programId: string;
	entrySymbol: string;
	originalEntrySymbol: string;
	entryArity: MainArity;
	ctorNames: string[];
	localizedCount: number;
	prefixedSymbols: string[];
	undefinedSyms: string[];
	strongUndefinedSyms: string[];
	weakUndefinedSyms: string[];
}

interface ParsedSymEntry {
	index: number;
	kind: number;
	flags: number;
	isUndef: boolean;
	isWeak: boolean;
	isExplicitName: boolean;
	name: string | null;
	elemIdx: number;
	segIdx: number;
	segOff: number;
	segSize: number;
	rawStart: number;
	rawEnd: number;
}

function parseSymtabEntries(
	buf: Uint8Array,
	subBody: number,
	imports: ParsedImports,
): ParsedSymEntry[] {
	let r = subBody;
	let count: number;
	[count, r] = readUleb(buf, r);
	const out: ParsedSymEntry[] = [];
	for (let i = 0; i < count; i++) {
		const rawStart = r;
		const kind = buf[r++]!;
		let flags: number;
		[flags, r] = readUleb(buf, r);
		const isUndef = (flags & WASM_SYM_UNDEFINED) !== 0;
		const isWeak = (flags & WASM_SYM_BINDING_WEAK) !== 0;
		const isExplicitName = (flags & WASM_SYM_EXPLICIT_NAME) !== 0;
		let name: string | null = null;
		let elemIdx = 0;
		let segIdx = 0;
		let segOff = 0;
		let segSize = 0;

		if (
			kind === SYMTAB_FUNCTION || kind === SYMTAB_GLOBAL ||
			kind === SYMTAB_EVENT || kind === SYMTAB_TABLE
		) {
			[elemIdx, r] = readUleb(buf, r);
			if (!isUndef || isExplicitName) {
				[name, r] = readStr(buf, r);
			} else if (kind === SYMTAB_FUNCTION) {
				name = imports.importedFuncs[elemIdx]?.name ?? null;
			} else if (kind === SYMTAB_GLOBAL) {
				name = imports.importedGlobals[elemIdx] ?? null;
			} else if (kind === SYMTAB_EVENT) {
				name = imports.importedEvents[elemIdx] ?? null;
			} else if (kind === SYMTAB_TABLE) {
				name = imports.importedTables[elemIdx] ?? null;
			}
		} else if (kind === SYMTAB_DATA) {
			[name, r] = readStr(buf, r);
			if (!isUndef) {
				[segIdx, r] = readUleb(buf, r);
				[segOff, r] = readUleb(buf, r);
				[segSize, r] = readUleb(buf, r);
			}
		} else if (kind === SYMTAB_SECTION) {
			[elemIdx, r] = readUleb(buf, r);
		} else {
			throw new Error(`unknown Wasm symbol kind ${kind}`);
		}
		out.push({
			index: i,
			kind,
			flags,
			isUndef,
			isWeak,
			isExplicitName,
			name,
			elemIdx,
			segIdx,
			segOff,
			segSize,
			rawStart,
			rawEnd: r,
		});
	}
	return out;
}

/**
 * Localize a single program's relocatable Wasm64 object for multicall fusion:
 *  - Every defined symbol is prefixed with `kw_prog_<id>_*` and marked LOCAL+HIDDEN
 *    so arbitrarily many programs with conflicting globals/functions link cleanly.
 *  - The program's entry function (`__main_argc_argv`, `__main_void`, or `main`)
 *    is renamed to `kw_prog_<id>_main` (global, default visibility) and its exact
 *    Wasm signature arity (0, 2, or 3) is detected from the TYPE/FUNCTION section.
 *  - Deferred `__attribute__((constructor))` entries in `LINKING_INIT_FUNCS` are
 *    stripped and exported as `kw_prog_<id>_ctor_<k>` in priority order.
 *  - Undefined symbols (libc/kernel calls) remain untouched to resolve against the
 *    shared musl `libc.a` and Linux `vmlinux.o`.
 */
export function localizeProgramObject(
	input: Uint8Array,
	rawProgramId: string,
): LocalizeProgramResult {
	const buf = Buffer.from(input.buffer, input.byteOffset, input.byteLength);
	if (!isWasmBytes(buf)) throw new Error("input is not a WebAssembly object file");

	const programId = sanitizeProgId(rawProgramId);
	const prefix = `kw_prog_${programId}_`;
	const entrySymbol = `${prefix}main`;

	let types: WasmFuncType[] = [];
	let imports: ParsedImports = {
		importedFuncs: [],
		importedTables: [],
		importedGlobals: [],
		importedEvents: [],
	};
	let definedFuncTypes: number[] = [];

	// Pre-scan TYPE, IMPORT, FUNCTION sections
	{
		let p = 8;
		while (p < buf.length) {
			const id = buf[p++]!;
			let size: number;
			[size, p] = readUleb(buf, p);
			const bodyStart = p;
			const bodyEnd = p + size;
			if (bodyEnd > buf.length) throw new Error("truncated Wasm section");
			if (id === SECTION_TYPE) types = parseTypeSection(buf, bodyStart, bodyEnd);
			else if (id === SECTION_IMPORT) imports = parseImportSection(buf, bodyStart, bodyEnd);
			else if (id === SECTION_FUNCTION) definedFuncTypes = parseFunctionSection(buf, bodyStart, bodyEnd);
			p = bodyEnd;
		}
	}

	const getFuncArity = (funcIdx: number): MainArity => {
		const nImp = imports.importedFuncs.length;
		const typeIdx = funcIdx < nImp
			? imports.importedFuncs[funcIdx]?.typeIdx
			: definedFuncTypes[funcIdx - nImp];
		const ft = typeIdx !== undefined ? types[typeIdx] : undefined;
		const nParams = ft?.params.length ?? 2;
		if (nParams === 0) return 0;
		if (nParams >= 3) return 3;
		return 2;
	};

	const parts: Buffer[] = [buf.subarray(0, 8)];
	let p = 8;
	let sawLinking = false;
	let localizedCount = 0;
	let entryArity: MainArity = 2;
	let originalEntrySymbol = "";
	const ctorNames: string[] = [];
	const prefixedSymbols: string[] = [];
	const undefinedSyms: string[] = [];
	const strongUndefinedSyms: string[] = [];
	const weakUndefinedSyms: string[] = [];

	while (p < buf.length) {
		const secStart = p;
		const id = buf[p++]!;
		let size: number;
		[size, p] = readUleb(buf, p);
		const bodyStart = p;
		const bodyEnd = p + size;
		if (bodyEnd > buf.length) throw new Error("truncated Wasm section");

		if (id === SECTION_CUSTOM) {
			const [secName, sp] = readStr(buf, bodyStart);
			if (secName === "linking") {
				sawLinking = true;
				const [ver, subStart0] = readUleb(buf, sp);
				if (ver !== 2) throw new Error(`unsupported Wasm linking section version ${ver}`);

				interface SubSec { subStart: number; subId: number; subBody: number; subEnd: number }
				const subsections: SubSec[] = [];
				const initEntries: { prio: number; symIdx: number; order: number }[] = [];
				let q = subStart0;
				while (q < bodyEnd) {
					const subStart = q;
					const subId = buf[q++]!;
					let subSize: number;
					[subSize, q] = readUleb(buf, q);
					const subBody = q;
					const subEnd = q + subSize;
					if (subEnd > bodyEnd) throw new Error("truncated linking subsection");
					subsections.push({ subStart, subId, subBody, subEnd });
					if (subId === LINKING_INIT_FUNCS) {
						let r = subBody;
						let cnt: number;
						[cnt, r] = readUleb(buf, r);
						for (let k = 0; k < cnt; k++) {
							let prio: number;
							let symIdx: number;
							[prio, r] = readUleb(buf, r);
							[symIdx, r] = readUleb(buf, r);
							initEntries.push({ prio, symIdx, order: k });
						}
					}
					q = subEnd;
				}

				initEntries.sort((a, b) => (a.prio - b.prio) || (a.order - b.order));
				const symIdxToCtorName = new Map<number, string>();
				for (const e of initEntries) {
					let cname = symIdxToCtorName.get(e.symIdx);
					if (!cname) {
						cname = `${prefix}ctor_${symIdxToCtorName.size}`;
						symIdxToCtorName.set(e.symIdx, cname);
					}
					ctorNames.push(cname);
				}

				const subParts: Buffer[] = [buf.subarray(bodyStart, subStart0)];
				for (const { subStart, subId, subBody, subEnd } of subsections) {
					if (subId === LINKING_INIT_FUNCS) {
						// Stripped: deferred per-program ctors run before kw_prog_<id>_main
						continue;
					}
					if (subId === LINKING_SEGMENT_INFO) {
						let r = subBody;
						let segCount: number;
						[segCount, r] = readUleb(buf, r);
						const segParts: Buffer[] = [writeUleb(segCount)];
						for (let s = 0; s < segCount; s++) {
							let segName: string;
							let align: number;
							let segFlags: number;
							[segName, r] = readStr(buf, r);
							[align, r] = readUleb(buf, r);
							[segFlags, r] = readUleb(buf, r);
							const isTls = (segFlags & WASM_SEG_FLAG_TLS) !== 0;
							const isStandard = segName === ".data" || segName.startsWith(".data.") ||
								segName === ".rodata" || segName.startsWith(".rodata.") ||
								segName === ".bss" || segName.startsWith(".bss.") ||
								segName === ".tdata" || segName.startsWith(".tdata.") ||
								segName === ".tbss" || segName.startsWith(".tbss.");
							const outName = (!isTls && !isStandard)
								? `.data.uk_${programId}_${segName.replace(/[^a-zA-Z0-9_]/g, "_")}`
								: segName;
							segParts.push(writeStr(outName), writeUleb(align), writeUleb(segFlags));
						}
						const newSegBody = Buffer.concat(segParts);
						subParts.push(Buffer.from([subId]), writeUleb(newSegBody.length), newSegBody);
						continue;
					}
					if (subId === LINKING_SYMBOL_TABLE) {
						const syms = parseSymtabEntries(buf, subBody, imports);

						// Pick the program's entry function with priority:
						// __main_argc_argv > __main_void > main > kw_prog_<id>_main
						const definedFuncs = syms.filter((s) => !s.isUndef && s.kind === SYMTAB_FUNCTION);
						const entrySym =
							definedFuncs.find((s) => s.name === "__main_argc_argv") ??
							definedFuncs.find((s) => s.name === "__main_void") ??
							definedFuncs.find((s) => s.name === "main") ??
							definedFuncs.find((s) => s.name === entrySymbol);

						if (!entrySym) {
							throw new Error(
								`program "${rawProgramId}" defines no main/__main_argc_argv/__main_void entry point`,
							);
						}
						originalEntrySymbol = entrySym.name ?? "main";
						entryArity = getFuncArity(entrySym.elemIdx);

						const symParts: Buffer[] = [writeUleb(syms.length)];
						for (const sym of syms) {
							if (sym.isUndef) {
								if (sym.name) {
									undefinedSyms.push(sym.name);
									if (sym.isWeak) weakUndefinedSyms.push(sym.name);
									else strongUndefinedSyms.push(sym.name);
								}
								symParts.push(buf.subarray(sym.rawStart, sym.rawEnd));
								continue;
							}
							if (sym.kind === SYMTAB_SECTION) {
								symParts.push(buf.subarray(sym.rawStart, sym.rawEnd));
								continue;
							}

							const ctorRename = symIdxToCtorName.get(sym.index);
							if (ctorRename && sym.kind === SYMTAB_FUNCTION) {
								symParts.push(
									Buffer.from([sym.kind]),
									writeUleb(0),
									writeUleb(sym.elemIdx),
									writeStr(ctorRename),
								);
								continue;
							}

							if (sym.index === entrySym.index) {
								// Export renamed main as kw_prog_<id>_main
								symParts.push(
									Buffer.from([sym.kind]),
									writeUleb(0),
									writeUleb(sym.elemIdx),
									writeStr(entrySymbol),
								);
								prefixedSymbols.push(entrySymbol);
								continue;
							}

							// Localize + prefix every other defined symbol
							const origName = sym.name ?? `sym_${sym.index}`;
							const newName = origName.startsWith(prefix) ? origName : `${prefix}${origName}`;
							const newFlags =
								(sym.flags & ~(WASM_SYM_BINDING_WEAK | WASM_SYM_EXPORTED)) |
								WASM_SYM_BINDING_LOCAL |
								WASM_SYM_VISIBILITY_HIDDEN;
							localizedCount++;
							prefixedSymbols.push(newName);

							if (sym.kind === SYMTAB_DATA) {
								symParts.push(
									Buffer.from([sym.kind]),
									writeUleb(newFlags),
									writeStr(newName),
									writeUleb(sym.segIdx),
									writeUleb(sym.segOff),
									writeUleb(sym.segSize),
								);
							} else {
								symParts.push(
									Buffer.from([sym.kind]),
									writeUleb(newFlags),
									writeUleb(sym.elemIdx),
									writeStr(newName),
								);
							}
						}
						const newSubBody = Buffer.concat(symParts);
						subParts.push(Buffer.from([subId]), writeUleb(newSubBody.length), newSubBody);
					} else {
						subParts.push(buf.subarray(subStart, subEnd));
					}
				}
				const newSecBody = Buffer.concat(subParts);
				parts.push(Buffer.from([SECTION_CUSTOM]), writeUleb(newSecBody.length), newSecBody);
				p = bodyEnd;
				continue;
			}
		}
		parts.push(buf.subarray(secStart, bodyEnd));
		p = bodyEnd;
	}

	if (!sawLinking) throw new Error("input is not a relocatable Wasm object (no linking section)");

	return {
		bytes: Buffer.concat(parts),
		programId,
		entrySymbol,
		originalEntrySymbol,
		entryArity,
		ctorNames,
		localizedCount,
		prefixedSymbols,
		undefinedSyms,
		strongUndefinedSyms,
		weakUndefinedSyms,
	};
}

/**
 * Generate Wasm64 assembly defining a void() constructor runner calling each ctor in order.
 */
export function generateCtorsRunnerAsm(runnerSymbol: string, ctorNames: string[]): string {
	const lines = [
		`\t.section\t.text.${runnerSymbol},"",@`,
		`\t.globl\t${runnerSymbol}`,
		`\t.type\t${runnerSymbol},@function`,
	];
	for (const name of new Set(ctorNames)) {
		lines.push(`\t.functype\t${name} () -> ()`);
	}
	lines.push(`${runnerSymbol}:`);
	lines.push(`\t.functype\t${runnerSymbol} () -> ()`);
	for (const name of ctorNames) {
		lines.push(`\tcall\t${name}`);
	}
	lines.push("\tend_function\n");
	return lines.join("\n");
}

// ---- Closed-world constant kw_uk_syscall(NR, ...) reachability scanner ----

export interface SyscallScanResult {
	reachableSyscalls: Set<number>;
	directSites: number;
	wrapperFuncs: string[];
	dynamicCallsites: string[];
	scannedFunctions: number;
}

type AbstractVal =
	| { kind: "const"; value: number }
	| { kind: "param"; paramIdx: number }
	| { kind: "unknown" };

const UNKNOWN_VAL: AbstractVal = { kind: "unknown" };

interface CallSiteRecord {
	callerIdx: number;
	calleeIdx: number;
	args: AbstractVal[];
}

function readBlockArity(
	buf: Uint8Array,
	pos: number,
	types: WasmFuncType[],
): { paramArity: number; resultArity: number; nextPos: number } {
	const b = buf[pos]!;
	if (b === 0x40) return { paramArity: 0, resultArity: 0, nextPos: pos + 1 };
	if (b === 0x7f || b === 0x7e || b === 0x7d || b === 0x7c || b === 0x7b || b === 0x70 || b === 0x6f) {
		return { paramArity: 0, resultArity: 1, nextPos: pos + 1 };
	}
	const [typeIdx, nextPos] = readSleb(buf, pos);
	const ft = types[typeIdx];
	return {
		paramArity: ft?.params.length ?? 0,
		resultArity: ft?.results.length ?? 0,
		nextPos,
	};
}

function skipMemArg(buf: Uint8Array, pos: number): number {
	let align: number;
	[align, pos] = readUleb(buf, pos);
	if (align >= 64) {
		// multi-memory memidx
		pos = skipLeb(buf, pos);
	}
	// memory64 offset (u64 ULEB128)
	return skipLeb(buf, pos);
}

/**
 * Scan a relocatable Wasm64 object (e.g., fused `collection.o` containing all
 * localized programs + multicall dispatcher + pulled-in musl `libc.a` code) to
 * find all statically reachable Linux syscall numbers passed to `kw_uk_syscall(nr, ...)`.
 *
 * Performs interprocedural fixed-point propagation through syscall-forwarding wrappers
 * such as musl's `__syscall_cp` / `__syscall_cp_c` / `syscall`.
 */
export function scanReachableSyscalls(wasmObj: Uint8Array): SyscallScanResult {
	if (!isWasmBytes(wasmObj)) throw new Error("scanReachableSyscalls: input is not a Wasm object");

	let types: WasmFuncType[] = [];
	let imports: ParsedImports = {
		importedFuncs: [],
		importedTables: [],
		importedGlobals: [],
		importedEvents: [],
	};
	let definedFuncTypes: number[] = [];
	let codeStart = 0;
	let codeEnd = 0;
	const funcNames = new Map<number, string>();

	let p = 8;
	while (p < wasmObj.length) {
		const id = wasmObj[p++]!;
		let size: number;
		[size, p] = readUleb(wasmObj, p);
		const bodyStart = p;
		const bodyEnd = p + size;
		if (bodyEnd > wasmObj.length) throw new Error("truncated Wasm section");
		if (id === SECTION_TYPE) types = parseTypeSection(wasmObj, bodyStart, bodyEnd);
		else if (id === SECTION_IMPORT) imports = parseImportSection(wasmObj, bodyStart, bodyEnd);
		else if (id === SECTION_FUNCTION) definedFuncTypes = parseFunctionSection(wasmObj, bodyStart, bodyEnd);
		else if (id === SECTION_CODE) { codeStart = bodyStart; codeEnd = bodyEnd; }
		else if (id === SECTION_CUSTOM) {
			const [secName, sp] = readStr(wasmObj, bodyStart);
			if (secName === "linking") {
				let lp = sp;
				[, lp] = readUleb(wasmObj, lp); // ver
				while (lp < bodyEnd) {
					const subId = wasmObj[lp++]!;
					let subSz: number;
					[subSz, lp] = readUleb(wasmObj, lp);
					const subEnd = lp + subSz;
					if (subId === LINKING_SYMBOL_TABLE) {
						const syms = parseSymtabEntries(wasmObj, lp, imports);
						for (const s of syms) {
							if (s.kind === SYMTAB_FUNCTION && s.name && !funcNames.has(s.elemIdx)) {
								funcNames.set(s.elemIdx, s.name);
							}
						}
					}
					lp = subEnd;
				}
			}
		}
		p = bodyEnd;
	}

	const nImp = imports.importedFuncs.length;
	for (let i = 0; i < nImp; i++) {
		if (!funcNames.has(i)) funcNames.set(i, imports.importedFuncs[i]!.name);
	}

	const getFuncType = (funcIdx: number): WasmFuncType => {
		const ti = funcIdx < nImp
			? imports.importedFuncs[funcIdx]?.typeIdx
			: definedFuncTypes[funcIdx - nImp];
		return (ti !== undefined ? types[ti] : undefined) ?? { params: [], results: [] };
	};

	const kwSyscallIdx = imports.importedFuncs.findIndex((f) => f.name === "kw_uk_syscall");
	if (kwSyscallIdx < 0 || codeStart === 0) {
		return {
			reachableSyscalls: new Set<number>(),
			directSites: 0,
			wrapperFuncs: [],
			dynamicCallsites: [],
			scannedFunctions: 0,
		};
	}

	const callsites: CallSiteRecord[] = [];
	let cp = codeStart;
	let bodyCount: number;
	[bodyCount, cp] = readUleb(wasmObj, cp);

	for (let fi = 0; fi < bodyCount && cp < codeEnd; fi++) {
		const funcIdx = nImp + fi;
		const ft = getFuncType(funcIdx);
		let bodySize: number;
		[bodySize, cp] = readUleb(wasmObj, cp);
		const bodyEndPos = cp + bodySize;

		// Parse local declarations
		let q = cp;
		let localDeclCount: number;
		[localDeclCount, q] = readUleb(wasmObj, q);
		const locals: AbstractVal[] = ft.params.map((_, idx) => ({ kind: "param", paramIdx: idx }));
		for (let d = 0; d < localDeclCount; d++) {
			let n: number;
			[n, q] = readUleb(wasmObj, q);
			q++; // valtype
			for (let k = 0; k < n; k++) locals.push({ kind: "const", value: 0 });
		}

		// Abstract evaluation of function body
		const stack: AbstractVal[] = [];
		interface CtrlFrame {
			opcode: number;
			baseHeight: number;
			resultArity: number;
			unreachable: boolean;
			savedLocals?: AbstractVal[];
		}
		const ctrl: CtrlFrame[] = [{
			opcode: 0x02,
			baseHeight: 0,
			resultArity: ft.results.length,
			unreachable: false,
		}];

		const pop = (): AbstractVal => {
			const top = ctrl[ctrl.length - 1]!;
			if (top.unreachable || stack.length <= top.baseHeight) return UNKNOWN_VAL;
			return stack.pop()!;
		};
		const popN = (n: number): AbstractVal[] => {
			const args = new Array<AbstractVal>(n);
			for (let k = n - 1; k >= 0; k--) args[k] = pop();
			return args;
		};
		const push = (v: AbstractVal) => {
			const top = ctrl[ctrl.length - 1]!;
			if (!top.unreachable) stack.push(v);
		};
		const pushUnknownN = (n: number) => {
			for (let k = 0; k < n; k++) push(UNKNOWN_VAL);
		};
		const invalidateNonParamLocals = () => {
			for (let k = ft.params.length; k < locals.length; k++) locals[k] = UNKNOWN_VAL;
		};
		const invalidateAllLocals = () => {
			for (let k = 0; k < locals.length; k++) locals[k] = UNKNOWN_VAL;
		};

		while (q < bodyEndPos && ctrl.length > 0) {
			const op = wasmObj[q++]!;
			const top = ctrl[ctrl.length - 1]!;

			if (op === 0x00) { // unreachable
				top.unreachable = true;
				stack.length = top.baseHeight;
			} else if (op === 0x01) { // nop
			} else if (op === 0x02 || op === 0x03 || op === 0x04) { // block, loop, if
				const { paramArity, resultArity, nextPos } = readBlockArity(wasmObj, q, types);
				q = nextPos;
				if (op === 0x04) pop(); // condition
				const blockParams = popN(paramArity);
				const baseHeight = stack.length;
				for (const bp of blockParams) push(bp);
				if (op === 0x03) invalidateNonParamLocals();
				ctrl.push({
					opcode: op,
					baseHeight,
					resultArity,
					unreachable: top.unreachable,
					savedLocals: op === 0x04 ? locals.slice() : undefined,
				});
			} else if (op === 0x05) { // else
				stack.length = top.baseHeight;
				if (top.savedLocals) {
					for (let k = 0; k < locals.length; k++) locals[k] = top.savedLocals[k]!;
				} else {
					invalidateNonParamLocals();
				}
				const parent = ctrl[ctrl.length - 2];
				top.unreachable = parent ? parent.unreachable : false;
			} else if (op === 0x1f) { // try_table (Wasm 3.0 EH)
				const { paramArity, resultArity, nextPos } = readBlockArity(wasmObj, q, types);
				q = nextPos;
				let nCatches: number;
				[nCatches, q] = readUleb(wasmObj, q);
				for (let c = 0; c < nCatches; c++) {
					const kind = wasmObj[q++]!;
					if (kind === 0x00 || kind === 0x01) { // catch / catch_ref
						q = skipLeb(wasmObj, q); // tagidx
						q = skipLeb(wasmObj, q); // labelidx
					} else { // catch_all / catch_all_ref
						q = skipLeb(wasmObj, q); // labelidx
					}
				}
				const blockParams = popN(paramArity);
				const baseHeight = stack.length;
				for (const bp of blockParams) push(bp);
				ctrl.push({ opcode: op, baseHeight, resultArity, unreachable: top.unreachable });
			} else if (op === 0x0b) { // end
				const frame = ctrl.pop()!;
				if (ctrl.length > 0) {
					const parent = ctrl[ctrl.length - 1]!;
					if (!parent.unreachable) {
						if (frame.resultArity === 1 && !frame.unreachable && stack.length > frame.baseHeight) {
							const res = stack[stack.length - 1]!;
							stack.length = frame.baseHeight;
							stack.push(res);
						} else {
							stack.length = frame.baseHeight;
							for (let k = 0; k < frame.resultArity; k++) stack.push(UNKNOWN_VAL);
						}
					} else {
						stack.length = parent.baseHeight;
					}
					if (frame.opcode === 0x04 || frame.opcode === 0x03) {
						// Conservative merge after if/loop: locals mutated inside may differ
						if (frame.savedLocals) {
							for (let k = 0; k < locals.length; k++) {
								if (locals[k] !== frame.savedLocals[k]) locals[k] = UNKNOWN_VAL;
							}
						}
					}
				}
			} else if (op === 0x0c) { // br
				q = skipLeb(wasmObj, q);
				top.unreachable = true;
				stack.length = top.baseHeight;
			} else if (op === 0x0d) { // br_if
				q = skipLeb(wasmObj, q);
				pop();
			} else if (op === 0x0e) { // br_table
				let cnt: number;
				[cnt, q] = readUleb(wasmObj, q);
				for (let k = 0; k <= cnt; k++) q = skipLeb(wasmObj, q);
				pop();
				top.unreachable = true;
				stack.length = top.baseHeight;
			} else if (op === 0x0f) { // return
				top.unreachable = true;
				stack.length = top.baseHeight;
			} else if (op === 0x08) { // throw
				q = skipLeb(wasmObj, q);
				top.unreachable = true;
				stack.length = top.baseHeight;
			} else if (op === 0x0a) { // throw_ref
				pop();
				top.unreachable = true;
				stack.length = top.baseHeight;
			} else if (op === 0x10 || op === 0x12) { // call / return_call
				let calleeIdx: number;
				[calleeIdx, q] = readUleb(wasmObj, q);
				const cft = getFuncType(calleeIdx);
				const args = popN(cft.params.length);
				if (!top.unreachable) {
					callsites.push({ callerIdx: funcIdx, calleeIdx, args });
				}
				if (op === 0x12) {
					top.unreachable = true;
					stack.length = top.baseHeight;
				} else {
					pushUnknownN(cft.results.length);
				}
			} else if (op === 0x11 || op === 0x13) { // call_indirect / return_call_indirect
				let typeIdx: number;
				[typeIdx, q] = readUleb(wasmObj, q);
				q = skipLeb(wasmObj, q); // tableidx
				pop(); // table index
				const cft = types[typeIdx];
				if (cft) popN(cft.params.length);
				if (op === 0x13) {
					top.unreachable = true;
					stack.length = top.baseHeight;
				} else if (cft) {
					pushUnknownN(cft.results.length);
				}
			} else if (op === 0x1a) { // drop
				pop();
			} else if (op === 0x1b) { // select
				pop();
				const v2 = pop();
				const v1 = pop();
				push(v1.kind === "const" && v2.kind === "const" && v1.value === v2.value ? v1 : UNKNOWN_VAL);
			} else if (op === 0x1c) { // select t*
				let cnt: number;
				[cnt, q] = readUleb(wasmObj, q);
				q += cnt;
				pop();
				pop();
				pop();
				push(UNKNOWN_VAL);
			} else if (op === 0x20) { // local.get
				let idx: number;
				[idx, q] = readUleb(wasmObj, q);
				push(locals[idx] ?? UNKNOWN_VAL);
			} else if (op === 0x21) { // local.set
				let idx: number;
				[idx, q] = readUleb(wasmObj, q);
				locals[idx] = pop();
			} else if (op === 0x22) { // local.tee
				let idx: number;
				[idx, q] = readUleb(wasmObj, q);
				const v = pop();
				locals[idx] = v;
				push(v);
			} else if (op === 0x23) { // global.get
				q = skipLeb(wasmObj, q);
				push(UNKNOWN_VAL);
			} else if (op === 0x24) { // global.set
				q = skipLeb(wasmObj, q);
				pop();
			} else if (op === 0x25) { // table.get
				q = skipLeb(wasmObj, q);
				pop();
				push(UNKNOWN_VAL);
			} else if (op === 0x26) { // table.set
				q = skipLeb(wasmObj, q);
				pop();
				pop();
			} else if (op >= 0x28 && op <= 0x35) { // loads
				q = skipMemArg(wasmObj, q);
				pop();
				push(UNKNOWN_VAL);
			} else if (op >= 0x36 && op <= 0x3e) { // stores
				q = skipMemArg(wasmObj, q);
				pop();
				pop();
			} else if (op === 0x3f) { // memory.size
				q = skipLeb(wasmObj, q);
				push(UNKNOWN_VAL);
			} else if (op === 0x40) { // memory.grow
				q = skipLeb(wasmObj, q);
				pop();
				push(UNKNOWN_VAL);
			} else if (op === 0x41) { // i32.const
				let v: number;
				[v, q] = readSleb(wasmObj, q);
				push({ kind: "const", value: v });
			} else if (op === 0x42) { // i64.const
				let v: number;
				[v, q] = readSleb(wasmObj, q);
				push({ kind: "const", value: v });
			} else if (op === 0x43) { // f32.const
				q += 4;
				push(UNKNOWN_VAL);
			} else if (op === 0x44) { // f64.const
				q += 8;
				push(UNKNOWN_VAL);
			} else if (op === 0xac || op === 0xad) { // i64.extend_i32_s / i64.extend_i32_u
				const v = pop();
				push(v);
			} else if (op === 0xa7) { // i32.wrap_i64
				const v = pop();
				push(v);
			} else if (
				op === 0x45 || op === 0x50 || // i32/i64.eqz
				(op >= 0x67 && op <= 0x69) || // i32 clz/ctz/popcnt
				(op >= 0x79 && op <= 0x7b) || // i64 clz/ctz/popcnt
				(op >= 0x8b && op <= 0x91) || // f32 unary
				(op >= 0x99 && op <= 0x9f) || // f64 unary
				(op >= 0xa8 && op <= 0xc4)    // conversions + sign extensions
			) {
				pop();
				push(UNKNOWN_VAL);
			} else if (
				(op >= 0x46 && op <= 0x4f) ||
				(op >= 0x51 && op <= 0x66) ||
				(op >= 0x6a && op <= 0x78) ||
				(op >= 0x7c && op <= 0x8a) ||
				(op >= 0x92 && op <= 0x98) ||
				(op >= 0xa0 && op <= 0xa6)
			) { // binary ops
				pop();
				pop();
				push(UNKNOWN_VAL);
			} else if (op === 0xd0) { // ref.null
				q = skipLeb(wasmObj, q);
				push(UNKNOWN_VAL);
			} else if (op === 0xd1) { // ref.is_null
				pop();
				push(UNKNOWN_VAL);
			} else if (op === 0xd2) { // ref.func
				q = skipLeb(wasmObj, q);
				push(UNKNOWN_VAL);
			} else if (op === 0xfc) { // misc / bulk memory / table ops
				let sub: number;
				[sub, q] = readUleb(wasmObj, q);
				if (sub <= 7) { // saturating trunc
					pop();
					push(UNKNOWN_VAL);
				} else if (sub === 8) { // memory.init
					q = skipLeb(wasmObj, q);
					q = skipLeb(wasmObj, q);
					popN(3);
				} else if (sub === 9) { // data.drop
					q = skipLeb(wasmObj, q);
				} else if (sub === 10) { // memory.copy
					q = skipLeb(wasmObj, q);
					q = skipLeb(wasmObj, q);
					popN(3);
				} else if (sub === 11) { // memory.fill
					q = skipLeb(wasmObj, q);
					popN(3);
				} else if (sub === 12) { // table.init
					q = skipLeb(wasmObj, q);
					q = skipLeb(wasmObj, q);
					popN(3);
				} else if (sub === 13) { // elem.drop
					q = skipLeb(wasmObj, q);
				} else if (sub === 14) { // table.copy
					q = skipLeb(wasmObj, q);
					q = skipLeb(wasmObj, q);
					popN(3);
				} else if (sub === 15) { // table.grow
					q = skipLeb(wasmObj, q);
					popN(2);
					push(UNKNOWN_VAL);
				} else if (sub === 16) { // table.size
					q = skipLeb(wasmObj, q);
					push(UNKNOWN_VAL);
				} else if (sub === 17) { // table.fill
					q = skipLeb(wasmObj, q);
					popN(3);
				}
			} else if (op === 0xfd) { // SIMD + relaxed-simd
				let sub: number;
				[sub, q] = readUleb(wasmObj, q);
				if ((sub >= 0 && sub <= 11) || sub === 92 || sub === 93) {
					q = skipMemArg(wasmObj, q);
					pop();
					push(UNKNOWN_VAL);
				} else if (sub === 12) { // v128.const
					q += 16;
					push(UNKNOWN_VAL);
				} else if (sub === 13) { // i8x16.shuffle
					q += 16;
					popN(2);
					push(UNKNOWN_VAL);
				} else if (sub >= 21 && sub <= 34) { // extract/replace lane
					q++; // laneidx
					if (sub === 22 || sub === 25 || sub === 28 || sub === 30 || sub === 32 || sub === 34) {
						popN(2);
					} else {
						pop();
					}
					push(UNKNOWN_VAL);
				} else if (sub >= 84 && sub <= 91) { // load/store lane
					q = skipMemArg(wasmObj, q);
					q++; // laneidx
					popN(2);
					if (sub <= 87) push(UNKNOWN_VAL);
				} else if (sub === 82 || sub === 258 || sub === 259 || sub === 265 || sub === 266 || sub === 267 || sub === 268 || sub === 273 || sub === 274) {
					// ternary SIMD ops (bitselect, relaxed fma/laneselect/dot_add)
					popN(3);
					push(UNKNOWN_VAL);
				} else if (
					(sub >= 15 && sub <= 20) || sub === 77 || sub === 83 ||
					(sub >= 94 && sub <= 107) || (sub >= 124 && sub <= 135) ||
					(sub >= 160 && sub <= 171) || (sub >= 192 && sub <= 207) ||
					(sub >= 224 && sub <= 255) || sub === 256 || sub === 257 || sub === 260 || sub === 261
				) {
					pop();
					push(UNKNOWN_VAL);
				} else {
					popN(2);
					push(UNKNOWN_VAL);
				}
			} else if (op === 0xfe) { // atomics
				let sub: number;
				[sub, q] = readUleb(wasmObj, q);
				if (sub === 0x03) { // atomic.fence
					q++;
				} else {
					q = skipMemArg(wasmObj, q);
					if (sub === 0x00) { // notify
						popN(2);
						push(UNKNOWN_VAL);
					} else if (sub === 0x01 || sub === 0x02) { // wait32/wait64
						popN(3);
						push(UNKNOWN_VAL);
					} else if (sub >= 0x10 && sub <= 0x16) { // atomic load
						pop();
						push(UNKNOWN_VAL);
					} else if (sub >= 0x17 && sub <= 0x1d) { // atomic store
						popN(2);
					} else if (sub >= 0x48 && sub <= 0x4e) { // cmpxchg
						popN(3);
						push(UNKNOWN_VAL);
					} else { // rmw
						popN(2);
						push(UNKNOWN_VAL);
					}
				}
			} else {
				// Unknown opcode — abort scanning this function conservatively
				invalidateAllLocals();
				break;
			}
		}
		cp = bodyEndPos;
	}

	// Fixed-point interprocedural resolution of syscall number parameters
	const syscallParamSlots = new Map<number, Set<number>>();
	syscallParamSlots.set(kwSyscallIdx, new Set([0]));

	const reachableSyscalls = new Set<number>();
	let changed = true;
	while (changed) {
		changed = false;
		for (const cs of callsites) {
			const calleeSlots = syscallParamSlots.get(cs.calleeIdx);
			if (!calleeSlots) continue;
			for (const slot of calleeSlots) {
				const arg = cs.args[slot];
				if (!arg) continue;
				if (arg.kind === "const") {
					if (arg.value >= 0 && arg.value < 512 && !reachableSyscalls.has(arg.value)) {
						reachableSyscalls.add(arg.value);
						changed = true;
					}
				} else if (arg.kind === "param") {
					let callerSet = syscallParamSlots.get(cs.callerIdx);
					if (!callerSet) {
						callerSet = new Set<number>();
						syscallParamSlots.set(cs.callerIdx, callerSet);
					}
					if (!callerSet.has(arg.paramIdx)) {
						callerSet.add(arg.paramIdx);
						changed = true;
					}
				}
			}
		}
	}

	let directSites = 0;
	const dynamicSet = new Set<string>();
	for (const cs of callsites) {
		const calleeSlots = syscallParamSlots.get(cs.calleeIdx);
		if (!calleeSlots) continue;
		if (cs.calleeIdx === kwSyscallIdx) directSites++;
		for (const slot of calleeSlots) {
			const arg = cs.args[slot];
			if (!arg || arg.kind === "unknown") {
				const callerName = funcNames.get(cs.callerIdx) ?? `func#${cs.callerIdx}`;
				const calleeName = funcNames.get(cs.calleeIdx) ?? `func#${cs.calleeIdx}`;
				dynamicSet.add(`${callerName} -> ${calleeName}`);
			}
		}
	}

	const wrapperFuncs: string[] = [];
	for (const idx of syscallParamSlots.keys()) {
		if (idx !== kwSyscallIdx) {
			wrapperFuncs.push(funcNames.get(idx) ?? `func#${idx}`);
		}
	}

	return {
		reachableSyscalls,
		directSites,
		wrapperFuncs,
		dynamicCallsites: [...dynamicSet].sort(),
		scannedFunctions: bodyCount,
	};
}

/**
 * Also scan LLVM IR text (e.g. from `llvm-dis`) for constant `kw_uk_syscall(i64 <NR>, ...)`.
 */
export function scanSyscallsInLlvmIr(irText: string): Set<number> {
	const found = new Set<number>();
	const re = /call\s+(?:tail\s+|musttail\s+)?i64\s+@kw_uk_syscall\s*\(\s*i64\s+(?:noundef\s+)?(\d+)/g;
	for (const m of irText.matchAll(re)) {
		const nr = Number.parseInt(m[1]!, 10);
		if (nr >= 0 && nr < 512) found.add(nr);
	}
	return found;
}

// ---- Closed-world sys_call_table pruning on relocatable vmlinux.o ----

export interface PruneSyscallTableResult {
	bytes: Buffer;
	totalSlots: number;
	keptSlots: number;
	prunedSlots: number;
	keptSyscalls: { nr: number; symbol: string }[];
	prunedSyscalls: { nr: number; symbol: string }[];
}

/**
 * Rewrite `sys_call_table` relocations in a relocatable `vmlinux.o` so every
 * unreachable syscall slot points to `__wasm_sys_ni_syscall` instead of its
 * handler `__wasm_sys_<name>`. Once unreachable handlers lose their table
 * reference, `wasm-opt --remove-unused-module-elements --dae` / DCE removes
 * the handlers and their transitive dead kernel call graph.
 */
export function pruneKernelSyscallTable(
	vmlinuxObj: Uint8Array,
	keepSyscallNumbers: ReadonlySet<number>,
): PruneSyscallTableResult {
	const buf = Buffer.from(vmlinuxObj.buffer, vmlinuxObj.byteOffset, vmlinuxObj.byteLength);
	if (!isWasmBytes(buf)) throw new Error("pruneKernelSyscallTable: input is not a Wasm object");

	let dataBodyStart = 0;
	let linkingStart = 0;
	let linkingEnd = 0;
	let relocDataSecStart = 0;
	let relocDataSecEnd = 0;
	let relocDataBodyStart = 0;
	let relocDataPayloadStart = 0;
	let imports: ParsedImports = {
		importedFuncs: [],
		importedTables: [],
		importedGlobals: [],
		importedEvents: [],
	};

	let p = 8;
	while (p < buf.length) {
		const secStart = p;
		const id = buf[p++]!;
		let sz: number;
		[sz, p] = readUleb(buf, p);
		const bodyStart = p;
		const bodyEnd = p + sz;
		if (bodyEnd > buf.length) throw new Error("truncated Wasm section in vmlinux.o");
		if (id === SECTION_IMPORT) imports = parseImportSection(buf, bodyStart, bodyEnd);
		else if (id === SECTION_DATA) dataBodyStart = bodyStart;
		else if (id === SECTION_CUSTOM) {
			const [nm, sp] = readStr(buf, bodyStart);
			if (nm === "linking") {
				linkingStart = sp;
				linkingEnd = bodyEnd;
			} else if (nm === "reloc.DATA") {
				relocDataSecStart = secStart;
				relocDataSecEnd = bodyEnd;
				relocDataBodyStart = bodyStart;
				relocDataPayloadStart = sp;
			}
		}
		p = bodyEnd;
	}

	if (!dataBodyStart || !linkingStart || !relocDataPayloadStart) {
		throw new Error("vmlinux.o is missing DATA, linking, or reloc.DATA sections");
	}

	// Parse DATA segment payload offsets relative to dataBodyStart
	let dp = dataBodyStart;
	let segCount: number;
	[segCount, dp] = readUleb(buf, dp);
	const segPayloads: { relOff: number; len: number }[] = [];
	for (let i = 0; i < segCount; i++) {
		let flags: number;
		[flags, dp] = readUleb(buf, dp);
		if ((flags & 1) === 0) {
			if (flags & 2) [, dp] = readUleb(buf, dp);
			while (buf[dp] !== 0x0b) {
				const op = buf[dp++]!;
				if (op === 0x41 || op === 0x42) dp = skipLeb(buf, dp);
				else if (op === 0x23) dp = skipLeb(buf, dp);
				else throw new Error(`unexpected DATA init expr opcode 0x${op.toString(16)}`);
			}
			dp++; // end 0x0b
		}
		let len: number;
		[len, dp] = readUleb(buf, dp);
		segPayloads.push({ relOff: dp - dataBodyStart, len });
		dp += len;
	}

	// Parse linking symbol table for sys_call_table and __wasm_sys_ni_syscall
	let lp = linkingStart;
	[, lp] = readUleb(buf, lp); // version
	let syms: ParsedSymEntry[] = [];
	while (lp < linkingEnd) {
		const subId = buf[lp++]!;
		let subSz: number;
		[subSz, lp] = readUleb(buf, lp);
		const subEnd = lp + subSz;
		if (subId === LINKING_SYMBOL_TABLE) {
			syms = parseSymtabEntries(buf, lp, imports);
			break;
		}
		lp = subEnd;
	}

	const sctSym = syms.find((s) => s.kind === SYMTAB_DATA && !s.isUndef && s.name === "sys_call_table");
	if (!sctSym) throw new Error("vmlinux.o does not define sys_call_table");
	const niSym = syms.find(
		(s) => s.kind === SYMTAB_FUNCTION && (s.name === "__wasm_sys_ni_syscall" || s.name === "sys_ni_syscall"),
	);
	if (!niSym) throw new Error("vmlinux.o does not contain __wasm_sys_ni_syscall");

	const segInfo = segPayloads[sctSym.segIdx];
	if (!segInfo) throw new Error(`invalid segment index ${sctSym.segIdx} for sys_call_table`);

	const sctStart = segInfo.relOff + sctSym.segOff;
	const sctEnd = sctStart + sctSym.segSize;
	const slotBytes = 8; // wasm64 pointers

	// Rewrite reloc.DATA entries belonging to sys_call_table
	let rp = relocDataPayloadStart;
	let targetSecIdx: number;
	let relCnt: number;
	[targetSecIdx, rp] = readUleb(buf, rp);
	[relCnt, rp] = readUleb(buf, rp);

	const relParts: Buffer[] = [
		buf.subarray(relocDataBodyStart, relocDataPayloadStart),
		writeUleb(targetSecIdx),
		writeUleb(relCnt),
	];

	const keptSyscalls: { nr: number; symbol: string }[] = [];
	const prunedSyscalls: { nr: number; symbol: string }[] = [];
	let totalSlots = 0;

	for (let i = 0; i < relCnt; i++) {
		const entryStart = rp;
		const type = buf[rp++]!;
		let offset: number;
		let symIdx: number;
		[offset, rp] = readUleb(buf, rp);
		const symIdxStart = rp;
		[symIdx, rp] = readUleb(buf, rp);
		const symIdxEnd = rp;
		if (RELOC_TYPES_WITH_ADDEND.has(type)) {
			rp = skipLeb(buf, rp);
		}
		const entryEnd = rp;

		if (
			offset >= sctStart &&
			offset < sctEnd &&
			(type === R_WASM_TABLE_INDEX_I64 || type === R_WASM_TABLE_INDEX_I32) &&
			(offset - sctStart) % slotBytes === 0
		) {
			totalSlots++;
			const nr = (offset - sctStart) / slotBytes;
			const symName = syms[symIdx]?.name ?? `sym#${symIdx}`;
			if (keepSyscallNumbers.has(nr)) {
				keptSyscalls.push({ nr, symbol: symName });
				relParts.push(buf.subarray(entryStart, entryEnd));
			} else {
				if (symIdx !== niSym.index) {
					prunedSyscalls.push({ nr, symbol: symName });
				}
				relParts.push(
					buf.subarray(entryStart, symIdxStart),
					writeUleb(niSym.index),
					buf.subarray(symIdxEnd, entryEnd),
				);
			}
		} else {
			relParts.push(buf.subarray(entryStart, entryEnd));
		}
	}

	const newRelocBody = Buffer.concat(relParts);
	const newRelocSec = Buffer.concat([
		Buffer.from([SECTION_CUSTOM]),
		writeUleb(newRelocBody.length),
		newRelocBody,
	]);

	const out = Buffer.concat([
		buf.subarray(0, relocDataSecStart),
		newRelocSec,
		buf.subarray(relocDataSecEnd),
	]);

	return {
		bytes: out,
		totalSlots,
		keptSlots: keptSyscalls.length,
		prunedSlots: prunedSyscalls.length,
		keptSyscalls,
		prunedSyscalls,
	};
}

/**
 * Generate a standalone C source representing the pruned `sys_call_table[]`
 * (replacing every unreachable slot with `__wasm_sys_ni_syscall`), suitable for
 * kernel builds from `vmlinux.a` or build audit artifacts.
 */
export function generatePrunedSyscallTableC(
	keptSyscalls: readonly { nr: number; symbol: string }[],
	totalSlots = 473,
): string {
	const keptMap = new Map<number, string>();
	for (const s of keptSyscalls) keptMap.set(s.nr, s.symbol);

	const uniqueSyms = new Set<string>(["__wasm_sys_ni_syscall"]);
	for (const sym of keptMap.values()) uniqueSyms.add(sym);

	const lines: string[] = [
		"/* Auto-generated by rekernel closed-world syscall pruner. */",
		"struct pt_regs;",
		"",
	];
	for (const sym of [...uniqueSyms].sort()) {
		lines.push(`extern long ${sym}(const struct pt_regs *);`);
	}
	lines.push("");
	lines.push(`void * const sys_call_table[${totalSlots}] = {`);
	lines.push(`\t[0 ... ${totalSlots - 1}] = __wasm_sys_ni_syscall,`);
	for (const nr of [...keptMap.keys()].sort((a, b) => a - b)) {
		const sym = keptMap.get(nr)!;
		if (sym !== "__wasm_sys_ni_syscall") {
			lines.push(`\t[${nr}] = ${sym},`);
		}
	}
	lines.push("};");
	lines.push("");
	return lines.join("\n");
}

/** Convenience helper to inspect bitcode embedded in a file on disk. */
export function extractEmbeddedBitcodeFromFile(filePath: string): Uint8Array[] {
	return extractEmbeddedBitcode(new Uint8Array(readFileSync(filePath)));
}
