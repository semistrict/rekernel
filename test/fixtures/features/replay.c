// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Prints what is different each time unless the host replays it: the time, random numbers, how long things take, and
// in what order threads get a lock, and children, if the image's mode allows them.
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/random.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum { PLAYERS = 4, TURNS = 40 };

struct game {
	pthread_mutex_t lock;
	int turns;
	char order[PLAYERS * TURNS + 1];
};

struct player {
	struct game *game;
	char name;
};

static void *take_turns(void *argument)
{
	const struct player *player = argument;
	struct game *game = player->game;

	for (int turn = 0; turn < TURNS; turn++) {
		for (volatile int work = 0; work < 20000 + 1000 * turn; work++)
			;
		pthread_mutex_lock(&game->lock);
		game->order[game->turns++] = player->name;
		pthread_mutex_unlock(&game->lock);
		if (turn % 8 == 7)
			usleep(100);
	}
	return NULL;
}

static int play_with_threads(void)
{
	static struct game game = { .lock = PTHREAD_MUTEX_INITIALIZER };
	struct player players[PLAYERS];
	pthread_t threads[PLAYERS];

	for (int i = 0; i < PLAYERS; i++) {
		players[i] = (struct player){ &game, (char)('a' + i) };
		if (pthread_create(&threads[i], NULL, take_turns, &players[i]))
			return 0;
	}
	for (int i = 0; i < PLAYERS; i++)
		pthread_join(threads[i], NULL);
	printf("order %s\n", game.order);
	return 1;
}

static int play_with_children(void)
{
	struct game *game = mmap(NULL, sizeof(*game), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	pthread_mutexattr_t shared;
	int status;

	if (game == MAP_FAILED || pthread_mutexattr_init(&shared) ||
	    pthread_mutexattr_setpshared(&shared, PTHREAD_PROCESS_SHARED) || pthread_mutex_init(&game->lock, &shared))
		return 0;
	fflush(stdout);
	for (int i = 0; i < PLAYERS; i++) {
		pid_t child = fork();

		if (child < 0)
			return i == 0 && errno == ENOSYS;
		if (child == 0) {
			struct player player = { game, (char)('a' + i) };

			take_turns(&player);
			_exit(0);
		}
	}
	for (int i = 0; i < PLAYERS; i++)
		if (wait(&status) < 0 || status)
			return 0;
	printf("children %s\n", game->order);
	return 1;
}

static void print_time(const char *what, clockid_t clock)
{
	struct timespec now;

	clock_gettime(clock, &now);
	printf("%s %lld.%09ld\n", what, (long long)now.tv_sec, now.tv_nsec);
}

int main(void)
{
	uint64_t random[2];

	print_time("date", CLOCK_REALTIME);
	if (getrandom(random, sizeof(random), 0) != sizeof(random))
		return 1;
	printf("random %016llx%016llx\n", (unsigned long long)random[0], (unsigned long long)random[1]);
	if (!play_with_threads() || !play_with_children()) {
		perror("players");
		return 1;
	}
	print_time("end", CLOCK_MONOTONIC);
	puts("PASS");
	return 0;
}
