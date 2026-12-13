// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors

import assert from "node:assert/strict";
import test from "node:test";
import { readCpio, RootfsOverlay, writeCpio } from "../src/cpio.ts";
import { parseRekernelfile } from "../src/dockerfile.ts";

test("parseRekernelfile parses FROM, MEMORY, ENV, COPY, RUN, PROFILE, ENTRYPOINT, CMD", () => {
	const spec = parseRekernelfile(`
		# comment
		FROM unkernel/fs-hardened
		MEMORY 256MiB
		ENV FOO=bar BAZ="hello world"
		ENV SINGLE value with spaces
		COPY scripts/ /usr/local/bin/
		RUN apk add --no-cache \\
		    sqlite
		PROFILE sqlite3 :memory: "select 1"
		ENTRYPOINT ["/usr/bin/sqlite3"]
		CMD [":memory:"]
	`);
	assert.equal(spec.from, "unkernel/fs-hardened");
	assert.equal(spec.memoryMiB, 256);
	assert.deepEqual(spec.env, { FOO: "bar", BAZ: "hello world", SINGLE: "value with spaces" });
	assert.deepEqual(spec.copies, [{ sources: ["scripts/"], dest: "/usr/local/bin/" }]);
	assert.deepEqual(spec.runs, ["apk add --no-cache sqlite"]);
	assert.equal(spec.profile, 'sqlite3 :memory: "select 1"');
	assert.deepEqual(spec.entrypoint, ["/usr/bin/sqlite3"]);
	assert.deepEqual(spec.cmd, [":memory:"]);
});

test("RootfsOverlay round-trips and overlays files cleanly in SVR4 newc cpio", () => {
	const base = writeCpio([
		{ path: "bin", mode: 0o040755, uid: 0, gid: 0, data: new Uint8Array(0) },
		{ path: "bin/a", mode: 0o100755, uid: 0, gid: 0, data: new TextEncoder().encode("old") },
	]);
	const overlay = new RootfsOverlay();
	overlay.loadBase(base);
	overlay.addFile("/bin/a", "new", 0o755);
	overlay.addFile("/etc/hello", "world\n", 0o644);

	const entries = readCpio(overlay.toCpio());
	const map = new Map(entries.map((e) => [e.path, new TextDecoder().decode(e.data)]));
	assert.equal(map.get("bin/a"), "new");
	assert.equal(map.get("etc/hello"), "world\n");
	assert.ok(entries.some((e) => e.path === "etc" && (e.mode & 0o170000) === 0o040000));
});
