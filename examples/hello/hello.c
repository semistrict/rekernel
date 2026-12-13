// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors

#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char **argv) {
    const char *who = getenv("GREET_WHO");
    if (!who || !*who) who = (argc > 1) ? argv[1] : "rekernel";
    printf("Hello from pure-Wasm64 SMP Linux 7.3 unikernel, %s! (pid=%d)\n", who, getpid());
    return 0;
}
