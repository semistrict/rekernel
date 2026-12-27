// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// embedded [trap]: the program of an image that is a library in another program (embed.c). It is as new each time that
// this boots it, and has threads. With "trap" one of them traps, while the others wait for ever.
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

enum { THREADS = 8 };

static int runs;
static atomic_int turns;

static void *takes_turns(void *number)
{
	for (int turn = (int)(long)number; turn < THREADS * 100; turn += THREADS) {
		while (atomic_load(&turns) != turn)
			usleep(10);
		atomic_store(&turns, turn + 1);
	}
	return NULL;
}

static void *traps(void *number)
{
	if (number)
		pause();
	usleep(10000);
	__builtin_trap();
}

static int run_threads(void *(*run)(void *))
{
	pthread_t threads[THREADS];

	for (long i = 0; i < THREADS; i++)
		if (pthread_create(&threads[i], NULL, run, (void *)i))
			return 0;
	for (int i = 0; i < THREADS; i++)
		pthread_join(threads[i], NULL);
	return 1;
}

int main(int argc, char **argv)
{
	if (++runs != 1 || turns != 0) {
		printf("run %d, turn %d\n", runs, turns);
		return 1;
	}
	if (argc > 1 && strcmp(argv[1], "trap") == 0)
		return run_threads(traps) + 2;
	return !run_threads(takes_turns) || turns != THREADS * 100;
}
