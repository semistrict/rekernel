// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { computeLayerKey, LayerCache, sha256Bytes } from "../src/cache.ts";
import { type CpioEntry, diffRootfs, readCpio, RootfsOverlay, writeCpio } from "../src/cpio.ts";
import { parseRekernelfile } from "../src/dockerfile.ts";
import type { RunExecutionRequest, RunExecutor } from "../src/runner.ts";
import { buildRootfsLayers, sealRekernel } from "../src/seal.ts";

const DEFAULT_PREBUILT_ROOT = "/Users/ramon/.t3/worktrees/unkernel/t3-8a88d87e-b28830f1a697ee77/vendor/build";
const KERNEL_WASM = process.env.REKERNEL_KERNEL ?? path.join(DEFAULT_PREBUILT_ROOT, "kernel-fs-hardened/vmlinux");
const BASE_INITRD = process.env.REKERNEL_INITRD ?? path.join(DEFAULT_PREBUILT_ROOT, "initramfs/base-test.cpio");
const WASM2C_BIN = process.env.REKERNEL_WASM2C ?? path.join(DEFAULT_PREBUILT_ROOT, "wabt/wasm2c");

const HAVE_PREBUILT_KERNEL = existsSync(KERNEL_WASM) && existsSync(BASE_INITRD);
const HAVE_PREBUILT_SEAL = HAVE_PREBUILT_KERNEL && existsSync(WASM2C_BIN);

function makeMinimalBaseInitrd(): Uint8Array {
	return writeCpio([
		{ path: "bin", mode: 0o040755, uid: 0, gid: 0, data: new Uint8Array(0) },
		{ path: "bin/sh", mode: 0o100755, uid: 0, gid: 0, data: new TextEncoder().encode("#!/bin/sh\n") },
		{ path: "dev", mode: 0o040755, uid: 0, gid: 0, data: new Uint8Array(0) },
		{ path: "dev/null", mode: 0o020666, uid: 0, gid: 0, rdevmajor: 1, rdevminor: 3, data: new Uint8Array(0) },
		{ path: "proc", mode: 0o040555, uid: 0, gid: 0, data: new Uint8Array(0) },
		{ path: "sys", mode: 0o040555, uid: 0, gid: 0, data: new Uint8Array(0) },
	]);
}

function buildHardlinkCpio(nameA: string, nameB: string, payload: string): Uint8Array {
	const enc = new TextEncoder();
	const hex8 = (n: number) => (n >>> 0).toString(16).padStart(8, "0");
	const chunks: Uint8Array[] = [];
	const push = (name: string, ino: number, mode: number, nlink: number, data: Uint8Array) => {
		const nameBytes = enc.encode(`${name}\0`);
		const header =
			"070701" +
			hex8(ino) +
			hex8(mode) +
			hex8(0) +
			hex8(0) +
			hex8(nlink) +
			hex8(0) +
			hex8(data.length) +
			hex8(0) +
			hex8(0) +
			hex8(0) +
			hex8(0) +
			hex8(nameBytes.length) +
			hex8(0);
		chunks.push(enc.encode(header), nameBytes);
		const hPad = (4 - ((110 + nameBytes.length) % 4)) % 4;
		if (hPad) chunks.push(new Uint8Array(hPad));
		if (data.length) {
			chunks.push(data);
			const dPad = (4 - (data.length % 4)) % 4;
			if (dPad) chunks.push(new Uint8Array(dPad));
		}
	};
	push(nameA, 42, 0o100644, 2, new Uint8Array(0));
	push(nameB, 42, 0o100644, 2, enc.encode(payload));
	push("TRAILER!!!", 0, 0, 1, new Uint8Array(0));
	const total = chunks.reduce((s, c) => s + c.length, 0);
	const out = new Uint8Array(total);
	let off = 0;
	for (const c of chunks) {
		out.set(c, off);
		off += c.length;
	}
	return out;
}

