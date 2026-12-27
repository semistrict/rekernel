// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// PID 1 of an image with a program that is linked to its kernel: that program, called as a function.

#include "program.h"

#include <signal.h>
#include <string.h>
#include <unistd.h>

#include "image.h"
#include "kw_unikernel.h"

extern char **environ;

int rk_finds(const char *command)
{
	const char *slash = strrchr(command, '/');

	return !strcmp(command, rk_program.path) || !strcmp(slash ? slash + 1 : command, rk_program.name);
}

static void end(int sig)
{
	_exit(128 + sig);
}

int rk_run(char **argv)
{
	int argc = 0;

	while (argv[argc])
		argc++;
	/* How the host asks it to end. As PID 1, it would not notice unless it has a handler. */
	(void)signal(SIGTERM, end);
	kw_uk_power_ready();
	return rk_program.main(argc, argv, environ);
}
