// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { createCurlCommand } from "../src/curl-command.ts";

function makeReq(args: string[], cwd = "/home/agent/workspace") {
	const out: Uint8Array[] = [];
	const err: Uint8Array[] = [];
	const dec = new TextDecoder();
	return {
		req: {
			args,
			cwd,
			env: {},
			stdin: new ReadableStream<Uint8Array>({ start(c) { c.close(); } }),
			stdout: { write: async (chunk: Uint8Array) => { out.push(chunk.slice()); } },
			stderr: { write: async (chunk: Uint8Array) => { err.push(chunk.slice()); } },
			signal: new AbortController().signal,
		},
		stdout: () => out.map((b) => dec.decode(b)).join(""),
		stderr: () => err.map((b) => dec.decode(b)).join(""),
	};
}

describe("createCurlCommand", () => {
	it("fetches GET/POST requests with headers, redirects, -w, and -o file output", async () => {
		const calls: Array<{ url: string; method: string; headers: Record<string, string>; body?: string; redirect?: string }> = [];
		const written = new Map<string, Uint8Array>();

		const cmd = createCurlCommand({
			fetch: async (input, init) => {
				const h: Record<string, string> = {};
				new Headers(init?.headers).forEach((v, k) => { h[k] = v; });
				calls.push({
					url: String(input),
					method: init?.method ?? "GET",
					headers: h,
					body: typeof init?.body === "string" ? init.body : undefined,
					redirect: init?.redirect,
				});
				if (String(input).includes("/fail")) {
					return new Response("not found", { status: 404, statusText: "Not Found" });
				}
				return new Response("hello world", {
					status: 200,
					statusText: "OK",
					headers: { "content-type": "text/plain" },
				});
			},
			writeFile: async (path, data) => {
				written.set(path, data.slice());
			},
		});

		const r1 = makeReq(["-fsSL", "-H", "X-Test: 1", "https://example.com/ok"]);
		assert.equal(await cmd(r1.req as never), 0);
		assert.equal(r1.stdout(), "hello world");
		assert.equal(calls[0]?.method, "GET");
		assert.equal(calls[0]?.headers["x-test"], "1");
		assert.equal(calls[0]?.redirect, "follow");

		const r2 = makeReq(["-s", "-X", "POST", "-d", "a=1", "-o", "out.txt", "-w", "%{http_code}", "https://example.com/post"]);
		assert.equal(await cmd(r2.req as never), 0);
		assert.equal(r2.stdout(), "200");
		assert.equal(new TextDecoder().decode(written.get("/home/agent/workspace/out.txt")), "hello world");
		assert.equal(calls[1]?.method, "POST");
		assert.equal(calls[1]?.body, "a=1");

		const r3 = makeReq(["-fsS", "https://example.com/fail"]);
		assert.equal(await cmd(r3.req as never), 22);
		assert.match(r3.stderr(), /404/);
	});
});
