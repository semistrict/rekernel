#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 rekernel contributors
#
# Build a reusable native-SMP kernel + musl bitcode kit for `--mode fast`.
#
# Usage:
#   scripts/build-native-smp-kit.sh [--arch arm64|x86_64] [--out DIR] [--linux-src DIR]
#
# Outputs under <out> (default: build/native-smp-kit/<arch>):
#   kit.json              - Kit metadata (arch, triple, flags, paths)
#   kernel.bc             - Internalized Linux 7.3 SMP LLVM bitcode (wchar_size=4)
#   vmlinux.o             - Pre-compiled native ELF object of kernel.bc (optional fast link)
#   uk_builtins.o         - Freestanding compiler-rt + memory intrinsics object
#   uk_layout.ld          - 16 KiB-aligned __UKTEXT/__UKKDATA/__UKUDATA linker script
#   sysroot/include/      - musl 1.2.5 headers (matching arch/wasm generic Linux ABI)
#   sysroot/lib/libc.a    - musl 1.2.5 LLVM bitcode static archive (for cross-kernel LTO)

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
UNKERNEL="$REPO/unkernel"
RT_KERNEL="$REPO/runtime/native-smp-kernel"

ARCH="$(uname -m)"
case "$ARCH" in
	aarch64|arm64) ARCH="arm64" ;;
	x86_64|amd64)  ARCH="x86_64" ;;
esac
OUT_DIR=""
LINUX_SRC=""
MUSL_TAR=""
JOBS="${JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 8)}"

while [ $# -gt 0 ]; do
	case "$1" in
		--arch) ARCH="$2"; shift 2 ;;
		--out) OUT_DIR="$2"; shift 2 ;;
		--linux-src) LINUX_SRC="$2"; shift 2 ;;
		--musl-tar) MUSL_TAR="$2"; shift 2 ;;
		-j|--jobs) JOBS="$2"; shift 2 ;;
		-h|--help)
			sed -n '1,18p' "$0"
			exit 0
			;;
		*) echo "unknown option: $1" >&2; exit 2 ;;
	esac
done

case "$ARCH" in
	arm64)
		TRIPLE="aarch64-linux-gnu"
		ARCH_CFLAGS="-march=armv8.2-a -mno-outline-atomics -ffixed-x18 -ffixed-x28"
		MUSL_ARCH="ukarm64"
		;;
	x86_64)
		TRIPLE="x86_64-linux-gnu"
		ARCH_CFLAGS="-mno-red-zone"
		MUSL_ARCH="ukx86_64"
		;;
	*)
		echo "unsupported --arch: $ARCH (expected arm64 or x86_64)" >&2
		exit 2
		;;
esac

OUT_DIR="${OUT_DIR:-$REPO/build/native-smp-kit/$ARCH}"
WORK_DIR="${WORK_DIR:-$OUT_DIR/.work}"
mkdir -p "$OUT_DIR" "$WORK_DIR"

# Detect LLVM 22+ toolchain
find_llvm_tool() {
	local base="$1"
	for cand in \
		"/usr/lib/llvm-22/bin/$base" \
		"/opt/homebrew/opt/llvm@22/bin/$base" \
		"/opt/homebrew/opt/llvm/bin/$base" \
		"${base}-22" \
		"$base"; do
		if command -v "$cand" >/dev/null 2>&1; then
			command -v "$cand"
			return 0
		elif [ -x "$cand" ]; then
			echo "$cand"
			return 0
		fi
	done
	echo "error: required LLVM tool not found: $base" >&2
	exit 1
}

CLANG="$(find_llvm_tool clang)"
LLVM_LINK="$(find_llvm_tool llvm-link)"
LLVM_OPT="$(find_llvm_tool opt)"
LLVM_DIS="$(find_llvm_tool llvm-dis)"
LLVM_AS="$(find_llvm_tool llvm-as)"
LLVM_AR="$(find_llvm_tool llvm-ar)"
LLVM_RANLIB="$(find_llvm_tool llvm-ranlib)"
LLVM_OBJCOPY="$(find_llvm_tool llvm-objcopy)"

