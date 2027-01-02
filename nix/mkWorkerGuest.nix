# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Declarative Nix builder for a slim Cloudflare Worker SQLite Durable Object
# pure-Wasm64 Linux 7.4 guest (`--mode separate`, full `fork()`, real `bash`, `git`, `coreutils`).
#
# Cloudflare Workers forbids runtime `WebAssembly.compile()` and enforces a 64 MiB uncompressed
# Worker upload cap. This builder therefore outputs:
#   - `$out/kernel.wasm`       — `--target web --mode separate` Linux 7.4 kernel with worker_init.c
#   - `$out/progs/<name>.wasm` — deduplicated static `.wasm` modules for every executable on the disk
#   - `$out/manifest.ts`       — static ES module imports + `STATIC_PROGRAMS` registry (trusted memSize)
#   - `$out/tools.img`         — tiny ext4 disk containing ~45-byte `rekernel.program` stub files
#   - `$out/tools.kwsparse.gz` — gzipped KWSPARS1 sparse form of `tools.img`
#   - `$out/data.kwsparse.gz`  — blank ext4 disk for what the guest keeps, in the same form
#   - `$out/sizes.json`        — uncompressed & gzipped byte budget breakdown
{
  pkgs,
  distroPackages,
  mkKernelKit,
  mkUnikernel,
}:
let
  lib = pkgs.lib;
in
{
  name ? "rekernel-worker-guest",
  # With swap, which other guests have no use for, compressed in memory before it goes to a disk.
  kitDir ? mkKernelKit {
    name = "rekernel-worker-kernel-kit";
    pageSizes = [ 4 ];
    extraConfig = {
      CONFIG_SWAP = "y";
      CONFIG_ZSMALLOC = "y";
      CONFIG_ZSWAP = "y";
      CONFIG_ZSWAP_DEFAULT_ON = "y";
      CONFIG_ZSWAP_COMPRESSOR_DEFAULT_LZ4 = "y";
    };
  },
  init ? ../guest/worker_init.c,
  cmdline ? "console=hvc0 quiet",
  memoryMiB ? 48,
  opt ? "O3",
  # Chosen to stay under Cloudflare's 64 MiB uncompressed bundle cap, as is which of them are small rather than fast.
  programs ? (p: [
    p.gnuBash
    p.coreutils
    p.gnugrep
    p.gnused
    p.git
    p.gzip
    p.guestTools
    p.curlMbedtls.bin
    (p.smaller p.diffutils)
    (p.smaller p.gnupatch)
    (p.smaller p.jq)
    (p.smaller p.findutils)
    (p.smaller p.gnutar)
  ]),
  # Programs of these packages that are left out: kwjs, node and kwwasi need a host that compiles WebAssembly at
  # run time, and git-remote-http is as large as git itself. The host has a command of its own for the latter.
  excludeBins ? [ "kwjs" "node" "kwwasi" "git-remote-http" "git-remote-https" ],
  # What else is taken from the packages, for programs that look for files next to themselves.
  supportDirs ? [ "libexec" "share/git-core" ],
  # Custom sections that programs run without. Each byte counts toward Cloudflare's limit.
  stripSections ? [ "name" "producers" "target_features" "metadata.code.branch_hint" ],
  sizeMiB ? 16,
  # Of the blank disk for what the guest keeps, `data.kwsparse.gz`. Only what is written to it takes space.
  dataGiB ? 32,
  mountPoint ? "/run/w64",
  extraFiles ? {
    "/etc/ssl/certs/ca-certificates.crt" = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
  },
}:
let
  resolvedPrograms =
    if builtins.isFunction programs then programs distroPackages else programs;

  kernel = mkUnikernel {
    name = "${name}-kernel";
    target = "web";
    mode = "separate";
    inherit kitDir init cmdline memoryMiB opt;
  };
