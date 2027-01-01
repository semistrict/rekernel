// SPDX-License-Identifier: MIT
// CladeFS backing store (`Kind::Disk` + `Kind::Memory` snapshots) for Cloudflare SQLite Durable Objects.
//
// Plugs directly into `DoSqliteBlockDevice` via `BackingChunkStore` so guest ext4 workspaces live
// inside real encrypted, compressed, forkable CladeFS cells stored in R2 (100% wire-compatible
// with native `cladefsd` and `cladefs-gc`), using a statically bundled `cladefs_wasm` module
// (zero runtime `WebAssembly.compile()`).

import { CHUNK_SIZE, type BackingChunkStore, type SqlStorageLike } from "./block-device.ts";

/** Minimal Cloudflare `R2Bucket` surface required by `createCladefsR2Bridge`. */
export interface CladefsR2Object {
	readonly key: string;
	readonly etag?: string;
	readonly version?: string;
	readonly size: number;
	readonly uploaded: Date;
}

export interface CladefsR2ObjectBody extends CladefsR2Object {
	readonly body?: unknown;
	arrayBuffer(): Promise<ArrayBuffer>;
}

export interface CladefsR2Objects {
	readonly objects: readonly CladefsR2Object[];
	readonly delimitedPrefixes: readonly string[];
	readonly truncated: boolean;
	readonly cursor?: string;
}

export interface CladefsR2Bucket {
	get(
		key: string,
		options?: { readonly range?: { readonly offset?: number; readonly length?: number; readonly suffix?: number } },
	): Promise<CladefsR2ObjectBody | null>;
	head(key: string): Promise<CladefsR2Object | null>;
	list(options?: {
		readonly prefix?: string;
		readonly delimiter?: string;
		readonly cursor?: string;
		readonly limit?: number;
	}): Promise<CladefsR2Objects>;
	put(
		key: string,
		value: Uint8Array | ArrayBuffer,
		options?: { readonly onlyIf?: Headers | { readonly etagMatches?: string } },
	): Promise<CladefsR2Object | null>;
	delete(keys: string | string[]): Promise<void>;
}

export interface BucketMeta {
	key: string;
	etag: string | null;
	version: string | null;
	size: number;
	modifiedMs: number;
}

export interface BucketGetResult extends BucketMeta {
	bytes: Uint8Array;
}

export interface BucketVersion {
	etag: string | null;
	version: string | null;
}

export interface BucketListing {
	prefixes: string[];
	objects: BucketMeta[];
	next: string | null;
}

export interface BucketBridge {
	get(key: string): Promise<BucketGetResult | null>;
	getRange(
		key: string,
		start: number | undefined,
		end: number | undefined,
		suffix: number | undefined,
	): Promise<Uint8Array | null>;
	head(key: string): Promise<BucketMeta | null>;
	list(prefix: string): Promise<BucketMeta[]>;
	listDelimited(prefix: string, after: string | undefined, max: number): Promise<BucketListing>;
	put(
		key: string,
		bytes: Uint8Array,
		mode: "overwrite" | "create" | "update",
		etag: string | undefined,
	): Promise<BucketVersion | null>;
	delete(key: string): Promise<void>;
	deleteBatch(keys: string[]): Promise<void>;
	now(): number;
	sleep(ms: number): Promise<void>;
}

export interface KmsProxyBridge {
	wrapKek(cellId: string, key: Uint8Array): Promise<Uint8Array>;
	unwrapKek(cellId: string, wrapped: Uint8Array): Promise<Uint8Array>;
}

/** Optional persistent L2 cache bridge passed into `cladefs_wasm` (e.g. DO SQLite tail/part cache). */
export interface PartCacheBridge {
	getTail(key: string): Promise<Uint8Array | null>;
	putTail(key: string, bytes: Uint8Array): Promise<void>;
	getPart(key: string, partIndex: number): Promise<Uint8Array | null>;
	putPart(key: string, partIndex: number, bytes: Uint8Array): Promise<void>;
	hasPart(key: string, partIndex: number): Promise<boolean>;
}