LLVM_DIR="$(dirname "$CLANG")"
LLVM_SUFFIX=""
case "$(basename "$CLANG")" in
	clang-*) LLVM_SUFFIX="-${CLANG##*-}" ;;
esac

echo "[rekernel-kit] arch=$ARCH triple=$TRIPLE clang=$CLANG jobs=$JOBS"

# 1. Prepare Linux 7.3 tree with unkernel arch/wasm patches
if [ -z "$LINUX_SRC" ]; then
	if [ -d "$UNKERNEL/vendor/src/linux-wasm-kernel/.git" ]; then
		LINUX_SRC="$UNKERNEL/vendor/src/linux-wasm-kernel"
	else
		LINUX_SRC="$WORK_DIR/linux-src"
		if [ ! -e "$LINUX_SRC/.git" ]; then
			echo "[rekernel-kit] fetching Linux 7.3.8 base + applying unkernel arch/wasm patches..."
			LINUX_BASE=5c986616994475d0e5f56f22dfddd2fadcd2c07b
			LINUX_REPO="${LINUX_REPO:-https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git}"
			rm -rf "$LINUX_SRC.tmp"
			mkdir -p "$LINUX_SRC.tmp"
			git -C "$LINUX_SRC.tmp" init -q
			git -C "$LINUX_SRC.tmp" remote add origin "$LINUX_REPO"
			git -C "$LINUX_SRC.tmp" fetch --depth 1 origin "$LINUX_BASE"
			git -C "$LINUX_SRC.tmp" checkout -q --detach FETCH_HEAD
			git -C "$LINUX_SRC.tmp" -c user.name=rekernel -c user.email=rekernel@localhost am \
				$(sed "s|^|$UNKERNEL/kernel/patches/linux/|" "$UNKERNEL/kernel/patches/linux/series")
			mv "$LINUX_SRC.tmp" "$LINUX_SRC"
		fi
	fi
fi

# Work on a clean patched copy so we never dirty an upstream unkernel checkout
L="$WORK_DIR/linux"
if [ ! -d "$L/arch/wasm" ]; then
	echo "[rekernel-kit] cloning Linux tree into $L..."
	git clone -q --shared "$LINUX_SRC" "$L"
else
	git -C "$L" checkout -q -- .
fi
python3 "$RT_KERNEL/patch-linux.py" "$L"

# 2. Build Linux 7.3 SMP LLVM bitcode objects (vmlinux.a)
KBUILD="$WORK_DIR/kbuild-$ARCH"
mkdir -p "$KBUILD"
export PATH="$LLVM_DIR:$PATH"

MAKE_LLVM="LLVM=1"
if [ -n "$LLVM_SUFFIX" ] && command -v "clang${LLVM_SUFFIX}" >/dev/null 2>&1; then
	MAKE_LLVM="LLVM=${LLVM_SUFFIX}"
fi

echo "[rekernel-kit] configuring kw_unikernel_smp_defconfig ($ARCH)..."
make -C "$L" O="$KBUILD" ARCH=wasm $MAKE_LLVM KW_NATIVE_ARCH="$ARCH" kw_unikernel_smp_defconfig
echo "[rekernel-kit] compiling Linux 7.3 SMP bitcode (vmlinux.a)..."
make -C "$L" O="$KBUILD" ARCH=wasm $MAKE_LLVM KW_NATIVE_ARCH="$ARCH" -j"$JOBS" vmlinux || true
if [ ! -f "$KBUILD/vmlinux.a" ]; then
	echo "error: kbuild did not produce $KBUILD/vmlinux.a" >&2
	exit 1
fi