in
pkgs.runCommand name
  {
    nativeBuildInputs = [
      pkgs.e2fsprogs
      pkgs.python3
      pkgs.gzip
    ];
    passthru = {
      inherit kernel;
    };
  }
  ''
    mkdir -p "$out/progs" "$TMPDIR/stage/bin" "$TMPDIR/stage/etc/ssl/certs" "$TMPDIR/stage/share"

    cp "${kernel}/bin/${name}-kernel.wasm" "$out/kernel.wasm"

    python3 - \
      "$out" \
      "$TMPDIR/stage" \
      "${mountPoint}" \
      ${lib.escapeShellArg (builtins.toJSON excludeBins)} \
      ${lib.escapeShellArg (builtins.toJSON (map (p: "${p}") resolvedPrograms))} \
      ${lib.escapeShellArg (builtins.toJSON supportDirs)} \
      ${lib.escapeShellArg (builtins.toJSON stripSections)} \
      <<'PYEOF'
import gzip, hashlib, json, os, re, shutil, stat, struct, sys

out_dir, stage_dir, mount_point, exclude_json, pkgs_json, support_json, strip_json = sys.argv[1:8]
exclude = set(json.loads(exclude_json))
pkg_dirs = json.loads(pkgs_json)
support_dirs = json.loads(support_json)
strip_sections = set(json.loads(strip_json))

WASM_MAGIC = b"\x00asm\x01\x00\x00\x00"

def read_uleb(buf, pos):
    val = 0
    shift = 0
    while True:
        b = buf[pos]
        pos += 1
        val |= (b & 0x7f) << shift
        if (b & 0x80) == 0:
            return val, pos
        shift += 7

def write_uleb(v):
    out = bytearray()
    while True:
        b = v & 0x7f
        v >>= 7
        if v:
            b |= 0x80
        out.append(b)
        if not v:
            return bytes(out)

def sections(data):
    """Each section of a module: its start, its end, and for a custom one its name and where its contents start."""
    pos = len(WASM_MAGIC)
    while pos < len(data):
        start = pos
        sec_id = data[pos]
        sec_len, pos = read_uleb(data, pos + 1)
        end = pos + sec_len
        if sec_id == 0:
            name_len, pos = read_uleb(data, pos)
            yield start, end, data[pos:pos + name_len].decode("utf-8", errors="replace"), pos + name_len
        else:
            yield start, end, None, pos
        pos = end

def parse_dylink_mem_size(data):
    if not data.startswith(WASM_MAGIC):
        return None
    for _start, end, name, p in sections(data):
        if name == "dylink.0" and p < end and data[p] == 1:
            _info_len, p = read_uleb(data, p + 1)
            mem_size, _ = read_uleb(data, p)
            return mem_size
    return None

def strip(data):
    return WASM_MAGIC + b"".join(data[start:end] for start, end, name, _ in sections(data) if name not in strip_sections)

def write_program_stub(name, mem_size):
    info = write_uleb(mem_size) + b"\x00\x00\x00"
    dylink = b"\x08dylink.0\x01" + write_uleb(len(info)) + info
    prog_sec_name = b"rekernel.program"
    prog = write_uleb(len(prog_sec_name)) + prog_sec_name + name.encode("utf-8")
    return (
        WASM_MAGIC
        + b"\x00" + write_uleb(len(dylink)) + dylink
        + b"\x00" + write_uleb(len(prog)) + prog
    )

# Collect real binaries and symlinks, deduplicating identical wasm binaries by sha256.
progs_by_sha = {}   # sha256 -> { safe, stub_name, mem_size, raw_bytes, gz_bytes }
used_safe_names = set()
real_to_bin = {}    # realpath -> staged bin name
staged_bins = {}    # bin name -> ("stub", stub_bytes) | ("symlink", target) | ("file", bytes)

def make_safe_name(name):
    base = re.sub(r"[^A-Za-z0-9_]", "_", name)
    if not base or base[0].isdigit():
        base = f"p_{base}"
    candidate = base
    suffix = 2
    while candidate in used_safe_names:
        candidate = f"{base}_{suffix}"
        suffix += 1
    used_safe_names.add(candidate)
    return candidate

