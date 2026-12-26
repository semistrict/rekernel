# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Hermetic Nix builder for self-hosted Zig 0.17.x (`$out/bin/zig` + patched
# `$out/lib/zig/`) targeting pure-Wasm64 `pic-mmu` (with full 4 GiB virtual
# memory via `wasm_mmu` compact mode, linked against WebAssembly-only
# `llvmWasm64.dev` + `libcxx`).
{
  pkgs,
  # `rekernel-toolchain`, the compiler driver.
  driver,
  patchZigWasm64,
}:
let
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
  clangBin = "${llvmPkgs.clang-unwrapped}/bin/clang";
  llvmBin = "${llvmPkgs.llvm}/bin";
  wasmLdBin = "${llvmPkgs.lld}/bin/wasm-ld";
  zigVersion = pkgs.zig.version;
  verParts = pkgs.lib.splitVersion zigVersion;
  verMajor = builtins.elemAt verParts 0;
  verMinor = builtins.elemAt verParts 1;
  verPatch = builtins.elemAt verParts 2;
in
{
  sysroot,
  libcxx,
  llvmWasm64,
  linkMode ? "pic-mmu",
  optFlag ? "-OReleaseFast",
  name ? "rekernel-wasm64-zig",
}:
pkgs.stdenv.mkDerivation {
  pname = name;
  version = "${zigVersion}-wasm64";
  src = pkgs.zig.src;

  nativeBuildInputs = [
    pkgs.zig
    pkgs.python3
    llvmPkgs.clang-unwrapped
    llvmPkgs.llvm
    llvmPkgs.lld
    driver
  ];

  dontConfigure = true;
  dontPatchELF = true;
  dontStrip = true;

  buildPhase = ''
    runHook preBuild

    WORK="$TMPDIR/zig-wasm64"
    export ZIG_GLOBAL_CACHE_DIR="$WORK/zig-cache"
    export ZIG_LOCAL_CACHE_DIR="$WORK/zig-local"
    mkdir -p "$WORK" "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"

    # 1. Copy and patch Zig's stdlib for wasm64-linux-musl.
    cp -a "$PWD/lib" "$WORK/zig-lib"
    chmod -R u+w "$WORK/zig-lib"
    python3 "${patchZigWasm64}" "$WORK/zig-lib"

    # 2. Generate Zig compiler build_options matching host Zig ${zigVersion}.
    cat > "$WORK/build_options.zig" <<'ZEOF'
const std = @import("std");
pub const DevEnv = enum {
    bootstrap,
    full,
    pub fn supports(d: DevEnv, _: anytype) bool {
        return d == .full;
    }
};
pub const IoMode = enum { evented, threaded };
pub const ValueInterpretMode = enum { direct, by_name };
pub const mem_leak_frames: u32 = 0;
pub const have_llvm: bool = true;
pub const llvm_has_m68k: bool = false;
pub const llvm_has_csky: bool = false;
pub const llvm_has_arc: bool = false;
pub const llvm_has_xtensa: bool = false;
pub const debug_gpa: bool = false;
pub const dev: DevEnv = .full;
pub const io_mode: IoMode = .threaded;
pub const value_interpret_mode: ValueInterpretMode = .by_name;
pub const version: [:0]const u8 = "${zigVersion}";
pub const semver: std.SemanticVersion = .{ .major = ${verMajor}, .minor = ${verMinor}, .patch = ${verPatch} };
pub const enable_debug_extensions: bool = false;
pub const enable_logging: bool = false;
pub const enable_tracy: bool = false;
pub const enable_tracy_callstack: bool = false;
pub const enable_tracy_allocation: bool = false;
pub const tracy_callstack_depth: u32 = 0;
pub const value_tracing: bool = false;
ZEOF

    # 3. Compile Zig's 5 C++ LLVM/Clang/LLD bridge files + WebAssembly-only target stubs.
    export REKERNEL_KIT="${sysroot}"
    export REKERNEL_CXX_SYSROOT="${libcxx}"
    export REKERNEL_WASM_CLANG="${clangBin}"
    export REKERNEL_WASM_LD="${wasmLdBin}"
    export REKERNEL_LLVM_BIN="${llvmBin}"
    export REKERNEL_LINK_MODE="${linkMode}"

    cat > "$WORK/zig_wasm64_stubs.cpp" <<'CEOF'
#include <llvm/ADT/ArrayRef.h>
#include <llvm/Support/raw_ostream.h>

namespace lld {
namespace coff {
bool link(llvm::ArrayRef<const char *>, llvm::raw_ostream &, llvm::raw_ostream &, bool, bool) { return false; }
}
namespace elf {
bool link(llvm::ArrayRef<const char *>, llvm::raw_ostream &, llvm::raw_ostream &, bool, bool) { return false; }
}
}

extern "C" {
#define STUB_TARGET(T) \
  void LLVMInitialize##T##TargetInfo(void) {} \
  void LLVMInitialize##T##Target(void) {} \
  void LLVMInitialize##T##TargetMC(void) {} \
  void LLVMInitialize##T##AsmPrinter(void) {} \
  void LLVMInitialize##T##AsmParser(void) {} \
  void LLVMInitialize##T##Disassembler(void) {}

STUB_TARGET(AArch64)
STUB_TARGET(AMDGPU)
STUB_TARGET(ARM)
STUB_TARGET(AVR)
STUB_TARGET(BPF)
STUB_TARGET(Hexagon)
STUB_TARGET(Lanai)
STUB_TARGET(LoongArch)
STUB_TARGET(Mips)
STUB_TARGET(MSP430)
STUB_TARGET(NVPTX)
STUB_TARGET(PowerPC)
STUB_TARGET(RISCV)
STUB_TARGET(Sparc)
STUB_TARGET(SPIRV)
STUB_TARGET(SystemZ)
STUB_TARGET(VE)
STUB_TARGET(X86)
STUB_TARGET(XCore)
STUB_TARGET(M68k)
STUB_TARGET(CSKY)
STUB_TARGET(ARC)
STUB_TARGET(Xtensa)
}
CEOF

    cat > "$WORK/nofork.c" <<'CEOF'
#include <errno.h>
#include <unistd.h>
pid_t __wrap_fork(void) { errno = ENOSYS; return -1; }
CEOF

    CXX_FLAGS="-O2 -std=c++17 -fno-exceptions -fno-rtti -DCLANG_BUILD_STATIC -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS -DNDEBUG -I${llvmWasm64.dev}/include"
    for f in zig_llvm.cpp zig_llvm-ar.cpp zig_clang_driver.cpp zig_clang_cc1_main.cpp zig_clang_cc1as_main.cpp; do
      "${driver}/bin/rekernel-toolchain" c++ $CXX_FLAGS -c "$PWD/src/$f" -o "$WORK/''${f%.cpp}.o" &
    done
    "${driver}/bin/rekernel-toolchain" c++ $CXX_FLAGS -c "$WORK/zig_wasm64_stubs.cpp" -o "$WORK/zig_wasm64_stubs.o" &
    "${driver}/bin/rekernel-toolchain" cc -O2 -c "$WORK/nofork.c" -o "$WORK/nofork.o" &

    # 4. Compile Zig compiler main.zig to wasm64-linux-musl relocatable object.
    zig build-obj \
      -target wasm64-linux-musl \
      -mcpu mvp+atomics+bulk_memory+sign_ext+nontrapping_fptoint+mutable_globals+simd128+extended_const+exception_handling \
      -fPIC \
      ${optFlag} \
      -fstrip \
      -lc \
      -fno-single-threaded \
      --zig-lib-dir "$WORK/zig-lib" \
      --dep build_options --dep tracy \
      -Mroot="$PWD/src/main.zig" \
      -Mbuild_options="$WORK/build_options.zig" \
      --dep build_options \
      -Mtracy="$PWD/src/tracy.zig" \
      -femit-bin="$WORK/zig.o"
    wait

    # 5. Link with compact pic-mmu (full 4 GiB virtual memory, no wasm_fork bloat).
    "${driver}/bin/rekernel-toolchain" c++ \
      -Wl,--gc-sections -Wl,--wrap=fork \
      "$WORK/zig.o" \
      "$WORK/zig_llvm.o" \
      "$WORK/zig_llvm-ar.o" \
      "$WORK/zig_clang_driver.o" \
      "$WORK/zig_clang_cc1_main.o" \
      "$WORK/zig_clang_cc1as_main.o" \
      "$WORK/zig_wasm64_stubs.o" \
      "$WORK/nofork.o" \
      "${llvmWasm64.dev}/lib/"lib*.a \
      -o "$WORK/zig.raw"

    mkdir -p "$out/bin" "$out/lib"
    "${llvmBin}/llvm-strip" --strip-all -o "$out/bin/zig" "$WORK/zig.raw"
    chmod 0755 "$out/bin/zig"
    cp -a "$WORK/zig-lib" "$out/lib/zig"

    runHook postBuild
  '';

  installPhase = "true";
}
