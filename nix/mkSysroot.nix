# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Hermetic Nix builder for the pure-Wasm64 SMP musl sysroot + compiler-rt +
# standalone kwwasm64 CRT0 + Linux 7.3 UAPI headers.
# Produces a self-contained Nix store kit directory (`$out/sysroot`, `$out/uapi-headers`)
# usable directly by `mkDistroPkgs` and `mkUnikernelPkgs` with zero impure host paths.
{
  pkgs,
  unkernel,
  crt0Src,
}:
let
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
  clangBin = "${llvmPkgs.clang-unwrapped}/bin/clang";
  arBin = "${llvmPkgs.llvm}/bin/llvm-ar";
  ranlibBin = "${llvmPkgs.llvm}/bin/llvm-ranlib";

  muslSrc = pkgs.fetchurl {
    url = "https://musl.libc.org/releases/musl-1.2.5.tar.gz";
    sha256 = "a9a118bbe84d8764da0ea0d28b3ab3fae8477fc7e4085d90102b8596fc7c75e4";
  };
in
{
  name ? "rekernel-wasm64-sysroot",
  uapiHeaders ? null,
}:
pkgs.stdenv.mkDerivation {
  pname = name;
  version = "1.2.5-wasm64";
  src = muslSrc;

  nativeBuildInputs = [
    pkgs.gnumake
    pkgs.python3
    pkgs.zig
    llvmPkgs.clang-unwrapped
    llvmPkgs.llvm
    llvmPkgs.lld
  ];

  dontConfigure = true;
  dontPatchELF = true;
  dontStrip = true;

  buildPhase = ''
    runHook preBuild

    HERE="${unkernel}/unikernel/musl"
    UK_ROOT="${unkernel}/unikernel"
    SYSROOT="$out/sysroot"
    OBJ="$TMPDIR/musl-build"
    mkdir -p "$SYSROOT/include" "$SYSROOT/lib" "$OBJ"

    # Populate arch/wasm64 from aarch64 ABI headers + unkernel wasm64 overrides.
    rm -rf arch/wasm64
    mkdir -p arch/wasm64
    cp -r arch/aarch64/. arch/wasm64/
    chmod -R u+w arch/wasm64
    cp -r "$HERE/arch/wasm64/." arch/wasm64/
    chmod -R u+w arch/wasm64

    # Install wasm64 thread/setjmp/signal/string implementations.
    for sub in thread setjmp signal string; do
      rm -rf "src/$sub/wasm64"
      mkdir -p "src/$sub/wasm64"
      cp -r "$HERE/src/$sub/wasm64/." "src/$sub/wasm64/"
      chmod -R u+w "src/$sub/wasm64"
    done
    rm -f src/setjmp/wasm64/wasm_throw_longjmp.S

    # Recognize wasm64* in musl configure.
    python3 - configure <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
if "wasm64*)" not in s:
    needle = "aarch64*) ARCH=aarch64 ;;"
    assert needle in s, "could not find aarch64 case in musl configure"
    s = s.replace(needle, needle + "\nwasm64*) ARCH=wasm64 ;;", 1)
    open(p, "w").write(s)
PYEOF

    # Wire direct per-syscall cancellation-point dispatch into musl's src/internal/syscall.h
    # and pthread_cancel.c (matches unkernel/unikernel/musl/build-musl.sh).
    python3 - src/internal/syscall.h src/thread/pthread_cancel.c <<'PYEOF'
import sys
sysh, pcan = sys.argv[1], sys.argv[2]
s = open(sysh).read()
if "__KW_DIRECT_SYSCALL_CP" not in s:
    old = """#define __syscall_cp0(n) (__syscall_cp)(n,0,0,0,0,0,0)
#define __syscall_cp1(n,a) (__syscall_cp)(n,__scc(a),0,0,0,0,0)
#define __syscall_cp2(n,a,b) (__syscall_cp)(n,__scc(a),__scc(b),0,0,0,0)
#define __syscall_cp3(n,a,b,c) (__syscall_cp)(n,__scc(a),__scc(b),__scc(c),0,0,0)
#define __syscall_cp4(n,a,b,c,d) (__syscall_cp)(n,__scc(a),__scc(b),__scc(c),__scc(d),0,0)
#define __syscall_cp5(n,a,b,c,d,e) (__syscall_cp)(n,__scc(a),__scc(b),__scc(c),__scc(d),__scc(e),0)
#define __syscall_cp6(n,a,b,c,d,e,f) (__syscall_cp)(n,__scc(a),__scc(b),__scc(c),__scc(d),__scc(e),__scc(f))"""
    new = """#ifdef __KW_DIRECT_SYSCALL_CP
#define __syscall_cp0(n) __KW_CP_CALL((n), __syscall0((n)))
#define __syscall_cp1(n,a) __KW_CP_CALL((n), __syscall1((n), (a)))
#define __syscall_cp2(n,a,b) __KW_CP_CALL((n), __syscall2((n), (a), (b)))
#define __syscall_cp3(n,a,b,c) __KW_CP_CALL((n), __syscall3((n), (a), (b), (c)))
#define __syscall_cp4(n,a,b,c,d) __KW_CP_CALL((n), __syscall4((n), (a), (b), (c), (d)))
#define __syscall_cp5(n,a,b,c,d,e) __KW_CP_CALL((n), __syscall5((n), (a), (b), (c), (d), (e)))
#define __syscall_cp6(n,a,b,c,d,e,f) __KW_CP_CALL((n), __syscall6((n), (a), (b), (c), (d), (e), (f)))
#else
""" + old + "\n#endif"
    assert old in s, "could not find __syscall_cp0..6 in src/internal/syscall.h"
    open(sysh, "w").write(s.replace(old, new, 1))

pc = open(pcan).read()
if "__kw_cp_pre_fn" not in pc:
    needle = "static void init_cancellation()"
    if needle in pc:
        inject = """extern long (*__kw_cp_pre_fn)(long nr);
extern long (*__kw_cp_post_fn)(long nr, long r);
static long __kw_cp_pre_impl(long nr)
{
\t(void)nr;
\tpthread_t self = __pthread_self();
\tif (self->cancel && !self->canceldisable) __cancel();
\treturn 0;
}
static long __kw_cp_post_impl(long nr, long r)
{
\t(void)nr;
\tpthread_t self = __pthread_self();
\tif (self->cancel && !self->canceldisable) __cancel();
\treturn r;
}
""" + needle
        pc = pc.replace(needle, inject, 1)
        hook_needle = None
        for cand in ("\t__libc_sigaction(SIGCANCEL, &sa, 0);", "\tsigaction(SIGCANCEL, &sa, 0);"):
            if cand in pc:
                hook_needle = cand
                break
        assert hook_needle is not None, "could not find sigaction(SIGCANCEL) in pthread_cancel.c"
        pc = pc.replace(
            hook_needle,
            "\t__kw_cp_pre_fn = __kw_cp_pre_impl;\n\t__kw_cp_post_fn = __kw_cp_post_impl;\n" + hook_needle,
            1,
        )
        open(pcan, "w").write(pc)
PYEOF

    CLANG_RES="$("${clangBin}" -print-resource-dir)"
    WASM_FEATURES="-matomics -mbulk-memory -msimd128 -mrelaxed-simd -mtail-call -mextended-const -mexception-handling -mllvm -wasm-enable-sjlj -mllvm -wasm-use-legacy-eh=false"
    CFLAGS_WASM64="--target=wasm64-unknown-unknown -O3 -ffunction-sections -fdata-sections $WASM_FEATURES -isystem $CLANG_RES/include -fno-builtin -Wno-shift-op-parentheses -Wno-bitwise-op-parentheses -Wno-logical-op-parentheses -Wno-string-plus-int -Wno-dangling-else -Wno-unknown-pragmas -Wno-ignored-attributes"

    SRC_DIR="$PWD"
    (
      cd "$OBJ"
      CC="${clangBin}" \
      AR="${arBin}" \
      RANLIB="${ranlibBin}" \
      CFLAGS="$CFLAGS_WASM64" \
      "$SRC_DIR/configure" \
        --target=wasm64-unknown-unknown \
        --prefix="$SYSROOT" \
        --disable-shared \
        --enable-static \
        --with-malloc=oldmalloc \
        --disable-wrapper
      make -j"$NIX_BUILD_CORES" lib/libc.a
      make install-headers install-libs
    )

    # Expose sigsetjmp as a macro for Wasm EH try_table lowering.
    python3 - "$SYSROOT/include/setjmp.h" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
marker = "void __sigsetjmp_save(sigjmp_buf, int);"
if marker not in s:
    needle = "int sigsetjmp (sigjmp_buf, int) __setjmp_attr;"
    assert needle in s, "could not find sigsetjmp declaration in setjmp.h"
    replacement = (
        needle + "\n"
        "void __sigsetjmp_save(sigjmp_buf, int);\n"
        "#define sigsetjmp(buf, save) (__sigsetjmp_save((buf), (save)), setjmp((buf)))"
    )
    s = s.replace(needle, replacement, 1)
    open(p, "w").write(s)
PYEOF

    # Install kw_unikernel.h, crt0.o, main adapters, and Wasm EH longjmp throw helper.
    cp "$UK_ROOT/include/kw_unikernel.h" "$SYSROOT/include/kw_unikernel.h"
    "${clangBin}" --target=wasm64-unknown-unknown -O2 $WASM_FEATURES -nostdinc \
      -isystem "$SYSROOT/include" -isystem "$CLANG_RES/include" \
      -c "$UK_ROOT/crt/crt0.c" -o "$SYSROOT/lib/crt0.o"
    "${clangBin}" --target=wasm64-unknown-unknown -O2 $WASM_FEATURES -nostdinc \
      -isystem "$SYSROOT/include" -isystem "$CLANG_RES/include" \
      -c "$UK_ROOT/crt/main_void.c" -o "$OBJ/main_void.o"
    "${clangBin}" --target=wasm64-unknown-unknown -O2 $WASM_FEATURES -nostdinc \
      -isystem "$SYSROOT/include" -isystem "$CLANG_RES/include" \
      -c "$UK_ROOT/crt/main_envp.c" -o "$OBJ/main_envp.o"
    "${clangBin}" --target=wasm64-unknown-unknown -mexception-handling -mllvm -wasm-use-legacy-eh=false \
      -c "$HERE/src/setjmp/wasm64/wasm_throw_longjmp.S" -o "$OBJ/wasm_throw_longjmp.o"
    "${arBin}" rcs "$SYSROOT/lib/libc.a" "$OBJ/main_void.o" "$OBJ/main_envp.o" "$OBJ/wasm_throw_longjmp.o"

    # Build standalone kwwasm64 CRT0 (with full posix_spawn_file_actions over W64_SYS_SPAWN).
    "${clangBin}" --target=wasm64-unknown-unknown -O2 $WASM_FEATURES -nostdinc \
      -isystem "$SYSROOT/include" -isystem "$CLANG_RES/include" \
      -c "${crt0Src}" -o "$SYSROOT/lib/wasm64_crt0.o"

    # Build wasm64 libcompiler_rt.a via Zig (fixing wasm64 soft-fp comparef ABI:
    # LLVM/Clang expects i32 CMP_RESULT on wasm64, whereas Zig defaults to c_long/i64).
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
    export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
    mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR" "$TMPDIR/zig-rt"
    ZIG_LIB="$(zig env | sed -n 's/.*\.lib_dir = "\([^"]*\)".*/\1/p' | head -n 1)"
    cp "$ZIG_LIB/compiler_rt.zig" "$TMPDIR/zig-rt/"
    cp -r "$ZIG_LIB/compiler_rt" "$TMPDIR/zig-rt/"
    chmod -R u+w "$TMPDIR/zig-rt"
    python3 - "$TMPDIR/zig-rt/compiler_rt/comparef.zig" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
old = "else if (builtin.cpu.arch.isAARCH64())"
new = "else if (builtin.cpu.arch.isAARCH64() or builtin.cpu.arch == .wasm64)"
assert old in s, "could not find isAARCH64() in Zig comparef.zig"
open(p, "w").write(s.replace(old, new, 1))
PYEOF
    zig build-lib -target wasm64-freestanding \
      -mcpu mvp+bulk_memory+sign_ext+nontrapping_fptoint+mutable_globals \
      -OReleaseSmall -femit-bin="$SYSROOT/lib/libcompiler_rt.a" \
      "$TMPDIR/zig-rt/compiler_rt.zig"

    # Expose arch-neutral Linux 7.3 UAPI headers (never host x86_64 asm/ headers).
    # wasm64 uses the generic 64-bit little-endian Linux ABI (asm/* -> asm-generic/*
    # with __BITS_PER_LONG=64 and little_endian byteorder).
    mkdir -p "$out/uapi-headers/include"
    ${if uapiHeaders != null then ''
      cp -rL "${uapiHeaders}/include/." "$out/uapi-headers/include/"
    '' else if pkgs.stdenv.hostPlatform.isLinux then ''
      cp -rL "${pkgs.linuxHeaders}/include/linux" "$out/uapi-headers/include/linux"
      cp -rL "${pkgs.linuxHeaders}/include/asm-generic" "$out/uapi-headers/include/asm-generic"
      mkdir -p "$out/uapi-headers/include/asm"
      for f in "$out/uapi-headers/include/asm-generic/"*.h; do
        ln -s "../asm-generic/$(basename "$f")" "$out/uapi-headers/include/asm/$(basename "$f")"
      done
      rm -f "$out/uapi-headers/include/asm/bitsperlong.h" "$out/uapi-headers/include/asm/byteorder.h"
      cat > "$out/uapi-headers/include/asm/bitsperlong.h" <<'BPLEOF'
#ifndef __ASM_WASM64_BITSPERLONG_H
#define __ASM_WASM64_BITSPERLONG_H
#define __BITS_PER_LONG 64
#include <asm-generic/bitsperlong.h>
#endif
BPLEOF
      cat > "$out/uapi-headers/include/asm/byteorder.h" <<'BOEOF'
#ifndef __ASM_WASM64_BYTEORDER_H
#define __ASM_WASM64_BYTEORDER_H
#include <linux/byteorder/little_endian.h>
#endif
BOEOF
    '' else ''
      mkdir -p "$out/uapi-headers/include/linux"
      cat > "$out/uapi-headers/include/linux/version.h" <<'VEREOF'
#define LINUX_VERSION_CODE 459520
#define KERNEL_VERSION(a,b,c) (((a) << 16) + ((b) << 8) + ((c) > 255 ? 255 : (c)))
#define LINUX_VERSION_MAJOR 7
#define LINUX_VERSION_PATCHLEVEL 3
#define LINUX_VERSION_SUBLEVEL 0
VEREOF
    ''}

    runHook postBuild
  '';

  installPhase = "true";
}
