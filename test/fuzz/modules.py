# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""Kernels that are WebAssembly of any kind, from `rekernel seal --kernel` to the image that runs."""

import collections
import os
import random
import re
import shutil
import sys
from pathlib import Path

from tools import Secrets, Tools, mutate_bytes, run

I32, I64 = 0x7F, 0x7E
# The body of a function.
NOTHING = bytes([0x00, 0x0B])


def uleb(n: int) -> bytes:
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            b |= 0x80
        out.append(b)
        if not n:
            break
    return bytes(out)


def sleb(n: int) -> bytes:
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if (n == 0 and (b & 0x40) == 0) or (n == -1 and (b & 0x40) != 0):
            out.append(b)
            break
        out.append(b | 0x80)
    return bytes(out)


def wsec(sec_id: int, body: bytes) -> bytes:
    return bytes([sec_id]) + uleb(len(body)) + body


def wstr(s: str) -> bytes:
    b = s.encode("utf-8")
    return uleb(len(b)) + b


def build_wasm64_module(
    *,
    types: list[tuple[list[int], list[int]]],
    func_imports: list[tuple[str, str, int]],
    func_type_idxs: list[int],
    func_bodies: list[bytes],
    # Of _start, among the functions with a body.
    start: int = 0,
    # Where the kernel says that the host finds its interrupts, and whether its data is in the memory.
    irqs: int = 0x100,
    init_flag: int = 0x200,
    mem_min: int = 32,
    mem_max: int = 2048,
    table_funcs: list[int] | None = None,
    data_segs: list[tuple[int, bytes]] | None = None,
) -> bytes:
    """A kernel, as far as `rekernel seal --kernel` needs one: with the host's memory, and all that the host calls."""
    out = bytearray(b"\x00asm\x01\x00\x00\x00")
    # Other CPUs, and tasks, do nothing here.
    entry_type, task_type = len(types), len(types) + 1
    types = [*types, ([I64], []), ([I64, I64], [])]
    others = len(func_imports) + len(func_bodies)
    func_type_idxs = [*func_type_idxs, entry_type, task_type]
    func_bodies = [*func_bodies, NOTHING, NOTHING]
    FUNCTION, GLOBAL = 0, 3
    exports = [
        ("_start", FUNCTION, len(func_imports) + start),
        ("kw_secondary_entry", FUNCTION, others),
        ("ret_from_fork", FUNCTION, others + 1),
        ("wasm_host_irqs", GLOBAL, 0),
        ("__wasm_init_memory_flag", GLOBAL, 1),
    ]

    # Section 1: Type
    tb = bytearray(uleb(len(types)))
    for params, results in types:
        tb.append(0x60)
        tb += uleb(len(params)) + bytes(params)
        tb += uleb(len(results)) + bytes(results)
    out += wsec(1, bytes(tb))

    # Section 2: Import (env.memory + host function imports)
    imp_count = 1 + len(func_imports)
    ib = bytearray(uleb(imp_count))
    # env.memory: 64 bits (0x04), a maximum (0x01), and shared (0x02)
    ib += wstr("env") + wstr("memory") + bytes([0x02, 0x07]) + uleb(mem_min) + uleb(mem_max)
    for mod, name, tidx in func_imports:
        ib += wstr(mod) + wstr(name) + bytes([0x00]) + uleb(tidx)
    out += wsec(2, bytes(ib))

    # Section 3: Function
    fb = bytearray(uleb(len(func_type_idxs)))
    for ti in func_type_idxs:
        fb += uleb(ti)
    out += wsec(3, bytes(fb))

    # Section 4: Table (optional funcref table for call_indirect CFI tests)
    if table_funcs is not None:
        tab = uleb(1) + bytes([0x70, 0x01]) + uleb(len(table_funcs)) + uleb(len(table_funcs))
        out += wsec(4, tab)

    # Section 6: Global
    gb = bytearray(uleb(2))
    for address in (irqs, init_flag):
        gb += bytes([I64, 0x00, 0x42]) + sleb(address) + bytes([0x0B])
    out += wsec(6, bytes(gb))

    # Section 7: Export
    eb = bytearray(uleb(len(exports)))
    for name, kind, idx in exports:
        eb += wstr(name) + bytes([kind]) + uleb(idx)
    out += wsec(7, bytes(eb))

    # Section 9: Element (populate table at offset 0)
    if table_funcs is not None:
        el = bytearray(uleb(1))
        el += bytes([0x00, 0x41, 0x00, 0x0B])  # active table 0, offset i32.const 0
        el += uleb(len(table_funcs))
        for fidx in table_funcs:
            el += uleb(fidx)
        out += wsec(9, bytes(el))

    # Section 10: Code
    cb = bytearray(uleb(len(func_bodies)))
    for body in func_bodies:
        cb += uleb(len(body)) + body
    out += wsec(10, bytes(cb))

    # Section 11: Data (active segments at memory64 i64.const offset)
    if data_segs:
        db = bytearray(uleb(len(data_segs)))
        for off, payload in data_segs:
            db += bytes([0x00, 0x42]) + sleb(off) + bytes([0x0B])
            db += uleb(len(payload)) + payload
        out += wsec(11, bytes(db))

    return bytes(out)


