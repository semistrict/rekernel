// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// fork() of a program that is linked with -Wl,--wrap=fork, as large ones are that only name it.
#include <errno.h>

#include "report.h"

int main(void)
{
	pid_t child = fork();

	if (child == 0) _exit(0);
	return report(child == -1 && errno == ENOSYS);
}
