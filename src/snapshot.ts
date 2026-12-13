// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Wizer-style post-boot snapshot capture, compact LZ4 sparse memory encoding,
// and whole-module post-boot Wasm DCE (entry rewritten to kw_resume).

import { execFileSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..");
const unkernelKernelTs = path.join(repoRoot, "unkernel/js/core/kernel.ts");

export const SNAPSHOT_READY_MARKER = "\x1b]rekernel:ready\x07";
export const SNAPSHOT_MAGIC = "RKSNAP01";
const SNAPSHOT_VERSION = 1;
const PAGE_SIZE = 4096;
const MAX_SPAN_BYTES = 4 * 1024 * 1024;

export interface WasmGlobalInfo {
	index: number;
	valType: number;
	mutable: boolean;
}

export interface WasmModuleSummary {
	bytes: number;
	imports: number;
	functions: number;
	codeBytes: number;
	exports: string[];
	globals: WasmGlobalInfo[];
	hasStart: boolean;
	dataBytes: number;
}

export interface CapturedSnapshot {
	memory: Uint8Array;
	memoryBytes: number;
	freeBytes: number;
	monotonicNs: bigint;
	fingerprint: string;
	globals: WasmGlobalInfo[];
	captureMs: number;
}

export interface EncodedSnapshot {
	blob: Uint8Array;
	numSpans: number;
	nonZeroPages: number;
	rawBytes: number;
	compressedBytes: number;
}

export interface DceStats {
	origBytes: number;
	dceBytes: number;
	origFuncs: number;
	dceFuncs: number;
	origImports: number;
	dceImports: number;
	origCodeBytes: number;
	dceCodeBytes: number;
	wasmOptPath: string;
	elapsedMs: number;
}

export interface SnapshotDceResult {
	wasm: Uint8Array;
	stats: DceStats;
}

/* ---- LEB128 and Wasm binary helpers ---- */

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

function readLeb(buf: Uint8Array, state: { p: number }): number {
	let v = 0;
	let shift = 1;
	let c = 0;
	do {
		if (state.p >= buf.length) throw new Error("truncated LEB128 in wasm module");
		c = buf[state.p++]!;
		v += (c & 0x7f) * shift;
		shift *= 128;
	} while (c & 0x80);
	return v;
}

function wrapSection(id: number, body: Uint8Array): Uint8Array {
	const sz = uleb(body.length);
	const out = new Uint8Array(1 + sz.length + body.length);
	out[0] = id;
	out.set(sz, 1);
	out.set(body, 1 + sz.length);
	return out;
}

function assertWasmMagic(buf: Uint8Array): void {
	if (
		buf.length < 8 ||
		buf[0] !== 0x00 ||
		buf[1] !== 0x61 ||
		buf[2] !== 0x73 ||
		buf[3] !== 0x6d
	) {
		throw new Error("input is not a valid WebAssembly module");
	}
}

export function inspectWasmModule(buf: Uint8Array): WasmModuleSummary {
	assertWasmMagic(buf);
	const dec = new TextDecoder();
	const st = { p: 8 };
	let imports = 0;
	let functions = 0;
	let codeBytes = 0;
	let dataBytes = 0;
	let hasStart = false;
	const exports: string[] = [];
	const globals: WasmGlobalInfo[] = [];

	while (st.p < buf.length) {
		const id = buf[st.p++]!;
		const sz = readLeb(buf, st);
		const bodyStart = st.p;
		const bodyEnd = bodyStart + sz;

		if (id === 2) {
			imports = readLeb(buf, { p: bodyStart });
		} else if (id === 3) {
			functions = readLeb(buf, { p: bodyStart });
		} else if (id === 6) {
			const q = { p: bodyStart };
			const cnt = readLeb(buf, q);
			for (let i = 0; i < cnt; i++) {
				const valType = buf[q.p++]!;
				const mutable = buf[q.p++]! === 1;
				while (q.p < bodyEnd && buf[q.p] !== 0x0b) q.p++;
				q.p++; // skip 0x0b end opcode
				globals.push({ index: i, valType, mutable });
			}
		} else if (id === 7) {
			const q = { p: bodyStart };
			const cnt = readLeb(buf, q);
			for (let i = 0; i < cnt; i++) {
				const nl = readLeb(buf, q);
				const nm = dec.decode(buf.subarray(q.p, q.p + nl));
				q.p += nl;
				q.p++; // kind
				readLeb(buf, q); // index
				exports.push(nm);
			}
		} else if (id === 8) {
			hasStart = true;
		} else if (id === 10) {
			codeBytes = sz;
		} else if (id === 11) {
			dataBytes = sz;
		}
		st.p = bodyEnd;
	}

	return {
		bytes: buf.length,
		imports,
		functions,
		codeBytes,
		exports,
		globals,
		hasStart,
		dataBytes,
	};
}

/**
 * Rewrite a wasm64 Linux kernel module for post-boot snapshot resume:
 * - Removes `_start`, `__indirect_function_table`, `kw_prof`, `kw_abi_version`
 *   exports while keeping `kw_resume`, `ret_from_fork`, `wasm_host_irqs`,
 *   `linux_banner`, and `_end`.
 * - Strips the start section (`__wasm_init_memory`), eliminating 9+ MiB of
 *   redundant `.bss` zeroing at instantiation.
 * - Strips the pre-boot active data section (section 11) and data count
 *   section (section 12), since the baked post-boot snapshot restores memory.
 * - Strips the `name` debug section.
 */
export function rewriteWasmForSnapshot(src: Uint8Array): Uint8Array {
	assertWasmMagic(src);
	const dec = new TextDecoder();
	const enc = new TextEncoder();
	const keepExports = new Set([
		"kw_resume",
		"ret_from_fork",
		"wasm_host_irqs",
		"linux_banner",
		"_end",
	]);

	const seenExports = new Set<string>();
	const parts: Uint8Array[] = [src.subarray(0, 8)];
	const st = { p: 8 };

	while (st.p < src.length) {
		const secStart = st.p;
		const id = src[st.p++]!;
		const sz = readLeb(src, st);
		const bodyStart = st.p;
		const bodyEnd = bodyStart + sz;

		if (id === 8 || id === 11 || id === 12) {
			// Drop start section (__wasm_init_memory), active data segments, and datacount.
		} else if (id === 7) {
			const q = { p: bodyStart };
			const cnt = readLeb(src, q);
			const kept: Uint8Array[] = [];
			for (let i = 0; i < cnt; i++) {
				const nl = readLeb(src, q);
				const nm = dec.decode(src.subarray(q.p, q.p + nl));
				q.p += nl;
				const kind = src[q.p++]!;
				const idx = readLeb(src, q);
				if (keepExports.has(nm)) {
					seenExports.add(nm);
					const nmBytes = enc.encode(nm);
					const nmLen = uleb(nmBytes.length);
					const idxBytes = uleb(idx);
					const entry = new Uint8Array(nmLen.length + nmBytes.length + 1 + idxBytes.length);
					let o = 0;
					entry.set(nmLen, o); o += nmLen.length;
					entry.set(nmBytes, o); o += nmBytes.length;
					entry[o++] = kind;
					entry.set(idxBytes, o);
					kept.push(entry);
				}
			}
			const cntBytes = uleb(kept.length);
			let total = cntBytes.length;
			for (const k of kept) total += k.length;
			const body = new Uint8Array(total);
			let o = 0;
			body.set(cntBytes, o); o += cntBytes.length;
			for (const k of kept) {
				body.set(k, o);
				o += k.length;
			}
			parts.push(wrapSection(7, body));
		} else if (id === 0) {
			const q = { p: bodyStart };
			const nl = readLeb(src, q);
			const nm = dec.decode(src.subarray(q.p, q.p + nl));
			if (nm !== "name") {
				parts.push(src.subarray(secStart, bodyEnd));
			}
		} else {
			parts.push(src.subarray(secStart, bodyEnd));
		}

		st.p = bodyEnd;
	}

	for (const req of ["kw_resume", "ret_from_fork", "wasm_host_irqs"]) {
		if (!seenExports.has(req)) {
			throw new Error(`kernel wasm is missing required snapshot export "${req}" (build kernel with CONFIG_KW_PARK=y)`);
		}
	}

	let totalLen = 0;
	for (const part of parts) totalLen += part.length;
	const out = new Uint8Array(totalLen);
	let off = 0;
	for (const part of parts) {
		out.set(part, off);
		off += part.length;
	}
	return out;
}

/* ---- Binaryen wasm-opt discovery & post-boot DCE ---- */

function wasmOptVersion(bin: string): number {
	try {
		const out = execFileSync(bin, ["--version"], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "ignore"],
		});
		const m = /version\s+(\d+)/i.exec(out);
		return m ? Number.parseInt(m[1]!, 10) : 0;
	} catch {
		return 0;
	}
}

