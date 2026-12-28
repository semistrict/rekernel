// SPDX-License-Identifier: MIT
// Full `hotbed` CLI client exposed inside Linux as a `HostCommand` (unkernel commands.ts / vsock 1020).
//
// Inside Linux, `/run/kw/bin/hotbed` is a normal process (works in real bash pipes, scripts,
// subshells, PTYs) with ~0 Wasm size cost. In the Durable Object, this handler speaks
// Hotbed's native ConnectRPC JSON protocol over Cloudflare `fetch()` (unary + server-streaming)
// and syncs dirty workspace files directly from the guest checkout before `hotbed run`.

import type { HostCommand, HostCommandContext } from "../../unkernel/js/core/commands.ts";

export interface HotbedSessionState {
	sessionId: string;
	project: string;
	workspaceId?: string;
}

export interface HotbedGuestBridge {
	/** Run a helper command inside the Linux guest (e.g., `git` for remote/dirty-file discovery). */
	exec(cmd: string, args: string[], opts?: { cwd?: string }): Promise<{ exitCode: number; stdout: Uint8Array; stderr: Uint8Array }>;
	/** Read a file from the Linux guest workspace for `hotbed run` local sync. */
	readFile(path: string): Promise<Uint8Array | null>;
}

export interface HotbedCommandOptions {
	/** Base URL of the Hotbed controller (pins endpoint when set; default https://hotbed.semistrict.com). */
	baseUrl?: string;
	/** Host-owned bearer token provider. Never sent to a guest-supplied HOTBED_URL override. */
	getToken?: () => string | null | undefined | Promise<string | null | undefined>;
	/** Optional persistent session store (e.g. DO SQLite). Defaults to in-memory per DO instance. */
	getSession?: () => HotbedSessionState | null | Promise<HotbedSessionState | null>;
	setSession?: (state: HotbedSessionState | null) => void | Promise<void>;
	/** Guest bridge used by `hotbed session start` / `hotbed run` to inspect git remote and sync dirty files. */
	guest?: HotbedGuestBridge;
	/** Optional custom fetch (for tests). */
	fetch?: typeof globalThis.fetch;
}

export interface ConnectErrorBody {
	code?: string;
	message?: string;
}

const enc = new TextEncoder();
const dec = new TextDecoder();

/** Lightweight ConnectRPC JSON client (unary + server-streaming) with zero Node dependencies. */
export class HotbedRpcClient {
	readonly #baseUrl: string;
	readonly #token: string | null;
	readonly #fetch: typeof globalThis.fetch;

	constructor(baseUrl: string, token: string | null, fetchFn: typeof globalThis.fetch = globalThis.fetch.bind(globalThis)) {
		this.#baseUrl = baseUrl.replace(/\/+$/, "");
		this.#token = token?.trim() || null;
		this.#fetch = fetchFn;
	}

	#headers(streaming: boolean): Headers {
		const h = new Headers();
		h.set("Content-Type", streaming ? "application/connect+json" : "application/json");
		h.set("Connect-Protocol-Version", "1");
		if (this.#token) h.set("Authorization", `Bearer ${this.#token}`);
		return h;
	}

