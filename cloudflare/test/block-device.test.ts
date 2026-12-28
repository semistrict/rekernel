// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import {
	BLOCK_SIZE,
	CHUNK_SIZE,
	DoSqliteBlockDevice,
	MemoryChunkStore,
	R2ChunkStore,
	type R2BucketLike,
	type SqlStorageLike,
} from "../src/block-device.ts";

function makeNodeSql(): SqlStorageLike {
	const db = new DatabaseSync(":memory:");
	return {
		exec<T = Record<string, unknown>>(query: string, ...bindings: unknown[]) {
			const stmt = db.prepare(query);
			const isSelect = /^\s*(SELECT|PRAGMA|WITH)/i.test(query);
			const rows = isSelect
				? (stmt.all(...(bindings as any[])) as T[])
				: (stmt.run(...(bindings as any[])), [] as T[]);
			return {
				toArray: () => rows,
				one: () => {
					if (rows.length !== 1) throw new Error(`expected 1 row, got ${rows.length}`);
					return rows[0]!;
				},
			};
		},
	};
}

describe("DoSqliteBlockDevice", () => {
	it("writes, reads, flushes 64 KiB chunks to backing store, and restores across cold DO SQLite restart", async () => {
		const backing = new MemoryChunkStore("r2:test");
		const sql1 = makeNodeSql();
		const disk1 = new DoSqliteBlockDevice({
			sql: sql1,
			diskId: "root",
			size: 4 * CHUNK_SIZE,
			backing,
		});

		// Unaligned multi-block write crossing 4 KiB boundary
		const payload = new Uint8Array(6000);
		for (let i = 0; i < payload.length; i++) payload[i] = (i * 31 + 7) & 0xff;
		await disk1.write(1024, [payload.subarray(0, 2500), payload.subarray(2500)]);

		// Synchronous read hit from DO SQLite
		const readBack = new Uint8Array(6000);
		const syncRes = disk1.read(1024, [readBack]);
		assert.equal(syncRes, undefined, "cached DO SQLite read should complete synchronously");
		assert.deepEqual(readBack, payload);

		// Flush to backing store
		const beforeSeq = disk1.flushSeq;
		await disk1.flush();
		assert.equal(disk1.flushSeq, beforeSeq + 1);
		assert.equal(backing.chunks.size, 1);

		// Cold DO restart with fresh empty SQLite reading from backing R2 store
		const sql2 = makeNodeSql();
		const disk2 = new DoSqliteBlockDevice({
			sql: sql2,
			diskId: "root",
			size: 4 * CHUNK_SIZE,
			backing,
		});
		const readCold = new Uint8Array(6000);
		await disk2.read(1024, [readCold]);
		assert.deepEqual(readCold, payload);
	});

	it("discards/zeroes blocks and deletes all-zero chunks from R2 on flush", async () => {
		const store = new Map<string, Uint8Array>();
		const fakeR2: R2BucketLike = {
			async get(key) {
				const v = store.get(key);
				if (!v) return null;
				return { async arrayBuffer() { return v.buffer.slice(v.byteOffset, v.byteOffset + v.byteLength) as ArrayBuffer; } };
			},
			async put(key, val) {
				const bytes = val instanceof Uint8Array ? val.slice() : new Uint8Array(val).slice();
				store.set(key, bytes);
			},
			async delete(key) {
				for (const k of Array.isArray(key) ? key : [key]) store.delete(k);
			},
		};
		const r2Backing = new R2ChunkStore(fakeR2, "tenants/t1/cells/c1");
		const disk = new DoSqliteBlockDevice({
			sql: makeNodeSql(),
			diskId: "data",
			size: 2 * CHUNK_SIZE,
			backing: r2Backing,
		});

		const ones = new Uint8Array(BLOCK_SIZE).fill(0xab);
		await disk.write(BLOCK_SIZE * 2, [ones]);
		await disk.flush();
		assert.equal(store.size, 1);

		await disk.discard(BLOCK_SIZE * 2, BLOCK_SIZE);
		const verify = new Uint8Array(BLOCK_SIZE).fill(0xff);
		await disk.read(BLOCK_SIZE * 2, [verify]);
		assert.deepEqual(verify, new Uint8Array(BLOCK_SIZE));

		await disk.flush();
		assert.equal(store.size, 0, "all-zero chunk should be deleted from R2");
	});

	it("evicts clean blocks past maxCacheBytes without touching dirty blocks", async () => {
		const backing = new MemoryChunkStore();
		const sql = makeNodeSql();
		const disk = new DoSqliteBlockDevice({
			sql,
			diskId: "evict",
			size: 16 * CHUNK_SIZE,
			backing,
			maxCacheBytes: 64 * BLOCK_SIZE,
		});

		// Write a dirty block (never flushed)
		const dirtyData = new Uint8Array(BLOCK_SIZE).fill(0x5a);
		await disk.write(0, [dirtyData]);

		// Read 8 different chunks (128 blocks > 64 maxCleanBlocks)
		for (let c = 1; c <= 8; c++) {
			const buf = new Uint8Array(BLOCK_SIZE);
			await disk.read(c * CHUNK_SIZE, [buf]);
		}

		// Dirty block 0 must still be intact
		const check = new Uint8Array(BLOCK_SIZE);
		await disk.read(0, [check]);
		assert.deepEqual(check, dirtyData);

		const cleanCount = sql.exec<{ c: number }>(
			"SELECT COUNT(*) AS c FROM rk_blk_blocks WHERE disk_id = 'evict' AND dirty = 0",
		).one().c;
		assert.ok(Number(cleanCount) <= 64, `clean cache should be bounded to <= 64 blocks, got ${cleanCount}`);
	});

	it("rejects out-of-bounds I/O from untrusted guest kernels", () => {
		const disk = new DoSqliteBlockDevice({
			sql: makeNodeSql(),
			diskId: "bounds",
			size: CHUNK_SIZE,
		});
		assert.throws(() => disk.read(-4096, [new Uint8Array(4096)]), RangeError);
		assert.throws(() => disk.read(CHUNK_SIZE, [new Uint8Array(1)]), RangeError);
		assert.throws(() => disk.write(CHUNK_SIZE - 10, [new Uint8Array(11)]), RangeError);
	});
});
