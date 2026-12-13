// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { sealRekernel } from "../src/seal.ts";
import {
	decodeSnapshotBlob,
	encodeSnapshotBlob,
	inspectWasmModule,
	lz4CompressBlock,
	lz4DecompressBlock,
	rewriteWasmForSnapshot,
	SNAPSHOT_MAGIC,
} from "../src/snapshot.ts";

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..");

function uleb(n: number): number[] {
	const out: number[] = [];
	do {
		let b = n & 0x7f;
		n = Math.floor(n / 128);
		if (n) b |= 0x80;
		out.push(b);
	} while (n);
	return out;
}

function section(id: number, body: number[]): number[] {
	return [id, ...uleb(body.length), ...body];
}

function str(s: string): number[] {
	const b = Array.from(new TextEncoder().encode(s));
	return [...uleb(b.length), ...b];
}

/** Build a tiny valid Wasm module mimicking vmlinux's exports, start, data, and name sections. */
function makeSyntheticKernelWasm(includeKwResume = true): Uint8Array {
	// Type 0: () -> ()
	const typeSec = section(1, [1, 0x60, 0, 0]);
	// 3 functions: func 0 (_start), func 1 (kw_resume), func 2 (ret_from_fork), func 3 (init)
	const funcSec = section(3, [4, 0, 0, 0, 0]);
	// Table 0: funcref min 2
	const tableSec = section(4, [1, 0x70, 0x00, 2]);
	// Memory 0: min 1 page
	const memSec = section(5, [1, 0x00, 1]);
	// Global 0 (mut i32), Global 1 (const i32 wasm_host_irqs)
	const globalSec = section(6, [
		2,
		0x7f, 0x01, 0x41, 0x00, 0x0b,
		0x7f, 0x00, 0x41, 0x40, 0x0b,
	]);
	const expEntries: number[][] = [
		[...str("_start"), 0x00, 0],
		[...str("ret_from_fork"), 0x00, 2],
		[...str("wasm_host_irqs"), 0x03, 1],
		[...str("__indirect_function_table"), 0x01, 0],
	];
	if (includeKwResume) {
		expEntries.push([...str("kw_resume"), 0x00, 1]);
	}
	const exportSec = section(7, [expEntries.length, ...expEntries.flat()]);
	// Start section pointing to func 3
	const startSec = section(8, [3]);
	// Code section: 4 empty functions (body: 0 locals, end)
	const emptyBody = [2, 0, 0x0b];
	const codeSec = section(10, [4, ...emptyBody, ...emptyBody, ...emptyBody, ...emptyBody]);
	// Data section: 1 active segment at offset 0 with "boot"
	const dataSec = section(11, [1, 0, 0x41, 0x00, 0x0b, 4, 0x62, 0x6f, 0x6f, 0x74]);
	// Custom "name" section
	const nameSec = section(0, [...str("name"), 1, 1, 0]);

	return Uint8Array.from([
		0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
		...typeSec,
		...funcSec,
		...tableSec,
		...memSec,
		...globalSec,
		...exportSec,
		...startSec,
		...codeSec,
		...dataSec,
		...nameSec,
	]);
}

test("lz4CompressBlock and lz4DecompressBlock round-trip sparse, structured, and random inputs", () => {
	// 1. Sparse buffer with long zero runs (exercises off=1 RLE zero path)
	const sparse = new Uint8Array(65536);
	for (let i = 0; i < sparse.length; i += 4096) {
		sparse.set([0xde, 0xad, 0xbe, 0xef, i & 0xff, (i >> 8) & 0xff], i);
	}
	const sparseComp = lz4CompressBlock(sparse);
	assert.ok(sparseComp !== null && sparseComp.length < sparse.length / 10);
	const sparseOut = new Uint8Array(sparse.length);
	assert.equal(lz4DecompressBlock(sparseComp, sparseOut), sparse.length);
	assert.deepEqual(sparseOut, sparse);

	// 2. Structured repeating records (mimics kernel struct page arrays)
	const structured = new Uint8Array(32768);
	for (let i = 0; i < structured.length; i += 64) {
		structured[i] = 0x01;
		structured[i + 8] = (i >> 6) & 0xff;
		structured[i + 16] = 0xff;
		structured[i + 17] = 0x7f;
	}
	const structComp = lz4CompressBlock(structured);
	assert.ok(structComp !== null && structComp.length < structured.length / 4);
	const structOut = new Uint8Array(structured.length);
	assert.equal(lz4DecompressBlock(structComp, structOut), structured.length);
	assert.deepEqual(structOut, structured);

	// 3. Incompressible pseudo-random data returns null (no expansion)
	const rng = new Uint8Array(4096);
	let x = 0x12345678;
	for (let i = 0; i < rng.length; i++) {
		x ^= x << 13;
		x ^= x >>> 17;
		x ^= x << 5;
		rng[i] = x & 0xff;
	}
	assert.equal(lz4CompressBlock(rng), null);
});

