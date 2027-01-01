// SPDX-License-Identifier: MIT
// `git-remote-https` as a HostCommand: git's own transport is as large as git itself, and a Worker has little room
// for programs. It also keeps credentials out of the guest: `authorize` adds them to requests on the host.
//
// git speaks protocol version 2 with the server by itself, and this only carries its requests
// (`stateless-connect` of gitremote-helpers(7), as `remote-curl.c` does it). That covers clone, fetch and ls-remote.

import type { HostCommand, HostCommandContext } from "../../unkernel/js/core/commands.ts";
import { release } from "./buffers.ts";

export interface GitRemoteCommandOptions {
	fetch?: typeof globalThis.fetch;
	/** Headers for requests to this repository, e.g. `Authorization`. The guest does not see them. */
	authorize?: (url: URL) => Promise<HeadersInit | undefined> | HeadersInit | undefined;
}

const FLUSH = "0000";
const RESPONSE_END = "0002";
const LENGTH_BYTES = 4;
const MAX_MOVES = 5;

const enc = new TextEncoder();
const dec = new TextDecoder();

/** What git writes: lines, and after `stateless-connect` packets. */
class Input {
	readonly #reader: ReadableStreamDefaultReader<Uint8Array>;
	#buffer: Uint8Array = new Uint8Array(0);

	constructor(stream: ReadableStream<Uint8Array>) {
		this.#reader = stream.getReader();
	}

