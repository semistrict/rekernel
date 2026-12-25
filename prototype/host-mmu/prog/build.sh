#!/usr/bin/env bash
# In a hotbed workspace: prog.c -> wasm64 with a shared memory -> C, by our wasm2c. Output: prog/out.
set -euo pipefail
cd "$(dirname "$0")"
root=$(cd ../../.. && pwd)
mkdir -p out
b=/work/kit/wabt-build
cmake -S "$root/wabt" -B $b -G Ninja -DBUILD_TESTS=OFF -DCMAKE_BUILD_TYPE=Release >/dev/null 2>&1
ninja -C $b wasm2c | tail -1
clang --target=wasm64 -O2 -matomics -mbulk-memory -nostdlib -c prog.c -o /tmp/prog.o
wasm-ld -mwasm64 --no-entry --import-memory --shared-memory --initial-memory=4294967296 --max-memory=4294967296 \
  -z stack-size=1048576 --export=__stack_pointer /tmp/prog.o -o out/prog.wasm
$b/wasm2c --enable-threads -n prog out/prog.wasm -o out/prog.c
ls -la out
