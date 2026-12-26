#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# A guest kernel kit from a source tree that stays, for work on the kernel: the first build takes as long as
# `nix build .#kernelKit`, later ones compile only what changed. Linux only.
#
#   scripts/kernel-kit-dev.sh SOURCE_DIR KIT_DIR
#
# PAGE_KIB=16 builds the kernel for hosts with pages of 16 KiB, which the kit has beside the other one.
# SOURCE_DIR is made on the first run: Linux with the patches of unkernel/kernel/patches/linux. Edit it, run this
# again, and turn the changes into a patch when they work. For a new series, remove it. A kit of Nix
# (`nix build .#kernelKit`, or $BASE_KIT) gives the sysroot and the linker.
set -euo pipefail
[ $# -eq 2 ] || { sed -n '5,15s/^# \{0,1\}//p' "$0" >&2; exit 2; }
suffix=""
[ "${PAGE_KIB:-4}" = 4 ] || suffix="-${PAGE_KIB}k"
repo="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$2"
source="$(realpath -m "$1")" kit="$(realpath "$2")" build="$(realpath -m "$1").build$suffix"
export NIX_REMOTE="${NIX_REMOTE-}"
nix_path() { # PACKAGE, with unkernel as it is in this checkout
	nix build --no-link --print-out-paths --no-write-lock-file --override-input unkernel "path:$repo/unkernel" "$repo#$1"
}
base="$(realpath "${BASE_KIT:-$(nix_path kernelKit)}")"

if [ ! -d "$source" ]; then
	version="$(sed -n 's|.*/linux-\(.*\)\.tar\.xz";|\1|p' "$repo/nix/mkKernelKit.nix")"
	mkdir -p "$source.new"
	curl -fsSL "https://cdn.kernel.org/pub/linux/kernel/v${version%%.*}.x/linux-$version.tar.xz" | tar -xJ --strip-components=1 -C "$source.new"
	python3 "$repo/scripts/apply-kernel-patches.py" "$source.new" --unkernel-patches "$repo/unkernel/kernel/patches/linux"
	git -C "$source.new" init -q
	git -C "$source.new" add -A
	git -C "$source.new" -c user.name=series -c user.email=series@localhost commit -qm "Linux $version with the series"
	mv "$source.new" "$source"
fi

kernel="$kit/kernel$suffix"
mkdir -p "$build/llvm/bin" "$kernel"
if [ ! -e "$build/llvm/.done" ]; then
	# The compiler of the kit, by the names and wrappers Kbuild expects.
	llvm="$(nix_path kernelKit.llvm)"
	ln -sf "$llvm"/bin/* "$build/llvm/bin/"
	cp -rL "$repo/unkernel/kernel/tools/fake-llvm" "$build/llvm/fake"
	chmod -R u+wx "$build/llvm/fake"
	touch "$build/llvm/.done"
fi
flags=(ARCH=wasm "LLVM=$build/llvm/fake/" "REAL_LLVM=$build/llvm/bin/" CROSS_COMPILE=wasm64-unknown-unknown- HOSTCC=gcc)
configs=("$source/arch/wasm/configs/kw_unikernel_smp_defconfig")
[ -z "$suffix" ] || configs+=("$source/arch/wasm/configs/kw_pages$(tr - _ <<<"$suffix").config")
if ! cat "${configs[@]}" | cmp -s - "$build/.defconfig"; then
	cat "${configs[@]}" >"$build/.config"
	make -s -C "$source" "O=$build" "${flags[@]}" olddefconfig
	cat "${configs[@]}" >"$build/.defconfig"
fi
make -s -C "$source" "O=$build" "${flags[@]}" -j"$(nproc)" vmlinux

cp "$build/vmlinux.o" "$build/init/version-timestamp.o" "$build/arch/wasm/kernel/vmlinux.lds" "$kernel/"
cp "$build/.vmlinux.export.o" "$kernel/vmlinux.export.o"
cp "$build/.config" "$kernel/vmlinux.config"
rm -f "$kernel/libuk_dynsys.a"
"$build/llvm/bin/llvm-ar" rcs "$kernel/libuk_dynsys.a" "$build/arch/wasm/kernel/uk_dyn_syscall.o" "$build/arch/wasm/kernel/syscall_table.o"
cp -f "$base/kernel/link-kit.json" "$kernel/"
for entry in sysroot uctors.o uapi-headers bin; do
	[ ! -e "$base/$entry" ] || ln -sfn "$(realpath "$base/$entry")" "$kit/$entry"
done
echo "$kit: $(cd "$source" && git status --short | wc -l) files differ from the series"
