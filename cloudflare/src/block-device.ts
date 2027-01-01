// SPDX-License-Identifier: MIT
// Cloudflare Durable Object SQLite + R2 BlockDevice for unkernel/rekernel.
//
// Architecture:
//   - DO SQLite (`ctx.storage.sql`, up to 10 GB synchronous per DO) holds the hot 4 KiB
//     block cache and crash-safe dirty write journal, keeping isolate RAM tiny (<128 MiB).
//   - `BackingChunkStore` persists 64 KiB sparse chunks asynchronously on flush() and serves
//     cache misses. Stage 1 uses `R2ChunkStore` directly against a Cloudflare `R2Bucket`;
//     Stage 2 swaps in a `CladefsCellStore` (`cladefs_wasm`) with zero changes above it.

import {
	F_DISCARD,
	F_FLUSH,
	F_RO,
	F_WRITE_ZEROES,
	FlushTracker,
	type BlockDevice,
	type DiskBase,
	type DiskSnapshotState,
	type MaybePromise,
} from "../../unkernel/js/core/block.ts";
import { isZeroBlock } from "../../unkernel/js/core/kwsparse.ts";

export const BLOCK_SIZE = 4096;
export const CHUNK_BLOCKS = 16;
export const CHUNK_SIZE = BLOCK_SIZE * CHUNK_BLOCKS; // 64 KiB
/**
 * How many chunks the store gets before it is flushed. CladeFS has them in memory until then, and needs twelve times
 * their size: 18 MiB for these, and more than an isolate has for 16 MiB of them.
 */
const FLUSH_CHUNKS = 16;

/** Minimal subset of Cloudflare Durable Object `SqlStorage` (also trivially backed by `node:sqlite`). */
export interface SqlStorageCursor<T = Record<string, unknown>> {
	toArray(): T[];
	one(): T;
}

export interface SqlStorageLike {
	exec<T = Record<string, unknown>>(query: string, ...bindings: unknown[]): SqlStorageCursor<T>;
}

/** Minimal subset of Cloudflare `R2Bucket` needed by `R2ChunkStore`. */
export interface R2ObjectBodyLike {
	arrayBuffer(): Promise<ArrayBuffer>;
}

export interface R2BucketLike {
	get(key: string): Promise<R2ObjectBodyLike | null>;
	put(key: string, value: Uint8Array | ArrayBuffer): Promise<unknown>;
	delete(key: string | string[]): Promise<unknown>;
}

/**
 * Pluggable sparse chunk backend (64 KiB chunks).
 * Stage 1: `R2ChunkStore`. Stage 2: `cladefs_wasm` `Kind::Disk` cell store.
 */
export interface BackingChunkStore {
	readonly id: string;
	/**
	 * True for flat sparse disk stores (such as `CladefsCellStore`) whose `getChunk()` returns
	 * explicit zero bytes for sparse holes rather than `null`, so any initial `base` template
	 * must be seeded once into a brand-new backing cell.
	 */
	readonly flatDisk?: boolean;
	/** For `flatDisk` stores: returns true when the cell is newly created and has never been seeded/flushed. */
	isFresh?(): Promise<boolean>;
	getChunk(chunkIndex: number): Promise<Uint8Array | null>;
	putChunk(chunkIndex: number, data: Uint8Array): Promise<void>;
	deleteChunk(chunkIndex: number): Promise<void>;
	flush?(): Promise<void>;
}

/** Direct Cloudflare R2 sparse chunk store: `<prefix>/chunks/<16-hex-chunk-index>`. */
export class R2ChunkStore implements BackingChunkStore {
	readonly id: string;
	readonly #bucket: R2BucketLike;
	readonly #prefix: string;

	constructor(bucket: R2BucketLike, prefix: string) {
		this.#bucket = bucket;
		this.#prefix = prefix.replace(/\/+$/, "");
		this.id = `r2:${this.#prefix}`;
	}

	#key(chunkIndex: number): string {
		return `${this.#prefix}/chunks/${chunkIndex.toString(16).padStart(16, "0")}`;
	}

	async getChunk(chunkIndex: number): Promise<Uint8Array | null> {
		const obj = await this.#bucket.get(this.#key(chunkIndex));
		if (!obj) return null;
		const buf = new Uint8Array(await obj.arrayBuffer());
		if (buf.byteLength === CHUNK_SIZE) return buf;
		const padded = new Uint8Array(CHUNK_SIZE);
		padded.set(buf.subarray(0, Math.min(buf.byteLength, CHUNK_SIZE)));
		return padded;
	}

	async putChunk(chunkIndex: number, data: Uint8Array): Promise<void> {
		await this.#bucket.put(this.#key(chunkIndex), data);
	}

	async deleteChunk(chunkIndex: number): Promise<void> {
		await this.#bucket.delete(this.#key(chunkIndex));
	}
}

/** In-memory sparse chunk store (for unit tests and ephemeral workspaces). */
export class MemoryChunkStore implements BackingChunkStore {
	readonly id: string;
	readonly chunks = new Map<number, Uint8Array>();

	constructor(id = "mem") {
		this.id = id;
	}

	async getChunk(chunkIndex: number): Promise<Uint8Array | null> {
		const data = this.chunks.get(chunkIndex);
		return data ? data.slice() : null;
	}

