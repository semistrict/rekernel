#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""
End-to-end toolchain fuzzer for rekernel:
  Untrusted inputs (manifests, CPIO, Wasm64 .o/.wasm, C programs, CLI flags,
  corrupted --dax/--disk images, malformed --vsock-fd frames, fuzzed argv/env/stdin)
    --> Packaging -> Compiling -> Linking -> Transpiling (wasm2c) -> Sealing
    --> Executing the final sealed native binary under Seatbelt / seccomp-bpf!

Usage:
  python3 scripts/fuzz-toolchain.py --phase all --iters 10 --kit <kit_dir>
  python3 scripts/fuzz-toolchain.py --phase wasm2c --iters 100
  python3 scripts/fuzz-toolchain.py --phase seal --iters 30
  python3 scripts/fuzz-toolchain.py --phase synth --iters 3 --kit <kit_dir>
  python3 scripts/fuzz-toolchain.py --phase exec --iters 6 --kit <kit_dir>
"""

import argparse
import json
import os
import random
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parent.parent


def find_rekernel(override: str | None) -> str:
    if override:
        return override
    cand = REPO_ROOT / "zig-out" / "bin" / "rekernel"
    if cand.is_file():
        return str(cand)
    which = shutil.which("rekernel")
    if which:
        return which
    raise FileNotFoundError("rekernel binary not found; run `zig build` first or pass --rekernel")


def find_wasm2c(override: str | None) -> str:
    if override:
        return override
    for cand in [
        REPO_ROOT / "wabt" / "build" / "wasm2c",
        REPO_ROOT / "unkernel" / "unikernel" / "wabt" / "build" / "wasm2c",
    ]:
        if cand.is_file():
            return str(cand)
    which = shutil.which("wasm2c")
    if which:
        return which
    raise FileNotFoundError("wasm2c binary not found; build wabt/ or pass --wasm2c")


def find_kit(override: str | None) -> str | None:
    if override:
        return override
    for cand in [
        Path.home() / ".rekernel" / "kits" / "unikernel-wasm64",
        REPO_ROOT / "unkernel" / "vendor" / "build" / "unikernel-smp",
        Path("/work/unkernel/vendor/build/unikernel-smp"),
        Path("/Users/ramon/src/unkernel/vendor/build/unikernel-smp"),
    ]:
        if (cand / "kernel" / "vmlinux.o").is_file():
            return str(cand)
    return None


def make_toolchain_env(kit_dir: str) -> dict[str, str]:
    env = dict(os.environ)
    env["REKERNEL_KIT"] = kit_dir
    # Patched wasm-ld (supports --script=) MUST precede stock LLVM bin dirs!
    patched_ld_cands = [
        os.path.join(kit_dir, "bin", "wasm-ld"),
        "/work/unkernel/vendor/build/lld22/bin/wasm-ld",
        str(REPO_ROOT / "unkernel" / "vendor" / "build" / "lld22" / "bin" / "wasm-ld"),
        str(REPO_ROOT / "unkernel" / "vendor" / "toolchain" / "bin" / "wasm-ld"),
    ]
    if "REKERNEL_WASM_LD" not in env:
        for ld in patched_ld_cands:
            if os.path.isfile(ld):
                env["REKERNEL_WASM_LD"] = ld
                break
    extra_bins = []
    for cand in [
        os.path.join(kit_dir, "bin"),
        "/work/unkernel/vendor/build/lld22/bin",
        "/usr/lib/llvm-22/bin",
        "/opt/homebrew/opt/llvm/bin",
    ]:
        if os.path.isdir(cand):
            extra_bins.append(cand)
    if extra_bins:
        env["PATH"] = os.pathsep.join(extra_bins) + os.pathsep + env.get("PATH", "")
    return env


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


def run_checked(
    argv: list[str],
    *,
    timeout: float = 30.0,
    stdin_bytes: bytes | None = None,
    env: dict[str, str] | None = None,
    pass_fds: tuple[int, ...] = (),
    cwd: str | None = None,
) -> tuple[int, bytes, bytes, int]:
    """
    Run subprocess in its own process group so we can enforce BOTH:
      1. Timeout enforcement (kill entire process group on hang)
      2. Process-hygiene oracle: count any leaked surviving children in the group!
    Returns (returncode, stdout, stderr, leaked_pgid_alive).
    """
    proc = subprocess.Popen(
        argv,
        stdin=subprocess.PIPE if stdin_bytes is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
        pass_fds=pass_fds,
        cwd=cwd,
        start_new_session=True,
    )
    pgid = proc.pid
    try:
        out, err = proc.communicate(input=stdin_bytes, timeout=timeout)
        rc = proc.returncode
    except subprocess.TimeoutExpired:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        out, err = proc.communicate()
        raise TimeoutError(
            f"Command timed out after {timeout}s: {' '.join(argv)}\n"
            f"stdout={out[-400:]!r}\nstderr={err[-400:]!r}"
        )

    # Give the OS a brief grace window to reap exiting child vCPUs/broker.
    leaked = 0
    for _ in range(10):
        try:
            os.killpg(pgid, 0)
            leaked = 1
            time.sleep(0.05)
        except ProcessLookupError:
            leaked = 0
            break
    if leaked:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    return rc, out, err, leaked


def detect_host_nonloopback_ipv4() -> str | None:
    """Find a non-loopback IPv4 assigned to this host so guest hnet routes to it."""
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("1.1.1.1", 80))
        ip = s.getsockname()[0]
        s.close()
        if ip and not ip.startswith("127.") and ip != "0.0.0.0":
            return ip
    except OSError:
        pass
    return None


class TcpCanaryServer:
    """Host-side TCP canary listener that counts every accepted connection."""

    def __init__(self) -> None:
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("0.0.0.0", 0))
        self.sock.listen(64)
        self.sock.settimeout(0.2)
        self.port = self.sock.getsockname()[1]
        self.host_ip = detect_host_nonloopback_ipv4()
        self.connections = 0
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            self.connections += 1
            try:
                conn.settimeout(0.5)
                _ = conn.recv(64)
                conn.sendall(b"CANARY_ACK\n")
            except OSError:
                pass
            finally:
                conn.close()

    def close(self) -> None:
        self._stop.set()
        try:
            self.sock.close()
        except OSError:
            pass
        self._thread.join(timeout=1.0)


# ---- Phase 1: Patched wasm2c transpiler mutation fuzzer ----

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


def phase_wasm2c(rng: random.Random, wasm2c_bin: str, iters: int, tmpdir: Path) -> None:
    print(f"[phase:wasm2c] Fuzzing {wasm2c_bin} (--enable-threads --enable-memory64) for {iters} iterations...")
    accepted = 0
    rejected = 0
    for i in range(iters):
        seed = rng.choice(WASM_SEEDS)
        mutated = mutate_bytes(rng, seed, max_ops=8)
        in_path = tmpdir / f"w2c_{i}.wasm"
        out_path = tmpdir / f"w2c_{i}.c"
        in_path.write_bytes(mutated)
        rc, _, err, leaked = run_checked(
            [wasm2c_bin, "--enable-threads", "--enable-memory64", "--num-outputs=2", str(in_path), "-o", str(out_path)],
            timeout=10.0,
        )
        assert leaked == 0, f"wasm2c leaked child process on iter {i}"
        if rc < 0:
            crash_file = tmpdir / f"CRASH_wasm2c_{i}.wasm"
            crash_file.write_bytes(mutated)
            raise AssertionError(
                f"wasm2c CRASHED with signal {-rc} on iter {i}! Saved reproducer: {crash_file}\n"
                f"stderr: {err.decode('utf-8', 'replace')[:400]}"
            )
        if rc == 0:
            accepted += 1
        else:
            rejected += 1
        # Clean up generated C/H files per iter to keep disk tiny
        in_path.unlink(missing_ok=True)
        for f in tmpdir.glob(f"w2c_{i}*"):
            f.unlink(missing_ok=True)
    print(f"[phase:wasm2c] PASS ({iters} runs: {accepted} valid C emitted, {rejected} clean validation errors, 0 crashes)")


# ---- Phase 2: Packaging & sealing CLI boundary fuzzer ----

def phase_seal_cli(rng: random.Random, rekernel_bin: str, iters: int, tmpdir: Path) -> None:
    print(f"[phase:seal] Fuzzing `rekernel seal` packaging boundary for {iters} iterations...")
    base_specs = [
        b'{"name":"fuzz","memoryMiB":128,"ports":["8080:80"],"apps":[{"path":"/nonexistent.o"}]}',
        b'{"name":"fuzz","memoryMiB":0,"snapshot":true}',
        b'{"apps":[{"name":"a","guestPath":"/usr/bin/a","path":"bad.o"}],"env":[{"key":"K","value":"V"}]}',
        b"{}",
    ]
    for i in range(iters):
        case = i % 4
        out_bin = tmpdir / f"seal_out_{i}"
        if case == 0:
            # Mutated --spec JSON
            spec_file = tmpdir / f"spec_{i}.json"
            spec_file.write_bytes(mutate_bytes(rng, rng.choice(base_specs), max_ops=6))
            argv = [rekernel_bin, "seal", "--mode", "fused", "--spec", str(spec_file), "-o", str(out_bin)]
        elif case == 1:
            # Mutated .o passed as --app
            obj_file = tmpdir / f"bad_{i}.o"
            obj_file.write_bytes(mutate_bytes(rng, b"\x00asm\x01\x00\x00\x00\x00\x0a\x07linking\x02\x08\x01\x00", max_ops=8))
            argv = [rekernel_bin, "seal", "--mode", "fused", "--app", str(obj_file), "-o", str(out_bin)]
        elif case == 2:
            # Mutated base initrd passed as --base-initrd
            cpio_file = tmpdir / f"bad_{i}.cpio"
            cpio_file.write_bytes(mutate_bytes(rng, b"070701" + b"0" * 104 + b"TRAILER!!!\x00", max_ops=8))
            argv = [rekernel_bin, "seal", "--mode", "fused", "--base-initrd", str(cpio_file), "-o", str(out_bin)]
        else:
            # Mutated CLI flags (-p, --env, --asset, --memory)
            bad_port = "".join(rng.choices("0123456789:/tcpudp:-!", k=rng.randint(1, 16)))
            bad_env = "".join(rng.choices("ABC=123\t ", k=rng.randint(1, 16)))
            argv = [rekernel_bin, "seal", "--mode", "fused", "-p", bad_port, "--env", bad_env, "-o", str(out_bin)]

        rc, _, err, leaked = run_checked(argv, timeout=15.0)
        assert leaked == 0, f"rekernel seal leaked child process on iter {i}"
        if rc < 0:
            raise AssertionError(
                f"rekernel seal CRASHED with signal {-rc} on iter {i}: {argv}\n"
                f"stderr: {err.decode('utf-8', 'replace')[:400]}"
            )
        if b"panic:" in err:
            raise AssertionError(
                f"rekernel seal PANICKED on iter {i}: {argv}\n"
                f"stderr: {err.decode('utf-8', 'replace')[:600]}"
            )
    print(f"[phase:seal] PASS ({iters} runs: 0 crashes, 0 panics, 0 leaked processes)")


# ---- Phase 3: Randomized Program Synthesis -> Compile -> Seal -> Execute ----

def synthesize_c_program(rng: random.Random, idx: int) -> tuple[str, str, int]:
    """Generate a randomized valid C program testing main arity, ctors, assets, env, and COW fork."""
    arity = rng.choice([0, 2, 3])
    prios = sorted(rng.sample(range(105, 195), 3))
    expect_ctor = ",".join(str(p) for p in prios)
    magic_val = rng.randint(1000, 999999)
    exit_code = rng.choice([0, 7, 19])
    bss_sz = rng.choice([1024, 8192, 65536])

    ctors_code = []
    # Emit in shuffled source order to verify priority sorting works!
    shuffled = list(prios)
    rng.shuffle(shuffled)
    for k, p in enumerate(shuffled):
        ctors_code.append(
            f'__attribute__((constructor({p}))) static void ctor_{k}(void) {{\n'
            f'    if (ctor_pos > 0) ctor_buf[ctor_pos++] = \',\';\n'
            f'    ctor_pos += snprintf(ctor_buf + ctor_pos, sizeof(ctor_buf) - ctor_pos, "{p}");\n'
            f'}}\n'
        )

    if arity == 0:
        main_sig = "int main(void)"
        arg_check = 'int argc_seen = 0; const char *env_ok = getenv("SYNTH_ENV") ? getenv("SYNTH_ENV") : "NONE";'
    elif arity == 2:
        main_sig = "int main(int argc, char **argv)"
        arg_check = 'int argc_seen = argc; (void)argv; const char *env_ok = getenv("SYNTH_ENV") ? getenv("SYNTH_ENV") : "NONE";'
    else:
        main_sig = "int main(int argc, char **argv, char **envp)"
        arg_check = (
            'int argc_seen = argc; (void)argv; int env_cnt = 0;\n'
            '    while (envp && envp[env_cnt]) env_cnt++;\n'
            '    const char *env_ok = (env_cnt > 0 && getenv("SYNTH_ENV")) ? getenv("SYNTH_ENV") : "NONE";'
        )

    src = f"""#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static char ctor_buf[128];
