// SPDX-License-Identifier: MIT
// git clones and fetches through the host's `git-remote-https`, from a server that is git's own.

import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import type { AddressInfo } from "node:net";
import os from "node:os";
import path from "node:path";
import { Readable, Writable } from "node:stream";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

import type { HostCommandContext } from "../../unkernel/js/core/commands.ts";
import { createGitRemoteCommand } from "../src/git-remote-command.ts";

const self = fileURLToPath(import.meta.url);

/** As git's helper (`git-remote-hosted`, below), this file runs the command on the process's own streams. */
if (process.env.GIT_REMOTE_HELPER) {
	const command = createGitRemoteCommand({ authorize: () => ({ Authorization: "Bearer secret" }) });
	const context = {
		name: "git-remote-https",
		args: process.argv.slice(2),
		stdin: Readable.toWeb(process.stdin),
		stdout: Writable.toWeb(process.stdout),
		stderr: Writable.toWeb(process.stderr),
		signal: new AbortController().signal,
	} as unknown as HostCommandContext;
	try {
		process.exit(Number(await command(context)));
	} catch (error) {
		process.stderr.write(`${error}\n`);
		process.exit(1);
	}
}

const run = promisify(execFile);
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "git-remote-command-"));
const upstream = path.join(dir, "upstream");
const env = {
	...process.env,
	PATH: `${dir}:${process.env.PATH}`,
	GIT_CONFIG_GLOBAL: "/dev/null",
	GIT_CONFIG_SYSTEM: "/dev/null",
	GIT_AUTHOR_NAME: "t",
	GIT_AUTHOR_EMAIL: "t@example.com",
	GIT_COMMITTER_NAME: "t",
	GIT_COMMITTER_EMAIL: "t@example.com",
};
const git = async (...args: string[]) => (await run("git", args, { env })).stdout.trim();
let server: http.Server;
let url: string;

async function commit(name: string, contents: string | Buffer): Promise<string> {
	fs.writeFileSync(path.join(upstream, name), contents);
	await git("-C", upstream, "add", name);
	await git("-C", upstream, "commit", "-qm", name);
	return git("-C", upstream, "rev-parse", "HEAD");
}

before(async () => {
	fs.writeFileSync(
		path.join(dir, "git-remote-hosted"),
		`#!/bin/sh\nGIT_REMOTE_HELPER=1 exec "${process.execPath}" --experimental-strip-types "${self}" "$@"\n`,
		{ mode: 0o755 },
	);
	await git("init", "-q", "-b", "main", upstream);
	await commit("one", "1\n");
	server = http.createServer((req, res) => {
		if (req.headers.authorization !== "Bearer secret") return void res.writeHead(401).end();
		const { pathname, search } = new URL(req.url!, "http://localhost");
		if (pathname.startsWith("/moved/")) {
			return void res.writeHead(301, { Location: `/upstream/${pathname.slice("/moved/".length)}${search}` }).end();
		}
		const cgi = spawn("git", ["http-backend"], {
			env: {
				...env,
				GIT_PROJECT_ROOT: dir,
				GIT_HTTP_EXPORT_ALL: "1",
				GIT_PROTOCOL: String(req.headers["git-protocol"] ?? ""),
				PATH_INFO: pathname,
				QUERY_STRING: search.slice(1),
				REQUEST_METHOD: req.method,
				CONTENT_TYPE: req.headers["content-type"] ?? "",
			},
		});
		req.pipe(cgi.stdin);
		const chunks: Buffer[] = [];
		cgi.stdout.on("data", (chunk) => chunks.push(chunk));
		cgi.on("close", () => {
			const answer = Buffer.concat(chunks);
			const end = answer.indexOf("\r\n\r\n");
			for (const line of answer.subarray(0, end).toString().split("\r\n")) {
				const [name, value] = line.split(": ") as [string, string];
				if (name === "Status") res.statusCode = Number.parseInt(value, 10);
				else res.setHeader(name, value);
			}
			res.end(answer.subarray(end + 4));
		});
	});
	await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
	url = `hosted::http://127.0.0.1:${(server.address() as AddressInfo).port}/upstream/.git`;
});

after(() => {
	server.close();
	fs.rmSync(dir, { recursive: true, force: true });
});

test("a shallow clone, and a fetch of what is new since", async () => {
	const clone = path.join(dir, "clone");
	await git("clone", "-q", "--depth", "1", url, clone);
	assert.equal(fs.readFileSync(path.join(clone, "one"), "utf8"), "1\n");

	// More than one packet and one chunk of a stream.
	const big = Buffer.from(Array.from({ length: 300_000 }, (_, i) => (i * 7919) % 251));
	const head = await commit("big", big);
	await git("-C", clone, "fetch", "-q", "--depth", "1", "origin", "main");
	assert.equal(await git("-C", clone, "rev-parse", "FETCH_HEAD"), head);
	await git("-C", clone, "reset", "-q", "--hard", "FETCH_HEAD");
	assert.deepEqual(fs.readFileSync(path.join(clone, "big")), big);
	await git("-C", clone, "fsck", "--strict");
});

test("ls-remote", async () => {
	assert.equal((await git("ls-remote", url, "main")).split("\t")[0], await git("-C", upstream, "rev-parse", "main"));
});

test("a repository that has moved", async () => {
	const clone = path.join(dir, "moved-clone");
	await git("clone", "-q", "--depth", "1", url.replace("upstream", "moved"), clone);
	assert.equal(await git("-C", clone, "rev-parse", "HEAD"), await git("-C", upstream, "rev-parse", "main"));
});

test("git reports what the server answers", async () => {
	await assert.rejects(git("ls-remote", url.replace("upstream", "missing")), /answered 404/);
});