	async unary<T = Record<string, unknown>>(
		service: string,
		method: string,
		body: Record<string, unknown> = {},
		signal?: AbortSignal,
	): Promise<T> {
		const svc = service.includes(".") ? service : `hotbed.v1.${service}`;
		const res = await this.#fetch(`${this.#baseUrl}/${svc}/${method}`, {
			method: "POST",
			headers: this.#headers(false),
			body: JSON.stringify(body),
			signal,
		});
		const text = await res.text();
		let parsed: unknown = {};
		if (text.trim()) {
			try {
				parsed = JSON.parse(text);
			} catch {
				if (!res.ok) throw new Error(`HTTP ${res.status}: ${text.slice(0, 300)}`);
				throw new Error(`invalid JSON from ${svc}/${method}`);
			}
		}
		if (!res.ok) {
			const err = parsed as ConnectErrorBody;
			throw new Error(`${err.code ?? `HTTP ${res.status}`}: ${err.message ?? text.slice(0, 300)}`);
		}
		return parsed as T;
	}

	async *serverStream<T = Record<string, unknown>>(
		service: string,
		method: string,
		body: Record<string, unknown> = {},
		signal?: AbortSignal,
	): AsyncGenerator<T> {
		const svc = service.includes(".") ? service : `hotbed.v1.${service}`;
		const payload = enc.encode(JSON.stringify(body));
		const frame = new Uint8Array(5 + payload.byteLength);
		const dv = new DataView(frame.buffer);
		dv.setUint8(0, 0); // uncompressed data frame
		dv.setUint32(1, payload.byteLength, false);
		frame.set(payload, 5);

		const res = await this.#fetch(`${this.#baseUrl}/${svc}/${method}`, {
			method: "POST",
			headers: this.#headers(true),
			body: frame,
			signal,
		});
		if (!res.ok || !res.body) {
			const text = await res.text().catch(() => "");
			throw new Error(`stream ${svc}/${method} failed (HTTP ${res.status}): ${text.slice(0, 300)}`);
		}

		const reader = res.body.getReader();
		let buf = new Uint8Array(0);
		let sawEndOfStream = false;
		try {
			for (;;) {
				const { done, value } = await reader.read();
				if (value && value.byteLength > 0) {
					const merged = new Uint8Array(buf.byteLength + value.byteLength);
					merged.set(buf, 0);
					merged.set(value, buf.byteLength);
					buf = merged;
				}
				while (buf.byteLength >= 5) {
					const header = new DataView(buf.buffer, buf.byteOffset, 5);
					const flags = header.getUint8(0);
					const len = header.getUint32(1, false);
					if (buf.byteLength < 5 + len) break;
					const msgBytes = buf.subarray(5, 5 + len);
					buf = buf.subarray(5 + len);
					const jsonText = dec.decode(msgBytes);
					const obj = jsonText.trim() ? JSON.parse(jsonText) : {};
					// End-of-stream envelope has bit 1 (0x02) set
					if ((flags & 0x02) !== 0) {
						sawEndOfStream = true;
						const end = obj as { error?: ConnectErrorBody };
						if (end.error) {
							throw new Error(`${end.error.code ?? "stream_error"}: ${end.error.message ?? "stream ended with error"}`);
						}
						return;
					}
					yield obj as T;
				}
				if (done) break;
			}
			if (buf.byteLength > 0) {
				throw new Error(`stream ${svc}/${method} truncated (${buf.byteLength} trailing bytes)`);
			}
			if (!sawEndOfStream) {
				throw new Error(`stream ${svc}/${method} ended without Connect end-of-stream frame`);
			}
		} finally {
			reader.releaseLock();
		}
	}
}

function base64Encode(bytes: Uint8Array): string {
	let bin = "";
	const chunk = 0x8000;
	for (let i = 0; i < bytes.length; i += chunk) {
		bin += String.fromCharCode(...bytes.subarray(i, i + chunk));
	}
	return btoa(bin);
}

function base64Decode(b64: string): Uint8Array {
	const bin = atob(b64);
	const out = new Uint8Array(bin.length);
	for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
	return out;
}

async function writeText(stream: WritableStream<Uint8Array>, text: string): Promise<void> {
	const writer = stream.getWriter();
	try {
		await writer.write(enc.encode(text));
	} finally {
		writer.releaseLock();
	}
}

async function writeBytes(stream: WritableStream<Uint8Array>, bytes: Uint8Array): Promise<void> {
	const writer = stream.getWriter();
	try {
		await writer.write(bytes);
	} finally {
		writer.releaseLock();
	}
}

function normalizeGitRemote(raw: string): string {
	const s = raw.trim().replace(/\.git$/, "");
	const ssh = /^git@([^:]+):(.+)$/.exec(s);
	if (ssh) return `${ssh[1]}/${ssh[2]}`;
	try {
		const u = new URL(s);
		return `${u.host}${u.pathname}`.replace(/\/+$/, "");
	} catch {
		return s;
	}
}

interface ParseFlagsOptions {
	/** Flag names (without leading dashes) that never take a separate following argument. */
	boolFlags?: ReadonlySet<string>;
	/** Stop parsing flags at the first non-flag positional token (keeping it and all remaining args as positionals). */
	stopAtPositional?: boolean;
}

