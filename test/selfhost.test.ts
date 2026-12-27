// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Automated 4-CPU SMP integration test for self-hosted builds inside a browser's guest
// (C + CoW fork, C++17 native Wasm EH + fork/exec, CMake + Ninja -j4, Perl/Bison/Flex/M4/Make,
// e2fsprogs mke2fs, and self-hosted Zig 0.17.1 compiling a wasm64-linux-musl program).
//
// nix build .#checks.<system>.browser runs it (nix/checks.nix). With a kernel and a disk of your own:
//   REKERNEL_SELFHOST_TEST_KERNEL=build/selfhost-test.wasm \
//   REKERNEL_SELFHOST_TEST_DISK=build/selfhost-test-tools.img \
//   node --test test/selfhost.test.ts

import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { createKernel } from "../unkernel/js/node.ts";

const kernel = path.resolve(process.env.REKERNEL_SELFHOST_TEST_KERNEL ?? "build/selfhost-test.wasm");
const disk = path.resolve(process.env.REKERNEL_SELFHOST_TEST_DISK ?? "build/selfhost-test-tools.img");
const skip = (!existsSync(kernel) && `no ${kernel}`) || (!existsSync(disk) && `no ${disk}`) || false;

async function bootSelfHostTest(cpus = 4, memoryMiB = 2000): Promise<string> {
	const decoder = new TextDecoder();
	const logs: string[] = [];
	let output = "";
	const vm = await createKernel({
		kernel,
		cpus,
		worker: true,
		memoryMiB,
		disks: [{ kind: "file", path: disk, readOnly: true }],
		cmdline: "console=hvc0 quiet kw.smp=boot run=/test-selfhost.sh",
		log: (m) => logs.push(m),
		onOutput: (bytes) => {
			output += decoder.decode(bytes, { stream: true });
		},
	});
	const result = await vm.exited;
	assert.equal(result.kind, "halt", `${JSON.stringify(result)}\n${output}\n${logs.join("\n")}`);
	if (process.env.REKERNEL_TEST_VERBOSE) console.log(output, logs.join("\n"));
	return output.replaceAll("\r", "");
}

describe("4-CPU SMP self-hosting toolchain", { skip }, () => {
	it("C/C++17 native EH + fork, CMake + Ninja -j4, Perl/Bison/Flex/Make, mke2fs, and Zig 0.17.1", async () => {
		const out = await bootSelfHostTest(4, 2000);
		const lines = out.split("\n");
		assert.deepEqual(lines.filter((l) => l.startsWith("not ok")), [], out);
		assert.match(out, /^ok selfhost_smp_cpus \(4\)$/m, out);
		assert.match(out, /^ok selfhost_c_cow_fork$/m, out);
		assert.match(out, /^ok selfhost_cxx_eh_fork$/m, out);
		assert.match(out, /^ok selfhost_cmake_ninja$/m, out);
		assert.match(out, /^ok selfhost_perl_bison_flex_make$/m, out);
		assert.match(out, /^ok selfhost_mke2fs$/m, out);
		assert.match(out, /^ok selfhost_zig$/m, out);
		assert.match(out, /^ok selfhost_all$/m, out);
		assert.match(out, /^init: status 0 signal 0$/m, out);
	});
});
