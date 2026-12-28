// SPDX-License-Identifier: MIT
// Built-in `curl` HostCommand for Cloudflare Worker Linux 7.4 guests.
// Provides full HTTP/HTTPS/TLS support via Workers `fetch()` at `/run/kw/bin/curl`
// (and yields automatically to `/usr/bin/curl` when native wasm64 curl is on the tools disk).

import type { HostCommand } from "../../unkernel/js/core/commands.ts";

export interface CurlCommandOptions {
	fetch?: typeof globalThis.fetch;
	writeFile?: (path: string, data: Uint8Array) => Promise<void>;
	readFile?: (path: string) => Promise<Uint8Array | null>;
}

const enc = new TextEncoder();
const dec = new TextDecoder();

function resolveGuestPath(cwd: string, p: string): string {
	if (p.startsWith("/")) return p;
	const base = cwd.replace(/\/+$/, "") || "/";
	return `${base}/${p}`;
}

export function createCurlCommand(opts: CurlCommandOptions = {}): HostCommand {
	const fetchFn = opts.fetch ?? globalThis.fetch.bind(globalThis);

	return async (req) => {
		const args = req.args;
		let method: string | null = null;
		const headers = new Headers();
		const dataParts: string[] = [];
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
			if (i + 1 >= args.length) throw new Error(`curl: option ${flag}: requires parameter`);
			return [args[i + 1]!, i + 1];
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
					const colon = hv.indexOf(":");
					if (colon > 0) {
						headers.append(hv.slice(0, colon).trim(), hv.slice(colon + 1).trim());
					}
				} else if (a === "-d" || a === "--data" || a === "--data-raw" || a === "--data-binary") {
					let dv: string;
					[dv, i] = nextArg(i, a);
					if (a !== "--data-raw" && dv.startsWith("@") && opts.readFile) {
						const fp = resolveGuestPath(req.cwd, dv.slice(1));
						const bytes = await opts.readFile(fp);
						if (!bytes) throw new Error(`curl: Failed to open ${dv.slice(1)}`);
						dataParts.push(dec.decode(bytes));
					} else {
						dataParts.push(dv);
					}
					if (!method) method = "POST";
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
					const parsed = Number.parseFloat(t);
					if (Number.isFinite(parsed) && parsed > 0) maxTimeSec = parsed;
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
					await req.stdout.write(
						enc.encode("Usage: curl [options...] <url> (Workers fetch bridge)\n"),
					);
					return 0;
				} else if (a.startsWith("-") && !a.startsWith("--") && a.length > 1) {
					// Combined short flags like -fsSL, -sS, -iL
					for (let j = 1; j < a.length; j++) {
						const ch = a[j]!;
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
							// ignore
						} else if (ch === "X") {
							method = a.slice(j + 1) || nextArg(i, "-X")[0];
							if (!a.slice(j + 1)) i++;
							break;
						} else if (ch === "o") {
							outputPath = a.slice(j + 1) || nextArg(i, "-o")[0];
							if (!a.slice(j + 1)) i++;
							break;
						}
					}
				} else if (!a.startsWith("-")) {
					url = a;
				}
			}

			if (!url) {
				await req.stderr.write(enc.encode("curl: try 'curl --help' for more information\n"));
				return 2;
			}
			if (!/^https?:\/\//i.test(url)) {
				url = `http://${url}`;
			}

			const bodyStr = dataParts.length > 0 ? dataParts.join("&") : undefined;
			if (bodyStr !== undefined && !headers.has("Content-Type")) {
				headers.set("Content-Type", "application/x-www-form-urlencoded");
			}

			const effectiveMethod = (method ?? "GET").toUpperCase();
			if (verbose) {
				await req.stderr.write(enc.encode(`> ${effectiveMethod} ${url}\n`));
			}

			const controller = new AbortController();
			const timer =
				maxTimeSec !== null
					? setTimeout(() => controller.abort(), Math.round(maxTimeSec * 1000))
					: null;
			let res: Response;
			try {
				res = await fetchFn(url, {
					method: effectiveMethod,
					headers,
					...(bodyStr !== undefined && effectiveMethod !== "GET" && effectiveMethod !== "HEAD"
						? { body: bodyStr }
						: {}),
					redirect: followRedirects ? "follow" : "manual",
					signal: controller.signal,
				});
			} finally {
				if (timer) clearTimeout(timer);
			}

			if (verbose) {
				await req.stderr.write(enc.encode(`< HTTP/1.1 ${res.status} ${res.statusText}\n`));
				for (const [k, v] of res.headers) {
					await req.stderr.write(enc.encode(`< ${k}: ${v}\n`));
				}
			}

			if (failOnHttpError && res.status >= 400) {
				if (!silent || showError) {
					await req.stderr.write(
						enc.encode(`curl: (22) The requested URL returned error: ${res.status}\n`),
					);
				}
				return 22;
			}

			const bodyBytes = headOnly ? new Uint8Array(0) : new Uint8Array(await res.arrayBuffer());

			if (includeHeaders || headOnly) {
				let headText = `HTTP/1.1 ${res.status} ${res.statusText}\r\n`;
				for (const [k, v] of res.headers) {
					headText += `${k}: ${v}\r\n`;
				}
				headText += "\r\n";
				await req.stdout.write(enc.encode(headText));
			}

			if (!headOnly) {
				if (outputPath && outputPath !== "-" && opts.writeFile) {
					await opts.writeFile(resolveGuestPath(req.cwd, outputPath), bodyBytes);
				} else if (bodyBytes.byteLength > 0) {
					await req.stdout.write(bodyBytes);
				}
			}

			if (writeOut) {
				const expanded = writeOut
					.replaceAll("\\n", "\n")
					.replaceAll("%{http_code}", String(res.status))
					.replaceAll("%{url_effective}", res.url || url)
					.replaceAll("%{size_download}", String(bodyBytes.byteLength));
				await req.stdout.write(enc.encode(expanded));
			}
			return 0;
		} catch (err) {
			if (!silent || showError) {
				const message = err instanceof Error ? err.message : String(err);
				await req.stderr.write(enc.encode(`curl: ${message}\n`));
			}
			return 7;
		}
	};
}