function parseFlags(args: readonly string[], opts?: ParseFlagsOptions): {
	flags: Map<string, string[]>;
	positionals: string[];
	passthrough: string[];
} {
	const flags = new Map<string, string[]>();
	const positionals: string[] = [];
	const passthrough: string[] = [];
	const boolFlags = opts?.boolFlags;
	const stopAtPositional = !!opts?.stopAtPositional;
	const addFlag = (k: string, v: string) => {
		const list = flags.get(k) ?? [];
		list.push(v);
		flags.set(k, list);
	};
	for (let i = 0; i < args.length; i++) {
		const a = args[i]!;
		if (a === "--") {
			passthrough.push(...args.slice(i + 1));
			break;
		}
		if (a.startsWith("--")) {
			const eq = a.indexOf("=");
			if (eq >= 0) {
				addFlag(a.slice(2, eq), a.slice(eq + 1));
			} else {
				const key = a.slice(2);
				if (boolFlags?.has(key)) {
					addFlag(key, "true");
				} else {
					const next = args[i + 1];
					if (next !== undefined && !next.startsWith("-")) {
						addFlag(key, next);
						i++;
					} else {
						addFlag(key, "true");
					}
				}
			}
		} else if (a.startsWith("-") && a.length === 2) {
			const key = a.slice(1);
			if (boolFlags?.has(key)) {
				addFlag(key, "true");
			} else {
				const next = args[i + 1];
				if (next !== undefined && !next.startsWith("-")) {
					addFlag(key, next);
					i++;
				} else {
					addFlag(key, "true");
				}
			}
		} else {
			if (stopAtPositional) {
				positionals.push(...args.slice(i));
				break;
			}
			positionals.push(a);
		}
	}
	return { flags, positionals, passthrough };
}

const getFlag = (flags: Map<string, string[]>, ...names: string[]): string | undefined => {
	for (const n of names) {
		const v = flags.get(n);
		if (v && v.length > 0) return v[v.length - 1];
	}
	return undefined;
};

const hasFlag = (flags: Map<string, string[]>, ...names: string[]): boolean =>
	names.some((n) => flags.has(n));

const HELP_TEXT = `hotbed (DO worker client)

Usage:
  hotbed session start [-p PROJECT] [--id NAME] [--resume]
  hotbed session status | end
  hotbed run [--detach] [-p PROJECT] [--repo REPO] [--mem SPEC] [--no-sync] -- <cmd...>
  hotbed ps [-a] [-e] [-p PROJECT]
  hotbed poll [--session ID]
  hotbed output <cmd-id> [--grep PAT] [-C N] [--head N] [--tail N]
  hotbed stop <cmd-id>
  hotbed board read [-p PROJECT] [--text Q] | post [-p PROJECT] <msg> | reply <id> <msg>
  hotbed memory ls [-p PROJECT] [-q Q] | get <slug> | add --slug S --summary ... --body ...
  hotbed skills ls [-p PROJECT] | get <name>
  hotbed ci workflows | ls | show <run-id> | trigger <workflow> [--job KEY] | skip ...
  hotbed question ls | show <id> | add ... | answer <id> ...
  hotbed review ls | show <id> | findings <id>
  hotbed workspace ls | snapshot | capture
  hotbed api <Service/Method> [json]
`;

/**
 * Create a `HostCommand` implementing the `hotbed` CLI inside Linux over vsock port 1020.
 */
