// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
#ifndef REKERNEL_GUEST_PROGRAM_H
#define REKERNEL_GUEST_PROGRAM_H

/* The program that is linked to the kernel (src/image_source.zig). */
struct rk_program {
	const char *path, *name;
	int (*main)(int argc, char **argv, char **envp); /* its constructors, and then its main() */
};
extern const struct rk_program rk_program;

#endif
