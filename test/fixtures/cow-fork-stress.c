// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Regression tests for process-split COW fork() + execve(): every process has
// a CPU and a host process of its own, which come and go with it.
//
//   churn     workers fork children that answer over pipes, all at once: a
//             child that starts on its parent's kernel stack corrupts it
//   killed    more processes than there are CPUs die of a signal
//   threads   more processes than there are CPUs end from a thread, or with
//             threads that still run
//   exec      arguments arrive, state does not, and no memory stays behind
//   execth    execve() in the child of a thread, whose stack is in the heap
//   toobig    execve() refuses more arguments than fit, and returns
//   orphan    a process outlives its parent
//
// Usage: cow-fork-stress [TEST...] (default: all). Prints "ok NAME" per test
// and "PASS" at the end.
//
//        cow-fork-stress inetd PORT COUNT
//
// answers COUNT connections, each by a program that it executes with the
// connection as its descriptor: the kernel's sockets of published ports are
// the host's, and what it knows of them is the process's.
//
//        cow-fork-stress args COUNT argument-1 argument-2 ... argument-COUNT
//
// checks that the first program gets all of its arguments from the host.
//
//        cow-fork-stress refused MAX
//
// forks until the host makes no more processes, which has to be before there
// are MAX (run it under `ulimit -u`), and checks that nothing is lost by that.

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(cond) \
	do { \
		if (!(cond)) { \
			fprintf(stderr, "FAIL %s:%d: %s (errno %d: %s)\n", \
				__func__, __LINE__, #cond, errno, strerror(errno)); \
			_exit(1); \
		} \
	} while (0)

static const char *self;
static int cpus;
static int data_word = 1; /* a program sees it as linked, whatever the one before did */

/* That the kernel can bring up. sysconf() counts those this process may run on: one. */
static int possible_cpus(void)
{
	int last = -1;
	FILE *f;

	mkdir("/sys", 0755);
	(void)mount("sysfs", "/sys", "sysfs", 0, NULL);
	f = fopen("/sys/devices/system/cpu/possible", "r");
	CHECK(f && fscanf(f, "0-%d", &last) == 1 && last >= 3);
	fclose(f);
	return last + 1;
}

static double now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static pid_t xfork(void)
{
	pid_t pid;

	fflush(NULL);
	pid = fork();
	CHECK(pid >= 0);
	return pid;
}

/* The exit status of @pid, or 128 + the signal it died of. */
static int reap(pid_t pid)
{
	int st;
	pid_t got;

	while ((got = waitpid(pid, &st, 0)) < 0 && errno == EINTR) {
	}
	CHECK(got == pid);
	return WIFSIGNALED(st) ? 128 + WTERMSIG(st) : WEXITSTATUS(st);
}

/* ---- churn */

static void churn_worker(int id, double end, int *rounds)
{
	uint64_t *heap = malloc(4096);

	for (int n = 0; now() < end; n++) {
		uint64_t want = ((uint64_t)id << 32) | (uint64_t)n, got = 0;
		int p[2];
		pid_t a, b;

		heap[511] = want;
		data_word = n;
		CHECK(pipe(p) == 0);
		/* Two at once: this one forks again while the first starts. */
		a = xfork();
		if (a == 0) {
			CHECK(heap[511] == want && data_word == n);
			heap[511] = ~want;
			data_word = -1;
			CHECK(write(p[1], &want, sizeof(want)) == sizeof(want));
			_exit(n & 63);
		}
		b = xfork();
		if (b == 0) {
			close(p[1]);
			CHECK(read(p[0], &got, sizeof(got)) == sizeof(got));
			_exit(got == want ? 0 : 1);
		}
		close(p[0]);
		close(p[1]);
		CHECK(reap(b) == 0);
		CHECK(reap(a) == (n & 63));
		CHECK(heap[511] == want && data_word == n);
		__atomic_fetch_add(rounds, 1, __ATOMIC_RELAXED);
	}
	_exit(0);
}

static void test_churn(void)
{
	/* Each worker has up to two children; init's CPU is not theirs. */
	int workers = (cpus - 1) / 3;
	double end = now() + 5;
	int *rounds = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	pid_t pid[64];

	CHECK(rounds != MAP_FAILED && workers >= 1 && workers <= 64);
	for (int i = 0; i < workers; i++) {
		pid[i] = xfork();
		if (pid[i] == 0)
			churn_worker(i, end, rounds);
	}
	for (int i = 0; i < workers; i++)
		CHECK(reap(pid[i]) == 0);
	printf("churn: %d workers, %d forks/s\n", workers, *rounds * 2 / 5);
}

/* ---- killed */

static void test_killed(void)
{
	for (int i = 0; i < 2 * cpus; i++) {
		pid_t pid = xfork();

		if (pid == 0) {
			for (;;)
				pause();
		}
		CHECK(kill(pid, i & 1 ? SIGKILL : SIGTERM) == 0);
		CHECK(reap(pid) == 128 + (i & 1 ? SIGKILL : SIGTERM));
	}
}

/* ---- threads */

static int never[2]; /* a pipe no one writes to */

static void *blocked_thread(void *arg)
{
	char c;

	(void)read(never[0], &c, 1);
	return arg;
}

static void *exiting_thread(void *arg)
{
	exit((int)(intptr_t)arg);
}

static void test_threads(void)
{
	CHECK(pipe(never) == 0);
	for (int i = 0; i < 2 * cpus; i++) {
		pid_t pid = xfork();

		if (pid == 0) {
			pthread_t t;

			for (int k = 0; k < 3; k++)
				CHECK(pthread_create(&t, NULL, blocked_thread, NULL) == 0);
			if (i & 1)
				_exit(7);
			CHECK(pthread_create(&t, NULL, exiting_thread, (void *)7) == 0);
			pthread_join(t, NULL);
			_exit(1);
		}
		CHECK(reap(pid) == 7);
	}
	close(never[0]);
	close(never[1]);
}

/* ---- exec */

/* As the new program: argv is "exec-child", a count, and as many numbered words. */
static int exec_child(int argc, char **argv)
{
	int n = atoi(argv[1]);
	char want[32];
	char *heap;

	CHECK(argc == n + 2 && argv[argc] == NULL);
	for (int i = 0; i < n; i++) {
		snprintf(want, sizeof(want), "arg-%d", i);
		CHECK(strcmp(argv[i + 2], want) == 0);
	}
	CHECK(getenv("COW_FORK_ENV") && strlen(getenv("COW_FORK_ENV")) == 60000);
	CHECK(data_word == 1);
	/* New memory is zero, and none of it is the stack this runs on. */
	heap = malloc(8 << 20);
	CHECK(heap);
	for (int i = 0; i < 8 << 20; i += 512)
		CHECK(heap[i] == 0);
	memset(heap, 0xaa, 8 << 20);
	for (int i = 0; i < n; i++) {
		snprintf(want, sizeof(want), "arg-%d", i);
		CHECK(strcmp(argv[i + 2], want) == 0);
	}
	return 42;
}

/* In a child: replace it by exec_child() with @n words and 60 kB of environment. */
static void run_exec_child(int n)
{
	static char big[60001 + 16] = "COW_FORK_ENV=";
	char *envp[] = { big, NULL };
	char **argv = malloc((size_t)(n + 3) * sizeof(*argv));

	memset(big + 13, 'x', 60000);
	big[13 + 60000] = 0;
	data_word = 99;
	CHECK(argv);
	argv[0] = "exec-child";
	CHECK(asprintf(&argv[1], "%d", n) > 0);
	for (int i = 0; i < n; i++)
		CHECK(asprintf(&argv[i + 2], "arg-%d", i) > 0);
	argv[n + 2] = NULL;
	execve(self, argv, envp);
	CHECK(!"execve returned");
}

static long mem_available_kb(void)
{
	char line[128];
	long kb = -1;
	FILE *f = fopen("/proc/meminfo", "r");

	CHECK(f);
	while (fgets(line, sizeof(line), f) && sscanf(line, "MemAvailable: %ld", &kb) != 1) {
	}
	fclose(f);
	CHECK(kb > 0);
	return kb;
}

static void test_exec(void)
{
	enum { ROUNDS = 200 };
	long before = 0, lost;

	for (int i = 0; i < ROUNDS + 20; i++) {
		pid_t pid;

		if (i == 20) /* caches are warm */
			before = mem_available_kb();
		pid = xfork();
		if (pid == 0)
			run_exec_child(i);
		CHECK(reap(pid) == 42);
	}
	lost = before - mem_available_kb();
	printf("exec: %ld kB less memory after %d execs of 60 kB\n", lost, ROUNDS);
	CHECK(lost < ROUNDS * 60 / 4);
}

/* ---- execth */

static void *exec_from_thread(void *arg)
{
	pid_t pid = xfork();

	if (pid == 0)
		run_exec_child(1000);
	*(int *)arg = reap(pid);
	return NULL;
}

static void test_execth(void)
{
	for (int i = 0; i < 20; i++) {
		pthread_t t;
		int status = -1;

		CHECK(pthread_create(&t, NULL, exec_from_thread, &status) == 0);
		CHECK(pthread_join(t, NULL) == 0);
		CHECK(status == 42);
	}
}

/* ---- toobig */

static void test_toobig(void)
{
	size_t size = 64 << 20;
	char *word = malloc(size);
	char *argv[] = { "exec-child", word, NULL };

	CHECK(word);
	memset(word, 'x', size - 1);
	word[size - 1] = 0;
	errno = 0;
	CHECK(execve(self, argv, argv + 2) == -1 && errno == E2BIG);
	free(word);
}

/* ---- orphan */

static void test_orphan(void)
{
	int p[2];
	char c = 0;
	pid_t pid;

	CHECK(pipe(p) == 0);
	pid = xfork();
	if (pid == 0) {
		if (xfork() == 0) {
			while (getppid() != 1)
				usleep(1000);
			usleep(200 * 1000); /* the parent's CPU is gone too */
			CHECK(write(p[1], "o", 1) == 1);
		}
		_exit(0);
	}
	close(p[1]);
	CHECK(reap(pid) == 0);
	CHECK(read(p[0], &c, 1) == 1 && c == 'o');
	close(p[0]);
}

/* ---- inetd */

/* As the new program: argv is "exec-socket" and the descriptor of a connection. */
static int exec_socket(int fd)
{
	char line[256];
	size_t len = 0;

	CHECK(data_word == 1);
	while (len == 0 || line[len - 1] != '\n') {
		ssize_t n = read(fd, line + len, sizeof(line) - 1 - len);

		CHECK(n > 0);
		len += (size_t)n;
	}
	line[len] = 0;
	CHECK(dprintf(fd, "exec: %s", line) == (int)len + 6);
	return 0;
}

static int inetd(int port, int count)
{
	struct sockaddr_in addr = {
		.sin_family = AF_INET,
		.sin_port = htons((uint16_t)port),
		.sin_addr.s_addr = htonl(INADDR_ANY),
	};
	int one = 1, listener = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);

	CHECK(listener >= 0);
	CHECK(setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one)) == 0);
	CHECK(bind(listener, (struct sockaddr *)&addr, sizeof(addr)) == 0);
	CHECK(listen(listener, 16) == 0);
	puts("listening");
	for (int i = 0; i < count; i++) {
		int conn = accept(listener, NULL, NULL);
		char fd[16];
		pid_t pid;

		CHECK(conn >= 0);
		snprintf(fd, sizeof(fd), "%d", conn);
		pid = xfork();
		if (pid == 0) {
			data_word = 99;
			execl(self, "exec-socket", fd, (char *)NULL);
			CHECK(!"execl returned");
		}
		close(conn);
		CHECK(reap(pid) == 0);
	}
	puts("PASS");
	return 0;
}