/** Handle returned by `cladefs_wasm`'s `createCell` / `openCell` / `openReadOnly`. */
export interface CladefsCellHandle {
	blockSize(): number;
	isReadOnly(): boolean;
	isFenced(): boolean;
	size(): Promise<number>;
	info(): Promise<string>;
	read(offset: number, length: number): Promise<Uint8Array>;
	write(offset: number, data: Uint8Array): Promise<void>;
	discard(offset: number, length: number): Promise<void>;
	writeZeroes(offset: number, length: number): Promise<void>;
	resize(size: number): Promise<void>;
	flush(): Promise<void>;
	makeVersion(keepLast?: number | null): Promise<string>;
	shareVersion(versionId: string, shared: boolean): Promise<void>;
	prefetchBootOrder?(concurrency?: number | null): Promise<string>;
	flushReadEvidence?(): Promise<string | null | undefined>;
	beginKernelSnapshot(metadataJson: string, ramLen: number): Promise<string>;
	writeSnapshotChunk(guestRamOffset: number, chunk: Uint8Array): Promise<void>;
	commitKernelSnapshot(): Promise<string>;
	abortKernelSnapshot(): Promise<void>;
	loadKernelSnapshot(): Promise<string>;
	readSnapshotRam(infoJson: string, guestRamOffset: number, length: number): Promise<Uint8Array>;
	close(): Promise<void>;
	free?(): void;
}

/** Export surface of the `wasm-bindgen --target web` `cladefs_wasm` module. */
export interface CladefsWasmExports {
	initSync(module: { module: WebAssembly.Module } | WebAssembly.Module): unknown;
	createCell(
		bucket: BucketBridge,
		kms: KmsProxyBridge,
		cache: PartCacheBridge | null | undefined,
		cellId: string,
		kind: string,
		size: number,
		holder: string,
		token: string,
		l1CacheBytes?: number | null,
	): Promise<CladefsCellHandle>;
	openCell(
		bucket: BucketBridge,
		kms: KmsProxyBridge,
		cache: PartCacheBridge | null | undefined,
		cellId: string,
		kind: string,
		holder: string,
		token: string,
		l1CacheBytes?: number | null,
	): Promise<CladefsCellHandle>;
	openReadOnly(
		bucket: BucketBridge,
		kms: KmsProxyBridge,
		cache: PartCacheBridge | null | undefined,
		cellId: string,
		versionId?: string | null,
		evidenceTenant?: string | null,
		l1CacheBytes?: number | null,
	): Promise<CladefsCellHandle>;
	forkVersion(
		bucket: BucketBridge,
		kms: KmsProxyBridge,
		parentCell: string,
		versionId: string,
		childCell: string,
	): Promise<string>;
	kmsWrap(
		bucket: BucketBridge,
		masterKeysText: string,
		tenantBase32: string,
		keyBytes: Uint8Array,
	): Promise<Uint8Array>;
	kmsUnwrap(
		bucket: BucketBridge,
		masterKeysText: string,
		tenantBase32: string,
		wrappedBytes: Uint8Array,
	): Promise<Uint8Array>;
}

const DRIFT_PPM = 500;
const SKEW_MS = 10_000;

export class CladefsBucketClock {
	#latest: { ms: number; at: number } | null = null;

	heard(dateMs: number, at: number = performance.now()): void {
		if (!Number.isFinite(dateMs) || dateMs < 0) return;
		if (this.#latest === null || dateMs >= this.#latest.ms) {
			this.#latest = { ms: dateMs, at };
		}
	}

