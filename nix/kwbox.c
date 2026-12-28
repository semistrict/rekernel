/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Copyright (C) 2026 rekernel contributors */
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>

int kw9p_main(int argc, char **argv);
int kwcmd_main(int argc, char **argv);

int main(int argc, char **argv)
{
	const char *base = argc ? strrchr(argv[0], '/') : NULL;
	base = base ? base + 1 : argc ? argv[0] : "kwbox";

	/* Any symlink name other than kwbox invokes a host command via kwcmd (vsock port 1020). */
	if (strcmp(base, "kwbox"))
		return kwcmd_main(argc, argv);

	if (argc >= 2 && !strcmp(argv[1], "9p"))
		return kw9p_main(argc - 1, argv + 1);
	if (argc >= 2 && !strcmp(argv[1], "cmd")) {
		argv[1] = "kwcmd";
		prctl(PR_SET_NAME, "kwcmd");
		return kwcmd_main(argc - 1, argv + 1);
	}
	fprintf(stderr, "usage: kwbox <9p|cmd> [ARG...]\n");
	return 2;
}
