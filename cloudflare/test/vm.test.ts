// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { WorkerLinuxVm } from "../src/vm.ts";

describe("WorkerLinuxVm", () => {
	it("rejects boot() when kernel.boot() fails before start and allows retries", async () => {
		const emptyMod = new WebAssembly.Module(new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]));
		const vm = new WorkerLinuxVm({
			kernel: emptyMod,
			staticPrograms: {},
			net: false,
		});

		await assert.rejects(() => vm.boot(), /vmlinux|memory/i);
		assert.equal(vm.booted, false);

		// Retry must not hang on a stale #bootPromise
		await assert.rejects(() => vm.boot(), /vmlinux|memory/i);
		assert.equal(vm.booted, false);
	});
});
