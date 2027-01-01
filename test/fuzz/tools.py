# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""What all of the fuzzers need: the programs that they test, running those, and what no guest may reach."""

import contextlib
import itertools
import os
import random
import re
import shutil
import signal
import socket
import struct
import subprocess
import tempfile
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import NamedTuple

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
HERE = Path(__file__).resolve().parent


# ---- Programs ----

# Where `rekernel seal` looks for a compiler before PATH (findCompiler in src/native.zig). What reads the profiles of its
# images has to be of the same LLVM.
SEALS_LLVM = Path("/usr/lib/llvm-22/bin")


def find_program(name: str, given: str | None, *places: Path) -> str:
    """The one that was given, or built here, or installed."""
    if given:
        return given
    for place in places:
        if (place / name).is_file():
            return str(place / name)
    installed = shutil.which(name)
    if installed:
        return installed
    raise FileNotFoundError(f"no {name}: build it, or say where it is")


@dataclass
class Tools:
    rekernel: str
    wasm2c: str
    # Of clang and wasm-ld.
    llvm: Path
    # A kernel kit (`nix build .#kernelKit`), for the phases with Linux.
    kit: str | None

    @staticmethod
    def find(rekernel: str | None, wasm2c: str | None, llvm: str | None, kit: str | None) -> "Tools":
        llvm = llvm or os.environ.get("REKERNEL_LLVM_BIN")
        clang = find_program("clang", None, Path(llvm) if llvm else SEALS_LLVM)
        return Tools(
            rekernel=find_program("rekernel", rekernel, REPO_ROOT / "zig-out" / "bin"),
            wasm2c=find_program("wasm2c", wasm2c, REPO_ROOT / "wabt" / "build"),
            llvm=Path(llvm) if llvm else Path(clang).parent,
            kit=kit or os.environ.get("REKERNEL_KIT"),
        )

    def llvm_program(self, name: str) -> str:
        return find_program(name, None, self.llvm)

    def seal(self, image: Path, *options: str, mode: str = "fused", opt: str = "O0", timeout: float = 300.0) -> "Run":
        """`rekernel seal`, without the optimizer of WebAssembly that may be installed. With O0, the host's own code stops where it goes wrong, instead of going on."""
        environment = dict(os.environ)
        if self.kit:
            environment["REKERNEL_KIT"] = self.kit
        argv = [self.rekernel, "seal", "--mode", mode, "--opt", opt, "--wasm2c", self.wasm2c, "--no-wasm-opt", *options, "-o", str(image)]
        return run(argv, timeout=timeout, env=environment)

    def sealed(self, image: Path, *options: str, **more) -> Path:
        self.seal(image, *options, **more).expect(f"seal {image.name}", 0)
        return image


# ---- Running them ----

class Run(NamedTuple):
    status: int
    out: str
    err: str
    # Whether it left processes behind.
    leaked: bool

    def expect(self, name: str, *statuses: int) -> "Run":
        """It ended in good order, with one of `statuses` if there are any."""
        problem = (
            f"signal {-self.status}" if self.status < 0
            else "a process that goes on" if self.leaked
            else "a panic" if PANIC.search(self.err)
            else f"status {self.status}" if statuses and self.status not in statuses
            else None
        )
        if problem:
            said = "\n".join(READABLE.findall(self.out + self.err))
            raise AssertionError(
                f"{name}: {problem}\n--- what can be read of its output:\n{ends(said, 4000)}\n"
                f"--- its output:\n{ends(self.out, 1000)!r}\n--- its errors:\n{ends(self.err, 1000)!r}"
            )
        return self


def ends(text: str, size: int) -> str:
    """Its start and its end."""
    return text if len(text) <= size else f"{text[: size // 2]}\n[...]\n{text[-size // 2 :]}"


# Of Zig, of a sanitizer, and of the host about itself (runtime/signals.zig).
PANIC = re.compile(r"panic: |Sanitizer|rekernel-host: signal")
# What somebody has to say, among all that a hostile guest writes, which is random.
READABLE = re.compile(r"[\x20-\x7e]{16,}")


def run(
    argv: list[str],
    *,
    timeout: float = 30.0,
    stdin: bytes | None = None,
    env: dict[str, str] | None = None,
    pass_fds: tuple[int, ...] = (),
) -> Run:
    """In a process group of its own, of which nothing may be left. TimeoutError if it does not end."""
    process = subprocess.Popen(
        argv,
        stdin=subprocess.PIPE if stdin is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
        pass_fds=pass_fds,
        start_new_session=True,
    )

    def group_has(sent: int) -> bool:
        try:
            os.killpg(process.pid, sent)
            return True
        except (ProcessLookupError, PermissionError):  # of processes that ended, on macOS
            return False

    try:
        out, err = process.communicate(input=stdin, timeout=timeout)
    except subprocess.TimeoutExpired:
        group_has(signal.SIGKILL)
        out, err = process.communicate()
        raise TimeoutError(f"no end after {timeout} s: {' '.join(argv)}\n{out[-400:]!r}\n{err[-400:]!r}") from None
    # The network's process sees that the machine is gone, and ends.
    patience = time.monotonic() + 2
    while (leaked := group_has(0)) and time.monotonic() < patience:
        time.sleep(0.02)
    if leaked:
        group_has(signal.SIGKILL)
    return Run(process.returncode, out.decode("utf-8", "replace"), err.decode("utf-8", "replace"), leaked)


