// SPDX-License-Identifier: MIT
// Cloudflare Workers outbound TCP + DNS-over-HTTPS NetBackend for unkernel's NetStack.
//
// Bridges raw TCP connections from the Linux 7.4 guest's kwnet device to Cloudflare Workers'
// native `cloudflare:sockets` outbound TCP (`connect()`) and resolves guest DNS A queries
// through DNS-over-HTTPS (`https://cloudflare-dns.com/dns-query`).

import type { NetBackend, NetConnection, NetConnectionEvents } from "../../unkernel/js/core/net.ts";

export interface CloudflareSocket {
	readonly readable: ReadableStream<Uint8Array>;
	readonly writable: WritableStream<Uint8Array>;
	readonly closed: Promise<void>;
	readonly opened: Promise<unknown>;
	close(): Promise<void>;
}

export type CloudflareSocketConnect = (
	address: { readonly hostname: string; readonly port: number },
	options?: {
		readonly allowHalfOpen?: boolean;
		readonly secureTransport?: "off" | "on" | "starttls";
	},
) => CloudflareSocket;

export interface WorkersTcpBackendOptions {
	/** `connect` function from `"cloudflare:sockets"`. */
	connect: CloudflareSocketConnect;
	/** DNS-over-HTTPS JSON endpoint (default `https://cloudflare-dns.com/dns-query`). */
	dohUrl?: string;
	/** Custom `fetch` implementation for DNS-over-HTTPS (default `globalThis.fetch`). */
	fetch?: typeof globalThis.fetch;
	/** TCP connect timeout in milliseconds (default 20000). */
	connectTimeoutMs?: number;
}

interface DohAnswer {
	readonly type?: number;
	readonly TTL?: number;
	readonly data?: string;
}

interface DohResponse {
	readonly Status?: number;
	readonly Answer?: ReadonlyArray<DohAnswer>;
}

const DEFAULT_DOH_URL = "https://cloudflare-dns.com/dns-query";
const DEFAULT_CONNECT_TIMEOUT_MS = 20_000;
const MIN_DNS_TTL_MS = 5_000;
const MAX_DNS_TTL_MS = 300_000;
const MAX_DNS_CACHE_ENTRIES = 256;
const IPV4_RE = /^(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)$/;

function notFoundError(name: string): Error & { code: string } {
	return Object.assign(new Error(`getaddrinfo ENOTFOUND ${name}`), { code: "ENOTFOUND" });
}

function toError(cause: unknown): Error {
	return cause instanceof Error ? cause : new Error(String(cause));
}

/**
 * Loads `connect` from `"cloudflare:sockets"` when running inside Cloudflare Workers / workerd.
 * Returns `null` on runtimes without `cloudflare:sockets` (e.g. plain Node tests).
 */
export async function loadCloudflareSocketsConnect(): Promise<CloudflareSocketConnect | null> {
	try {
		const spec = "cloudflare:sockets";
		const mod = (await import(/* @vite-ignore */ spec)) as { connect?: CloudflareSocketConnect };
		return typeof mod.connect === "function" ? mod.connect : null;
	} catch {
		return null;
	}
}

/**
 * Creates a `NetBackend` powered by Cloudflare Workers outbound TCP (`cloudflare:sockets`)
 * and DNS-over-HTTPS for the guest's `NetStack` (ARP + IPv4 + ICMP + TCP + DNS).
 */
