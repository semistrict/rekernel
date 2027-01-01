// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { CHUNK_SIZE } from "../src/block-device.ts";
import { CladefsCellStore, type CladefsCellHandle, type CladefsWasmExports } from "../src/cladefs-store.ts";

const PART_SIZE = 16 * CHUNK_SIZE;

describe("CladefsCellStore", () => {
	it("reads each part once for all its chunks, and again after it was written to", async () => {
		const disk = new Uint8Array(2 * PART_SIZE + CHUNK_SIZE).map((_, i) => i >> 16);
		const reads: number[] = [];
		const handle = {
			size: async () => disk.length,
			read: async (offset: number, length: number) => {
				reads.push(offset);
				return disk.slice(offset, offset + length);
			},
			write: async (offset: number, data: Uint8Array) => disk.set(data, offset),
		} as Partial<CladefsCellHandle>;
		const store = CladefsCellStore.openLazy({
			wasm: { openCell: async () => handle } as unknown as CladefsWasmExports,
			bucket: { getRange: () => {}, now: () => 0 } as never,
			kms: {} as never,
			cellId: "0000000000001/0000000000001",
			sizeBytes: disk.length,
			holder: "1",
			token: "1",
		});

		const chunks = await Promise.all(Array.from({ length: 33 }, (_, i) => store.getChunk(i)));
		assert.deepEqual(chunks.map((chunk) => [chunk!.length, chunk![0]]), chunks.map((_, i) => [CHUNK_SIZE, i]));
		assert.deepEqual(reads, [0, PART_SIZE, 2 * PART_SIZE]);

		const reading = store.getChunk(3);
		await store.putChunk(2, new Uint8Array(CHUNK_SIZE).fill(99));
		await reading;
		assert.equal((await store.getChunk(2))![0], 99);
		assert.deepEqual(reads, [0, PART_SIZE, 2 * PART_SIZE, 0]);
	});
});
