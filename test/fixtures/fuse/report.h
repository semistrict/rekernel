// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Says whether the program is part of the kernel, where the image's command is process 1, or has an address space
// of its own, where that is guest/init.c.
#include <stdio.h>
#include <unistd.h>

static int report(int passed)
{
	printf("%s %s\n", passed ? "PASS" : "FAIL", getpid() == 1 ? "fused" : "separate");
	return !passed;
}
