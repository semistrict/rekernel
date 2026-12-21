# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Declarative Nix builder for pure-Wasm64 browser tools disks (Option 1):
#   - Thin Wasm64 OS core (busybox, git, python3, kwbox, kwwasi, kwjs, optional wasm64 apps)
#   - Standard wasm32-wasip1 CLI compilers/tools invoked via `kwwasi` (e.g. tsgo.wasm)
#   - JS tools strictly invoked via `kwjs` (`#!/usr/bin/env node`)
#
# Produces a reproducible sparse ext4 disk image (`$out/tools.img`) and
# gzipped kwsparse image (`$out/tools.kwsparse.gz`) ready for OPFS caching.
{
  pkgs,
  rekernel,
}:
let
  lib = pkgs.lib;
in
{
  name ? "rekernel-browser-tools",
  # Size of the ext4 tools disk image in MiB.
  sizeMiB ? 256,
  # Volume label for the ext4 filesystem.
  label ? "rktools",
  # List of wasm64-unknown-linux-musl packages whose `bin/`, `lib/`, `libexec/`, `share/`
  # are copied into `/usr/` on the disk.
  wasm64Packages ? [ ],
  # Attrset of standalone wasm32-wasip1 binaries: { tsgo = "${tsgoWasi}/bin/tsgo.wasm"; }
  # Installed to `/usr/share/<name>/<name>.wasm` with a `#!/usr/bin/kwwasi` wrapper in `/usr/bin/<name>`.
  wasiPrograms ? { },
  # Attrset of JS CLI entrypoints strictly executed via `kwjs` (`#!/usr/bin/env node`):
  # { pnpm = "${pnpmSrc}/pnpm.cjs"; }
  # Installed to `/usr/share/<name>/<name>.cjs` (or copied directory) with a `/usr/bin/<name>` wrapper.
  jsTools ? { },
  # BusyBox applet names to symlink to `/usr/bin/busybox` (empty list disables auto-symlinks).
  busyboxApplets ? [
    "sh" "ash" "hush" "cat" "chmod" "chown" "cp" "cut" "date" "dd" "df"
    "dirname" "du" "echo" "env" "expr" "false" "find" "grep" "egrep" "fgrep"
    "gzip" "gunzip" "head" "id" "kill" "ln" "ls" "md5sum" "mkdir" "mktemp"
    "mv" "printf" "ps" "pwd" "readlink" "realpath" "rm" "rmdir" "sed" "seq"
    "sha256sum" "sleep" "sort" "stat" "tail" "tar" "tee" "test" "[" "[["
    "touch" "tr" "true" "uname" "uniq" "unzip" "wc" "which" "whoami" "xargs"
    "yes" "mount" "umount"
  ],
  # Extra files/directories copied into the disk root: { "/etc/ssl/certs/ca-certificates.crt" = ...; }
  extraFiles ? { },
  # Optional shell snippet run on `$STAGE` before packing ext4.
  extraCommands ? "",
}:
let
  wasiEntries = lib.mapAttrsToList (cmd: wasmPath: ''
    mkdir -p "$STAGE/usr/share/${cmd}" "$STAGE/usr/bin"
    cp -L "${wasmPath}" "$STAGE/usr/share/${cmd}/${cmd}.wasm"
    chmod 0644 "$STAGE/usr/share/${cmd}/${cmd}.wasm"
    cat > "$STAGE/usr/bin/${cmd}" <<'WASI_WRAP_EOF'
#!/usr/bin/kwwasi /usr/share/${cmd}/${cmd}.wasm
WASI_WRAP_EOF
    chmod 0755 "$STAGE/usr/bin/${cmd}"
  '') wasiPrograms;

  jsEntries = lib.mapAttrsToList (cmd: entryPath: ''
    mkdir -p "$STAGE/usr/share/${cmd}" "$STAGE/usr/bin"
    if [ -d "${entryPath}" ]; then
      cp -rL "${entryPath}/." "$STAGE/usr/share/${cmd}/"
      entry_file="$STAGE/usr/share/${cmd}/index.cjs"
      if [ -f "$STAGE/usr/share/${cmd}/${cmd}.cjs" ]; then
        entry_file="/usr/share/${cmd}/${cmd}.cjs"
      elif [ -f "$STAGE/usr/share/${cmd}/${cmd}.mjs" ]; then
        entry_file="/usr/share/${cmd}/${cmd}.mjs"
      else
        entry_file="/usr/share/${cmd}/index.js"
      fi
    else
      ext="cjs"
      case "${entryPath}" in
        *.mjs) ext="mjs" ;;
        *.js)  ext="js" ;;
        *.ts)  ext="ts" ;;
      esac
      cp -L "${entryPath}" "$STAGE/usr/share/${cmd}/${cmd}.$ext"
      chmod 0644 "$STAGE/usr/share/${cmd}/${cmd}.$ext"
      entry_file="/usr/share/${cmd}/${cmd}.$ext"
    fi
    case "$entry_file" in
      *.mjs|*.ts)
        cat > "$STAGE/usr/bin/${cmd}" <<JS_WRAP_EOF
