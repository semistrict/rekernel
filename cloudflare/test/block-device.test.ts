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
	type BackingChunkStore,
	type R2BucketLike,
	type SqlStorageLike,
} from "../src/block-device.ts";
import { SqliteSwapDevice } from "../src/swap-device.ts";
import { SparseBase } from "../../unkernel/js/core/block.ts";

function makeNodeSql(): SqlStorageLike {
	const db = new DatabaseSync(":memory:");
	return {
		exec<T = Record<string, unknown>>(query: string, ...bindings: unknown[]) {
			const stmt = db.prepare(query);
			const returnsRows = /^\s*(SELECT|PRAGMA|WITH)/i.test(query) || /\bRETURNING\b/i.test(query);
			const rows = returnsRows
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

describe("SqliteSwapDevice", () => {
	const page = (value: number) => new Uint8Array(BLOCK_SIZE).fill(value);

	it("keeps pages until they are discarded, and none for the next boot", () => {
		const sql = makeNodeSql();
		const swap = new SqliteSwapDevice({ sql, size: 16 * BLOCK_SIZE });
		const both = new Uint8Array(2 * BLOCK_SIZE).fill(1);
		both.fill(2, BLOCK_SIZE);
		swap.write(3 * BLOCK_SIZE, [both, page(3)]);

		const read = [page(9), new Uint8Array(3 * BLOCK_SIZE).fill(9)];
		swap.read(2 * BLOCK_SIZE, read);
		assert.deepEqual(read[0], page(0), "a page that was never written");
		assert.deepEqual([0, 1, 2].map((i) => read[1]![i * BLOCK_SIZE]), [1, 2, 3]);

		swap.discard(4 * BLOCK_SIZE, 12 * BLOCK_SIZE);
		assert.equal(sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM rk_swap").one().n, 1);

		new SqliteSwapDevice({ sql, size: 16 * BLOCK_SIZE }).read(3 * BLOCK_SIZE, [both]);
		assert.deepEqual(both, new Uint8Array(2 * BLOCK_SIZE));
	});
});

describe("DoSqliteBlockDevice", () => {
	it("becomes larger when it is opened again, and not smaller", async () => {
		const sql = makeNodeSql();
		const backing = new MemoryChunkStore("r2:grow");
		const open = (size: number) => new DoSqliteBlockDevice({ sql, diskId: "root", size, backing });
		const last = new Uint8Array(BLOCK_SIZE).fill(7);
		const small = open(CHUNK_SIZE);
		await small.write(CHUNK_SIZE - BLOCK_SIZE, [last]);
		await small.flush();

		const large = open(4 * CHUNK_SIZE);
		const across = new Uint8Array(2 * BLOCK_SIZE);
		await large.read(CHUNK_SIZE - BLOCK_SIZE, [across]);
		assert.deepEqual(across.subarray(0, BLOCK_SIZE), last);
		assert.ok(across.subarray(BLOCK_SIZE).every((byte) => byte === 0));

		// Clearing what it has grown by takes no space, until something else is written there.
		const stored = () => sql.exec<{ c: number }>("SELECT COUNT(*) AS c FROM rk_blk_blocks WHERE dirty = 1").one().c;
		await large.writeZeroes(CHUNK_SIZE, 3 * CHUNK_SIZE);
		assert.equal(stored(), 0);
		await large.write(2 * CHUNK_SIZE, [last]);
		await large.writeZeroes(2 * CHUNK_SIZE, CHUNK_SIZE);
		assert.equal(stored(), 1);
		await large.write(4 * CHUNK_SIZE - BLOCK_SIZE, [last]);

		assert.throws(() => open(CHUNK_SIZE), /cannot shrink/);
		const cleared = new Uint8Array(BLOCK_SIZE).fill(1);
		await open(4 * CHUNK_SIZE).read(2 * CHUNK_SIZE, [cleared]);
		assert.ok(cleared.every((byte) => byte === 0));
		const end = new Uint8Array(BLOCK_SIZE);
		await open(4 * CHUNK_SIZE).read(4 * CHUNK_SIZE - BLOCK_SIZE, [end]);
		assert.deepEqual(end, last);
	});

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

	it("does not resurrect base template data when a chunk is zeroed and flushed (KV backing)", async () => {
		const baseBlocks = new Map<number, Uint8Array>([
			[0, new Uint8Array(BLOCK_SIZE).fill(0xde)],
			[2, new Uint8Array(BLOCK_SIZE).fill(0xad)],
		]);
		const base = new SparseBase(2 * CHUNK_SIZE, baseBlocks);
		const backing = new MemoryChunkStore("r2:template-test");

		const disk1 = new DoSqliteBlockDevice({
			sql: makeNodeSql(),
			diskId: "root",
			size: 2 * CHUNK_SIZE,
			backing,
			base,
		});

		// Verify base template data is readable initially
		const before = new Uint8Array(BLOCK_SIZE);
		await disk1.read(0, [before]);
		assert.deepEqual(before, new Uint8Array(BLOCK_SIZE).fill(0xde));

		// Discard/zero the entire first chunk and flush
		await disk1.discard(0, CHUNK_SIZE);
		await disk1.flush();
		assert.ok(backing.chunks.has(0), "explicit zero chunk must remain in KV backing to shadow non-zero base");

		// Cold wake with fresh DO SQLite and the same base template must read zeros, NOT old base data
		const disk2 = new DoSqliteBlockDevice({
			sql: makeNodeSql(),
			diskId: "root",
			size: 2 * CHUNK_SIZE,
			backing,
			base,
		});
		const after0 = new Uint8Array(BLOCK_SIZE).fill(0xff);
		const after2 = new Uint8Array(BLOCK_SIZE).fill(0xff);
		await disk2.read(0, [after0]);
		await disk2.read(2 * BLOCK_SIZE, [after2]);
		assert.deepEqual(after0, new Uint8Array(BLOCK_SIZE));
		assert.deepEqual(after2, new Uint8Array(BLOCK_SIZE));
	});

	it("seeds flatDisk backing once from base and preserves zeroed chunks across cold wake", async () => {
		const baseBlocks = new Map<number, Uint8Array>([
			[0, new Uint8Array(BLOCK_SIZE).fill(0x77)],
		]);
		const base = new SparseBase(2 * CHUNK_SIZE, baseBlocks);

		// Simulate flatDisk (like CladefsCellStore) where reads return zero bytes for holes
		const flatChunks = new Map<number, Uint8Array>();
		let fresh = true;
		const flatBacking: BackingChunkStore = {
			id: "cladefs:1/1",
			flatDisk: true,
			async isFresh() {
				return fresh;
			},
			async getChunk(idx) {
				return flatChunks.get(idx)?.slice() ?? new Uint8Array(CHUNK_SIZE);
			},
			async putChunk(idx, data) {
				flatChunks.set(idx, data.slice());
			},
			async deleteChunk(idx) {
				flatChunks.delete(idx);
			},
			async flush() {
				fresh = false;
			},
		};

		const disk1 = new DoSqliteBlockDevice({
			sql: makeNodeSql(),
			diskId: "root",
			size: 2 * CHUNK_SIZE,
			backing: flatBacking,
			base,
		});

		const initial = new Uint8Array(BLOCK_SIZE);
		await disk1.read(0, [initial]);
		assert.deepEqual(initial, new Uint8Array(BLOCK_SIZE).fill(0x77));
		assert.equal(fresh, false, "base template should have been seeded and flushed once");

		// Zero block 0 and flush
		await disk1.discard(0, BLOCK_SIZE);
		await disk1.flush();

		// Cold wake with fresh DO SQLite and same base must NOT resurrect 0x77
		const disk2 = new DoSqliteBlockDevice({
			sql: makeNodeSql(),
			diskId: "root",
			size: 2 * CHUNK_SIZE,
			backing: flatBacking,
			base,
		});
		const after = new Uint8Array(BLOCK_SIZE).fill(0xff);
		await disk2.read(0, [after]);
		assert.deepEqual(after, new Uint8Array(BLOCK_SIZE));
	});

	it("never evicts SQLite rows in SQLite-only mode (no external backing)", async () => {
		const sql = makeNodeSql();
		const disk = new DoSqliteBlockDevice({
			sql,
			diskId: "sqlite-only",
			size: 16 * CHUNK_SIZE,
			maxCacheBytes: 64 * BLOCK_SIZE,
		});

		const firstPayload = new Uint8Array(BLOCK_SIZE).fill(0x42);
		await disk.write(0, [firstPayload]);
		await disk.flush();

		// Touch 128 more blocks (> 64 maxCacheBytes) to try to trigger eviction
		for (let c = 1; c <= 8; c++) {
			const buf = new Uint8Array(BLOCK_SIZE);
			await disk.read(c * CHUNK_SIZE, [buf]);
		}

		// Block 0 must still be persisted in DO SQLite
		const readBack = new Uint8Array(BLOCK_SIZE);
		await disk.read(0, [readBack]);
		assert.deepEqual(readBack, firstPayload);
	});

	it("binds SQLite cache to backing identity: clears clean rows on switch and refuses dirty mismatch", async () => {
		const sql = makeNodeSql();
		const backingA = new MemoryChunkStore("cladefs:1/1");
		const backingB = new MemoryChunkStore("cladefs:1/2");
		await backingA.putChunk(0, new Uint8Array(CHUNK_SIZE).fill(0xaa));
		await backingB.putChunk(0, new Uint8Array(CHUNK_SIZE).fill(0xbb));

		const diskA = new DoSqliteBlockDevice({ sql, diskId: "root", size: CHUNK_SIZE, backing: backingA });
		const bufA = new Uint8Array(BLOCK_SIZE);
		await diskA.read(0, [bufA]);
		assert.equal(bufA[0], 0xaa);

		// Switching backing when clean wipes cached blocks from A and reads B
		const diskB = new DoSqliteBlockDevice({ sql, diskId: "root", size: CHUNK_SIZE, backing: backingB });
		const bufB = new Uint8Array(BLOCK_SIZE);
		await diskB.read(0, [bufB]);
		assert.equal(bufB[0], 0xbb);

		// Dirty write on B without flushing: opening with A must throw instead of leaking dirty blocks
		await diskB.write(0, [new Uint8Array(BLOCK_SIZE).fill(0xcc)]);
		assert.throws(
			() => new DoSqliteBlockDevice({ sql, diskId: "root", size: CHUNK_SIZE, backing: backingA }),
			/unflushed dirty block/,
		);
	});

	it("gives the store little at a time, and keeps it as dirty until the store has flushed it", async () => {
		// Like CladeFS: what it is given is in memory until it is flushed, and gone if the isolate ends before.
		const stored = new MemoryChunkStore("r2:buffered");
		let inMemory = new Map<number, Uint8Array>();
		let most = 0;
		let flushes = 0;
		const backing: BackingChunkStore = {
			id: stored.id,
			getChunk: async (i) => inMemory.get(i) ?? stored.getChunk(i),
			putChunk: async (i, data) => {
				inMemory.set(i, data.slice());
				most = Math.max(most, inMemory.size);
			},
			deleteChunk: async (i) => void inMemory.set(i, new Uint8Array(CHUNK_SIZE)),
			flush: async () => {
				if (++flushes === 1) throw new Error("the isolate ends");
				for (const [i, data] of inMemory) await stored.putChunk(i, data);
				inMemory.clear();
			},
		};
		const sql = makeNodeSql();
		const size = 64 * CHUNK_SIZE;
		const open = (from: SqlStorageLike) => new DoSqliteBlockDevice({ sql: from, diskId: "root", size, backing, deferBackingFlush: true });
		const written = new Uint8Array(size).map((_, i) => 1 + (i >> 12) % 251);
		const disk = open(sql);
		await disk.write(0, [written]);
		await assert.rejects(disk.flushBacking(), /the isolate ends/);

		inMemory = new Map();
		await open(sql).flushBacking();
		const readBack = new Uint8Array(size);
		await open(makeNodeSql()).read(0, [readBack]);
		assert.ok(Buffer.compare(readBack, written) === 0, "what was flushed is not what was written");
		assert.ok(most <= 16, `${most} chunks in memory`);
	});

	it("serializes concurrent flushBacking() calls and ignores stale concurrent cache fills", async () => {
		const sql = makeNodeSql();
		let activePuts = 0;
		let maxActivePuts = 0;
		let releaseSlowGet!: () => void;
		const slowGetGate = new Promise<void>((r) => (releaseSlowGet = r));
		let slowGetCalls = 0;
		const backing = new MemoryChunkStore("r2:race");
		await backing.putChunk(0, new Uint8Array(CHUNK_SIZE).fill(0x11));

		const wrappedBacking: BackingChunkStore = {
			id: backing.id,
			async getChunk(idx) {
				if (idx === 0 && slowGetCalls++ === 0) {
					const stale = await backing.getChunk(idx);
					await slowGetGate;
					return stale;
				}
				return backing.getChunk(idx);
			},
			async putChunk(idx, data) {
				activePuts++;
				maxActivePuts = Math.max(maxActivePuts, activePuts);
				await new Promise((r) => setTimeout(r, 15));
				await backing.putChunk(idx, data);
				activePuts--;
			},
			async deleteChunk(idx) {
				await backing.deleteChunk(idx);
			},
		};

		const disk = new DoSqliteBlockDevice({
			sql,
			diskId: "race",
			size: 2 * CHUNK_SIZE,
			backing: wrappedBacking,
		});

		// Start a slow read of block 1 (triggers slow getChunk(0) returning 0x11)
		const slowReadBuf = new Uint8Array(BLOCK_SIZE);
		const slowReadP = Promise.resolve(disk.read(BLOCK_SIZE, [slowReadBuf]));

		// While getChunk(0) is in flight, overwrite block 0 with 0x99 and launch 3 concurrent flushes
		await disk.write(0, [new Uint8Array(BLOCK_SIZE).fill(0x99)]);
		await Promise.all([disk.flushBacking(), disk.flushBacking(), disk.flushBacking()]);
		assert.equal(maxActivePuts, 1, "concurrent flushBacking calls must never overlap putChunk");

		// Now release the stale getChunk(0) (0x11) — it must NOT overwrite block 0 (0x99)!
		releaseSlowGet();
		await slowReadP;

		const check0 = new Uint8Array(BLOCK_SIZE);
		await disk.read(0, [check0]);
		assert.equal(check0[0], 0x99, "stale cache fill must not overwrite newly flushed clean block");
	});

	it("does not return zeros when writes hit a sibling block while a cold chunk read is in flight", async () => {
		const sql = makeNodeSql();
		const backing = new MemoryChunkStore("r2:sibling");
		const initChunk = new Uint8Array(CHUNK_SIZE);
		initChunk.fill(0x55, BLOCK_SIZE, 2 * BLOCK_SIZE); // block 1 has 0x55
		await backing.putChunk(0, initChunk);

		let releaseGet!: () => void;
		const getGate = new Promise<void>((r) => (releaseGet = r));
		const slowBacking: BackingChunkStore = {
			id: backing.id,
			async getChunk(idx) {
				const data = await backing.getChunk(idx);
				await getGate;
				return data;
			},
			putChunk: (idx, data) => backing.putChunk(idx, data),
			deleteChunk: (idx) => backing.deleteChunk(idx),
		};

		const disk = new DoSqliteBlockDevice({ sql, diskId: "sib", size: CHUNK_SIZE, backing: slowBacking });

		// Cold read of block 1 starts while we repeatedly write sibling block 0 (more than 4 times)
		const out1 = new Uint8Array(BLOCK_SIZE);
		const readP = Promise.resolve(disk.read(BLOCK_SIZE, [out1]));
		for (let i = 0; i < 8; i++) {
			await disk.write(0, [new Uint8Array(BLOCK_SIZE).fill(0x10 + i)]);
		}
		releaseGet();
		await readP;

		assert.equal(out1[0], 0x55, "cold read of block 1 must return real backing data, never zeros");
		const out0 = new Uint8Array(BLOCK_SIZE);
		await disk.read(0, [out0]);
		assert.equal(out0[0], 0x17, "dirty writes to block 0 must remain intact");
	});

	it("migrates legacy meta tables without backing_id column and adopts current backing with dirty blocks", async () => {
		const sql = makeNodeSql();
		// Simulate pre-migration schema created before backing_id / base_seeded columns existed
		sql.exec(`
			CREATE TABLE rk_blk_meta (
				disk_id TEXT PRIMARY KEY,
				size INTEGER NOT NULL,
				block_size INTEGER NOT NULL,
				gen INTEGER NOT NULL DEFAULT 0
			)
		`);
		sql.exec(`
			CREATE TABLE rk_blk_blocks (
				disk_id TEXT NOT NULL,
				blk INTEGER NOT NULL,
				data BLOB,
				dirty INTEGER NOT NULL DEFAULT 0,
				zeroed INTEGER NOT NULL DEFAULT 0,
				lru INTEGER NOT NULL DEFAULT 0,
				PRIMARY KEY (disk_id, blk)
			)
		`);
		sql.exec(`INSERT INTO rk_blk_meta (disk_id, size, block_size, gen) VALUES ('legacy', ?, ?, 3)`, CHUNK_SIZE, BLOCK_SIZE);
		sql.exec(
			`INSERT INTO rk_blk_blocks (disk_id, blk, data, dirty, zeroed, lru) VALUES ('legacy', 0, ?, 1, 0, 1)`,
			new Uint8Array(BLOCK_SIZE).fill(0xab),
		);

		const backing = new MemoryChunkStore("cladefs:1/1");
		const disk = new DoSqliteBlockDevice({ sql, diskId: "legacy", size: CHUNK_SIZE, backing });
		const buf = new Uint8Array(BLOCK_SIZE);
		await disk.read(0, [buf]);
		assert.equal(buf[0], 0xab, "legacy dirty block must survive migration and adopt backing");

		// Now that backing_id is adopted, opening with a DIFFERENT backing while still dirty MUST throw
		assert.throws(
			() => new DoSqliteBlockDevice({ sql, diskId: "legacy", size: CHUNK_SIZE, backing: new MemoryChunkStore("cladefs:1/2") }),
			/unflushed dirty block/,
		);
	});
});
