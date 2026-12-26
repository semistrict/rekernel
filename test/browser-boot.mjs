// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// node browser-boot.mjs UNKERNEL_JS KERNEL.wasm [CPUS] [CMDLINE...]: boots what `rekernel seal --target web` made as a
// browser does, on the host of unkernel's `js/`, with its console on the standard output, and exits as the guest does.
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

const [js, kernel, cpus = "1", ...cmdline] = process.argv.slice(2);
const { createKernel } = await import(pathToFileURL(resolve(js, "node.ts")).href);
const vm = await createKernel({
	kernel: resolve(kernel),
	cpus: Number(cpus),
	worker: true,
	memoryMiB: 256,
	cmdline: ["console=hvc0", ...(Number(cpus) > 1 ? ["kw.smp=boot"] : []), ...cmdline].join(" "),
	onOutput: (bytes) => process.stdout.write(bytes),
});
const { code } = await vm.exited;
process.exit(code);
