# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""The tools themselves: wasm2c and `rekernel seal`, with broken input."""

import random
from pathlib import Path

from tools import Tools, mutate_bytes, run

WASM_SEEDS: list[bytes] = [
    # Minimal empty module
    b"\x00asm\x01\x00\x00\x00",
    # Module with function, export, memory, data
    (
        b"\x00asm\x01\x00\x00\x00"
        b"\x01\x05\x01\x60\x00\x01\x7f"
        b"\x03\x02\x01\x00"
        b"\x05\x03\x01\x00\x01"
        b"\x07\x05\x01\x01f\x00\x00"
        b"\x0a\x06\x01\x04\x00\x41\x2a\x0b"
        b"\x0b\x07\x01\x00\x41\x00\x0b\x01\x41"
    ),
    # Shared memory (memory64 + threads flags=0x07) + atomic.notify
    (
        b"\x00asm\x01\x00\x00\x00"
        b"\x01\x04\x01\x60\x00\x00"
        b"\x03\x02\x01\x00"
        b"\x05\x04\x01\x07\x01\x02"
        b"\x07\x05\x01\x01g\x00\x00"
        b"\x0a\x04\x01\x02\x00\x0b"
    ),
    # Module with start + data count section
    (
        b"\x00asm\x01\x00\x00\x00"
        b"\x01\x04\x01\x60\x00\x00"
        b"\x03\x02\x01\x00"
        b"\x05\x03\x01\x00\x01"
        b"\x08\x01\x00"
        b"\x0c\x01\x01"
        b"\x0a\x04\x01\x02\x00\x0b"
        b"\x0b\x04\x01\x01\x01\x42"
    ),
]


def wasm2c(tools: Tools, rng: random.Random, iterations: int, directory: Path) -> None:
    def translate(module: bytes, *statuses: int) -> bool:
        given = directory / "module.wasm"
        given.write_bytes(module)
        # With the options of whenever an image is sealed (src/native.zig).
        done = run([tools.wasm2c, str(given), "--enable-threads", "--num-outputs=2", "-o", str(directory / "module.c")], timeout=10)
        return done.expect(f"wasm2c {module!r}", *statuses).status == 0

    for module in WASM_SEEDS:
        translate(module, 0)
    count = max(iterations * 100, 400)
    accepted = sum(translate(mutate_bytes(rng, rng.choice(WASM_SEEDS), max_ops=4)) for _ in range(count))
    if not accepted:
        raise AssertionError("wasm2c takes none of the modules")
    print(f"  ok {count} modules, of which {accepted} are valid")


SPECS = [
    b'{"name":"fuzz","memoryMiB":128,"ports":["8080:80"],"apps":[{"path":"/nonexistent.o"}]}',
    b'{"name":"fuzz","memoryMiB":0,"snapshot":true}',
    b'{"apps":[{"name":"a","guestPath":"/usr/bin/a","path":"bad.o"}],"env":[{"key":"K","value":"V"}]}',
    b"{}",
]
OBJECT = b"\x00asm\x01\x00\x00\x00\x00\x0a\x07linking\x02\x08\x01\x00"
ARCHIVE = b"070701" + b"0" * 104 + b"TRAILER!!!\x00"


def seal(tools: Tools, rng: random.Random, iterations: int, directory: Path) -> None:
    count = max(iterations * 3, 16)
    for i in range(count):
        given = directory / f"given{i}"
        match i % 4:
            case 0:
                given.write_bytes(mutate_bytes(rng, rng.choice(SPECS)))
                options = ["--spec", str(given)]
            case 1:
                given.write_bytes(mutate_bytes(rng, OBJECT, max_ops=8))
                options = ["--app", str(given)]
            case 2:
                given.write_bytes(mutate_bytes(rng, ARCHIVE, max_ops=8))
                options = ["--base-initrd", str(given)]
            case _:
                port = "".join(rng.choices("0123456789:/tcpudp:-!", k=rng.randint(1, 16)))
                variable = "".join(rng.choices("ABC=123\t ", k=rng.randint(1, 16)))
                options = ["-p", port, "--env", variable]
        mode = rng.choice(["fused", "separate"])
        tools.seal(directory / "image", *options, mode=mode, timeout=60).expect(f"rekernel seal --mode {mode} {' '.join(options)}")
    print(f"  ok {count} images of broken parts")
