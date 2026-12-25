#!/usr/bin/env bash
# Compiles and times prog's two builds. The generated C is in $GEN (default: out, made by build.sh).
set -euo pipefail
cd "$(dirname "$0")"
gen=${GEN:-out} rt=../../../wabt/wasm2c out=${OUT:-/tmp}
# The flags of src/native.zig for SMP images, without the last one in the window build.
flags=(-O2 -w -pthread -I. -I"$rt" -I"$gen" -I../../../wabt/third_party/simde -DWASM_RT_SKIP_SIGNAL_RECOVERY=1 -DWASM_RT_FAST_SHARED_MEM=1
  -DWASM_RT_MEM64_GUARD_PAGES=1 -DWASM_RT_MEM64_VIRTUAL_GUARD=1 -DWASM_RT_FIXED_MEMORY_SIZE=1 -DWASM_RT_NONCONFORMING_UNCHECKED_STACK_EXHAUSTION=1)
if [ "$(uname -sm)" = "Linux x86_64" ]; then
  flags+=(-march=native -mfsgsbase -DWASM_RT_ALLOW_SEGUE=1 -DWASM_RT_SEGUE_FREE_SEGMENT=1)
else
  flags+=(-mcpu=native)
fi
src=(host.c "$gen/prog.c" "$rt/wasm-rt-impl.c" "$rt/wasm-rt-mem-impl.c")
clang "${flags[@]}" -DWASM_RT_SINGLE_GLOBAL_MEM_BASE=1 "${src[@]}" -o "$out/prog-today" -lm
clang "${flags[@]}" -DWINDOW "${src[@]}" -o "$out/prog-window" -lm
for _ in 1 2; do
  "$out/prog-today"
  "$out/prog-window"
  "$out/prog-window" ramp
done
