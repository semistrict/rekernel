// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What the guest's own code knows of its image. `rekernel seal` writes that down as C (src/image_source.zig).
#ifndef REKERNEL_GUEST_IMAGE_H
#define REKERNEL_GUEST_IMAGE_H

#include <stddef.h>

struct rk_image {
	const char *name;
	size_t page_size;		/* of the kernel */
	const char *const *environment; /* before what the host adds to it */
	char **command;			/* what runs unless the host says otherwise, or NULL */
};
extern const struct rk_image rk_image;

/*
 * What PID 1 does after entry.c: it is the program that is linked to the kernel (program.c), or runs those from files
 * (init.c).
 */

/* Whether @command is a program. If not, it is the first of the arguments for the image's own command. */
int rk_finds(const char *command);

/* Runs a command, and returns its status. */
int rk_run(char **argv);

#endif
