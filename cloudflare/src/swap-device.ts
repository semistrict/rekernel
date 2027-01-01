// SPDX-License-Identifier: MIT
// The guest's swap disk, in a Durable Object's SQLite.
//
// The isolate's memory is small and its SQLite is large, near and synchronous. The guest's kernel compresses pages
// that are seldom used (zswap) and writes here what it has no room for then. Nothing of it means anything to the next
// boot, so it has a table of its own, which starts out empty, and is never a part of what goes to R2.

import { F_DISCARD, type BlockDevice } from "../../unkernel/js/core/block.ts";
import { BLOCK_SIZE, type SqlStorageLike } from "./block-device.ts";
import { release } from "./buffers.ts";

const TABLE = "rk_swap";
const ZERO = new Uint8Array(BLOCK_SIZE);

export interface SqliteSwapDeviceOptions {
	sql: SqlStorageLike;
	/** How much the guest can swap out, in bytes: a multiple of 4096. Only what it does takes space. */
	size: number;
}

/** A disk for the `swap` option of `WorkerLinuxVm`. The kernel reads and writes whole pages of it. */
export class SqliteSwapDevice implements BlockDevice {
	readonly size: number;
	readonly blockSize = BLOCK_SIZE;
	readonly flags = F_DISCARD;
	readonly #sql: SqlStorageLike;
	/** The page that is being written: SQLite copies it. */
	readonly #written = new Uint8Array(BLOCK_SIZE);

	constructor({ sql, size }: SqliteSwapDeviceOptions) {
		if (!Number.isSafeInteger(size) || size <= 0 || size % BLOCK_SIZE !== 0) {
			throw new RangeError(`the size of swap must be a positive multiple of ${BLOCK_SIZE}, got ${size}`);
		}
		this.size = size;
		this.#sql = sql;
		sql.exec(`DROP TABLE IF EXISTS ${TABLE}`);
		sql.exec(`CREATE TABLE ${TABLE} (blk INTEGER PRIMARY KEY, data BLOB NOT NULL)`);
	}

	read(off: number, views: Uint8Array[]): void {
		const pages = pagesOf(off, views);
		const first = off / BLOCK_SIZE;
		const rows = this.#sql
			.exec<{ blk: number; data: ArrayBuffer | Uint8Array }>(
				`SELECT blk, data FROM ${TABLE} WHERE blk >= ? AND blk < ?`,
				first,
				first + pages.length,
			)
			.toArray();
		const stored = new Map(rows.map(({ blk, data }) => [blk, data instanceof Uint8Array ? data : new Uint8Array(data)]));
		for (const [i, page] of pages.entries()) page.set(stored.get(first + i) ?? ZERO);
		for (const page of stored.values()) release(page);
	}

	write(off: number, views: Uint8Array[]): void {
		for (const [i, page] of pagesOf(off, views).entries()) {
			// A copy, for the guest's memory is shared with it.
			this.#written.set(page);
			this.#sql.exec(`INSERT OR REPLACE INTO ${TABLE} (blk, data) VALUES (?, ?)`, off / BLOCK_SIZE + i, this.#written);
		}
	}

	/** What the guest has no use for any more. It discards all of the disk when it starts to use it. */
	discard(off: number, len: number): void {
		this.#sql.exec(
			`DELETE FROM ${TABLE} WHERE blk >= ? AND blk < ?`,
			Math.ceil(off / BLOCK_SIZE),
			Math.floor((off + len) / BLOCK_SIZE),
		);
	}
}

/** The pages that the views are made of. */
function pagesOf(off: number, views: readonly Uint8Array[]): Uint8Array[] {
	const pages: Uint8Array[] = [];
	for (const view of views) {
		for (let at = 0; at < view.byteLength; at += BLOCK_SIZE) pages.push(view.subarray(at, at + BLOCK_SIZE));
	}
	if (off % BLOCK_SIZE !== 0 || pages.some((page) => page.byteLength !== BLOCK_SIZE)) {
		throw new RangeError(`not whole pages of swap: ${off}`);
	}
	return pages;
}