export function findWasmOpt(override?: string): string {
	if (override) {
		if (!existsSync(override)) throw new Error(`wasm-opt not found at ${override}`);
		return override;
	}
	if (process.env.REKERNEL_WASM_OPT) {
		if (!existsSync(process.env.REKERNEL_WASM_OPT)) {
			throw new Error(`REKERNEL_WASM_OPT not found at ${process.env.REKERNEL_WASM_OPT}`);
		}
		return process.env.REKERNEL_WASM_OPT;
	}

	const candidates: string[] = [];
	const pushIfExists = (p: string) => {
		if (p && existsSync(p) && !candidates.includes(p)) candidates.push(p);
	};

	pushIfExists("/opt/homebrew/bin/wasm-opt");
	if (existsSync("/opt/homebrew/Cellar/binaryen")) {
		try {
			const dirs = readdirSync("/opt/homebrew/Cellar/binaryen").sort().reverse();
			for (const d of dirs) {
				pushIfExists(path.join("/opt/homebrew/Cellar/binaryen", d, "bin/wasm-opt"));
			}
		} catch {
			// ignore
		}
	}
	pushIfExists("/usr/local/bin/wasm-opt");
	pushIfExists("/usr/bin/wasm-opt");
	try {
		const whichPath = execFileSync("which", ["wasm-opt"], {
			encoding: "utf8",
			stdio: ["ignore", "pipe", "ignore"],
		}).trim();
		pushIfExists(whichPath);
	} catch {
		// ignore
	}

	let best: { path: string; ver: number } | undefined;
	for (const cand of candidates) {
		const ver = wasmOptVersion(cand);
		if (!best || ver > best.ver) best = { path: cand, ver };
	}

	if (!best) {
		throw new Error("Binaryen wasm-opt not found (install binaryen >= 120 or pass --wasm-opt PATH)");
	}
	if (best.ver > 0 && best.ver < 119) {
		throw new Error(
			`wasm-opt at ${best.path} is version ${best.ver}, which predates wasm64 table support; ` +
			"install Binaryen >= 120 (e.g. `brew install binaryen`) or pass --wasm-opt PATH",
		);
	}
	return best.path;
}

