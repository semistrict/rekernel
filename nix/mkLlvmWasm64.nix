# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
#
# Hermetic Nix builder for self-hosted WebAssembly-only multicall LLVM 22
# (`clang`, `clang++`, `wasm-ld`, `lld`, `llvm-ar`, `llvm-ranlib`, `llvm-nm`,
# `llvm-strip`, `llvm-objcopy`, `llvm-objdump`, `llvm-readobj`, `llvm-readelf`,
# `llvm-size`) compiled as a pure-Wasm64 `pic-mmu` binary (zero `fork()`).
#
# Installs:
#   $out/libexec/llvm/llvm  (+ symlinks for clang, clang++, wasm-ld, llvm-ar, ...)
#   $out/lib/clang/<major>/include  (Clang builtin resource headers)
#   $out/bin/wasm-ld, $out/bin/lld, $out/bin/llvm-*  (convenience symlinks)
#   $dev/lib/lib{LLVM,clang,lld}*.a + $dev/include/{llvm,clang,lld} (for Zig)
{
  pkgs,
  # `rekernel-toolchain`, the compiler driver.
  driver,
}:
let
  llvmPkgs = pkgs.llvmPackages_22 or pkgs.llvmPackages_21 or pkgs.llvmPackages;
  clangBin = "${llvmPkgs.clang-unwrapped}/bin/clang";
  llvmBin = "${llvmPkgs.llvm}/bin";
  wasmLdBin = "${llvmPkgs.lld}/bin/wasm-ld";
  tblgenBin = "${llvmPkgs.tblgen}/bin";
  monorepoSrc = llvmPkgs.llvm.monorepoSrc;
  llvmVersion = llvmPkgs.llvm.version;
  llvmMajor = pkgs.lib.versions.major llvmVersion;
