# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Hermetic Nix builder for static LLVM 22 libc++ + libc++abi targeting
# SMP wasm64-unknown-linux-musl (with pthreads, <filesystem>, and musl ABI).
# Layered on top of `mkSysroot` so C-only packages in `mkDistroPkgs` do not
# rebuild when C++ runtime flags change.
{
  pkgs,
}:
let
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
  clangBin = "${llvmPkgs.clang-unwrapped}/bin/clang";
  arBin = "${llvmPkgs.llvm}/bin/llvm-ar";
  ranlibBin = "${llvmPkgs.llvm}/bin/llvm-ranlib";
  monorepoSrc = llvmPkgs.llvm.monorepoSrc;
  llvmVersion = llvmPkgs.llvm.version;
in
{
  # With the same `pic`.
  sysroot,
  # Position-independent, for programs that a browser's guest runs in the kernel's memory.
  pic ? false,
  name ? "rekernel-wasm64-libcxx" + pkgs.lib.optionalString pic "-pic",
}:
pkgs.stdenv.mkDerivation {
  pname = name;
  version = "${llvmVersion}-wasm64";
  src = monorepoSrc;

  nativeBuildInputs = [
    pkgs.cmake
    pkgs.ninja
    pkgs.python3
    llvmPkgs.clang-unwrapped
    llvmPkgs.llvm
  ];

  dontConfigure = true;
  dontPatchELF = true;
  dontStrip = true;

  buildPhase = ''
    runHook preBuild

    RES_DIR="$("${clangBin}" --print-resource-dir)"
    PIC_FLAGS="${if pic then "-fPIE -ftls-model=local-exec" else ""}"
    COMMON_FLAGS="--target=wasm64-unknown-unknown -mbulk-memory -matomics -msimd128 -mextended-const -mexception-handling -mllvm -wasm-enable-sjlj -mllvm -wasm-use-legacy-eh=false $PIC_FLAGS -D__unkernel__=1 -D__rekernel__=1 -D__linux__=1 -D__linux=1 -D__gnu_linux__=1 -D__unix__=1 -D__unix=1 -Dlinux=1 -Dunix=1 -nostdinc -isystem ${sysroot}/sysroot/include -isystem ${sysroot}/uapi-headers/include -isystem $RES_DIR/include -O2 -ffunction-sections -fdata-sections -Qunused-arguments"

    cmake -G Ninja -S "$PWD/runtimes" -B "$TMPDIR/build" \
      -DCMAKE_SYSTEM_NAME=Linux \
      -DCMAKE_SYSTEM_PROCESSOR=wasm64 \
      -DCMAKE_C_COMPILER="${clangBin}" \
      -DCMAKE_CXX_COMPILER="${clangBin}" \
      -DCMAKE_AR="${arBin}" \
      -DCMAKE_RANLIB="${ranlibBin}" \
      -DCMAKE_C_COMPILER_WORKS=ON \
      -DCMAKE_CXX_COMPILER_WORKS=ON \
      -DCMAKE_ASM_COMPILER_WORKS=ON \
      -DCMAKE_C_FLAGS="$COMMON_FLAGS -fwasm-exceptions" \
      -DCMAKE_CXX_FLAGS="$COMMON_FLAGS -x c++ -fwasm-exceptions" \
      -DCMAKE_INSTALL_PREFIX="$out" \
      -DCMAKE_INSTALL_LIBDIR=lib \
      -DLLVM_ENABLE_RUNTIMES="libcxx;libcxxabi" \
      -DLIBCXX_ENABLE_SHARED=OFF \
      -DLIBCXX_ENABLE_STATIC=ON \
      -DLIBCXX_ENABLE_STATIC_ABI_LIBRARY=ON \
      -DLIBCXX_STATICALLY_LINK_ABI_IN_STATIC_LIBRARY=ON \
      -DLIBCXX_HAS_MUSL_LIBC=ON \
      -DLIBCXX_ENABLE_THREADS=ON \
      -DLIBCXX_ENABLE_MONOTONIC_CLOCK=ON \
      -DLIBCXX_ENABLE_FILESYSTEM=ON \
      -DLIBCXX_ENABLE_RANDOM_DEVICE=ON \
      -DLIBCXX_ENABLE_LOCALIZATION=ON \
      -DLIBCXX_ENABLE_UNICODE=ON \
      -DLIBCXX_ENABLE_WIDE_CHARACTERS=ON \
      -DLIBCXX_ENABLE_EXCEPTIONS=ON \
      -DLIBCXX_ENABLE_RTTI=ON \
      -DLIBCXX_USE_COMPILER_RT=ON \
      -DLIBCXX_CXX_ABI=libcxxabi \
      -DLIBCXX_ADDITIONAL_LIBRARIES="" \
      -DLIBCXXABI_ENABLE_SHARED=OFF \
      -DLIBCXXABI_ENABLE_STATIC=ON \
      -DLIBCXXABI_ENABLE_THREADS=ON \
      -DLIBCXXABI_ENABLE_EXCEPTIONS=ON \
      -DLIBCXXABI_USE_COMPILER_RT=ON \
      -DLIBCXXABI_USE_LLVM_UNWINDER=OFF \
      -DLIBCXXABI_ADDITIONAL_LIBRARIES="" \
      -DUNIX=ON

    ninja -C "$TMPDIR/build" -j"$NIX_BUILD_CORES" install

    # Provide hidden __dso_handle (normally from crtbegin.o), LLVM's Wasm EH
    # unwinder (Unwind-wasm.c), and the Wasm64 __cpp_exception tag so that
    # programs resolve all exception symbols self-contained.
    cat > "$TMPDIR/dso_handle.c" <<'EOF'
__attribute__((visibility("hidden"))) void *__dso_handle = (void *)&__dso_handle;
EOF
    "${clangBin}" $COMMON_FLAGS -c "$TMPDIR/dso_handle.c" -o "$TMPDIR/dso_handle.o"

    "${clangBin}" $COMMON_FLAGS -fwasm-exceptions -DNDEBUG \
      -I"$PWD/libunwind/include" -I"$PWD/libunwind/src" \
      -D_LIBUNWIND_IS_BAREMETAL=1 -D_LIBUNWIND_HIDE_SYMBOLS \
      -c "$PWD/libunwind/src/Unwind-wasm.c" -o "$TMPDIR/Unwind-wasm.o"

    cat > "$TMPDIR/cpp_exception_tag.S" <<'EOF'
.globl __cpp_exception
.tagtype __cpp_exception i64
__cpp_exception:
EOF
    "${clangBin}" --target=wasm64-unknown-unknown -mexception-handling -mllvm -wasm-use-legacy-eh=false \
      -c "$TMPDIR/cpp_exception_tag.S" -o "$TMPDIR/cpp_exception_tag.o"

    "${arBin}" rcs "$out/lib/libc++.a" "$TMPDIR/dso_handle.o" "$TMPDIR/Unwind-wasm.o" "$TMPDIR/cpp_exception_tag.o"
    "${arBin}" rcs "$out/lib/libc++abi.a" "$TMPDIR/dso_handle.o" "$TMPDIR/Unwind-wasm.o" "$TMPDIR/cpp_exception_tag.o"

    runHook postBuild
  '';

  installPhase = "true";
}
