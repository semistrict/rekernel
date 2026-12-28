// SPDX-License-Identifier: MIT
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
	workersTcpBackend,
	type CloudflareSocket,
	type CloudflareSocketConnect,
} from "../src/net-workers.ts";

function makeMockSocket() {
	let readController!: ReadableStreamDefaultController<Uint8Array>;
	const written: Uint8Array[] = [];
	let writeClosed = false;
	let socketClosed = false;
	let resolveOpened!: () => void;
	let rejectOpened!: (err: Error) => void;
	let resolveClosed!: () => void;

	const opened = new Promise<void>((res, rej) => {
		resolveOpened = res;
		rejectOpened = rej;
	});
	const closed = new Promise<void>((res) => {
		resolveClosed = res;
	});

	const readable = new ReadableStream<Uint8Array>({
		start(controller) {
			readController = controller;
		},
	});
	const writable = new WritableStream<Uint8Array>({
		write(chunk) {
			written.push(chunk.slice());
		},
		close() {
			writeClosed = true;
		},
	});

	const socket: CloudflareSocket = {
		readable,
		writable,
		opened,
		closed,
		async close() {
			if (!socketClosed) {
				socketClosed = true;
				resolveClosed();
			}
		},
	};

	return {
		socket,
		written,
		isWriteClosed: () => writeClosed,
		isSocketClosed: () => socketClosed,
		open: () => resolveOpened(),
		failOpen: (err: Error) => rejectOpened(err),
		push: (bytes: Uint8Array) => readController.enqueue(bytes),
		eof: () => readController.close(),
		finishClose: () => {
			if (!socketClosed) {
				socketClosed = true;
				resolveClosed();
			}
		},
	};
}