export function workersTcpBackend(options: WorkersTcpBackendOptions): NetBackend {
	const connectFn = options.connect;
	const dohUrl = options.dohUrl ?? DEFAULT_DOH_URL;
	const fetchFn = options.fetch ?? globalThis.fetch.bind(globalThis);
	const connectTimeoutMs = options.connectTimeoutMs ?? DEFAULT_CONNECT_TIMEOUT_MS;

	const activeDrops = new Set<() => void>();
	const dnsCache = new Map<string, { readonly addrs: string[]; readonly expiresAt: number }>();

	return {
		connect({ host, port }, ev: NetConnectionEvents): NetConnection {
			let socket: CloudflareSocket;
			let destroyed = false;
			let closed = false;
			let socketClosed = false;
			let connected = false;
			let paused = false;
			let resumeResolve: (() => void) | null = null;
			let readEnded = false;
			let ending = false;
			let writeClosed = false;
			let writing = false;
			let buffered = 0;
			const writeQueue: Uint8Array[] = [];

			let reader: ReadableStreamDefaultReader<Uint8Array> | null = null;
			let writer: WritableStreamDefaultWriter<Uint8Array> | null = null;

			const wakeReader = () => {
				const resolve = resumeResolve;
				resumeResolve = null;
				resolve?.();
			};

			const closeOnce = (err: Error | null) => {
				if (closed) return;
				closed = true;
				clearTimeout(connectTimer);
				activeDrops.delete(drop);
				wakeReader();
				if (!destroyed) {
					ev.onClose(err);
				}
			};

			const drop = () => {
				if (destroyed) return;
				destroyed = true;
				closed = true;
				clearTimeout(connectTimer);
				activeDrops.delete(drop);
				wakeReader();
				writeQueue.length = 0;
				buffered = 0;
				void reader?.cancel().catch(() => {});
				void writer?.abort().catch(() => {});
				try {
					void socket?.close().catch(() => {});
				} catch {
					// Ignore close errors on already-closed sockets.
				}
			};

			const fail = (cause: unknown) => {
				const err = toError(cause);
				if (destroyed) return;
				closeOnce(err);
				try {
					void socket?.close().catch(() => {});
				} catch {
					// Ignore secondary close error.
				}
			};

			const connectTimer = setTimeout(() => {
				if (!connected && !closed && !destroyed) {
					fail(new Error(`TCP connect timeout to ${host}:${port}`));
				}
			}, connectTimeoutMs);

			try {
				socket = connectFn(
					{ hostname: host, port },
					{ allowHalfOpen: true, secureTransport: "off" },
				);
			} catch (err) {
				clearTimeout(connectTimer);
				queueMicrotask(() => {
					if (!destroyed) closeOnce(toError(err));
				});
				return {
					write() {},
					end() {},
					destroy: drop,
					pause() {},
					resume() {},
					get buffered() {
						return 0;
					},
				};
			}

			activeDrops.add(drop);
			reader = socket.readable.getReader();
			writer = socket.writable.getWriter();

			const pumpReads = async () => {
				try {
					while (!destroyed && !closed && reader) {
						while (paused && !destroyed && !closed) {
							await new Promise<void>((resolve) => {
								resumeResolve = resolve;
							});
						}
						if (destroyed || closed) break;
						const { done, value } = await reader.read();
						if (destroyed || closed) break;
						while (paused && !destroyed && !closed) {
							await new Promise<void>((resolve) => {
								resumeResolve = resolve;
							});
						}
						if (destroyed || closed) break;
						if (done) {
							if (!readEnded) {
								readEnded = true;
								ev.onEnd();
							}
							if (socketClosed) {
								closeOnce(null);
							}
							break;
						}
						if (value && value.byteLength > 0) {
							ev.onData(value);
						}
					}
				} catch (err) {
					fail(err);
				} finally {
					if (socketClosed && !closed && !destroyed) {
						closeOnce(null);
					}
				}
			};

			const pumpWrites = async () => {
				if (writing || destroyed || closed || socketClosed || !writer) return;
				writing = true;
				try {
					while (!destroyed && !closed && !socketClosed) {
						const next = writeQueue.shift();
						if (next !== undefined) {
							await writer.write(next);
							buffered = Math.max(0, buffered - next.byteLength);
							if (!destroyed && !closed) {
								ev.onDrain();
							}
							continue;
						}
						if (ending && !writeClosed) {
							writeClosed = true;
							await writer.close();
						}
						break;
					}
				} catch (err) {
					fail(err);
				} finally {
					writing = false;
					if (!destroyed && !closed && !socketClosed && (writeQueue.length > 0 || (ending && !writeClosed))) {
						void pumpWrites();
					}
				}
			};

			socket.opened.then(
				() => {
					if (destroyed || closed) return;
					connected = true;
					clearTimeout(connectTimer);
					ev.onConnect();
					void pumpReads();
					void pumpWrites();
				},
				(err) => {
					fail(err);
				},
			);

			socket.closed.then(
				() => {
					socketClosed = true;
					// Allow pumpReads to finish draining any buffered chunks and deliver onEnd
					// before reporting onClose(null).
					if (!connected || readEnded || !reader) {
						closeOnce(null);
					}
				},
				(err) => fail(err),
			);

			return {
				write(data: Uint8Array) {
					if (destroyed || closed || socketClosed || ending || data.byteLength === 0) return;
					const copy = data.slice();
					writeQueue.push(copy);
					buffered += copy.byteLength;
					if (connected) {
						void pumpWrites();
					}
				},
				end() {
					if (destroyed || closed || socketClosed || ending) return;
					ending = true;
					if (connected) {
						void pumpWrites();
					}
				},
				destroy: drop,
				pause() {
					paused = true;
				},
				resume() {
					if (!paused) return;
					paused = false;
					wakeReader();
				},
				get buffered() {
					return buffered;
				},
			};
		},

		async lookup(name: string): Promise<string[]> {
			const clean = name.trim().replace(/\.$/, "").toLowerCase();
			if (!clean) throw notFoundError(name);
			if (IPV4_RE.test(clean)) return [clean];

			const now = Date.now();
			const cached = dnsCache.get(clean);
			if (cached && cached.expiresAt > now) {
				return [...cached.addrs];
			}

			const sep = dohUrl.includes("?") ? "&" : "?";
			const res = await fetchFn(`${dohUrl}${sep}name=${encodeURIComponent(clean)}&type=A`, {
				headers: { Accept: "application/dns-json" },
			});
			if (!res.ok) {
				throw new Error(`DNS-over-HTTPS lookup failed (${res.status}) for ${clean}`);
			}
			const payload = (await res.json()) as DohResponse;
			if (payload.Status === 3) {
				throw notFoundError(clean);
			}
			if (payload.Status !== undefined && payload.Status !== 0) {
				throw new Error(`DNS lookup error (RCODE ${payload.Status}) for ${clean}`);
			}

			const addrs: string[] = [];
			let minTtlSec = 60;
			for (const answer of payload.Answer ?? []) {
				if (answer.type === 1 && typeof answer.data === "string" && IPV4_RE.test(answer.data)) {
					if (!addrs.includes(answer.data)) addrs.push(answer.data);
					if (typeof answer.TTL === "number" && answer.TTL > 0) {
						minTtlSec = Math.min(minTtlSec, answer.TTL);
					}
				}
			}
			if (addrs.length === 0) {
				throw notFoundError(clean);
			}

			const ttlMs = Math.min(Math.max(minTtlSec * 1_000, MIN_DNS_TTL_MS), MAX_DNS_TTL_MS);
			if (dnsCache.size >= MAX_DNS_CACHE_ENTRIES) {
				const oldestKey = dnsCache.keys().next().value;
				if (oldestKey !== undefined) dnsCache.delete(oldestKey);
			}
			dnsCache.set(clean, { addrs, expiresAt: now + ttlMs });
			return [...addrs];
		},

		close() {
			for (const drop of [...activeDrops]) {
				drop();
			}
			activeDrops.clear();
		},
	};
}
