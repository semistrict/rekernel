#!/usr/bin/env bash
# Build OUT/guest: a real guest kernel whose programs run in host-MMU windows (host.c). Linux only.
#
#   build.sh OUT NAME=PROGRAM[@GUEST_PATH]...    e.g. build.sh /tmp/out mmu=unkernel/test/programs/mmu.c
#
#   PROGRAM is a .c file, or a program linked with REKERNEL_LINK_MODE=pic-fork-window. GUEST_PATH: /bin/NAME
#   ASSETS="HOST_PATH:GUEST_PATH..."   more files and directories for the guest
#   REKERNEL_KIT, REKERNEL_PROGRAM_KIT   nix build .#kernelKit .#programSysroot
#   REKERNEL_WASM_CLANG, REKERNEL_WASM_LD, REKERNEL_LLVM_BIN   LLVM 22, with the lld that `nix build .#kernelKit` patches
#   WASM2C   the wasm2c of wabt/   KERNEL_WASM   a kernel linked before   SEGUE=1   windows through %gs
#   OPT="-O2 -march=native"   LINK=--ld-path=...
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
rekernel="$repo/zig-out/bin/rekernel"
out="$1"; shift
mkdir -p "$out/bin" "$out/obj"
out="$(cd "$out" && pwd)"
opt="${OPT:--O2 -march=native}"

# The guest's file of a program holds only the name of the code that is linked into the host.
stub() { # NAME FILE
	python3 -c 'import sys
name = sys.argv[1].encode() + b"\0"
tag = b"\x08dylink.0"
size = len(tag) + len(name)
sys.stdout.buffer.write(b"\0asm\1\0\0\0\0" + bytes([size]) + tag + name)' "$1" >"$2"
	chmod +x "$2"
}
translate() { # MODULE SHARDS WASM: only what changed
	mkdir -p "$out/$1"
	cmp -s "$3" "$out/$1/of.wasm" && return
	rm -f "$out/$1"/*
	"$WASM2C" --enable-threads --no-debug-names "--module-name=$1" "--num-outputs=$2" "$3" -o "$out/$1/$1.c"
	if [ "$1" != uk ] && [ "${FORCE_READS:-1}" = 1 ]; then
		# A read whose value nothing uses still has to fault. wasm2c lets the C compiler drop it from a shared memory.
		perl -0pi -e 's/(#define FORCE_READ_INT\(var\))\n/$1 __asm__("" :: "r"(var))\n/; s/(#define FORCE_READ_FLOAT\(var\))\n/$1 __asm__("" :: "x"(var))\n/;
			s/(t1 result; *\\\n *wasm_rt_memcpy\(&result, MEM_ADDR_MEMOP\(mem, addr\), sizeof\(t1\)\); *\\\n) *return \(t3\)\(t2\)result; *\\\n/$1 t3 ret = (t3)(t2)result; force_read(ret); return ret; \\\n/' "$out/$1"/*.[ch]
	fi
	cp "$3" "$out/$1/of.wasm"
}

names=() generated=() assets=()
for asset in ${ASSETS:-}; do assets+=(--asset "$asset"); done
for program in "$@"; do
	name="${program%%=*}" source="${program#*=}" path="/bin/${program%%=*}"
	[[ "$source" != *@* ]] || { path="${source#*@}" source="${source%%@*}"; }
	names+=("$name")
	if [[ "$source" == *.c ]]; then
		REKERNEL_LINK_MODE=pic-fork-window REKERNEL_KIT="$REKERNEL_PROGRAM_KIT" \
			"$rekernel" _toolchain cc -O2 "$source" -o "$out/bin/$name.wasm" &
	else
		cp "$source" "$out/bin/$name.wasm"
	fi
	stub "$name" "$out/bin/$name"
	generated+=("$out/bin/$name.wasm:$out/$name")
	assets+=(--asset "$out/bin/$name:$path")
done
"$rekernel" seal --target web --kit "$REKERNEL_KIT" --app "init=$repo/unkernel/test/programs/init.c" --cmd init \
	"${assets[@]}" --mem "${GUEST_MEM:-1024}" -o "$out/kernel.wasm"
wait
for name in "${names[@]}"; do
	size=$(stat -c %s "$out/bin/$name.wasm")
	translate "$name" $((size / 400000 + 1)) "$out/bin/$name.wasm" &
done
# Its initramfs apart, so that a new program does not compile the kernel again.
python3 "$here/initrd.py" "$out/kernel.wasm" "$out/kernel-code.wasm" "$out/initrd"
translate uk 48 "$out/kernel-code.wasm"
wait
python3 "$here/gen.py" "$out/programs.c.new" "$out/uk" "$here/host.c" "${generated[@]}"
cmp -s "$out/programs.c.new" "$out/programs.c" || cp "$out/programs.c.new" "$out/programs.c"

flags="$opt -fomit-frame-pointer -fno-math-errno -w -I$out/uk -I$repo/wabt/wasm2c -I$repo/wabt/third_party/simde -I$here
 -D_GNU_SOURCE -DWASM_RT_TRAP_HANDLER=host_trap -DWASM_SMP=1 -DWASM_RT_FAST_SHARED_MEM=1 -DWASM_RT_MEM64_GUARD_PAGES=1
 -DWASM_RT_MEM64_VIRTUAL_GUARD=1 -DWASM_RT_FIXED_MEMORY_SIZE=1 -DWASM_RT_SKIP_SIGNAL_RECOVERY=1
 -DWASM_RT_NONCONFORMING_UNCHECKED_STACK_EXHAUSTION=1 -D_DYNAMIC_STACK_SIZE_SOURCE=1"
kernel_flags="-DWASM_RT_SINGLE_GLOBAL_MEM_BASE=1"
program_flags="" # also for the runtime
if [ "${SEGUE:-0}" = 1 ]; then
	program_flags="-DWASM_RT_ALLOW_SEGUE=1 -DWASM_RT_SEGUE_FREE_SEGMENT=1 -mfsgsbase"
fi
cc="${CC:-clang}"
{
	echo "all: $out/guest"
	objects=()
	rule() { # SOURCE FLAGS
		local object="$out/obj/$(basename "$1" .c).o"
		objects+=("$object")
		printf '%s: %s\n\t%s %s %s -c %s -o %s\n' "$object" "$1" "$cc" "$(echo $flags)" "$2" "$1" "$object"
	}
	for f in "$out"/uk/uk_*.c; do
		rule "$f" "$kernel_flags"
	done
	for f in "$here/host.c" "$out/programs.c" "$repo"/wabt/wasm2c/wasm-rt-{impl,mem-impl,exceptions-impl}.c; do
		rule "$f" "$kernel_flags $program_flags"
	done
	for name in "${names[@]}"; do
		for f in "$out/$name/$name"_*.c "$out/$name/$name.c"; do
			[ ! -e "$f" ] || rule "$f" "$program_flags"
		done
	done
	printf '%s: %s\n\t%s %s -o $@ $^ -lpthread -lm\n' "$out/guest" "${objects[*]}" "$cc" "${LINK:-}"
	echo "$out/obj/host.o $out/obj/programs.o: $here/host.h $here/../hostmmu.h $here/../swap.h $out/uk/uk.h"
} >"$out/Makefile"
echo "$flags|$kernel_flags|$program_flags|$cc" >"$out/flags.new"
cmp -s "$out/flags.new" "$out/flags" || { rm -f "$out"/obj/*.o; cp "$out/flags.new" "$out/flags"; }
make -s -k -j "$(nproc)" -f "$out/Makefile"
ls -la "$out/guest"
