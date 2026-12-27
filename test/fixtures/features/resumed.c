// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// resumed SECONDS CPUS: whether an image that starts from a snapshot has what is only known when it runs: arguments, the
// environment, the time (SECONDS since 1970), its CPUS, other random numbers than each time before, a disk, on which it
// counts how often it ran, and, with PORT in the environment, connections from the host, one of which it answers.
#include <fcntl.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int answer(int port)
{
	struct sockaddr_in address = { .sin_family = AF_INET, .sin_port = htons(port) };
	int listener = socket(AF_INET, SOCK_STREAM, 0), connection;
	char question[64];
	ssize_t length;

	if (listener < 0 || bind(listener, (struct sockaddr *)&address, sizeof(address)) || listen(listener, 1))
		return 0;
	printf("listening\n");
	fflush(stdout);
	connection = accept(listener, NULL, NULL);
	length = read(connection, question, sizeof(question));
	return length > 0 && write(connection, question, length) == length && !close(connection);
}

int main(int argc, char **argv)
{
	const char *word = getenv("WORD"), *disk = getenv("DISK"), *port = getenv("PORT");
	uint64_t random;
	int runs = 0;

	if (argc != 3 || !word || strcmp(word, "two words") != 0) {
		fprintf(stderr, "%d arguments, WORD=%s\n", argc, word ? word : "");
		return 1;
	}
	if (llabs((long long)time(NULL) - atoll(argv[1])) > 60) {
		fprintf(stderr, "the time is %lld\n", (long long)time(NULL));
		return 1;
	}
	if (sysconf(_SC_NPROCESSORS_ONLN) != atoi(argv[2])) {
		fprintf(stderr, "%ld CPUs\n", sysconf(_SC_NPROCESSORS_ONLN));
		return 1;
	}
	if (port && !answer(atoi(port))) {
		perror("connection");
		return 1;
	}
	if (getrandom(&random, sizeof(random), 0) != sizeof(random))
		return 1;
	if (disk) {
		int fd = open(disk, O_RDWR | O_CREAT, 0644);

		if (fd < 0 || pread(fd, &runs, sizeof(runs), 0) < 0) {
			perror(disk);
			return 1;
		}
		runs++;
		if (pwrite(fd, &runs, sizeof(runs), 0) != sizeof(runs) || fsync(fd)) {
			perror(disk);
			return 1;
		}
		close(fd);
	}
	printf("random %016llx\nPASS %d\n", (unsigned long long)random, runs);
	return 0;
}
