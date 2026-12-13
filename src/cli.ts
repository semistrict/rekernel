#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors

import { existsSync } from "node:fs";
import path from "node:path";
import { loadRekernelfile } from "./dockerfile.ts";
import { sealRekernel } from "./seal.ts";

const USAGE = `Usage:
  rekernel build [context-dir] -o <out> --kernel <vmlinux> --initrd <base.cpio> [options]
  rekernel inspect [context-dir|Rekernelfile]

Options:
  -f, --file PATH       Path to Rekernelfile/Dockerfile
  -o, --output PATH     Output executable (or .a archive with --lib)
  --kernel PATH         Wasm64 Linux kernel (vmlinux)
  --initrd PATH         Base initrd cpio archive
  --mode sandbox|fast   Execution profile (default: sandbox)
  --cache-dir PATH      Layer cache directory (default: <context>/.rekernel/cache)
  --no-cache            Bypass layer cache and re-execute all COPY/RUN layers
  --snapshot            Capture post-boot snapshot, bake into binary, and run kernel DCE
  --warmup CMD          Optional shell warmup command to run before taking the snapshot
  --strip               Strip symbols from the output executable
  --lib                 Emit static C library (.a + unkernel_w2c.h)
  --pgo                 Run PROFILE step to build PGO-optimized binary
  --lto                 Enable ThinLTO across wasm2c shards
  --opt O0|O1|O2|O3     C compiler optimization level (default: O3)
  --shards N            Number of wasm2c C shards
  --wasm2c PATH         Path to wasm2c binary
  --wasm-opt PATH       Path to Binaryen wasm-opt binary (for --snapshot DCE)
  --cc PATH             Host C compiler`;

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

	if (sub !== "build" && sub !== "seal") {
		throw new Error(`unknown command: ${sub}`);
	}

	let contextDir = ".";
	let file: string | undefined;
	let output = "";
	let kernelWasm = process.env.REKERNEL_KERNEL ?? "";
	let baseInitrd = process.env.REKERNEL_INITRD ?? "";
	let cacheDir = process.env.REKERNEL_CACHE_DIR;
	let noCache = false;
	let mode: "sandbox" | "fast" = "sandbox";
	let lib = false;
	let pgo = false;
	let lto = false;
	let snapshot = false;
	let warmup: string | undefined;
	let strip = false;
	let opt: "O0" | "O1" | "O2" | "O3" | undefined;
	let shards: number | undefined;
	let wasm2c = process.env.REKERNEL_WASM2C;
	let wasmOpt = process.env.REKERNEL_WASM_OPT;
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
		else if (a === "--initrd") baseInitrd = next();
		else if (a === "--cache-dir") cacheDir = next();
		else if (a === "--no-cache") noCache = true;
		else if (a === "--mode") mode = next() as "sandbox" | "fast";
		else if (a === "--snapshot") snapshot = true;
		else if (a === "--warmup") warmup = next();
		else if (a === "--strip") strip = true;
		else if (a === "--lib") lib = true;
		else if (a === "--pgo") pgo = true;
		else if (a === "--lto") lto = true;
		else if (a === "--opt") opt = next() as "O0" | "O1" | "O2" | "O3";
		else if (a === "--shards") shards = Number(next());
		else if (a === "--wasm2c") wasm2c = next();
		else if (a === "--wasm-opt") wasmOpt = next();
		else if (a === "--cc") cc = next();
		else if (!a.startsWith("-")) contextDir = a;
		else throw new Error(`unknown option: ${a}`);
	}

	if (!output) throw new Error("missing -o/--output path");
	if (!kernelWasm) throw new Error("missing --kernel PATH (or REKERNEL_KERNEL)");
	if (!baseInitrd) throw new Error("missing --initrd PATH (or REKERNEL_INITRD)");

	const res = await sealRekernel({
		contextDir,
		file,
		output,
		kernelWasm,
		baseInitrd,
		cacheDir,
		noCache,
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
		wasmOpt,
		cc,
	});
	const mib = (n: number) => `${(n / 1048576).toFixed(2)} MiB`;
	const layerSummary = res.layers.length > 0
		? `, layers ${res.cacheHits} cached/${res.cacheMisses} built (${res.runsExecuted} RUN, ${res.layerElapsedMs} ms)`
		: "";
	console.log(
		`rekernel: sealed ${res.outputPath} (${mib(res.binaryBytes)}, ` +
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
	if (res.headerPath) console.log(`  header: ${res.headerPath}`);
}

main(process.argv.slice(2)).catch((e: Error) => {
	console.error(`rekernel: ${e.message}`);
	process.exit(1);
});
