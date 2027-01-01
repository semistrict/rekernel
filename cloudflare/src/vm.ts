// SPDX-License-Identifier: MIT
// `--mode separate` Linux 7.4 VM runtime hosted directly inside a Cloudflare SQLite Durable Object.

import type { BlockDevice } from "../../unkernel/js/core/block.ts";
import { CommandTable, type HostCommand } from "../../unkernel/js/core/commands.ts";
import { Kernel, type ExitResult, type NetDevice } from "../../unkernel/js/core/kernel.ts";
import { NetStack, type NetBackend } from "../../unkernel/js/core/net.ts";
import type { StaticProgramMap } from "../../unkernel/js/core/programs.ts";
import { execOn, spawnSubprocess, type ExecOptions, type ExecResult, type SpawnOptions, type Subprocess } from "../../unkernel/js/core/tty.ts";
import { VsockHost } from "../../unkernel/js/core/vsock.ts";
import { createCurlCommand, type CurlCommandOptions } from "./curl-command.ts";
import { createGitRemoteCommand, type GitRemoteCommandOptions } from "./git-remote-command.ts";
import { createHotbedCommand, type HotbedCommandOptions } from "./hotbed-command.ts";
import { loadCloudflareSocketsConnect, workersTcpBackend, type WorkersTcpBackendOptions } from "./net-workers.ts";

export interface WorkerLinuxVmOptions {
	/** Pre-compiled static `.wasm` import of the Linux 7.4 `--target web --mode separate` kernel. */
	kernel: WebAssembly.Module;
	/** Pre-compiled static `.wasm` imports of guest programs keyed by `rekernel.program` stub name. */
	staticPrograms: StaticProgramMap;
	/** Block devices attached as `/dev/wda`, `/dev/wdb`, ... (e.g. `DoSqliteBlockDevice`). */
	disks?: BlockDevice[];
	/** Where the guest puts what its memory has no room for (e.g. `SqliteSwapDevice`). */
	swap?: BlockDevice;
	/** Guest RAM in MiB (default 48 MiB to stay safely within Cloudflare DO's 128 MiB isolate ceiling). */
	memoryMiB?: number;
	memoryFallbackMiB?: number[];
	cmdline?: string;
	initrd?: Uint8Array | null;
	/** Additional host commands exposed under `/run/kw/bin/<name>` via vsock port 1020. */
	commands?: Record<string, HostCommand>;
	/** Enable and configure the built-in `hotbed` client host command (default enabled). */
	hotbed?: HotbedCommandOptions | false;
	/** Enable and configure the built-in `curl` fallback host command at `/run/kw/bin/curl` (default enabled). */
	curl?: CurlCommandOptions | false;
	/** Enable and configure `git-remote-https`, with which the guest's git reaches servers (default enabled). */
	git?: GitRemoteCommandOptions | false;
	/**
	 * Guest networking via `kwnet` + `NetStack` backed by Cloudflare Workers outbound TCP
	 * (`cloudflare:sockets`) and DNS-over-HTTPS. Default `true` (auto-attaches when
	 * `cloudflare:sockets` is available); pass `false` to disable, or a custom `NetDevice`,
	 * `NetBackend`, or `WorkersTcpBackendOptions`.
	 */
	net?: boolean | NetDevice | NetBackend | Partial<WorkersTcpBackendOptions>;
	onOutput?: (bytes: Uint8Array) => void;
	log?: (msg: string) => void;
}

const dec = new TextDecoder();

/**
 * In-DO Linux 7.4 VM (`--mode separate`, full `fork()`, real `bash`, `git`, `coreutils`, `hotbed`).
 * Runs single-CPU (`cpus: 1`) with JSPI and static `.wasm` module resolution (zero `WebAssembly.compile`).
 */
export class WorkerLinuxVm {
	readonly #opts: WorkerLinuxVmOptions;
	#kernel: Kernel | null = null;
	#vsock: VsockHost | null = null;
	#commands: CommandTable | null = null;
	#netClose: (() => void) | null = null;
	#bootPromise: Promise<void> | null = null;
	#consoleChunks: string[] = [];

	constructor(opts: WorkerLinuxVmOptions) {
		this.#opts = opts;
	}

	get booted(): boolean {
		return this.#kernel !== null;
	}

	get consoleText(): string {
		return this.#consoleChunks.join("");
	}