export function optimizeSnapshotWasm(
	vmlinuxBytes: Uint8Array,
	tmpDir: string,
	wasmOptOverride?: string,
): SnapshotDceResult {
	const t0 = performance.now();
	const origInfo = inspectWasmModule(vmlinuxBytes);
	const rewritten = rewriteWasmForSnapshot(vmlinuxBytes);
	const wasmOptBin = findWasmOpt(wasmOptOverride);

	const prePath = path.join(tmpDir, "pre-dce.wasm");
	const postPath = path.join(tmpDir, "post-dce.wasm");
	writeFileSync(prePath, rewritten);

	const args = [
		"-O3",
		"--converge",
		"--remove-unused-module-elements",
		"--dae",
		"--vacuum",
		"--enable-memory64",
		"--enable-bulk-memory",
		"--enable-bulk-memory-opt",
		"--enable-multivalue",
		"--enable-mutable-globals",
		"--enable-nontrapping-float-to-int",
		"--enable-reference-types",
		"--enable-sign-ext",
		prePath,
		"-o",
		postPath,
	];
	execFileSync(wasmOptBin, args, { stdio: ["ignore", "pipe", "inherit"] });

	const dceWasm = new Uint8Array(readFileSync(postPath));
	const dceInfo = inspectWasmModule(dceWasm);

	return {
		wasm: dceWasm,
		stats: {
			origBytes: origInfo.bytes,
			dceBytes: dceInfo.bytes,
			origFuncs: origInfo.functions,
			dceFuncs: dceInfo.functions,
			origImports: origInfo.imports,
			dceImports: dceInfo.imports,
			origCodeBytes: origInfo.codeBytes,
			dceCodeBytes: dceInfo.codeBytes,
			wasmOptPath: wasmOptBin,
			elapsedMs: Math.round(performance.now() - t0),
		},
	};
}