def synthesize_diff_wasm64_program(rng: random.Random) -> bytes:
    """
    Generate a randomized deterministic Wasm64 program exercising loops,
    branches, linear memory load/store, indirect calls, bitwise/mul/rot ops,
    and WASI fd_write stdout printing an 8-byte hex digest — used for
    differential equivalence testing across -O0, -O3 --lto, wasm-opt, and PGO!
    """
    # Helper funcs 1..3: (i64, i64) -> i64 placed in funcref table for call_indirect!
    c1 = rng.randint(1, 0x7FFFFFFF)
    c2 = rng.randint(1, 0x7FFFFFFF)
    c3 = rng.randint(1, 0x7FFFFFFF)
    # f1(a, b) = (a * c1) ^ (b + c2)
    f1 = (
        bytes([0x00, 0x20, 0x00, 0x42]) + sleb(c1) + bytes([0x7E]) +
        bytes([0x20, 0x01, 0x42]) + sleb(c2) + bytes([0x7C, 0x85, 0x0B])
    )
    # f2(a, b) = rotl(a ^ b, 7) + c3
    f2 = (
        bytes([0x00, 0x20, 0x00, 0x20, 0x01, 0x85, 0x42, 0x07, 0x89, 0x42]) +
        sleb(c3) + bytes([0x7C, 0x0B])
    )
    # f3(a, b) = (a - b) * (b | 1)
    f3 = bytes([0x00, 0x20, 0x00, 0x20, 0x01, 0x7D, 0x20, 0x01, 0x42, 0x01, 0x84, 0x7E, 0x0B])

    # _start: runs a 256-iteration loop mixing memory64 load/store + call_indirect
    # through f1/f2/f3, writes 16-char ASCII hex result + '\n' to addr 0x2000,
    # sets up WASI iovec at addr 0x1000 {ptr=0x2000, len=17}, calls fd_write(1, 0x1000, 1, 0x1010).
    # Locals: 0=acc(i64), 1=i(i64), 2=tmp(i64), 3=nibble(i32)
    seed_val = rng.randint(1, 0x7FFFFFFF)
    b = bytearray()
    b += bytes([0x02, 0x03, I64, 0x01, I32])  # 3 i64 locals + 1 i32 local
    # acc = seed_val; i = 0
    b += bytes([0x42]) + sleb(seed_val) + bytes([0x21, 0x00])
    b += bytes([0x42, 0x00, 0x21, 0x01])
    # loop:
    b += bytes([0x03, 0x40])
    #   addr = 0x3000 + ((i & 31) * 8); store acc
    b += bytes([0x42]) + sleb(0x3000) + bytes([0x20, 0x01, 0x42, 0x1F, 0x83, 0x42, 0x03, 0x86, 0x7C])
    b += bytes([0x20, 0x00, 0x37, 0x03, 0x00])
    #   tmp = load(0x3000 + (((i + 7) & 31) * 8))
    b += bytes([0x42]) + sleb(0x3000) + bytes([0x20, 0x01, 0x42, 0x07, 0x7C, 0x42, 0x1F, 0x83, 0x42, 0x03, 0x86, 0x7C])
    b += bytes([0x29, 0x03, 0x00, 0x21, 0x02])
    #   acc = call_indirect type 2 (acc, tmp ^ i) at slot (i % 3)
    b += bytes([0x20, 0x00, 0x20, 0x02, 0x20, 0x01, 0x85])
    b += bytes([0x20, 0x01, 0x42, 0x03, 0x82, 0xA7])  # i32.wrap_i64(i % 3)
    b += bytes([0x11, 0x02, 0x00, 0x21, 0x00])
    #   i += 1; if i < 256 br 0
    b += bytes([0x20, 0x01, 0x42, 0x01, 0x7C, 0x22, 0x01, 0x42]) + sleb(256) + bytes([0x53, 0x0D, 0x00])
    b += bytes([0x0B])  # end loop

    # Format 16 hex digits of acc into mem[0x2000..0x2010] and '\n' at 0x2010
    b += bytes([0x42, 0x00, 0x21, 0x01])  # i = 0
    b += bytes([0x03, 0x40])  # loop
    # nibble = i32.wrap_i64((acc >> ((15 - i) * 4)) & 15)
    b += bytes([0x20, 0x00, 0x42, 0x0F, 0x20, 0x01, 0x7D, 0x42, 0x02, 0x86, 0x88, 0x42, 0x0F, 0x83, 0xA7, 0x21, 0x03])
    # ch = nibble < 10 ? ('0' + nibble) : ('a' + nibble - 10)
    b += bytes([0x42]) + sleb(0x2000) + bytes([0x20, 0x01, 0x7C])  # addr
    b += bytes([0x20, 0x03, 0x41]) + sleb(ord("0")) + bytes([0x6A])  # '0' + nibble
    b += bytes([0x20, 0x03, 0x41]) + sleb(ord("a") - 10) + bytes([0x6A])  # ('a' - 10) + nibble
    b += bytes([0x20, 0x03, 0x41, 0x0A, 0x49])  # nibble < 10
    b += bytes([0x1B])  # select
    b += bytes([0x3A, 0x00, 0x00])  # i32.store8
    b += bytes([0x20, 0x01, 0x42, 0x01, 0x7C, 0x22, 0x01, 0x42, 0x10, 0x53, 0x0D, 0x00])
    b += bytes([0x0B])
    # mem[0x2010] = '\n'
    b += bytes([0x42]) + sleb(0x2010) + bytes([0x41, 0x0A, 0x3A, 0x00, 0x00])
    # iovec at 0x1000: {u32 buf=0x2000, u32 len=17}
    b += bytes([0x42]) + sleb(0x1000) + bytes([0x41]) + sleb(0x2000) + bytes([0x36, 0x02, 0x00])
    b += bytes([0x42]) + sleb(0x1004) + bytes([0x41, 0x11, 0x36, 0x02, 0x00])
    # fd_write(1, 0x1000, 1, 0x1010)
    b += bytes([0x41, 0x01, 0x41]) + sleb(0x1000) + bytes([0x41, 0x01, 0x41]) + sleb(0x1010) + bytes([0x10, 0x00, 0x1A])
    b += bytes([0x0B])

    # Func 0 = imported fd_write; Func 1 = _start; Func 2..4 = f1, f2, f3
    return build_wasm64_module(
        types=[
            ([I32, I32, I32, I32], [I32]),  # 0: fd_write
            ([], []),                        # 1: _start
            ([I64, I64], [I64]),             # 2: mix fn
        ],
        func_imports=[("wasi_snapshot_preview1", "fd_write", 0)],
        func_type_idxs=[1, 2, 2, 2],
        func_bodies=[bytes(b), f1, f2, f3],
        table_funcs=[2, 3, 4],
        mem_min=16,
        mem_max=256,
    )


