// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Seal a Rekernelfile + Linux 7.3 kernel into a single multicall native binary
// (or static C library) via unkernel's wasm2c AOT pipeline.

import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { RootfsOverlay } from "./cpio.ts";
import { loadRekernelfile, type RekernelSpec } from "./dockerfile.ts";

export interface SealOptions {
	contextDir: string;
	file?: string;
	output: string;
	kernelWasm: string;
	baseInitrd: string;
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

/**
 * Generate the BusyBox-style multicall /sbin/rekernel-init dispatcher.
 * - Mounts /proc, /sys, /dev (devtmpfs)
 * - Exports baked ENV variables
 * - If host arguments were passed after `--`, dispatches the first arg as a
 *   subcommand anywhere on PATH (or executable path)
 * - Otherwise executes ENTRYPOINT + CMD
 * - Powers off cleanly when the command finishes
 */
function generateMulticallInit(spec: RekernelSpec): string {
	const envLines = Object.entries(spec.env)
		.map(([k, v]) => `export ${k}=${shSingleQuote(v)}`)
		.join("\n");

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
	].join("\n");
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

	// 1. Assemble overlaid initrd (base + COPY layers + multicall /sbin/rekernel-init)
	const overlay = new RootfsOverlay();
	overlay.loadBase(new Uint8Array(readFileSync(opts.baseInitrd)));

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
	overlay.addFile("sbin/rekernel-init", generateMulticallInit(spec), 0o755);

	const initrdBytes = overlay.toCpio();
	const cmdline = "console=hvc0 quiet rdinit=/sbin/rekernel-init";

	// 2. Attach initrd + cmdline + memory metadata to a temporary sealed .wasm
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-seal-"));
	try {
		const sealedWasm = path.join(tmp, "sealed.wasm");
		const vmlinuxBytes = new Uint8Array(readFileSync(opts.kernelWasm));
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
			elapsedMs: Math.round(performance.now() - t0),
		};
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
}