test("parseRekernelfile preserves ordered ENV, WORKDIR, COPY, and RUN steps", () => {
	const spec = parseRekernelfile(`
		FROM unkernel/fs-hardened
		ENV STAGE=one
		WORKDIR /opt/app
		COPY a.txt ./
		RUN echo first
		WORKDIR sub
		ENV STAGE=two
		COPY b.txt /etc/b.txt
		RUN echo second
	`);
	assert.equal(spec.workdir, "/opt/app/sub");
	assert.deepEqual(spec.steps, [
		{ kind: "env", env: { STAGE: "one" } },
		{ kind: "workdir", dir: "/opt/app" },
		{ kind: "copy", sources: ["a.txt"], dest: "./" },
		{ kind: "run", command: "echo first" },
		{ kind: "workdir", dir: "/opt/app/sub" },
		{ kind: "env", env: { STAGE: "two" } },
		{ kind: "copy", sources: ["b.txt"], dest: "/etc/b.txt" },
		{ kind: "run", command: "echo second" },
	]);
});

test("readCpio reads concatenated archives and backfills SVR4 newc hardlinks", () => {
	const part1 = writeCpio([
		{ path: "./etc/first.txt", mode: 0o100644, uid: 0, gid: 0, data: new TextEncoder().encode("one") },
	]);
	const part2 = buildHardlinkCpio("opt/link-a", "opt/link-b", "shared-body\n");
	const combined = new Uint8Array(part1.length + 16 + part2.length);
	combined.set(part1, 0);
	combined.set(part2, part1.length + 16);

	const entries = readCpio(combined);
	const byPath = new Map(entries.map((e) => [e.path, new TextDecoder().decode(e.data)]));
	assert.equal(byPath.get("etc/first.txt"), "one");
	assert.equal(byPath.get("opt/link-a"), "shared-body\n");
	assert.equal(byPath.get("opt/link-b"), "shared-body\n");
});

test("diffRootfs and applyDelta accurately capture creates, edits, symlinks, modes, and deletes", () => {
	const before = new RootfsOverlay();
	before.loadBase(makeMinimalBaseInitrd());
	before.addFile("/etc/keep.txt", "unchanged", 0o644);
	before.addFile("/etc/modify.txt", "before", 0o644);
	before.addFile("/etc/delete-me.txt", "bye", 0o644);
	before.addFile("/etc/chmod-me.sh", "#!/bin/sh\n", 0o644);
	before.addFile("/opt/was-file", "file", 0o644);

	const after = before.clone();
	after.addFile("/etc/modify.txt", "after", 0o644);
	after.delete("/etc/delete-me.txt");
	after.addFile("/etc/chmod-me.sh", "#!/bin/sh\n", 0o755);
	after.addFile("/etc/created.txt", "hello", 0o600);
	after.addSymlink("/etc/created.link", "/etc/created.txt");
	after.delete("/opt/was-file");
	after.ensureDir("/opt/was-file", 0o040755);
	after.addFile("/opt/was-file/inside.txt", "nested", 0o644);
	// Simulate virtual mount omission in guest export
	after.delete("/dev/null");
	after.delete("/dev");
	after.delete("/proc");
	after.delete("/sys");

	const delta = diffRootfs(before, after, ["dev", "proc", "sys"]);
	assert.deepEqual(delta.deletes, ["etc/delete-me.txt"]);
	const upsertPaths = delta.upserts.map((e) => e.path);
	assert.ok(upsertPaths.includes("etc/modify.txt"));
	assert.ok(upsertPaths.includes("etc/chmod-me.sh"));
	assert.ok(upsertPaths.includes("etc/created.txt"));
	assert.ok(upsertPaths.includes("etc/created.link"));
	assert.ok(upsertPaths.includes("opt/was-file"));
	assert.ok(upsertPaths.includes("opt/was-file/inside.txt"));
	assert.ok(!upsertPaths.includes("etc/keep.txt"));

	const reconstructed = before.clone();
	reconstructed.applyDelta(delta);
	assert.equal(new TextDecoder().decode(reconstructed.get("etc/modify.txt")!.data), "after");
	assert.equal(reconstructed.has("etc/delete-me.txt"), false);
	assert.equal(reconstructed.get("etc/chmod-me.sh")!.mode, 0o100755);
	assert.equal(reconstructed.get("etc/created.txt")!.mode, 0o100600);
	assert.equal(reconstructed.get("etc/created.link")!.mode, 0o120777);
	assert.equal(new TextDecoder().decode(reconstructed.get("etc/created.link")!.data), "/etc/created.txt");
	assert.equal(reconstructed.get("opt/was-file")!.mode, 0o040755);
	assert.equal(new TextDecoder().decode(reconstructed.get("opt/was-file/inside.txt")!.data), "nested");
	// Ignored virtual paths preserved from before
	assert.equal(reconstructed.has("dev/null"), true);
	assert.equal(reconstructed.has("proc"), true);
});