#!/usr/bin/env node
import "$entry_file";
JS_WRAP_EOF
        ;;
      *)
        cat > "$STAGE/usr/bin/${cmd}" <<JS_WRAP_EOF
#!/usr/bin/env node
require("$entry_file");
JS_WRAP_EOF
        ;;
    esac
    chmod 0755 "$STAGE/usr/bin/${cmd}"
  '') jsTools;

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
    rekernel
  ];

  buildPhase = ''
    runHook preBuild
    STAGE="$TMPDIR/stage"
    mkdir -p "$STAGE/usr/bin" "$STAGE/usr/lib" "$STAGE/usr/libexec" "$STAGE/usr/share" "$STAGE/bin" "$STAGE/etc"

    # 1. Stage pure-wasm64 OS core & GNU distro packages (preserving intra-package
    #    relative symlinks like coreutils single-binary applets without duplicating binaries!).
    for pkg in ${lib.concatMapStringsSep " " (p: lib.escapeShellArg "${p}") wasm64Packages}; do
      if [ -d "$pkg/bin" ]; then
        for entry in "$pkg/bin/"*; do
          [ -e "$entry" ] || [ -L "$entry" ] || continue
          base="$(basename "$entry")"
          if [ -L "$entry" ]; then
            target="$(readlink "$entry")"
            case "$target" in
              /*) cp -L "$entry" "$STAGE/usr/bin/$base" ;;
              *)  ln -sf "$target" "$STAGE/usr/bin/$base" ;;
            esac
          else
            cp -f "$entry" "$STAGE/usr/bin/$base"
          fi
        done
      fi
      for sub in lib libexec share; do
        if [ -d "$pkg/$sub" ]; then
          cp -rL "$pkg/$sub/." "$STAGE/usr/$sub/"
        fi
      done
    done

    # Wire /usr/bin/node -> kwjs so all JS tools execute strictly on kwjs
    if [ -f "$STAGE/usr/bin/kwjs" ] && [ ! -e "$STAGE/usr/bin/node" ]; then
      ln -sf kwjs "$STAGE/usr/bin/node"
    fi

    # Symlink BusyBox applets ONLY as fallback where no real GNU/POSIX binary was installed
    if [ -f "$STAGE/usr/bin/busybox" ]; then
      for app in ${lib.concatMapStringsSep " " lib.escapeShellArg busyboxApplets}; do
        if [ ! -e "$STAGE/usr/bin/$app" ] && [ ! -L "$STAGE/usr/bin/$app" ]; then
          ln -sf busybox "$STAGE/usr/bin/$app"
        fi
      done
    fi
    if [ -e "$STAGE/usr/bin/bash" ] || [ -L "$STAGE/usr/bin/bash" ]; then
      ln -sf /usr/bin/bash "$STAGE/bin/bash"
    fi
    if [ -e "$STAGE/usr/bin/sh" ] || [ -L "$STAGE/usr/bin/sh" ]; then
      ln -sf /usr/bin/sh "$STAGE/bin/sh"
    elif [ -f "$STAGE/usr/bin/busybox" ]; then
      ln -sf /usr/bin/busybox "$STAGE/bin/sh"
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
    mke2fs -t ext4 -d "$STAGE" -L ${lib.escapeShellArg label} -O ^has_journal,^metadata_csum -b 4096 -F "$IMG"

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