# Collect LLVM bitcode objects from vmlinux.a
BC_LIST="$WORK_DIR/kernel_bc_$ARCH.list"
python3 - "$KBUILD/vmlinux.a" "$BC_LIST" "$KBUILD" <<'PY'
import os, subprocess, sys
ar_path, list_path, kbuild = sys.argv[1:4]
out = subprocess.check_output(["ar", "t", ar_path], text=True)
objs = []
for line in out.splitlines():
    line = line.strip()
    if not line:
        continue
    p = line if os.path.isabs(line) else os.path.join(kbuild, line)
    if os.path.exists(p):
        with open(p, "rb") as f:
            magic = f.read(4)
        # LLVM bitcode wrapper (0xde 0xc0 0x17 0x0b) or raw bitcode (BC\xc0\xde)
        if magic in (b"\xde\xc0\x17\x0b", b"BC\xc0\xde"):
            objs.append(p)
with open(list_path, "w") as f:
    for o in objs:
        f.write(o + "\n")
print(f"[rekernel-kit] collected {len(objs)} kernel bitcode objects")
PY

echo "[rekernel-kit] linking & internalizing kernel.bc..."
"$LLVM_LINK" @"$BC_LIST" -o "$WORK_DIR/kernel_raw.bc"
PUBLIC_API="kw_native_start_kernel,kw_native_secondary_entry,kw_native_fork_secondary_entry,kw_native_ret_from_fork,kw_native_user_ipi_poll,kw_fork_started_cpu,wasm_host_irqs,kw_uk_syscall,kw_uk_clone,kw_uk_tls_get,kw_uk_tls_set,kw_uk_poll,kw_uk_unmap_exit,kw_unikernel_entry,kw_uk_app_table,__initramfs_size,jiffies_64,init_task"
"$LLVM_OPT" -passes="internalize" \
	-internalize-public-api-list="$PUBLIC_API" \
	"$WORK_DIR/kernel_raw.bc" -o "$WORK_DIR/kernel_internal.bc"
"$LLVM_DIS" "$WORK_DIR/kernel_internal.bc" -o - \
	| sed 's/!"wchar_size", i32 2/!"wchar_size", i32 4/g' \
	| "$LLVM_AS" -o "$OUT_DIR/kernel.bc"

# Pre-compile standalone vmlinux.o for inspection / non-LTO fast links
"$CLANG" --target="$TRIPLE" -O2 -fPIE -fvisibility=hidden $ARCH_CFLAGS \
	-c "$OUT_DIR/kernel.bc" -o "$WORK_DIR/vmlinux_raw.o"
"$LLVM_OBJCOPY" --remove-section=.export_symbol "$WORK_DIR/vmlinux_raw.o" "$OUT_DIR/vmlinux.o"

# 3. Compile uk_builtins.o and install uk_layout.ld
"$CLANG" --target="$TRIPLE" -O2 -ffreestanding -fPIE -fvisibility=hidden $ARCH_CFLAGS -fno-builtin \
	-c "$RT_KERNEL/uk_builtins.c" -o "$OUT_DIR/uk_builtins.o"
cp "$RT_KERNEL/uk_layout.ld" "$OUT_DIR/uk_layout.ld"

# 4. Build native-SMP musl 1.2.5 sysroot (LLVM bitcode libc.a + headers)
MUSL_VER="1.2.5"
MUSL_SRC="$WORK_DIR/musl-$MUSL_VER-$MUSL_ARCH"
MUSL_BUILD="$WORK_DIR/musl-build-$MUSL_ARCH"
SYSROOT="$OUT_DIR/sysroot"