	now(at: number = performance.now()): number {
		if (this.#latest === null) return Date.now();
		const since = Math.min(Math.max(0, at - this.#latest.at), SKEW_MS);
		return Math.floor(this.#latest.ms + since - (since * DRIFT_PPM) / 1_000_000);
	}
}

function toMeta(obj: CladefsR2Object): BucketMeta {
	return {
		key: obj.key,
		etag: obj.etag ?? null,
		version: obj.version ?? null,
		size: obj.size,
		modifiedMs: obj.uploaded.getTime(),
	};
}

function makeCodedError(code: string, message: string): Error & { code: string } {
	const err = new Error(message) as Error & { code: string };
	err.code = code;
	return err;
}

/**
 * Adapts a Cloudflare Workers `R2Bucket` (or compatible test double) into `cladefs_wasm`'s
 * `BucketBridge` with conditional `If-None-Match: *` and `etagMatches` semantics.
 *
 * Caches read-once immutable/slow-changing bucket metadata (`metadata.json`, `identity`,
 * `tenants/<T>/kek`) in isolate RAM so `openCell` + `kmsUnwrap` never re-fetch them twice
 * during a single wake.
 */
export function createCladefsR2Bridge(
	bucket: CladefsR2Bucket,
	clock: CladefsBucketClock = new CladefsBucketClock(),
): BucketBridge {
	const cachedGets = new Map<string, BucketGetResult>();
	const isCacheableGet = (key: string): boolean =>
		key === "metadata.json" || key === "identity" || key.endsWith("/kek");

	return {
		async get(key: string): Promise<BucketGetResult | null> {
			if (isCacheableGet(key)) {
				const hit = cachedGets.get(key);
				if (hit) return { ...hit, bytes: hit.bytes.slice() };
			}
			const obj = await bucket.get(key);
			if (!obj) return null;
			const bytes = new Uint8Array(await obj.arrayBuffer());
			clock.heard(obj.uploaded.getTime());
			const res: BucketGetResult = { ...toMeta(obj), bytes };
			if (isCacheableGet(key)) cachedGets.set(key, { ...res, bytes: bytes.slice() });
			return res;
		},

		async getRange(
			key: string,
			start: number | undefined,
			end: number | undefined,
			suffix: number | undefined,
		): Promise<Uint8Array | null> {
			if (suffix !== undefined && suffix !== null) {
				if (suffix <= 0) {
					const meta = await bucket.head(key);
					return meta ? new Uint8Array(0) : null;
				}
				const obj = await bucket.get(key, { range: { suffix } });
				if (!obj) return null;
				if (!obj.body) return new Uint8Array(0);
				return new Uint8Array(await obj.arrayBuffer());
			}
			const from = start ?? 0;
			const to = end ?? from;
			const length = Math.max(0, to - from);
			if (length === 0) {
				const meta = await bucket.head(key);
				return meta ? new Uint8Array(0) : null;
			}
			const obj = await bucket.get(key, { range: { offset: from, length } });
			if (!obj) return null;
			if (!obj.body) return new Uint8Array(0);
			return new Uint8Array(await obj.arrayBuffer());
		},

		async head(key: string): Promise<BucketMeta | null> {
			const obj = await bucket.head(key);
			return obj ? toMeta(obj) : null;
		},

		async list(prefix: string): Promise<BucketMeta[]> {
			const out: BucketMeta[] = [];
			let cursor: string | undefined;
			for (;;) {
				const page = await bucket.list({ prefix, cursor, limit: 1000 });
				for (const obj of page.objects) out.push(toMeta(obj));
				if (!page.truncated) break;
				cursor = page.cursor;
			}
			out.sort((a, b) => (a.key < b.key ? -1 : a.key > b.key ? 1 : 0));
			return out;
		},

		async listDelimited(
			prefix: string,
			after: string | undefined,
			max: number,
		): Promise<BucketListing> {
			const page = await bucket.list({
				prefix,
				delimiter: "/",
				cursor: after ?? undefined,
				limit: Math.max(1, Math.min(1000, max)),
			});
			return {
				prefixes: [...page.delimitedPrefixes],
				objects: page.objects.map(toMeta),
				next: page.truncated ? (page.cursor ?? null) : null,
			};
		},

		async put(
			key: string,
			bytes: Uint8Array,
			mode: "overwrite" | "create" | "update",
			etag: string | undefined,
		): Promise<BucketVersion | null> {
			let opts: { readonly onlyIf?: Headers | { readonly etagMatches?: string } } | undefined;
			if (mode === "create") {
				opts = { onlyIf: new Headers({ "If-None-Match": "*" }) };
			} else if (mode === "update") {
				if (!etag) throw makeCodedError("Precondition", `missing etag for update of ${key}`);
				opts = { onlyIf: { etagMatches: etag } };
			}
			const res = await bucket.put(key, bytes, opts);
			if (!res) return null;
			clock.heard(res.uploaded.getTime());
			if (isCacheableGet(key)) {
				cachedGets.set(key, { ...toMeta(res), bytes: bytes.slice() });
			}
			return { etag: res.etag ?? null, version: res.version ?? null };
		},

		async delete(key: string): Promise<void> {
			cachedGets.delete(key);
			await bucket.delete(key);
		},

		async deleteBatch(keys: string[]): Promise<void> {
			for (const k of keys) cachedGets.delete(k);
			for (let i = 0; i < keys.length; i += 1000) {
				await bucket.delete(keys.slice(i, i + 1000));
			}
		},

		now(): number {
			return clock.now();
		},

		sleep(ms: number): Promise<void> {
			return new Promise((resolve) => setTimeout(resolve, ms));
		},
	};
}

/**
 * In-DO `KmsProxyBridge` backed by `cladefs_wasm`'s real `BucketKms` (`CLADEFS_MASTER_KEY`).
 * Wraps and unwraps cell KEKs directly in-isolate against `tenants/<tenant>/kek` in R2,
 * caching unwrapped KEKs per isolate to avoid redundant R2 fetches.
 */
export function createMasterKeyKmsProxy(
	wasm: CladefsWasmExports,
	bucket: BucketBridge,
	masterKeysText: string,
): KmsProxyBridge {
	const unwrappedCache = new Map<string, Uint8Array>();
	const toHex = (b: Uint8Array): string => {
		let s = "";
		for (let i = 0; i < b.length; i++) s += b[i]!.toString(16).padStart(2, "0");
		return s;
	};
	const tenantOf = (cellId: string): string => {
		const slash = cellId.indexOf("/");
		if (slash <= 0) throw new Error(`invalid cellId (expected TENANT/CELL): ${cellId}`);
		return cellId.slice(0, slash);
	};
	return {
		async wrapKek(cellId: string, key: Uint8Array): Promise<Uint8Array> {
			return wasm.kmsWrap(bucket, masterKeysText, tenantOf(cellId), new Uint8Array(key));
		},
		async unwrapKek(cellId: string, wrapped: Uint8Array): Promise<Uint8Array> {
			const cacheKey = `${cellId}:${toHex(wrapped)}`;
			const hit = unwrappedCache.get(cacheKey);
			if (hit) return hit.slice();
			const plain = await wasm.kmsUnwrap(bucket, masterKeysText, tenantOf(cellId), wrapped);
			unwrappedCache.set(cacheKey, plain.slice());
			return plain;
		},
	};
}

/**
 * DO SQLite-backed L2 cache for `cladefs_wasm` object tails (immutable, authenticated on every
 * read via `tail.open()`). Persists across DO hibernation so waking isolates skip tail range
 * fetches from R2 on cold reads.
 */
export function createDoSqlitePartCache(
	sql: SqlStorageLike,
	opts?: { readonly tableName?: string; readonly maxTails?: number },
): PartCacheBridge {
	const table = opts?.tableName ?? "rk_cladefs_tails";
	if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(table)) {
		throw new Error(`invalid SQL table name: ${table}`);
	}
	const maxTails = opts?.maxTails ?? 512;
	sql.exec(`
		CREATE TABLE IF NOT EXISTS ${table} (
			obj_key TEXT PRIMARY KEY,
			bytes BLOB NOT NULL,
			seq INTEGER NOT NULL
		)
	`);
	let seq = 0;
	const row = sql.exec<{ m: number | null }>(`SELECT MAX(seq) AS m FROM ${table}`).one();
	seq = Number(row.m ?? 0);

	return {
		async getTail(key: string): Promise<Uint8Array | null> {
			const rows = sql.exec<{ bytes: ArrayBuffer | Uint8Array }>(
				`SELECT bytes FROM ${table} WHERE obj_key = ?`,
				key,
			).toArray();
			if (rows.length === 0) return null;
			const raw = rows[0]!.bytes;
			return raw instanceof Uint8Array ? raw : new Uint8Array(raw);
		},
		async putTail(key: string, bytes: Uint8Array): Promise<void> {
			seq++;
			sql.exec(
				`INSERT INTO ${table} (obj_key, bytes, seq) VALUES (?, ?, ?)
				 ON CONFLICT (obj_key) DO UPDATE SET bytes = excluded.bytes, seq = excluded.seq`,
				key,
				bytes,
				seq,
			);
			const cnt = Number(sql.exec<{ c: number }>(`SELECT COUNT(*) AS c FROM ${table}`).one().c);
			if (cnt > maxTails) {
				sql.exec(
					`DELETE FROM ${table} WHERE obj_key IN (
						SELECT obj_key FROM ${table} ORDER BY seq ASC LIMIT ?
					)`,
					cnt - maxTails,
				);
			}
		},
		// Hot 4 KiB blocks already live in `DoSqliteBlockDevice`; keep L2 focused on compact tails.
		async getPart(): Promise<Uint8Array | null> {
			return null;
		},
		async putPart(): Promise<void> {},
		async hasPart(): Promise<boolean> {
			return false;
		},
	};
}

export interface OpenCladefsDiskOptions {
	readonly wasm: CladefsWasmExports;
	/** Pre-compiled static `.wasm` import of `cladefs_wasm_bg.wasm`. */
	readonly wasmModule?: WebAssembly.Module;
	readonly bucket: CladefsR2Bucket | BucketBridge;
	/** Either an explicit `KmsProxyBridge` or a `CLADEFS_MASTER_KEY` string for in-DO `BucketKms`. */
	readonly kms?: KmsProxyBridge;
	readonly masterKeysText?: string;
	/** Optional persistent L2 cache (e.g. `createDoSqlitePartCache(ctx.storage.sql)`). */
	readonly partCache?: PartCacheBridge | null;
	/** Canonical CladeFS cell ID (`<tenantBase32>/<cellBase32>`, e.g. `"0000000000001/0000000000001"`). */
	readonly cellId: string;
	/** Logical disk size in bytes (must be a multiple of 4096; used when creating a new cell). */
	readonly sizeBytes: number;
	/** Numeric holder ID string (u64 decimal) for CladeFS fencing. */
	readonly holder: string;
	/** Monotonic fencing token string (u64 decimal). */
	readonly token: string;
	/** L1 compressed part cache cap inside `cladefs_wasm` (default 8 MiB to stay well within DO RAM). */
	readonly l1CacheBytes?: number;
	/**
	 * Cut an internal rolling checkpoint via `makeVersion(2)` after this many flushes so
	 * future wakes never replay an unbounded segment chain (default 4; 0 disables).
	 */
	readonly checkpointEverySegments?: number;
}

/** What CladeFS compresses and encrypts as one, and so reads as a whole for any byte of it. */
const PART_SIZE = 1024 * 1024;
/** Of the parts that were read last, how many are kept: for a few files that are read at the same time. */
const MAX_PARTS = 4;

const initializedModules = new WeakSet<WebAssembly.Module>();

function isBucketBridge(b: CladefsR2Bucket | BucketBridge): b is BucketBridge {
	return typeof (b as BucketBridge).getRange === "function" && typeof (b as BucketBridge).now === "function";
}

function ensureCladefsWasmInit(wasm: CladefsWasmExports, mod?: WebAssembly.Module): void {
	if (!mod || initializedModules.has(mod)) return;
	wasm.initSync({ module: mod });
	initializedModules.add(mod);
}

/**
 * `BackingChunkStore` backed by a real encrypted, forkable CladeFS `Kind::Disk` cell in R2.
 *
 * Plugs directly into `DoSqliteBlockDevice`:
 * - Synchronous 4 KiB reads/writes hit DO SQLite hot cache
 * - Cache misses fetch 64 KiB chunks from the authenticated CladeFS cell (`cell.read`)
 * - `DoSqliteBlockDevice.flush()` writes dirty 64 KiB chunks (`cell.write` / `cell.writeZeroes`)
 *   and commits a real CladeFS encrypted segment + format-40 epoch state (`cell.flush()`)
 */
export class CladefsCellStore implements BackingChunkStore {
	readonly id: string;
	readonly cellId: string;
	readonly flatDisk = true;
	readonly #opts: OpenCladefsDiskOptions;
	readonly #wasm: CladefsWasmExports;
	readonly #bridge: BucketBridge;
	readonly #kms: KmsProxyBridge;
	readonly #partCache: PartCacheBridge | null;
	readonly #checkpointEvery: number;
	#handle: CladefsCellHandle | null = null;
	#openPromise: Promise<CladefsCellHandle> | null = null;
	#opChain: Promise<void> = Promise.resolve();
	#sizeBytes: number;
	#writtenBytes = 0;
	#createdFresh = false;
	#dirty = false;
	#flushesSinceCheckpoint = 0;
	readonly #parts = new Map<number, Promise<Uint8Array>>();

	private constructor(
		opts: OpenCladefsDiskOptions,
		bridge: BucketBridge,
		kms: KmsProxyBridge,
		handle: CladefsCellHandle | null,
		writtenBytes: number,
		createdFresh: boolean,
	) {
		this.id = `cladefs:${opts.cellId}`;
		this.cellId = opts.cellId;
		this.#opts = opts;
		this.#wasm = opts.wasm;
		this.#bridge = bridge;
		this.#kms = kms;
		this.#partCache = opts.partCache ?? null;
		this.#checkpointEvery = opts.checkpointEverySegments ?? 4;
		this.#handle = handle;
		this.#writtenBytes = writtenBytes;
		this.#createdFresh = createdFresh;
		this.#sizeBytes = Math.max(writtenBytes, opts.sizeBytes);
	}

	#serialize<T>(fn: () => Promise<T>): Promise<T> {
		const next = this.#opChain.then(fn, fn);
		this.#opChain = next.then(() => undefined, () => undefined);
		return next;
	}

	static #prepareDeps(opts: OpenCladefsDiskOptions): { bridge: BucketBridge; kms: KmsProxyBridge } {
		ensureCladefsWasmInit(opts.wasm, opts.wasmModule);
		const bridge = isBucketBridge(opts.bucket) ? opts.bucket : createCladefsR2Bridge(opts.bucket);
		const kms =
			opts.kms ??
			(opts.masterKeysText
				? createMasterKeyKmsProxy(opts.wasm, bridge, opts.masterKeysText)
				: null);
		if (!kms) throw new Error("CladefsCellStore requires either `kms` or `masterKeysText`");
		return { bridge, kms };
	}

	static async #openHandle(
		opts: OpenCladefsDiskOptions,
		bridge: BucketBridge,
		kms: KmsProxyBridge,
	): Promise<{ handle: CladefsCellHandle; writtenBytes: number; createdFresh: boolean }> {
		const l1Bytes = opts.l1CacheBytes ?? 8 * 1024 * 1024;
		const partCache = opts.partCache ?? null;
		let handle: CladefsCellHandle;
		let createdFresh = false;
		try {
			handle = await opts.wasm.openCell(
				bridge,
				kms,
				partCache,
				opts.cellId,
				"disk",
				opts.holder,
				opts.token,
				l1Bytes,
			);
		} catch (err) {
			const msg = err instanceof Error ? err.message : String(err);
			if (!/no such cell|NoCell|not found/i.test(msg)) throw err;
			handle = await opts.wasm.createCell(
				bridge,
				kms,
				partCache,
				opts.cellId,
				"disk",
				opts.sizeBytes,
				opts.holder,
				opts.token,
				l1Bytes,
			);
			createdFresh = true;
		}
		const writtenBytes = await handle.size();
		return { handle, writtenBytes, createdFresh };
	}