/* ---- LZ4 raw block codec (zero external dependencies) ---- */

/**
 * Compress a raw byte slice into a standard LZ4 block.
 * Returns null if the output would not be strictly smaller than the input.
 */
export function lz4CompressBlock(src: Uint8Array): Uint8Array | null {
	const len = src.length;
	if (len < 16) return null;

	const hashLog = 16;
	const hashTable = new Int32Array(1 << hashLog).fill(-1);
	const maxOut = len - 1; // strictly smaller or store raw
	const out = new Uint8Array(len + 64);

	let op = 0;
	let ip = 0;
	let anchor = 0;
	const mfLimit = len - 12;
	const matchLimit = len - 5;

	const writeExtLen = (n: number): void => {
		while (n >= 255) {
			out[op++] = 255;
			n -= 255;
		}
		out[op++] = n;
	};

	while (ip < mfLimit) {
		let ref: number;
		const seq =
			(src[ip]! |
				(src[ip + 1]! << 8) |
				(src[ip + 2]! << 16) |
				(src[ip + 3]! << 24)) |
			0;
		const h = (Math.imul(seq, 2654435761) >>> (32 - hashLog)) & ((1 << hashLog) - 1);
		if (seq === 0 && ip > 0 && src[ip - 1] === 0) {
			/* Prefer off=1 RLE encoding for zero runs so the C decoder skips
			 * writing zeros onto fresh MAP_ANON pages (zero faults, zero writes). */
			ref = ip - 1;
			hashTable[h] = ip;
		} else {
			ref = hashTable[h]!;
			hashTable[h] = ip;
		}

		if (
			ref >= 0 &&
			ip - ref <= 65535 &&
			src[ref] === src[ip] &&
			src[ref + 1] === src[ip + 1] &&
			src[ref + 2] === src[ip + 2] &&
			src[ref + 3] === src[ip + 3]
		) {
			let ml = 4;
			while (ip + ml < matchLimit && src[ref + ml] === src[ip + ml]) ml++;
			/* Skip tiny non-zero matches (< 12 bytes): cuts decoder token count by ~3x
			 * so wild-copy LZ4 restores ~9.4 MiB in ~1.1 ms while keeping ~3x ratio. */
			const isZeroRle = ref === ip - 1 && seq === 0;
			if (!isZeroRle && ml < 12) {
				ip++;
				continue;
			}
			const litLen = ip - anchor;
			const mlCode = ml - 4;

			// Worst-case growth check before emitting
			if (op + 1 + Math.floor(litLen / 255) + 1 + litLen + 2 + Math.floor(mlCode / 255) + 1 >= maxOut) {
				return null;
			}

			const tokPos = op++;
			out[tokPos] = ((litLen < 15 ? litLen : 15) << 4) | (mlCode < 15 ? mlCode : 15);
			if (litLen >= 15) writeExtLen(litLen - 15);
			if (litLen > 0) {
				out.set(src.subarray(anchor, ip), op);
				op += litLen;
			}
			const off = ip - ref;
			out[op++] = off & 0xff;
			out[op++] = (off >>> 8) & 0xff;
			if (mlCode >= 15) writeExtLen(mlCode - 15);

			ip += ml;
			anchor = ip;
		} else {
			ip++;
		}
	}

	const lastLit = len - anchor;
	if (op + 1 + Math.floor(lastLit / 255) + 1 + lastLit >= maxOut) {
		return null;
	}
	const tokPos = op++;
	out[tokPos] = (lastLit < 15 ? lastLit : 15) << 4;
	if (lastLit >= 15) writeExtLen(lastLit - 15);
	if (lastLit > 0) {
		out.set(src.subarray(anchor, len), op);
		op += lastLit;
	}

	return op < len ? out.slice(0, op) : null;
}