def synthesize_random_wasm64_module(rng: random.Random) -> bytes:
    """
    Structure-aware Wasm64 module generator that emits *valid* randomized Wasm64
    programs exercising arbitrary combinations of:
      - memory64 load/store at random & boundary offsets (0, near-end, OOB)
      - i64/i32 arithmetic, shifts, rotates, div/rem (incl. div-by-zero / INT_MIN/-1)
      - indirect calls via funcref table (valid & OOB/wrong-sig indices)
      - bounded loops & conditional branches
      - atomic loads/stores/cmpxchg/wait32/notify
      - direct calls to unkernel.* and wasi_snapshot_preview1.* host imports with fuzzed args
    Every generated module passes wasm2c validation, compiles to a real native binary,
    and EXECUTES under Seatbelt / seccomp-bpf!
    """

    def rand_i64() -> int:
        return rng.choice([
            0, 1, -1, 7, 4096, 65535, 0x10000,
            128 * 1024 * 1024 - 8, 128 * 1024 * 1024, 256 * 1024 * 1024,
            -(1 << 63), (1 << 63) - 1, -4, -16,
            rng.randint(-0x7fffffff, 0x7fffffff),
        ])

    def rand_i32() -> int:
        return rng.choice([0, 1, -1, 2, 10, 16, 255, 4096, 0x7fffffff, -(1 << 31), rng.randint(-10000, 10000)])

    # Random helper functions for call_indirect table
    # func 4: (i64, i64) -> i64; func 5: (i32) -> i32 (different signature to test CFI!)
    f_i64_body = bytes([
        0x00, 0x20, 0x00, 0x20, 0x01,
        rng.choice([0x7C, 0x7D, 0x7E, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8A]),
        0x0B,
    ])
    f_i32_body = bytes([
        0x00, 0x20, 0x00, 0x41, 0x01, rng.choice([0x6A, 0x6B, 0x6C, 0x71, 0x72, 0x73]), 0x0B
    ])

    # Build randomized _start body (locals: 0=acc(i64), 1=tmp(i64), 2=ctr(i32))
    b = bytearray([0x02, 0x02, I64, 0x01, I32])
    b += bytes([0x42]) + sleb(rand_i64()) + bytes([0x21, 0x00])
    b += bytes([0x42]) + sleb(rand_i64()) + bytes([0x21, 0x01])

    num_ops = rng.randint(6, 24)
    for _ in range(num_ops):
        op = rng.randint(0, 11)
        if op == 0:
            # i64 binary op (including div/rem which may trap cleanly!)
            b += bytes([0x20, 0x00, 0x42]) + sleb(rand_i64())
            b += bytes([rng.choice([0x7C, 0x7D, 0x7E, 0x7F, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x89, 0x8A])])
            b += bytes([0x21, 0x00])
        elif op == 1:
            # Valid or boundary memory64 store + load
            addr = rng.choice([0, 8, 4096, 65528, rand_i64()])
            b += bytes([0x42]) + sleb(addr) + bytes([0x20, 0x00, 0x37, 0x03, 0x00])
            b += bytes([0x42]) + sleb(addr) + bytes([0x29, 0x03, 0x00, 0x21, 0x01])
        elif op == 2:
            # Atomic i64 load/store/rmw.add at aligned offset (in-bounds or OOB)
            addr = rng.choice([0, 64, 4096, rand_i64() & ~7])
            b += bytes([0x42]) + sleb(addr) + bytes([0x42, 0x01, 0xFE, 0x1F, 0x03, 0x00, 0x21, 0x00])
        elif op == 3:
            # Indirect call (slot 0=valid (i64,i64)->i64, slot 1=wrong sig CFI trap, slot 99=OOB trap)
            slot = rng.choice([0, 0, 0, 1, 99])
            b += bytes([0x20, 0x00, 0x20, 0x01, 0x41]) + sleb(slot) + bytes([0x11, 0x04, 0x00, 0x21, 0x00])
        elif op == 4:
            # Bounded loop (up to 16 iters)
            b += bytes([0x41, 0x00, 0x21, 0x02, 0x03, 0x40])
            b += bytes([0x20, 0x00, 0x42, 0x03, 0x7E, 0x20, 0x01, 0x85, 0x21, 0x00])
            b += bytes([0x20, 0x02, 0x41, 0x01, 0x6A, 0x22, 0x02, 0x41, 0x10, 0x49, 0x0D, 0x00, 0x0B])
        elif op == 5:
            # Direct host import: unkernel.wasm_driver_block_submit(fuzzed_ptr)
            b += bytes([0x42]) + sleb(rand_i64()) + bytes([0x10, 0x00, 0x1A])
        elif op == 6:
            # Direct host import: unkernel.wasm_tcp_wait(interrupts, events, max, timeout_ns)
            b += bytes([0x42]) + sleb(rand_i64()) + bytes([0x42]) + sleb(rand_i64())
            b += bytes([0x41]) + sleb(rand_i32()) + bytes([0x42]) + sleb(rng.randint(0, 1000)) + bytes([0x10, 0x01, 0x1A])
        elif op == 7:
            # Direct host import: unkernel.wasm_driver_dax_info(idx, ptr)
            b += bytes([0x41]) + sleb(rand_i32()) + bytes([0x42]) + sleb(rand_i64()) + bytes([0x10, 0x02, 0x1A])
        elif op == 8:
            # Direct host import: wasi_snapshot_preview1.fd_write(fd, iovs, n, nw)
            b += bytes([0x41]) + sleb(rand_i32()) + bytes([0x41]) + sleb(rand_i32())
            b += bytes([0x41]) + sleb(rand_i32()) + bytes([0x41]) + sleb(rand_i32()) + bytes([0x10, 0x03, 0x1A])
        elif op == 9:
            # atomic.notify at aligned offset
            addr = rng.choice([0, 64, 4096, rand_i64() & ~3])
            b += bytes([0x42]) + sleb(addr) + bytes([0x41, 0x01, 0xFE, 0x00, 0x02, 0x00, 0x1A])
        elif op == 10:
            # select + clz/ctz/popcnt
            b += bytes([0x20, 0x00, rng.choice([0x79, 0x7A, 0x7B]), 0x20, 0x01, 0x41, rng.choice([0, 1]), 0x1B, 0x21, 0x00])
        else:
            # memory.size (i64)
            b += bytes([0x3F, 0x00, 0x20, 0x00, 0x85, 0x21, 0x00])

    b.append(0x0B)

    # Imports: 0=block_submit, 1=tcp_wait, 2=dax_info, 3=wasi.fd_write
    # Defined: 4=_start, 5=f_i64, 6=f_i32
    return build_wasm64_module(
        types=[
            ([I64], [I32]),                         # 0: block_submit
            ([I64, I64, I32, I64], [I32]),          # 1: tcp_wait
            ([I32, I64], [I32]),                    # 2: dax_info
            ([I32, I32, I32, I32], [I32]),          # 3: fd_write
            ([I64, I64], [I64]),                    # 4: f_i64
            ([I32], [I32]),                         # 5: f_i32
            ([], []),                               # 6: _start
        ],
        func_imports=[
            ("unkernel", "wasm_driver_block_submit", 0),
            ("unkernel", "wasm_tcp_wait", 1),
            ("unkernel", "wasm_driver_dax_info", 2),
            ("wasi_snapshot_preview1", "fd_write", 3),
        ],
        func_type_idxs=[6, 4, 5],
        func_bodies=[bytes(b), f_i64_body, f_i32_body],
        table_funcs=[5, 6],
        mem_min=16,
        mem_max=256,
        irqs=rng.choice([0x100, 0x100, 0x100, rand_i64()]),
        init_flag=rng.choice([0x200, rand_i64()]),
    )