test("encodeSnapshotBlob and decodeSnapshotBlob round-trip multi-span memory and monotonicNs", () => {
	const mem = new Uint8Array(256 * 1024); // 64 pages of 4 KiB
	// Span 1: compressible pages 1..4
	for (let p = 1; p <= 4; p++) {
		mem.fill(0xab, p * 4096, p * 4096 + 512);
	}
	// Span 2: incompressible page 20
	let s = 0x9e3779b9;
	for (let i = 0; i < 4096; i++) {
		s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
		mem[20 * 4096 + i] = s >>> 24;
	}
	// Span 3: single byte on last page
	mem[63 * 4096 + 4095] = 0x77;

	const monoNs = 136_420_789n;
	const encoded = encodeSnapshotBlob(mem, monoNs);
	assert.equal(encoded.numSpans, 3);
	assert.equal(encoded.nonZeroPages, 6);
	assert.equal(encoded.rawBytes, 6 * 4096);
	assert.equal(new TextDecoder().decode(encoded.blob.subarray(0, 8)), SNAPSHOT_MAGIC);
	assert.ok(encoded.compressedBytes < encoded.rawBytes);

	const decoded = decodeSnapshotBlob(encoded.blob);
	assert.equal(decoded.monotonicNs, monoNs);
	assert.equal(decoded.numSpans, 3);
	assert.deepEqual(decoded.memory, mem);

	// Corrupt magic fails cleanly
	const bad = encoded.blob.slice();
	bad[0] = 0x58;
	assert.throws(() => decodeSnapshotBlob(bad), /invalid snapshot magic/);
});

test("rewriteWasmForSnapshot strips _start, start section, data segments, and name section", () => {
	const orig = makeSyntheticKernelWasm(true);
	assert.equal(WebAssembly.validate(orig as BufferSource), true);
	const before = inspectWasmModule(orig);
	assert.equal(before.hasStart, true);
	assert.ok(before.dataBytes > 0);
	assert.ok(before.exports.includes("_start"));
	assert.ok(before.exports.includes("kw_resume"));
	assert.equal(before.globals.length, 2);
	assert.equal(before.globals[0]?.mutable, true);
	assert.equal(before.globals[1]?.mutable, false);

	const rewritten = rewriteWasmForSnapshot(orig);
	assert.equal(WebAssembly.validate(rewritten as BufferSource), true);
	const after = inspectWasmModule(rewritten);
	assert.equal(after.hasStart, false);
	assert.equal(after.dataBytes, 0);
	assert.deepEqual(after.exports.sort(), ["kw_resume", "ret_from_fork", "wasm_host_irqs"]);

	const missingResume = makeSyntheticKernelWasm(false);
	assert.throws(() => rewriteWasmForSnapshot(missingResume), /CONFIG_KW_PARK/);
});

// End-to-end integration test on macOS/Linux when prebuilt unkernel artifacts are available
const DEFAULT_KERNEL =
	process.env.REKERNEL_KERNEL ??
	"/Users/ramon/.t3/worktrees/unkernel/t3-8a88d87e-b28830f1a697ee77/vendor/build/kernel-fs-hardened/vmlinux";
const DEFAULT_INITRD =
	process.env.REKERNEL_INITRD ??
	"/Users/ramon/.t3/worktrees/unkernel/t3-8a88d87e-b28830f1a697ee77/vendor/build/initramfs/base-test.cpio";
const DEFAULT_WASM2C =
	process.env.REKERNEL_WASM2C ??
	"/Users/ramon/.t3/worktrees/unkernel/t3-8a88d87e-b28830f1a697ee77/vendor/build/wabt/wasm2c";

const hasArtifacts =
	existsSync(DEFAULT_KERNEL) && existsSync(DEFAULT_INITRD) && existsSync(DEFAULT_WASM2C);

