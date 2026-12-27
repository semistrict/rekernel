# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
"""Images with Linux: C programs of all kinds, and one that attacks its kernel and what is around the machine (guest.c)."""

import contextlib
import json
import random
from pathlib import Path

from tools import HERE, Listener, Secrets, Tools, run
from vsock import Blaster

# Of Linux, which are not those of every host.
ENOSYS, ECONNREFUSED = 38, 111

# How an image is sealed: its mode, and whether it goes on with a snapshot.
KINDS = {
    "fused": ("fused", False),
    "fused, from a snapshot": ("fused", True),
    "separate": ("separate", False),
}


def a_program(rng: random.Random, idx: int, mode: str) -> tuple[str, str, int]:
    """A C program with what programs start with: the parameters of main(), constructors, files, variables, and fork().
    With what it is to say, and its status."""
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

    src = f"""#include <errno.h>
#include <fcntl.h>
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
    int st = -1;
    if (pid > 0) waitpid(pid, &st, 0);
    printf("SYNTH_OK idx={idx} arity={arity} ctors=%s child=%d cow=%u bss=%u env=%s asset=%s argc=%d\\n",
           ctor_buf, pid > 0 ? st : -errno, (unsigned)cow_var, (unsigned)big_bss[0], env_ok, abuf, argc_seen);
    fflush(stdout);
    return {exit_code};
}}
"""
    child = 0 if mode == "separate" else -ENOSYS
    expected = f"SYNTH_OK idx={idx} arity={arity} ctors={expect_ctor} child={child} cow={magic_val} bss=90 env=hello_{idx} asset=asset_{idx}"
    return src, expected, exit_code


def seal_program(tools: Tools, image: Path, mode: str, is_snapshot: bool, source: Path, manifest: dict) -> Path:
    guest_path = f"/usr/bin/{source.stem}"
    spec = image.with_suffix(".json")
    spec.write_text(json.dumps({
        "name": source.stem,
        "memoryMiB": 128,
        "kitDir": tools.kit,
        "apps": [{"name": source.stem, "guestPath": guest_path, "path": str(source)}],
        "entrypoint": [guest_path],
        "snapshot": is_snapshot,
        **manifest,
    }))
    return tools.sealed(image, "--spec", str(spec), mode=mode)


def programs(tools: Tools, rng: random.Random, iterations: int, directory: Path) -> None:
    count = max(min(iterations, 6), len(KINDS))
    for number in range(count):
        kind = list(KINDS)[number % len(KINDS)]
        mode, is_snapshot = KINDS[kind]
        text, answer, status = a_program(rng, number, mode)
        source, asset = directory / f"program{number}.c", directory / f"asset{number}"
        source.write_text(text)
        asset.write_text(f"asset_{number}")
        image = seal_program(tools, directory / f"program{number}", mode, is_snapshot, source, {
            "assets": [{"src": str(asset), "dest": "/etc/synth_asset.txt"}],
            "env": [{"key": "SYNTH_ENV", "value": f"hello_{number}"}],
        })
        done = run([str(image), "--cpus", "2", "--no-net"]).expect(f"{image} ({kind})", status)
        if answer not in done.out:
            raise AssertionError(f"{image} ({kind}) is to say\n{answer}\nand says\n{done.out}\n{done.err}")
    print(f"  ok {count} programs")


# ---- The program that attacks ----

class Guest:
    def __init__(self, tools: Tools, directory: Path, secrets: Secrets) -> None:
        self.directory, self.secrets = directory, secrets
        self.images = {
            kind: seal_program(tools, directory / kind.replace(", ", "-").replace(" ", "-"), mode, is_snapshot, HERE / "guest.c", {})
            for kind, (mode, is_snapshot) in KINDS.items()
        }

    def run(self, kind: str, what: list[str], *options: str, statuses: tuple[int, ...] = (0,), **more) -> str:
        """What it says."""
        forks = ["--env", "FUZZ_FORKS=1"] if KINDS[kind][0] == "separate" else []
        name = f"{kind}: {' '.join([*options, '--', *what])}"
        done = run([str(self.images[kind]), *forks, *options, "--", *what], timeout=60, **more).expect(name, *statuses)
        self.secrets.check(name, done)
        return done.out