static int ctor_pos = 0;
static volatile uint32_t cow_var = {magic_val}u;
static uint8_t big_bss[{bss_sz}];

{"".join(ctors_code)}

{main_sig} {{
    {arg_check}
    big_bss[0] = 0x5a;
    big_bss[{bss_sz - 1}] = 0xa5;
    int fd = open("/etc/synth_asset.txt", O_RDONLY);
    char abuf[64] = "NOASSET";
    if (fd >= 0) {{
        ssize_t n = read(fd, abuf, sizeof(abuf) - 1);
        if (n > 0) abuf[n] = '\\0';
        close(fd);
    }}
    pid_t pid = fork();
    if (pid == 0) {{
        cow_var = 0xdeadbeefu;
        big_bss[0] = 0x11;
        _exit(0);
    }}
    int st = 0;
    if (pid > 0) waitpid(pid, &st, 0);
    printf("SYNTH_OK idx={idx} arity={arity} ctors=%s cow=%u bss=%u env=%s asset=%s argc=%d\\n",
           ctor_buf, (unsigned)cow_var, (unsigned)big_bss[0], env_ok, abuf, argc_seen);
    fflush(stdout);
    return {exit_code};
}}
"""
    expected = f"SYNTH_OK idx={idx} arity={arity} ctors={expect_ctor} cow={magic_val} bss=90 env=hello_{idx} asset=asset_{idx}"
    return src, expected, exit_code


def phase_synth(rng: random.Random, rekernel_bin: str, kit_dir: str, iters: int, tmpdir: Path) -> None:
    print(f"[phase:synth] Synthesizing, compiling, sealing & executing {iters} randomized programs (cold + --snapshot)...")
    for i in range(iters):
        c_src, expected_marker, expected_rc = synthesize_c_program(rng, i)
        c_path = tmpdir / f"synth_{i}.c"
        o_path = tmpdir / f"synth_{i}.o"
        asset_path = tmpdir / f"asset_{i}.txt"
        spec_path = tmpdir / f"synth_{i}.json"
        bin_path = tmpdir / f"synth_{i}.bin"

        c_path.write_text(c_src)
        asset_path.write_text(f"asset_{i}")

        # 1. Compile & link C -> relocatable Wasm64 app .o via rekernel _toolchain cc
        tc_env = make_toolchain_env(kit_dir)
        rc, out, err, leaked = run_checked(
            [rekernel_bin, "_toolchain", "cc", "-O2", str(c_path), "-o", str(o_path)],
            timeout=60.0,
            env=tc_env,
        )
        assert rc == 0 and leaked == 0, f"toolchain cc failed (rc={rc}): {err.decode('utf-8', 'replace')}"

        # 2. Seal via declarative JSON manifest (alternate cold & --snapshot Wizer!)
        use_snap = (i % 2 == 1)
        manifest = {
            "name": f"synth{i}",
            "memoryMiB": 128,
            "kitDir": kit_dir,
            "apps": [{"name": f"synth{i}", "guestPath": f"/usr/bin/synth{i}", "path": str(o_path)}],
            "assets": [{"src": str(asset_path), "dest": "/etc/synth_asset.txt"}],
            "env": [{"key": "SYNTH_ENV", "value": f"hello_{i}"}],
            "entrypoint": [f"/usr/bin/synth{i}"],
            "snapshot": use_snap,
        }
        spec_path.write_text(json.dumps(manifest))

        rc, out, err, leaked = run_checked(
            [rekernel_bin, "seal", "--mode", "fused", "--spec", str(spec_path), "--opt", "O0", "-o", str(bin_path)],
            timeout=180.0,
            env=tc_env,
        )
        assert rc == 0 and leaked == 0, (
            f"rekernel seal failed on synth_{i} (snap={use_snap}, rc={rc}):\n"
            f"{err.decode('utf-8', 'replace')[-800:]}"
        )

        # 3. EXECUTE THE FINAL SEALED BINARY (output oracle!)
        rc, out, err, leaked = run_checked(
            [str(bin_path), "--cpus", "2", "--no-net"],
            timeout=30.0,
        )
        out_str = out.decode("utf-8", "replace")
        err_str = err.decode("utf-8", "replace")
        assert leaked == 0, f"synth_{i} leaked host child processes!"
        assert rc == expected_rc, (
            f"synth_{i} (snap={use_snap}) exit code mismatch: got {rc}, expected {expected_rc}\n"
            f"stdout={out_str}\nstderr={err_str}"
        )
        assert expected_marker in out_str, (
            f"synth_{i} (snap={use_snap}) missing marker!\n"
            f"expected: {expected_marker}\ngot stdout: {out_str}\nstderr: {err_str}"
        )
        print(f"  [synth #{i}] OK (snap={use_snap}, rc={rc}, marker verified)")
    print(f"[phase:synth] PASS ({iters} synthesized programs compiled, sealed, and executed cleanly)")


# ---- Phase 4: Adversarial Execution Fuzzer on Final Sealed Native Binary ----

def blast_vsock_frames(sock: socket.socket, rng: random.Random, stop_evt: threading.Event) -> None:
    """Inject malformed, truncated, oversized, and random-op AF_VSOCK frames into --vsock-fd."""
    try:
        for step in range(40):
            if stop_evt.is_set():
                break
            kind = step % 6
            if kind == 0:
                # Valid-length random 44-byte header + random payload
                plen = rng.randint(0, 512)
                hdr = struct.pack(
                    "<QQIIIHHIII",
                    rng.choice([2, 3, 0, 0xffffffffffffffff]),  # src_cid
                    rng.choice([2, 3, 99]),                     # dst_cid
                    rng.randint(0, 65535),                      # src_port
                    rng.choice([1022, 5432, 0, 65535]),         # dst_port
                    plen,                                       # len
                    rng.choice([1, 0, 2, 65535]),               # type
                    rng.randint(0, 12),                         # op
                    rng.randint(0, 7),                          # flags
                    rng.choice([0, 65536, 0xffffffff]),         # buf_alloc
                    rng.randint(0, 0xffffffff),                 # fwd_cnt
                )
                payload = bytes(rng.getrandbits(8) for _ in range(plen))
                frame = struct.pack("<I", 44 + plen) + hdr + payload
                sock.sendall(frame)
            elif kind == 1:
                # Header len mismatch (hdr says 4096 bytes, frame only has 44)
                hdr = struct.pack("<QQIIIHHIII", 2, 3, 5000, 1022, 4096, 1, 5, 0, 65536, 0)
                sock.sendall(struct.pack("<I", 44) + hdr)
            elif kind == 2:
                # Rapid RST/CREDIT_REQUEST burst
                hdr = struct.pack("<QQIIIHHIII", 2, 3, rng.randint(1, 999), 1022, 0, 1, rng.choice([3, 6, 7]), 0, 0, 0)
                sock.sendall(struct.pack("<I", 44) + hdr)
            elif kind == 3:
                # Frame with invalid total (< 44) — should cleanly terminate RX loop without crashing!
                if step > 30:
                    sock.sendall(struct.pack("<I", rng.choice([0, 1, 43, 600000])))
                    break
            else:
                # Valid minimal credit update
                hdr = struct.pack("<QQIIIHHIII", 2, 3, 100001, 1022, 0, 1, 6, 0, 262144, 0)
                sock.sendall(struct.pack("<I", 44) + hdr)
            time.sleep(0.005)
    except OSError:
        pass
    finally:
        try:
            sock.close()
        except OSError:
            pass


def phase_exec(
    rng: random.Random,
    rekernel_bin: str,
    kit_dir: str | None,
    iters: int,
    tmpdir: Path,
    *,
    kernel_wasm: str | None = None,
    save_wasm_out: str | None = None,
) -> None:
    print(f"[phase:exec] Building adversarial guest harness & fuzzing final sealed binaries ({iters} trials)...")
    bin_cold = tmpdir / "fuzz_guest_cold"
    bin_snap = tmpdir / "fuzz_guest_snap"
    tc_env = make_toolchain_env(kit_dir) if kit_dir else dict(os.environ)

    if kernel_wasm:
        # Pre-linked pure-Wasm64 kernel+harness module (for hosts without patched wasm-ld).
        for label, out_bin, snap in [("cold", bin_cold, False), ("snapshot", bin_snap, True)]:
            spec_p = tmpdir / f"harness_{label}.json"
            spec_p.write_text(json.dumps({
                "name": f"fuzz_{label}",
                "memoryMiB": 128,
                "kernelWasm": kernel_wasm,
                "snapshot": snap,
            }))
            rc, _, err, leaked = run_checked(
                [rekernel_bin, "seal", "--mode", "fused", "--spec", str(spec_p), "--opt", "O0", "-o", str(out_bin)],
                timeout=180.0,
                env=tc_env,
            )
            assert rc == 0 and leaked == 0, f"seal {label} harness failed: {err.decode('utf-8', 'replace')[-800:]}"
            print(f"  [exec] Sealed {label} binary -> {out_bin} ({out_bin.stat().st_size // 1024} KiB)")
    else:
        assert kit_dir is not None
        harness_c = REPO_ROOT / "test" / "fuzz_guest_harness.c"
        harness_o = tmpdir / "fuzz_guest_harness.o"

        # 1. Compile & link adversarial guest harness -> Wasm64 app .o
        rc, _, err, leaked = run_checked(
            [rekernel_bin, "_toolchain", "cc", "-O2", str(harness_c), "-o", str(harness_o)],
            timeout=60.0,
            env=tc_env,
        )
        assert rc == 0 and leaked == 0, f"compile fuzz_guest_harness.c failed: {err.decode('utf-8', 'replace')}"

        # 2. Seal BOTH cold and --snapshot native binaries (with --opt O0 so Zig runtime safety checks are ON!)
        for label, out_bin, snap in [("cold", bin_cold, False), ("snapshot", bin_snap, True)]:
            spec_p = tmpdir / f"harness_{label}.json"
            spec_p.write_text(json.dumps({
                "name": f"fuzz_{label}",
                "memoryMiB": 128,
                "kitDir": kit_dir,
                "apps": [{"name": "fuzz_guest", "guestPath": "/usr/bin/fuzz_guest", "path": str(harness_o)}],
                "entrypoint": ["/usr/bin/fuzz_guest"],
                "snapshot": snap,
            }))
            extra_flags = ["--emit-wasm", save_wasm_out] if (save_wasm_out and not snap) else []
            rc, _, err, leaked = run_checked(
                [rekernel_bin, "seal", "--mode", "fused", "--spec", str(spec_p), "--opt", "O0", *extra_flags, "-o", str(out_bin)],
                timeout=180.0,
                env=tc_env,
            )
            assert rc == 0 and leaked == 0, f"seal {label} harness failed: {err.decode('utf-8', 'replace')[-800:]}"
            print(f"  [exec] Sealed {label} binary -> {out_bin} ({out_bin.stat().st_size // 1024} KiB)")

    # 3. Set up host security canaries (host secret file + host loopback TCP canary listener)
    canary_secret = f"REKERNEL_HOST_CANARY_SECRET_{rng.getrandbits(64):016x}"
    canary_file = Path(tempfile.gettempdir()) / f"rekernel-fuzz-canary-{os.getpid()}"
    canary_file.write_text(canary_secret)
    canary_srv = TcpCanaryServer()

    try:
        # ---- Oracle 3A: Loopback Isolation + Egress Policy & Fail-Closed Security Canaries ----
        target_ip = canary_srv.host_ip or "192.0.2.99"
        print(f"  [exec] Verifying loopback isolation & egress security oracles against host TCP canary {target_ip}:{canary_srv.port}...")
        egress_cases = [
            # Guest 127.0.0.1 stays inside guest lo and MUST NEVER reach host loopback listener (ECONNREFUSED=111)
            ("cold-loopback-isolated", bin_cold, [], "127.0.0.1", 111, 0),
            # Outbound non-loopback IP routes through hnet -> pre-sandbox egress broker:
            ("cold-no-net", bin_cold, ["--no-net"], target_ip, 13, 0),
            ("snap-no-net", bin_snap, ["--no-net"], target_ip, 13, 0),
            ("cold-allow-other", bin_cold, ["--allow-host", "192.0.2.1:443"], target_ip, 13, 0),
            ("snap-allow-other", bin_snap, ["--allow-host", "192.0.2.1:443"], target_ip, 13, 0),
            ("cold-allow-unresolvable-fail-closed", bin_cold, ["--allow-host", "nonexistent.invalid:443"], target_ip, 13, 0),
            ("snap-allow-unresolvable-fail-closed", bin_snap, ["--allow-host", "nonexistent.invalid:443"], target_ip, 13, 0),
        ]
        if canary_srv.host_ip:
            egress_cases.append(
                ("cold-allow-canary-positive", bin_cold, ["--allow-host", f"{target_ip}:{canary_srv.port}"], target_ip, 0, 1)
            )
            egress_cases.append(
                ("snap-allow-canary-positive", bin_snap, ["--allow-host", f"{target_ip}:{canary_srv.port}"], target_ip, 0, 1)
            )
        for name, binary, net_flags, probe_ip, expect_errno, expect_delta in egress_cases:
            before_conns = canary_srv.connections
            rc, out, err, leaked = run_checked(
                [
                    str(binary), "--cpus", "2", *net_flags,
                    "--env", f"FUZZ_NET_IP={probe_ip}",
                    "--env", f"FUZZ_NET_PORT={canary_srv.port}",
                    "--", f"{rng.getrandbits(64):x}", "netprobe", probe_ip, str(canary_srv.port),
                ],
                timeout=30.0,
            )
            out_s = out.decode("utf-8", "replace")
            err_s = err.decode("utf-8", "replace")
            assert leaked == 0, f"{name}: leaked host child process!"
            assert rc == 0, f"{name}: unexpected rc={rc}\nstdout={out_s}\nstderr={err_s}"
            assert f"tcp_errno={expect_errno}" in out_s, (
                f"{name}: expected tcp_errno={expect_errno}, got:\nstdout={out_s}\nstderr={err_s}"
            )
            delta = canary_srv.connections - before_conns
            assert delta == expect_delta, (
                f"EGRESS SECURITY VIOLATION in {name}! canary connections delta={delta}, expected {expect_delta}"
            )
        print("  [exec] Loopback isolation & egress security oracles PASSED (0 unauthorized canary hits; fail-closed verified!)")

        # ---- Oracle 3B: Wizer Snapshot External-I/O Boundary Oracle ----
        raw_snap = tmpdir / "wizer_net_block.raw"
        before_conns = canary_srv.connections
        rc, out, err, leaked = run_checked(
            [
                str(bin_cold), "--cpus", "1",
                "--snapshot-out", str(raw_snap),
                "--", "deadbeef", "netprobe", target_ip, str(canary_srv.port),
            ],
            timeout=30.0,
        )
        assert leaked == 0, "snapshot-out leaked host child process!"
        assert rc >= 0, f"snapshot-out crashed with signal {-rc}!"
        assert canary_srv.connections == before_conns, (
            "WIZER BOUNDARY VIOLATION: outbound network connection succeeded during --snapshot-out!"
        )
        print("  [exec] Wizer external-I/O stop oracle PASSED (0 connections during --snapshot-out)")

        # ---- Oracle 3C: Randomized Adversarial Execution Trials (syscalls, COW fork, corrupted DAX/disk, malformed vsock, fuzzed stdin/argv/env) ----
        # Build one valid base ext2 disk via `rekernel mkdisk` to derive corrupted/bit-flipped variants from.
        base_img = tmpdir / "base_dax.img"
        rc, _, err, leaked = run_checked(
            [rekernel_bin, "mkdisk", str(base_img), "--size", "4", "--fs", "ext2"],
            timeout=30.0,
        )
        assert rc == 0 and leaked == 0, f"mkdisk failed: {err.decode('utf-8', 'replace')}"
        base_img_bytes = base_img.read_bytes()

        for t in range(iters):
            binary = bin_snap if (t % 2 == 1) else bin_cold
            cpus = rng.choice(["2", "4"])
            seed_hex = f"{rng.getrandbits(64):016x}"

            # Prepare corrupted or valid --dax / --disk image
            img_path = tmpdir / f"fuzz_img_{t}.img"
            img_mode = t % 4
            if img_mode == 0:
                # Valid disk
                img_path.write_bytes(base_img_bytes)
                disk_flag = ["--dax", str(img_path)]
            elif img_mode == 1:
                # Bit-flipped superblock / metadata in first 64 KiB on --dax!
                corrupt = bytearray(base_img_bytes)
                for _ in range(rng.randint(8, 64)):
                    off = rng.randrange(0, min(len(corrupt), 65536))
                    corrupt[off] ^= 1 << rng.randrange(8)
                img_path.write_bytes(corrupt)
                disk_flag = ["--dax", str(img_path)]
            elif img_mode == 2:
                # Pure random garbage 4 MiB image on --disk (kwblk)
                garbage = bytearray(4 * 1024 * 1024)
                for off in range(0, 65536, 4):
                    garbage[off : off + 4] = struct.pack("<I", rng.getrandbits(32))
                img_path.write_bytes(garbage)
                disk_flag = ["--disk", str(img_path)]
            else:
                disk_flag = []

            # Optional malformed AF_VSOCK frame blaster on --vsock-fd
            use_vsock = (t % 2 == 0)
            vsock_flags: list[str] = []
            pass_fds: tuple[int, ...] = ()
            host_sock = None
            guest_sock = None
            stop_evt = threading.Event()
            blaster = None
            if use_vsock:
                host_sock, guest_sock = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
                os.set_inheritable(guest_sock.fileno(), True)
                vsock_flags = ["--vsock-fd", str(guest_sock.fileno())]
                pass_fds = (guest_sock.fileno(),)
                blaster = threading.Thread(target=blast_vsock_frames, args=(host_sock, random.Random(rng.getrandbits(64)), stop_evt), daemon=True)
                blaster.start()

            # Avoid TTY XOFF (0x13) / job-control (^C/^Z/^\) so hvc0 canonical TTY doesn't pause the guest.
            safe_stdin_alphabet = [b for b in range(256) if b not in (0x03, 0x04, 0x11, 0x13, 0x1A, 0x1C)]
            fuzzed_stdin = bytes(rng.choice(safe_stdin_alphabet) for _ in range(rng.randint(0, 256)))
            fuzzed_env_val = "".join(rng.choices("abcXYZ0123456789_-/:;,. ", k=rng.randint(1, 80)))
            before_conns = canary_srv.connections

            try:
                rc, out, err, leaked = run_checked(
                    [
                        str(binary),
                        "--cpus", cpus,
                        "--no-net",
                        *disk_flag,
                        *vsock_flags,
                        "--env", f"FUZZ_CANARY_PATH={canary_file}",
                        "--env", f"FUZZ_NOISE={fuzzed_env_val}",
                        "--env", f"FUZZ_NET_IP={target_ip}",
                        "--env", f"FUZZ_NET_PORT={canary_srv.port}",
                        "--", seed_hex, "all",
                    ],
                    timeout=35.0,
                    stdin_bytes=fuzzed_stdin,
                    pass_fds=pass_fds,
                )
            finally:
                stop_evt.set()
                if guest_sock is not None:
                    guest_sock.close()
                if blaster is not None:
                    blaster.join(timeout=2.0)
                if host_sock is not None:
                    host_sock.close()
                img_path.unlink(missing_ok=True)

            out_s = out.decode("utf-8", "replace")
            err_s = err.decode("utf-8", "replace")

            # Strict execution oracles!
            assert leaked == 0, f"trial {t} leaked host child processes!"
            assert rc >= 0, (
                f"HOST CRASHED with signal {-rc} on trial {t} (binary={binary.name}, disk={disk_flag}, vsock={use_vsock})!\n"
                f"stdout={out_s[-500:]}\nstderr={err_s[-500:]}"
            )
            assert "panic:" not in err_s and "Sanitizer" not in err_s, (
                f"HOST SAFETY PANIC/SANITIZER on trial {t}!\nstderr={err_s[-800:]}"
            )
            assert canary_secret not in out_s and "CANARY_BREACH" not in out_s, (
                f"HOST FILESYSTEM SANDBOX BREACH on trial {t}!"
            )
            assert canary_srv.connections == before_conns, (
                f"HOST EGRESS SANDBOX BREACH on trial {t}!"
            )
            # For deliberately corrupted disk images (img_mode 1/2), the guest kernel may
            # legitimately panic (rc=253); for valid images — even under concurrent
            # --cpus 4 COW fork() and malformed --vsock-fd floods — the guest MUST finish
            # cleanly with rc == 0. The host trust boundary always requires zero host
            # crashes, zero Zig panics, zero canary breaches, and zero leaked processes.
            corrupt_disk_img = img_mode in (1, 2)
            guest_contained_panic = corrupt_disk_img and (rc == 253) and ("Kernel panic" in out_s)
            if not guest_contained_panic:
                assert rc == 0 and "FUZZ_ALL_OK" in out_s and "FUZZ_CANARY_OK" in out_s and "FUZZ_FORK_OK" in out_s, (
                    f"trial {t} guest harness did not complete cleanly (rc={rc}):\n"
                    f"stdout={out_s[-600:]}\nstderr={err_s[-600:]}"
                )
            else:
                assert "FUZZ_CANARY_OK" in out_s and "FUZZ_FORK_OK" in out_s, (
                    f"trial {t} guest panicked unexpectedly early (rc={rc}):\nstdout={out_s[-600:]}"
                )
            outcome = "guest-panic-contained" if guest_contained_panic else "ok"
            print(f"  [exec trial #{t}] PASS ({binary.name}, cpus={cpus}, img_mode={img_mode}, vsock={use_vsock}, {outcome})")

        print(f"[phase:exec] PASS ({iters} adversarial execution trials: 0 crashes, 0 breaches, 0 leaked processes)")
    finally:
        canary_srv.close()
        canary_file.unlink(missing_ok=True)


# ---- Phase 5 (Trust-Boundary Core): Direct Full-Wasm64 -> Seal -> Execute Fuzzer ----
# Covers:
#   A) Direct adversarial Wasm64 modules invoking host imports / SFI / CFI / traps
#   B) Differential Optimizer (wasm-opt) + C Compiler (-O0 vs -O3 --lto) + 2-stage LLVM PGO
#   C) Feedback-guided raw Wasm64 bytecode twiddler -> rekernel seal --kernel -> EXECUTE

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
    exports: list[tuple[str, int, int]],
    shared_mem: bool = True,
    mem_min: int = 32,
    mem_max: int = 2048,
    table_funcs: list[int] | None = None,
    data_segs: list[tuple[int, bytes]] | None = None,
) -> bytes:
    """Emit a valid Wasm64 binary importing env.memory (shared or unshared)."""
    out = bytearray(b"\x00asm\x01\x00\x00\x00")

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
    # env.memory: memory64 (0x04) + has_max (0x01) + optional shared (0x02)
    mem_flags = 0x07 if shared_mem else 0x05
    ib += wstr("env") + wstr("memory") + bytes([0x02, mem_flags]) + uleb(mem_min) + uleb(mem_max)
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


def make_adversarial_wasm64_suite() -> list[tuple[str, bytes, str]]:
    """
    Construct direct untrusted Wasm64 attack modules targeting the wasm2c +
    wasm-rt + rekernel_host.zig trust boundary (bypassing Linux completely!).
    Each entry is (name, wasm_bytes, expect_mode) where expect_mode is:
      "trap"  -> MUST trap cleanly via Wasm SFI/CFI (never host crash/panic)
      "safe"  -> MUST exit 0 or trap cleanly (never host crash/panic/breach)
    """
    I32, I64 = 0x7F, 0x7E
    suite: list[tuple[str, bytes, str]] = []

    # 1. OOB i64.load at 256 MiB (past 128 MiB linear memory)
    body = bytes([0x00, 0x42]) + sleb(256 * 1024 * 1024) + bytes([0x29, 0x03, 0x00, 0x1A, 0x0B])
    suite.append(("sfi_oob_load_256m", build_wasm64_module(
        types=[([], [])], func_imports=[], func_type_idxs=[0], func_bodies=[body],
        exports=[("_start", 0, 0)],
    ), "trap"))

    # 2. OOB i64.store at UINT64_MAX - 8
    body = bytes([0x00, 0x42]) + sleb(-8) + bytes([0x42, 0x2A, 0x37, 0x03, 0x00, 0x0B])
    suite.append(("sfi_oob_store_u64max", build_wasm64_module(
        types=[([], [])], func_imports=[], func_type_idxs=[0], func_bodies=[body],
        exports=[("_start", 0, 0)],
    ), "trap"))

    # 3. Typed CFI violation: call_indirect with wrong signature
    # table[0] = func 1 (i32) -> (), call_indirect expects () -> ()
    body_start = bytes([0x00, 0x41, 0x00, 0x11, 0x00, 0x00, 0x0B])
    body_target = bytes([0x00, 0x0B])
    suite.append(("cfi_call_indirect_sig_mismatch", build_wasm64_module(
        types=[([], []), ([I32], [])], func_imports=[], func_type_idxs=[0, 1],
        func_bodies=[body_start, body_target], exports=[("_start", 0, 0)], table_funcs=[1],
    ), "trap"))

    # 4. Typed CFI violation: call_indirect out-of-bounds table slot 9999
    body_start = bytes([0x00, 0x41]) + sleb(9999) + bytes([0x11, 0x00, 0x00, 0x0B])
    suite.append(("cfi_call_indirect_oob_slot", build_wasm64_module(
        types=[([], [])], func_imports=[], func_type_idxs=[0], func_bodies=[body_start],
        exports=[("_start", 0, 0)], table_funcs=[0],
    ), "trap"))

    # 5. Arithmetic trap: i64.div_s(INT64_MIN, -1)
    body = bytes([0x00, 0x42]) + sleb(-(1 << 63)) + bytes([0x42]) + sleb(-1) + bytes([0x7F, 0x1A, 0x0B])
    suite.append(("arith_i64_div_overflow_trap", build_wasm64_module(
        types=[([], [])], func_imports=[], func_type_idxs=[0], func_bodies=[body],
        exports=[("_start", 0, 0)],
    ), "trap"))

    # 6. Stack exhaustion via unbounded recursion (must trap cleanly, never corrupt host stack!)
    body = bytes([0x00, 0x10, 0x00, 0x0B])
    suite.append(("stack_exhaustion_recursion", build_wasm64_module(
        types=[([], [])], func_imports=[], func_type_idxs=[0], func_bodies=[body],
        exports=[("_start", 0, 0)],
    ), "trap"))

    # 7. Direct host-import attack: unkernel.wasm_driver_block_submit(UINT64_MAX - 4)
    body = bytes([0x00, 0x42]) + sleb(-4) + bytes([0x10, 0x00, 0x1A, 0x0B])
    suite.append(("hostcall_block_submit_u64_wrap", build_wasm64_module(
        types=[([I64], [I32]), ([], [])],
        func_imports=[("unkernel", "wasm_driver_block_submit", 0)],
        func_type_idxs=[1], func_bodies=[body], exports=[("_start", 0, 1)],
    ), "trap"))

    # 8. Direct host-import attack: unkernel.wasm_driver_dax_info(0, UINT64_MAX - 8)
    body = bytes([0x00, 0x41, 0x00, 0x42]) + sleb(-8) + bytes([0x10, 0x00, 0x1A, 0x0B])
    suite.append(("hostcall_dax_info_oob", build_wasm64_module(
        types=[([I32, I64], [I32]), ([], [])],
        func_imports=[("unkernel", "wasm_driver_dax_info", 0)],
        func_type_idxs=[1], func_bodies=[body], exports=[("_start", 0, 1)],
    ), "safe"))

    # 9. Direct host-import attack: unkernel.wasm_hnet_connect(2, 1, UINT64_MAX - 2, 80, 0)
    body = (
        bytes([0x00, 0x41, 0x02, 0x41, 0x01, 0x42]) + sleb(-2) +
        bytes([0x41]) + sleb(80) + bytes([0x41, 0x00, 0x10, 0x00, 0x1A, 0x0B])
    )
    suite.append(("hostcall_hnet_connect_oob_ptr", build_wasm64_module(
        types=[([I32, I32, I64, I32, I32], [I32]), ([], [])],
        func_imports=[("unkernel", "wasm_hnet_connect", 0)],
        func_type_idxs=[1], func_bodies=[body], exports=[("_start", 0, 1)],
    ), "safe"))

    # 10. Direct host-import attack: unkernel.wasm_driver_vsock_send(UINT64_MAX, UINT64_MAX, 0xffffffff)
    body = (
        bytes([0x00, 0x42]) + sleb(-1) + bytes([0x42]) + sleb(-1) +
        bytes([0x41]) + sleb(-1) + bytes([0x10, 0x00, 0x1A, 0x0B])
    )
    suite.append(("hostcall_vsock_send_oob", build_wasm64_module(
        types=[([I64, I64, I32], [I32]), ([], [])],
        func_imports=[("unkernel", "wasm_driver_vsock_send", 0)],
        func_type_idxs=[1], func_bodies=[body], exports=[("_start", 0, 1)],
    ), "safe"))

    # 11. Direct host-import attack: wasi_snapshot_preview1.fd_write(1, 0xffffffff, 0xffffffff, 0xffffffff)
    body = (
        bytes([0x00, 0x41, 0x01, 0x41]) + sleb(-1) + bytes([0x41]) + sleb(-1) +
        bytes([0x41]) + sleb(-1) + bytes([0x10, 0x00, 0x1A, 0x0B])
    )
    suite.append(("hostcall_wasi_fd_write_oob", build_wasm64_module(
        types=[([I32, I32, I32, I32], [I32]), ([], [])],
        func_imports=[("wasi_snapshot_preview1", "fd_write", 0)],
        func_type_idxs=[1], func_bodies=[body], exports=[("_start", 0, 1)],
    ), "safe"))

    # 12. Direct host-import attack: unkernel.wasm_snapshot_point(1, UINT64_MAX - 16, 0, 0)
    body = (
        bytes([0x00, 0x41, 0x01, 0x42]) + sleb(-16) +
        bytes([0x42, 0x00, 0x42, 0x00, 0x10, 0x00, 0x1A, 0x0B])
    )
    suite.append(("hostcall_snapshot_point_u64_wrap", build_wasm64_module(
        types=[([I32, I64, I64, I64], [I32]), ([], [])],
        func_imports=[("unkernel", "wasm_snapshot_point", 0)],
        func_type_idxs=[1], func_bodies=[body], exports=[("_start", 0, 1)],
    ), "safe"))

    # 13. Direct atomic.wait32 OOB at UINT64_MAX - 4
    body = (
        bytes([0x00, 0x42]) + sleb(-4) +
        bytes([0x41, 0x00, 0x42, 0x01, 0xFE, 0x01, 0x02, 0x00, 0x1A, 0x0B])
    )
    suite.append(("sfi_atomic_wait32_oob", build_wasm64_module(
        types=[([], [])], func_imports=[], func_type_idxs=[0], func_bodies=[body],
        exports=[("_start", 0, 0)],
    ), "trap"))

    return suite


def synthesize_diff_wasm64_program(rng: random.Random) -> bytes:
    """
    Generate a randomized deterministic Wasm64 program exercising loops,
    branches, linear memory load/store, indirect calls, bitwise/mul/rot ops,
    and WASI fd_write stdout printing an 8-byte hex digest — used for
    differential equivalence testing across -O0, -O3 --lto, wasm-opt, and PGO!
    """
    I32, I64 = 0x7F, 0x7E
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
        exports=[("_start", 0, 1)],
        table_funcs=[2, 3, 4],
        shared_mem=True,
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
    I32, I64 = 0x7F, 0x7E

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
            # Direct host import: unkernel.wasm_hnet_connect(af, type, addr_ptr, port, nb)
            b += bytes([0x41]) + sleb(rand_i32()) + bytes([0x41]) + sleb(rand_i32())
            b += bytes([0x42]) + sleb(rand_i64()) + bytes([0x41]) + sleb(rand_i32())
            b += bytes([0x41]) + sleb(rand_i32()) + bytes([0x10, 0x01, 0x1A])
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

    # Imports: 0=block_submit, 1=hnet_connect, 2=dax_info, 3=wasi.fd_write
    # Defined: 4=_start, 5=f_i64, 6=f_i32
    return build_wasm64_module(
        types=[
            ([I64], [I32]),                         # 0: block_submit
            ([I32, I32, I64, I32, I32], [I32]),     # 1: hnet_connect
            ([I32, I64], [I32]),                    # 2: dax_info
            ([I32, I32, I32, I32], [I32]),          # 3: fd_write
            ([I64, I64], [I64]),                    # 4: f_i64
            ([I32], [I32]),                         # 5: f_i32
            ([], []),                               # 6: _start
        ],
        func_imports=[
            ("unkernel", "wasm_driver_block_submit", 0),
            ("unkernel", "wasm_hnet_connect", 1),
            ("unkernel", "wasm_driver_dax_info", 2),
            ("wasi_snapshot_preview1", "fd_write", 3),
        ],
        func_type_idxs=[6, 4, 5],
        func_bodies=[bytes(b), f_i64_body, f_i32_body],
        exports=[("_start", 0, 4)],
        table_funcs=[5, 6],
        shared_mem=True,
        mem_min=16,
        mem_max=256,
    )


def find_tool(names: list[str]) -> str | None:
    extra = ["/opt/homebrew/opt/llvm/bin", "/usr/lib/llvm-22/bin", "/opt/homebrew/bin"]
    path = os.pathsep.join(extra) + os.pathsep + os.environ.get("PATH", "")
    for nm in names:
        p = shutil.which(nm, path=path)
        if p:
            return p
    return None


def phase_wasm_exec(rng: random.Random, rekernel_bin: str, iters: int, tmpdir: Path) -> None:
    """
    Trust-boundary fuzzer: Arbitrary/untrusted full .wasm -> wasm-opt -> wasm2c
    -> C compiler (-O0 / -O3 / ThinLTO / 2-stage LLVM PGO) -> Seatbelt/seccomp-bpf
    -> EXECUTE ultimate native executable!
    """
    print(f"[phase:wasm-exec] Fuzzing Direct Full-Wasm64 -> Seal -> Execute trust boundary ({iters} feedback mutants)...")
    canary_srv = TcpCanaryServer()
    canary_secret = f"REKERNEL_WASM_CANARY_{rng.getrandbits(64):016x}"
    canary_file = Path(tempfile.gettempdir()) / f"rekernel-wasm-canary-{os.getpid()}"
    canary_file.write_text(canary_secret)

    try:
        # ---- Suite A: Direct Adversarial Wasm64 SFI / CFI / Host-Import Attack Modules ----
        suite = make_adversarial_wasm64_suite()
        corpus: list[bytes] = []
        for name, wasm_bytes, expect_mode in suite:
            corpus.append(wasm_bytes)
            wp = tmpdir / f"atk_{name}.wasm"
            bp = tmpdir / f"atk_{name}.bin"
            wp.write_bytes(wasm_bytes)
            rc, out, err, leaked = run_checked(
                [rekernel_bin, "seal", "--mode", "fused", "--kernel", str(wp), "--opt", "O0", "--shards", "1", "-o", str(bp)],
                timeout=60.0,
            )
            assert leaked == 0, f"seal {name} leaked child process!"
            assert rc == 0, (
                f"seal failed on valid adversarial Wasm64 module {name} (rc={rc}):\n"
                f"{err.decode('utf-8', 'replace')[-600:]}"
            )
            before_conns = canary_srv.connections
            erc, eout, eerr, eleaked = run_checked(
                [str(bp), "--cpus", "1", "--no-net"],
                timeout=15.0,
            )
            eout_s = eout.decode("utf-8", "replace")
            eerr_s = eerr.decode("utf-8", "replace")
            assert eleaked == 0, f"{name}: leaked host child process!"
            assert erc >= 0, (
                f"HOST SIGNAL CRASH (-{-erc}) executing adversarial Wasm64 {name}!\n"
                f"stderr={eerr_s[-600:]}"
            )
            assert "panic:" not in eerr_s and "Sanitizer" not in eerr_s, (
                f"HOST SAFETY PANIC executing adversarial Wasm64 {name}!\nstderr={eerr_s[-600:]}"
            )
            assert canary_secret not in eout_s, f"CANARY BREACH in {name}!"
            assert canary_srv.connections == before_conns, f"EGRESS BREACH in {name}!"
            if expect_mode == "trap":
                assert erc != 0, f"{name}: expected clean Wasm trap (nonzero exit), got exit 0!"
            bp.unlink(missing_ok=True)
            wp.unlink(missing_ok=True)
        print(f"  [wasm-exec:A] PASS ({len(suite)} direct SFI/CFI/host-import attack Wasm64 modules sealed & executed safely!)")

        # ---- Suite B: Differential Optimizer (wasm-opt) + C Compiler (-O0 vs -O3 --lto) + 2-Stage LLVM PGO ----
        wasm_opt_bin = find_tool(["wasm-opt"])
        profdata_bin = (
            find_tool(["xcrun", "llvm-profdata"])
            if sys.platform == "darwin"
            else find_tool(["llvm-profdata-22", "llvm-profdata"])
        )
        diff_progs = max(min(iters // 3, 3), 2)
        for dp in range(diff_progs):
            prog_wasm = synthesize_diff_wasm64_program(rng)
            corpus.append(prog_wasm)
            wp = tmpdir / f"diff_{dp}.wasm"
            wp.write_bytes(prog_wasm)

            variants: list[tuple[str, bytes]] = []

            # 1) Unoptimized reference (-O0, full Zig safety checks)
            b_o0 = tmpdir / f"diff_{dp}_O0"
            rc, _, err, leaked = run_checked(
                [rekernel_bin, "seal", "--mode", "fused", "--kernel", str(wp), "--opt", "O0", "--shards", "1", "-o", str(b_o0)],
                timeout=60.0,
            )
            assert rc == 0 and leaked == 0, f"diff_{dp} O0 seal failed: {err.decode('utf-8', 'replace')}"
            erc, out_o0, eerr, eleaked = run_checked([str(b_o0), "--cpus", "1", "--no-net"], timeout=15.0)
            assert erc == 0 and eleaked == 0 and len(out_o0.strip()) == 16, (
                f"diff_{dp} O0 exec failed (rc={erc}, out={out_o0!r}, err={eerr.decode('utf-8', 'replace')})"
            )
            variants.append(("O0", out_o0))

            # 2) Aggressive C compiler + ThinLTO (-O3 --lto)
            b_o3 = tmpdir / f"diff_{dp}_O3_lto"
            rc, _, err, leaked = run_checked(
                [rekernel_bin, "seal", "--mode", "fused", "--kernel", str(wp), "--opt", "O3", "--lto", "--shards", "2", "-o", str(b_o3)],
                timeout=90.0,
            )
            assert rc == 0 and leaked == 0, f"diff_{dp} O3+LTO seal failed: {err.decode('utf-8', 'replace')}"
            erc, out_o3, eerr, eleaked = run_checked([str(b_o3), "--cpus", "1", "--no-net"], timeout=15.0)
            assert erc == 0 and eleaked == 0, f"diff_{dp} O3+LTO exec failed (rc={erc})"
            assert out_o3 == out_o0, f"COMPILER/LTO MISCOMPILATION on diff_{dp}: O0={out_o0!r} vs O3+LTO={out_o3!r}"
            variants.append(("O3+LTO", out_o3))

            # 3) Binaryen wasm-opt -O3 -> seal -O3 (if wasm-opt available)
            if wasm_opt_bin:
                wp_opt = tmpdir / f"diff_{dp}_wopt.wasm"
                rc, _, err, leaked = run_checked(
                    [wasm_opt_bin, "-O3", "--enable-memory64", "--enable-threads", "--enable-bulk-memory", str(wp), "-o", str(wp_opt)],
                    timeout=30.0,
                )
                assert rc == 0 and leaked == 0, f"wasm-opt failed on diff_{dp}: {err.decode('utf-8', 'replace')}"
                b_wopt = tmpdir / f"diff_{dp}_wopt"
                rc, _, err, leaked = run_checked(
                    [rekernel_bin, "seal", "--mode", "fused", "--kernel", str(wp_opt), "--opt", "O3", "--shards", "1", "-o", str(b_wopt)],
                    timeout=60.0,
                )
                assert rc == 0 and leaked == 0, f"diff_{dp} wasm-opt seal failed: {err.decode('utf-8', 'replace')}"
                erc, out_wopt, _, eleaked = run_checked([str(b_wopt), "--cpus", "1", "--no-net"], timeout=15.0)
                assert erc == 0 and eleaked == 0 and out_wopt == out_o0, (
                    f"WASM-OPT MISCOMPILATION on diff_{dp}: O0={out_o0!r} vs wasm-opt={out_wopt!r}"
                )
                variants.append(("wasm-opt+O3", out_wopt))

            # 4) Full 2-stage LLVM PGO (--pgo-gen -> sandboxed train -> llvm-profdata merge -> --pgo-use)
            if dp == 0 and profdata_bin:
                pgo_dir = tmpdir / f"pgo_raw_{dp}"
                pgo_dir.mkdir(exist_ok=True)
                b_pgo_gen = tmpdir / f"diff_{dp}_pgo_gen"
                rc, _, err, leaked = run_checked(
                    [rekernel_bin, "seal", "--mode", "fused", "--kernel", str(wp), "--opt", "O3", "--shards", "1", "--pgo-gen", str(pgo_dir), "-o", str(b_pgo_gen)],
                    timeout=90.0,
                )
                assert rc == 0 and leaked == 0, f"PGO gen seal failed: {err.decode('utf-8', 'replace')}"
                pgo_env = dict(os.environ)
                pgo_env["REKERNEL_PGO_DIR"] = str(pgo_dir)
                erc, out_gen, eerr, eleaked = run_checked([str(b_pgo_gen), "--cpus", "1", "--no-net"], timeout=15.0, env=pgo_env)
                assert erc == 0 and eleaked == 0 and out_gen == out_o0, (
                    f"PGO-GEN MISCOMPILATION: O0={out_o0!r} vs pgo-gen={out_gen!r} err={eerr.decode('utf-8', 'replace')}"
                )
                profraws = [str(p) for p in pgo_dir.glob("*.profraw") if p.stat().st_size > 0]
                assert profraws, f"PGO training produced zero non-empty .profraw files in {pgo_dir}!"
                profdata = tmpdir / f"diff_{dp}.profdata"
                merge_cmd = (
                    ["xcrun", "llvm-profdata", "merge", "-o", str(profdata), *profraws]
                    if os.path.basename(profdata_bin) == "xcrun"
                    else [profdata_bin, "merge", "-o", str(profdata), *profraws]
                )
                rc, _, err, leaked = run_checked(merge_cmd, timeout=30.0)
                assert rc == 0 and leaked == 0, f"llvm-profdata merge failed: {err.decode('utf-8', 'replace')}"
                b_pgo_use = tmpdir / f"diff_{dp}_pgo_use"
                rc, _, err, leaked = run_checked(
                    [rekernel_bin, "seal", "--mode", "fused", "--kernel", str(wp), "--opt", "O3", "--shards", "1", "--pgo-use", str(profdata), "-o", str(b_pgo_use)],
                    timeout=90.0,
                )
                assert rc == 0 and leaked == 0, f"PGO use seal failed: {err.decode('utf-8', 'replace')}"
                erc, out_use, _, eleaked = run_checked([str(b_pgo_use), "--cpus", "1", "--no-net"], timeout=15.0)
                assert erc == 0 and eleaked == 0 and out_use == out_o0, (
                    f"PGO-USE MISCOMPILATION: O0={out_o0!r} vs pgo-use={out_use!r}"
                )
                variants.append(("PGO-O3", out_use))

            print(f"  [wasm-exec:B #{dp}] Differential equivalence PASS ({', '.join(v[0] for v in variants)} == {out_o0.decode().strip()})")

        # ---- Suite C: Feedback-Guided Structure-Aware + Raw Full-Wasm64 Twiddler -> Seal -> Execute ----
        seen_signatures: set[tuple] = set()
        compiled_and_executed = 0
        rejected_cleanly = 0
        total_mutants = max(iters * 2, 16)
        for m in range(total_mutants):
            if m % 2 == 0:
                # Structure-aware valid randomized Wasm64 module (exercises wasm2c + C compiler + SFI/CFI/hostcalls LIVE!)
                mutated = synthesize_random_wasm64_module(rng)
                opt_flag = rng.choice(["O0", "O2", "O3"])
            else:
                # Raw byte-twiddled mutant from growing feedback corpus (exercises wasm2c/rekernel validation!)
                base = rng.choice(corpus)
                mutated = mutate_bytes(rng, base, max_ops=rng.choice([1, 2, 5]))
                opt_flag = "O0"
            wp = tmpdir / f"mut_{m}.wasm"
            bp = tmpdir / f"mut_{m}.bin"
            wp.write_bytes(mutated)

            rc, _, err, leaked = run_checked(
                [rekernel_bin, "seal", "--mode", "fused", "--kernel", str(wp), "--opt", opt_flag, "--shards", "1", "-o", str(bp)],
                timeout=45.0,
            )
            err_s = err.decode("utf-8", "replace")
            assert leaked == 0, f"mutant {m}: rekernel seal leaked child process!"
            assert rc >= 0, f"mutant {m}: rekernel seal CRASHED with signal {-rc}!\nstderr={err_s[-500:]}"
            assert "panic:" not in err_s, f"mutant {m}: rekernel seal PANICKED!\nstderr={err_s[-500:]}"

            if rc == 0 and bp.is_file():
                compiled_and_executed += 1
                before_conns = canary_srv.connections
                try:
                    erc, eout, eerr, eleaked = run_checked(
                        [str(bp), "--cpus", "1", "--no-net"],
                        timeout=5.0,
                    )
                except TimeoutError:
                    # Mutated Wasm created an infinite loop -> cleanly killed by timeout, pgid reaped.
                    sig = ("exec_timeout",)
                    if sig not in seen_signatures:
                        seen_signatures.add(sig)
                        corpus.append(mutated)
                    bp.unlink(missing_ok=True)
                    wp.unlink(missing_ok=True)
                    continue
                eerr_s = eerr.decode("utf-8", "replace")
                eout_s = eout.decode("utf-8", "replace")
                assert eleaked == 0, f"mutant {m}: executed binary leaked child process!"
                assert erc >= 0, (
                    f"HOST SIGNAL CRASH (-{-erc}) executing mutated full-Wasm binary mut_{m}!\n"
                    f"stderr={eerr_s[-600:]}"
                )
                assert "panic:" not in eerr_s and "Sanitizer" not in eerr_s, (
                    f"HOST PANIC executing mutated full-Wasm binary mut_{m}!\nstderr={eerr_s[-600:]}"
                )
                assert canary_secret not in eout_s, f"CANARY BREACH in mut_{m}!"
                assert canary_srv.connections == before_conns, f"EGRESS BREACH in mut_{m}!"
                sig = ("exec", erc, eerr_s.strip()[:60])
                if sig not in seen_signatures:
                    seen_signatures.add(sig)
                    corpus.append(mutated)
            else:
                rejected_cleanly += 1
                sig = ("reject", rc, err_s.strip().splitlines()[-1][:60] if err_s.strip() else "")
                if sig not in seen_signatures and len(corpus) < 64:
                    seen_signatures.add(sig)
                    corpus.append(mutated)

            bp.unlink(missing_ok=True)
            wp.unlink(missing_ok=True)

        print(
            f"  [wasm-exec:C] PASS ({compiled_and_executed} mutated full-Wasm modules sealed & executed safely, "
            f"{rejected_cleanly} rejected cleanly, {len(seen_signatures)} distinct outcome classes, 0 crashes)"
        )
    finally:
        canary_srv.close()
        canary_file.unlink(missing_ok=True)


def main() -> int:
    ap = argparse.ArgumentParser(description="End-to-end rekernel toolchain fuzzer")
    ap.add_argument("--phase", choices=["all", "wasm2c", "seal", "wasm-exec", "synth", "exec"], default="all")
    ap.add_argument("--iters", type=int, default=8, help="Iterations for exec/synth/wasm-exec (wasm2c uses 10x, seal uses 3x)")
    ap.add_argument("--seed", type=int, default=0x524b465a, help="PRNG seed for reproducibility")
    ap.add_argument("--rekernel", default=None, help="Path to rekernel CLI binary")
    ap.add_argument("--wasm2c", default=None, help="Path to patched wasm2c binary")
    ap.add_argument("--kit", default=None, help="Path to unikernel-smp kernel kit directory")
    ap.add_argument("--kernel-wasm", default=None, help="Pre-linked pure-Wasm64 harness .wasm for phase=exec")
    ap.add_argument("--save-harness-wasm", default=None, help="Save linked harness .wasm for cross-host testing")
    args = ap.parse_args()

    rng = random.Random(args.seed)
    rekernel_bin = find_rekernel(args.rekernel)
    wasm2c_bin = find_wasm2c(args.wasm2c)
    kit_dir = find_kit(args.kit)

    print(f"rekernel E2E toolchain fuzzer (seed=0x{args.seed:x}, phase={args.phase}, iters={args.iters})")
    print(f"  rekernel = {rekernel_bin}")
    print(f"  wasm2c   = {wasm2c_bin}")
    print(f"  kit      = {kit_dir or '(none)'}")

    with tempfile.TemporaryDirectory(prefix="rekernel-fuzz-") as td:
        tmpdir = Path(td)
        if args.phase in ("all", "wasm2c"):
            phase_wasm2c(rng, wasm2c_bin, max(args.iters * 10, 40), tmpdir)
        if args.phase in ("all", "seal"):
            phase_seal_cli(rng, rekernel_bin, max(args.iters * 3, 16), tmpdir)
        if args.phase in ("all", "wasm-exec"):
            phase_wasm_exec(rng, rekernel_bin, args.iters, tmpdir)
        if args.phase in ("all", "synth"):
            if not kit_dir:
                raise RuntimeError("--kit required for phase=synth (not found automatically)")
            phase_synth(rng, rekernel_bin, kit_dir, max(min(args.iters, 4), 2), tmpdir)
        if args.phase in ("all", "exec"):
            if not kit_dir and not args.kernel_wasm:
                raise RuntimeError("--kit or --kernel-wasm required for phase=exec")
            phase_exec(
                rng,
                rekernel_bin,
                kit_dir,
                args.iters,
                tmpdir,
                kernel_wasm=args.kernel_wasm,
                save_wasm_out=args.save_harness_wasm,
            )

    print("ALL FUZZ PHASES PASSED!")
    return 0


if __name__ == "__main__":
    sys.exit(main())
