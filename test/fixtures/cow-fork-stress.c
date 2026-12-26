// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// Regression tests for fork() and execve() with a copy of the memory, under
// load, in a native image. Its processes are either host processes with a CPU
// of their own, which come and go with them, or, with -DOWN_ADDRESSES, those
// of a program that is linked for an address space of its own.
//
//   churn     workers fork children that answer over pipes, all at once: a
//             child that starts on its parent's kernel stack corrupts it
//   killed    more processes than there are CPUs die of a signal
//   threads   more processes than there are CPUs end from a thread, or with
//             threads that still run
//   deep      threads take turns in the middle of a thousand nested calls
//   exec      arguments arrive, state does not, and no memory stays behind
//   execth    execve() in the child of a thread, whose stack is in the heap
//   execlive  execve() ends the other threads, whichever one calls it
//   state     what of a process's descriptors, signals and streams stays over execve()
//   spawn     children of posix_spawn(), vfork_call() and clone() get what of their
//             parent's they should, and leave the rest alone
//   twice     a signal handler and the function of a clone() return in two processes
//             (a handler cannot in a program with an address space of its own)
//   toobig    execve() refuses more arguments than fit, and returns
//   orphan    a process outlives its parent
//   rescue    a thread of the kernel that helped on a process's CPU outlives it
//   busy      processes come and go while others compute, and make no system call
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
// are MAX (run it under `ulimit -u`), and checks that nothing is lost by that,
// and that the host keeps none of a process that has ended.
//
//        cow-fork-stress calls DISK
//
// lets a CPU wait for the answers of others that compute, while more go down.
// DISK has a file system (ext4) that the test may write to.
//
//        cow-fork-stress files DISK
//
// removes files of an XFS just before their process ends: the kernel gives
// their space back later, on the CPU that goes down then.
//
//        cow-fork-stress trap [PORT]
//
// traps in a process that the first one did not fork itself, while that waits
// for a process or, with PORT, for a connection from the host. The image has
// to end by that, with status 254: a CPU went away with all that it held.

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/epoll.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <vfork_call.h>