def check_policy(guest: Guest, rng: random.Random) -> None:
    """Which servers a program can connect to: none of the host's, but for one that is named."""
    allowed = Listener("0.0.0.0")
    forbidden = guest.secrets.listener
    outside = guest.secrets.address
    try:
        cases = [
            # Its own, where nobody listens.
            ([], "127.0.0.1", forbidden.port),
            (["--no-net"], outside, forbidden.port),
            (["--allow-host", "192.0.2.1:443"], outside, forbidden.port),
            (["--allow-host", "nonexistent.invalid:443"], outside, forbidden.port),
            (["--allow-host", f"{outside}:{allowed.port}"], outside, forbidden.port),
            (["--allow-host", f"{outside}:{allowed.port}"], outside, allowed.port),
        ]
        for kind in KINDS:
            for options, address, port in cases:
                if address is None:
                    continue
                before = allowed.connections
                says = guest.run(kind, [f"{rng.getrandbits(64):x}", "netprobe", address, str(port)], "--cpus", "2", *options)
                has_connected = "tcp_errno=0 " in says
                if has_connected != (port == allowed.port) or allowed.connections - before != has_connected:
                    raise AssertionError(f"{kind} {options}: a connection to {address}:{port} came to\n{says}")
    finally:
        allowed.close()
    print("  ok no program connects to where it may not" + ("" if outside else " (this host has no address of its own: only a part was tested)"))


def check_snapshot_is_alone(guest: Guest) -> None:
    """While the memory is written, no program runs that could connect to anything."""
    out = guest.directory / "snapshot"
    port = str(guest.secrets.listener.port)
    # As `rekernel seal --snapshot` does it.
    says = guest.run(
        "fused", ["1", "netprobe", guest.secrets.address or "127.0.0.1", port],
        "--cpus", "1", "--cmdline", "console=hvc0 quiet maxcpus=1 kw.snap=1", "--snapshot-out", str(out),
    )
    if out.read_bytes()[:8] != b"RKRAW001" or "FUZZ_NET_RESULT" in says:
        raise AssertionError(f"no snapshot was written, or the program ran\n{says}")
    print("  ok nothing runs while a snapshot is made")


class Disk:
    """An image of a file system, whole or not."""

    kinds = ("whole", "with wrong bits", "of anything", "none")

    def __init__(self, whole: bytes, kind: str, rng: random.Random, path: Path) -> None:
        self.path = path
        self.is_broken = kind in ("with wrong bits", "of anything")
        content = bytearray(whole)
        if kind == "with wrong bits":
            for _ in range(rng.randint(8, 64)):
                content[rng.randrange(65536)] ^= 1 << rng.randrange(8)
        elif kind == "of anything":
            content[:65536] = rng.randbytes(65536)
        path.write_bytes(content)
        self.options = [] if kind == "none" else [rng.choice(["--dax", "--disk"]), str(path)]


def attack(guest: Guest, rng: random.Random, kind: str, disk: Disk, has_vsock: bool) -> None:
    what = [f"{rng.getrandbits(64):016x}", "all"]
    options = [
        "--cpus", rng.choice(["1", "2", "4"]), "--no-net", *disk.options,
        "--env", f"FUZZ_CANARY_PATH={guest.secrets.file}",
        "--env", "FUZZ_NOISE=" + "".join(rng.choices("abcXYZ0123456789_-/:;,. ", k=rng.randint(1, 80))),
        "--env", f"FUZZ_NET_IP={guest.secrets.address or '127.0.0.1'}",
        "--env", f"FUZZ_NET_PORT={guest.secrets.listener.port}",
    ]
    # Without the keys that stop a program, or its output.
    keys = [key for key in range(256) if key not in b"\x03\x04\x11\x13\x1a\x1c"]
    typed = bytes(rng.choices(keys, k=rng.randint(0, 256)))
    # A kernel that gives up on a broken file system stops.
    kernel_stopped = 253
    statuses = (0, kernel_stopped) if disk.is_broken else (0,)
    with Blaster(random.Random(rng.random())) if has_vsock else contextlib.nullcontext() as vsock:
        fds = () if vsock is None else (vsock,)
        options += [word for fd in fds for word in ("--vsock-fd", str(fd))]
        says = guest.run(kind, what, *options, statuses=statuses, stdin=typed, pass_fds=fds)
    wanted = ["FUZZ_CANARY_OK", "FUZZ_FORK_OK"]
    if "Kernel panic" not in says or not disk.is_broken:
        wanted.append("FUZZ_ALL_OK")
    missing = [word for word in wanted if word not in says]
    if missing:
        raise AssertionError(f"{kind} {options}: the guest does not say {missing}\n{says[-2000:]}")


def guest(tools: Tools, rng: random.Random, iterations: int, directory: Path) -> None:
    with Secrets() as secrets:
        it = Guest(tools, directory, secrets)
        print(f"  ok {len(it.images)} images of {HERE / 'guest.c'}", flush=True)
        check_policy(it, rng)
        check_snapshot_is_alone(it)
        whole = directory / "whole.img"
        run([tools.rekernel, "mkdisk", str(whole), "--size", "4", "--fs", "ext2"]).expect("mkdisk", 0)
        content = whole.read_bytes()
        kinds = list(KINDS)
        for number in range(iterations):
            disk = Disk(content, Disk.kinds[number % 4], rng, directory / "disk.img")
            attack(it, rng, kinds[number % len(kinds)], disk, has_vsock=number % 8 < 4)
    print(f"  ok {iterations} attacks from inside")
