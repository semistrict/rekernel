// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Usage: node test/verify-programs.mjs FILE...
//
// Whether a browser's guest may run the programs among these files: unkernel's verifier has to see that they stay in
// their address spaces. One that it takes for a hostile program does not start, "Exec format error", whatever test
// there is of what it does.

import { readFileSync } from "node:fs";

const { verifyMmuModule } = await import("../unkernel/js/core/mmu-verify.ts");

for (const file of process.argv.slice(2)) {
	const bytes = new Uint8Array(readFileSync(file));
	// "\0asm": the others are scripts, headers and data, and .o files do not run
	if (bytes.length < 8 || new DataView(bytes.buffer).getUint32(0) !== 0x0061736d || file.endsWith(".o")) continue;
	const start = performance.now();
	try {
		verifyMmuModule(bytes);
		console.log(`ok verify ${file} (${(bytes.length / 1e6).toFixed(1)} MB, ${Math.round(performance.now() - start)} ms)`);
	} catch (e) {
		console.log(`not ok verify ${file}: ${e.message}`);
		process.exitCode = 1;
	}
}
