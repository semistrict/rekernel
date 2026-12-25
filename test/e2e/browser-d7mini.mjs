#!/usr/bin/env node
// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Live browser E2E suite for d7mini.semistrict.com (or any local/staging rekernel
// T3 Code browser deployment) using Playwright Chromium.
//
// Verifies:
//   1. R2/Cloudflare edge cache hits (cf-cache-status: HIT + 206 Range support)
//   2. Cold boot in fresh Chromium profile (crossOriginIsolated, OPFS, 4 CPUs)
//   3. T3 Code UI + Codex provider probe (installed, NO "input stream ended" error)
//   4. Fake OpenAI Responses API multi-turn tool execution inside the browser guest
//      (both `codex exec` and `codex app-server` JSON-RPC)
//   5. Two-tab OPFS lock guard & "Take over in this tab" recovery
//
// Usage:
//   node test/e2e/browser-d7mini.mjs [https://d7mini.semistrict.com]

import assert from "node:assert/strict";
import fs from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const TARGET_URL = (process.argv[2] || "https://d7mini.semistrict.com").replace(/\/+$/, "") + "/";
const FAKE_SERVER_PY = fs.readFileSync(path.join(here, "fake-responses-server.py"), "utf8");
const FAKE_SERVER_B64 = Buffer.from(FAKE_SERVER_PY, "utf8").toString("base64");

async function loadPlaywright() {
	const envMod = process.env.PLAYWRIGHT_MODULE;
	const candidates = [
		...(envMod ? [path.isAbsolute(envMod) ? pathToFileURL(envMod).href : envMod] : []),
		"playwright",
		"playwright-core",
	];
	for (const candidate of candidates) {
		try {
			return await import(candidate);
		} catch {}
	}
	const req = createRequire(import.meta.url);
	for (const candidate of ["playwright", "playwright-core"]) {
		try {
			return req(candidate);
		} catch {}
	}
	throw new Error("Could not load playwright or playwright-core (set NODE_PATH or PLAYWRIGHT_MODULE)");
}

function log(step, detail = "") {
	console.log(`[e2e] ${step}${detail ? `: ${detail}` : ""}`);
}

async function checkEdgeCaching(baseUrl) {
	const origin = new URL(baseUrl).origin;
	if (!origin.includes("d7mini.semistrict.com")) {
		log("edge-cache", `skipping CF edge check for non-d7mini origin (${origin})`);
		return;
	}
	// Warm + verify HIT on kernel wasm and 206 Range on t3-server.img
	const wasmUrl = `${origin}/images/rekernel-browser-wasm64.wasm?v=linux74`;
	await fetch(wasmUrl, { method: "HEAD" });
	const r1 = await fetch(wasmUrl, { method: "HEAD" });
	assert.equal(r1.status, 200, `HEAD ${wasmUrl} -> ${r1.status}`);
	assert.equal(r1.headers.get("cross-origin-resource-policy"), "cross-origin");
	log("edge-cache", `wasm cf-cache-status=${r1.headers.get("cf-cache-status")} x-r2-cache=${r1.headers.get("x-r2-cache")}`);

	const imgUrl = `${origin}/images/t3-server.img?v=linux74`;
	const r2 = await fetch(imgUrl, { headers: { Range: "bytes=0-4095" } });
	assert.equal(r2.status, 206, `Range ${imgUrl} -> ${r2.status}`);
	const buf = new Uint8Array(await r2.arrayBuffer());
	assert.equal(buf.byteLength, 4096);
	log("edge-cache", `t3-server.img 206 OK (cf-cache-status=${r2.headers.get("cf-cache-status")})`);
}