export function createHotbedCommand(opts: HotbedCommandOptions = {}): HostCommand {
	let memSession: HotbedSessionState | null = null;
	const loadSession = async () => (opts.getSession ? await opts.getSession() : memSession);
	const saveSession = async (s: HotbedSessionState | null) => {
		if (opts.setSession) await opts.setSession(s);
		else memSession = s;
	};

	return async (ctx: HostCommandContext): Promise<number> => {
		const args = ctx.args;
		if (args.length === 0 || args[0] === "-h" || args[0] === "--help" || args[0] === "help") {
			await writeText(ctx.stdout, HELP_TEXT);
			return 0;
		}

		const DEFAULT_HOTBED_URL = "https://hotbed.semistrict.com";
		const hostBaseUrl = opts.baseUrl?.trim().replace(/\/+$/, "") || null;
		const guestBaseUrl = ctx.env.HOTBED_URL?.trim().replace(/\/+$/, "") || null;
		const guestToken = ctx.env.HOTBED_TOKEN?.trim() || null;

		let baseUrl: string;
		let token: string | null;
		if (hostBaseUrl) {
			// Host pinned the endpoint: ignore untrusted guest HOTBED_URL.
			baseUrl = hostBaseUrl;
			const hostToken = opts.getToken ? ((await opts.getToken())?.trim() || null) : null;
			token = hostToken ?? guestToken;
		} else if (guestBaseUrl && guestBaseUrl !== DEFAULT_HOTBED_URL) {
			// Guest chose a custom controller URL: NEVER forward a host-owned token to it.
			baseUrl = guestBaseUrl;
			token = guestToken;
		} else {
			baseUrl = DEFAULT_HOTBED_URL;
			const hostToken = opts.getToken ? ((await opts.getToken())?.trim() || null) : null;
			token = hostToken ?? guestToken;
		}
		const rpc = new HotbedRpcClient(baseUrl, token, opts.fetch);

		const cmd = args[0]!;
		const rest = args.slice(1);

		try {
			if (cmd === "api") {
				const target = rest[0];
				if (!target || !target.includes("/")) {
					await writeText(ctx.stderr, "usage: hotbed api <Service/Method> [json]\n");
					return 2;
				}
				const [svc, method] = target.split("/", 2) as [string, string];
				const body = rest[1] ? JSON.parse(rest[1]) : {};
				const res = await rpc.unary(svc, method, body, ctx.signal);
				await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
				return 0;
			}

			if (cmd === "session") {
				return await handleSession(ctx, rpc, rest, loadSession, saveSession, opts.guest);
			}

			if (cmd === "run") {
				return await handleRun(ctx, rpc, rest, loadSession, saveSession, opts.guest);
			}

			if (cmd === "ps") {
				const { flags } = parseFlags(rest, { boolFlags: new Set(["a", "all", "e", "ended", "json"]) });
				const session = await loadSession();
				const req: Record<string, unknown> = {
					ended: hasFlag(flags, "e", "ended"),
				};
				const proj = getFlag(flags, "p", "project");
				if (proj) req.project = proj;
				else if (!hasFlag(flags, "a", "all") && session?.sessionId) req.sessionId = session.sessionId;
				const res = await rpc.unary<{ commands?: Array<Record<string, unknown>> }>("WorkspaceService", "ListCommands", req, ctx.signal);
				const list = res.commands ?? [];
				for (const c of list) {
					await writeText(ctx.stdout, `${c.id ?? ""}\t${c.state ?? ""}\t${c.command ?? ""}\n`);
				}
				return 0;
			}

			if (cmd === "poll") {
				const { flags } = parseFlags(rest);
				const session = await loadSession();
				const sessionId = getFlag(flags, "s", "session") ?? session?.sessionId;
				if (!sessionId) {
					await writeText(ctx.stderr, "hotbed poll: no active session (run `hotbed session start`)\n");
					return 1;
				}
				const res = await rpc.unary("SessionService", "Poll", { sessionId }, ctx.signal);
				await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
				return 0;
			}

			if (cmd === "output") {
				const { flags, positionals } = parseFlags(rest, { boolFlags: new Set(["i", "ignore-case", "json"]) });
				const id = positionals[0];
				if (!id) {
					await writeText(ctx.stderr, "usage: hotbed output <cmd-id> [--grep PAT] [-C N] [--head N] [--tail N]\n");
					return 2;
				}
				const req: Record<string, unknown> = { id };
				const grep = flags.get("grep") ?? flags.get("g");
				if (grep?.length) req.grep = grep;
				const context = getFlag(flags, "C", "context");
				if (context) req.context = Number(context);
				const head = getFlag(flags, "head");
				if (head) req.head = Number(head);
				const tail = getFlag(flags, "tail", "n");
				if (tail) req.tail = Number(tail);
				if (hasFlag(flags, "i", "ignore-case")) req.ignoreCase = true;
				const res = await rpc.unary<{ output?: string; text?: string; lines?: string[] }>(
					"WorkspaceService",
					"QueryOutput",
					req,
					ctx.signal,
				);
				const text = res.output ?? res.text ?? (res.lines ? `${res.lines.join("\n")}\n` : JSON.stringify(res, null, 2));
				await writeText(ctx.stdout, text.endsWith("\n") ? text : `${text}\n`);
				return 0;
			}

			if (cmd === "stop" || cmd === "cancel") {
				const id = rest[0];
				if (!id) {
					await writeText(ctx.stderr, `usage: hotbed ${cmd} <cmd-id>\n`);
					return 2;
				}
				const res = await rpc.unary("WorkspaceService", "StopCommand", { id }, ctx.signal);
				await writeText(ctx.stdout, `${JSON.stringify(res)}\n`);
				return 0;
			}

			if (cmd === "board") {
				return await handleBoard(ctx, rpc, rest, loadSession);
			}

			if (cmd === "memory") {
				return await handleMemory(ctx, rpc, rest, loadSession);
			}

			if (cmd === "skills") {
				return await handleSkills(ctx, rpc, rest, loadSession);
			}

			if (cmd === "ci") {
				return await handleCi(ctx, rpc, rest, loadSession);
			}

			if (cmd === "question") {
				return await handleQuestion(ctx, rpc, rest, loadSession);
			}

			if (cmd === "review") {
				return await handleReview(ctx, rpc, rest, loadSession);
			}

			if (cmd === "workspace") {
				return await handleWorkspace(ctx, rpc, rest, loadSession);
			}

			await writeText(ctx.stderr, `hotbed: unknown command '${cmd}' (try 'hotbed --help' or 'hotbed api Service/Method')\n`);
			return 2;
		} catch (e) {
			await writeText(ctx.stderr, `hotbed: ${(e as Error)?.message ?? String(e)}\n`);
			return 1;
		}
	};
}

