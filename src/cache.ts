// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Content-addressed layer cache (.rekernel/cache/) keyed by
// sha256(parent_layer_hash + instruction + input_file_hashes).

import { createHash } from "node:crypto";
import { existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, readlinkSync, renameSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { type LayerDelta, readCpio, writeCpio } from "./cpio.ts";

const CACHE_VERSION = 1;

export interface CachedLayerMeta {
	version: number;
	key: string;
	parentKey: string;
	kind: string;
	instruction: string;
	deletes: string[];
	upsertsCount: number;
	cpioSha256: string;
	createdAt: string;
}

export function sha256Bytes(data: Uint8Array | string): string {
	return createHash("sha256").update(data).digest("hex");
}

/**
 * Length-prefixed SHA-256 over a tuple of strings/bytes to prevent
 * concatenation ambiguities between fields.
 */
export function sha256Tuple(parts: ReadonlyArray<string | Uint8Array>): string {
	const h = createHash("sha256");
	for (const part of parts) {
		const bytes = typeof part === "string" ? Buffer.from(part, "utf8") : part;
		h.update(`${bytes.byteLength}:`);
		h.update(bytes);
		h.update("\0");
	}
	return h.digest("hex");
}

export function computeBaseLayerKey(baseInitrdHash: string, fromSpec: string): string {
	return sha256Tuple([`rekernel-base-v${CACHE_VERSION}`, baseInitrdHash, fromSpec]);
}

export function computeLayerKey(
	parentLayerHash: string,
	instruction: string,
	inputFileHashes: string,
): string {
	return sha256Tuple([`rekernel-layer-v${CACHE_VERSION}`, parentLayerHash, instruction, inputFileHashes]);
}

function hashHostEntry(h: ReturnType<typeof createHash>, hostPath: string, relLabel: string): void {
	const st = lstatSync(hostPath);
	if (st.isDirectory()) {
		h.update(`D:${relLabel}\0`);
		for (const name of readdirSync(hostPath).sort()) {
			hashHostEntry(h, path.join(hostPath, name), `${relLabel}/${name}`);
		}
	} else if (st.isSymbolicLink()) {
		const target = readlinkSync(hostPath);
		h.update(`L:${relLabel}->${target}\0`);
	} else if (st.isFile()) {
		const perms = (st.mode & 0o777) || 0o644;
		const contentHash = sha256Bytes(readFileSync(hostPath));
		h.update(`F:${relLabel}:${perms.toString(8)}:${st.size}:${contentHash}\0`);
	}
}

export function hashCopyInputs(contextDir: string, sources: readonly string[]): string {
	const h = createHash("sha256");
	for (const srcRel of sources) {
		const srcAbs = path.resolve(contextDir, srcRel);
		if (!existsSync(srcAbs)) {
			throw new Error(`COPY source not found: ${srcAbs}`);
		}
		hashHostEntry(h, srcAbs, srcRel);
	}
	return h.digest("hex");
}

export function hashCanonicalEnv(env: Record<string, string>): string {
	const keys = Object.keys(env).sort();
	const parts: string[] = [];
	for (const k of keys) {
		parts.push(`${k}=${env[k] ?? ""}`);
	}
	return sha256Tuple(parts);
}

export class LayerCache {
	readonly cacheDir: string;
	readonly layersDir: string;

	constructor(cacheDir: string) {
		this.cacheDir = path.resolve(cacheDir);
		this.layersDir = path.join(this.cacheDir, "layers");
	}

	layerDir(key: string): string {
		return path.join(this.layersDir, key);
	}

	get(key: string): LayerDelta | undefined {
		const dir = this.layerDir(key);
		const metaPath = path.join(dir, "meta.json");
		const cpioPath = path.join(dir, "layer.cpio");
		if (!existsSync(metaPath) || !existsSync(cpioPath)) return undefined;

		try {
			const meta = JSON.parse(readFileSync(metaPath, "utf8")) as Partial<CachedLayerMeta>;
			if (
				meta.version !== CACHE_VERSION ||
				meta.key !== key ||
				!Array.isArray(meta.deletes) ||
				typeof meta.cpioSha256 !== "string"
			) {
				return undefined;
			}
			const cpioBytes = new Uint8Array(readFileSync(cpioPath));
			if (sha256Bytes(cpioBytes) !== meta.cpioSha256) {
				return undefined;
			}
			const upserts = readCpio(cpioBytes);
			const deletes = meta.deletes.filter((x): x is string => typeof x === "string");
			return { upserts, deletes };
		} catch {
			return undefined;
		}
	}

	put(record: {
		key: string;
		parentKey: string;
		kind: string;
		instruction: string;
		delta: LayerDelta;
	}): void {
		mkdirSync(this.layersDir, { recursive: true });
		const targetDir = this.layerDir(record.key);
		const tmpDir = path.join(
			this.layersDir,
			`.tmp-${record.key.slice(0, 16)}-${process.pid}-${Math.random().toString(36).slice(2, 8)}`,
		);
		mkdirSync(tmpDir, { recursive: true });
		try {
			const cpioBytes = writeCpio(record.delta.upserts);
			const meta: CachedLayerMeta = {
				version: CACHE_VERSION,
				key: record.key,
				parentKey: record.parentKey,
				kind: record.kind,
				instruction: record.instruction,
				deletes: [...record.delta.deletes],
				upsertsCount: record.delta.upserts.length,
				cpioSha256: sha256Bytes(cpioBytes),
				createdAt: new Date().toISOString(),
			};
			writeFileSync(path.join(tmpDir, "layer.cpio"), cpioBytes);
			writeFileSync(path.join(tmpDir, "meta.json"), `${JSON.stringify(meta, null, 2)}\n`, "utf8");

			if (existsSync(targetDir)) {
				rmSync(targetDir, { recursive: true, force: true });
			}
			renameSync(tmpDir, targetDir);
		} catch (err) {
			rmSync(tmpDir, { recursive: true, force: true });
			throw err;
		}
	}
}