	/** Opens an existing `Kind::Disk` cell or creates it immediately. */
	static async openOrCreate(opts: OpenCladefsDiskOptions): Promise<CladefsCellStore> {
		const { bridge, kms } = CladefsCellStore.#prepareDeps(opts);
		const { handle, writtenBytes, createdFresh } = await CladefsCellStore.#openHandle(opts, bridge, kms);
		return new CladefsCellStore(opts, bridge, kms, handle, writtenBytes, createdFresh);
	}

	/**
	 * Creates a lazy `CladefsCellStore` that performs **zero** R2 round trips until the first
	 * DO SQLite cache miss, `flush()`, or `warm()` call — eliminating blocking R2 open latency
	 * on warm hibernation wakes.
	 */
	static openLazy(opts: OpenCladefsDiskOptions): CladefsCellStore {
		const { bridge, kms } = CladefsCellStore.#prepareDeps(opts);
		return new CladefsCellStore(opts, bridge, kms, null, 0, false);
	}

	/** Starts opening the CladeFS handle in the background without blocking callers. */
	warm(): Promise<CladefsCellHandle> {
		return this.#ensureOpen();
	}

	get isOpen(): boolean {
		return this.#handle !== null;
	}

	async #ensureOpen(): Promise<CladefsCellHandle> {
		if (this.#handle) return this.#handle;
		if (!this.#openPromise) {
			this.#openPromise = CladefsCellStore.#openHandle(this.#opts, this.#bridge, this.#kms)
				.then(({ handle, writtenBytes, createdFresh }) => {
					this.#handle = handle;
					this.#writtenBytes = writtenBytes;
					this.#createdFresh = createdFresh;
					this.#sizeBytes = Math.max(this.#sizeBytes, writtenBytes);
					return handle;
				})
				.catch((err) => {
					this.#openPromise = null;
					throw err;
				});
		}
		return this.#openPromise;
	}