in
{
  sysroot,
  libcxx,
  linkMode ? "pic",
  optFlag ? "-O2",
  buildDevLibs ? true,
  name ? "rekernel-wasm64-llvm",
}:
pkgs.stdenv.mkDerivation {
  pname = name;
  version = "${llvmVersion}-wasm64";
  src = monorepoSrc;

  outputs = [ "out" ] ++ pkgs.lib.optional buildDevLibs "dev";

  nativeBuildInputs = [
    pkgs.cmake
    pkgs.ninja
    pkgs.python3
    llvmPkgs.clang-unwrapped
    llvmPkgs.llvm
    llvmPkgs.lld
    llvmPkgs.tblgen
    driver
  ];

  dontConfigure = true;
  dontPatchELF = true;
  dontStrip = true;

  buildPhase = ''
    runHook preBuild

    WORK="$TMPDIR/llvm-work"
    mkdir -p "$WORK/tc" "$WORK/src" "$WORK/build"

    # Symlink monorepo subtrees and copy only Program.inc so we can guard its
    # unused fork() fallback (Clang/LLD use posix_spawn on Linux; avoiding fork()
    # skips wasm_fork instrumentation completely on the compiler binary).
    cp -rs "$PWD/llvm" "$WORK/src/llvm"
    cp -rs "$PWD/clang" "$WORK/src/clang"
    cp -rs "$PWD/lld" "$WORK/src/lld"
    cp -rs "$PWD/cmake" "$WORK/src/cmake"
    cp -rs "$PWD/third-party" "$WORK/src/third-party"
    cp -rs "$PWD/libunwind" "$WORK/src/libunwind"

    chmod u+w "$WORK/src/llvm/lib/Support/Unix"
    rm -f "$WORK/src/llvm/lib/Support/Unix/Program.inc"
    cp "$PWD/llvm/lib/Support/Unix/Program.inc" "$WORK/src/llvm/lib/Support/Unix/Program.inc"
    chmod u+w "$WORK/src/llvm/lib/Support/Unix/Program.inc"
    python3 - "$WORK/src/llvm/lib/Support/Unix/Program.inc" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
old = "  // Create a child process.\n  int child = fork();"
assert old in s, "fork() site not found in Program.inc"
new = """#ifdef __wasm__
  MakeErrMsg(ErrMsg, "fork fallback unavailable on wasm64; use posix_spawn", ENOSYS);
  return false;
#else
  // Create a child process.
  int child = fork();"""
s = s.replace(old, new, 1)
idx = s.index("int child = fork();")
end_idx = s.index("\n}\n", idx)
s = s[:end_idx] + "\n#endif" + s[end_idx:]
open(p, "w").write(s)
PYEOF

    # Trim non-WebAssembly LLD backends (ELF/MachO/COFF/MinGW) from both the guest
    # multicall binary and $dev static libs so `wasm-ld` and self-hosted `zig` stay
    # compact and build faster.
    chmod u+w "$WORK/src/lld" "$WORK/src/lld/tools/lld"
    for f in lld/CMakeLists.txt lld/tools/lld/CMakeLists.txt lld/tools/lld/lld.cpp; do
      rm -f "$WORK/src/$f"
      cp "$PWD/$f" "$WORK/src/$f"
      chmod u+w "$WORK/src/$f"
    done
    python3 - "$WORK/src/lld" <<'PYEOF'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
cm = (root / "CMakeLists.txt").read_text()
for sub in ("COFF", "ELF", "MachO", "MinGW"):
    cm = cm.replace(f"add_subdirectory({sub})", f"# add_subdirectory({sub})")
(root / "CMakeLists.txt").write_text(cm)

tcm = (root / "tools/lld/CMakeLists.txt").read_text()
for lib in ("lldCOFF", "lldELF", "lldMachO", "lldMinGW"):
    tcm = tcm.replace(f"  {lib}\n", "")
(root / "tools/lld/CMakeLists.txt").write_text(tcm)

cpp = (root / "tools/lld/lld.cpp").read_text()
for drv in ("coff", "elf", "mingw", "macho"):
    cpp = cpp.replace(f"LLD_HAS_DRIVER({drv})\n", "")
cpp = cpp.replace("LLD_ALL_DRIVERS", "{{lld::Wasm, &lld::wasm::link}}")
(root / "tools/lld/lld.cpp").write_text(cpp)
PYEOF

    for mode in cc c++ ld ar ranlib nm strip objdump readelf; do
      cat > "$WORK/tc/$mode" <<EOF
#!${pkgs.runtimeShell}
export REKERNEL_KIT="${sysroot}"
export REKERNEL_CXX_SYSROOT="${libcxx}"
export REKERNEL_WASM_CLANG="${clangBin}"
export REKERNEL_WASM_LD="${wasmLdBin}"
export REKERNEL_LLVM_BIN="${llvmBin}"
export REKERNEL_LINK_MODE="\''${REKERNEL_LINK_MODE:-${linkMode}}"
exec "${driver}/bin/rekernel-toolchain" "$mode" "\$@"
EOF
      chmod +x "$WORK/tc/$mode"
    done

    cmake -G Ninja -S "$WORK/src/llvm" -B "$WORK/build" \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_SYSTEM_NAME=Linux \
      -DCMAKE_SYSTEM_PROCESSOR=wasm64 \
      -DCMAKE_CROSSCOMPILING=ON \
      -DCMAKE_SKIP_RPATH=ON \
      -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON \
      -DCMAKE_C_COMPILER="$WORK/tc/cc" \
      -DCMAKE_CXX_COMPILER="$WORK/tc/c++" \
      -DCMAKE_AR="$WORK/tc/ar" \
      -DCMAKE_RANLIB="$WORK/tc/ranlib" \
      -DCMAKE_LINKER="$WORK/tc/ld" \
      -DCMAKE_C_FLAGS_RELEASE="${optFlag} -DNDEBUG" \
      -DCMAKE_CXX_FLAGS_RELEASE="${optFlag} -DNDEBUG" \
      -DCMAKE_C_FLAGS="${optFlag} -ffunction-sections -fdata-sections" \
      -DCMAKE_CXX_FLAGS="${optFlag} -ffunction-sections -fdata-sections -fno-exceptions -fno-rtti -DCLANG_BUILD_STATIC" \
      -DCMAKE_INSTALL_PREFIX="$out" \
      -DLLVM_HOST_TRIPLE=wasm64-unknown-linux-musl \
      -DLLVM_DEFAULT_TARGET_TRIPLE=wasm64-unknown-unknown \
      -DLLVM_TARGETS_TO_BUILD=WebAssembly \
      -DLLVM_ENABLE_PROJECTS="clang;lld" \
      -DLLVM_TABLEGEN="${tblgenBin}/llvm-tblgen" \
      -DCLANG_TABLEGEN="${tblgenBin}/clang-tblgen" \
      -DLLVM_TOOL_LLVM_DRIVER_BUILD=ON \
      -DLLVM_ENABLE_THREADS=ON \
      -DLLVM_ENABLE_PIC=ON \
      -DLLVM_ENABLE_RTTI=OFF \
      -DLLVM_ENABLE_EH=OFF \
      -DLLVM_ENABLE_ZLIB=OFF \
      -DLLVM_ENABLE_ZSTD=OFF \
      -DLLVM_ENABLE_LIBXML2=OFF \
      -DLLVM_ENABLE_LIBEDIT=OFF \
      -DLLVM_ENABLE_BACKTRACES=OFF \
      -DLLVM_ENABLE_CRASH_OVERRIDES=OFF \
      -DLLVM_ENABLE_PLUGINS=OFF \
      -DLLVM_INCLUDE_TESTS=OFF \
      -DLLVM_INCLUDE_BENCHMARKS=OFF \
      -DLLVM_INCLUDE_EXAMPLES=OFF \
      -DLLVM_INCLUDE_DOCS=OFF \
      -DLLVM_INCLUDE_UTILS=OFF \
      -DLLVM_BUILD_UTILS=OFF \
      -DLLVM_BUILD_LLVM_DYLIB=OFF \
      -DLLVM_LINK_LLVM_DYLIB=OFF \
      -DLLVM_TOOL_REMARKS_SHLIB_BUILD=OFF \
      -DLLVM_TOOL_LLVM_SHLIB_BUILD=OFF \
      -DCLANG_ENABLE_ARCMT=OFF \
      -DCLANG_ENABLE_STATIC_ANALYZER=OFF \
      -DCLANG_ENABLE_OBJC_REWRITER=OFF \
      -DCLANG_INCLUDE_TESTS=OFF \
      -DCLANG_INCLUDE_DOCS=OFF \
      -DCLANG_TOOL_CLANG_CHECK_BUILD=OFF \
      -DCLANG_TOOL_CLANG_DIFF_BUILD=OFF \
      -DCLANG_TOOL_CLANG_EXTDEF_MAPPING_BUILD=OFF \
      -DCLANG_TOOL_CLANG_FORMAT_BUILD=OFF \
      -DCLANG_TOOL_CLANG_FUZZER_BUILD=OFF \
      -DCLANG_TOOL_CLANG_IMPORT_TEST_BUILD=OFF \
      -DCLANG_TOOL_CLANG_INSTALLAPI_BUILD=OFF \
      -DCLANG_TOOL_CLANG_LINKER_WRAPPER_BUILD=OFF \
      -DCLANG_TOOL_CLANG_NVLINK_WRAPPER_BUILD=OFF \
      -DCLANG_TOOL_CLANG_OFFLOAD_BUNDLER_BUILD=OFF \
      -DCLANG_TOOL_CLANG_REFACTOR_BUILD=OFF \
      -DCLANG_TOOL_CLANG_REPL_BUILD=OFF \
      -DCLANG_TOOL_CLANG_SCAN_DEPS_BUILD=OFF \
      -DCLANG_TOOL_CLANG_SHLIB_BUILD=OFF \
      -DCLANG_TOOL_DIAGTOOL_BUILD=OFF \
      -DCLANG_TOOL_LIBCLANG_BUILD=OFF \
      -DCLANG_TOOL_C_INDEX_TEST_BUILD=OFF \
      -DLLVM_TOOL_OPT_BUILD=OFF \
      -DLLVM_TOOL_LLC_BUILD=OFF \
      -DLLVM_TOOL_LLI_BUILD=OFF \
      -DLLVM_TOOL_BUGPOINT_BUILD=OFF \
      -DLLVM_TOOL_DSYMUTIL_BUILD=OFF \
      -DLLVM_TOOL_LTO_BUILD=OFF \
      -DLLVM_TOOL_LLVM_AS_BUILD=OFF \
      -DLLVM_TOOL_LLVM_BCANALYZER_BUILD=OFF \
      -DLLVM_TOOL_LLVM_CAT_BUILD=OFF \
      -DLLVM_TOOL_LLVM_CFI_VERIFY_BUILD=OFF \
      -DLLVM_TOOL_LLVM_CGDATA_BUILD=OFF \
      -DLLVM_TOOL_LLVM_COV_BUILD=OFF \
      -DLLVM_TOOL_LLVM_CVTRES_BUILD=OFF \
      -DLLVM_TOOL_LLVM_CXXDUMP_BUILD=OFF \
      -DLLVM_TOOL_LLVM_CXXFILT_BUILD=OFF \
      -DLLVM_TOOL_LLVM_CXXMAP_BUILD=OFF \
      -DLLVM_TOOL_LLVM_DEBUGINFO_ANALYZER_BUILD=OFF \
      -DLLVM_TOOL_LLVM_DEBUGINFOD_BUILD=OFF \
      -DLLVM_TOOL_LLVM_DEBUGINFOD_FIND_BUILD=OFF \
      -DLLVM_TOOL_LLVM_DIFF_BUILD=OFF \
      -DLLVM_TOOL_LLVM_DIS_BUILD=OFF \
      -DLLVM_TOOL_LLVM_DWARFDUMP_BUILD=OFF \
      -DLLVM_TOOL_LLVM_DWP_BUILD=OFF \
      -DLLVM_TOOL_LLVM_EXEGESIS_BUILD=OFF \
      -DLLVM_TOOL_LLVM_EXTRACT_BUILD=OFF \
      -DLLVM_TOOL_LLVM_GSYMUTIL_BUILD=OFF \
      -DLLVM_TOOL_LLVM_IFS_BUILD=OFF \
      -DLLVM_TOOL_LLVM_IR2VEC_BUILD=OFF \
      -DLLVM_TOOL_LLVM_JITLINK_BUILD=OFF \
      -DLLVM_TOOL_LLVM_LIBTOOL_DARWIN_BUILD=OFF \
      -DLLVM_TOOL_LLVM_LINK_BUILD=OFF \
      -DLLVM_TOOL_LLVM_LIPO_BUILD=OFF \
      -DLLVM_TOOL_LLVM_LTO_BUILD=OFF \
      -DLLVM_TOOL_LLVM_LTO2_BUILD=OFF \
      -DLLVM_TOOL_LLVM_MC_BUILD=OFF \
      -DLLVM_TOOL_LLVM_MCA_BUILD=OFF \
      -DLLVM_TOOL_LLVM_ML_BUILD=OFF \
      -DLLVM_TOOL_LLVM_MODEXTRACT_BUILD=OFF \
      -DLLVM_TOOL_LLVM_MT_BUILD=OFF \
      -DLLVM_TOOL_LLVM_OFFLOAD_BINARY_BUILD=OFF \
      -DLLVM_TOOL_LLVM_OFFLOAD_WRAPPER_BUILD=OFF \
      -DLLVM_TOOL_LLVM_OPT_REPORT_BUILD=OFF \
      -DLLVM_TOOL_LLVM_PDBUTIL_BUILD=OFF \
      -DLLVM_TOOL_LLVM_PROFDATA_BUILD=OFF \
      -DLLVM_TOOL_LLVM_PROFGEN_BUILD=OFF \
      -DLLVM_TOOL_LLVM_RC_BUILD=OFF \
      -DLLVM_TOOL_LLVM_READTAPI_BUILD=OFF \
      -DLLVM_TOOL_LLVM_REDUCE_BUILD=OFF \
      -DLLVM_TOOL_LLVM_REMARKUTIL_BUILD=OFF \
      -DLLVM_TOOL_LLVM_RTDYLD_BUILD=OFF \
      -DLLVM_TOOL_LLVM_SIM_BUILD=OFF \
      -DLLVM_TOOL_LLVM_SPLIT_BUILD=OFF \
      -DLLVM_TOOL_LLVM_STRESS_BUILD=OFF \
      -DLLVM_TOOL_LLVM_SYMBOLIZER_BUILD=OFF \
      -DLLVM_TOOL_LLVM_TLI_CHECKER_BUILD=OFF \
      -DLLVM_TOOL_LLVM_UNDNAME_BUILD=OFF \
      -DLLVM_TOOL_LLVM_XRAY_BUILD=OFF \
      -DLLVM_TOOL_REDUCE_CHUNK_LIST_BUILD=OFF \
      -DLLVM_TOOL_SANCOV_BUILD=OFF \
      -DLLVM_TOOL_SANSTATS_BUILD=OFF \
      -DLLVM_TOOL_VERIFY_USELISTORDER_BUILD=OFF \
      -DLLVM_TOOL_VFABI_DEMANGLE_FUZZER_BUILD=OFF \
      -DLLVM_TOOL_LLVM_C_TEST_BUILD=OFF \
      -DHAVE_POSIX_SPAWN=1 \
      -DHAVE_SIGALTSTACK=0

    ninja -C "$WORK/build" -j"$NIX_BUILD_CORES" llvm-driver clang-resource-headers \
      ${pkgs.lib.optionalString buildDevLibs "LLVMLibDriver LLVMDlltoolDriver LLVMLTO"}

    mkdir -p "$out/libexec/llvm" "$out/lib/clang/${llvmMajor}" "$out/bin"
    ${if linkMode == "relocatable" || linkMode == "pic-fork-window" then ''
      # Relocatable `.o` for `rekernel seal` wasm2c fusion: preserve Wasm linking
      # custom section (do NOT strip-all) and expose wasm-ld/lld via llvm-driver.
      cp "$WORK/build/bin/llvm" "$out/libexec/llvm/llvm"
      chmod 0755 "$out/libexec/llvm/llvm"
      for t in clang clang++ wasm-ld lld llvm-ar llvm-ranlib llvm-nm llvm-strip llvm-objcopy llvm-objdump llvm-readobj llvm-readelf llvm-size; do
        ln -sf llvm "$out/libexec/llvm/$t"
      done
      for t in wasm-ld lld llvm-ar llvm-ranlib llvm-nm llvm-strip llvm-objcopy llvm-objdump llvm-readobj llvm-readelf llvm-size; do
        ln -sf ../libexec/llvm/llvm "$out/bin/$t"
      done
    '' else ''
      "${llvmBin}/llvm-strip" --strip-all -o "$out/libexec/llvm/llvm" "$WORK/build/bin/llvm"
      chmod 0755 "$out/libexec/llvm/llvm"

      # Build a standalone `pic-mmu` `lld-mmu` (`wasm-ld`/`lld`) so linking huge binaries
      # (e.g. debug `-g` builds or 30+ MiB servers) gets full 4 GiB virtual memory and
      # never hits NOMMU contiguous page-order limits, while `clang`/`clang++` stays in
      # fast `pic` mode (~2.3x native compile speed).
      cat > "$WORK/wasm_ld_main.cpp" <<'CEOF'
#include <lld/Common/Driver.h>
#include <llvm/Support/InitLLVM.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/ADT/ArrayRef.h>

LLD_HAS_DRIVER(wasm)

int main(int argc, char **argv) {
  llvm::InitLLVM X(argc, argv);
  llvm::ArrayRef<const char *> args(argv, argv + argc);
  auto res = lld::lldMain(args, llvm::outs(), llvm::errs(),
                          {{lld::Wasm, &lld::wasm::link}});
  return res.retCode;
}
CEOF
      REKERNEL_LINK_MODE=pic-mmu "$WORK/tc/c++" -O2 -std=c++17 -fno-exceptions -fno-rtti -DNDEBUG \
        -I"$WORK/src/llvm/include" -I"$WORK/build/include" \
        -I"$WORK/src/lld/include" -I"$WORK/build/tools/lld/include" \
        -c "$WORK/wasm_ld_main.cpp" -o "$WORK/wasm_ld_main.o"
      REKERNEL_LINK_MODE=pic-mmu "$WORK/tc/c++" -Wl,--gc-sections \
        "$WORK/wasm_ld_main.o" \
        "$WORK/build/lib/liblldWasm.a" \
        "$WORK/build/lib/liblldCommon.a" \
        "$WORK/build/lib/"libLLVM*.a \
        -o "$WORK/lld-mmu.raw"
      "${llvmBin}/llvm-strip" --strip-all -o "$out/libexec/llvm/lld-mmu" "$WORK/lld-mmu.raw"
      chmod 0755 "$out/libexec/llvm/lld-mmu"
      grep -a -q "rekernel.mmu" "$out/libexec/llvm/lld-mmu" || {
        echo "error: lld-mmu is missing rekernel.mmu software-MMU instrumentation" >&2
        exit 1
      }

      for t in clang clang++ llvm-ar llvm-ranlib llvm-nm llvm-strip llvm-objcopy llvm-objdump llvm-readobj llvm-readelf llvm-size; do
        ln -sf llvm "$out/libexec/llvm/$t"
      done
      for t in wasm-ld lld; do
        ln -sf lld-mmu "$out/libexec/llvm/$t"
        ln -sf ../libexec/llvm/lld-mmu "$out/bin/$t"
      done
      for t in llvm-ar llvm-ranlib llvm-nm llvm-strip llvm-objcopy llvm-objdump llvm-readobj llvm-readelf llvm-size; do
        ln -sf ../libexec/llvm/llvm "$out/bin/$t"
      done
    ''}
    cp -a "$WORK/build/lib/clang/${llvmMajor}/." "$out/lib/clang/${llvmMajor}/"

    ${pkgs.lib.optionalString buildDevLibs ''
      mkdir -p "$dev/lib" "$dev/include"
      cp -rL "$WORK/build/lib/"lib*.a "$dev/lib/"
      cp -rL "$WORK/src/llvm/include/llvm" "$WORK/src/llvm/include/llvm-c" "$dev/include/"
      cp -rL "$WORK/build/include/llvm" "$dev/include/"
      cp -rL "$WORK/src/clang/include/clang" "$WORK/src/clang/include/clang-c" "$dev/include/"
      cp -rL "$WORK/build/tools/clang/include/clang" "$dev/include/"
      cp -rL "$WORK/src/lld/include/lld" "$dev/include/"
      cp -rL "$WORK/build/tools/lld/include/lld" "$dev/include/"
    ''}

    runHook postBuild
  '';

  installPhase = "true";
}