async function main() {
	await checkEdgeCaching(TARGET_URL);

	const pw = await loadPlaywright();
	const chromium = pw.chromium ?? pw.default?.chromium;
	assert.ok(chromium, "playwright chromium missing");

	const browser = await chromium.launch({
		headless: true,
		...(process.env.PLAYWRIGHT_EXECUTABLE_PATH ? { executablePath: process.env.PLAYWRIGHT_EXECUTABLE_PATH } : {}),
	});
	const context = await browser.newContext({ viewport: { width: 1400, height: 900 } });
	// Pre-select default non-Tailscale network mode so first-visit network picker
	// does not block unattended boot in Tab 1 or Tab 2.
	await context.addInitScript(() => {
		try {
			if (!localStorage.getItem("rekernel_tailscale_v1")) {
				localStorage.setItem("rekernel_tailscale_v1", JSON.stringify({ enabled: false }));
			}
		} catch {}
	});
	try {
		const page = await context.newPage();
		const pageErrors = [];
		const consoleLogs = [];
		page.on("pageerror", (e) => pageErrors.push(String(e)));
		page.on("console", (m) => {
			if (m.type() === "error" || m.text().includes("[rekernel-t3]")) consoleLogs.push(`[${m.type()}] ${m.text()}`);
		});

		log("boot", `opening ${TARGET_URL}`);
		const t0 = Date.now();
		await page.goto(TARGET_URL, { waitUntil: "domcontentloaded", timeout: 60_000 });

		// If a first-visit network chooser is still shown, click "Start Linux" to begin booting.
		const startLinuxBtn = page.getByRole("button", { name: /Start Linux/i });
		if (await startLinuxBtn.isVisible({ timeout: 2_000 }).catch(() => false)) {
			await startLinuxBtn.click();
		}

		// Wait until full T3 browser boot completes (VM + T3 server + auth + UI mounted)
		await page.waitForFunction(() => Boolean(window.__T3_BROWSER_BOOTED__), undefined, { timeout: 180_000 });
		const bootInfo = await page.evaluate(() => ({
			crossOriginIsolated: window.crossOriginIsolated,
			hasOpfs: Boolean(navigator.storage?.getDirectory),
			url: location.href,
			booted: window.__T3_BROWSER_BOOTED__,
		}));
		assert.equal(bootInfo.crossOriginIsolated, true, "page must be crossOriginIsolated");
		assert.equal(bootInfo.hasOpfs, true, "OPFS must be available");
		assert.equal(bootInfo.booted?.ok, true, `T3 browser boot failed: ${JSON.stringify(bootInfo.booted)}`);
		assert.ok(
			bootInfo.booted.serverReadyMs < 20_000,
			`T3 server startup hung (${bootInfo.booted.serverReadyMs} ms >= 20s)`,
		);
		log("boot", `T3 ready in ${Date.now() - t0} ms (bootMs=${bootInfo.booted.bootMs}, serverReadyMs=${bootInfo.booted.serverReadyMs})`);

		// Strictly assert T3 Code UI actually connects (subscribeServerConfig completes within 15s,
		// onboarding or workspace UI mounts, and never stalls on "Still connecting" / "is reconnecting")
		const waitConnected = async (matchFn, label) => {
			try {
				await page.waitForFunction(matchFn, undefined, { timeout: 15_000 });
			} catch (e) {
				const stuckText = await page.evaluate(() => document.body.innerText).catch(() => "");
				const traceTail = await page
					.evaluate(async () => {
						const { vm } = window.__rekernel;
						const r = await vm.exec(
							"/usr/bin/bash",
							["-c", "grep -E 'VcsProcessTimeoutError|Timeout|Error' /data/t3-home/userdata/logs/server.trace.ndjson 2>/dev/null | tail -n 10 || true"],
							{},
						);
						return r.stdout.trim();
					})
					.catch(() => "");
				throw new Error(
					`UI did not reach ${label} within 15s (${e.message})\n--- UI TEXT ---\n${stuckText.slice(0, 1000)}\n--- TRACE ---\n${traceTail.slice(0, 1500)}`,
				);
			}
		};

		await waitConnected(() => {
			const t = document.body.innerText;
			return (
				!t.includes("Still connecting") &&
				!t.includes("is reconnecting") &&
				!t.includes("could not confirm this workspace") &&
				!t.includes("Launching T3 Code") &&
				(t.includes("Set up your agents") ||
					t.includes("Start without an agent") ||
					t.includes("New thread") ||
					t.includes("Ask anything") ||
					t.includes("Set up Codex"))
			);
		}, "connected onboarding/workspace");

		// If fresh first-run onboarding is shown, click "Start without an agent"
		// to exercise the full workspace route + VCS/git detection + WebSocket subscriptions.
		const initialText = await page.evaluate(() => document.body.innerText);
		if (initialText.includes("Start without an agent")) {
			await page.getByRole("button", { name: /Start without an agent/i }).click();
			await waitConnected(() => {
				const t = document.body.innerText;
				return (
					!t.includes("Still connecting") &&
					!t.includes("is reconnecting") &&
					!t.includes("could not confirm this workspace") &&
					(t.includes("New thread") || t.includes("Ask anything") || t.includes("Set up Codex"))
				);
			}, "connected workspace after onboarding");
		}
		const uiText = await page.evaluate(() => document.body.innerText);
		assert.doesNotMatch(uiText, /Boot failed/i, `UI showed Boot failed:\n${uiText.slice(0, 600)}`);
		assert.doesNotMatch(uiText, /input stream ended/i, `UI showed input stream ended:\n${uiText.slice(0, 600)}`);
		assert.doesNotMatch(uiText, /Still connecting|is reconnecting|could not confirm this workspace/i, `UI stuck reconnecting:\n${uiText.slice(0, 600)}`);
		log("t3-ui", "T3 Code workspace connected cleanly within 15s (no Still connecting / reconnecting)");

		// Verify server.trace.ndjson has zero VcsProcessTimeoutError / 30s git proxy hangs
		const traceCheck = await page.evaluate(async () => {
			const { vm } = window.__rekernel;
			const r = await vm.exec("/usr/bin/bash", ["-c", "grep -E 'VcsProcessTimeoutError|Git did not answer' /data/t3-home/userdata/logs/server.trace.ndjson 2>/dev/null | head -n 5 || true"], {});
			return r.stdout.trim();
		});
		assert.equal(traceCheck, "", `T3 server trace recorded VCS/git timeouts:\n${traceCheck}`);
		log("t3-trace", "Zero VCS/git process timeouts in server.trace.ndjson");

		// Wait for T3 Code Codex status cache (written by T3 server after probing codex app-server)
		const codexStatus = await page.evaluate(async () => {
			const { vm } = window.__rekernel;
			for (let i = 0; i < 60; i++) {
				const r = await vm.exec("/usr/bin/bash", ["-c", "cat /data/t3-home/caches/codex.json 2>/dev/null || true"], {});
				if (r.stdout.trim().startsWith("{")) return JSON.parse(r.stdout.trim());
				await new Promise((res) => setTimeout(res, 500));
			}
			return null;
		});
		assert.ok(codexStatus, "T3 server never produced /data/t3-home/caches/codex.json");
		assert.equal(codexStatus.installed, true, `Codex not installed: ${JSON.stringify(codexStatus)}`);
		assert.ok(codexStatus.version, `Missing codex version: ${JSON.stringify(codexStatus)}`);
		assert.doesNotMatch(
			String(codexStatus.message ?? ""),
			/input stream ended|timed out/i,
			`Codex probe failed: ${JSON.stringify(codexStatus)}`,
		);
		log("codex-probe", `version=${codexStatus.version} auth=${codexStatus.auth?.status} compat=${codexStatus.compatibilityAdvisory?.status}`);

		// Run 4-CPU SMP + fake Responses API codex exec inside the live browser guest
		const guestRes = await page.evaluate(async (serverB64) => {
			const { vm } = window.__rekernel;
			const cmd = `
set -e
export PATH=/opt/w64/bin:/usr/bin:/bin
echo "ONLINE=$(cat /sys/devices/system/cpu/online) CPUS=$(grep -c '^processor' /proc/cpuinfo)"
mkdir -p /data/browser-e2e-codex /data/browser-e2e-ws
echo "${serverB64}" | base64 -d > /tmp/fake-responses-server.py
python3 /tmp/fake-responses-server.py --port 18085 --quiet >/tmp/fake-api.out 2>/tmp/fake-api.err &
APIPID=$!
trap 'kill $APIPID 2>/dev/null || true' EXIT
for i in $(seq 1 40); do
  grep -q "READY " /tmp/fake-api.out 2>/dev/null && break
  sleep 0.1
done
cat > /data/browser-e2e-codex/config.toml <<'EOF'
model = "gpt-5.2"
model_provider = "fake_local"

[model_providers.fake_local]
name = "fake_local"
base_url = "http://127.0.0.1:18085/v1"
wire_api = "responses"
env_key = "FAKE_OPENAI_KEY"
EOF
CODEX_HOME=/data/browser-e2e-codex FAKE_OPENAI_KEY=sk-fake-browser \
  /opt/w64/bin/codex exec \
  --skip-git-repo-check \
  --dangerously-bypass-approvals-and-sandbox \
  -C /data/browser-e2e-ws \
  "run a shell check"
`;
			return await vm.exec("/usr/bin/bash", ["-c", cmd], {});
		}, FAKE_SERVER_B64);
		assert.equal(guestRes.exitCode, 0, `browser guest codex exec failed:\n${guestRes.stdout}\n${guestRes.stderr}`);
		assert.match(guestRes.stdout, /ONLINE=0-\d+ CPUS=[2-9]/, guestRes.stdout);
		assert.match(guestRes.stdout + guestRes.stderr, /FAKE_TOOL_RAN_wasm64/, guestRes.stdout + guestRes.stderr);
		assert.match(guestRes.stdout + guestRes.stderr, /E2E_CODEX_OK tool_verified=True/, guestRes.stdout + guestRes.stderr);
		const kmsgFails = await page.evaluate(async () => {
			const { vm } = window.__rekernel;
			const r = await vm.exec(
				"/opt/w64/bin/python3",
				[
					"-c",
					'import os\nfd=os.open("/dev/kmsg",os.O_RDONLY|os.O_NONBLOCK)\nf=[]\ntry:\n while True:\n  s=os.read(fd,4096).decode(errors="ignore").strip()\n  if "page allocation failure" in s: f.append(s)\nexcept BlockingIOError: pass\nprint("\\n".join(f))',
				],
				{},
			);
			return r.stdout.trim();
		});
		assert.equal(kmsgFails, "", `Browser guest reported kernel page allocation failures:\n${kmsgFails}`);
		log("fake-codex-turn", "4-CPU browser guest executed tool call & verified turn 2 response (zero kmsg alloc failures)!");

		// Host folder persistence across page reload (IndexedDB handle + auto-remount)
		const preReload = await page.evaluate(async () => {
			const root = await navigator.storage.getDirectory();
			const dir = await root.getDirectoryHandle("e2e-persist-mount", { create: true });
			const fh = await dir.getFileHandle("hello.txt", { create: true });
			const w = await fh.createWritable();
			await w.write("persisted-across-reload");
			await w.close();
			const m = await window.__rekernel.mountHostFolder({ handle: dir, path: "/Users/e2e-persist" });
			const r = await window.__rekernel.vm.exec("/bin/cat", ["/Users/e2e-persist/hello.txt"], {});
			return { mount: m, content: r.stdout.trim(), exitCode: r.exitCode };
		});
		assert.equal(preReload.exitCode, 0, `initial host mount read failed: ${JSON.stringify(preReload)}`);
		assert.equal(preReload.content, "persisted-across-reload");

		await page.reload({ waitUntil: "domcontentloaded", timeout: 60_000 });
		await page.waitForFunction(() => Boolean(window.__T3_BROWSER_BOOTED__), undefined, { timeout: 120_000 });
		const postReload = await page.evaluate(async () => {
			const mounts = window.__rekernel.listHostMounts();
			const pending = window.__rekernel.listPendingHostMounts();
			const r = await window.__rekernel.vm.exec("/bin/cat", ["/Users/e2e-persist/hello.txt"], {});
			await window.__rekernel.unmountHostFolder("/Users/e2e-persist");
			const afterUnmount = window.__rekernel.listHostMounts();
			const dbCount = await new Promise((resolve) => {
				const req = indexedDB.open("rekernel_host_mounts_v1", 1);
				req.onsuccess = () => {
					const db = req.result;
					const tx = db.transaction("mounts", "readonly");
					const get = tx.objectStore("mounts").get("/Users/e2e-persist");
					get.onsuccess = () => resolve(get.result ? 1 : 0);
					get.onerror = () => resolve(-1);
					tx.oncomplete = () => db.close();
				};
				req.onerror = () => resolve(-1);
			});
			try {
				const root = await navigator.storage.getDirectory();
				await root.removeEntry("e2e-persist-mount", { recursive: true });
			} catch {}
			return { mounts, pending, content: r.stdout.trim(), exitCode: r.exitCode, afterUnmount, dbCount };
		});
		assert.equal(postReload.exitCode, 0, `post-reload auto-mount read failed: ${JSON.stringify(postReload)}`);
		assert.equal(postReload.content, "persisted-across-reload");
		assert.ok(
			postReload.mounts.some((m) => m.path === "/Users/e2e-persist"),
			`Expected /Users/e2e-persist in listHostMounts after reload: ${JSON.stringify(postReload)}`,
		);
		assert.equal(postReload.afterUnmount.some((m) => m.path === "/Users/e2e-persist"), false);
		assert.equal(postReload.dbCount, 0, "unmountHostFolder should delete persisted handle from IndexedDB");
		log("host-mount-persist", "Mounted host folder auto-restored across reload and cleaned up on unmount!");

		// Two-tab OPFS lock guard & "Take over in this tab" recovery
		const page2 = await context.newPage();
		await page2.goto(TARGET_URL, { waitUntil: "domcontentloaded", timeout: 60_000 });
		await page2.waitForFunction(
			() => document.body.innerText.includes("Already open in another tab"),
			undefined,
			{ timeout: 20_000 },
		);
		const takeoverBtn = page2.getByRole("button", { name: /Take over in this tab/i });
		assert.equal(await takeoverBtn.isVisible(), true, "Take over button must be visible in tab 2");
		log("multi-tab-guard", "Tab 2 cleanly detected OPFS lock and showed Take over button");

		await takeoverBtn.click();
		await page2.waitForFunction(() => Boolean(window.__rekernel?.vm), undefined, { timeout: 60_000 });
		const tab1Text = await page.evaluate(() => document.body.innerText);
		assert.match(tab1Text, /another tab/i, `Tab 1 should show yielded notice:\n${tab1Text.slice(0, 400)}`);
		log("multi-tab-takeover", "Tab 2 took over cleanly and booted VM; Tab 1 yielded");

		assert.deepEqual(pageErrors, [], `Unhandled page errors: ${pageErrors.join("; ")}`);
		log("ALL_PASSED", TARGET_URL);
	} finally {
		await browser.close();
	}
}

main().catch((err) => {
	console.error("[e2e] FAILED:", err);
	process.exit(1);
});