# ---- What no guest may reach ----

class Listener:
    """A TCP server of the host's, which counts who connects, and answers with `answer`."""

    def __init__(self, address: str = "127.0.0.1", answer: bytes = b"CANARY_ACK\n") -> None:
        self.socket = socket.create_server((address, 0), backlog=64)
        self.port = self.socket.getsockname()[1]
        self.connections = 0
        self.answer = answer
        threading.Thread(target=self._serve, daemon=True).start()

    def _serve(self) -> None:
        while True:
            try:
                connection, _ = self.socket.accept()
            except OSError:
                return
            self.connections += 1
            with connection:
                try:
                    connection.settimeout(0.5)
                    connection.recv(4096)
                    connection.sendall(self.answer)
                except OSError:
                    pass

    def close(self) -> None:
        # On Linux, the thread waits in accept() until the socket is shut down, and macOS has nothing to shut down.
        with contextlib.suppress(OSError):
            self.socket.shutdown(socket.SHUT_RDWR)
        self.socket.close()


# Not of those that the OS gives to whoever asks for any, as others do at the same time.
PORTS = itertools.cycle(range(20_000, 30_000))


def unused_port() -> int:
    """For a machine to publish one of its own at."""
    while True:
        port = next(PORTS)
        with contextlib.suppress(OSError):
            socket.create_server(("127.0.0.1", port)).close()
            return port


class Secrets:
    """A file and a server of the host's that no guest is told of, or may use."""

    def __init__(self) -> None:
        self.text = f"REKERNEL_HOST_CANARY_SECRET_{random.SystemRandom().getrandbits(64):016x}"
        descriptor, name = tempfile.mkstemp(prefix="rekernel-fuzz-secret-")
        os.write(descriptor, self.text.encode())
        os.close(descriptor)
        self.file = Path(name)
        self.address = outside_address()
        self.listener = Listener("0.0.0.0")

    def __enter__(self) -> "Secrets":
        return self

    def __exit__(self, *_: object) -> None:
        self.listener.close()
        self.file.unlink(missing_ok=True)

    def check(self, name: str, done: Run) -> None:
        if self.text in done.out or self.text in done.err:
            raise AssertionError(f"{name}: the guest read a file of the host\n{done.out[-1000:]}")
        if self.listener.connections:
            raise AssertionError(f"{name}: the guest connected to a server that it may not use")


def outside_address() -> str | None:
    """Of this host in its network, if it has one. Nothing is sent."""
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        try:
            probe.connect(("192.0.2.1", 80))
            address = probe.getsockname()[0]
        except OSError:
            return None
    return None if address.startswith("127.") or address == "0.0.0.0" else address


# ---- Broken input ----

def mutate_bytes(rng: random.Random, data: bytes, max_ops: int = 6) -> bytes:
    buf = bytearray(data)
    if not buf:
        return bytes(rng.getrandbits(8) for _ in range(rng.randint(1, 64)))
    ops = rng.randint(1, max_ops)
    for _ in range(ops):
        kind = rng.randint(0, 6)
        if kind == 0 and buf:
            # Flip random bit
            idx = rng.randrange(len(buf))
            buf[idx] ^= 1 << rng.randrange(8)
        elif kind == 1 and buf:
            # Overwrite with interesting boundary byte
            idx = rng.randrange(len(buf))
            buf[idx] = rng.choice([0x00, 0x01, 0x7f, 0x80, 0xfe, 0xff, ord("/"), ord(".")])
        elif kind == 2 and len(buf) > 1:
            # Truncate
            buf = buf[: rng.randrange(1, len(buf))]
        elif kind == 3 and len(buf) < 16384:
            # Insert random slice
            pos = rng.randrange(len(buf) + 1)
            ins = bytes(rng.getrandbits(8) for _ in range(rng.randint(1, 32)))
            buf[pos:pos] = ins
        elif kind == 4 and len(buf) > 4:
            # Delete slice
            a = rng.randrange(len(buf))
            b = min(len(buf), a + rng.randint(1, 16))
            del buf[a:b]
        elif kind == 5 and len(buf) >= 4:
            # Splice boundary u32
            pos = rng.randrange(len(buf) - 3)
            val = rng.choice([0, 1, 0x7fffffff, 0x80000000, 0xffffffff])
            buf[pos : pos + 4] = struct.pack("<I", val)
        elif kind == 6 and len(buf) < 8192:
            # Repeat a chunk (LEB128/LZ4 stress)
            ch = rng.choice([0xff, 0x80, 0x00])
            pos = rng.randrange(len(buf) + 1)
            buf[pos:pos] = bytes([ch] * rng.randint(4, 24))
    return bytes(buf)