describe("workersTcpBackend (cloudflare:sockets + DoH)", () => {
	it("streams bidirectional TCP data, handles pause/resume backpressure, half-close, and clean close", async () => {
		const mock = makeMockSocket();
		let seenAddress: { readonly hostname: string; readonly port: number } | null = null;
		let seenOptions: { readonly allowHalfOpen?: boolean; readonly secureTransport?: string } | undefined;

		const connect: CloudflareSocketConnect = (address, options) => {
			seenAddress = address;
			seenOptions = options;
			return mock.socket;
		};

		const backend = workersTcpBackend({ connect });
		const events: string[] = [];
		const received: string[] = [];

		const conn = backend.connect(
			{ host: "93.184.216.34", port: 80 },
			{
				onConnect: () => events.push("connect"),
				onData: (chunk) => received.push(new TextDecoder().decode(chunk)),
				onEnd: () => events.push("end"),
				onDrain: () => events.push("drain"),
				onClose: (err) => events.push(err ? `close:${err.message}` : "close:clean"),
			},
		);

		assert.deepEqual(seenAddress, { hostname: "93.184.216.34", port: 80 });
		assert.deepEqual(seenOptions, { allowHalfOpen: true, secureTransport: "off" });

		// Write before opened: queued until socket.opened resolves.
		conn.write(new TextEncoder().encode("GET / HTTP/1.0\r\n\r\n"));
		assert.equal(conn.buffered, 18);

		mock.open();
		await new Promise((r) => setTimeout(r, 20));

		assert.deepEqual(events.slice(0, 2), ["connect", "drain"]);
		assert.equal(conn.buffered, 0);
		assert.equal(new TextDecoder().decode(mock.written[0]), "GET / HTTP/1.0\r\n\r\n");

		// Pause suppresses reads until resume.
		conn.pause();
		mock.push(new TextEncoder().encode("HTTP/1.0 200 OK\r\n"));
		await new Promise((r) => setTimeout(r, 20));
		assert.deepEqual(received, []);

		conn.resume();
		await new Promise((r) => setTimeout(r, 20));
		assert.deepEqual(received, ["HTTP/1.0 200 OK\r\n"]);

		// Half-close write side and EOF read side.
		conn.end();
		mock.eof();
		mock.finishClose();
		await new Promise((r) => setTimeout(r, 20));

		assert.equal(mock.isWriteClosed(), true);
		assert.ok(events.includes("end"));
		assert.equal(events.at(-1), "close:clean");
	});

	it("reports connect failure once and suppresses events after destroy()", async () => {
		const mock1 = makeMockSocket();
		const backend = workersTcpBackend({ connect: () => mock1.socket });
		const closes: Array<Error | null> = [];

		backend.connect(
			{ host: "1.1.1.1", port: 443 },
			{
				onConnect: () => {},
				onData: () => {},
				onEnd: () => {},
				onDrain: () => {},
				onClose: (err) => closes.push(err),
			},
		);
		mock1.failOpen(new Error("connection refused"));
		mock1.finishClose();
		await new Promise((r) => setTimeout(r, 20));
		assert.equal(closes.length, 1);
		assert.match(closes[0]?.message ?? "", /connection refused/);

		// Destroyed connection must never fire onClose.
		const mock2 = makeMockSocket();
		const backend2 = workersTcpBackend({ connect: () => mock2.socket });
		let calledAfterDestroy = false;
		const conn2 = backend2.connect(
			{ host: "1.1.1.1", port: 443 },
			{
				onConnect: () => { calledAfterDestroy = true; },
				onData: () => { calledAfterDestroy = true; },
				onEnd: () => { calledAfterDestroy = true; },
				onDrain: () => { calledAfterDestroy = true; },
				onClose: () => { calledAfterDestroy = true; },
			},
		);
		conn2.destroy();
		mock2.open();
		mock2.finishClose();
		await new Promise((r) => setTimeout(r, 20));
		assert.equal(calledAfterDestroy, false);
		assert.equal(mock2.isSocketClosed(), true);
	});

	it("resolves DNS A records via DoH with TTL caching and NXDOMAIN -> ENOTFOUND", async () => {
		let fetchCount = 0;
		const fakeFetch: typeof globalThis.fetch = async (input) => {
			fetchCount += 1;
			const url = new URL(String(input));
			const name = url.searchParams.get("name");
			if (name === "missing.invalid") {
				return Response.json({ Status: 3, Answer: [] });
			}
			return Response.json({
				Status: 0,
				Answer: [
					{ type: 5, TTL: 60, data: "alias.example.com." },
					{ type: 1, TTL: 60, data: "93.184.216.34" },
					{ type: 1, TTL: 120, data: "93.184.216.35" },
				],
			});
		};

		const backend = workersTcpBackend({
			connect: () => makeMockSocket().socket,
			fetch: fakeFetch,
		});

		assert.deepEqual(await backend.lookup("1.1.1.1"), ["1.1.1.1"]);
		assert.equal(fetchCount, 0);

		const first = await backend.lookup("Example.COM.");
		assert.deepEqual(first, ["93.184.216.34", "93.184.216.35"]);
		assert.equal(fetchCount, 1);

		// Second lookup hits TTL cache.
		const second = await backend.lookup("example.com");
		assert.deepEqual(second, ["93.184.216.34", "93.184.216.35"]);
		assert.equal(fetchCount, 1);

		await assert.rejects(
			() => backend.lookup("missing.invalid"),
			(err: Error & { code?: string }) => err.code === "ENOTFOUND",
		);
	});

	it("drains buffered readable chunks and fires onEnd before onClose when socket.closed resolves while paused", async () => {
		const mock = makeMockSocket();
		const backend = workersTcpBackend({ connect: () => mock.socket });
		const events: string[] = [];

		const conn = backend.connect(
			{ host: "93.184.216.34", port: 80 },
			{
				onConnect: () => events.push("connect"),
				onData: (chunk) => events.push(`data:${new TextDecoder().decode(chunk)}`),
				onEnd: () => events.push("end"),
				onDrain: () => events.push("drain"),
				onClose: (err) => events.push(err ? `close:${err.message}` : "close:clean"),
			},
		);

		mock.open();
		await new Promise((r) => setTimeout(r, 10));

		// Pause reading, enqueue final chunk, EOF readable, and resolve socket.closed BEFORE resume()
		conn.pause();
		mock.push(new TextEncoder().encode("FINAL-BODY"));
		mock.eof();
		mock.finishClose();
		await new Promise((r) => setTimeout(r, 20));

		// Must not have closed yet while unread data is paused
		assert.deepEqual(events, ["connect"]);

		// Resuming drains buffered chunk, fires onEnd, and then fires onClose(null)
		conn.resume();
		await new Promise((r) => setTimeout(r, 20));
		assert.deepEqual(events, ["connect", "data:FINAL-BODY", "end", "close:clean"]);
	});
});
