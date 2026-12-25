# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Declarative Nix builder for pure-Wasm64 browser tools disks (Option 1):
#   - Thin Wasm64 OS core (GNU userland, git, python3, kwbox, kwwasi, kwjs, optional wasm64 apps)
#   - Standard wasm32-wasip1 CLI compilers/tools invoked via `kwwasi` (e.g. tsgo.wasm)
#   - JS tools strictly invoked via `kwjs` (`#!/usr/bin/env node`)
#
# The disk has `bin/`, `lib/`, `libexec/`, `share/` and `etc/` at its root, as unkernel's
# `guest/src/rk_browser_init.c` expects where it mounts it (`mountPoint`).
#
# Produces a reproducible sparse ext4 disk image (`$out/tools.img`) and
# gzipped kwsparse image (`$out/tools.kwsparse.gz`) ready for OPFS caching.
{
  pkgs,
  rekernel,
}:
let
  lib = pkgs.lib;
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
in
{
  name ? "rekernel-browser-tools",
  # Size of the ext4 tools disk image in MiB.
  sizeMiB ? 256,
  # Volume label for the ext4 filesystem.
  label ? "rktools",
  # Where the guest mounts the disk.
  mountPoint ? "/opt/w64",
  # List of wasm64-unknown-linux-musl packages whose `bin/`, `include/`, `lib/`, `libexec/`, `share/`
  # are copied to the disk.
  wasm64Packages ? [ ],
  # Optional list of multi-output dev library packages (e.g. zlib, openssl, ncurses, readline,
  # sqlite, curl) whose `dev`, `lib`/`out`, and `static` outputs' `include/`, `lib/`, `share/`
  # are staged on the disk for self-hosted builds inside the guest.
  devPackages ? [ ],
  # Optional wasm64 sysroot kit directory (from `mkSysroot { pic = true; }`) staged at
  # `$STAGE/sysroot` and `$STAGE/uapi-headers` preserving relative symlinks.
  sysrootDir ? null,
  # Optional wasm64 libc++ directory (from `mkLibcxx { ... }`) staged at `$STAGE/include/c++/v1`
  # and `$STAGE/lib/libc++*.a`.
  libcxxDir ? null,
  # Attrset of standalone wasm32-wasip1 binaries: { tsgo = "${tsgoWasi}/bin/tsgo.wasm"; }
  # Installed to `share/<name>/<name>.wasm` with a `kwwasi` wrapper in `bin/<name>`.
  wasiPrograms ? { },
  # Attrset of JS CLI entrypoints strictly executed via `kwjs` (`#!/usr/bin/env node`):
  # { pnpm = "${pnpmSrc}/pnpm.cjs"; }
  # Installed to `share/<name>/<name>.cjs` (or copied directory) with a `bin/<name>` wrapper.
  jsTools ? { },
  # Extra files/directories copied into the disk root: { "/etc/ssl/certs/ca-certificates.crt" = ...; }
  extraFiles ? { },
  # List of guest paths inside the ext4 image (e.g. [ "/bin/sudo" ]) to stamp as
  # setuid-root (uid 0, gid 0, mode 04755) via debugfs after mke2fs.
  setuidPaths ? [ ],
  # Optional shell snippet run on `$STAGE` before packing ext4.
  extraCommands ? "",
}:
let
  wasiEntries = lib.mapAttrsToList (cmd: wasmPath: ''
    mkdir -p "$STAGE/share/${cmd}" "$STAGE/bin"
    cp -L "${wasmPath}" "$STAGE/share/${cmd}/${cmd}.wasm"
    chmod 0644 "$STAGE/share/${cmd}/${cmd}.wasm"
    cat > "$STAGE/bin/${cmd}" <<'WASI_WRAP_EOF'
#!${mountPoint}/bin/kwwasi ${mountPoint}/share/${cmd}/${cmd}.wasm
WASI_WRAP_EOF
    chmod 0755 "$STAGE/bin/${cmd}"
  '') wasiPrograms;

  jsEntries = lib.mapAttrsToList (cmd: entryPath: ''
    mkdir -p "$STAGE/share/${cmd}" "$STAGE/bin"
    if [ -d "${entryPath}" ]; then
      cp -rL "${entryPath}/." "$STAGE/share/${cmd}/"
      entry_file="$STAGE/share/${cmd}/index.cjs"
      if [ -f "$STAGE/share/${cmd}/${cmd}.cjs" ]; then
        entry_file="${mountPoint}/share/${cmd}/${cmd}.cjs"
      elif [ -f "$STAGE/share/${cmd}/${cmd}.mjs" ]; then
        entry_file="${mountPoint}/share/${cmd}/${cmd}.mjs"
      else
        entry_file="${mountPoint}/share/${cmd}/index.js"
      fi
    else
      ext="cjs"
      case "${entryPath}" in
        *.mjs) ext="mjs" ;;
        *.js)  ext="js" ;;
        *.ts)  ext="ts" ;;
      esac
      cp -L "${entryPath}" "$STAGE/share/${cmd}/${cmd}.$ext"
      chmod 0644 "$STAGE/share/${cmd}/${cmd}.$ext"
      entry_file="${mountPoint}/share/${cmd}/${cmd}.$ext"
    fi
    case "$entry_file" in
      *.mjs|*.ts)
        cat > "$STAGE/bin/${cmd}" <<JS_WRAP_EOF
