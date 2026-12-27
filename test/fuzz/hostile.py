# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""
The host against a guest's kernel that somebody else took over (hostile_kernel.c): each thing that no kernel may do,
and then storms of host calls with arguments of all kinds, on several CPUs at once, with all devices that a
machine can have. With a kit, it runs programs in address spaces of their own too (hostile_program.c), and has the host
map there what it likes. The machine may end. The host may not do anything else than it is asked to, or go wrong itself.
"""

import contextlib
import os
import random
import re
import socket
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import host_calls
from tools import HERE, REPO_ROOT, Listener, Secrets, Tools, run
from vsock import Blaster

KERNEL = HERE / "hostile_kernel.c"
PROGRAM = HERE / "hostile_program.c"
# Besides what the kernel's source says itself.
EXPORTS = [
    "_start", "kw_secondary_entry", "ret_from_fork", "wasm_host_irqs", "__wasm_init_memory_flag", "kw_uk_usp", "kw_uk_tls",
]

# How images end: that is all that the kernel wanted, it had to stop, or there is no snapshot.
DONE, TRAPPED, NO_SNAPSHOT = 0, 254, 1

DISK_SIZE = 4 << 20


def link_kernel(tools: Tools, directory: Path) -> Path:
    host_calls.write_header(REPO_ROOT / "runtime", directory / "calls.h")
    linked = directory / "hostile.wasm"
    exports = [f"-Wl,--export={name}" for name in EXPORTS]
    # As the clang of a distribution, which may bring a linker of its own.
    run([
        tools.llvm_program("clang"), "--target=wasm64-unknown-unknown", "-O2", "-matomics", "-mbulk-memory",
        "-mexception-handling", "-mreference-types", "-ffreestanding", "-nostdlib", "--no-wasm-opt",
        "-Wall", "-Wextra", "-Werror", "-Wno-unused-function", f"-I{directory}", str(KERNEL),
        f"-fuse-ld={tools.llvm_program('wasm-ld')}", "-Wl,--no-entry", "-Wl,--shared-memory", "-Wl,--import-memory",
        "-Wl,--export-table", "-Wl,--growable-table",
        f"-Wl,--initial-memory={96 << 20}", f"-Wl,--max-memory={16 << 30}", *exports, "-o", str(linked),
    ], timeout=120).expect("compile the hostile kernel", 0)
    return linked


def attack(image: Path, secrets: Secrets, name: str) -> None:
    done = run([str(image), "--cpus", "2", "--no-net", "--", f"attack={name}"])
    done.expect(name, TRAPPED)
    secrets.check(name, done)
    if "wasm trap" not in done.err:
        raise AssertionError(f"{name}: the host does not say why the machine ended\n{done.err}")


class Storm:
    """One machine, whose devices follow from its seed."""

    def __init__(self, image: Path, seed: int, calls: int, directory: Path) -> None:
        self.image, self.seed, self.calls = image, seed, calls
        self.directory = directory / f"storm-{seed}"
        self.rng = random.Random(seed)
        self.options: list[str] = []
        # What the kernel is told of them.
        wild = self.rng.choice([0, 300, 3000, 30000])
        self.words = [f"seed={seed}", f"storm={calls}", f"wild={wild}"]
        # Files that the guest may only read, and what is in them.
        self.read_only: dict[Path, bytes] = {}
        # A kernel that asks for nothing impossible goes on, whatever its programs do.
        self.statuses = [DONE, TRAPPED] if wild else [DONE]

    def file(self, name: str) -> Path:
        path = self.directory / name
        path.write_bytes(self.rng.randbytes(64 << 10) + bytes(DISK_SIZE - (64 << 10)))
        return path

    def add_disks(self) -> None:
        for option in ("--disk", "--dax"):
            count = self.rng.randrange(3)
            if option == "--dax" and count:
                self.words.append(f"dax={DISK_SIZE >> 12}")
            for number in range(count):
                path = self.file(f"{option[2:]}{number}")
                is_read_only = self.rng.random() < 0.5
                if is_read_only:
                    self.read_only[path] = path.read_bytes()
                self.options += [option, f"{path}:ro" if is_read_only else str(path)]

    def add_network(self, server: Listener) -> None:
        if self.rng.randrange(3) == 0:
            self.options += ["--no-net"]
            return
        with socket.create_server(("127.0.0.1", 0)) as unused:
            published = unused.getsockname()[1]
        self.options += ["--allow-host", f"10.0.2.2:{server.port}", "-p", f"{published}:80"]
        self.words.append(f"port={server.port}")

    def run(self, secrets: Secrets) -> int:
        self.directory.mkdir()
        rng = self.rng
        # A server that has much to say.
        server = Listener(answer=rng.randbytes(200_000))
        self.add_disks()
        self.add_network(server)
        if rng.random() < 0.3:
            self.options += ["--display-headless", "64x48"]
        if rng.random() < 0.1:
            self.options += ["--snapshot-out", str(self.directory / "snapshot")]
            self.statuses.append(NO_SNAPSHOT)
        # The more often programs are stopped, the more places that they are stopped at.
        environment = dict(os.environ, REKERNEL_TICK_US=str(rng.choice([20, 200, 10_000])))
        with contextlib.ExitStack() as during:
            fds = []
            if rng.random() < 0.5:
                fds = [during.enter_context(Blaster(random.Random(self.seed)))]
                self.options += ["--vsock-fd", str(fds[0])]
            argv = [str(self.image), "--cpus", str(rng.choice([1, 2, 4, 8])), *self.options, "--", *self.words]
            name = " ".join(argv)
            done = run(argv, timeout=60, env=environment, stdin=rng.randbytes(rng.randrange(4096)), pass_fds=tuple(fds))
        server.close()
        done.expect(name, *self.statuses)
        secrets.check(name, done)
        for path, content in self.read_only.items():
            if path.read_bytes() != content:
                raise AssertionError(f"{name}: the guest wrote to {path}, which it may only read")
        for path in self.directory.iterdir():
            path.unlink()
        self.directory.rmdir()
        return done.status


def phase(tools: Tools, rng: random.Random, iterations: int, directory: Path) -> None:
    kernel = str(link_kernel(tools, directory))
    images = {"fused": tools.sealed(directory / "hostile-fused", "--kernel", kernel)}
    if tools.kit:
        images["separate"] = tools.sealed(directory / "hostile-separate", "--kernel", kernel, "--app", str(PROGRAM), mode="separate")
    attacks = re.findall(r"\b(\w*ATTACK)\((\w+)\),", KERNEL.read_text())
    # Some of the machines have more CPUs than there may be here, and that is part of the test.
    with Secrets() as secrets, ThreadPoolExecutor(max(2, (os.cpu_count() or 4) // 3)) as pool:
        for mode, image in images.items():
            names = [name for kind, name in attacks if kind == "ATTACK" or mode == "separate"]
            for ended in [pool.submit(attack, image, secrets, name) for name in names]:
                ended.result()
            print(f"  ok {mode}: {len(names)} things that no kernel may do")
            storms = [Storm(image, rng.getrandbits(32), 20_000, directory) for _ in range(iterations * 10)]
            statuses = [ended.result() for ended in [pool.submit(storm.run, secrets) for storm in storms]]
            print(f"  ok {mode}: {len(storms)} storms of host calls, of which {statuses.count(DONE)} lasted to their end")
