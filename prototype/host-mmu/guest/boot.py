#!/usr/bin/env python3
"""Boot a guest of build.sh with the arguments of today's images, for main's scripts/bench-selfhost.sh:

  boot.py OUT/guest [--cpus N] [--cmdline ARGS] [--disk FILE[:ro]] -- PROGRAM_ARGS...

The program is bash. The first disk is a file of the initramfs, which bash finds as $DISK and in place of /dev/wda.
MEM=4096 are the guest's MiB. GUEST_ENV has a line NAME=VALUE for each variable of the program.
"""
import os
import pathlib
import shlex
import subprocess
import sys
import tempfile


def cpio(files):
    """An initramfs, which the kernel unpacks over the one before it."""
    out = bytearray()
    for ino, (name, mode, data) in enumerate([*files, ("TRAILER!!!", 0, b"")], 1):
        fields = [ino, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(name) + 1, 0]
        out += b"070701" + b"".join(b"%08X" % f for f in fields) + name.encode() + b"\0"
        out += bytes(-len(out) % 4) + data
        out += bytes(-len(out) % 4)
    return out


def main():
    guest, *args = sys.argv[1:]
    cut = args.index("--") if "--" in args else len(args)
    program = args[cut + 1:]
    options = dict(zip(args[:cut:2], args[1:cut:2]))
    mem = int(os.environ.get("MEM", "4096"))
    files = [("run", 0o040755, b"")]
    if "--disk" in options:
        files.append(("run/disk", 0o100644, pathlib.Path(options["--disk"].removesuffix(":ro")).read_bytes()))
    env = "".join(f"export {shlex.quote(line)}\n" for line in os.environ.get("GUEST_ENV", "").splitlines() if line)
    command = " ".join(shlex.quote(a.replace("/dev/wda", "/run/disk")) for a in program)
    files.append(("run/start", 0o100755, f"{env}export DISK=/run/disk\nexec bash {command}\n".encode()))
    base = pathlib.Path(guest).with_name("initrd").read_bytes()
    with tempfile.NamedTemporaryFile(dir="/dev/shm") as initrd:
        initrd.write(base + bytes(-len(base) % 4) + cpio(files))
        initrd.flush()
        kernel = (f"mem={mem}M {options.get('--cmdline', 'console=hvc0 quiet')} kw.smp=boot"
                  f" {os.environ.get('ARGS', 'transparent_hugepage=never thp_anon=16K-1M:always')} rdinit=/init run=bash /run/start")
        return subprocess.call([guest, "--cpus", options.get("--cpus", "4"), "--mem", str(mem), "--initrd", initrd.name, kernel],
                               stdin=subprocess.DEVNULL)


if __name__ == "__main__":
    sys.exit(main())