def register_wasm_program(name, data, mem_size):
    data = strip(data)
    sha = hashlib.sha256(data).hexdigest()
    if sha not in progs_by_sha:
        safe = make_safe_name(name)
        stub_name = f"{mount_point}/bin/{name}"
        out_wasm = os.path.join(out_dir, "progs", f"{safe}.wasm")
        with open(out_wasm, "wb") as f:
            f.write(data)
        progs_by_sha[sha] = {
            "name": name,
            "safe": safe,
            "stub_name": stub_name,
            "mem_size": mem_size,
            "raw_bytes": len(data),
            "gz_bytes": len(gzip.compress(data, compresslevel=6)),
        }
    return progs_by_sha[sha]

for pkg in pkg_dirs:
    bin_dir = os.path.join(pkg, "bin")
    if not os.path.isdir(bin_dir):
        continue
    entries = sorted(os.listdir(bin_dir))
    # Process regular files first so multicall symlinks resolve to canonical names
    regulars = [e for e in entries if not os.path.islink(os.path.join(bin_dir, e))]
    symlinks = [e for e in entries if os.path.islink(os.path.join(bin_dir, e))]

    for name in regulars:
        if name in exclude:
            continue
        src = os.path.join(bin_dir, name)
        if not os.path.isfile(src):
            continue
        real = os.path.realpath(src)
        if real in real_to_bin:
            staged_bins[name] = ("symlink", real_to_bin[real])
            continue
        data = open(src, "rb").read()
        mem_size = parse_dylink_mem_size(data)
        if mem_size is not None:
            meta = register_wasm_program(name, data, mem_size)
            staged_bins[name] = ("stub", write_program_stub(meta["stub_name"], meta["mem_size"]))
            real_to_bin[real] = name
        else:
            staged_bins[name] = ("file", data)
            real_to_bin[real] = name

    for name in symlinks:
        if name in exclude or name in staged_bins:
            continue
        src = os.path.join(bin_dir, name)
        real = os.path.realpath(src)
        if real in real_to_bin:
            staged_bins[name] = ("symlink", real_to_bin[real])
        elif os.path.isfile(real):
            # Target wasn't in regulars list (e.g. lives in libexec)
            target_base = os.path.basename(real)
            if target_base in exclude:
                continue
            data = open(real, "rb").read()
            mem_size = parse_dylink_mem_size(data)
            if mem_size is not None:
                meta = register_wasm_program(name, data, mem_size)
                staged_bins[name] = ("stub", write_program_stub(meta["stub_name"], meta["mem_size"]))
                real_to_bin[real] = name
            else:
                staged_bins[name] = ("file", data)
                real_to_bin[real] = name

# Materialize staged bin/
for name, (kind, payload) in sorted(staged_bins.items()):
    dst = os.path.join(stage_dir, "bin", name)
    if kind == "symlink":
        os.symlink(payload, dst)
    else:
        with open(dst, "wb") as f:
            f.write(payload)
        os.chmod(dst, 0o755)

# Files that programs look for next to themselves. Links between them are kept.
for pkg in pkg_dirs:
    for support in support_dirs:
        for dir_path, dir_names, file_names in os.walk(os.path.join(pkg, support)):
            dst_dir = os.path.join(stage_dir, os.path.relpath(dir_path, pkg))
            os.makedirs(dst_dir, exist_ok=True)
            for name in file_names:
                if name in exclude:
                    continue
                src, dst = os.path.join(dir_path, name), os.path.join(dst_dir, name)
                if os.path.islink(src):
                    os.symlink(os.readlink(src), dst)
                    continue
                with open(src, "rb") as f:
                    data = f.read()
                mem_size = parse_dylink_mem_size(data)
                if mem_size is not None:
                    meta = register_wasm_program(name, data, mem_size)
                    data = write_program_stub(meta["stub_name"], meta["mem_size"])
                with open(dst, "wb") as f:
                    f.write(data)
                os.chmod(dst, 0o755 if os.access(src, os.X_OK) else 0o644)

# Generate static ES module manifest.ts
kernel_bytes = open(os.path.join(out_dir, "kernel.wasm"), "rb").read()
kernel_gz = len(gzip.compress(kernel_bytes, compresslevel=6))

progs = sorted(progs_by_sha.values(), key=lambda x: x["name"])
lines = [
    "// Auto-generated by rekernel mkWorkerGuest — static Wasm64 imports for Cloudflare Workers.",
    'import kernelMod from "./kernel.wasm";',
]
for p in progs:
    lines.append(f'import prog_{p["safe"]} from "./progs/{p["safe"]}.wasm";')
