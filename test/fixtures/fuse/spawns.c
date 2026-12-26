// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Starts itself again by posix_spawn(), without any fork() that it could be known by.
#include <spawn.h>
#include <stdlib.h>
#include <sys/wait.h>

#include "report.h"

int main(int argc, char **argv, char **envp)
{
	char *again[] = { argv[0], "child", NULL };
	pid_t child;
	int status;

	if (argc > 1)
		return getenv("PATH") ? 7 : 1;
	return report(posix_spawn(&child, argv[0], NULL, NULL, again, envp) == 0 &&
		      waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 7);
}