if [ ! -f "$MUSL_SRC/Makefile" ]; then
	if [ -z "$MUSL_TAR" ]; then
		if [ -f "$UNKERNEL/vendor/downloads/musl-$MUSL_VER.tar.gz" ]; then
			MUSL_TAR="$UNKERNEL/vendor/downloads/musl-$MUSL_VER.tar.gz"
		else
			MUSL_TAR="$WORK_DIR/musl-$MUSL_VER.tar.gz"
			echo "[rekernel-kit] downloading musl-$MUSL_VER..."
			curl -fsSL "https://musl.libc.org/releases/musl-$MUSL_VER.tar.gz" -o "$MUSL_TAR"
		fi
	fi
	rm -rf "$MUSL_SRC.tmp"
	mkdir -p "$MUSL_SRC.tmp"
	tar xzf "$MUSL_TAR" --strip-components=1 -C "$MUSL_SRC.tmp"
	mv "$MUSL_SRC.tmp" "$MUSL_SRC"
fi

# Populate arch/$MUSL_ARCH: generic arch/wasm UAPI (aarch64 bits) + native CPU bits
rm -rf "$MUSL_SRC/arch/$MUSL_ARCH"
mkdir -p "$MUSL_SRC/arch/$MUSL_ARCH"
cp -a "$MUSL_SRC/arch/aarch64/." "$MUSL_SRC/arch/$MUSL_ARCH/"
cp "$UNKERNEL/unikernel/musl/arch/wasm64/syscall_arch.h" "$MUSL_SRC/arch/$MUSL_ARCH/syscall_arch.h"
cp "$UNKERNEL/unikernel/musl/arch/wasm64/atomic_arch.h" "$MUSL_SRC/arch/$MUSL_ARCH/atomic_arch.h"
cp "$UNKERNEL/unikernel/musl/arch/wasm64/crt_arch.h" "$MUSL_SRC/arch/$MUSL_ARCH/crt_arch.h"
cp "$UNKERNEL/unikernel/musl/arch/wasm64/ksigaction.h" "$MUSL_SRC/arch/$MUSL_ARCH/ksigaction.h"
cp "$UNKERNEL/unikernel/musl/arch/wasm64/reloc.h" "$MUSL_SRC/arch/$MUSL_ARCH/reloc.h"

# Per-CPU TLS via kw_uk_tls_get() (safe across SMP CPUs and forks!)
cat > "$MUSL_SRC/arch/$MUSL_ARCH/pthread_arch.h" <<'EOF'
extern unsigned long kw_uk_tls_get(void);
static inline uintptr_t __get_tp(void) {
	return (uintptr_t)kw_uk_tls_get();
}
#define TLS_ABOVE_TP
#define GAP_ABOVE_TP 16
#define MC_PC pc
EOF

if [ "$ARCH" = "x86_64" ]; then
	rm -f "$MUSL_SRC/arch/$MUSL_ARCH/fp_arch.h"
	for f in bits/float.h bits/fenv.h bits/setjmp.h bits/user.h bits/reg.h; do
		cp "$MUSL_SRC/arch/x86_64/$f" "$MUSL_SRC/arch/$MUSL_ARCH/$f"
	done
fi

# Thread + signal + string + setjmp overrides
for sub in thread signal string setjmp; do
	rm -rf "$MUSL_SRC/src/$sub/$MUSL_ARCH"
	mkdir -p "$MUSL_SRC/src/$sub/$MUSL_ARCH"
done

cp "$UNKERNEL/unikernel/musl/src/thread/wasm64/__set_thread_area.c" "$MUSL_SRC/src/thread/$MUSL_ARCH/"
cp "$UNKERNEL/unikernel/musl/src/thread/wasm64/__unmapself.c" "$MUSL_SRC/src/thread/$MUSL_ARCH/"
cp "$UNKERNEL/unikernel/musl/src/thread/wasm64/clone.c" "$MUSL_SRC/src/thread/$MUSL_ARCH/"
cp "$UNKERNEL/unikernel/musl/src/thread/wasm64/syscall_cp.c" "$MUSL_SRC/src/thread/$MUSL_ARCH/"
cp "$UNKERNEL/unikernel/musl/src/signal/wasm64/restore.c" "$MUSL_SRC/src/signal/$MUSL_ARCH/"

