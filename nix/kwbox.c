/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Copyright (C) 2026 rekernel contributors */
#include <stdio.h>
#include <string.h>

int kw9p_main(int argc, char **argv);

int main(int argc, char **argv)
{
	if (argc >= 2 && !strcmp(argv[1], "9p"))
		return kw9p_main(argc - 1, argv + 1);
	fprintf(stderr, "usage: kwbox 9p NAME MOUNTPOINT [ro]\n");
	return 2;
}
