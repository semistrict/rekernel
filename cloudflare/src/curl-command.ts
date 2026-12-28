// SPDX-License-Identifier: MIT
// Built-in `curl` HostCommand for Cloudflare Worker Linux 7.4 guests.
// Provides full HTTP/HTTPS/TLS support via Workers `fetch()` at `/run/kw/bin/curl`
// (and yields automatically to `/usr/bin/curl` when native wasm64 curl is on the tools disk).

import type { HostCommand } from "../../unkernel/js/core/commands.ts";

export interface CurlCommandOptions {
	fetch?: typeof globalThis.fetch;
	writeFile?: (path: string, data: Uint8Array) => Promise<void>;
	readFile?: (path: string) => Promise<Uint8Array | null>;
	/**
	 * Maximum response body size in bytes (default 16 MiB) so a single download cannot
	 * exhaust the Durable Object isolate's 128 MiB memory ceiling.
	 */
	maxResponseBytes?: number;
}

const DEFAULT_MAX_RESPONSE_BYTES = 16 * 1024 * 1024;
const enc = new TextEncoder();

class CurlUsageError extends Error {}
class CurlSizeLimitError extends Error {}
class CurlTimeoutError extends Error {}

function resolveGuestPath(cwd: string, p: string): string {
	if (p.startsWith("/")) return p;
	const base = cwd.replace(/\/+$/, "") || "/";
	return `${base}/${p}`;
}

async function writeChunk(stream: WritableStream<Uint8Array | string>, data: Uint8Array | string): Promise<void> {
	const writer = stream.getWriter();
	try {
		await writer.write(typeof data === "string" ? enc.encode(data) : data);
	} finally {
		writer.releaseLock();
	}
}

function concatDataParts(parts: ReadonlyArray<{ bytes: Uint8Array; binary: boolean }>): Uint8Array<ArrayBuffer> {
	if (parts.length === 1) {
		const out = new Uint8Array(parts[0]!.bytes.byteLength);
		out.set(parts[0]!.bytes);
		return out;
	}
	const sep = 0x26; // '&'
	let total = 0;
	for (let i = 0; i < parts.length; i++) {
		if (i > 0) total += 1;
		total += parts[i]!.bytes.byteLength;
	}
	const out = new Uint8Array(total);
	let off = 0;
	for (let i = 0; i < parts.length; i++) {
		if (i > 0) out[off++] = sep;
		out.set(parts[i]!.bytes, off);
		off += parts[i]!.bytes.byteLength;
	}
	return out;
}

function concatChunks(chunks: readonly Uint8Array[], totalBytes: number): Uint8Array {
	if (chunks.length === 0) return new Uint8Array(0);
	if (chunks.length === 1) return chunks[0]!;
	const out = new Uint8Array(totalBytes);
	let off = 0;
	for (const c of chunks) {
		out.set(c, off);
		off += c.byteLength;
	}
	return out;
}