# Clean portable memset avoiding narrow store quirks
cat > "$MUSL_SRC/src/string/$MUSL_ARCH/memset.c" <<'EOF'
#include <stddef.h>
#include <stdint.h>
void *memset(void *dest, int c, size_t n) {
	unsigned char *s = (unsigned char *)dest;
	unsigned char b = (unsigned char)c;
	size_t i = 0;
	if (n >= 16) {
		uint64_t v = (uint64_t)b * 0x0101010101010101ULL;
		while (i + 16 <= n) {
			*(uint64_t *)(s + i) = v;
			*(uint64_t *)(s + i + 8) = v;
			i += 16;
		}
	}
	while (i < n) s[i++] = b;
	return dest;
}
EOF

if [ "$ARCH" = "arm64" ]; then
	# x28-safe aarch64 setjmp/longjmp (NEVER clobbers reserved per-vCPU x28!)
	cat > "$MUSL_SRC/src/setjmp/$MUSL_ARCH/setjmp.s" <<'EOF'
.global __setjmp
.global _setjmp
.global setjmp
.type __setjmp,@function
.type _setjmp,@function
.type setjmp,@function
__setjmp:
_setjmp:
setjmp:
	stp x19, x20, [x0, #0]
	stp x21, x22, [x0, #16]
	stp x23, x24, [x0, #32]
	stp x25, x26, [x0, #48]
	str x27, [x0, #64]
	stp x29, x30, [x0, #80]
	mov x2, sp
	str x2, [x0, #104]
	stp d8,  d9,  [x0, #112]
	stp d10, d11, [x0, #128]
	stp d12, d13, [x0, #144]
	stp d14, d15, [x0, #160]
	mov x0, #0
	ret
EOF
	cat > "$MUSL_SRC/src/setjmp/$MUSL_ARCH/longjmp.s" <<'EOF'
.global _longjmp
.global longjmp
.type _longjmp,@function
.type longjmp,@function
_longjmp:
longjmp:
	ldp x19, x20, [x0, #0]
	ldp x21, x22, [x0, #16]
	ldp x23, x24, [x0, #32]
	ldp x25, x26, [x0, #48]
	ldr x27, [x0, #64]
	ldp x29, x30, [x0, #80]
	ldr x2, [x0, #104]
	mov sp, x2
	ldp d8,  d9,  [x0, #112]
	ldp d10, d11, [x0, #128]
	ldp d12, d13, [x0, #144]
	ldp d14, d15, [x0, #160]
	cmp w1, #0
	csinc w0, w1, wzr, ne
	ret
EOF
	cp "$MUSL_SRC/src/signal/aarch64/sigsetjmp.s" "$MUSL_SRC/src/signal/$MUSL_ARCH/sigsetjmp.s"
else
	cp "$MUSL_SRC/src/setjmp/x86_64/setjmp.s" "$MUSL_SRC/src/setjmp/$MUSL_ARCH/setjmp.s"
	cp "$MUSL_SRC/src/setjmp/x86_64/longjmp.s" "$MUSL_SRC/src/setjmp/$MUSL_ARCH/longjmp.s"
	cp "$MUSL_SRC/src/signal/x86_64/sigsetjmp.s" "$MUSL_SRC/src/signal/$MUSL_ARCH/sigsetjmp.s"
fi

# Register $MUSL_ARCH in musl's configure
python3 - "$MUSL_SRC/configure" "$MUSL_ARCH" <<'PY'
import sys
p, arch = sys.argv[1], sys.argv[2]
s = open(p).read()
needle = "aarch64*) ARCH=aarch64 ;;"
if f"{arch}*)" not in s:
    assert needle in s
    s = s.replace(needle, needle + f"\n{arch}*) ARCH={arch} ;;", 1)
    open(p, "w").write(s)
PY

rm -rf "$MUSL_BUILD" "$SYSROOT"
mkdir -p "$MUSL_BUILD" "$SYSROOT"
CLANG_RES="$("$CLANG" -print-resource-dir)"
MUSL_CFLAGS="--target=$TRIPLE -O3 -flto=thin -fPIE -fvisibility=hidden $ARCH_CFLAGS -fno-stack-protector -isystem $CLANG_RES/include -fno-builtin -Wno-shift-op-parentheses -Wno-bitwise-op-parentheses -Wno-logical-op-parentheses -Wno-string-plus-int -Wno-dangling-else -Wno-unknown-pragmas -Wno-ignored-attributes"

echo "[rekernel-kit] building musl-$MUSL_VER bitcode sysroot ($MUSL_ARCH)..."
(
	cd "$MUSL_BUILD"
	CC="$CLANG" \
	AR="$LLVM_AR" \
	RANLIB="$LLVM_RANLIB" \
	CFLAGS="$MUSL_CFLAGS" \
	"$MUSL_SRC/configure" \
		--target="${MUSL_ARCH}-unknown-linux-musl" \
		--prefix="$SYSROOT" \
		--disable-shared \
		--enable-static \
		--with-malloc=oldmalloc \
		--disable-wrapper >/dev/null
	make -j"$JOBS" lib/libc.a >/dev/null
	make install-headers install-libs >/dev/null
)

cp "$UNKERNEL/unikernel/include/kw_unikernel.h" "$SYSROOT/include/kw_unikernel.h"

# Pre-split libc.a into bitcode (libc.bc) and native asm objects (libc_asm.a) for fast sealing
LIBC_EXTRACT="$WORK_DIR/libc_extract_$ARCH"
rm -rf "$LIBC_EXTRACT" && mkdir -p "$LIBC_EXTRACT"
(cd "$LIBC_EXTRACT" && "$LLVM_AR" x "$SYSROOT/lib/libc.a")
python3 - "$LIBC_EXTRACT" "$WORK_DIR/libc_bc_$ARCH.list" "$WORK_DIR/libc_elf_$ARCH.list" <<'PY'
import os, sys
d, bc_out, elf_out = sys.argv[1:4]
bcs, elfs = [], []
for fn in sorted(os.listdir(d)):
    p = os.path.join(d, fn)
    if not os.path.isfile(p):
        continue
    with open(p, "rb") as f:
        m = f.read(4)
    if m in (b"\xde\xc0\x17\x0b", b"BC\xc0\xde"):
        bcs.append(p)
    elif m == b"\x7fELF":
        elfs.append(p)
open(bc_out, "w").write("\n".join(bcs) + ("\n" if bcs else ""))
open(elf_out, "w").write("\n".join(elfs) + ("\n" if elfs else ""))
print(f"[rekernel-kit] musl libc split: {len(bcs)} bitcode objs, {len(elfs)} native ELF asm objs")
PY

"$LLVM_LINK" @"$WORK_DIR/libc_bc_$ARCH.list" -o "$SYSROOT/lib/libc.bc"
rm -f "$SYSROOT/lib/libc_asm.a"
if [ -s "$WORK_DIR/libc_elf_$ARCH.list" ]; then
	"$LLVM_AR" rcs "$SYSROOT/lib/libc_asm.a" @"$WORK_DIR/libc_elf_$ARCH.list"
fi

# Write kit.json manifest
cat > "$OUT_DIR/kit.json" <<EOF
{
  "version": 1,
  "arch": "$ARCH",
  "triple": "$TRIPLE",
  "kernelBc": "kernel.bc",
  "kernelObj": "vmlinux.o",
  "builtinsObj": "uk_builtins.o",
  "layoutLd": "uk_layout.ld",
  "sysroot": "sysroot",
  "libcBc": "sysroot/lib/libc.bc",
  "libcAsm": "sysroot/lib/libc_asm.a"
}
EOF

echo "[rekernel-kit] READY: $OUT_DIR"
ls -lh "$OUT_DIR/kernel.bc" "$OUT_DIR/vmlinux.o" "$OUT_DIR/uk_builtins.o" "$SYSROOT/lib/libc.bc"
