// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// For programs that are the same in images of both modes: only in those of mode `separate` can they fork().
#include <errno.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

// What `work` returns, which a child does if there can be one.
static int in_child(int (*work)(void))
{
	int status;
	pid_t child;

	fflush(stdout);
	child = fork();
	if (child < 0 && errno == ENOSYS)
		return work();
	if (child == 0) {
		status = work();
		fflush(stdout);
		_exit(status);
	}
	if (child < 0 || waitpid(child, &status, 0) != child || !WIFEXITED(status)) {
		perror("child");
		return 1;
	}
	printf("in a child\n");
	return WEXITSTATUS(status);
}