#define CHECK(cond) \
	do { \
		if (!(cond)) { \
			fprintf(stderr, "FAIL %s:%d: %s (errno %d: %s)\n", \
				__func__, __LINE__, #cond, errno, strerror(errno)); \
			_exit(1); \
		} \
	} while (0)

#ifdef OWN_ADDRESSES
enum { own_addresses = 1 };
#else
enum { own_addresses = 0 };
#endif

static const char *self;
static int cpus;
/* A program sees them as linked, whatever the one before did. */
static volatile int data_word = 1;
static atomic_int live_word = 1; /* threads write it when the next one comes */
/* So does each thread, and of all of it. */
#define DATA_ALIGN 8192 /* more than a page */
static _Alignas(DATA_ALIGN) _Thread_local struct {
	int first;
	char middle[100000];
	int last;
} thread_data = { .first = 1, .last = 2 };

static int thread_data_is_new(void)
{
	int is_new = (uintptr_t)&thread_data % DATA_ALIGN == 0 &&
		     thread_data.first == 1 && thread_data.last == 2;

	for (size_t i = 0; i < sizeof(thread_data.middle); i++)
		is_new &= thread_data.middle[i] == 0;
	memset(&thread_data, 0xaa, sizeof(thread_data));
	return is_new;
}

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

	CHECK(thread_data_is_new());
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

/* ---- deep */

#define DEPTH 1000

static __attribute__((noinline)) int deep(int n)
{
	volatile int here = n;

	if (n == 0) {
		sched_yield();
		return 0;
	}
	return deep(n - 1) + (here == n);
}

static void *deep_thread(void *arg)
{
	(void)arg;
	for (int i = 0; i < 100; i++) {
		CHECK(deep(DEPTH) == DEPTH);
		sched_yield();
	}
	return NULL;
}

static void test_deep(void)
{
	pthread_t threads[4];

	for (int i = 0; i < 4; i++)
		CHECK(pthread_create(&threads[i], NULL, deep_thread, NULL) == 0);
	deep_thread(NULL);
	for (int i = 0; i < 4; i++)
		CHECK(pthread_join(threads[i], NULL) == 0);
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

/* With the pages that each CPU keeps at hand, more and more of them the more it uses. */
static long mem_available_now_kb(void)
{
	char line[128];
	long kb = -1, count;
	FILE *f = fopen("/proc/meminfo", "r");

	CHECK(f);
	while (fgets(line, sizeof(line), f) && sscanf(line, "MemAvailable: %ld", &kb) != 1) {
	}
	fclose(f);
	CHECK(kb > 0);
	f = fopen("/proc/zoneinfo", "r");
	CHECK(f);
	while (fgets(line, sizeof(line), f))
		if (sscanf(line, " count: %ld", &count) == 1)
			kb += count * (sysconf(_SC_PAGESIZE) / 1024);
	fclose(f);
	return kb;
}

/* What a process had is free a little after it has ended (RCU). */
static long mem_available_kb(void)
{
	long most = 0;

	for (int i = 0; i < 20; i++) {
		long kb = mem_available_now_kb();

		if (kb > most)
			most = kb;
		usleep(5000);
	}
	return most;
}

static void test_exec(void)
{
	enum { ROUNDS = 200 };
	/* Each CPU that these processes may run on has caches of its own to fill. */
	const int warm = 20 * (int)sysconf(_SC_NPROCESSORS_ONLN);
	long before = 0, lost;

	for (int i = 0; i < ROUNDS + warm; i++) {
		pid_t pid;

		if (i == warm)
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

/* ---- the state of a process, as the new program sees it */

static int threads(void)
{
	DIR *dir = opendir("/proc/self/task");
	int count = -2; /* . and .. */

	CHECK(dir);
	while (readdir(dir))
		count++;
	closedir(dir);
	return count;
}

static void *handler_of(int sig)
{
	struct sigaction sa;

	CHECK(sigaction(sig, NULL, &sa) == 0);
	return (void *)sa.sa_handler;
}

/* As the new program: argv is "exec-state" and what it has to find, each a WHAT=NUMBER. */
static int exec_state(char **argv)
{
	sigset_t blocked;

	CHECK(data_word == 1 && live_word == 1);
	CHECK(sigprocmask(SIG_BLOCK, NULL, &blocked) == 0);
	for (argv++; *argv; argv++) {
		char *number = strchr(*argv, '=');
		int n, found;

		CHECK(number);
		*number++ = 0;
		n = atoi(number);
		if (strcmp(*argv, "open") == 0)
			found = fcntl(n, F_GETFD) == 0;
		else if (strcmp(*argv, "closed") == 0)
			found = fcntl(n, F_GETFD) == -1 && errno == EBADF;
		else if (strcmp(*argv, "default") == 0)
			found = handler_of(n) == (void *)SIG_DFL;
		else if (strcmp(*argv, "ignored") == 0)
			found = handler_of(n) == (void *)SIG_IGN;
		else if (strcmp(*argv, "blocked") == 0)
			found = sigismember(&blocked, n);
		else if (strcmp(*argv, "unblocked") == 0)
			found = !sigismember(&blocked, n);
		else if (strcmp(*argv, "pid") == 0)
			found = getpid() == n && gettid() == n;
		else if (strcmp(*argv, "threads") == 0)
			found = threads() == n;
		else if (strcmp(*argv, "leader") == 0)
			found = (getsid(0) == getpid()) == n;
		else
			found = 0;
		if (!found) {
			fprintf(stderr, "FAIL exec-state: not %s=%d\n", *argv, n);
			return 1;
		}
	}
	return 42;
}

/* ---- execlive */

static void *busy_thread(void *arg)
{
	volatile char *heap = malloc(1 << 20);

	(void)arg;
	for (unsigned int i = 0;; i++) {
		heap[i & ((1 << 20) - 1)] = (char)i;
		atomic_store_explicit(&live_word, i | 2, memory_order_relaxed);
		if (i % 1000 == 0)
			sched_yield();
	}
}

static void *exec_state_thread(void *argv)
{
	execv(self, argv);
	CHECK(!"execv returned");
}

static void test_execlive(void)
{
	CHECK(pipe(never) == 0);
	for (int i = 0; i < 2 * cpus; i++) {
		pid_t pid = xfork();

		if (pid == 0) {
			char me[32];
			char *argv[] = { "exec-state", me, "threads=1", NULL };
			pthread_t t;

			snprintf(me, sizeof(me), "pid=%d", getpid());
			for (int k = 0; k < 2; k++) {
				CHECK(pthread_create(&t, NULL, blocked_thread, NULL) == 0);
				CHECK(pthread_create(&t, NULL, busy_thread, NULL) == 0);
			}
			usleep(1000);
			if (i & 1)
				exec_state_thread(argv);
			CHECK(pthread_create(&t, NULL, exec_state_thread, argv) == 0);
			pthread_join(t, NULL);
			_exit(1);
		}
		CHECK(reap(pid) == 42);
	}
	close(never[0]);
	close(never[1]);
}

/* ---- state */

static void ignore_nothing(int sig)
{
	(void)sig;
}

static void test_state(void)
{
	char *argv[] = {
		"exec-state", "closed=0", "open=1", "open=2", "closed=300", "open=301",
		"closed=900", "default=10", "ignored=12", "blocked=15", "unblocked=10", NULL,
	};
	char c;
	int p[2];
	pid_t pid;

	CHECK(SIGUSR1 == 10 && SIGUSR2 == 12 && SIGTERM == 15);
	CHECK(pipe(p) == 0);
	pid = xfork();
	if (pid == 0) {
		FILE *stream = fdopen(p[1], "w");
		sigset_t term;
		int fd = open("/", O_RDONLY);

		CHECK(dup3(fd, 300, O_CLOEXEC) == 300 && dup2(fd, 301) == 301);
		CHECK(dup3(fd, 900, O_CLOEXEC) == 900);
		CHECK(dup2(fd, 0) == 0 && fcntl(0, F_SETFD, FD_CLOEXEC) == 0);
		CHECK(signal(SIGUSR1, ignore_nothing) != SIG_ERR);
		CHECK(signal(SIGUSR2, SIG_IGN) != SIG_ERR);
		sigemptyset(&term);
		sigaddset(&term, SIGTERM);
		CHECK(sigprocmask(SIG_BLOCK, &term, NULL) == 0);
		CHECK(stream && fputs("not written yet", stream) >= 0);
		/* By another name. */
		(void)unlink("/tmp/another-name");
		mkdir("/tmp", 0755);
		CHECK(symlink(self, "/tmp/another-name") == 0);
		execv("/tmp/another-name", argv);
		CHECK(!"execv returned");
	}
	close(p[1]);
	CHECK(read(p[0], &c, 1) == 0);
	close(p[0]);
	CHECK(reap(pid) == 42);
}

/* ---- spawn */

/* Leaves a file, and long after its parent could go on. */
static int vfork_child(void *argv)
{
	data_word = 99;
	usleep(20000);
	CHECK(close(open("/vforked", O_CREAT | O_WRONLY, 0600)) == 0);
	if (!argv)
		return 7;
	execv(self, argv);
	return 1;
}

/* A child in the memory of its parent, which does not wait, and with its descriptors. */
static int go_on[2];

static int sharing_child(void *argv)
{
	char c;

	CHECK(read(go_on[0], &c, 1) == 1);
	data_word = 98;
	CHECK(close(9) == 0);
	/* Only a program with addresses of its own can leave them to the parent. */
	CHECK(execv(self, argv) == -1 && errno == ENOSYS && !own_addresses);
	return 42;
}

static void test_spawn(void)
{
	char *plain[] = { "exec-state", "leader=0", "unblocked=15", NULL };
	char *argv[] = {
		"exec-state", "open=1", "open=3", "open=4", "open=5", "open=6", "open=7", "open=8",
		"closed=9", "leader=1", "blocked=15", "default=12", NULL,
	};
	static _Alignas(16) char stack[65536];
	posix_spawn_file_actions_t actions, bad;
	posix_spawnattr_t attr;
	sigset_t set;
	/* Host processes have copies of the memory, even for vfork_call(). */
	const int after_vfork = own_addresses ? 99 : 5;
	pid_t pid;

	CHECK(signal(SIGUSR2, SIG_IGN) != SIG_ERR);
	CHECK(pipe2(go_on, O_CLOEXEC) == 0);
	CHECK(posix_spawn_file_actions_init(&actions) == 0);
	/* One of them is where the child would report an error. */
	for (int fd = 3; fd < 10; fd++)
		CHECK(posix_spawn_file_actions_adddup2(&actions, 1, fd) == 0);
	CHECK(posix_spawn_file_actions_addclose(&actions, 9) == 0);
	CHECK(posix_spawnattr_init(&attr) == 0);
	CHECK(posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_RESETIDS |
				       POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF) == 0);
	sigemptyset(&set);
	sigaddset(&set, SIGTERM);
	CHECK(posix_spawnattr_setsigmask(&attr, &set) == 0);
	sigemptyset(&set);
	sigaddset(&set, SIGUSR2);
	CHECK(posix_spawnattr_setsigdefault(&attr, &set) == 0);
	CHECK(posix_spawn_file_actions_init(&bad) == 0);
	CHECK(posix_spawn_file_actions_adddup2(&bad, 999, 5) == 0);

	data_word = 5;
	for (int i = 0; i < cpus; i++) {
		CHECK(posix_spawn(&pid, self, &actions, &attr, argv, environ) == 0);
		CHECK(reap(pid) == 42);
		CHECK(posix_spawn(&pid, self, NULL, NULL, plain, environ) == 0);
		CHECK(reap(pid) == 42);
		CHECK(posix_spawn(&pid, self, &bad, NULL, plain, environ) == EBADF);
		CHECK(posix_spawn(&pid, "/no/such-program", NULL, NULL, plain, environ) == ENOENT);

		CHECK((pid = vfork_call(vfork_child, plain)) > 0);
		CHECK(unlink("/vforked") == 0);
		CHECK(reap(pid) == 42);
		CHECK((pid = vfork_call(vfork_child, NULL)) > 0);
		CHECK(unlink("/vforked") == 0);
		CHECK(reap(pid) == 7);
		CHECK(data_word == after_vfork);

		CHECK(dup2(1, 9) == 9);
		CHECK((pid = clone(sharing_child, stack + sizeof(stack),
				   CLONE_VM | CLONE_FILES | SIGCHLD, plain)) > 0);
		if (!own_addresses)
			CHECK(execv(self, plain) == -1 && errno == ENOSYS);
		CHECK(write(go_on[1], "", 1) == 1);
		CHECK(reap(pid) == 42);
		CHECK(data_word == 98);
		CHECK(fcntl(9, F_GETFD) == -1 && errno == EBADF);
		data_word = 5;
		CHECK(waitpid(-1, NULL, __WALL) == -1 && errno == ECHILD);
	}
	data_word = 1;
	CHECK(signal(SIGUSR2, SIG_DFL) != SIG_ERR);
	posix_spawn_file_actions_destroy(&actions);
	posix_spawn_file_actions_destroy(&bad);
	posix_spawnattr_destroy(&attr);
	close(go_on[0]);
	close(go_on[1]);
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

static int listen_on(int port)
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
	return listener;
}

/* A process that waits for the host's sockets gets to know what another one does, too. */
static void woken_from_sockets(int listener)
{
	struct epoll_event event = { .events = EPOLLIN, .data.fd = listener };
	int epoll = epoll_create1(EPOLL_CLOEXEC), p[2];
	pid_t pid;

	CHECK(pipe(p) == 0);
	CHECK(epoll_ctl(epoll, EPOLL_CTL_ADD, listener, &event) == 0);
	event.data.fd = p[0];
	CHECK(epoll_ctl(epoll, EPOLL_CTL_ADD, p[0], &event) == 0);
	pid = xfork();
	if (pid == 0) {
		for (int i = 0; i < 20; i++) {
			usleep(10000);
			CHECK(write(p[1], "", 1) == 1);
		}
		_exit(0);
	}
	for (int i = 0; i < 20; i++) {
		char byte;

		CHECK(epoll_wait(epoll, &event, 1, -1) == 1 && event.data.fd == p[0]);
		CHECK(read(p[0], &byte, 1) == 1);
	}
	CHECK(reap(pid) == 0);
	close(epoll);
	close(p[0]);
	close(p[1]);
}

static int inetd(int port, int count)
{
	int listener = listen_on(port);

	woken_from_sockets(listener);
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
	pid_t pid;

	CHECK(max > 0 && max < cpus);
	/* One after the other, all of a process that is not the first. */
	pid = xfork();
	if (pid == 0) {
		for (int i = 0; i < 2 * max; i++) {
			pid = xfork();
			if (pid == 0)
				_exit(7);
			CHECK(reap(pid) == 7);
		}
		_exit(0);
	}
	CHECK(reap(pid) == 0);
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

/* ---- twice */

/*
 * What the kernel calls may fork(), and so returns to it in a child too, which
 * goes on there on a stack of its own while its parent waits on the other one.
 */
static volatile pid_t twice_pid;
static volatile sig_atomic_t twice_next;

static void next_handler(int sig)
{
	(void)sig;
	twice_next++;
}

/* The child gets another signal, which waits until this returns, when its parent waits already. */
static void forking_handler(int sig)
{
	(void)sig;
	/* What it interrupted is below the kernel, and cannot be copied. */
	twice_pid = own_addresses ? fork() : xfork();
	if (twice_pid == 0) {
		usleep(1000);
		raise(SIGUSR2);
	}
}

static int forking_child(void *arg)
{
	pid_t pid = xfork();

	(void)arg;
	if (pid == 0) {
		usleep(1000);
		return 7;
	}
	return reap(pid) == 7 ? 8 : 1;
}

static void test_twice(void)
{
	enum { STACK = 256 * 1024 };
	char *stack = mmap(NULL, STACK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	struct sigaction action = { .sa_handler = forking_handler }, old[2];

	CHECK(stack != MAP_FAILED);
	sigaddset(&action.sa_mask, SIGUSR2);
	CHECK(sigaction(SIGUSR1, &action, &old[0]) == 0);
	action.sa_handler = next_handler;
	CHECK(sigaction(SIGUSR2, &action, &old[1]) == 0);
	for (int i = 0; i < 50; i++) {
		CHECK(raise(SIGUSR1) == 0);
		if (own_addresses) {
			CHECK(twice_pid == -1);
			continue;
		}
		if (twice_pid == 0)
			_exit(twice_next == 1 ? 7 : 1);
		CHECK(reap(twice_pid) == 7);
	}
	CHECK(sigaction(SIGUSR1, &old[0], NULL) == 0);
	CHECK(sigaction(SIGUSR2, &old[1], NULL) == 0);
	for (int i = 0; i < 50; i++) {
		pid_t pid = clone(forking_child, stack + STACK, CLONE_VM | SIGCHLD, NULL);

		CHECK(pid > 0);
		CHECK(reap(pid) == 8);
	}
	munmap(stack, STACK);
}

/* ---- busy */

/*
 * The CPU of a process that only computes takes no interrupt until its next
 * system call: whatever waits for that, waits for the program. Nobody waits
 * for ever, so that the test fails and does not hang.
 */
struct busy {
	atomic_int computing;
	atomic_int stop;
	atomic_int gave_up;
};

static void compute(struct busy *busy)
{
	atomic_fetch_add(&busy->computing, 1);
	for (uint64_t i = 0; i < 20000000000; i++)
		if (atomic_load_explicit(&busy->stop, memory_order_relaxed))
			_exit(0);
	atomic_store(&busy->gave_up, 1);
	_exit(1);
}

static void test_busy(void)
{
	struct busy *busy = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	pid_t computing[2];

	CHECK(busy != MAP_FAILED);
	for (int i = 0; i < 2; i++) {
		computing[i] = xfork();
		if (computing[i] == 0)
			compute(busy);
	}
	while (atomic_load(&busy->computing) < 2)
		usleep(1000);
	/* More than there are CPUs, so that those of ended ones are used again. */
	for (int i = 0; i < 2 * cpus; i++) {
		pid_t pid = xfork();

		if (pid == 0)
			_exit(7);
		CHECK(reap(pid) == 7);
	}
	CHECK(!atomic_load(&busy->gave_up));
	atomic_store(&busy->stop, 1);
	for (int i = 0; i < 2; i++)
		CHECK(reap(computing[i]) == 0);
	munmap(busy, 4096);
}

/* ---- rescue */

/*
 * Work that the kernel has for one CPU waits there for a thread to run it. If
 * the CPU's process computes and the thread is long in coming, the kernel sends
 * a rescuer there, one for all CPUs. It has to be able to leave: the process
 * ends, its CPU goes down, and the next one needs the rescuer.
 *
 * That is so only for the first work on a CPU, whose thread stays. So this test
 * comes before the others.
 */
struct rescue {
	atomic_int computing; /* the process whose turn it is */
	atomic_int done;
};

static void need_rescue(int number, struct rescue *rescue, int turn)
{
	char c, name[32], page[4096] = { 0 };
	int fd;

	CHECK(read(turn, &c, 1) == 1);
	/* The CPU holds on to the page, and is asked to let go of it. */
	snprintf(name, sizeof(name), "/rescue-%d", number);
	fd = open(name, O_CREAT | O_WRONLY | O_CLOEXEC, 0600);
	CHECK(fd >= 0 && write(fd, page, sizeof(page)) == sizeof(page));
	atomic_store(&rescue->computing, number);
	while (atomic_load(&rescue->done) < number) {
		/* Longer than the kernel waits for its thread. */
		for (double end = now() + 0.05; now() < end;) {
		}
		sched_yield();
	}
	CHECK(unlink(name) == 0);
	_exit(7);
}

static void test_rescue(void)
{
	struct rescue *rescue = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	int drop = open("/proc/sys/vm/drop_caches", O_WRONLY | O_CLOEXEC), count = cpus < 8 ? cpus - 1 : 7;
	int turn[8][2];
	pid_t pids[8];

	CHECK(rescue != MAP_FAILED && drop >= 0);
	/* All at once, so that each has a CPU that is new. */
	for (int i = 1; i <= count; i++) {
		CHECK(pipe(turn[i]) == 0);
		pids[i] = xfork();
		if (pids[i] == 0)
			need_rescue(i, rescue, turn[i][0]);
	}
	for (int i = 1; i <= count; i++) {
		pid_t pid;

		CHECK(write(turn[i][1], "", 1) == 1);
		while (atomic_load(&rescue->computing) < i)
			usleep(1000);
		/* Returns when the CPU has let go of its pages. */
		CHECK(write(drop, "1", 1) == 1);
		atomic_store(&rescue->done, i);
		CHECK(reap(pids[i]) == 7);
		/* A fork() waits until the CPU is down, and takes it. */
		pid = xfork();
		if (pid == 0)
			_exit(7);
		CHECK(reap(pid) == 7);
		close(turn[i][0]);
		close(turn[i][1]);
	}
	close(drop);
	munmap(rescue, 4096);
}

/* ---- calls */

/*
 * A flush of a disk calls every CPU that holds buffers of it, and waits for the
 * answers without letting anything else run on its own. A CPU that goes down
 * meanwhile stops the others, and has to wait for the flush, as that does for
 * the CPUs of processes that compute: these come into the kernel and have to
 * answer, although the others are to stop.
 */
static void hold_buffers(int number, atomic_int *stop)
{
	char name[32];

	snprintf(name, sizeof(name), "/disk/%d", number);
	while (!atomic_load(stop)) {
		CHECK(mkdir(name, 0755) == 0);
		CHECK(rmdir(name) == 0);
		for (int i = 0; i < 300000; i++)
			(void)atomic_load_explicit(stop, memory_order_relaxed);
	}
	_exit(0);
}

static void flush(const char *disk, atomic_int *stop)
{
	int fd = open(disk, O_RDONLY | O_CLOEXEC), count = 0;

	CHECK(fd >= 0);
	for (; !atomic_load(stop); count++)
		CHECK(ioctl(fd, BLKFLSBUF, 0) == 0);
	printf("%d flushes\n", count);
	_exit(0);
}

static void mount_disk(const char *disk, const char *type)
{
	mkdir("/dev", 0755);
	(void)mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
	CHECK(mkdir("/disk", 0755) == 0);
	CHECK(mount(disk, "/disk", type, 0, NULL) == 0);
}

static int calls(const char *disk)
{
	atomic_int *stop = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	pid_t pids[3];

	CHECK(stop != MAP_FAILED);
	mount_disk(disk, "ext4");
	for (int i = 0; i < 3; i++) {
		pids[i] = xfork();
		if (pids[i] == 0) {
			if (i == 0)
				flush(disk, stop);
			hold_buffers(i, stop);
		}
	}
	for (int i = 0; i < 2000; i++) {
		pid_t pid = xfork();

		if (pid == 0)
			_exit(7);
		CHECK(reap(pid) == 7);
	}
	atomic_store(stop, 1);
	for (int i = 0; i < 3; i++)
		CHECK(reap(pids[i]) == 0);
	CHECK(umount("/disk") == 0);
	puts("PASS");
	return 0;
}

/* ---- files */

static void remove_files(int number)
{
	static char block[65536];

	for (int i = 0; i < 6; i++) {
		char name[32];
		int fd;

		snprintf(name, sizeof(name), "/disk/%d-%d", number, i);
		fd = open(name, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
		CHECK(fd >= 0);
		/*
		 * With holes, so that there are many pieces to free. A write is
		 * short where the disk is full until that has been done.
		 */
		for (int k = 0; k < 8; k++) {
			for (size_t done = 0; done < sizeof(block);) {
				ssize_t n = pwrite(fd, block + done, sizeof(block) - done,
						   (off_t)k * 200000 + done);

				CHECK(n > 0);
				done += n;
			}
		}
		if (i == 5)
			CHECK(fsync(fd) == 0);
		CHECK(unlink(name) == 0);
		close(fd);
	}
	_exit(7);
}

static int files(const char *disk)
{
	mount_disk(disk, "xfs");
	for (int round = 0; round < 100; round++) {
		pid_t pids[6];

		for (int i = 0; i < 6; i++) {
			pids[i] = xfork();
			if (pids[i] == 0)
				remove_files(i);
		}
		for (int i = 0; i < 6; i++)
			CHECK(reap(pids[i]) == 7);
	}
	CHECK(umount("/disk") == 0);
	puts("PASS");
	return 0;
}

/* ---- trap */

static int trap(int port)
{
	struct epoll_event event = { .events = EPOLLIN };
	int epoll = epoll_create1(EPOLL_CLOEXEC);
	pid_t pid;

	if (port)
		CHECK(epoll_ctl(epoll, EPOLL_CTL_ADD, listen_on(port), &event) == 0);
	pid = xfork();
	if (pid == 0) {
		pid = xfork();
		if (pid == 0) {
			if (port)
				usleep(200000); /* The first process waits by then. */
			__builtin_trap();
		}
		_exit(reap(pid));
	}
	if (port)
		epoll_wait(epoll, &event, 1, -1);
	printf("FAIL the image goes on: %d\n", reap(pid));
	return 1;
}

static const struct {
	const char *name;
	void (*run)(void);
} tests[] = {
	{ "rescue", test_rescue }, { "killed", test_killed }, { "threads", test_threads }, { "deep", test_deep },
	{ "exec", test_exec }, { "execth", test_execth }, { "execlive", test_execlive },
	{ "state", test_state }, { "spawn", test_spawn }, { "toobig", test_toobig },
	{ "orphan", test_orphan }, { "twice", test_twice }, { "busy", test_busy }, { "churn", test_churn },
};

static int is_test(const char *name)
{
	for (size_t i = 0; i < sizeof(tests) / sizeof(tests[0]); i++)
		if (strcmp(tests[i].name, name) == 0)
			return 1;
	return 0;
}

int main(int argc, char **argv)
{
	CHECK(thread_data_is_new());
	if (argc > 1 && strcmp(argv[0], "exec-child") == 0)
		return exec_child(argc, argv);
	if (argc == 2 && strcmp(argv[0], "exec-socket") == 0)
		return exec_socket(atoi(argv[1]));
	if (strcmp(argv[0], "exec-state") == 0)
		return exec_state(argv);

	setvbuf(stdout, NULL, _IOLBF, 0);
	self = argv[0];
	if (argc == 4 && strcmp(argv[1], "inetd") == 0)
		return inetd(atoi(argv[2]), atoi(argv[3]));
	if (argc > 2 && strcmp(argv[1], "args") == 0)
		return first_args(atoi(argv[2]), argv + 3);
	cpus = possible_cpus();
	if (argc == 3 && strcmp(argv[1], "refused") == 0)
		return refused(atoi(argv[2]));
	if (argc == 3 && strcmp(argv[1], "calls") == 0)
		return calls(argv[2]);
	if (argc == 3 && strcmp(argv[1], "files") == 0)
		return files(argv[2]);
	if ((argc == 2 || argc == 3) && strcmp(argv[1], "trap") == 0)
		return trap(argc == 3 ? atoi(argv[2]) : 0);
	for (int k = 1; k < argc; k++) {
		if (!is_test(argv[k])) {
			fprintf(stderr, "no test %s\n", argv[k]);
			return 2;
		}
	}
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
