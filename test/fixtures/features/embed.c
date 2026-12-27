// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// A program with an image as a library in it (`rekernel seal --lib`): boots it twice in one process, each time
// with the arguments that it was given, and prints PASS if both ended well. While there is a VM
// there can be no other, and to ask for one does nothing to the first.

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "unkernel_w2c.h"

int main(int argc, char **argv)
{
	char cmdline[1024] = "console=hvc0 loglevel=5 --";
	kw_w2c_config_t config = { .cmdline = cmdline, .stdin_fd = -1 };

	for (int i = 1; i < argc; i++) {
		if (strlen(cmdline) + strlen(argv[i]) + 2 > sizeof(cmdline))
			return 2;
		strcat(strcat(cmdline, " "), argv[i]);
	}
	for (int boot = 1; boot <= 2; boot++) {
		kw_w2c_vm_t *vm = kw_w2c_create(&config);
		int status;

		if (!vm) {
			fprintf(stderr, "boot %d: no VM\n", boot);
			return 1;
		}
		if (kw_w2c_create(&config)) {
			fprintf(stderr, "boot %d: two VMs\n", boot);
			return 1;
		}
		kw_w2c_set_cpus(vm, 2 * boot);
		status = kw_w2c_run(vm);
		if (status != 0) {
			fprintf(stderr, "boot %d ended with %d, trap %d\n", boot, status,
				kw_w2c_last_trap(vm));
			return 1;
		}
		kw_w2c_destroy(vm);
	}
	puts("PASS");
	return 0;
}
