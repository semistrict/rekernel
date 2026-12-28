// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { createHotbedCommand, type HotbedSessionState } from "../src/hotbed-command.ts";
import type { HostCommandContext } from "../../unkernel/js/core/commands.ts";

const enc = new TextEncoder();
const dec = new TextDecoder();

function makeConnectFrame(flags: number, obj: unknown): Uint8Array {
	const payload = enc.encode(JSON.stringify(obj));
	const out = new Uint8Array(5 + payload.byteLength);
	const dv = new DataView(out.buffer);
	dv.setUint8(0, flags);
	dv.setUint32(1, payload.byteLength, false);
	out.set(payload, 5);
	return out;
}

async function runCmd(
	handler: ReturnType<typeof createHotbedCommand>,
	args: string[],
	env: Record<string, string> = { HOTBED_URL: "https://hotbed.test", HOTBED_TOKEN: "tok-123" },
	cwd = "/home/agent/workspace/rekernel",
): Promise<{ code: number; stdout: string; stderr: string }> {
	const outChunks: Uint8Array[] = [];
	const errChunks: Uint8Array[] = [];
	const ctx: HostCommandContext = {
		name: "hotbed",
		args,
		env,
		cwd,
		pid: 42,
		uid: 1000,
		gid: 1000,
		isTTY: { stdin: false, stdout: false, stderr: false },
		cols: 80,
		rows: 24,
		stdin: new ReadableStream({ start(c) { c.close(); } }),
		stdout: new WritableStream({ write(c) { outChunks.push(c); } }),
		stderr: new WritableStream({ write(c) { errChunks.push(c); } }),
		signal: new AbortController().signal,
	};
	const code = Number(await handler(ctx)) || 0;
	const join = (arr: Uint8Array[]) => arr.map((a) => dec.decode(a)).join("");
	return { code, stdout: join(outChunks), stderr: join(errChunks) };
}

describe("hotbed HostCommand (DO ConnectRPC client)", () => {
	it("starts a session, syncs dirty guest files, runs a command, and streams FollowLog output", async () => {
		let savedSession: HotbedSessionState | null = null;
		const calls: Array<{ path: string; auth: string | null; body: any }> = [];

		const mockFetch: typeof fetch = async (input, init) => {
			const url = new URL(String(input));
			const headers = new Headers(init?.headers);
			const auth = headers.get("Authorization");
			const isStream = headers.get("Content-Type") === "application/connect+json";
			let body: any = {};
			if (isStream && init?.body instanceof Uint8Array) {
				body = JSON.parse(dec.decode(init.body.subarray(5)));
			} else if (typeof init?.body === "string") {
				body = JSON.parse(init.body);
			}
			calls.push({ path: url.pathname, auth, body });

			if (url.pathname === "/hotbed.v1.SessionService/StartSession") {
				return new Response(JSON.stringify({ id: "steady-mallard", project: "rekernel" }), { status: 200 });
			}
			if (url.pathname === "/hotbed.v1.WorkspaceService/CreateWorkspace") {
				return new Response(JSON.stringify({ id: "ws-1" }), { status: 200 });
			}
			if (url.pathname === "/hotbed.v1.WorkspaceService/PutFile") {
				return new Response(JSON.stringify({ path: body.path, sizeBytes: 12 }), { status: 200 });
			}
			if (url.pathname === "/hotbed.v1.WorkspaceService/RunCommand") {
				return new Response(JSON.stringify({ id: "cmd-99" }), { status: 200 });
			}
			if (url.pathname === "/hotbed.v1.WorkspaceService/FollowLog") {
				const f1 = makeConnectFrame(0, { data: btoa("hello from hotbed\n"), nextOffset: "18" });
				const f2 = makeConnectFrame(0, { exitCode: 0 });
				const fEnd = makeConnectFrame(2, {});
				const combined = new Uint8Array(f1.length + f2.length + fEnd.length);
				combined.set(f1, 0);
				combined.set(f2, f1.length);
				combined.set(fEnd, f1.length + f2.length);
				return new Response(combined, { status: 200, headers: { "Content-Type": "application/connect+json" } });
			}
			return new Response(JSON.stringify({ code: "unimplemented", message: url.pathname }), { status: 404 });
		};

		const handler = createHotbedCommand({
			fetch: mockFetch,
			getSession: () => savedSession,
			setSession: (s) => { savedSession = s; },
			guest: {
				async exec(cmd, args) {
					if (cmd === "git" && args[0] === "remote") {
						return { exitCode: 0, stdout: enc.encode("git@github.com:semistrict/rekernel.git\n"), stderr: new Uint8Array() };
					}
					if (cmd === "git" && args[0] === "rev-parse") {
						return { exitCode: 0, stdout: enc.encode("/home/agent/workspace/rekernel\n"), stderr: new Uint8Array() };
					}
					if (cmd === "git" && args[0] === "status") {
						return { exitCode: 0, stdout: enc.encode(" M src/main.zig\0"), stderr: new Uint8Array() };
					}
					return { exitCode: 1, stdout: new Uint8Array(), stderr: new Uint8Array() };
				},
				async readFile(path) {
					if (path === "/home/agent/workspace/rekernel/src/main.zig") return enc.encode("const x = 1;\n");
					return null;
				},
			},
		});

		const r1 = await runCmd(handler, ["session", "start"]);
		assert.equal(r1.code, 0, r1.stderr);
		assert.match(r1.stdout, /steady-mallard/);
		assert.equal(savedSession?.sessionId, "steady-mallard");
		assert.equal(calls[0]!.auth, "Bearer tok-123");
		assert.equal(calls[0]!.body.remote, "github.com/semistrict/rekernel");

		const r2 = await runCmd(handler, ["run", "--", "zig", "build", "test"]);
		assert.equal(r2.code, 0, r2.stderr);
		assert.equal(r2.stdout, "hello from hotbed\n");

		const putCall = calls.find((c) => c.path === "/hotbed.v1.WorkspaceService/PutFile");
		assert.ok(putCall, "expected dirty file sync via PutFile");
		assert.equal(putCall!.body.path, "rekernel/src/main.zig");
		assert.equal(atob(putCall!.body.data), "const x = 1;\n");
	});
});
