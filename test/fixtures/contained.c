// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What test/containers.sh runs in a container: the container's own command (serve), and what `rekernel exec` runs
// beside it. Each says on its standard output what the script compares.

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static volatile sig_atomic_t got;

static void take(int sig)
{
	got = sig;
}

static int fail(const char *what)
{
	perror(what);
	return 1;
}

static int put(const char *file, const char *text)
{
	FILE *f = fopen(file, "w");

	if (!f || fputs(text, f) < 0 || fflush(f) || fsync(fileno(f)) || fclose(f))
		return fail(file);
	return 0;
}

static int get(const char *file)
{
	char text[4096];
	FILE *f = fopen(file, "r");
	size_t n;

	if (!f)
		return fail(file);
	n = fread(text, 1, sizeof(text), f);
	fclose(f);
	return fwrite(text, 1, n, stdout) == n ? 0 : 1;
}

/* Waits for a signal, and leaves its name in @file: a program that ends in good order. */
static int until_signal(const char *file, int code)
{
	sigset_t none;

	signal(SIGTERM, take);
	signal(SIGHUP, take);
	puts("waiting");
	fflush(stdout);
	sigemptyset(&none);
	while (!got)
		sigsuspend(&none);
	if (put(file, strsignal(got)))
		return 1;
	printf("%s\n", strsignal(got));
	return code;
}

/* Standard input to standard output, with no more than a buffer of it at a time. */
static int copy(void)
{
	char buf[8192];
	ssize_t n;

	while ((n = read(0, buf, sizeof(buf))) > 0)
		for (ssize_t done = 0, m; done < n; done += m)
			if ((m = write(1, buf + done, (size_t)(n - done))) < 0)
				return fail("write");
	return n ? fail("read") : 0;
}

/* Standard input to its end, which is still there for who reads after that. */
static int count(void)
{
	char buf[8192];
	long bytes[2] = { 0 };
	ssize_t n;

	for (int i = 0; i < 2; i++) {
		while ((n = read(0, buf, sizeof(buf))) > 0)
			bytes[i] += n;
		if (n < 0)
			return fail("read");
	}
	printf("read %ld bytes, then %ld\n", bytes[0], bytes[1]);
	return 0;
}

static int read_line(void)
{
	char text[4096];

	if (!fgets(text, sizeof(text), stdin))
		return fail("read");
	printf("read: %s", text);
	return 0;
}

/* Always has something to do, for which it needs the kernel now and then. */
static void *keep_busy(void *unused)
{
	for (;;)
		(void)poll(NULL, 0, 0);
	return unused;
}

/* Greets who connects: the first, or if @busy everybody, while no CPU ever waits. */
static int greet(int port, int busy)
{
	struct sockaddr_in at = { .sin_family = AF_INET, .sin_port = htons((uint16_t)port) };
	int l = socket(AF_INET, SOCK_STREAM, 0), s, on = 1;
	pthread_t thread;

	setsockopt(l, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
	if (bind(l, (struct sockaddr *)&at, sizeof(at)) || listen(l, 1))
		return fail("listen");
	for (long i = busy ? sysconf(_SC_NPROCESSORS_ONLN) : 0; i > 0; i--)
		if ((errno = pthread_create(&thread, NULL, keep_busy, NULL)))
			return fail("pthread_create");
	puts("listening");
	fflush(stdout);
	do {
		s = accept(l, NULL, NULL);
		if (s < 0 || write(s, "hello\n", 6) != 6 || close(s))
			return fail("accept");
	} while (busy);
	return 0;
}

static int connect_to(const char *address, int port)
{
	struct sockaddr_in to = { .sin_family = AF_INET, .sin_port = htons((uint16_t)port) };
	int s = socket(AF_INET, SOCK_STREAM, 0);

	inet_pton(AF_INET, address, &to.sin_addr);
	if (connect(s, (struct sockaddr *)&to, sizeof(to)))
		return fail("connect");
	puts("connected");
	return 0;
}

int main(int argc, char **argv)
{
	const char *what = argc > 1 ? argv[1] : "";
	char text[4096];

	if (!strcmp(what, "until-signal") && argc == 4)
		return until_signal(argv[2], atoi(argv[3]));
	if (!strcmp(what, "never")) {	/* ends */
		signal(SIGTERM, SIG_IGN);
		for (;;)
			pause();
	}
	if (!strcmp(what, "put") && argc == 4)
		return put(argv[2], argv[3]);
	if (!strcmp(what, "get") && argc == 3)
		return get(argv[2]);
	if (!strcmp(what, "remove") && argc == 3)
		return remove(argv[2]) ? fail(argv[2]) : 0;
	if (!strcmp(what, "copy"))
		return copy();
	if (!strcmp(what, "count"))
		return count();
	if (!strcmp(what, "line"))
		return read_line();
	if (!strcmp(what, "say") && argc == 5) {	/* on both, with an exit code */
		puts(argv[2]);
		fprintf(stderr, "%s\n", argv[3]);
		return atoi(argv[4]);
	}
	if (!strcmp(what, "die"))
		return raise(SIGKILL);
	if (!strcmp(what, "where") && argc == 3) {
		printf("%s %s\n", getcwd(text, sizeof(text)), getenv(argv[2]));
		return 0;
	}
	if (!strcmp(what, "listen") && argc == 3)
		return greet(atoi(argv[2]), 0);
	if (!strcmp(what, "listen-busy") && argc == 3)
		return greet(atoi(argv[2]), 1);
	if (!strcmp(what, "connect") && argc == 4)
		return connect_to(argv[2], atoi(argv[3]));
	fprintf(stderr, "contained: what is %s?\n", what);
	return 2;
}
