#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 rekernel contributors
# Automated 4-CPU SMP pic-mmu self-hosting integration test:
# Verifies in-guest C (fork CoW), C++17 native Wasm EH + fork/exec, CMake + Ninja -j4,
# Perl + Bison + Flex + M4 + GNU Make -j4, e2fsprogs (mke2fs), and Zig 0.17.1 compiling
# a wasm64-linux-musl pic-mmu binary inside rekernel itself.
set -euo pipefail

export PATH=/opt/w64/bin:/usr/bin:/bin
export HOME=/tmp
export TMPDIR=/tmp
export CC=cc
export CXX=c++
export AR=ar
export RANLIB=ranlib

cpus="$(grep -c '^processor' /proc/cpuinfo || true)"
if [ "${cpus:-0}" -ne 4 ]; then
  echo "not ok selfhost_smp_cpus (expected 4, got ${cpus:-0})"
  exit 1
fi
echo "ok selfhost_smp_cpus ($cpus)"

# 1. C compiler (cc) + pic-mmu CoW fork() isolation
mkdir -p /tmp/sh-c
cat > /tmp/sh-c/cow_fork.c <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>

static volatile int shared_val = 42;

int main(void) {
    pid_t pid = fork();
    if (pid < 0) return 2;
    if (pid == 0) {
        shared_val = 99;
        _exit(shared_val == 99 ? 0 : 3);
    }
    int status = 0;
    if (waitpid(pid, &status, 0) != pid) return 4;
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) return 5;
    if (shared_val != 42) return 6;
    printf("c_cow_fork_ok=%d\n", shared_val);
    return 0;
}
EOF
cc -O2 /tmp/sh-c/cow_fork.c -o /tmp/sh-c/cow_fork
out_c="$(/tmp/sh-c/cow_fork)"
[ "$out_c" = "c_cow_fork_ok=42" ]
echo "ok selfhost_c_cow_fork"

# 2. C++17 native Wasm EH (-fwasm-exceptions) + RAII destructors + fork()/execl()
mkdir -p /tmp/sh-cxx
cat > /tmp/sh-cxx/eh_fork.cpp <<'EOF'
#include <cstdio>
#include <stdexcept>
#include <string>
#include <sys/wait.h>
#include <unistd.h>

struct Guard {
    int *count;
    explicit Guard(int *c) : count(c) {}
    ~Guard() { (*count)++; }
};

static void trigger(int *c) {
    Guard g(c);
    throw std::runtime_error("native-wasm-eh");
}

int main() {
    int dtor = 0;
    std::string caught;
    try {
        trigger(&dtor);
    } catch (const std::exception &e) {
        caught = e.what();
    }
    if (dtor != 1 || caught != "native-wasm-eh") return 2;

    int child_dtor = 0;
    {
        Guard g(&child_dtor);
        pid_t pid = fork();
        if (pid < 0) return 3;
        if (pid == 0) {
            execl("/opt/w64/bin/true", "true", (char *)nullptr);
            _exit(127);
        }
        int status = 0;
        if (waitpid(pid, &status, 0) != pid) return 4;
        if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) return 5;
    }
    if (child_dtor != 1) return 6;
    std::printf("cxx_eh_fork_ok=%s:%d\n", caught.c_str(), dtor + child_dtor);
    return 0;
}
EOF
c++ -O2 -std=c++17 /tmp/sh-cxx/eh_fork.cpp -o /tmp/sh-cxx/eh_fork
out_cxx="$(/tmp/sh-cxx/eh_fork)"
[ "$out_cxx" = "cxx_eh_fork_ok=native-wasm-eh:2" ]
echo "ok selfhost_cxx_eh_fork"

# 3. CMake + Ninja -j4 parallel C++17 build (verifies CMAKE_SKIP_RPATH default & fork-based ninja)
mkdir -p /tmp/sh-cmake/src
cat > /tmp/sh-cmake/CMakeLists.txt <<'EOF'
cmake_minimum_required(VERSION 3.16)
project(sh_cmake LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 17)
add_library(calc STATIC src/a.cpp src/b.cpp src/c.cpp src/d.cpp)
add_executable(app src/main.cpp)
target_link_libraries(app PRIVATE calc)
EOF
for f in a b c d; do
  cat > "/tmp/sh-cmake/src/$f.cpp" <<EOF