/**
 * Decompress a standard LZ4 raw block into `dst`. Returns bytes written.
 */
export function lz4DecompressBlock(src: Uint8Array, dst: Uint8Array): number {
	let ip = 0;
	let op = 0;
	const srcLen = src.length;
	const dstLen = dst.length;

	while (ip < srcLen) {
		const token = src[ip++]!;
		let litLen = token >>> 4;
		if (litLen === 15) {
			let b: number;
			do {
				if (ip >= srcLen) throw new Error("lz4: truncated literal length");
				b = src[ip++]!;
				litLen += b;
			} while (b === 255);
		}
		if (ip + litLen > srcLen || op + litLen > dstLen) {
			throw new Error("lz4: literal out of bounds");
		}
		dst.set(src.subarray(ip, ip + litLen), op);
		ip += litLen;
		op += litLen;
		if (ip >= srcLen) break;

		if (ip + 2 > srcLen) throw new Error("lz4: truncated match offset");
		const off = src[ip]! | (src[ip + 1]! << 8);
		ip += 2;
		if (off === 0 || off > op) throw new Error("lz4: invalid match offset");

		let matchLen = (token & 0x0f) + 4;
		if ((token & 0x0f) === 15) {
			let b: number;
			do {
				if (ip >= srcLen) throw new Error("lz4: truncated match length");
				b = src[ip++]!;
				matchLen += b;
			} while (b === 255);
		}
		if (op + matchLen > dstLen) throw new Error("lz4: match out of bounds");
		let matchPos = op - off;
		for (let i = 0; i < matchLen; i++) {
			dst[op++] = dst[matchPos++]!;
		}
	}
	return op;
}

/* ---- Compact sparse/LZ4 snapshot blob (RKSNAP01) ---- */

function isPageNonZero(u32: Uint32Array, pageByteOffset: number): boolean {
	const base = pageByteOffset >>> 2;
	const end = base + (PAGE_SIZE >>> 2);
	for (let i = base; i < end; i += 8) {
		if (
			(u32[i]! |
				u32[i + 1]! |
				u32[i + 2]! |
				u32[i + 3]! |
				u32[i + 4]! |
				u32[i + 5]! |
				u32[i + 6]! |
				u32[i + 7]!) !== 0
		) {
			return true;
		}
	}
	return false;
}

/**
 * Encode post-boot linear memory into the compact sparse LZ4 `RKSNAP01` format:
 *   Header (32 bytes, little-endian):
 *     [0..8)   magic "RKSNAP01"
 *     [8..12)  u32 version = 1
 *     [12..16) u32 numSpans
 *     [16..24) u64 memBytes
 *     [24..32) u64 monoNs
 *   Span table (numSpans * 16 bytes):
 *     u64 offset   (page-aligned offset in linear memory)
 *     u32 rawLen   (uncompressed byte length)
 *     u32 compLen  (0 => stored raw; > 0 => LZ4 block compressed length)
 *   Payloads (concatenated in span order)
 */