	async putChunk(chunkIndex: number, data: Uint8Array): Promise<void> {
		this.chunks.set(chunkIndex, data.slice());
	}

	async deleteChunk(chunkIndex: number): Promise<void> {
		this.chunks.delete(chunkIndex);
	}
}

export interface DoSqliteBlockDeviceOptions {
	sql: SqlStorageLike;
	/** Logical identifier of this disk inside the DO SQLite tables (e.g. "root", "tools"). */
	diskId: string;
	/**
	 * Logical disk size in bytes (must be a positive multiple of 4096). A disk may become larger when it is opened
	 * again, and the guest then grows its file system, but not smaller.
	 */
	size: number;
	/** Optional persistent backing store (R2ChunkStore in Stage 1, CladefsCellStore in Stage 2). */
	backing?: BackingChunkStore;
	/** Optional read-only base (e.g. SparseBase for initial ext4/XFS template). */
	base?: DiskBase;
	readOnly?: boolean;
	/** SQL table prefix so multiple subsystems share one DO SQLite safely (default "rk_blk_"). */
	tablePrefix?: string;
	/** Max clean cached bytes retained in DO SQLite before LRU eviction (default 64 MiB). */
	maxCacheBytes?: number;
	/** Max hot blocks kept in isolate JS RAM in front of DO SQLite (default 4 MiB). */
	hotCacheBytes?: number;
	/**
	 * When true, guest `flush()` (`F_FLUSH`) commits locally to crash-safe DO SQLite without
	 * blocking on `backing` (R2/CladeFS). Call `flushBacking()` explicitly at turn end,
	 * before hibernation, or before cutting a CladeFS version/fork.
	 */
	deferBackingFlush?: boolean;
}

interface BlockRow {
	blk: number;
	data: ArrayBuffer | Uint8Array | null;
	dirty: number;
	zeroed: number;
}

function asBytes(raw: ArrayBuffer | Uint8Array | null): Uint8Array | null {
	if (raw === null || raw === undefined) return null;
	if (raw instanceof Uint8Array) return raw;
	return new Uint8Array(raw);
}

function assertSafePrefix(prefix: string): string {
	if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(prefix)) {
		throw new Error(`invalid SQL table prefix: ${prefix}`);
	}
	return prefix;
}

/**
 * Crash-safe `BlockDevice` backed by Cloudflare Durable Object SQLite + `BackingChunkStore`.
 *
 * - Hot reads & all writes hit DO SQLite synchronously (zero isolate heap growth).
 * - Uncached reads fetch a 64 KiB chunk from `backing` (falling back to `base` or zeros)
 *   and populate DO SQLite's bounded clean cache.
 * - `flush()` groups dirty 4 KiB blocks into 64 KiB chunks, persists them to `backing`,
 *   and clears the dirty bits atomically per chunk.
 */
export class DoSqliteBlockDevice implements BlockDevice {
	readonly size: number;
	readonly blockSize = BLOCK_SIZE;
	readonly readOnly: boolean;
	readonly flags: number;
	readonly persistent = true;

	readonly #sql: SqlStorageLike;
	readonly #diskId: string;
	readonly #backing?: BackingChunkStore;
	readonly #base?: DiskBase;
	readonly #metaTable: string;
	readonly #blocksTable: string;
	readonly #maxCleanBlocks: number;
	readonly #maxHotBlocks: number;
	readonly #deferBackingFlush: boolean;
	readonly #hotCache = new Map<number, Uint8Array | null>();
	readonly #touchedLru = new Map<number, number>();
	readonly #chunkFlushGen = new Map<number, number>();
	readonly #flushes = new FlushTracker();
	#cleanBlockCount = 0;
	#lruCounter = 0;
	#gen = 0;
	#genBumped = false;
	#dirtyOnDisk = false;
	#baseSeeded = false;
	/** From this block on there are only zeroes, as is known of what the disk has grown by. */
	#blankFrom: number;
	#seedBasePromise: Promise<void> | null = null;
	#inFlightFlush: Promise<void> | null = null;
	#closed = false;

	constructor(opts: DoSqliteBlockDeviceOptions) {
		if (!Number.isSafeInteger(opts.size) || opts.size <= 0 || opts.size % BLOCK_SIZE !== 0) {
			throw new RangeError(`disk size must be a positive multiple of ${BLOCK_SIZE}, got ${opts.size}`);
		}
		const prefix = assertSafePrefix(opts.tablePrefix ?? "rk_blk_");
		this.#sql = opts.sql;
		this.#diskId = opts.diskId;
		this.size = opts.size;
		this.#backing = opts.backing;
		this.#base = opts.base;
		this.readOnly = !!opts.readOnly;
		this.flags = this.readOnly ? F_RO : (F_FLUSH | F_DISCARD | F_WRITE_ZEROES);
		this.#metaTable = `${prefix}meta`;
		this.#blocksTable = `${prefix}blocks`;
		this.#maxCleanBlocks = Math.max(64, Math.floor((opts.maxCacheBytes ?? 64 * 1024 * 1024) / BLOCK_SIZE));
		this.#maxHotBlocks = Math.max(0, Math.floor((opts.hotCacheBytes ?? 4 * 1024 * 1024) / BLOCK_SIZE));
		this.#deferBackingFlush = !!opts.deferBackingFlush;
		this.#blankFrom = this.size / BLOCK_SIZE;

		this.#initSchema();
	}

