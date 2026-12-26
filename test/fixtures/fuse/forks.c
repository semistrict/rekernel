// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// fork(), whose child has memory of its own.
#include <sys/wait.h>

#include "report.h"

static volatile int number = 1;

int main(void)
{
	pid_t child = fork();
	int status;

	if (child == 0) {
		number += 6;
		_exit(number);
	}
	return report(child > 0 && waitpid(child, &status, 0) == child && WIFEXITED(status) &&
		      WEXITSTATUS(status) == 7 && number == 1);
}