export function encodeSnapshotBlob(memory: Uint8Array, monotonicNs: bigint): EncodedSnapshot {
	if (memory.byteLength % PAGE_SIZE !== 0 || memory.byteOffset % 4 !== 0) {
		throw new Error("snapshot memory must be 4 KiB page-aligned");
	}

	const u32 = new Uint32Array(memory.buffer, memory.byteOffset, memory.byteLength >>> 2);
	const spans: { offset: number; rawLen: number; compLen: number; payload: Uint8Array }[] = [];
	let nonZeroPages = 0;
	let rawBytes = 0;
	let payloadBytes = 0;

	let runStart = -1;
	const flushRun = (runEnd: number): void => {
		if (runStart < 0) return;
		for (let off = runStart; off < runEnd; off += MAX_SPAN_BYTES) {
			const rawLen = Math.min(MAX_SPAN_BYTES, runEnd - off);
			const slice = memory.subarray(off, off + rawLen);
			const compressed = lz4CompressBlock(slice);
			/* Only keep LZ4 when it saves >= 20%; otherwise raw memcpy restores
			 * incompressible ELF/rodata spans ~10x faster with minimal size delta. */
			if (compressed && compressed.length * 5 < rawLen * 4) {
				spans.push({ offset: off, rawLen, compLen: compressed.length, payload: compressed });
				payloadBytes += compressed.length;
			} else {
				spans.push({ offset: off, rawLen, compLen: 0, payload: slice });
				payloadBytes += rawLen;
			}
			rawBytes += rawLen;
		}
		runStart = -1;
	};

	for (let off = 0; off < memory.byteLength; off += PAGE_SIZE) {
		if (isPageNonZero(u32, off)) {
			nonZeroPages++;
			if (runStart < 0) runStart = off;
		} else {
			flushRun(off);
		}
	}
	flushRun(memory.byteLength);

	const headerSize = 32;
	const tableSize = spans.length * 16;
	const blob = new Uint8Array(headerSize + tableSize + payloadBytes);
	const dv = new DataView(blob.buffer, blob.byteOffset, blob.byteLength);

	blob.set(new TextEncoder().encode(SNAPSHOT_MAGIC), 0);
	dv.setUint32(8, SNAPSHOT_VERSION, true);
	dv.setUint32(12, spans.length, true);
	dv.setBigUint64(16, BigInt(memory.byteLength), true);
	dv.setBigUint64(24, monotonicNs, true);

	let tblPos = headerSize;
	let dataPos = headerSize + tableSize;
	for (const s of spans) {
		dv.setBigUint64(tblPos, BigInt(s.offset), true);
		dv.setUint32(tblPos + 8, s.rawLen, true);
		dv.setUint32(tblPos + 12, s.compLen, true);
		tblPos += 16;
		blob.set(s.payload, dataPos);
		dataPos += s.payload.length;
	}

	return {
		blob,
		numSpans: spans.length,
		nonZeroPages,
		rawBytes,
		compressedBytes: blob.length,
	};
}

export function decodeSnapshotBlob(blob: Uint8Array): {
	memory: Uint8Array;
	monotonicNs: bigint;
	numSpans: number;
} {
	if (blob.length < 32) throw new Error("snapshot blob truncated");
	const magic = new TextDecoder().decode(blob.subarray(0, 8));
	if (magic !== SNAPSHOT_MAGIC) throw new Error(`invalid snapshot magic: ${magic}`);
	const dv = new DataView(blob.buffer, blob.byteOffset, blob.byteLength);
	const version = dv.getUint32(8, true);
	if (version !== SNAPSHOT_VERSION) throw new Error(`unsupported snapshot version: ${version}`);
	const numSpans = dv.getUint32(12, true);
	const memBytes = Number(dv.getBigUint64(16, true));
	const monotonicNs = dv.getBigUint64(24, true);

	const memory = new Uint8Array(memBytes);
	let tblPos = 32;
	let dataPos = 32 + numSpans * 16;
	if (dataPos > blob.length) throw new Error("snapshot span table truncated");

	for (let i = 0; i < numSpans; i++) {
		const offset = Number(dv.getBigUint64(tblPos, true));
		const rawLen = dv.getUint32(tblPos + 8, true);
		const compLen = dv.getUint32(tblPos + 12, true);
		tblPos += 16;

		if (offset + rawLen > memBytes) throw new Error("snapshot span exceeds memory bounds");
		if (compLen === 0) {
			if (dataPos + rawLen > blob.length) throw new Error("snapshot raw payload truncated");
			memory.set(blob.subarray(dataPos, dataPos + rawLen), offset);
			dataPos += rawLen;
		} else {
			if (dataPos + compLen > blob.length) throw new Error("snapshot compressed payload truncated");
			const written = lz4DecompressBlock(
				blob.subarray(dataPos, dataPos + compLen),
				memory.subarray(offset, offset + rawLen),
			);
			if (written !== rawLen) {
				throw new Error(`snapshot span ${i} decompressed ${written} bytes, expected ${rawLen}`);
			}
			dataPos += compLen;
		}
	}

	return { memory, monotonicNs, numSpans };
}