test("LayerCache stores, validates checksums, and invalidates corrupted entries", () => {
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-cache-unit-"));
	try {
		const cache = new LayerCache(path.join(tmp, ".rekernel/cache"));
		const key = computeLayerKey("parent-abc", "RUN echo hi", "inputs-123");
		assert.equal(cache.get(key), undefined);

		const entry: CpioEntry = {
			path: "etc/hello.txt",
			mode: 0o100644,
			uid: 0,
			gid: 0,
			data: new TextEncoder().encode("cached!\n"),
		};
		cache.put({
			key,
			parentKey: "parent-abc",
			kind: "run",
			instruction: "RUN echo hi",
			delta: { upserts: [entry], deletes: ["etc/old.txt"] },
		});

		const loaded = cache.get(key);
		assert.ok(loaded);
		assert.deepEqual(loaded.deletes, ["etc/old.txt"]);
		assert.equal(loaded.upserts.length, 1);
		assert.equal(new TextDecoder().decode(loaded.upserts[0]!.data), "cached!\n");

		// Corrupt layer.cpio on disk -> cache must detect SHA-256 mismatch and miss
		writeFileSync(path.join(cache.layerDir(key), "layer.cpio"), "corrupted");
		assert.equal(cache.get(key), undefined);
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
});

test("buildRootfsLayers caches layers by content hash, invalidates downstream on input change, and honors noCache", async () => {
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-layers-mock-"));
	try {
		const kernelPath = path.join(tmp, "fake-vmlinux");
		const initrdPath = path.join(tmp, "base.cpio");
		writeFileSync(kernelPath, "fake-wasm-kernel-v1");
		writeFileSync(initrdPath, makeMinimalBaseInitrd());
		writeFileSync(path.join(tmp, "input.txt"), "version-1\n");

		const spec = parseRekernelfile(`
			FROM unkernel/fs-hardened
			ENV TAG=alpha
			COPY input.txt /etc/input.txt
			RUN append-tag
		`);

		let execCount = 0;
		const mockRunner: RunExecutor = {
			async executeRun(req: RunExecutionRequest) {
				execCount++;
				const after = req.overlay.clone();
				const cur = new TextDecoder().decode(after.get("etc/input.txt")!.data);
				after.addFile("/etc/output.txt", `${cur}tag=${req.env.TAG}\n`, 0o644);
				return { delta: diffRootfs(req.overlay, after), output: "", elapsedMs: 1 };
			},
		};

		// 1. Cold build -> miss
		const r1 = await buildRootfsLayers({
			spec,
			contextDir: tmp,
			kernelWasm: kernelPath,
			baseInitrd: initrdPath,
			runner: mockRunner,
		});
		assert.equal(execCount, 1);
		assert.equal(r1.runsExecuted, 1);
		assert.equal(r1.cacheHits, 0);
		assert.equal(r1.cacheMisses, 2);
		assert.equal(new TextDecoder().decode(r1.overlay.get("etc/output.txt")!.data), "version-1\ntag=alpha\n");

		// 2. Warm build -> hit (mockRunner NOT called)
		const r2 = await buildRootfsLayers({
			spec,
			contextDir: tmp,
			kernelWasm: kernelPath,
			baseInitrd: initrdPath,
			runner: mockRunner,
		});
		assert.equal(execCount, 1);
		assert.equal(r2.runsExecuted, 0);
		assert.equal(r2.cacheHits, 2);
		assert.equal(r2.cacheMisses, 0);
		assert.equal(sha256Bytes(r2.overlay.toCpio()), sha256Bytes(r1.overlay.toCpio()));

		// 3. --no-cache -> forces re-execution
		const r3 = await buildRootfsLayers({
			spec,
			contextDir: tmp,
			kernelWasm: kernelPath,
			baseInitrd: initrdPath,
			noCache: true,
			runner: mockRunner,
		});
		assert.equal(execCount, 2);
		assert.equal(r3.runsExecuted, 1);
		assert.equal(r3.cacheHits, 0);
		assert.equal(r3.cacheMisses, 2);

		// 4. Modify copied file -> invalidates COPY and downstream RUN
		writeFileSync(path.join(tmp, "input.txt"), "version-2\n");
		const r4 = await buildRootfsLayers({
			spec,
			contextDir: tmp,
			kernelWasm: kernelPath,
			baseInitrd: initrdPath,
			runner: mockRunner,
		});
		assert.equal(execCount, 3);
		assert.equal(r4.runsExecuted, 1);
		assert.equal(r4.cacheMisses, 2);
		assert.equal(new TextDecoder().decode(r4.overlay.get("etc/output.txt")!.data), "version-2\ntag=alpha\n");
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
});

test("real Linux 7.3 RUN execution, delta capture, cache speedup, invalidation, and error handling", {
	skip: !HAVE_PREBUILT_KERNEL && "prebuilt vmlinux/base-test.cpio not found",
}, async () => {
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-real-run-"));
	try {
		writeFileSync(path.join(tmp, "seed.txt"), "seed-v1\n");
		writeFileSync(path.join(tmp, "removable.txt"), "delete-me\n");

		const rekernelfile = `
			FROM unkernel/fs-hardened
			MEMORY 128
			ENV APP_NAME=rekernel-e2e APP_VER=2.0
			WORKDIR /opt/app
			COPY seed.txt /opt/app/seed.txt
			COPY removable.txt /opt/app/removable.txt
			RUN echo "patched-by-run" >> /opt/app/seed.txt && \\
				rm -f /opt/app/removable.txt && \\
				mkdir -p /etc/app /opt/app/empty-dir /usr/local/bin && \\
				printf 'name=%s\\nver=%s\\n' "$APP_NAME" "$APP_VER" > /etc/app/config.ini && \\
				ln -s /etc/app/config.ini /opt/app/current-config && \\
				printf 'top-secret\\n' > /opt/app/secret.dat && \\
				chmod 0750 /opt/app/secret.dat && \\
				printf '#!/bin/sh\\necho "REPORT:$APP_NAME:$APP_VER:$(uname -s)"\\ncat /opt/app/seed.txt\\n' > /usr/local/bin/app-report && \\
				chmod 0755 /usr/local/bin/app-report
			RUN sha256sum /opt/app/seed.txt /etc/app/config.ini > /opt/app/manifest.sha256
			ENTRYPOINT ["/usr/local/bin/app-report"]
		`;
		const spec = parseRekernelfile(rekernelfile);

		// 1. Cold build (cache miss -> executes both RUN steps in Linux 7.3 builder kernel)
		const cold = await buildRootfsLayers({
			spec,
			contextDir: tmp,
			kernelWasm: KERNEL_WASM,
			baseInitrd: BASE_INITRD,
		});
		assert.equal(cold.runsExecuted, 2);
		assert.equal(cold.cacheHits, 0);
		assert.equal(cold.cacheMisses, 4);

		// Verify all filesystem delta effects
		assert.equal(
			new TextDecoder().decode(cold.overlay.get("opt/app/seed.txt")!.data),
			"seed-v1\npatched-by-run\n",
		);
		assert.equal(cold.overlay.has("opt/app/removable.txt"), false);
		assert.equal(
			new TextDecoder().decode(cold.overlay.get("etc/app/config.ini")!.data),
			"name=rekernel-e2e\nver=2.0\n",
		);
		assert.equal(cold.overlay.get("opt/app/current-config")!.mode, 0o120777);
		assert.equal(
			new TextDecoder().decode(cold.overlay.get("opt/app/current-config")!.data),
			"/etc/app/config.ini",
		);
		assert.equal(cold.overlay.get("opt/app/secret.dat")!.mode, 0o100750);
		assert.equal(cold.overlay.get("usr/local/bin/app-report")!.mode, 0o100755);
		assert.equal(cold.overlay.has("opt/app/empty-dir"), true);
		assert.ok(new TextDecoder().decode(cold.overlay.get("opt/app/manifest.sha256")!.data).includes("/opt/app/seed.txt"));
		// Builder helpers must never leak, and virtual /dev/console must stay intact
		assert.equal(cold.overlay.has(".rekernel-run-init"), false);
		assert.equal(cold.overlay.has(".rekernel-run-cmd"), false);
		assert.equal(cold.overlay.has("dev/console"), true);

		// Verify cache files on disk under .rekernel/cache/
		const cacheLayersDir = path.join(tmp, ".rekernel", "cache", "layers");
		for (const rec of cold.layers.filter((l) => l.kind === "copy" || l.kind === "run")) {
			assert.equal(existsSync(path.join(cacheLayersDir, rec.key, "layer.cpio")), true);
			assert.equal(existsSync(path.join(cacheLayersDir, rec.key, "meta.json")), true);
		}

		// 2. Warm build (cache hit -> zero RUN executions, faster, byte-identical initrd)
		const warm = await buildRootfsLayers({
			spec,
			contextDir: tmp,
			kernelWasm: KERNEL_WASM,
			baseInitrd: BASE_INITRD,
		});
		assert.equal(warm.runsExecuted, 0);
		assert.equal(warm.cacheHits, 4);
		assert.equal(warm.cacheMisses, 0);
		assert.equal(sha256Bytes(warm.overlay.toCpio()), sha256Bytes(cold.overlay.toCpio()));
		assert.ok(
			warm.elapsedMs < cold.elapsedMs,
			`expected warm cache (${warm.elapsedMs}ms) to be faster than cold run (${cold.elapsedMs}ms)`,
		);

		// 3. --no-cache forces re-execution of both RUN layers
		const forced = await buildRootfsLayers({
			spec,
			contextDir: tmp,
			kernelWasm: KERNEL_WASM,
			baseInitrd: BASE_INITRD,
			noCache: true,
		});
		assert.equal(forced.runsExecuted, 2);
		assert.equal(forced.cacheHits, 0);
		assert.equal(forced.cacheMisses, 4);

		// 4. Modify seed.txt -> invalidates COPY seed.txt and downstream RUN layers
		writeFileSync(path.join(tmp, "seed.txt"), "seed-v2\n");
		const updated = await buildRootfsLayers({
			spec,
			contextDir: tmp,
			kernelWasm: KERNEL_WASM,
			baseInitrd: BASE_INITRD,
		});
		assert.equal(updated.runsExecuted, 2);
		assert.equal(
			new TextDecoder().decode(updated.overlay.get("opt/app/seed.txt")!.data),
			"seed-v2\npatched-by-run\n",
		);
		assert.notEqual(
			new TextDecoder().decode(updated.overlay.get("opt/app/manifest.sha256")!.data),
			new TextDecoder().decode(cold.overlay.get("opt/app/manifest.sha256")!.data),
		);

		// 5. Failing RUN command throws with exit code and guest output
		const failingSpec = parseRekernelfile(`
			FROM unkernel/fs-hardened
			RUN echo "boom-from-guest" && exit 42
		`);
		await assert.rejects(
			() => buildRootfsLayers({
				spec: failingSpec,
				contextDir: tmp,
				kernelWasm: KERNEL_WASM,
				baseInitrd: BASE_INITRD,
			}),
			(err: Error) => {
				assert.match(err.message, /exit 42/);
				assert.match(err.message, /boom-from-guest/);
				return true;
			},
		);
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
});

test("end-to-end sealRekernel with RUN layers executes RUN outputs under --sandbox", {
	skip: !HAVE_PREBUILT_SEAL && "prebuilt vmlinux/base-test.cpio/wasm2c not found",
}, async () => {
	const tmp = mkdtempSync(path.join(tmpdir(), "rekernel-e2e-seal-"));
	try {
		mkdirSync(path.join(tmp, "ctx"), { recursive: true });
		const ctxDir = path.join(tmp, "ctx");
		writeFileSync(path.join(ctxDir, "greeting.txt"), "copied-base\n");
		writeFileSync(path.join(ctxDir, "obsolete.txt"), "remove-this\n");
		writeFileSync(
			path.join(ctxDir, "Rekernelfile"),
			[
				"FROM unkernel/fs-hardened",
				"MEMORY 128",
				"ENV SERVICE_ID=sandbox-run-e2e",
				"WORKDIR /opt/service",
				"COPY greeting.txt /opt/service/greeting.txt",
				"COPY obsolete.txt /opt/service/obsolete.txt",
				"RUN echo 'augmented-by-run' >> /opt/service/greeting.txt && rm -f /opt/service/obsolete.txt",
				"RUN mkdir -p /etc/service && echo 'mode=sealed' > /etc/service/app.conf && ln -s /etc/service/app.conf /opt/service/conf.link",
				"RUN mkdir -p /usr/local/bin && printf '#!/bin/sh\\necho \"SVC=$SERVICE_ID\"\\ncat /opt/service/greeting.txt\\ncat /opt/service/conf.link\\n' > /usr/local/bin/run-check && chmod 0755 /usr/local/bin/run-check",
				'ENTRYPOINT ["/usr/local/bin/run-check"]',
				"",
			].join("\n"),
		);

		const outBin = path.join(tmp, "service-box");
		const sealed = await sealRekernel({
			contextDir: ctxDir,
			output: outBin,
			kernelWasm: KERNEL_WASM,
			baseInitrd: BASE_INITRD,
			wasm2c: WASM2C_BIN,
			opt: "O1",
		});
		assert.equal(sealed.runsExecuted, 3);
		assert.equal(sealed.cacheMisses, 5);
		assert.equal(sealed.cacheHits, 0);
		assert.equal(existsSync(outBin), true);

		// Run default ENTRYPOINT under --sandbox (Seatbelt on macOS / seccomp on Linux)
		const defaultOut = execFileSync(outBin, ["--sandbox"], { encoding: "utf8" });
		assert.match(defaultOut, /SVC=sandbox-run-e2e/);
		assert.match(defaultOut, /copied-base/);
		assert.match(defaultOut, /augmented-by-run/);
		assert.match(defaultOut, /mode=sealed/);

		// Run multicall subcommand under --sandbox verifying deletion, symlink target, and WORKDIR
		const subOut = execFileSync(
			outBin,
			[
				"--sandbox",
				"--",
				"sh",
				"-c",
				'pwd && test ! -e /opt/service/obsolete.txt && echo DELETED_OK && readlink /opt/service/conf.link',
			],
			{ encoding: "utf8" },
		);
		assert.match(subOut, /\/opt\/service/);
		assert.match(subOut, /DELETED_OK/);
		assert.match(subOut, /\/etc\/service\/app\.conf/);
	} finally {
		rmSync(tmp, { recursive: true, force: true });
	}
});
