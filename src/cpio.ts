// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Reproducible SVR4 newc CPIO archive reader, overlay merger, and writer.

import { lstatSync, readdirSync, readFileSync, readlinkSync } from "node:fs";
import path from "node:path";
import { gunzipSync } from "node:zlib";

export interface CpioEntry {
	path: string;
	mode: number;
	uid: number;
	gid: number;
	rdevmajor?: number;
	rdevminor?: number;
	data: Uint8Array;
}

const enc = new TextEncoder();
const dec = new TextDecoder();

function align4(n: number): number {
	return (n + 3) & ~3;
}

function hex8(n: number): string {
	return (n >>> 0).toString(16).padStart(8, "0");
}

function readHex8(buf: Uint8Array, off: number): number {
	return Number.parseInt(dec.decode(buf.subarray(off, off + 8)), 16) >>> 0;
}

export function isGzip(buf: Uint8Array): boolean {
	return buf.length >= 2 && buf[0] === 0x1f && buf[1] === 0x8b;
}

export function normalizeCpioPath(p: string): string {
	const cleaned = p.replace(/^\/+/, "").replace(/\/+/g, "/").replace(/\/$/, "");
	return cleaned;
}

export function readCpio(raw: Uint8Array): CpioEntry[] {
	const buf = isGzip(raw) ? new Uint8Array(gunzipSync(raw)) : raw;
	const entries: CpioEntry[] = [];
	let off = 0;

	while (off + 110 <= buf.length) {
		const magic = dec.decode(buf.subarray(off, off + 6));
		if (magic !== "070701" && magic !== "070702") {
			// Skip zero padding between concatenated cpio archives
			if (buf[off] === 0) {
				off = align4(off + 1);
				continue;
			}
			throw new Error(`cpio: invalid magic "${magic}" at offset ${off}`);
		}
		const mode = readHex8(buf, off + 14);
		const uid = readHex8(buf, off + 22);
		const gid = readHex8(buf, off + 30);
		const filesize = readHex8(buf, off + 54);
		const rdevmajor = readHex8(buf, off + 78);
		const rdevminor = readHex8(buf, off + 86);
		const namesize = readHex8(buf, off + 94);

		const nameStart = off + 110;
		const nameEnd = nameStart + namesize;
		const name = dec.decode(buf.subarray(nameStart, nameEnd > nameStart && buf[nameEnd - 1] === 0 ? nameEnd - 1 : nameEnd));
		const dataStart = align4(nameEnd);
		const dataEnd = dataStart + filesize;
		off = align4(dataEnd);

		if (name === "TRAILER!!!") break;
		const norm = normalizeCpioPath(name);
		if (!norm || norm === ".") continue;
		entries.push({
			path: norm,
			mode,
			uid,
			gid,
			rdevmajor,
			rdevminor,
			data: buf.slice(dataStart, dataEnd),
		});
	}

	return entries;
}

export function writeCpio(entries: Iterable<CpioEntry>): Uint8Array {
	const chunks: Uint8Array[] = [];
	let ino = 1;

	const push = (name: string, mode: number, uid: number, gid: number, rdevmajor: number, rdevminor: number, data: Uint8Array) => {
		const nameBytes = enc.encode(`${name}\0`);
		const header =
			"070701" +
			hex8(ino++) +
			hex8(mode) +
			hex8(uid) +
			hex8(gid) +
			hex8(1) + // nlink
			hex8(0) + // mtime (reproducible)
			hex8(data.length) +
			hex8(0) + // devmajor
			hex8(0) + // devminor
			hex8(rdevmajor) +
			hex8(rdevminor) +
			hex8(nameBytes.length) +
			hex8(0); // check
		chunks.push(enc.encode(header), nameBytes);
		const hPad = (4 - ((110 + nameBytes.length) % 4)) % 4;
		if (hPad) chunks.push(new Uint8Array(hPad));
		if (data.length) {
			chunks.push(data);
			const dPad = (4 - (data.length % 4)) % 4;
			if (dPad) chunks.push(new Uint8Array(dPad));
		}
	};

	for (const e of entries) {
		push(e.path, e.mode, e.uid, e.gid, e.rdevmajor ?? 0, e.rdevminor ?? 0, e.data);
	}
	push("TRAILER!!!", 0, 0, 0, 0, 0, new Uint8Array(0));

	let total = 0;
	for (const c of chunks) total += c.length;
	const out = new Uint8Array(total);
	let pos = 0;
	for (const c of chunks) {
		out.set(c, pos);
		pos += c.length;
	}
	return out;
}

export class RootfsOverlay {
	#entries = new Map<string, CpioEntry>();

	loadBase(cpioBytes: Uint8Array): void {
		for (const e of readCpio(cpioBytes)) {
			this.#entries.set(e.path, e);
		}
	}

	ensureDir(dirPath: string, mode = 0o040755): void {
		const norm = normalizeCpioPath(dirPath);
		if (!norm) return;
		const parts = norm.split("/");
		let cur = "";
		for (const part of parts) {
			cur = cur ? `${cur}/${part}` : part;
			if (!this.#entries.has(cur)) {
				this.#entries.set(cur, { path: cur, mode, uid: 0, gid: 0, data: new Uint8Array(0) });
			}
		}
	}

	addFile(guestPath: string, data: Uint8Array | string, perms = 0o644): void {
		const norm = normalizeCpioPath(guestPath);
		const parent = path.posix.dirname(norm);
		if (parent && parent !== ".") this.ensureDir(parent);
		const bytes = typeof data === "string" ? enc.encode(data) : data;
		this.#entries.set(norm, {
			path: norm,
			mode: 0o100000 | (perms & 0o7777),
			uid: 0,
			gid: 0,
			data: bytes,
		});
	}

	copyHostPath(hostPath: string, guestDest: string): void {
		const st = lstatSync(hostPath);
		const destIsDir = guestDest.endsWith("/");
		if (st.isDirectory()) {
			const baseGuest = normalizeCpioPath(guestDest);
			this.ensureDir(baseGuest);
			for (const name of readdirSync(hostPath).sort()) {
				const childHost = path.join(hostPath, name);
				const childGuest = baseGuest ? `${baseGuest}/${name}` : name;
				this.copyHostPath(childHost, childGuest);
			}
		} else if (st.isSymbolicLink()) {
			const target = readlinkSync(hostPath);
			const norm = normalizeCpioPath(destIsDir ? `${guestDest}/${path.basename(hostPath)}` : guestDest);
			const parent = path.posix.dirname(norm);
			if (parent && parent !== ".") this.ensureDir(parent);
			this.#entries.set(norm, {
				path: norm,
				mode: 0o120777,
				uid: 0,
				gid: 0,
				data: enc.encode(target),
			});
		} else if (st.isFile()) {
			const targetGuest = destIsDir ? `${guestDest}/${path.basename(hostPath)}` : guestDest;
			const perms = (st.mode & 0o777) || 0o644;
			this.addFile(targetGuest, new Uint8Array(readFileSync(hostPath)), perms);
		}
	}

	toCpio(): Uint8Array {
		const sorted = [...this.#entries.values()].sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
		return writeCpio(sorted);
	}

	get size(): number {
		return this.#entries.size;
	}
}
