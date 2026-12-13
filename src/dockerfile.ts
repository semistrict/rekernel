// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Parser for Rekernelfile / Dockerfile build recipes.

import { readFileSync } from "node:fs";

export interface CopyStep {
	sources: string[];
	dest: string;
}

export interface RekernelSpec {
	from: string;
	memoryMiB: number;
	env: Record<string, string>;
	copies: CopyStep[];
	runs: string[];
	profile?: string;
	entrypoint: string[];
	cmd: string[];
}

function parseJsonOrShellArgs(raw: string): string[] {
	const trimmed = raw.trim();
	if (trimmed.startsWith("[")) {
		const parsed = JSON.parse(trimmed);
		if (!Array.isArray(parsed) || !parsed.every((x) => typeof x === "string")) {
			throw new Error(`invalid JSON array argument: ${trimmed}`);
		}
		return parsed;
	}
	return ["/bin/sh", "-c", trimmed];
}

function splitTokens(s: string): string[] {
	const out: string[] = [];
	let cur = "";
	let quote: "'" | '"' | null = null;
	for (let i = 0; i < s.length; i++) {
		const ch = s[i]!;
		if (quote) {
			if (ch === "\\" && quote === '"' && i + 1 < s.length) {
				cur += s[++i]!;
			} else if (ch === quote) {
				quote = null;
			} else {
				cur += ch;
			}
		} else if (ch === '"' || ch === "'") {
			quote = ch;
		} else if (/\s/.test(ch)) {
			if (cur.length > 0) {
				out.push(cur);
				cur = "";
			}
		} else {
			cur += ch;
		}
	}
	if (quote) throw new Error(`unterminated quote in: ${s}`);
	if (cur.length > 0) out.push(cur);
	return out;
}

export function parseRekernelfile(content: string): RekernelSpec {
	const spec: RekernelSpec = {
		from: "unkernel/fs-hardened",
		memoryMiB: 128,
		env: {},
		copies: [],
		runs: [],
		entrypoint: [],
		cmd: [],
	};

	// Join backslash-continued lines
	const rawLines = content.split(/\r?\n/);
	const logicalLines: { lineNo: number; text: string }[] = [];
	for (let i = 0; i < rawLines.length; i++) {
		let line = rawLines[i]!.trim();
		const startNo = i + 1;
		if (!line || line.startsWith("#")) continue;
		while (line.endsWith("\\") && i + 1 < rawLines.length) {
			line = `${line.slice(0, -1).trimEnd()} ${rawLines[++i]!.trim()}`;
		}
		logicalLines.push({ lineNo: startNo, text: line });
	}

	for (const { lineNo, text } of logicalLines) {
		const m = /^([A-Za-z_][A-Za-z0-9_-]*)\s+(.*)$/.exec(text);
		if (!m) throw new Error(`line ${lineNo}: invalid instruction: ${text}`);
		const op = m[1]!.toUpperCase();
		const rest = m[2]!.trim();

		switch (op) {
		case "FROM":
			spec.from = rest;
			break;
		case "MEMORY": {
			const n = Number.parseInt(rest.replace(/MiB$/i, "").trim(), 10);
			if (!Number.isFinite(n) || n < 16) throw new Error(`line ${lineNo}: invalid MEMORY: ${rest}`);
			spec.memoryMiB = n;
			break;
		}
		case "ENV": {
			const eq = rest.indexOf("=");
			if (eq > 0 && !/\s/.test(rest.slice(0, eq))) {
				for (const tok of splitTokens(rest)) {
					const idx = tok.indexOf("=");
					if (idx <= 0) throw new Error(`line ${lineNo}: invalid ENV token: ${tok}`);
					spec.env[tok.slice(0, idx)] = tok.slice(idx + 1);
				}
			} else {
				const sp = rest.search(/\s/);
				if (sp <= 0) throw new Error(`line ${lineNo}: invalid ENV: ${rest}`);
				spec.env[rest.slice(0, sp)] = rest.slice(sp).trim();
			}
			break;
		}
		case "COPY": {
			const toks = splitTokens(rest);
			if (toks.length < 2) throw new Error(`line ${lineNo}: COPY needs <src...> <dst>`);
			spec.copies.push({
				sources: toks.slice(0, -1),
				dest: toks[toks.length - 1]!,
			});
			break;
		}
		case "RUN":
			spec.runs.push(rest);
			break;
		case "PROFILE":
			spec.profile = rest;
			break;
		case "ENTRYPOINT":
			spec.entrypoint = parseJsonOrShellArgs(rest);
			break;
		case "CMD":
			spec.cmd = parseJsonOrShellArgs(rest);
			break;
		default:
			throw new Error(`line ${lineNo}: unsupported instruction ${op}`);
		}
	}

	return spec;
}

export function loadRekernelfile(filePath: string): RekernelSpec {
	return parseRekernelfile(readFileSync(filePath, "utf8"));
}
