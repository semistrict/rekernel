# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""
Fuzzers of all of rekernel, from what somebody gives it to the image that runs: see README.md.

  python3 test/fuzz --phase hostile
  python3 test/fuzz --phase all --kit KIT --iters 8
"""

import argparse
import random
import sys
import tempfile
import time
from pathlib import Path

import guests
import hostile
import modules
import packaging
from tools import Tools

# With what each does, and whether it needs a kernel kit.
PHASES = {
    "wasm2c": (packaging.wasm2c, False),
    "seal": (packaging.seal, False),
    "hostile": (hostile.phase, False),
    "modules": (modules.phase, False),
    "programs": (guests.programs, True),
    "guest": (guests.guest, True),
}


def main() -> int:
    parser = argparse.ArgumentParser(prog="test/fuzz", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--phase", choices=["all", *PHASES], default="all", help="all: those with Linux only if there is a kit")
    parser.add_argument("--iters", type=int, default=8, help="how long: each phase does some multiple of it")
    parser.add_argument("--seed", type=lambda text: int(text, 0), default=0x524B465A, help="the same one does the same")
    parser.add_argument("--rekernel", help="the program (default: zig-out/bin, or the one in PATH)")
    parser.add_argument("--wasm2c", help="ours (default: wabt/build, or the one in PATH)")
    parser.add_argument("--llvm", help="directory with clang and wasm-ld (default: REKERNEL_LLVM_BIN, LLVM 22 in /usr/lib, or PATH)")
    parser.add_argument("--kit", help="kernel kit (default: REKERNEL_KIT)")
    parser.add_argument("--keep", type=Path, help="directory for what is made, which stays")
    given = parser.parse_args()

    tools = Tools.find(given.rekernel, given.wasm2c, given.llvm, given.kit)
    names = [given.phase] if given.phase != "all" else [name for name, (_, needs_kit) in PHASES.items() if tools.kit or not needs_kit]
    if PHASES[names[-1]][1] and not tools.kit:
        parser.error(f"--phase {names[-1]} needs a --kit")

    with tempfile.TemporaryDirectory(prefix="rekernel-fuzz-") as temporary:
        for name in names:
            print(f"{name} (seed {given.seed:#x}, {given.iters} iterations)", flush=True)
            directory = (given.keep or Path(temporary)) / name
            directory.mkdir(parents=True)
            started = time.monotonic()
            # Each phase does the same with and without the others.
            PHASES[name][0](tools, random.Random(f"{given.seed} {name}"), given.iters, directory)
            print(f"ok {name}, {time.monotonic() - started:.0f} s", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