	get handle(): CladefsCellHandle {
		if (!this.#handle) throw new Error("CladefsCellStore handle not yet opened (call warm() or openOrCreate())");
		return this.#handle;
	}

	get sizeBytes(): number {
		return this.#sizeBytes;
	}

	async isFresh(): Promise<boolean> {
		const handle = await this.#ensureOpen();
		if (this.#createdFresh && !this.#dirty) return true;
		if (this.#dirty) return false;
		try {
			const info = JSON.parse(await handle.info()) as {
				originParent?: string | null;
				end?: number | null;
			};
			if (info.originParent) return false;
			if (typeof info.end === "number") return info.end === 0;
			return false;
		} catch {
			return false;
		}
	}

	async getChunk(chunkIndex: number): Promise<Uint8Array | null> {
		const handle = await this.#ensureOpen();
		const offset = chunkIndex * CHUNK_SIZE;
		const chunk = new Uint8Array(CHUNK_SIZE);
		if (offset >= this.#writtenBytes) return chunk;
		const index = Math.floor(offset / PART_SIZE);
		let part = this.#parts.get(index);
		if (!part) {
			const start = index * PART_SIZE;
			part = handle.read(start, Math.min(PART_SIZE, this.#writtenBytes - start));
			part.catch(() => this.#forgetPart(offset));
		}
		// The last one in the map is the one that was used last.
		this.#parts.delete(index);
		this.#parts.set(index, part);
		if (this.#parts.size > MAX_PARTS) this.#parts.delete(this.#parts.keys().next().value!);
		const start = offset % PART_SIZE;
		chunk.set((await part).subarray(start, start + CHUNK_SIZE));
		return chunk;
	}

	#forgetPart(offset: number): void {
		this.#parts.delete(Math.floor(offset / PART_SIZE));
	}

	/** Runs `write`, after which no one gets what was at `offset` before. */
	async #overwrite(offset: number, write: () => Promise<void>): Promise<void> {
		this.#forgetPart(offset);
		try {
			await write();
		} finally {
			this.#forgetPart(offset); // may have been read meanwhile
		}
	}

	putChunk(chunkIndex: number, data: Uint8Array): Promise<void> {
		return this.#serialize(async () => {
			const handle = await this.#ensureOpen();
			const offset = chunkIndex * CHUNK_SIZE;
			const end = offset + data.byteLength;
			if (end > this.#writtenBytes) {
				await handle.resize(end);
				this.#writtenBytes = end;
				if (end > this.#sizeBytes) this.#sizeBytes = end;
			}
			await this.#overwrite(offset, () => handle.write(offset, data));
			this.#dirty = true;
		});
	}

	deleteChunk(chunkIndex: number): Promise<void> {
		return this.#serialize(async () => {
			const handle = await this.#ensureOpen();
			const offset = chunkIndex * CHUNK_SIZE;
			if (offset >= this.#writtenBytes) return;
			const len = Math.min(CHUNK_SIZE, this.#writtenBytes - offset);
			await this.#overwrite(offset, () => handle.writeZeroes(offset, len));
			this.#dirty = true;
		});
	}

	flush(): Promise<void> {
		return this.#serialize(async () => {
			if (!this.#dirty) return;
			const handle = await this.#ensureOpen();
			await handle.flush();
			this.#dirty = false;
			this.#createdFresh = false;
			this.#flushesSinceCheckpoint++;
			if (this.#checkpointEvery > 0 && this.#flushesSinceCheckpoint >= this.#checkpointEvery) {
				await handle.makeVersion(2);
				this.#flushesSinceCheckpoint = 0;
			}
		});
	}

	/** Warms CladeFS parts in parallel using recorded boot-order read evidence. */
	async prefetchBootOrder(concurrency = 8): Promise<Record<string, unknown> | null> {
		const handle = await this.#ensureOpen();
		if (!handle.prefetchBootOrder) return null;
		return JSON.parse(await handle.prefetchBootOrder(concurrency));
	}

	/** Persists recorded boot-window reads as encrypted CladeFS read evidence. */
	async flushReadEvidence(): Promise<string | null> {
		if (!this.#handle?.flushReadEvidence) return null;
		return (await this.#handle.flushReadEvidence()) ?? null;
	}

	/** Cuts a named CladeFS version + O(1) checkpoint so this workspace can be forked instantly. */
	makeVersion(keepLast?: number): Promise<{ id: string; rawId: string; at: number; epoch: number }> {
		return this.#serialize(async () => {
			const handle = await this.#ensureOpen();
			if (this.#dirty) {
				await handle.flush();
				this.#dirty = false;
				this.#createdFresh = false;
			}
			this.#flushesSinceCheckpoint = 0;
			return JSON.parse(await handle.makeVersion(keepLast ?? null));
		});
	}

	/** Forks a named version of this cell into `childCellId` in O(1) without copying data. */
	async forkVersion(versionId: string, childCellId: string): Promise<Record<string, unknown>> {
		return JSON.parse(
			await this.#wasm.forkVersion(this.#bridge, this.#kms, this.cellId, versionId, childCellId),
		);
	}

	close(): Promise<void> {
		return this.#serialize(async () => {
			if (!this.#handle && !this.#openPromise) return;
			const handle = await this.#ensureOpen();
			if (this.#dirty) {
				await handle.flush();
				this.#dirty = false;
				this.#createdFresh = false;
			}
			await handle.close();
			handle.free?.();
			this.#handle = null;
			this.#openPromise = null;
			this.#parts.clear();
		});
	}
}

/**
 * Persists and restores `unkernel` `KernelSnapshot` images (metadata JSON + guest RAM) inside a
 * CladeFS `Kind::Memory` cell in R2 using chunked streaming (safe inside 128 MiB DO isolates).
 */
export class CladefsMemorySnapshotStore {
	readonly cellId: string;
	readonly #handle: CladefsCellHandle;

	private constructor(cellId: string, handle: CladefsCellHandle) {
		this.cellId = cellId;
		this.#handle = handle;
	}

	static async openOrCreate(opts: Omit<OpenCladefsDiskOptions, "sizeBytes">): Promise<CladefsMemorySnapshotStore> {
		ensureCladefsWasmInit(opts.wasm, opts.wasmModule);
		const bridge = isBucketBridge(opts.bucket) ? opts.bucket : createCladefsR2Bridge(opts.bucket);
		const kms =
			opts.kms ??
			(opts.masterKeysText
				? createMasterKeyKmsProxy(opts.wasm, bridge, opts.masterKeysText)
				: null);
		if (!kms) throw new Error("CladefsMemorySnapshotStore requires either `kms` or `masterKeysText`");
		const l1Bytes = opts.l1CacheBytes ?? 4 * 1024 * 1024;

		let handle: CladefsCellHandle;
		try {
			handle = await opts.wasm.openCell(
				bridge,
				kms,
				null,
				opts.cellId,
				"memory",
				opts.holder,
				opts.token,
				l1Bytes,
			);
		} catch (err) {
			const msg = err instanceof Error ? err.message : String(err);
			if (!/no such cell|NoCell|not found/i.test(msg)) throw err;
			handle = await opts.wasm.createCell(
				bridge,
				kms,
				null,
				opts.cellId,
				"memory",
				0,
				opts.holder,
				opts.token,
				l1Bytes,
			);
		}
		return new CladefsMemorySnapshotStore(opts.cellId, handle);
	}

	async save(metadata: unknown, ram: Uint8Array, chunkBytes = 1024 * 1024): Promise<Record<string, unknown>> {
		const metaJson = typeof metadata === "string" ? metadata : JSON.stringify(metadata);
		await this.#handle.beginKernelSnapshot(metaJson, ram.byteLength);
		try {
			for (let off = 0; off < ram.byteLength; off += chunkBytes) {
				const slice = ram.subarray(off, Math.min(off + chunkBytes, ram.byteLength));
				await this.#handle.writeSnapshotChunk(off, slice);
			}
			return JSON.parse(await this.#handle.commitKernelSnapshot());
		} catch (err) {
			await this.#handle.abortKernelSnapshot().catch(() => {});
			throw err;
		}
	}

	async load(chunkBytes = 1024 * 1024): Promise<{ metadata: Record<string, unknown>; ram: Uint8Array } | null> {
		const size = await this.#handle.size();
		if (size === 0) return null;
		const loaded = JSON.parse(await this.#handle.loadKernelSnapshot()) as {
			info: { ramLen: number; [k: string]: unknown };
			metadataJson: string;
		};
		const infoJson = JSON.stringify(loaded.info);
		const ram = new Uint8Array(loaded.info.ramLen);
		for (let off = 0; off < ram.byteLength; off += chunkBytes) {
			const len = Math.min(chunkBytes, ram.byteLength - off);
			const part = await this.#handle.readSnapshotRam(infoJson, off, len);
			ram.set(part, off);
		}
		return { metadata: JSON.parse(loaded.metadataJson), ram };
	}

	async close(): Promise<void> {
		await this.#handle.close();
		this.#handle.free?.();
	}
}