	async #more(): Promise<boolean> {
		const { done, value } = await this.#reader.read();
		if (done) return false;
		const joined = new Uint8Array(this.#buffer.length + value.length);
		joined.set(this.#buffer);
		joined.set(value, this.#buffer.length);
		this.#buffer = joined;
		return true;
	}

	#take(length: number): Uint8Array {
		const taken = this.#buffer.subarray(0, length);
		this.#buffer = this.#buffer.subarray(length);
		return taken;
	}

	/** The next line without its end, or null at the end of the input. */
	async line(): Promise<string | null> {
		let end: number;
		while ((end = this.#buffer.indexOf(0x0a)) < 0) {
			if (!(await this.#more())) return null;
		}
		return dec.decode(this.#take(end + 1)).slice(0, -1);
	}

	async #bytes(length: number): Promise<Uint8Array | null> {
		while (this.#buffer.length < length) {
			if (!(await this.#more())) {
				if (this.#buffer.length) throw new Error("the request ends in the middle of a packet");
				return null;
			}
		}
		return this.#take(length);
	}

	/** All packets up to a flush, which is the last of them, or null if git wants nothing more. */
	async request(): Promise<Uint8Array<ArrayBuffer> | null> {
		const parts: Uint8Array[] = [];
		for (;;) {
			const header = await this.#bytes(LENGTH_BYTES);
			if (!header) {
				if (parts.length) throw new Error("the request ends without a flush packet");
				return null;
			}
			parts.push(header);
			const text = dec.decode(header);
			if (text === FLUSH) return concat(parts);
			const length = packetLength(text);
			if (length <= LENGTH_BYTES) continue; // a delimiter, which has no contents
			const body = await this.#bytes(length - LENGTH_BYTES);
			if (!body) throw new Error("the request ends in the middle of a packet");
			parts.push(body);
		}
	}
}

function packetLength(header: string): number {
	if (!/^[0-9a-f]{4}$/i.test(header)) throw new Error(`not the length of a packet: ${JSON.stringify(header)}`);
	return Number.parseInt(header, 16);
}

function concat(parts: readonly Uint8Array[]): Uint8Array<ArrayBuffer> {
	const all = new Uint8Array(parts.reduce((total, part) => total + part.length, 0));
	let offset = 0;
	for (const part of parts) {
		all.set(part, offset);
		offset += part.length;
	}
	return all;
}

/** The answer to `info/refs` without the packets that only HTTP has in front: `# service=...` and a flush. */
function withoutServiceHeader(answer: Uint8Array): Uint8Array {
	const length = packetLength(dec.decode(answer.subarray(0, LENGTH_BYTES)));
	if (!dec.decode(answer.subarray(LENGTH_BYTES, length)).startsWith("# service=")) return answer;
	return answer.subarray(length + FLUSH.length);
}

function movedTo(response: Response): string | null {
	return response.status >= 300 && response.status < 400 ? response.headers.get("Location") : null;
}

export function createGitRemoteCommand(options: GitRemoteCommandOptions = {}): HostCommand {
	const fetchFn = options.fetch ?? globalThis.fetch.bind(globalThis);

	async function request(ctx: HostCommandContext, repository: URL, path: string, init: RequestInit = {}): Promise<Response> {
		const url = new URL(repository);
		const [pathname, search = ""] = path.split("?");
		url.pathname = `${url.pathname.replace(/\/+$/, "")}/${pathname}`;
		url.search = search;
		const headers = new Headers(init.headers);
		headers.set("Git-Protocol", "version=2");
		headers.set("User-Agent", "git/2 (rekernel)");
		for (const [name, value] of new Headers(await options.authorize?.(repository))) headers.set(name, value);
		// Not followed by fetch(), which could take the credentials of one host to another.
		const response = await fetchFn(url, { ...init, headers, redirect: "manual", signal: ctx.signal });
		if (response.ok || movedTo(response)) return response;
		await response.body?.cancel();
		throw new Error(`${repository.host} answered ${response.status} for ${repository.pathname}`);
	}

	/** Where the repository is, which may have moved, and what its server offers. */
	async function discover(ctx: HostCommandContext, repository: URL, service: string): Promise<[URL, Uint8Array]> {
		const path = `info/refs?service=${service}`;
		for (let moves = 0; moves <= MAX_MOVES; moves++) {
			const response = await request(ctx, repository, path);
			const location = movedTo(response);
			if (!location) return [repository, withoutServiceHeader(new Uint8Array(await response.arrayBuffer()))];
			await response.body?.cancel();
			const { href } = new URL(location, repository);
			if (!href.endsWith(`/${path}`)) throw new Error(`${repository.host} redirects to what is no repository: ${href}`);
			repository = new URL(href.slice(0, -path.length));
		}
		throw new Error(`${repository.host} redirects too often`);
	}

	async function connect(ctx: HostCommandContext, input: Input, address: URL, service: string): Promise<void> {
		const [repository, advertised] = await discover(ctx, address, service);
		const out = ctx.stdout.getWriter();
		if (!dec.decode(advertised.subarray(LENGTH_BYTES)).startsWith("version 2")) {
			throw new Error(`${repository.host} does not speak version 2 of git's protocol`);
		}
		await out.write("\n");
		await out.write(advertised);
		for (let body; (body = await input.request()); ) {
			const response = await request(ctx, repository, service, {
				method: "POST",
				headers: {
					"Content-Type": `application/x-${service}-request`,
					Accept: `application/x-${service}-result`,
				},
				body,
			});
			if (!response.ok) throw new Error(`${repository.host} redirects a request for ${repository.pathname}`);
			for await (const chunk of response.body!) {
				await out.write(chunk);
				release(chunk);
			}
			await out.write(enc.encode(RESPONSE_END));
		}
	}

	return async (ctx) => {
		const address = ctx.args[1] ?? ctx.args[0];
		if (!address) {
			await ctx.stderr.getWriter().write(`usage: ${ctx.name} <remote> <url>\n`);
			return 2;
		}
		const repository = new URL(address);
		const input = new Input(ctx.stdin);
		const say = async (text: string) => {
			const writer = ctx.stdout.getWriter();
			await writer.write(text);
			writer.releaseLock();
		};
		for (let line; (line = await input.line()) !== null; ) {
			const [command, argument = ""] = line.split(" ", 2);
			if (command === "") return 0;
			if (command === "capabilities") await say("stateless-connect\noption\n\n");
			else if (command === "option") await say("unsupported\n");
			else if (command === "stateless-connect") {
				if (argument !== "git-upload-pack") throw new Error(`cannot connect to ${argument}`);
				await connect(ctx, input, repository, argument);
				return 0;
			} else throw new Error(`git asks for ${JSON.stringify(line)}, which this transport does not have`);
		}
		return 0;
	};
}