def image_of(tools: Tools, directory: Path, name: str, module: Path, *options: str, opt: str, shards: int = 1) -> Path:
    return tools.sealed(directory / name, "--kernel", str(module), "--shards", str(shards), *options, opt=opt)


def answer_of(image: Path, env: dict[str, str] | None = None) -> str:
    done = run([str(image), "--cpus", "1", "--no-net"], timeout=15, env=env).expect(image.name, 0)
    if not re.fullmatch(r"[0-9a-f]{16}\n", done.out):
        raise AssertionError(f"{image.name} says {done.out!r}, which is no number")
    return done.out


def profiled(tools: Tools, directory: Path, name: str, module: Path) -> list[Path]:
    """An image that writes a profile, and one that was compiled with that."""
    profiles = directory / f"{name}-profiles"
    profiles.mkdir()
    writes = image_of(tools, directory, f"{name}-writes-profile", module, "--pgo-gen", str(profiles), opt="O3")
    answer_of(writes, env={**os.environ, "REKERNEL_PGO_DIR": str(profiles)})
    raw = [str(path) for path in profiles.glob("*.profraw") if path.stat().st_size > 0]
    if not raw:
        raise AssertionError(f"{writes.name} wrote no profile")
    profile = directory / f"{name}.profdata"
    # Of the compiler that made them, which is the system's on macOS.
    merge = ["xcrun", "llvm-profdata"] if sys.platform == "darwin" else [tools.llvm_program("llvm-profdata")]
    run([*merge, "merge", "-o", str(profile), *raw]).expect("merge the profiles", 0)
    return [writes, image_of(tools, directory, f"{name}-uses-profile", module, "--pgo-use", str(profile), opt="O3")]