	#initSchema(): void {
		this.#sql.exec(`
			CREATE TABLE IF NOT EXISTS ${this.#metaTable} (
				disk_id TEXT PRIMARY KEY,
				size INTEGER NOT NULL,
				block_size INTEGER NOT NULL,
				gen INTEGER NOT NULL DEFAULT 0,
				backing_id TEXT,
				base_seeded INTEGER NOT NULL DEFAULT 0
			)
		`);
		// Migrate pre-existing meta tables created before backing_id / base_seeded existed.
		// Leave migrated backing_id as NULL so legacy rows with unflushed dirty blocks adopt
		// the caller's backing on first open instead of failing permanently.
		const cols = new Set(
			this.#sql.exec<{ name: string }>(`PRAGMA table_info(${this.#metaTable})`).toArray().map((c) => c.name),
		);
		if (!cols.has("backing_id")) {
			this.#sql.exec(`ALTER TABLE ${this.#metaTable} ADD COLUMN backing_id TEXT`);
		}
		if (!cols.has("base_seeded")) {
			this.#sql.exec(`ALTER TABLE ${this.#metaTable} ADD COLUMN base_seeded INTEGER NOT NULL DEFAULT 0`);
		}

		this.#sql.exec(`
			CREATE TABLE IF NOT EXISTS ${this.#blocksTable} (
				disk_id TEXT NOT NULL,
				blk INTEGER NOT NULL,
				data BLOB,
				dirty INTEGER NOT NULL DEFAULT 0,
				zeroed INTEGER NOT NULL DEFAULT 0,
				lru INTEGER NOT NULL DEFAULT 0,
				PRIMARY KEY (disk_id, blk)
			)
		`);
		this.#sql.exec(`
			CREATE INDEX IF NOT EXISTS ${this.#blocksTable}_dirty_idx
			ON ${this.#blocksTable} (disk_id, dirty, blk)
		`);
		this.#sql.exec(`
			CREATE INDEX IF NOT EXISTS ${this.#blocksTable}_lru_idx
			ON ${this.#blocksTable} (disk_id, dirty, lru)
		`);

		const expectedBackingId = this.#backing?.id ?? "";
		const rows = this.#sql.exec<{ size: number; gen: number; backing_id: string | null; base_seeded: number }>(
			`SELECT size, gen, backing_id, base_seeded FROM ${this.#metaTable} WHERE disk_id = ?`,
			this.#diskId,
		).toArray();
		if (rows.length === 0) {
			this.#sql.exec(
				`INSERT INTO ${this.#metaTable} (disk_id, size, block_size, gen, backing_id, base_seeded) VALUES (?, ?, ?, 0, ?, 0)`,
				this.#diskId,
				this.size,
				BLOCK_SIZE,
				expectedBackingId,
			);
			this.#gen = 0;
			this.#baseSeeded = false;
		} else {
			if (rows[0]!.size > this.size) {
				throw new Error(`disk ${this.#diskId} cannot shrink from ${rows[0]!.size} to ${this.size}`);
			}
			if (rows[0]!.size < this.size) {
				this.#sql.exec(`UPDATE ${this.#metaTable} SET size = ? WHERE disk_id = ?`, this.size, this.#diskId);
				if (rows[0]!.backing_id === expectedBackingId) {
					this.#blankFrom = Math.max(rows[0]!.size, this.#base?.size ?? 0) / BLOCK_SIZE;
				}
			}
			const storedBackingId = rows[0]!.backing_id;
			this.#gen = rows[0]!.gen;
			this.#baseSeeded = Boolean(rows[0]!.base_seeded);

			if (storedBackingId === null || storedBackingId === undefined) {
				// Pre-migration disk row: adopt the current backing identity without discarding dirty state.
				this.#sql.exec(
					`UPDATE ${this.#metaTable} SET backing_id = ? WHERE disk_id = ?`,
					expectedBackingId,
					this.#diskId,
				);
			} else if (storedBackingId !== expectedBackingId) {
				const dirtyCount = Number(
					this.#sql.exec<{ c: number }>(
						`SELECT COUNT(*) AS c FROM ${this.#blocksTable} WHERE disk_id = ? AND dirty = 1`,
						this.#diskId,
					).one().c,
				);
				if (dirtyCount > 0) {
					throw new Error(
						`disk ${this.#diskId} has ${dirtyCount} unflushed dirty block(s) for backing "${storedBackingId}", refusing to open with "${expectedBackingId}"`,
					);
				}
				// Safe to discard clean cached rows belonging to the previous backing cell/prefix.
				this.#sql.exec(`DELETE FROM ${this.#blocksTable} WHERE disk_id = ?`, this.#diskId);
				this.#gen++;
				this.#baseSeeded = false;
				this.#sql.exec(
					`UPDATE ${this.#metaTable} SET backing_id = ?, gen = ?, base_seeded = 0 WHERE disk_id = ?`,
					expectedBackingId,
					this.#gen,
					this.#diskId,
				);
			}
		}

		const lruRow = this.#sql.exec<{ max_lru: number | null }>(
			`SELECT MAX(lru) AS max_lru FROM ${this.#blocksTable} WHERE disk_id = ?`,
			this.#diskId,
		).one();
		this.#lruCounter = Number(lruRow.max_lru ?? 0);