/* ---- args */

static int first_args(int count, char **args)
{
	char want[32];

	for (int i = 0; i < count; i++) {
		CHECK(args[i]);
		snprintf(want, sizeof(want), "argument-%d", i + 1);
		CHECK(strcmp(args[i], want) == 0);
	}
	CHECK(args[count] == NULL);
	puts("PASS");
	return 0;
}

/* ---- refused */

/* Forks children that wait to be killed until fork() fails; the number of them. */
static int fork_all(pid_t *pids, int max)
{
	int count = 0;

	while (count < max) {
		pid_t pid = fork();

		if (pid == 0)
			for (;;)
				pause();
		if (pid < 0)
			break;
		pids[count++] = pid;
	}
	return count;
}

static int refused(int max)
{
	pid_t *pids = calloc(max, sizeof(*pids));
	int first = 0;

	CHECK(max > 0 && max < cpus);
	for (int round = 0; round < 5; round++) {
		int count = fork_all(pids, max);

		CHECK(errno == EAGAIN || errno == ENOMEM);
		CHECK(count > 0 && count < max);
		if (round == 0)
			first = count;
		/* Each of these takes a CPU of the guest before the host is asked. */
		for (int i = 0; i < 2 * cpus; i++)
			CHECK(fork_all(pids + count, 1) == 0);
		for (int i = 0; i < count; i++) {
			CHECK(kill(pids[i], SIGKILL) == 0);
			CHECK(reap(pids[i]) == 128 + SIGKILL);
		}
		/* No child that never ran is left to wait for. */
		CHECK(waitpid(-1, NULL, __WALL) == -1 && errno == ECHILD);
	}
	printf("refused after %d processes\n", first);
	puts("PASS");
	return 0;
}