test(
	"end-to-end --snapshot seals hello-collection with DCE, subcommand/symlink/sandbox dispatch, and deterministic runs",
	{ skip: !hasArtifacts, timeout: 120_000 },
	async () => {
		const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-snap-test-"));
		try {
			const outBin = path.join(tmp, "hello-snap");
			const res = await sealRekernel({
				contextDir: path.join(repoRoot, "examples/hello-collection"),
				output: outBin,
				kernelWasm: DEFAULT_KERNEL,
				baseInitrd: DEFAULT_INITRD,
				wasm2c: DEFAULT_WASM2C,
				cacheDir: path.join(tmp, "cache"),
				snapshot: true,
				strip: true,
			});

			assert.equal(res.snapshotUsed, true);
			assert.ok(res.snapshotStats);
			// Verify significant kernel code elimination via post-boot DCE
			assert.ok(
				res.snapshotStats.dceFuncs < res.snapshotStats.origFuncs * 0.6,
				`expected >=40% function reduction, got ${res.snapshotStats.origFuncs} -> ${res.snapshotStats.dceFuncs}`,
			);
			assert.ok(res.snapshotStats.dceWasmBytes < res.snapshotStats.origWasmBytes * 0.7);
			assert.ok(res.snapshotStats.snapshotBlobBytes < res.snapshotStats.rawMemoryBytes * 0.5);

			const stripPoweroff = (s: string) =>
				s
					.replace(/\r/g, "")
					.split("\n")
					.filter((line) => !line.includes("reboot: Power down") && line.length > 0)
					.join("\n");

			// 1. Deterministic repeated execution (10 runs)
			const expectedDefault = "hello rekernel from hello-collection (Linux 7.3.8+ aarch64)";
			for (let i = 0; i < 10; i++) {
				const out = execFileSync(outBin, [], { encoding: "utf8" });
				assert.equal(stripPoweroff(out), expectedDefault, `run ${i} output diverged`);
			}

			// 2. Subcommand dispatch
			const aliceOut = execFileSync(outBin, ["greet", "alice"], { encoding: "utf8" });
			assert.equal(
				stripPoweroff(aliceOut),
				"hello alice from hello-collection (Linux 7.3.8+ aarch64)",
			);

			const fsinfoOut = execFileSync(outBin, ["fsinfo"], { encoding: "utf8" });
			assert.ok(fsinfoOut.includes("tmpfs"));
			assert.ok(fsinfoOut.includes("ext4"));
			assert.ok(fsinfoOut.includes("xfs"));
			assert.ok(fsinfoOut.includes("REKERNEL_FROM=unkernel/fs-hardened"));

			// 3. Runtime --env override (both with default ENTRYPOINT and with subcommand)
			const envDefaultOut = execFileSync(outBin, ["--env", "COLLECTION=override"], {
				encoding: "utf8",
			});
			assert.equal(
				stripPoweroff(envDefaultOut),
				"hello rekernel from override (Linux 7.3.8+ aarch64)",
			);

			const envSubOut = execFileSync(
				outBin,
				["--env", "COLLECTION=override2", "greet", "bob"],
				{ encoding: "utf8" },
			);
			assert.equal(
				stripPoweroff(envSubOut),
				"hello bob from override2 (Linux 7.3.8+ aarch64)",
			);

			// 4. BusyBox-style symlink dispatch
			const symPath = path.join(tmp, "greet");
			symlinkSync(outBin, symPath);
			const symOut = execFileSync(symPath, ["from-symlink"], { encoding: "utf8" });
			assert.equal(
				stripPoweroff(symOut),
				"hello from-symlink from hello-collection (Linux 7.3.8+ aarch64)",
			);

			// 5. OS-level default-deny sandbox (--sandbox: macOS Seatbelt / Linux seccomp)
			const sandboxOut = execFileSync(outBin, ["--sandbox", "greet", "sandboxed"], {
				encoding: "utf8",
			});
			assert.equal(
				stripPoweroff(sandboxOut),
				"hello sandboxed from hello-collection (Linux 7.3.8+ aarch64)",
			);

			// 6. Fresh RNG reseed across restores (add_vmfork_randomness)
			const rngCmd = ["sh", "-c", "dd if=/dev/urandom bs=16 count=1 2>/dev/null | od -tx1 -An"];
			const rng1 = stripPoweroff(execFileSync(outBin, rngCmd, { encoding: "utf8" }));
			const rng2 = stripPoweroff(execFileSync(outBin, rngCmd, { encoding: "utf8" }));
			assert.ok(rng1.length > 0 && rng2.length > 0);
			assert.notEqual(rng1, rng2, "restored snapshots must reseed kernel RNG independently");
		} finally {
			rmSync(tmp, { recursive: true, force: true });
		}
	},
);
