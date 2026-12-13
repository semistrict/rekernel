// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
// Parser for Rekernelfile / Dockerfile build recipes.

import { readFileSync } from "node:fs";
import path from "node:path";

export interface CopyStep {
	sources: string[];
	dest: string;
}

export type BuildStep =
	| { kind: "env"; env: Record<string, string> }
	| { kind: "workdir"; dir: string }
	| { kind: "copy"; sources: string[]; dest: string }
	| { kind: "run"; command: string };

export interface RekernelSpec {
	from: string;
	kernel?: string;
	memoryMiB: number;
	env: Record<string, string>;
	workdir?: string;
	copies: CopyStep[];
	runs: string[];
	steps: BuildStep[];
	programs: Record<string, string[]>;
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
		steps: [],
		programs: {},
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

	let curWorkdir = "/";
	for (const { lineNo, text } of logicalLines) {
		const m = /^([A-Za-z_][A-Za-z0-9_-]*)\s+(.*)$/.exec(text);
		if (!m) throw new Error(`line ${lineNo}: invalid instruction: ${text}`);
		const op = m[1]!.toUpperCase();
		const rest = m[2]!.trim();

		switch (op) {
		case "FROM":
			spec.from = rest;
			break;
		case "KERNEL":
			spec.kernel = rest;
			break;
		case "MEMORY": {
			const n = Number.parseInt(rest.replace(/MiB$/i, "").trim(), 10);
			if (!Number.isFinite(n) || n < 16) throw new Error(`line ${lineNo}: invalid MEMORY: ${rest}`);
			spec.memoryMiB = n;
			break;
		}
		case "WORKDIR": {
			const toks = splitTokens(rest);
			if (toks.length !== 1 || !toks[0]) throw new Error(`line ${lineNo}: invalid WORKDIR: ${rest}`);
			const dir = toks[0]!;
			curWorkdir = dir.startsWith("/") ? path.posix.normalize(dir) : path.posix.resolve(curWorkdir, dir);
			spec.workdir = curWorkdir;
			spec.steps.push({ kind: "workdir", dir: curWorkdir });
			break;
		}
		case "ENV": {
			const stepEnv: Record<string, string> = {};
			const eq = rest.indexOf("=");
			if (eq > 0 && !/\s/.test(rest.slice(0, eq))) {
				for (const tok of splitTokens(rest)) {
					const idx = tok.indexOf("=");
					if (idx <= 0) throw new Error(`line ${lineNo}: invalid ENV token: ${tok}`);
					const k = tok.slice(0, idx);
					const v = tok.slice(idx + 1);
					spec.env[k] = v;
					stepEnv[k] = v;
				}
			} else {
				const sp = rest.search(/\s/);
				if (sp <= 0) throw new Error(`line ${lineNo}: invalid ENV: ${rest}`);
				const k = rest.slice(0, sp);
				const v = rest.slice(sp).trim();
				spec.env[k] = v;
				stepEnv[k] = v;
			}
			spec.steps.push({ kind: "env", env: stepEnv });
			break;
		}
		case "COPY": {
			const toks = splitTokens(rest);
			if (toks.length < 2) throw new Error(`line ${lineNo}: COPY needs <src...> <dst>`);
			const step: CopyStep = {
				sources: toks.slice(0, -1),
				dest: toks[toks.length - 1]!,
			};
			spec.copies.push(step);
			spec.steps.push({ kind: "copy", sources: step.sources, dest: step.dest });
			break;
		}
		case "RUN":
			spec.runs.push(rest);
			spec.steps.push({ kind: "run", command: rest });
			break;
		case "PROGRAM": {
			const toks = splitTokens(rest);
			if (toks.length < 2) throw new Error(`line ${lineNo}: PROGRAM needs <guest-path> <src...>`);
			const guestPath = toks[0]!;
			spec.programs[guestPath] = [...(spec.programs[guestPath] ?? []), ...toks.slice(1)];
			break;
		}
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
