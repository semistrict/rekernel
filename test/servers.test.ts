// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Automated 4-CPU SMP integration tests for unmodified multi-process
// servers (PostgreSQL 17, Redis 8) and fork-avoidance cleanup (git, GNU make).
//
// nix build .#checks.<system>.browser runs it (nix/checks.nix). With a kernel and a disk of your own:
//   REKERNEL_SERVER_TEST_KERNEL=build/server-test.wasm \
//   REKERNEL_SERVER_TEST_DISK=build/server-test-tools.img \
//   node --test test/servers.test.ts

import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { createKernel } from "../unkernel/js/node.ts";

const kernel = path.resolve(process.env.REKERNEL_SERVER_TEST_KERNEL ?? "build/server-test.wasm");
const disk = path.resolve(process.env.REKERNEL_SERVER_TEST_DISK ?? "build/server-test-tools.img");
const skip = (!existsSync(kernel) && `no ${kernel}`) || (!existsSync(disk) && `no ${disk}`) || false;

async function bootServerTest(script: string, cpus = 4, memoryMiB = 512): Promise<string> {
	const decoder = new TextDecoder();
	const logs: string[] = [];
	let output = "";
	const vm = await createKernel({
		kernel,
		cpus,
		worker: true,
		memoryMiB,
		disks: [{ kind: "file", path: disk, readOnly: true }],
		cmdline: `console=hvc0 quiet kw.smp=boot run=/opt/w64/share/server-tests/${script}`,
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

describe("4-CPU SMP multi-process servers", { skip }, () => {
	it("PostgreSQL 17: initdb, postmaster, 8 concurrent backends, shared_buffers, LWLocks, parallel DSM, restart", async () => {
		const out = await bootServerTest("test-postgres.sh", 4, 512);
		const lines = out.split("\n");
		assert.deepEqual(lines.filter((l) => l.startsWith("not ok")), [], out);
		assert.match(out, /^ok postgres_initdb$/m, out);
		assert.match(out, /^ok postgres_start_postmaster$/m, out);
		assert.match(out, /^ok postgres_multiprocess_aux$/m, out);
		assert.match(out, /^ok postgres_concurrent_transactions$/m, out);
		assert.match(out, /^ok postgres_parallel_query$/m, out);
		assert.match(out, /^ok postgres_clean_shutdown$/m, out);
		assert.match(out, /^ok postgres_restart_persistence$/m, out);
		assert.match(out, /^ok postgres_all$/m, out);
		assert.match(out, /^init: status 0 signal 0$/m, out);
	});

	it("Redis 8: BGSAVE CoW fork(), concurrent writes across 4 CPUs, RDB reload isolation", async () => {
		const out = await bootServerTest("test-redis.sh", 4, 512);
		const lines = out.split("\n");
		assert.deepEqual(lines.filter((l) => l.startsWith("not ok")), [], out);
		assert.match(out, /^ok redis_start$/m, out);
		assert.match(out, /^ok redis_bgsave_finished$/m, out);
		assert.match(out, /^ok redis_parent_mutations/m, out);
		assert.match(out, /^ok redis_cow_isolation/m, out);
		assert.match(out, /^ok redis_all$/m, out);
		assert.match(out, /^init: status 0 signal 0$/m, out);
	});

	it("git (real mmap + fork) and GNU make -j4 on 4 CPUs", async () => {
		const out = await bootServerTest("test-git-make.sh", 4, 512);
		const lines = out.split("\n");
		assert.deepEqual(lines.filter((l) => l.startsWith("not ok")), [], out);
		assert.match(out, /^ok git_mmap_pack_fsck$/m, out);
		assert.match(out, /^ok git_clone_fork/m, out);
		assert.match(out, /^ok gnumake_parallel$/m, out);
		assert.match(out, /^ok git_make_all$/m, out);
		assert.match(out, /^init: status 0 signal 0$/m, out);
	});
});