/* ---- Post-boot snapshot capture via unkernel JSPI runtime ---- */

export interface CaptureOptions {
	kernelWasmBytes: Uint8Array;
	initrdBytes: Uint8Array;
	memoryMiB: number;
	cmdline?: string;
	timeoutMs?: number;
}

export async function capturePostBootSnapshot(opts: CaptureOptions): Promise<CapturedSnapshot> {
	const t0 = performance.now();
	const summary = inspectWasmModule(opts.kernelWasmBytes);
	const { Kernel } = (await import(pathToFileURL(unkernelKernelTs).href)) as {
		Kernel: new (cfg: Record<string, unknown>) => {
			boot: () => Promise<{ reason: string; code?: number }>;
			snapshot: (o: { stop: boolean; dropCaches: boolean }) => Promise<{
				memory: Uint8Array;
				freeBytes?: number;
				monotonicMs: number;
				fingerprint: string;
			}>;
			stop: (o?: { reason?: string }) => void;
		};
	};

	const mod = await WebAssembly.compile(opts.kernelWasmBytes as BufferSource);
	const timeoutMs = opts.timeoutMs ?? 30_000;
	const dec = new TextDecoder();

	return await new Promise<CapturedSnapshot>((resolve, reject) => {
		let consoleBuf = "";
		let snapTriggered = false;
		let settled = false;

		const finish = (err: Error | null, res?: CapturedSnapshot) => {
			if (settled) return;
			settled = true;
			clearTimeout(timer);
			if (err) reject(err);
			else resolve(res!);
		};

		const k = new Kernel({
			module: mod,
			memoryMiB: opts.memoryMiB,
			cmdline: opts.cmdline ?? "console=hvc0 quiet rdinit=/sbin/rekernel-init",
			initrd: opts.initrdBytes,
			jit: false,
			log: () => {},
			write: (chunk: Uint8Array) => {
				consoleBuf += dec.decode(chunk, { stream: true });
				if (!snapTriggered && consoleBuf.includes(SNAPSHOT_READY_MARKER)) {
					snapTriggered = true;
					// Allow PID 1 to enter blocking read(0) on /dev/hvc0 before parking.
					setTimeout(() => {
						k.snapshot({ stop: true, dropCaches: true })
							.then((snap) => {
								finish(null, {
									memory: snap.memory,
									memoryBytes: snap.memory.byteLength,
									freeBytes: snap.freeBytes ?? 0,
									monotonicNs: BigInt(Math.round(snap.monotonicMs * 1e6)),
									fingerprint: snap.fingerprint,
									globals: summary.globals,
									captureMs: Math.round(performance.now() - t0),
								});
							})
							.catch((e: unknown) => {
								finish(e instanceof Error ? e : new Error(String(e)));
							});
					}, 5);
				}
			},
		});

		const timer = setTimeout(() => {
			try {
				k.stop({ reason: "snapshot capture timed out" });
			} catch {
				// ignore
			}
			finish(
				new Error(
					`post-boot snapshot timed out after ${timeoutMs} ms waiting for ready marker` +
					(consoleBuf ? `\nConsole output:\n${consoleBuf.slice(-1024)}` : ""),
				),
			);
		}, timeoutMs);

		k.boot()
			.then((res) => {
				if (!settled && !snapTriggered) {
					finish(
						new Error(
							`kernel exited before snapshot ready point (${res.reason})` +
							(consoleBuf ? `\nConsole output:\n${consoleBuf.slice(-1024)}` : ""),
						),
					);
				}
			})
			.catch((e: unknown) => {
				if (!settled) finish(e instanceof Error ? e : new Error(String(e)));
			});
	});
}