#!/usr/bin/env node
import "$entry_file";
JS_WRAP_EOF
        ;;
      *)
        cat > "$STAGE/bin/${cmd}" <<JS_WRAP_EOF
#!/usr/bin/env node
require("$entry_file");
JS_WRAP_EOF
        ;;
    esac
    chmod 0755 "$STAGE/bin/${cmd}"
  '') jsTools;

  devPackageDirs = lib.unique (lib.concatMap (p:
    [ (lib.getDev p) (lib.getLib p) ]
    ++ lib.optional (p ? static) p.static
  ) devPackages);

  extraFileEntries = lib.mapAttrsToList (dest: src: ''
    dst="$STAGE/${lib.removePrefix "/" dest}"
    mkdir -p "$(dirname "$dst")"
    cp -rL "${src}" "$dst"
  '') extraFiles;
in
pkgs.stdenv.mkDerivation {
  pname = name;
  version = "1.0.0";
  dontUnpack = true;
  dontPatchELF = true;
  dontStrip = true;

  nativeBuildInputs = [
    pkgs.e2fsprogs
    pkgs.gzip
    pkgs.python3
    llvmPkgs.llvm
    rekernel
  ];

  buildPhase = ''
    runHook preBuild
    STAGE="$TMPDIR/stage"
    mkdir -p "$STAGE/bin" "$STAGE/include" "$STAGE/lib" "$STAGE/libexec" "$STAGE/share" "$STAGE/etc"

    # 1. Stage pure-wasm64 OS core & GNU distro packages, preserving intra-package
    #    relative symlinks AND deduplicating symlinkJoin absolute symlinks to the same
    #    real target binary (e.g. coreutils single-binary applets) into relative symlinks.
    python3 - "$STAGE" ${lib.escapeShellArg mountPoint} \
      --pkgs ${lib.concatMapStringsSep " " (p: lib.escapeShellArg "${p}") wasm64Packages} \
      --dev ${lib.concatMapStringsSep " " (p: lib.escapeShellArg "${p}") devPackageDirs} \
      ${lib.optionalString (sysrootDir != null) "--sysroot ${lib.escapeShellArg "${sysrootDir}"}"} \
      ${lib.optionalString (libcxxDir != null) "--libcxx ${lib.escapeShellArg "${libcxxDir}"}"} \
      <<'STAGE_PY'
import os, re, shutil, subprocess, sys

stage, mount_point = sys.argv[1:3]
pkgs_dirs = []
dev_dirs = []
sysroot_dir = None
libcxx_dir = None
mode = None
i = 3
while i < len(sys.argv):
    arg = sys.argv[i]
    if arg == "--pkgs":
        mode = "pkgs"
    elif arg == "--dev":
        mode = "dev"
    elif arg == "--sysroot":
        i += 1
        sysroot_dir = sys.argv[i]
        mode = None
    elif arg == "--libcxx":
        i += 1
        libcxx_dir = sys.argv[i]
        mode = None
    elif mode == "pkgs":
        pkgs_dirs.append(arg)
    elif mode == "dev":
        dev_dirs.append(arg)
    i += 1

bin_dir = os.path.join(stage, "bin")

# Map realpath(src) -> staged filename in bin so multi-call binaries (coreutils)
# are copied once even when passed through pkgs.symlinkJoin.
real_to_name = {}

# First pass: stage real files (and symlink targets whose basename matches their realpath)
# so canonical names like "coreutils" claim the real binary first.
# Later packages in `wasm64Packages` intentionally override earlier ones on name collision
# (e.g. wasm64 LLVM/rekernel toolchain overriding GNU ELF binutils).
entries = []
for idx, pkg in enumerate(pkgs_dirs):
    bdir = os.path.join(pkg, "bin")
    if os.path.isdir(bdir):
        for name in sorted(os.listdir(bdir)):
            entries.append((idx, os.path.join(bdir, name), name))

def sort_key(item):
    idx, src, name = item
    rp = os.path.realpath(src)
    return (idx, 0 if os.path.basename(rp) == name else 1, name)

for _, src, name in sorted(entries, key=sort_key):
    dst = os.path.join(bin_dir, name)
    if os.path.lexists(dst):
        os.unlink(dst)
    if os.path.islink(src):
        raw = os.readlink(src)
        if not os.path.isabs(raw):
            os.symlink(raw, dst)
            continue
        rp = os.path.realpath(src)
        if rp in real_to_name:
            os.symlink(real_to_name[rp], dst)
            continue
        shutil.copy2(rp, dst)
        real_to_name[rp] = name
    elif os.path.isfile(src):
        rp = os.path.realpath(src)
        if rp in real_to_name:
            os.symlink(real_to_name[rp], dst)
            continue
        shutil.copy2(rp, dst)
        real_to_name[rp] = name

def copy_tree(src, dst):
    """Copy what `src` has, preserving relative symlinks (including directory symlinks)."""
    os.makedirs(dst, exist_ok=True)
    for name in sorted(os.listdir(src)):
        s, d = os.path.join(src, name), os.path.join(dst, name)
        if os.path.islink(s) and not os.path.isabs(os.readlink(s)):
            if os.path.lexists(d):
                if os.path.isdir(d) and not os.path.islink(d):
                    shutil.rmtree(d)
                else:
                    os.unlink(d)
            os.symlink(os.readlink(s), d)
            continue
        if os.path.isdir(s):
            if os.path.islink(d):
                os.unlink(d)
            copy_tree(s, d)
            continue
        if os.path.lexists(d):
            if os.path.isdir(d) and not os.path.islink(d):
                shutil.rmtree(d)
            else:
                os.unlink(d)
        if os.path.exists(s):
            shutil.copy2(s, d)

for pkg in pkgs_dirs:
    for sub in ("include", "lib", "libexec", "share"):
        sdir = os.path.join(pkg, sub)
        if os.path.isdir(sdir):
            copy_tree(sdir, os.path.join(stage, sub))

for pkg in dev_dirs:
    for sub in ("include", "lib", "share"):
        sdir = os.path.join(pkg, sub)
        if os.path.isdir(sdir):
            copy_tree(sdir, os.path.join(stage, sub))

if sysroot_dir:
    for sub in ("sysroot", "uapi-headers"):
        sdir = os.path.join(sysroot_dir, sub)
        if os.path.isdir(sdir):
            copy_tree(sdir, os.path.join(stage, sub))

if libcxx_dir:
    for sub in ("include", "lib"):
        sdir = os.path.join(libcxx_dir, sub)
        if os.path.isdir(sdir):
            copy_tree(sdir, os.path.join(stage, sub))

def has_wasm_linking_section(data):
    """Return True if a Wasm module contains a relocatable `linking` custom section."""
    pos = 8
    n = len(data)
    while pos < n:
        sec_id = data[pos]
        pos += 1
        sec_len = 0
        shift = 0
        while pos < n:
            b = data[pos]
            pos += 1
            sec_len |= (b & 0x7f) << shift
            if not (b & 0x80):
                break
            shift += 7
        sec_end = pos + sec_len
        if sec_end > n:
            break
        if sec_id == 0:
            name_len = 0
            shift = 0
            p = pos
            while p < sec_end:
                b = data[p]
                p += 1
                name_len |= (b & 0x7f) << shift
                if not (b & 0x80):
                    break
                shift += 7
            if p + name_len <= sec_end and data[p:p + name_len] == b"linking":
                return True
        pos = sec_end
    return False

# Strip function names from linked wasm executables (never relocatable .o or .a archives!),
# drop stale libtool .la files, and rewrite /nix/store paths in text scripts and .pc files.
STORE_PATH = re.compile(rb"/nix/store/[0-9a-z]{32}-[0-9A-Za-z+._?=-]+")
SKIP_EXTS = (".a", ".o", ".rlib", ".lo", ".bc")
for folder, _, names in os.walk(stage):
    for path in (os.path.join(folder, name) for name in names):
        if os.path.islink(path):
            continue
        if path.endswith(".la"):
            os.unlink(path)
            continue
        if path.endswith(SKIP_EXTS):
            continue
        os.chmod(path, os.stat(path).st_mode | 0o200)
        with open(path, "rb") as f:
            data = f.read()
        if data.startswith((b"!<arch>\n", b"!<thin>\n")):
            continue
        if data.startswith(b"\0asm"):
            if not has_wasm_linking_section(data):
                subprocess.run(["llvm-strip", "--strip-all", path], check=True)
            continue
        if b"\0" in data or not STORE_PATH.search(data):
            continue
        with open(path, "wb") as f:
            f.write(STORE_PATH.sub(mount_point.encode(), data))
STAGE_PY

    # Wire bin/node -> kwjs so all JS tools execute strictly on kwjs
    if [ -f "$STAGE/bin/kwjs" ] && [ ! -e "$STAGE/bin/node" ]; then
      ln -sf kwjs "$STAGE/bin/node"
    fi

    # 2. Stage standalone wasm32-wasip1 programs (invoked via kwwasi)
    ${lib.concatStringsSep "\n" wasiEntries}

    # 3. Stage JS CLI tools (invoked strictly via kwjs / node)
    ${lib.concatStringsSep "\n" jsEntries}

    # 4. Stage extra files (CA bundle, configs, etc.)
    ${lib.concatStringsSep "\n" extraFileEntries}

    ${extraCommands}

    mkdir -p "$out"
    IMG="$out/tools.img"
    truncate -s ${toString sizeMiB}M "$IMG"
    mke2fs -t ext4 -d "$STAGE" -E root_owner=0:0 -L ${lib.escapeShellArg label} -O ^has_journal,^metadata_csum -b 4096 -F "$IMG"

    # Normalize ownership of all staged entries to root:root (0:0) so the build host's
    # unprivileged UID (e.g. nixbld or uid 1000) never leaks into the guest ext4 image,
    # and stamp any requested setuid-root binaries (04755, uid 0, gid 0).
    python3 - "$STAGE" "$IMG" ${lib.concatMapStringsSep " " lib.escapeShellArg setuidPaths} <<'CHOWN_PY'
import os, re, subprocess, sys

stage, img = sys.argv[1:3]
setuid_paths = ["/" + p.lstrip("/") for p in sys.argv[3:] if p]

def qpath(p):
    return '"' + p.replace("\\", "\\\\").replace('"', '\\"') + '"'

cmds = []
staged_setuid = set()
for root, dirs, files in os.walk(stage, followlinks=False):
    for name in sorted(dirs) + sorted(files):
        full = os.path.join(root, name)
        rel = "/" + os.path.relpath(full, stage)
        q = qpath(rel)
        cmds.append(f"set_inode_field {q} uid 0")
        cmds.append(f"set_inode_field {q} gid 0")
        if not os.path.islink(full) and os.path.isfile(full):
            mode = os.stat(full).st_mode & 0o7777
            if mode & 0o6000:
                cmds.append(f"set_inode_field {q} mode 010{mode:04o}")
                staged_setuid.add(rel)

for sp in setuid_paths:
    full = os.path.join(stage, sp.lstrip("/"))
    if not os.path.isfile(full) or os.path.islink(full):
        raise SystemExit(f"mkBrowserToolsDisk: setuidPath {sp!r} must be a regular file in stage")
    q = qpath(sp)
    cmds.append(f"set_inode_field {q} uid 0")
    cmds.append(f"set_inode_field {q} gid 0")
    cmds.append(f"set_inode_field {q} mode 0104755")

if cmds:
    subprocess.run(
        ["debugfs", "-w", img],
        input="\n".join(cmds) + "\n",
        text=True,
        check=True,
        stdout=subprocess.DEVNULL,
    )

# Verify every requested setuidPath actually landed with root:root and mode 04755.
for sp in setuid_paths:
    out = subprocess.check_output(["debugfs", "-R", f"stat {qpath(sp)}", img], text=True)
    if not re.search(r"Mode:\s+04755\b", out) or not re.search(r"User:\s+0\b", out) or not re.search(r"Group:\s+0\b", out):
        raise SystemExit(f"mkBrowserToolsDisk: setuid verification failed for {sp}:\n{out}")
CHOWN_PY

    # Encode as KWSPARS1 + gzip for fast browser OPFS download & caching
    python3 - "$IMG" "$out/tools.kwsparse" <<'PYEOF'
import struct, sys

img_path, out_path = sys.argv[1], sys.argv[2]
BLK = 4096
ZERO = b"\x00" * BLK

with open(img_path, "rb") as f:
    f.seek(0, 2)
    total_size = f.tell()
    f.seek(0)
    indices = []
    blocks = []
    idx = 0
    while True:
        buf = f.read(BLK)
        if not buf:
            break
        if len(buf) < BLK:
            buf = buf + b"\x00" * (BLK - len(buf))
        if buf != ZERO:
            indices.append(idx)
            blocks.append(buf)
        idx += 1

with open(out_path, "wb") as out:
    # KWSPARS1 layout: "KWSPARS1"(8) + size(u64) + blockSize(u32) + count(u32) + indices(N*u64) + blocks(N*BLK)
    out.write(b"KWSPARS1")
    out.write(struct.pack("<QII", total_size, BLK, len(indices)))
    for b in indices:
        out.write(struct.pack("<Q", b))
    for data in blocks:
        out.write(data)
PYEOF
    gzip -9 -c "$out/tools.kwsparse" > "$out/tools.kwsparse.gz"
    rm -f "$out/tools.kwsparse"
    runHook postBuild
  '';

  installPhase = "true";
}