int val_${f}() { return 10; }
EOF
done
cat > /tmp/sh-cmake/src/main.cpp <<'EOF'
#include <cstdio>
int val_a(); int val_b(); int val_c(); int val_d();
int main() { std::printf("cmake_ninja_sum=%d\n", val_a() + val_b() + val_c() + val_d()); return 0; }
EOF
cmake -G Ninja -S /tmp/sh-cmake -B /tmp/sh-cmake/build -DCMAKE_BUILD_TYPE=Release
ninja -C /tmp/sh-cmake/build -j4
out_cm="$(/tmp/sh-cmake/build/app)"
[ "$out_cm" = "cmake_ninja_sum=40" ]
echo "ok selfhost_cmake_ninja"

# 4. Perl (static XS modules) + Bison + Flex + M4 + GNU Make -j4 codegen build
mkdir -p /tmp/sh-codegen
out_perl="$(perl -MCwd -MPOSIX -MFile::Spec -e 'print "perl_ok=", POSIX::floor(3.9), "\n"')"
[ "$out_perl" = "perl_ok=3" ]

cat > /tmp/sh-codegen/expr.y <<'EOF'
%{
#include <stdio.h>
int yylex(void);
void yyerror(const char *s) { fprintf(stderr, "parse error: %s\n", s); }
int result = 0;
%}
%token NUM
%left '+'
%left '*'
%%
input: expr { result = $1; };
expr: NUM { $$ = $1; }
    | expr '+' expr { $$ = $1 + $3; }
    | expr '*' expr { $$ = $1 * $3; };
%%
EOF

cat > /tmp/sh-codegen/expr.l <<'EOF'
%{
#include "expr.tab.h"
#include <stdlib.h>
%}
%option noyywrap
%%
[0-9]+  { yylval = atoi(yytext); return NUM; }
[+*]    { return yytext[0]; }
[ \t\n] ;
%%
EOF

cat > /tmp/sh-codegen/main.c <<'EOF'
#include <stdio.h>
int yyparse(void);
extern int result;
int main(void) {
    if (yyparse() != 0) return 1;
    printf("bison_flex_result=%d\n", result);
    return 0;
}
EOF

cat > /tmp/sh-codegen/Makefile <<'EOF'
all: calc

expr.tab.c expr.tab.h &: expr.y
	bison -d -o expr.tab.c expr.y

lex.yy.c: expr.l expr.tab.h
	flex -o lex.yy.c expr.l

%.o: %.c
	cc -O2 -c $< -o $@

calc: expr.tab.o lex.yy.o main.o
	cc $^ -o $@
EOF

make -C /tmp/sh-codegen -j4
out_bf="$(echo '2 + 3 * 14' | /tmp/sh-codegen/calc)"
[ "$out_bf" = "bison_flex_result=44" ]
echo "ok selfhost_perl_bison_flex_make"

# 5. e2fsprogs (mke2fs + e2fsck) formatting and verifying a disk image inside the guest
truncate -s 4M /tmp/sh-ext4.img
mke2fs -t ext4 -L shdisk -O ^has_journal,^metadata_csum -b 4096 -F /tmp/sh-ext4.img >/dev/null
e2fsck -fn /tmp/sh-ext4.img >/dev/null
echo "ok selfhost_mke2fs"

# 6. Self-hosted Zig 0.17.1 compiling & linking a wasm64-linux-musl pic-mmu binary
zig_ver="$(zig version)"
[ "$zig_ver" = "0.17.1" ]
mkdir -p /tmp/sh-zig /tmp/zig-cache /tmp/zig-local
export ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache
export ZIG_LOCAL_CACHE_DIR=/tmp/zig-local
cat > /tmp/sh-zig/hello.zig <<'EOF'
const std = @import("std");
pub fn main(init: std.process.Init) !void {
    var buf: [256]u8 = undefined;
    var w = std.Io.File.stdout().writer(init.io, &buf);
    try w.interface.print("zig_selfhost_ok=0.17.1\n", .{});
    try w.interface.flush();
}
EOF
zig build-obj \
  -target wasm64-linux-musl \
  -mcpu mvp+atomics+bulk_memory+sign_ext+nontrapping_fptoint+mutable_globals+simd128+extended_const+exception_handling \
  -fPIC -OReleaseSafe -fstrip -lc -fno-single-threaded \
  -femit-bin=/tmp/sh-zig/hello.o /tmp/sh-zig/hello.zig
REKERNEL_LINK_MODE=pic-mmu cc /tmp/sh-zig/hello.o -o /tmp/sh-zig/hello
out_zig="$(/tmp/sh-zig/hello)"
[ "$out_zig" = "zig_selfhost_ok=0.17.1" ]
echo "ok selfhost_zig"

echo "ok selfhost_all"