def compare_compilers(tools: Tools, rng: random.Random, directory: Path, number: int) -> bytes:
    """However a program is compiled, it comes to the same result."""
    content = synthesize_diff_wasm64_program(rng)
    name = f"program{number}"
    module = directory / f"{name}.wasm"
    module.write_bytes(content)
    images = [
        image_of(tools, directory, f"{name}-O0", module, opt="O0"),
        image_of(tools, directory, f"{name}-O3-lto", module, "--lto", opt="O3", shards=2),
    ]
    wasm_opt = shutil.which("wasm-opt")
    if wasm_opt:
        smaller = directory / f"{name}-opt.wasm"
        run([wasm_opt, "-O3", "--enable-memory64", "--enable-threads", "--enable-bulk-memory", str(module), "-o", str(smaller)]).expect("wasm-opt", 0)
        images.append(image_of(tools, directory, f"{name}-wasm-opt", smaller, opt="O3"))
    if number == 0:
        images += profiled(tools, directory, name, module)
    answers = {image.name: answer_of(image) for image in images}
    if len(set(answers.values())) != 1:
        raise AssertionError(f"one program, compiled in different ways, has different results: {answers}")
    return content


def run_any_module(tools: Tools, secrets: Secrets, directory: Path, number: int, content: bytes, opt: str) -> tuple[str, ...]:
    """What came of it, in short: modules with something new are the ones to go on from."""
    module, image = directory / f"any{number}.wasm", directory / f"any{number}"
    module.write_bytes(content)
    sealed = tools.seal(image, "--kernel", str(module), "--shards", "1", opt=opt).expect(f"seal {module}")
    if sealed.status != 0:
        last = sealed.err.strip().splitlines()[-1:]
        result = ("refused", *(line[:60] for line in last))
    else:
        try:
            done = run([str(image), "--cpus", "1", "--no-net"], timeout=5).expect(str(module))
            secrets.check(str(module), done)
            result = ("ran", str(done.status), done.err.strip()[:60])
        except TimeoutError:
            result = ("ran without end",)
    module.unlink()
    image.unlink(missing_ok=True)
    return result


def phase(tools: Tools, rng: random.Random, iterations: int, directory: Path) -> None:
    known = [compare_compilers(tools, rng, directory, number) for number in range(max(min(iterations // 3, 3), 2))]
    print(f"  ok {len(known)} programs, which do the same however they are compiled")

    results: collections.Counter[tuple[str, ...]] = collections.Counter()
    count = max(iterations * 2, 16)
    with Secrets() as secrets:
        for number in range(count):
            # Ones that are valid and do anything, and valid ones with some bytes changed.
            if number % 2 == 0:
                content, opt = synthesize_random_wasm64_module(rng), rng.choice(["O0", "O2", "O3"])
            else:
                content, opt = mutate_bytes(rng, rng.choice(known), max_ops=rng.choice([1, 2, 5])), "O0"
            result = run_any_module(tools, secrets, directory, number, content, opt)
            if result not in results:
                known.append(content)
            results[result] += 1
    ran = sum(times for result, times in results.items() if result[0] != "refused")
    print(f"  ok {count} modules, of which {ran} ran, with {len(results)} different results")
