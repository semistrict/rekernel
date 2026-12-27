// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Where the kernel calls its image, as PID 1. This gets the C library going, as the start files of a program do, then
// the disks and the network, and runs the command.

#define _GNU_SOURCE
#include <elf.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/random.h>
#include <unistd.h>

#include "disks.h"
#include "image.h"
#include "kw_unikernel.h"
#include "net.h"

/* The C library's, and what the linker made of its constructors. */
extern void __init_libc(char **envp, char *name);
extern void __uk_run_user_ctors(void);
extern void __wasm_init_tls(void *memory);
extern long kw_sys_getrandom(long buf, long size, long flags);

/* musl's cancellation compares a program counter with these, and Wasm has none. */
__attribute__((weak)) const char __cp_begin[1];
__attribute__((weak)) const char __cp_end[1];
__attribute__((weak)) const char __cp_cancel[1];

/* What the kernel would leave on the stack of a program from a file. */
struct start {
	unsigned char random[16];
	Elf64_Phdr tls;
	size_t auxv[2 * 6];
	char *environment[]; /* and with it the auxiliary vector, right behind */
};

static void *get_memory(size_t size)
{
	void *memory = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);

	return memory == MAP_FAILED ? NULL : memory;
}

/*
 * musl gives each thread a copy of the program's TLS segment, which it finds in the program headers. There are none, so
 * this makes that one, with a copy of the segment that wasm-ld's function fills in. Only for one that is aligned does
 * musl put the copies where the kernel has the threads look for them (kw_uk_tls_store()).
 */
static int describe_tls(Elf64_Phdr *header)
{
	const size_t size = __builtin_wasm_tls_size(), align = __builtin_wasm_tls_align();
	char *segment;

	if (!size)
		return 0;
	segment = get_memory(size + align);
	if (!segment)
		return -1;
	segment += -(size_t)segment & (align - 1);
	__wasm_init_tls(segment);
	*header = (Elf64_Phdr){
		.p_type = PT_TLS,
		.p_vaddr = (size_t)segment,
		.p_filesz = size,
		.p_memsz = size,
		.p_align = align,
	};
	return 0;
}

/* Puts @variable in the place of one of the same name, or behind them all. */
static size_t set_variable(char **environment, size_t count, const char *variable)
{
	const size_t name = strcspn(variable, "=") + 1;
	size_t i = 0;

	while (i < count && strncmp(environment[i], variable, name))
		i++;
	environment[i] = (char *)variable;
	return i < count ? count : count + 1;
}

static int start_libc(char **given)
{
	const char *const *own = rk_image.environment;
	size_t room = 0, count = 0;
	struct start *start;

	while (own[room])
		room++;
	for (size_t i = 0; given[i]; i++)
		room++;
	start = get_memory(sizeof(*start) + (room + 1) * sizeof(char *) + sizeof(start->auxv));
	if (!start || describe_tls(&start->tls))
		return -1;
	if (kw_sys_getrandom((long)start->random, sizeof(start->random), GRND_INSECURE) != sizeof(start->random))
		return -1;
	for (; *own; own++)
		count = set_variable(start->environment, count, *own);
	for (; *given; given++)
		count = set_variable(start->environment, count, *given);
	memcpy(&start->environment[count + 1],
	       (size_t[]){
		       AT_PAGESZ, rk_image.page_size, AT_RANDOM, (size_t)start->random, AT_PHDR, (size_t)&start->tls,
		       AT_PHENT, sizeof(start->tls), AT_PHNUM, start->tls.p_type == PT_TLS, AT_NULL, 0 },
	       sizeof(start->auxv));
	__init_libc(start->environment, (char *)rk_image.name);
	__uk_run_user_ctors();
	return 0;
}

/* A cluster has a network of its own (`rekernel cluster`), from which no gateway leads out. */
static void start_network(void)
{
	const char *address = getenv("REKERNEL_NODE_IP");

	rk_net_up(address ? address : RK_NET_ADDRESS, address ? NULL : RK_NET_GATEWAY);
}

/* What @argv says after the name of the image: a command, or arguments for the image's own. */
static char **choose_command(char **argv)
{
	if (!argv[1])
		return rk_image.command;
	if (!rk_image.command || rk_finds(argv[1]))
		return argv + 1;
	argv[0] = rk_image.command[0];
	return argv;
}

int kw_unikernel_entry(int argc, char **argv, char **envp)
{
	char **command;
	int status;

	(void)argc;
	if (start_libc(envp))
		return 126;
	if (rk_mount_disks())
		exit(126);
	start_network();
	command = choose_command(argv);
	if (!command) {
		fprintf(stderr, "%s: the image has no command of its own\n", rk_image.name);
		exit(127);
	}
	status = rk_run(command);
	fflush(NULL);
	rk_unmount_disks();
	exit(status);
}
