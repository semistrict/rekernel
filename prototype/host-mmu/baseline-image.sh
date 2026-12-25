#!/usr/bin/env bash
# In a hotbed workspace: one of today's native images around pingpong.c, then its numbers.
# /work/kit/pingpong.wasm was linked elsewhere, as this needs the project's patched wasm-ld:
#   rekernel seal --kit KIT --app pingpong=pingpong.c --entrypoint /usr/bin/pingpong --mem 256 -o pingpong.wasm
set -euo pipefail
cd "$(dirname "$0")/../.."
[ -x zig-out/bin/rekernel ] || zig build -Doptimize=ReleaseSafe
if [ ! -x /work/kit/pingpong-image ]; then
  time zig-out/bin/rekernel seal --kernel /work/kit/pingpong.wasm --wasm2c /work/kit/wabt-build/wasm2c --mem 256 \
    --opt O2 -o /work/kit/pingpong-image
fi
# The image reserves its whole address range as accounted shared memory, which Linux refuses in a VM
# whose RAM and swap are smaller than the range.
sudo sysctl -qw vm.overcommit_memory=1
# This kit's kernel sometimes never exits after its program has: a CPU keeps polling while idle.
for _ in 1 2; do timeout 20 /work/kit/pingpong-image --cpus 4 || true; done
clang -O2 -pthread -o /tmp/pingpong prototype/host-mmu/pingpong.c && echo "native, without a guest kernel:" && /tmp/pingpong
clang -O2 -pthread -mfsgsbase -o /tmp/switch prototype/host-mmu/switch.c && /tmp/switch && /tmp/switch