async function detectGitRemote(guest: HotbedGuestBridge | undefined, cwd: string): Promise<string | undefined> {
	if (!guest) return undefined;
	try {
		const res = await guest.exec("git", ["remote", "get-url", "origin"], { cwd });
		if (res.exitCode === 0) {
			const url = dec.decode(res.stdout).trim();
			if (url) return normalizeGitRemote(url);
		}
	} catch {
		// Not a git repo or git absent
	}
	return undefined;
}

async function handleSession(
	ctx: HostCommandContext,
	rpc: HotbedRpcClient,
	rest: string[],
	loadSession: () => Promise<HotbedSessionState | null>,
	saveSession: (s: HotbedSessionState | null) => Promise<void>,
	guest?: HotbedGuestBridge,
): Promise<number> {
	const sub = rest[0] ?? "status";
	const { flags } = parseFlags(rest.slice(1), { boolFlags: new Set(["resume", "json"]) });

	if (sub === "start") {
		const project = getFlag(flags, "p", "project") ?? "";
		const id = getFlag(flags, "id", "s", "session") ?? "";
		const resume = hasFlag(flags, "resume");
		const remote = project ? "" : (await detectGitRemote(guest, ctx.cwd)) ?? "";
		const req: Record<string, unknown> = {
			...(id ? { id } : {}),
			...(project ? { project } : {}),
			...(remote ? { remote } : {}),
			...(resume ? { resume: true } : {}),
			...(ctx.env.T3CODE_THREAD_ID ? { t3codeThreadId: ctx.env.T3CODE_THREAD_ID } : {}),
		};
		const session = await rpc.unary<{ id?: string; project?: string }>("SessionService", "StartSession", req, ctx.signal);
		if (!session.id) throw new Error("StartSession returned no session id");
		await saveSession({ sessionId: session.id, project: session.project ?? project });
		await writeText(ctx.stdout, `${session.id}  project=${session.project ?? project}\n`);
		return 0;
	}

	if (sub === "status") {
		const cur = await loadSession();
		if (!cur) {
			await writeText(ctx.stderr, "no active session\n");
			return 1;
		}
		const res = await rpc.unary("SessionService", "GetSession", { id: cur.sessionId }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}

	if (sub === "end") {
		const cur = await loadSession();
		const id = getFlag(flags, "s", "session") ?? cur?.sessionId;
		if (!id) {
			await writeText(ctx.stderr, "no active session to end\n");
			return 1;
		}
		await rpc.unary("SessionService", "EndSession", { id }, ctx.signal);
		if (cur?.sessionId === id) await saveSession(null);
		await writeText(ctx.stdout, `ended ${id}\n`);
		return 0;
	}

	await writeText(ctx.stderr, `usage: hotbed session <start|status|end>\n`);
	return 2;
}

async function detectGitTopLevel(guest: HotbedGuestBridge | undefined, cwd: string): Promise<string | null> {
	if (!guest) return null;
	try {
		const res = await guest.exec("git", ["rev-parse", "--show-toplevel"], { cwd });
		if (res.exitCode === 0) {
			const top = dec.decode(res.stdout).trim();
			if (top) return top;
		}
	} catch {
		// Not a git repo or git absent
	}
	return null;
}

async function syncDirtyGuestFiles(
	rpc: HotbedRpcClient,
	guest: HotbedGuestBridge,
	workspaceId: string,
	repoName: string,
	repoRoot: string,
	signal: AbortSignal,
): Promise<number> {
	const statusRes = await guest.exec("git", ["status", "--porcelain=v1", "-z", "-uall"], { cwd: repoRoot });
	if (statusRes.exitCode !== 0) return 0;

	const raw = dec.decode(statusRes.stdout);
	const entries = raw.split("\0");
	let synced = 0;
	for (let i = 0; i < entries.length; i++) {
		const entry = entries[i]!;
		if (entry.length < 4) continue;
		const xy = entry.slice(0, 2);
		const relPath = entry.slice(3);
		const isRename = xy[0] === "R" || xy[1] === "R";
		const isCopy = xy[0] === "C" || xy[1] === "C";
		let oldPath: string | null = null;
		if (isRename || isCopy) {
			oldPath = entries[i + 1] ?? null;
			i++;
		}
		const remotePath = repoName ? `${repoName}/${relPath}` : relPath;
		if (isRename && oldPath && oldPath !== relPath) {
			const remoteOldPath = repoName ? `${repoName}/${oldPath}` : oldPath;
			await rpc.unary("WorkspaceService", "DeleteFile", { workspaceId, path: remoteOldPath }, signal);
			synced++;
		}
		if (xy[0] === "D" || xy[1] === "D") {
			await rpc.unary("WorkspaceService", "DeleteFile", { workspaceId, path: remotePath }, signal);
			synced++;
		} else {
			const data = await guest.readFile(`${repoRoot}/${relPath}`);
			if (data !== null) {
				await rpc.unary(
					"WorkspaceService",
					"PutFile",
					{
						workspaceId,
						path: remotePath,
						data: base64Encode(data),
						mkdirParents: true,
					},
					signal,
				);
				synced++;
			}
		}
	}
	return synced;
}

async function handleRun(
	ctx: HostCommandContext,
	rpc: HotbedRpcClient,
	rest: string[],
	loadSession: () => Promise<HotbedSessionState | null>,
	saveSession: (s: HotbedSessionState | null) => Promise<void>,
	guest?: HotbedGuestBridge,
): Promise<number> {
	const { flags, positionals, passthrough } = parseFlags(rest, {
		boolFlags: new Set(["detach", "d", "no-sync", "fresh", "allow-ci-step"]),
		stopAtPositional: true,
	});
	const cmdArgs = passthrough.length > 0 ? passthrough : positionals;
	if (cmdArgs.length === 0) {
		await writeText(ctx.stderr, "usage: hotbed run [--detach] [-p PROJECT] -- <cmd...>\n");
		return 2;
	}

	let session = await loadSession();
	const project = getFlag(flags, "p", "project") ?? session?.project ?? "";
	if (!session) {
		const remote = project ? "" : (await detectGitRemote(guest, ctx.cwd)) ?? "";
		const started = await rpc.unary<{ id?: string; project?: string }>(
			"SessionService",
			"StartSession",
			{ ...(project ? { project } : {}), ...(remote ? { remote } : {}) },
			ctx.signal,
		);
		if (!started.id) throw new Error("could not start hotbed session");
		session = { sessionId: started.id, project: started.project ?? project };
		await saveSession(session);
	}

	const repoRoot = await detectGitTopLevel(guest, ctx.cwd);
	const repo =
		getFlag(flags, "repo") ??
		(repoRoot ?? ctx.cwd).split("/").filter(Boolean).pop() ??
		"";
	let workspaceId = getFlag(flags, "workspace", "w") ?? session.workspaceId;
	if (!workspaceId) {
		const ws = await rpc.unary<{ id?: string }>(
			"WorkspaceService",
			"CreateWorkspace",
			{
				sessionId: session.sessionId,
				repo,
			},
			ctx.signal,
		);
		if (!ws.id) throw new Error("CreateWorkspace returned no workspace id");
		workspaceId = ws.id;
		await saveSession({ ...session, workspaceId });
	}

	if (!hasFlag(flags, "no-sync") && guest && repoRoot) {
		await syncDirtyGuestFiles(rpc, guest, workspaceId, repo, repoRoot, ctx.signal);
	}

	const detach = hasFlag(flags, "detach", "d");
	const envList = flags.get("env") ?? flags.get("e") ?? [];
	const cmd = await rpc.unary<{ id?: string; exitCode?: number }>(
		"WorkspaceService",
		"RunCommand",
		{
			workspaceId,
			args: cmdArgs,
			env: envList,
			attached: !detach,
		},
		ctx.signal,
	);
	if (!cmd.id) throw new Error("RunCommand returned no command id");

	if (detach) {
		await writeText(ctx.stdout, `${cmd.id}\n`);
		return 0;
	}

	let exitCode: number | null = null;
	let terminalState: string | null = null;
	for await (const chunk of rpc.serverStream<{ data?: string; state?: string; exitCode?: number; done?: boolean }>(
		"WorkspaceService",
		"FollowLog",
		{ id: cmd.id, offset: "0", follow: true, wait: true },
		ctx.signal,
	)) {
		if (chunk.data) {
			await writeBytes(ctx.stdout, base64Decode(chunk.data));
		}
		if (typeof chunk.exitCode === "number") exitCode = chunk.exitCode;
		if (typeof chunk.state === "string" && chunk.state) terminalState = chunk.state;
		if (chunk.done === true && terminalState === null) terminalState = "done";
	}
	if (exitCode !== null) return exitCode;
	if (terminalState && /exited|succeeded|completed|done/i.test(terminalState)) return 0;
	await writeText(
		ctx.stderr,
		`hotbed run: log stream ended without a command exit status${terminalState ? ` (state=${terminalState})` : ""}\n`,
	);
	return 1;
}

async function handleBoard(
	ctx: HostCommandContext,
	rpc: HotbedRpcClient,
	rest: string[],
	loadSession: () => Promise<HotbedSessionState | null>,
): Promise<number> {
	const sub = rest[0] ?? "read";
	const { flags, positionals } = parseFlags(rest.slice(1));
	const session = await loadSession();
	const project = getFlag(flags, "p", "project") ?? session?.project ?? "";

	if (sub === "read") {
		const req: Record<string, unknown> = { ...(project ? { project } : {}) };
		const text = getFlag(flags, "text");
		if (text) req.text = text;
		const res = await rpc.unary("BoardService", "ReadBoard", req, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	if (sub === "post") {
		const body = positionals.join(" ");
		const res = await rpc.unary("BoardService", "PostMessage", { project, body }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	if (sub === "reply") {
		const [parentId, ...msg] = positionals;
		const res = await rpc.unary("BoardService", "PostMessage", { project, parentId, body: msg.join(" ") }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	await writeText(ctx.stderr, `usage: hotbed board <read|post|reply>\n`);
	return 2;
}

async function handleMemory(
	ctx: HostCommandContext,
	rpc: HotbedRpcClient,
	rest: string[],
	loadSession: () => Promise<HotbedSessionState | null>,
): Promise<number> {
	const sub = rest[0] ?? "ls";
	const { flags, positionals } = parseFlags(rest.slice(1));
	const session = await loadSession();
	const project = getFlag(flags, "p", "project") ?? session?.project ?? "";

	if (sub === "ls") {
		const q = getFlag(flags, "q", "query");
		const res = await rpc.unary("MemoryService", "ListMemories", { ...(project ? { project } : {}), ...(q ? { query: q } : {}) }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	if (sub === "get") {
		const slug = positionals[0];
		const res = await rpc.unary("MemoryService", "GetMemory", { slug, ...(project ? { project } : {}) }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	if (sub === "add") {
		const res = await rpc.unary("MemoryService", "AddMemory", {
			project,
			slug: getFlag(flags, "slug"),
			summary: getFlag(flags, "summary"),
			body: getFlag(flags, "body"),
			rationale: getFlag(flags, "rationale"),
		}, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	await writeText(ctx.stderr, "usage: hotbed memory <ls|get|add>\n");
	return 2;
}

async function handleSkills(
	ctx: HostCommandContext,
	rpc: HotbedRpcClient,
	rest: string[],
	loadSession: () => Promise<HotbedSessionState | null>,
): Promise<number> {
	const sub = rest[0] ?? "ls";
	const { flags, positionals } = parseFlags(rest.slice(1));
	const session = await loadSession();
	const project = getFlag(flags, "p", "project") ?? session?.project ?? "";
	if (sub === "ls") {
		const res = await rpc.unary("SkillService", "ListSkills", { ...(project ? { project } : {}) }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	if (sub === "get") {
		const res = await rpc.unary("SkillService", "GetSkill", { name: positionals[0], ...(project ? { project } : {}) }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	await writeText(ctx.stderr, "usage: hotbed skills <ls|get>\n");
	return 2;
}

async function handleCi(
	ctx: HostCommandContext,
	rpc: HotbedRpcClient,
	rest: string[],
	loadSession: () => Promise<HotbedSessionState | null>,
): Promise<number> {
	const sub = rest[0] ?? "ls";
	const { flags, positionals } = parseFlags(rest.slice(1));
	const session = await loadSession();
	const project = getFlag(flags, "p", "project") ?? session?.project ?? "";
	const methodMap: Record<string, [string, Record<string, unknown>]> = {
		workflows: ["ListWorkflows", { project }],
		ls: ["ListCIRuns", { project }],
		show: ["GetCIRun", { id: positionals[0] }],
		trigger: ["TriggerCIRun", { project, workflow: positionals[0], job: getFlag(flags, "job") }],
		cancel: ["CancelCIRun", { id: positionals[0] }],
	};
	const entry = methodMap[sub];
	if (!entry) {
		await writeText(ctx.stderr, "usage: hotbed ci <workflows|ls|show|trigger|cancel>\n");
		return 2;
	}
	const res = await rpc.unary("CIService", entry[0], entry[1], ctx.signal);
	await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
	return 0;
}

async function handleQuestion(
	ctx: HostCommandContext,
	rpc: HotbedRpcClient,
	rest: string[],
	loadSession: () => Promise<HotbedSessionState | null>,
): Promise<number> {
	const sub = rest[0] ?? "ls";
	const { flags, positionals } = parseFlags(rest.slice(1));
	const session = await loadSession();
	const project = getFlag(flags, "p", "project") ?? session?.project ?? "";
	if (sub === "ls") {
		const res = await rpc.unary("QuestionService", "ListQuestions", { ...(project ? { project } : {}) }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	if (sub === "show") {
		const res = await rpc.unary("QuestionService", "GetQuestion", { id: positionals[0] }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	await writeText(ctx.stderr, "usage: hotbed question <ls|show>\n");
	return 2;
}

async function handleReview(
	ctx: HostCommandContext,
	rpc: HotbedRpcClient,
	rest: string[],
	loadSession: () => Promise<HotbedSessionState | null>,
): Promise<number> {
	const sub = rest[0] ?? "ls";
	const { flags, positionals } = parseFlags(rest.slice(1));
	const session = await loadSession();
	const project = getFlag(flags, "p", "project") ?? session?.project ?? "";
	if (sub === "ls") {
		const res = await rpc.unary("ReviewService", "ListReviews", { ...(project ? { project } : {}) }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	if (sub === "show") {
		const res = await rpc.unary("ReviewService", "GetReview", { id: positionals[0] }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	if (sub === "findings") {
		const res = await rpc.unary("ReviewService", "ListFindings", { reviewId: positionals[0] }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	await writeText(ctx.stderr, "usage: hotbed review <ls|show|findings>\n");
	return 2;
}

async function handleWorkspace(
	ctx: HostCommandContext,
	rpc: HotbedRpcClient,
	rest: string[],
	loadSession: () => Promise<HotbedSessionState | null>,
): Promise<number> {
	const sub = rest[0] ?? "ls";
	const session = await loadSession();
	if (sub === "ls") {
		const res = await rpc.unary("WorkspaceService", "ListWorkspaces", { ...(session?.sessionId ? { sessionId: session.sessionId } : {}) }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	if (sub === "snapshot" && session?.workspaceId) {
		const res = await rpc.unary("WorkspaceService", "SnapshotWorkspace", { workspaceId: session.workspaceId }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	if (sub === "capture" && session?.workspaceId) {
		const res = await rpc.unary("WorkspaceService", "CaptureWorkspaceBase", { workspaceId: session.workspaceId }, ctx.signal);
		await writeText(ctx.stdout, `${JSON.stringify(res, null, 2)}\n`);
		return 0;
	}
	await writeText(ctx.stderr, "usage: hotbed workspace <ls|snapshot|capture>\n");
	return 2;
}
