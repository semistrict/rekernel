#!/usr/bin/env python3
"""Phase A measurements. Usage: run.py PART [--cpus N] [--reps N]

Each PART finishes in about a minute. Builds with $CC (clang) into $OUT (/tmp).
Prints a table of medians and, last, one JSON line for `hotbed bench record`.
"""
import argparse, json, os, platform, re, statistics, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.environ.get("OUT", "/tmp")
LINUX = platform.system() == "Linux"
PAGE = os.sysconf("SC_PAGE_SIZE")
KIB = PAGE // 1024
# Leave room under vm.max_map_count, which one process shares between all windows.
MAX_MAPS = 60000


def build(name, *extra):
    out = f"{OUT}/rk-{name}"
    subprocess.run([os.environ.get("CC", "clang"), "-O2", "-Wall", "-Wextra", "-pthread", *extra,
                    "-o", out, f"{HERE}/{name}.c"], check=True, env={**os.environ, "CCACHE_DISABLE": "1"})
    return out


def warm_vm():
    """In a fresh VM the first touch of memory also makes the host allocate it: get that over with."""
    if LINUX:
        gib = max(1, os.sysconf("SC_PHYS_PAGES") * PAGE // (1 << 30) * 2 // 3)
        subprocess.run([f"{OUT}/rk-faults", "hosthuge", "4", "proc", "1", "contig", str(gib * 256)],
                       check=True, stdout=subprocess.DEVNULL)


def cpu_ticks():
    """(stolen, busy) ticks so far: stolen ones went to other VMs, and a thread they hit may hold the lock."""
    if not LINUX:
        return 0, 0
    v = [int(x) for x in open("/proc/stat").readline().split()[1:]]
    return v[7], sum(v) - v[3] - v[4]


def fault(rows, reps, kind, workers, mode, block_kib, order):
    batch = max(1, block_kib // KIB)
    mib = 64
    if order == "scatter":  # one mapping per block
        mib = min(mib, MAX_MAPS * batch * KIB // 1024 // (workers if mode == "thread" else 1))
        if kind == "cow":
            mib = min(mib, 32)
    args = [f"{OUT}/rk-faults", kind, str(workers), mode, str(batch), order, str(mib)]
    if LINUX and kind not in ("hostzero", "hosthuge", "hostcow"):
        args.append("populate")
    per, rate = [], []
    for _ in range(reps):
        r = subprocess.run(args, capture_output=True, text=True)
        if r.returncode:
            sys.exit(f"{' '.join(args)}: {r.stderr}{r.stdout}")
        m = re.search(r"([\d.]+) us/page\s+([\d.]+) us/fault\s+(\d+) pages", r.stdout)
        per.append(float(m[1]))
        rate.append(float(m[3]))
    us, total = statistics.median(per), statistics.median(rate)
    host = kind.startswith("host")
    name = f"{kind}/{workers}{'t' if mode == 'thread' else 'p'}" + ("" if host else f"/{batch * KIB}K/{order}")
    rows.append({"name": name, "us_per_page": us, "us_per_mib": us * 1024 / KIB, "mib_per_s": total * KIB / 1024 * 1e3,
                 "spread": (max(per) - min(per)) / us})
    print(f"{name:28s} {us:8.2f} us/page {us * 1024 / KIB:8.0f} us/MiB {rows[-1]['mib_per_s']:9.0f} MiB/s all  "
          f"spread {rows[-1]['spread'] * 100:4.0f}%", flush=True)


def part_single(rows, a):
    for k in ("hostzero", "hosthuge", "hostcow"):
        fault(rows, a.reps, k, 1, "thread", KIB, "contig")
    for kind in ("premap", "map", "zero", "cow"):
        for order in ("contig", "scatter"):
            for block in sorted({KIB, 64, 256, 2048}):
                fault(rows, a.reps, kind, 1, "thread", block, order)


def part_many(rows, a):
    for w in a.workers or (1, 4, a.cpus):
        for k in ("hostzero", "hostcow"):
            fault(rows, a.reps, k, w, "proc", KIB, "contig")
        for kind in ("zero", "cow"):
            for block in sorted({KIB, 64, 256, 2048}):
                for mode in ("thread", "proc"):
                    fault(rows, a.reps, kind, w, mode, block, "scatter")


def part_jobs(rows, a):
    """A `ninja -jN`: what sharing one address space costs jobs that also compute."""
    for w in a.workers or (a.cpus,):
        # MiB of new memory per CPU second: a C++ compile (125), and a small, fast one (500).
        for rate in (125, 500):
            host = None
            for block in ("host", str(KIB), "64", "256", "ramp"):
                mode = "host" if block == "host" else "window"
                cmd = [f"{OUT}/rk-jobs", mode, str(w), str(max(2, rate // 100)), "64", str(1e6 / rate), "64" if block == "host" else block]
                ms = []
                for _ in range(a.reps):
                    r = subprocess.run(cmd, capture_output=True, text=True)
                    if "Cannot allocate memory" in r.stderr:
                        break
                    if r.returncode:
                        sys.exit(f"{' '.join(cmd)}: {r.stderr}")
                    ms.append(float(re.search(r"([\d.]+) ms", r.stdout)[1]))
                if not ms:
                    rows.append({"name": f"jobs/{w}/{rate}MiBps/{block}", "ms": None, "note": "over the host's mapping limit"})
                    print(f"{rows[-1]['name']:32s} {rows[-1]['note']}", flush=True)
                    continue
                med = statistics.median(ms)
                host = host or med
                rows.append({"name": f"jobs/{w}/{rate}MiBps/{block}", "ms": med, "vs_host": med / host, "spread": (max(ms) - min(ms)) / med})
                print(f"{rows[-1]['name']:32s} {med:9.0f} ms  {(med / host - 1) * 100:+6.1f}% vs host  spread {rows[-1]['spread'] * 100:3.0f}%", flush=True)


def part_forks(rows, a):
    """fork(), exit, and what one busy window costs the threads of the others."""
    for mib in (8, 128):
        for block in sorted({KIB, 64, 2048}):
            for others in (0, a.cpus - 1):
                r = subprocess.run([f"{OUT}/rk-forks", str(mib), str(block), str(others)], check=True, capture_output=True, text=True)
                print(r.stdout, end="", flush=True)
                rows.append({"line": r.stdout.strip()})


def part_scale(rows, a):
    """The job model at 64 KiB and ramp, by number of workers: where does the sharing start to cost?"""
    for w in a.workers or (1, 2, 4, 8):
        host = None
        for block in ("host", "64", "ramp"):
            cmd = [f"{OUT}/rk-jobs", "host" if block == "host" else "window", str(w), "2", "64", "8000", "64" if block == "host" else block]
            ms = [float(re.search(r"([\d.]+) ms", subprocess.run(cmd, check=True, capture_output=True, text=True).stdout)[1]) for _ in range(a.reps)]
            med = statistics.median(ms)
            host = host or med
            rows.append({"name": f"scale/{w}/{block}", "ms": med, "vs_host": med / host})
            print(f"{rows[-1]['name']:20s} {med:8.0f} ms {(med / host - 1) * 100:+6.1f}%  spread {(max(ms) - min(ms)) / med * 100:3.0f}%", flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("part", choices=[n[5:] for n in globals() if n.startswith("part_")])
    p.add_argument("--cpus", type=int, default=os.cpu_count())
    p.add_argument("--reps", type=int, default=5)
    p.add_argument("--workers", type=int, nargs="*", help="worker counts of part many")
    a = p.parse_args()
    build("faults")
    build("jobs")
    build("forks")
    print(f"host {platform.platform()} page {KIB}K cpus {os.cpu_count()} load {os.getloadavg()}", flush=True)
    warm_vm()
    rows = []
    stolen, busy = cpu_ticks()
    globals()[f"part_{a.part}"](rows, a)
    stolen, busy = (b - a for a, b in zip((stolen, busy), cpu_ticks()))
    steal = stolen / busy if busy else 0
    print(f"load after {os.getloadavg()}, stolen by other VMs {steal * 100:.1f}% of busy time")
    print("JSON " + json.dumps({"part": a.part, "page_kib": KIB, "cpus": os.cpu_count(), "steal": steal, "rows": rows}))