	get kernel(): Kernel {
		if (!this.#kernel) throw new Error("WorkerLinuxVm has not booted");
		return this.#kernel;
	}

	async boot(): Promise<void> {
		if (this.#bootPromise) return this.#bootPromise;
		const p = this.#doBoot().catch((err) => {
			if (this.#bootPromise === p) this.#bootPromise = null;
			throw err;
		});
		this.#bootPromise = p;
		return p;
	}

	async #doBoot(): Promise<void> {
		let kernel: Kernel | null = null;
		const log = this.#opts.log ?? (() => {});
		let vsock: VsockHost | null = null;
		let cmds: CommandTable | null = null;

		const cleanupOnFailure = (reason: string) => {
			cmds?.shutdown();
			this.#netClose?.();
			vsock?.shutdown(reason);
			try {
				kernel?.stop({ code: 1, reason });
			} catch {
				// Ignore stop error on partially initialized kernel.
			}
			this.#kernel = null;
			this.#vsock = null;
			this.#commands = null;
			this.#netClose = null;
		};

		try {
			vsock = new VsockHost({
				send: (pkt: Uint8Array) => kernel!.vsock.deliver(pkt),
				log,
			});

			let settled = false;
			let started!: () => void;
			let failBoot!: (err: Error) => void;
			const startedP = new Promise<void>((resolve, reject) => {
				started = () => {
					if (settled) return;
					settled = true;
					resolve();
				};
				failBoot = (err: Error) => {
					if (settled) return;
					settled = true;
					reject(err);
				};
			});

			const netDevice = await this.#resolveNetDevice(log);
			const defaultCmdline = netDevice
				? "console=hvc0 quiet ip=10.0.2.15::10.0.2.2:255.255.255.0:worker:eth0:off:10.0.2.3"
				: "console=hvc0 quiet";

			const disks = [...(this.#opts.disks ?? [])];
			let cmdline = this.#opts.cmdline ?? defaultCmdline;
			if (this.#opts.swap) {
				cmdline += ` rekernel.swap=/dev/wd${String.fromCharCode("a".charCodeAt(0) + disks.length)}`;
				disks.push(this.#opts.swap);
			}

			kernel = new Kernel({
				module: this.#opts.kernel,
				memory64: true,
				cpus: 1,
				memoryMiB: this.#opts.memoryMiB ?? 48,
				memoryFallbackMiB: this.#opts.memoryFallbackMiB ?? [40, 32],
				cmdline,
				initrd: this.#opts.initrd,
				disks,
				...(netDevice ? { net: netDevice } : {}),
				vsock: true,
				onVsockPacket: (pkt) => vsock!.receive(pkt),
				onVsockInit: (cid, rxMax) => vsock!.deviceReady(cid, rxMax),
				staticPrograms: this.#opts.staticPrograms,
				allowDynamicCompile: false,
				jit: false,
				log: this.#opts.log,
				write: (bytes) => {
					this.#consoleChunks.push(dec.decode(bytes, { stream: true }));
					// Keep console ring bounded in DO RAM
					if (this.#consoleChunks.length > 512) this.#consoleChunks.splice(0, 256);
					this.#opts.onOutput?.(bytes);
				},
				onStage: (stage) => {
					if (stage === "start") started();
				},
			});

			this.#kernel = kernel;
			this.#vsock = vsock;

			cmds = new CommandTable(vsock, log);
			this.#commands = cmds;

			const bootCmds: Array<[string, HostCommand]> = [];
			if (this.#opts.hotbed !== false) {
				const hotbedOpts: HotbedCommandOptions = {
					...this.#opts.hotbed,
					guest: this.#opts.hotbed?.guest ?? {
						exec: async (cmd, args, o) => {
							const r = await this.execBytes(cmd, args, { cwd: o?.cwd });
							return { exitCode: r.exitCode ?? 1, stdout: r.stdout, stderr: r.stderr };
						},
						readFile: (path) => this.readFile(path),
					},
				};
				bootCmds.push(["hotbed", createHotbedCommand(hotbedOpts)]);
			}
			if (this.#opts.curl !== false) {
				bootCmds.push([
					"curl",
					createCurlCommand({
						...this.#opts.curl,
						readFile: this.#opts.curl?.readFile ?? ((path) => this.readFile(path)),
						writeFile: this.#opts.curl?.writeFile ?? ((path, data) => this.writeFile(path, data)),
					}),
				]);
			}
			if (this.#opts.git !== false) {
				const gitRemote = createGitRemoteCommand(this.#opts.git);
				bootCmds.push(["git-remote-http", gitRemote], ["git-remote-https", gitRemote]);
			}
			if (this.#opts.commands) {
				for (const [name, handler] of Object.entries(this.#opts.commands)) {
					bootCmds.push([name, handler]);
				}
			}

			void kernel.boot().then(
				(res) => {
					failBoot(new Error(`kernel exited before reaching start stage (code=${res?.code ?? "unknown"}, reason=${res?.reason ?? "exit"})`));
				},
				(e) => {
					const err = e instanceof Error ? e : new Error(String(e));
					this.#opts.log?.(`[worker-vm] kernel exited with error: ${err.message}`);
					failBoot(err);
				},
			);

			await startedP;
			if (bootCmds.length > 0) {
				cmds.addAll(bootCmds);
			}
			if (netDevice) {
				// Ensure guest DNS resolves via NetStack's 10.0.2.3 DoH resolver even on older initrd builds.
				await this.writeFile("/etc/resolv.conf", "nameserver 10.0.2.3\n").catch(() => {});
			}
		} catch (err) {
			cleanupOnFailure(err instanceof Error ? err.message : String(err));
			throw err;
		}
	}

	async #resolveNetDevice(log: (msg: string) => void): Promise<NetDevice | undefined> {
		const netOpt = this.#opts.net;
		if (netOpt === false) return undefined;
		if (netOpt && typeof netOpt === "object") {
			// NetDevice has `attach(kernel)`
			if ("attach" in netOpt && typeof (netOpt as NetDevice).attach === "function") {
				return netOpt as NetDevice;
			}
			// NetBackend has `connect` + `lookup`
			if (
				"connect" in netOpt &&
				"lookup" in netOpt &&
				typeof (netOpt as NetBackend).connect === "function" &&
				typeof (netOpt as NetBackend).lookup === "function"
			) {
				const backend = netOpt as NetBackend;
				const stack = new NetStack({ backend, log });
				this.#netClose = () => {
					stack.close?.();
					backend.close?.();
				};
				return stack;
			}
			const opts = netOpt as Partial<WorkersTcpBackendOptions>;
			const connect = opts.connect ?? (await loadCloudflareSocketsConnect());
			if (!connect) {
				log("[worker-vm] cloudflare:sockets unavailable; booting without kwnet");
				return undefined;
			}
			const backend = workersTcpBackend({ ...opts, connect });
			const stack = new NetStack({ backend, log });
			this.#netClose = () => {
				stack.close?.();
				backend.close?.();
			};
			return stack;
		}
		const connect = await loadCloudflareSocketsConnect();
		if (!connect) {
			return undefined;
		}
		const backend = workersTcpBackend({ connect });
		const stack = new NetStack({ backend, log });
		this.#netClose = () => {
			stack.close?.();
			backend.close?.();
		};
		return stack;
	}

	async exec(cmd: string, args: string[] = [], opts?: Omit<ExecOptions, "encoding">): Promise<ExecResult<string>> {
		if (!this.#vsock) throw new Error("WorkerLinuxVm has not booted");
		return (await execOn(this.#vsock, cmd, args, { ...opts, encoding: "utf8" })) as ExecResult<string>;
	}

	async execBytes(cmd: string, args: string[] = [], opts?: Omit<ExecOptions, "encoding">): Promise<ExecResult<Uint8Array>> {
		if (!this.#vsock) throw new Error("WorkerLinuxVm has not booted");
		return (await execOn(this.#vsock, cmd, args, { ...opts, encoding: "buffer" })) as ExecResult<Uint8Array>;
	}

	async spawn(cmd: string, args: string[] = [], opts?: SpawnOptions): Promise<Subprocess> {
		if (!this.#vsock) throw new Error("WorkerLinuxVm has not booted");
		return spawnSubprocess(this.#vsock, cmd, args, opts);
	}

	async readFile(path: string): Promise<Uint8Array | null> {
		const res = await this.execBytes("/bin/cat", [path]);
		if (res.exitCode !== 0) return null;
		return res.stdout;
	}

	async writeFile(path: string, data: Uint8Array | string): Promise<void> {
		const bytes = typeof data === "string" ? new TextEncoder().encode(data) : data;
		const res = await this.exec("/bin/sh", ["-c", 'cat > "$1"', "sh", path], { input: bytes });
		if (res.exitCode !== 0) {
			throw new Error(`writeFile(${path}) failed (code ${res.exitCode}): ${res.stderr}`);
		}
	}

	async sync(timeoutMs = 5_000): Promise<boolean> {
		if (!this.#kernel) return true;
		return this.#kernel.requestSync({ timeout: timeoutMs });
	}

	async stop(reason = "stop"): Promise<ExitResult | null> {
		const k = this.#kernel;
		if (!k) return null;
		this.#commands?.shutdown();
		this.#netClose?.();
		this.#vsock?.shutdown(reason);
		k.stop({ code: 0, reason });
		const res = await k.exited;
		this.#kernel = null;
		this.#vsock = null;
		this.#commands = null;
		this.#netClose = null;
		this.#bootPromise = null;
		return res;
	}
}