static const struct {
	const char *name;
	void (*run)(void);
} tests[] = {
	{ "killed", test_killed }, { "threads", test_threads }, { "exec", test_exec },
	{ "execth", test_execth }, { "toobig", test_toobig }, { "orphan", test_orphan },
	{ "churn", test_churn },
};

int main(int argc, char **argv)
{
	if (argc > 1 && strcmp(argv[0], "exec-child") == 0)
		return exec_child(argc, argv);
	if (argc == 2 && strcmp(argv[0], "exec-socket") == 0)
		return exec_socket(atoi(argv[1]));

	setvbuf(stdout, NULL, _IOLBF, 0);
	self = argv[0];
	if (argc == 4 && strcmp(argv[1], "inetd") == 0)
		return inetd(atoi(argv[2]), atoi(argv[3]));
	if (argc > 2 && strcmp(argv[1], "args") == 0)
		return first_args(atoi(argv[2]), argv + 3);
	cpus = possible_cpus();
	if (argc == 3 && strcmp(argv[1], "refused") == 0)
		return refused(atoi(argv[2]));
	mkdir("/proc", 0755);
	(void)mount("proc", "/proc", "proc", 0, NULL);
	for (size_t i = 0; i < sizeof(tests) / sizeof(tests[0]); i++) {
		int wanted = argc < 2;
		double start = now();

		for (int k = 1; k < argc; k++)
			wanted |= strcmp(argv[k], tests[i].name) == 0;
		if (!wanted)
			continue;
		tests[i].run();
		printf("ok %s (%.1f s)\n", tests[i].name, now() - start);
	}
	puts("PASS");
	return 0;
}