export function createCurlCommand(opts: CurlCommandOptions = {}): HostCommand {
	const fetchFn = opts.fetch ?? globalThis.fetch.bind(globalThis);
	const maxResponseBytes = opts.maxResponseBytes ?? DEFAULT_MAX_RESPONSE_BYTES;

	return async (req) => {
		const args = req.args;
		let method: string | null = null;
		const headers = new Headers();
		const dataParts: Array<{ bytes: Uint8Array; binary: boolean }> = [];
		let url: string | null = null;
		let silent = false;
		let showError = false;
		let includeHeaders = false;
		let headOnly = false;
		let failOnHttpError = false;
		let followRedirects = false;
		let verbose = false;
		let outputPath: string | null = null;
		let writeOut: string | null = null;
		let maxTimeSec: number | null = null;

		const nextArg = (i: number, flag: string): [string, number] => {
			if (i + 1 >= args.length) throw new CurlUsageError(`option ${flag}: requires parameter`);
			return [args[i + 1]!, i + 1];
		};

		const addHeader = (hv: string) => {
			const colon = hv.indexOf(":");
			if (colon > 0) {
				headers.append(hv.slice(0, colon).trim(), hv.slice(colon + 1).trim());
			}
		};

		const addData = async (flag: string, dv: string) => {
			const isBinary = flag === "--data-binary";
			const allowFile = flag !== "--data-raw";
			if (allowFile && dv.startsWith("@")) {
				if (!opts.readFile) {
					throw new Error(`Failed to open ${dv.slice(1)}`);
				}
				const fp = resolveGuestPath(req.cwd, dv.slice(1));
				const bytes = await opts.readFile(fp);
				if (!bytes) throw new Error(`Failed to open ${dv.slice(1)}`);
				dataParts.push({ bytes: bytes.slice(), binary: isBinary });
			} else {
				dataParts.push({ bytes: enc.encode(dv), binary: isBinary });
			}
			if (!method) method = "POST";
		};

		const setMaxTime = (t: string, flag: string) => {
			const parsed = Number.parseFloat(t);
			if (!Number.isFinite(parsed) || parsed <= 0) {
				throw new CurlUsageError(`option ${flag}: expected positive number, got ${t}`);
			}
			maxTimeSec = maxTimeSec === null ? parsed : Math.min(maxTimeSec, parsed);
		};

		try {
			for (let i = 0; i < args.length; i++) {
				const a = args[i]!;
				if (a === "--") {
					if (i + 1 < args.length) url = args[i + 1]!;
					break;
				}
				if (a === "-X" || a === "--request") {
					[method, i] = nextArg(i, a);
				} else if (a === "-H" || a === "--header") {
					let hv: string;
					[hv, i] = nextArg(i, a);
					addHeader(hv);
				} else if (a === "-d" || a === "--data" || a === "--data-raw" || a === "--data-binary") {
					let dv: string;
					[dv, i] = nextArg(i, a);
					await addData(a, dv);
				} else if (a === "-o" || a === "--output") {
					[outputPath, i] = nextArg(i, a);
				} else if (a === "-w" || a === "--write-out") {
					[writeOut, i] = nextArg(i, a);
				} else if (a === "-A" || a === "--user-agent") {
					let ua: string;
					[ua, i] = nextArg(i, a);
					headers.set("User-Agent", ua);
				} else if (a === "-u" || a === "--user") {
					let cred: string;
					[cred, i] = nextArg(i, a);
					headers.set("Authorization", `Basic ${btoa(cred)}`);
				} else if (a === "-m" || a === "--max-time" || a === "--connect-timeout") {
					let t: string;
					[t, i] = nextArg(i, a);
					setMaxTime(t, a);
				} else if (a === "--silent") {
					silent = true;
				} else if (a === "--show-error") {
					showError = true;
				} else if (a === "--include") {
					includeHeaders = true;
				} else if (a === "--head") {
					headOnly = true;
					method = "HEAD";
				} else if (a === "--fail") {
					failOnHttpError = true;
				} else if (a === "--location") {
					followRedirects = true;
				} else if (a === "--verbose") {
					verbose = true;
				} else if (a === "--compressed" || a === "-k" || a === "--insecure") {
					// Accepted for CLI compatibility.
				} else if (a === "-h" || a === "--help") {
					await writeChunk(req.stdout, "Usage: curl [options...] <url> (Workers fetch bridge)\n");
					return 0;
				} else if (a.startsWith("--")) {
					throw new CurlUsageError(`option ${a}: is unknown`);
				} else if (a.startsWith("-") && a.length > 1) {
					// Combined short flags like -fsSL, -sS, -iL, -sH "K: V", -ofile
					for (let j = 1; j < a.length; j++) {
						const ch = a[j]!;
						const restVal = a.slice(j + 1);
						if (ch === "s") silent = true;
						else if (ch === "S") showError = true;
						else if (ch === "i") includeHeaders = true;
						else if (ch === "I") {
							headOnly = true;
							method = "HEAD";
						} else if (ch === "f") failOnHttpError = true;
						else if (ch === "L") followRedirects = true;
						else if (ch === "v") verbose = true;
						else if (ch === "k") {
							// Accepted for CLI compatibility.
						} else if (ch === "X") {
							if (restVal) method = restVal;
							else [method, i] = nextArg(i, "-X");
							break;
						} else if (ch === "H") {
							let hv: string;
							if (restVal) hv = restVal;
							else [hv, i] = nextArg(i, "-H");
							addHeader(hv);
							break;
						} else if (ch === "d") {
							let dv: string;
							if (restVal) dv = restVal;
							else [dv, i] = nextArg(i, "-d");
							await addData("-d", dv);
							break;
						} else if (ch === "o") {
							if (restVal) outputPath = restVal;
							else [outputPath, i] = nextArg(i, "-o");
							break;
						} else if (ch === "w") {
							if (restVal) writeOut = restVal;
							else [writeOut, i] = nextArg(i, "-w");
							break;
						} else if (ch === "A") {
							let ua: string;
							if (restVal) ua = restVal;
							else [ua, i] = nextArg(i, "-A");
							headers.set("User-Agent", ua);
							break;
						} else if (ch === "u") {
							let cred: string;
							if (restVal) cred = restVal;
							else [cred, i] = nextArg(i, "-u");
							headers.set("Authorization", `Basic ${btoa(cred)}`);
							break;
						} else if (ch === "m") {
							let t: string;
							if (restVal) t = restVal;
							else [t, i] = nextArg(i, "-m");
							setMaxTime(t, "-m");
							break;
						} else {
							throw new CurlUsageError(`option -${ch}: is unknown`);
						}
					}
				} else {
					url = a;
				}
			}

			if (!url) {
				await writeChunk(req.stderr, "curl: try 'curl --help' for more information\n");
				return 2;
			}
			if (!/^https?:\/\//i.test(url)) {
				url = `http://${url}`;
			}

			const bodyBytes = dataParts.length > 0 ? concatDataParts(dataParts) : undefined;
			if (bodyBytes !== undefined && !headers.has("Content-Type")) {
				headers.set("Content-Type", "application/x-www-form-urlencoded");
			}

			const effectiveMethod = (method ?? "GET").toUpperCase();
			if (verbose) {
				await writeChunk(req.stderr, `> ${effectiveMethod} ${url}\n`);
			}

			const controller = new AbortController();
			let timedOut = false;
			const onGuestAbort = () => controller.abort(req.signal.reason);
			if (req.signal.aborted) {
				controller.abort(req.signal.reason);
			} else {
				req.signal.addEventListener("abort", onGuestAbort, { once: true });
			}
			const timer =
				maxTimeSec !== null
					? setTimeout(() => {
							timedOut = true;
							controller.abort(new CurlTimeoutError(`Operation timed out after ${Math.round(maxTimeSec * 1000)} milliseconds`));
						}, Math.round(maxTimeSec * 1000))
					: null;

			try {
				const res = await fetchFn(url, {
					method: effectiveMethod,
					headers,
					...(bodyBytes !== undefined && effectiveMethod !== "GET" && effectiveMethod !== "HEAD"
						? { body: bodyBytes }
						: {}),
					redirect: followRedirects ? "follow" : "manual",
					signal: controller.signal,
				});

				if (verbose) {
					await writeChunk(req.stderr, `< HTTP/1.1 ${res.status} ${res.statusText}\n`);
					for (const [k, v] of res.headers) {
						await writeChunk(req.stderr, `< ${k}: ${v}\n`);
					}
				}

				if (failOnHttpError && res.status >= 400) {
					await res.body?.cancel().catch(() => {});
					if (!silent || showError) {
						await writeChunk(
							req.stderr,
							`curl: (22) The requested URL returned error: ${res.status}\n`,
						);
					}
					return 22;
				}

				if (includeHeaders || headOnly) {
					let headText = `HTTP/1.1 ${res.status} ${res.statusText}\r\n`;
					for (const [k, v] of res.headers) {
						headText += `${k}: ${v}\r\n`;
					}
					headText += "\r\n";
					await writeChunk(req.stdout, headText);
				}

				let downloadedBytes = 0;
				if (!headOnly) {
					const contentLengthHeader = res.headers.get("content-length");
					if (contentLengthHeader) {
						const declaredLen = Number.parseInt(contentLengthHeader, 10);
						if (Number.isFinite(declaredLen) && declaredLen > maxResponseBytes) {
							await res.body?.cancel().catch(() => {});
							throw new CurlSizeLimitError(
								`(63) Maximum file size exceeded (${declaredLen} > ${maxResponseBytes} bytes)`,
							);
						}
					}

					const writeToFile = Boolean(outputPath && outputPath !== "-" && opts.writeFile);
					const fileChunks: Uint8Array[] = [];
					const stdoutWriter = writeToFile ? null : req.stdout.getWriter();

					try {
						if (res.body) {
							const reader = res.body.getReader();
							const onAbortRead = () => {
								void reader.cancel(controller.signal.reason).catch(() => {});
							};
							controller.signal.addEventListener("abort", onAbortRead, { once: true });
							try {
								for (;;) {
									if (controller.signal.aborted) {
										throw timedOut
											? new CurlTimeoutError(`Operation timed out after ${Math.round((maxTimeSec ?? 0) * 1000)} milliseconds`)
											: (controller.signal.reason ?? new Error("aborted"));
									}
									const { done, value } = await reader.read();
									if (controller.signal.aborted) {
										throw timedOut
											? new CurlTimeoutError(`Operation timed out after ${Math.round((maxTimeSec ?? 0) * 1000)} milliseconds`)
											: (controller.signal.reason ?? new Error("aborted"));
									}
									if (done) break;
									if (!value || value.byteLength === 0) continue;
									if (downloadedBytes + value.byteLength > maxResponseBytes) {
										await reader.cancel().catch(() => {});
										throw new CurlSizeLimitError(
											`(63) Maximum file size exceeded (>${maxResponseBytes} bytes)`,
										);
									}
									downloadedBytes += value.byteLength;
									if (writeToFile) {
										fileChunks.push(value.slice());
									} else {
										await stdoutWriter!.write(value);
									}
								}
							} finally {
								controller.signal.removeEventListener("abort", onAbortRead);
								reader.releaseLock();
							}
						}
					} finally {
						stdoutWriter?.releaseLock();
					}

					if (writeToFile) {
						await opts.writeFile!(resolveGuestPath(req.cwd, outputPath!), concatChunks(fileChunks, downloadedBytes));
					}
				} else {
					await res.body?.cancel().catch(() => {});
				}

				if (writeOut) {
					const expanded = writeOut
						.replaceAll("\\n", "\n")
						.replaceAll("%{http_code}", String(res.status))
						.replaceAll("%{url_effective}", res.url || url)
						.replaceAll("%{size_download}", String(downloadedBytes));
					await writeChunk(req.stdout, expanded);
				}
				return 0;
			} finally {
				if (timer) clearTimeout(timer);
				req.signal.removeEventListener("abort", onGuestAbort);
			}
		} catch (err) {
			if (err instanceof CurlUsageError) {
				await writeChunk(req.stderr, `curl: ${err.message}\n`);
				return 2;
			}
			if (err instanceof CurlSizeLimitError) {
				if (!silent || showError) {
					await writeChunk(req.stderr, `curl: ${err.message}\n`);
				}
				return 63;
			}
			if (err instanceof CurlTimeoutError) {
				if (!silent || showError) {
					await writeChunk(req.stderr, `curl: (28) ${err.message}\n`);
				}
				return 28;
			}
			if (!silent || showError) {
				const message = err instanceof Error ? err.message : String(err);
				await writeChunk(req.stderr, `curl: ${message}\n`);
			}
			return 7;
		}
	};
}
