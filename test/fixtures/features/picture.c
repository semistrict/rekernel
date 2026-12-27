// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Draws on the screen: red to the right, green to the bottom. By writing to it, or, with an argument, in memory that is
// mapped from it (which programs do that have address spaces of their own).
#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	struct fb_var_screeninfo mode;
	struct fb_fix_screeninfo memory;
	int fd = open("/dev/fb0", O_RDWR);
	uint8_t *pixels;

	if (fd < 0 || ioctl(fd, FBIOGET_VSCREENINFO, &mode) || ioctl(fd, FBIOGET_FSCREENINFO, &memory)) {
		perror("/dev/fb0");
		return 1;
	}
	// A program in the kernel's memory would get a copy that is on no screen.
	if (argc == 1 && (mmap(NULL, memory.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0) != MAP_FAILED || errno != ENODEV)) {
		printf("the screen could be mapped\n");
		return 1;
	}
	pixels = argc > 1 ? mmap(NULL, memory.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0) : malloc(memory.smem_len);
	if (!pixels || pixels == MAP_FAILED || mode.bits_per_pixel != 32) {
		perror("pixels");
		return 1;
	}
	for (uint32_t y = 0; y < mode.yres; y++)
		for (uint32_t x = 0; x < mode.xres; x++)
			((uint32_t *)(pixels + y * memory.line_length))[x] =
				(x * 255 / (mode.xres - 1)) << 16 | (y * 255 / (mode.yres - 1)) << 8;
	if (argc == 1 && pwrite(fd, pixels, memory.smem_len, 0) != memory.smem_len) {
		perror("write");
		return 1;
	}
	printf("PASS %ux%u\n", mode.xres, mode.yres);
	fflush(stdout);
	// Until it has been seen.
	sleep(1);
	return 0;
}
