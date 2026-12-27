// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Prints what is different each time unless the host replays it: the time, random numbers, how long things take, and
// in what order threads get a lock.
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/random.h>
#include <time.h>
#include <unistd.h>

enum { THREADS = 4, TURNS = 40 };

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static char order[THREADS * TURNS + 1];
static int turns;

static void *take_turns(void *name)
{
	for (int turn = 0; turn < TURNS; turn++) {
		for (volatile int work = 0; work < 20000 + 1000 * turn; work++)
			;
		pthread_mutex_lock(&lock);
		order[turns++] = *(char *)name;
		pthread_mutex_unlock(&lock);
		if (turn % 8 == 7)
			usleep(100);
	}
	return NULL;
}

static void print_time(const char *what, clockid_t clock)
{
	struct timespec now;

	clock_gettime(clock, &now);
	printf("%s %lld.%09ld\n", what, (long long)now.tv_sec, now.tv_nsec);
}

int main(void)
{
	pthread_t threads[THREADS];
	char names[THREADS];
	uint64_t random[2];

	print_time("date", CLOCK_REALTIME);
	if (getrandom(random, sizeof(random), 0) != sizeof(random))
		return 1;
	printf("random %016llx%016llx\n", (unsigned long long)random[0], (unsigned long long)random[1]);
	for (int i = 0; i < THREADS; i++) {
		names[i] = (char)('a' + i);
		if (pthread_create(&threads[i], NULL, take_turns, &names[i]))
			return 1;
	}
	for (int i = 0; i < THREADS; i++)
		pthread_join(threads[i], NULL);
	printf("order %s\n", order);
	print_time("end", CLOCK_MONOTONIC);
	puts("PASS");
	return 0;
}