		const dirtyRow = this.#sql.exec<{ c: number }>(
			`SELECT COUNT(*) AS c FROM ${this.#blocksTable} WHERE disk_id = ? AND dirty = 1`,
			this.#diskId,
		).one();
		this.#dirtyOnDisk = Number(dirtyRow.c) > 0;

		const cleanRow = this.#sql.exec<{ c: number }>(
			`SELECT COUNT(*) AS c FROM ${this.#blocksTable} WHERE disk_id = ? AND dirty = 0`,
			this.#diskId,
		).one();
		this.#cleanBlockCount = Number(cleanRow.c);
	}

	#bumpChunkFlushGen(chunkIndex: number): void {
		this.#chunkFlushGen.set(chunkIndex, (this.#chunkFlushGen.get(chunkIndex) ?? 0) + 1);
	}

	async #ensureBaseSeeded(): Promise<void> {
		if (!this.#backing?.flatDisk || !this.#base || this.#base.zero || this.#baseSeeded) return;
		if (!this.#seedBasePromise) {
			this.#seedBasePromise = (async () => {
				const fresh = (await this.#backing!.isFresh?.()) ?? false;
				if (fresh) {
					const totalBlocks = Math.floor(this.size / BLOCK_SIZE);
					const chunks = new Set<number>();
					if (this.#base!.keys) {
						for (const blk of this.#base!.keys()) {
							if (blk >= 0 && blk < totalBlocks) chunks.add(Math.floor(blk / CHUNK_BLOCKS));
						}
					} else {
						const totalChunks = Math.ceil(totalBlocks / CHUNK_BLOCKS);
						for (let c = 0; c < totalChunks; c++) chunks.add(c);
					}
					const sortedChunks = [...chunks].sort((a, b) => a - b);
					let wrote = false;
					for (const chunkIndex of sortedChunks) {
						const firstBlk = chunkIndex * CHUNK_BLOCKS;
						const maxBlks = Math.min(CHUNK_BLOCKS, totalBlocks - firstBlk);
						const slice = await this.#base!.read(firstBlk * BLOCK_SIZE, maxBlks * BLOCK_SIZE);
						if (isZeroBlock(slice)) continue;
						const buf = new Uint8Array(CHUNK_SIZE);
						buf.set(slice);
						await this.#backing!.putChunk(chunkIndex, buf);
						wrote = true;
					}
					if (wrote) {
						await this.#backing!.flush?.();
					}
				}
				this.#baseSeeded = true;
				this.#sql.exec(
					`UPDATE ${this.#metaTable} SET base_seeded = 1 WHERE disk_id = ?`,
					this.#diskId,
				);
			})().catch((err) => {
				this.#seedBasePromise = null;
				throw err;
			});
		}
		await this.#seedBasePromise;
	}

	get flushSeq(): number {
		return this.#flushes.flushSeq;
	}

	get saving(): Promise<void> | null {
		return this.#inFlightFlush;
	}

	whenFlushed(after: number): Promise<void> {
		return this.#flushes.whenFlushed(after);
	}

	snapshotState(): DiskSnapshotState {
		this.#genBumped = false;
		const identity = this.#backing ? `${this.#backing.id}:${this.#diskId}` : `dosql:${this.#diskId}`;
		return { name: this.#diskId, identity, gen: this.#gen };
	}

	#bumpGen(): void {
		if (this.#genBumped) return;
		this.#genBumped = true;
		this.#gen++;
		this.#sql.exec(
			`UPDATE ${this.#metaTable} SET gen = ? WHERE disk_id = ?`,
			this.#gen,
			this.#diskId,
		);
	}

	#validateRange(off: number, total: number): void {
		if (this.#closed) throw new Error("disk is closed");
		if (!Number.isSafeInteger(off) || !Number.isSafeInteger(total) || off < 0 || total < 0 || off + total > this.size) {
			throw new RangeError(`out-of-bounds block I/O: off=${off}, len=${total}, size=${this.size}`);
		}
	}

	#totalViewBytes(views: Uint8Array[]): number {
		let total = 0;
		for (const v of views) total += v.byteLength;
		return total;
	}

	#hotSet(blk: number, data: Uint8Array | null): void {
		if (this.#maxHotBlocks <= 0) return;
		if (this.#hotCache.has(blk)) {
			this.#hotCache.delete(blk);
		} else if (this.#hotCache.size >= this.#maxHotBlocks) {
			const oldest = this.#hotCache.keys().next().value;
			if (oldest !== undefined) this.#hotCache.delete(oldest);
		}
		this.#hotCache.set(blk, data);
	}

	#recordTouch(blk: number): void {
		this.#lruCounter++;
		this.#touchedLru.set(blk, this.#lruCounter);
	}

	#getLocalBlock(blk: number): { hit: true; data: Uint8Array | null } | { hit: false } {
		if (this.#hotCache.has(blk)) {
			const data = this.#hotCache.get(blk)!;
			this.#hotSet(blk, data);
			this.#recordTouch(blk);
			return { hit: true, data };
		}
		const rows = this.#sql.exec<BlockRow>(
			`SELECT blk, data, dirty, zeroed FROM ${this.#blocksTable} WHERE disk_id = ? AND blk = ?`,
			this.#diskId,
			blk,
		).toArray();
		if (rows.length === 0) return { hit: false };
		const row = rows[0]!;
		const data = row.zeroed ? null : asBytes(row.data);
		this.#hotSet(blk, data);
		this.#recordTouch(blk);
		return { hit: true, data };
	}

	/** Fetches all cached blocks in `[firstBlk..lastBlk]` from L0 RAM + 1 batched SQLite range query. */
	#getLocalRange(firstBlk: number, lastBlk: number): Map<number, Uint8Array | null> {
		const found = new Map<number, Uint8Array | null>();
		let missMin = -1;
		let missMax = -1;
		for (let blk = firstBlk; blk <= lastBlk; blk++) {
			if (this.#hotCache.has(blk)) {
				const data = this.#hotCache.get(blk)!;
				this.#hotSet(blk, data);
				this.#recordTouch(blk);
				found.set(blk, data);
			} else {
				if (missMin === -1) missMin = blk;
				missMax = blk;
			}
		}
		if (missMin !== -1) {
			const rows = this.#sql.exec<BlockRow>(
				`SELECT blk, data, dirty, zeroed FROM ${this.#blocksTable}
				 WHERE disk_id = ? AND blk >= ? AND blk <= ?`,
				this.#diskId,
				missMin,
				missMax,
			).toArray();
			for (const row of rows) {
				const data = row.zeroed ? null : asBytes(row.data);
				this.#hotSet(row.blk, data);
				this.#recordTouch(row.blk);
				found.set(row.blk, data);
			}
		}
		return found;
	}

	#putLocalBlock(blk: number, data: Uint8Array | null, dirty: boolean): void {
		const zeroed = data === null || isZeroBlock(data);
		const stored = zeroed ? null : data;
		if (!zeroed && blk >= this.#blankFrom) this.#blankFrom = blk + 1;
		this.#lruCounter++;
		this.#touchedLru.delete(blk);
		this.#hotSet(blk, stored);
		this.#sql.exec(
			`INSERT INTO ${this.#blocksTable} (disk_id, blk, data, dirty, zeroed, lru)
			 VALUES (?, ?, ?, ?, ?, ?)
			 ON CONFLICT (disk_id, blk) DO UPDATE SET
				data = excluded.data,
				dirty = CASE WHEN excluded.dirty = 1 THEN 1 ELSE ${this.#blocksTable}.dirty END,
				zeroed = excluded.zeroed,
				lru = excluded.lru`,
			this.#diskId,
			blk,
			stored,
			dirty ? 1 : 0,
			zeroed ? 1 : 0,
			this.#lruCounter,
		);
		if (dirty) {
			this.#dirtyOnDisk = true;
		} else {
			this.#cleanBlockCount++;
		}
	}

	#putCleanIfAbsent(blk: number, data: Uint8Array | null): void {
		const zeroed = data === null || isZeroBlock(data);
		const stored = zeroed ? null : data;
		this.#lruCounter++;
		this.#touchedLru.delete(blk);
		this.#hotSet(blk, stored);
		this.#sql.exec(
			`INSERT OR IGNORE INTO ${this.#blocksTable} (disk_id, blk, data, dirty, zeroed, lru)
			 VALUES (?, ?, ?, 0, ?, ?)`,
			this.#diskId,
			blk,
			stored,
			zeroed ? 1 : 0,
			this.#lruCounter,
		);
		this.#cleanBlockCount++;
	}

	#evictCleanCache(): void {
		// In SQLite-only mode (no external backing store), DO SQLite holds the only durable copy
		// of written blocks — never evict rows from SQLite (isolate RAM stays bounded by #hotCache).
		if (!this.#backing) return;
		if (this.#cleanBlockCount <= this.#maxCleanBlocks) return;
		// Flush deferred in-memory LRU touches only when eviction is actually needed.
		if (this.#touchedLru.size > 0) {
			for (const [blk, lru] of this.#touchedLru) {
				this.#sql.exec(
					`UPDATE ${this.#blocksTable} SET lru = ? WHERE disk_id = ? AND blk = ?`,
					lru,
					this.#diskId,
					blk,
				);
			}
			this.#touchedLru.clear();
		}
		const countRow = this.#sql.exec<{ c: number }>(
			`SELECT COUNT(*) AS c FROM ${this.#blocksTable} WHERE disk_id = ? AND dirty = 0`,
			this.#diskId,
		).one();
		const actualClean = Number(countRow.c);
		this.#cleanBlockCount = actualClean;
		if (actualClean <= this.#maxCleanBlocks) return;
		// Some more than it has to be, or each chunk that is read next would count all rows again.
		const excess = actualClean - Math.floor(this.#maxCleanBlocks * (63 / 64));
		const evicted = this.#sql.exec<{ blk: number }>(
			`DELETE FROM ${this.#blocksTable}
			 WHERE disk_id = ? AND blk IN (
				SELECT blk FROM ${this.#blocksTable}
				WHERE disk_id = ? AND dirty = 0
				ORDER BY lru ASC
				LIMIT ?
			 ) RETURNING blk`,
			this.#diskId,
			this.#diskId,
			excess,
		).toArray();
		for (const row of evicted) this.#hotCache.delete(row.blk);
		this.#cleanBlockCount = Math.max(0, actualClean - evicted.length);
	}

	async #loadChunkIntoCache(chunkIndex: number): Promise<boolean> {
		await this.#ensureBaseSeeded();
		const genBefore = this.#chunkFlushGen.get(chunkIndex) ?? 0;
		let chunk: Uint8Array | null = null;
		if (this.#backing) {
			chunk = await this.#backing.getChunk(chunkIndex);
		}
		const firstBlk = chunkIndex * CHUNK_BLOCKS;
		const maxBlks = Math.min(CHUNK_BLOCKS, Math.floor(this.size / BLOCK_SIZE) - firstBlk);
		if (!chunk && this.#base && !this.#backing?.flatDisk) {
			const off = firstBlk * BLOCK_SIZE;
			const len = maxBlks * BLOCK_SIZE;
			chunk = await this.#base.read(off, len);
		}
		// Only a concurrent flush of this chunk can invalidate the fetched backing snapshot
		// (concurrent writes stay protected because existing SQLite rows are never overwritten).
		if ((this.#chunkFlushGen.get(chunkIndex) ?? 0) !== genBefore) {
			return false;
		}
		// Skip any block already present in SQLite (dirty or freshly flushed clean) in one batched query.
		const existingRows = this.#sql.exec<{ blk: number }>(
			`SELECT blk FROM ${this.#blocksTable}
			 WHERE disk_id = ? AND blk >= ? AND blk < ?`,
			this.#diskId,
			firstBlk,
			firstBlk + maxBlks,
		).toArray();
		const existingSet = new Set<number>(existingRows.map((r) => r.blk));
		for (let i = 0; i < maxBlks; i++) {
			const blk = firstBlk + i;
			if (existingSet.has(blk)) continue;
			if (!chunk) {
				this.#putCleanIfAbsent(blk, null);
			} else {
				const slice = chunk.subarray(i * BLOCK_SIZE, (i + 1) * BLOCK_SIZE);
				this.#putCleanIfAbsent(blk, isZeroBlock(slice) ? null : slice.slice());
			}
		}
		this.#evictCleanCache();
		return true;
	}

	async #readBlockAsync(blk: number): Promise<Uint8Array | null> {
		const chunkIndex = Math.floor(blk / CHUNK_BLOCKS);
		for (let attempt = 0; attempt < 32; attempt++) {
			const local = this.#getLocalBlock(blk);
			if (local.hit) return local.data;
			const loaded = await this.#loadChunkIntoCache(chunkIndex);
			const after = this.#getLocalBlock(blk);
			if (after.hit) return after.data;
			if (loaded) {
				// Chunk was loaded cleanly; if the block was immediately evicted by tight maxCacheBytes,
				// wait/retry once before failing instead of silently returning zeros.
				continue;
			}
		}
		throw new Error(`disk ${this.#diskId} block ${blk} could not be loaded due to concurrent flushes`);
	}

	read(off: number, views: Uint8Array[]): MaybePromise<void> {
		const total = this.#totalViewBytes(views);
		this.#validateRange(off, total);
		if (total === 0) return;

		// Fast synchronous path: L0 JS RAM + at most 1 batched SQLite range query.
		const firstBlk = Math.floor(off / BLOCK_SIZE);
		const lastBlk = Math.floor((off + total - 1) / BLOCK_SIZE);
		const expectedCount = lastBlk - firstBlk + 1;
		const blocks = this.#getLocalRange(firstBlk, lastBlk);
		if (blocks.size === expectedCount) {
			this.#copyBlocksToViews(off, views, blocks);
			return;
		}
		return this.#readAsync(off, views, firstBlk, lastBlk, blocks);
	}

	async #readAsync(
		off: number,
		views: Uint8Array[],
		firstBlk: number,
		lastBlk: number,
		blocks: Map<number, Uint8Array | null>,
	): Promise<void> {
		for (let blk = firstBlk; blk <= lastBlk; blk++) {
			if (!blocks.has(blk)) {
				blocks.set(blk, await this.#readBlockAsync(blk));
			}
		}
		this.#copyBlocksToViews(off, views, blocks);
	}

	#copyBlocksToViews(off: number, views: Uint8Array[], blocks: Map<number, Uint8Array | null>): void {
		let cur = off;
		for (const view of views) {
			let dstOff = 0;
			while (dstOff < view.byteLength) {
				const blk = Math.floor(cur / BLOCK_SIZE);
				const inBlk = cur % BLOCK_SIZE;
				const take = Math.min(view.byteLength - dstOff, BLOCK_SIZE - inBlk);
				const data = blocks.get(blk);
				if (data) {
					view.set(data.subarray(inBlk, inBlk + take), dstOff);
				} else {
					view.fill(0, dstOff, dstOff + take);
				}
				dstOff += take;
				cur += take;
			}
		}
	}

	write(off: number, views: Uint8Array[]): MaybePromise<void> {
		if (this.readOnly) throw new Error("read-only disk");
		const total = this.#totalViewBytes(views);
		this.#validateRange(off, total);
		if (total === 0) return;

		this.#bumpGen();

		// Check if any partial edge blocks need an async backing fetch before read-modify-write.
		const startPartial = off % BLOCK_SIZE !== 0;
		const endOff = off + total;
		const endPartial = endOff % BLOCK_SIZE !== 0;
		const firstBlk = Math.floor(off / BLOCK_SIZE);
		const lastBlk = Math.floor((endOff - 1) / BLOCK_SIZE);

		const needEdge: number[] = [];
		if (startPartial && !this.#getLocalBlock(firstBlk).hit) needEdge.push(firstBlk);
		if (endPartial && lastBlk !== firstBlk && !this.#getLocalBlock(lastBlk).hit) needEdge.push(lastBlk);
		if (needEdge.length === 0) {
			this.#applyWrite(off, views);
			return;
		}
		return this.#writeAsync(off, views, needEdge);
	}

	async #writeAsync(off: number, views: Uint8Array[], needEdge: number[]): Promise<void> {
		for (const blk of needEdge) {
			await this.#readBlockAsync(blk);
		}
		this.#applyWrite(off, views);
	}

	#applyWrite(off: number, views: Uint8Array[]): void {
		let cur = off;
		// Stage current block being assembled so multi-view writes touching the same block stay clean.
		let activeBlk = -1;
		let activeBuf: Uint8Array | null = null;

		const commitActive = () => {
			if (activeBlk >= 0 && activeBuf) {
				this.#putLocalBlock(activeBlk, activeBuf, true);
			}
			activeBlk = -1;
			activeBuf = null;
		};

		for (const view of views) {
			let srcOff = 0;
			while (srcOff < view.byteLength) {
				const blk = Math.floor(cur / BLOCK_SIZE);
				const inBlk = cur % BLOCK_SIZE;
				const take = Math.min(view.byteLength - srcOff, BLOCK_SIZE - inBlk);

				if (blk !== activeBlk) {
					commitActive();
					activeBlk = blk;
					if (inBlk === 0 && take === BLOCK_SIZE) {
						activeBuf = view.slice(srcOff, srcOff + BLOCK_SIZE);
					} else {
						activeBuf = new Uint8Array(BLOCK_SIZE);
						const existing = this.#getLocalBlock(blk);
						if (existing.hit && existing.data) activeBuf.set(existing.data);
						activeBuf.set(view.subarray(srcOff, srcOff + take), inBlk);
					}
				} else {
					activeBuf!.set(view.subarray(srcOff, srcOff + take), inBlk);
				}

				srcOff += take;
				cur += take;
			}
		}
		commitActive();
	}

	discard(off: number, len: number): MaybePromise<void> {
		return this.writeZeroes(off, len);
	}

	writeZeroes(off: number, len: number): MaybePromise<void> {
		if (this.readOnly) throw new Error("read-only disk");
		this.#validateRange(off, len);
		const startOff = off;
		// A file system that grows clears the tables it adds. For 32 GiB that would be half a million rows.
		const endOff = Math.min(off + len, this.#blankFrom * BLOCK_SIZE);
		if (endOff <= startOff) return;
		this.#bumpGen();

		const firstBlk = Math.floor(startOff / BLOCK_SIZE);
		const lastBlk = Math.floor((endOff - 1) / BLOCK_SIZE);

		const needEdge: number[] = [];
		if (startOff % BLOCK_SIZE !== 0 && !this.#getLocalBlock(firstBlk).hit) needEdge.push(firstBlk);
		if (endOff % BLOCK_SIZE !== 0 && lastBlk !== firstBlk && !this.#getLocalBlock(lastBlk).hit) needEdge.push(lastBlk);

		const apply = () => {
			for (let blk = firstBlk; blk <= lastBlk; blk++) {
				const blkStart = blk * BLOCK_SIZE;
				const blkEnd = blkStart + BLOCK_SIZE;
				const zStart = Math.max(startOff, blkStart) - blkStart;
				const zEnd = Math.min(endOff, blkEnd) - blkStart;
				if (zStart === 0 && zEnd === BLOCK_SIZE) {
					this.#putLocalBlock(blk, null, true);
				} else {
					const buf = new Uint8Array(BLOCK_SIZE);
					const existing = this.#getLocalBlock(blk);
					if (existing.hit && existing.data) buf.set(existing.data);
					buf.fill(0, zStart, zEnd);
					this.#putLocalBlock(blk, buf, true);
				}
			}
		};

		if (needEdge.length === 0) {
			apply();
			return;
		}
		return (async () => {
			for (const blk of needEdge) await this.#readBlockAsync(blk);
			apply();
		})();
	}

	async flush(): Promise<void> {
		if (this.#deferBackingFlush) {
			// Dirty blocks are already durable in DO SQLite; defer CladeFS/R2 upload until `flushBacking()`.
			const seq = this.#flushes.begin();
			this.#flushes.done(seq);
			return;
		}
		await this.flushBacking();
	}

	/** Persists all dirty DO SQLite blocks into the backing store (R2 / CladeFS) in batched 64 KiB chunks. */
	async flushBacking(): Promise<void> {
		const seq = this.#flushes.begin();
		while (this.#inFlightFlush) {
			try {
				await this.#inFlightFlush;
			} catch {
				// Prior flush failed; proceed to run our own flush attempt.
			}
		}
		const run = this.#flushDirtyToBacking();
		this.#inFlightFlush = run;
		try {
			await run;
			this.#flushes.done(seq);
		} finally {
			if (this.#inFlightFlush === run) this.#inFlightFlush = null;
		}
	}

	async #flushDirtyToBacking(): Promise<void> {
		if (!this.#backing || !this.#dirtyOnDisk) {
			if (!this.#backing) {
				// SQLite-only mode: data is already durable in DO SQLite; clear dirty flag.
				this.#sql.exec(
					`UPDATE ${this.#blocksTable} SET dirty = 0 WHERE disk_id = ? AND dirty = 1`,
					this.#diskId,
				);
				this.#dirtyOnDisk = false;
			}
			return;
		}

		await this.#ensureBaseSeeded();

		const dirtyRows = this.#sql.exec<{ blk: number }>(
			`SELECT blk FROM ${this.#blocksTable} WHERE disk_id = ? AND dirty = 1 ORDER BY blk ASC`,
			this.#diskId,
		).toArray();
		if (dirtyRows.length === 0) {
			this.#dirtyOnDisk = false;
			return;
		}

		const dirtyChunks = new Set<number>();
		for (const row of dirtyRows) {
			dirtyChunks.add(Math.floor(row.blk / CHUNK_BLOCKS));
		}

		// What is in the store for good only once it is flushed, and until then counts as dirty.
		let pending: [blk: number, lru: number][] = [];
		let pendingChunks = 0;
		const commit = async () => {
			await this.#backing!.flush?.();
			// A block whose lru has advanced was written to again meanwhile.
			for (const [blk, lru] of pending) {
				this.#sql.exec(
					`UPDATE ${this.#blocksTable} SET dirty = 0 WHERE disk_id = ? AND blk = ? AND lru = ?`,
					this.#diskId,
					blk,
					lru,
				);
			}
			this.#cleanBlockCount += pending.length;
			pending = [];
			pendingChunks = 0;
		};

		for (const chunkIndex of dirtyChunks) {
			const firstBlk = chunkIndex * CHUNK_BLOCKS;
			const maxBlks = Math.min(CHUNK_BLOCKS, Math.floor(this.size / BLOCK_SIZE) - firstBlk);
			const chunkBuf = new Uint8Array(CHUNK_SIZE);

			// Load any blocks in this chunk not currently in DO SQLite before writing the full 64 KiB chunk.
			let needBacking = false;
			const localMap = new Map<number, { data: Uint8Array | null; lru: number }>();
			const rows = this.#sql.exec<BlockRow & { lru: number }>(
				`SELECT blk, data, dirty, zeroed, lru FROM ${this.#blocksTable}
				 WHERE disk_id = ? AND blk >= ? AND blk < ?`,
				this.#diskId,
				firstBlk,
				firstBlk + maxBlks,
			).toArray();
			for (const r of rows) {
				localMap.set(r.blk, { data: r.zeroed ? null : asBytes(r.data), lru: r.lru });
			}
			if (localMap.size < maxBlks) needBacking = true;

			if (needBacking) {
				const existing = await this.#backing.getChunk(chunkIndex);
				if (existing) {
					chunkBuf.set(existing);
				} else if (this.#base && !this.#backing.flatDisk) {
					const baseSlice = await this.#base.read(firstBlk * BLOCK_SIZE, maxBlks * BLOCK_SIZE);
					chunkBuf.set(baseSlice);
				}
			}

			for (let i = 0; i < maxBlks; i++) {
				const blk = firstBlk + i;
				const entry = localMap.get(blk);
				if (!entry) continue;
				const dstOff = i * BLOCK_SIZE;
				if (entry.data) {
					chunkBuf.set(entry.data, dstOff);
				} else {
					chunkBuf.fill(0, dstOff, dstOff + BLOCK_SIZE);
				}
			}

			if (isZeroBlock(chunkBuf)) {
				// For key-value chunk stores layered over a non-zero base template, deleting the
				// chunk would cause a later cache miss to fall back to base and resurrect deleted data.
				let mustKeepZeroChunk = false;
				if (!this.#backing.flatDisk && this.#base && !this.#base.zero) {
					const baseSlice = await this.#base.read(firstBlk * BLOCK_SIZE, maxBlks * BLOCK_SIZE);
					mustKeepZeroChunk = !isZeroBlock(baseSlice);
				}
				if (mustKeepZeroChunk) {
					await this.#backing.putChunk(chunkIndex, chunkBuf);
				} else {
					await this.#backing.deleteChunk(chunkIndex);
				}
			} else {
				await this.#backing.putChunk(chunkIndex, chunkBuf);
			}

			// Invalidate any concurrent #loadChunkIntoCache that started before our put completed.
			this.#bumpChunkFlushGen(chunkIndex);

			for (const [blk, { lru }] of localMap) pending.push([blk, lru]);
			if (++pendingChunks === FLUSH_CHUNKS) await commit();
		}

		await commit();
		const rem = this.#sql.exec<{ c: number }>(
			`SELECT COUNT(*) AS c FROM ${this.#blocksTable} WHERE disk_id = ? AND dirty = 1`,
			this.#diskId,
		).one();
		this.#dirtyOnDisk = Number(rem.c) > 0;
		this.#evictCleanCache();
	}

	close(): void {
		this.#closed = true;
	}
}