lines.append("")
lines.append("export const KERNEL_MODULE: WebAssembly.Module = kernelMod;")
lines.append("export const STATIC_PROGRAMS: Record<string, { readonly module: WebAssembly.Module; readonly memSize: number }> = {")
for p in progs:
    lines.append(f'  {json.dumps(p["stub_name"])}: {{ module: prog_{p["safe"]}, memSize: {p["mem_size"]} }},')
lines.append("};")
with open(os.path.join(out_dir, "manifest.ts"), "w") as f:
    f.write("\n".join(lines) + "\n")

total_raw = len(kernel_bytes) + sum(p["raw_bytes"] for p in progs)
total_gz = kernel_gz + sum(p["gz_bytes"] for p in progs)
summary = {
    "kernel": {"raw_bytes": len(kernel_bytes), "gz_bytes": kernel_gz},
    "programs": progs,
    "total_raw_bytes": total_raw,
    "total_raw_mib": round(total_raw / (1024 * 1024), 2),
    "total_gz_bytes": total_gz,
    "total_gz_mib": round(total_gz / (1024 * 1024), 2),
}
with open(os.path.join(out_dir, "sizes.json"), "w") as f:
    json.dump(summary, f, indent=2)
print(f"[mkWorkerGuest] {len(progs)} static wasm64 programs + kernel: {summary['total_raw_mib']} MiB raw, {summary['total_gz_mib']} MiB gz")
PYEOF

    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (guestPath: hostPath: ''
      rel="${lib.removePrefix "/" guestPath}"
      mkdir -p "$TMPDIR/stage/$(dirname "$rel")"
      cp -L "${hostPath}" "$TMPDIR/stage/$rel"
    '') extraFiles)}

    IMG="$out/tools.img"
    truncate -s ${toString sizeMiB}M "$IMG"
    mke2fs -q -F -t ext4 -b 4096 -m 0 -L rkworktools \
      -O '^has_journal,^metadata_csum,^orphan_file' \
      -E root_owner=0:0 \
      -d "$TMPDIR/stage" \
      "$IMG"

    # The blank disk of a new machine. It has no room set aside for more group descriptors, which would be most of it,
    # and its groups are marked as unused instead of having bitmaps. Its journal is small, for ext4 keeps a transaction
    # in memory until it fills a quarter of the journal: by default 64 MiB, more than the guest has.
    DATA="$TMPDIR/data.img"
    truncate -s ${toString dataGiB}G "$DATA"
    mke2fs -q -F -t ext4 -b 4096 -m 0 -L rkdata \
      -O '^metadata_csum,uninit_bg,^resize_inode,^orphan_file' \
      -E root_owner=0:0,nodiscard,lazy_itable_init=1 \
      -J size=4 "$DATA"

    python3 - "$IMG" "$out/tools.kwsparse" "$DATA" "$out/data.kwsparse" <<'PYEOF'
import os, struct, sys
BLK = 4096

def blocks(fd, size):
    """Each block that is not zero, without reading the holes of a large image."""
    at = 0
    while at < size:
        try:
            at = os.lseek(fd, at, os.SEEK_DATA) // BLK * BLK
        except OSError:
            return
        end = os.lseek(fd, at, os.SEEK_HOLE)
        while at < end:
            block = os.pread(fd, BLK, at).ljust(BLK, b"\x00")
            if any(block):
                yield at // BLK, block
            at += BLK

for img_path, out_path in zip(sys.argv[1::2], sys.argv[2::2]):
    fd = os.open(img_path, os.O_RDONLY)
    size = -(-os.fstat(fd).st_size // BLK) * BLK
    found = list(blocks(fd, size))
    with open(out_path, "wb") as out:
        out.write(b"KWSPARS1")
        out.write(struct.pack("<QII", size, BLK, len(found)))
        for index, _ in found:
            out.write(struct.pack("<Q", index))
        for _, block in found:
            out.write(block)
PYEOF
    gzip -n -9 "$out/tools.kwsparse" "$out/data.kwsparse"
  ''
