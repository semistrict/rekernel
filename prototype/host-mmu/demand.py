#!/usr/bin/env python3
"""How fast does a real compile touch new memory? Builds wabt's own compile commands, one per CPU.

Usage: demand.py [JOBS]. Prints totals, and the spread between files.
"""
import concurrent.futures as cf, json, os, resource, statistics, subprocess, sys, tempfile, time

wabt = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "wabt")
build = tempfile.mkdtemp()
subprocess.run(["cmake", "-S", wabt, "-B", build, "-DBUILD_TESTS=OFF", "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_CXX_COMPILER=/usr/bin/clang++", "-DCMAKE_C_COMPILER=/usr/bin/clang",
                "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON"], check=True, stdout=subprocess.DEVNULL)
# Without wasm.h, which is in a submodule nobody here needs.
cmds = [c for c in json.load(open(f"{build}/compile_commands.json")) if "wasm-c-api" not in c["file"]]


def one(cmd):
    pid = os.posix_spawn("/bin/sh", ["sh", "-c", f"cd '{cmd['directory']}' && exec {cmd['command']}"],
                         {**os.environ, "CCACHE_DISABLE": "1"})
    _, status, u = os.wait4(pid, 0)
    assert status == 0, cmd["file"]
    return u.ru_utime + u.ru_stime, u.ru_stime, u.ru_minflt


t = time.time()
with cf.ThreadPoolExecutor(int(sys.argv[1]) if len(sys.argv) > 1 else os.cpu_count()) as ex:
    rows = list(ex.map(one, cmds))
wall, page = time.time() - t, os.sysconf("SC_PAGE_SIZE")
cpu, sys_s, faults = (sum(r[i] for r in rows) for i in range(3))
rates = sorted(r[2] * page / 2**20 / r[0] for r in rows)
print(f"{len(rows)} files, {wall:.1f} s wall, {cpu:.1f} s CPU ({sys_s / cpu * 100:.0f}% in the kernel), {faults} faults")
print(f"new memory: {faults * page / 2**20 / cpu:.0f} MiB per CPU second overall, "
      f"{faults * page / 2**20 / wall:.0f} MiB/s for the build; per file median {statistics.median(rates):.0f}, max {rates[-1]:.0f}")
