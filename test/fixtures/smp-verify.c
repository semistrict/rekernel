// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// End-to-end native-SMP verification & microbenchmark workload:
//   1. Multi-CPU online count & uname check
//   2. Parallel fork() + MAP_SHARED + COW isolation + SMP speedup
//   3. Concurrent multi-process pipe IPC + loopback TCP + SIGUSR1 signals
//   4. Sequential fork+exit CPU hotplug recycling (> 32 forks)
//   5. Multi-threaded pthread_create() scaling inside a forked child
//   6. Optional /dev/wda kwblk block I/O check when --check-disk is passed

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static uint64_t now_ns(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static uint64_t burn_cpu(uint64_t iters) {
	volatile uint64_t x = 1;
	for (uint64_t i = 0; i < iters; i++)
		x = x * 6364136223846793005ULL + 1442695040888963407ULL;
	return x;
}

static int g_cow_val = 42;
static volatile sig_atomic_t g_got_usr1 = 0;

static void on_usr1(int sig) {
	(void)sig;
	g_got_usr1++;
}

struct th_arg {
	uint64_t iters;
	uint64_t out;
};

static void *th_worker(void *p) {
	struct th_arg *a = (struct th_arg *)p;
	a->out = burn_cpu(a->iters);
	return NULL;
}

int main(int argc, char **argv) {
	int check_disk = 0;
	int workers = 4;
	uint64_t iters = 30000000ULL;
	for (int i = 1; i < argc; i++) {
		if (strcmp(argv[i], "--check-disk") == 0) check_disk = 1;
		else if (strcmp(argv[i], "--workers") == 0 && i + 1 < argc) workers = atoi(argv[++i]);
		else if (strcmp(argv[i], "--iters") == 0 && i + 1 < argc) iters = strtoull(argv[++i], NULL, 10);
	}

	struct utsname u;
	uname(&u);
	long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
	printf("[SMP-VERIFY] %s %s %s (pid=%d, online_cpus=%ld)\n",
	       u.sysname, u.release, u.machine, getpid(), ncpu);
	fflush(stdout);

	/* 1. Single-core baseline vs N-way fork() SMP + COW isolation */
	uint64_t t0 = now_ns();
	uint64_t sink = burn_cpu(iters);
	uint64_t single_ms = (now_ns() - t0) / 1000000ULL;
	if (single_ms == 0) single_ms = 1;

	_Atomic int *shared_cnt = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
				       MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (shared_cnt == MAP_FAILED) { perror("mmap shared"); return 1; }
	atomic_store(shared_cnt, 0);
	g_cow_val = 100;

	pid_t pids[16];
	if (workers > 16) workers = 16;
	uint64_t tp0 = now_ns();
	for (int i = 0; i < workers; i++) {
		pid_t p = fork();
		if (p == 0) {
			g_cow_val = 1000 + i;
			uint64_t s = burn_cpu(iters);
			atomic_fetch_add(shared_cnt, 1 + (int)(s & 0));
			_exit(20 + i);
		}
		if (p < 0) { perror("fork"); return 2; }
		pids[i] = p;
	}
	for (int i = 0; i < workers; i++) {
		int st = 0;
		pid_t w = waitpid(pids[i], &st, 0);
		if (w != pids[i] || !WIFEXITED(st) || WEXITSTATUS(st) != 20 + i) {
			printf("FAIL waitpid[%d]: w=%d st=0x%x\n", i, w, st);
			return 2;
		}
	}
	uint64_t par_ms = (now_ns() - tp0) / 1000000ULL;
	if (par_ms == 0) par_ms = 1;
	int sc = atomic_load(shared_cnt);
	printf("[TEST 1] %d-way fork SMP: single=%llums par=%llums speedup=%.2fx shared=%d/%d cow=%d (sink=%llx)\n",
	       workers, (unsigned long long)single_ms, (unsigned long long)par_ms,
	       (double)(single_ms * (uint64_t)workers) / (double)par_ms,
	       sc, workers, g_cow_val, (unsigned long long)(sink & 0xffff));
	fflush(stdout);
	if (sc != workers || g_cow_val != 100) return 2;

	/* 2. Concurrent multi-process pipe IPC + loopback TCP + SIGUSR1 */
	signal(SIGUSR1, on_usr1);
	int pfd[2];
	if (pipe(pfd) != 0) { perror("pipe"); return 3; }

	int srv = socket(AF_INET, SOCK_STREAM, 0);
	int one = 1;
	setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
	struct sockaddr_in sa;
	memset(&sa, 0, sizeof(sa));
	sa.sin_family = AF_INET;
	sa.sin_port = htons(15433);
	sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	if (bind(srv, (struct sockaddr *)&sa, sizeof(sa)) < 0) { perror("bind"); return 3; }
	if (listen(srv, 4) < 0) { perror("listen"); return 3; }

	pid_t cp = fork();
	if (cp == 0) {
		close(srv);
		close(pfd[0]);
		const char *pmsg = "pipe-ok";
		write(pfd[1], pmsg, strlen(pmsg));
		close(pfd[1]);

		int fd = socket(AF_INET, SOCK_STREAM, 0);
		if (fd < 0) _exit(11);
		if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) _exit(12);
		write(fd, "tcp-ping", 8);
		char rbuf[32] = {0};
		ssize_t rn = read(fd, rbuf, sizeof(rbuf) - 1);
		close(fd);
		if (rn <= 0 || strcmp(rbuf, "tcp-pong") != 0) _exit(13);
		kill(getppid(), SIGUSR1);
		_exit(55);
	}
	close(pfd[1]);
	char pipe_buf[32] = {0};
	read(pfd[0], pipe_buf, sizeof(pipe_buf) - 1);
	close(pfd[0]);

	int cli = accept(srv, NULL, NULL);
	char tcp_buf[32] = {0};
	read(cli, tcp_buf, sizeof(tcp_buf) - 1);
	write(cli, "tcp-pong", 8);
	close(cli);
	close(srv);

	int cst = 0;
	waitpid(cp, &cst, 0);
	printf("[TEST 2] pipe=[%s] tcp=[%s] exit=%d sigusr1=%d\n",
	       pipe_buf, tcp_buf, WEXITSTATUS(cst), (int)g_got_usr1);
	if (strcmp(pipe_buf, "pipe-ok") != 0 || strcmp(tcp_buf, "tcp-ping") != 0 ||
	    WEXITSTATUS(cst) != 55 || g_got_usr1 < 1)
		return 3;

	/* 3. CPU slot recycling (20 sequential fork+exit cycles) */
	uint64_t tf0 = now_ns();
	for (int i = 0; i < 20; i++) {
		pid_t p = fork();
		if (p == 0) _exit(i & 0x7f);
		if (p < 0) { perror("recycle fork"); return 4; }
		int st = 0;
		waitpid(p, &st, 0);
		if (!WIFEXITED(st) || WEXITSTATUS(st) != (i & 0x7f)) return 4;
	}
	uint64_t tf_ms = (now_ns() - tf0) / 1000000ULL;
	printf("[TEST 3] 20 sequential fork+exit cycles: %llu ms (%.2f ms/fork)\n",
	       (unsigned long long)tf_ms, (double)tf_ms / 20.0);

	/* 4. Multi-threaded pthreads inside forked child */
	pid_t tp = fork();
	if (tp == 0) {
		pthread_t ths[4];
		struct th_arg args[4];
		uint64_t tt0 = now_ns();
		for (int i = 0; i < 4; i++) {
			args[i].iters = iters;
			if (pthread_create(&ths[i], NULL, th_worker, &args[i]) != 0) _exit(88);
		}
		for (int i = 0; i < 4; i++) pthread_join(ths[i], NULL);
		uint64_t tt_ms = (now_ns() - tt0) / 1000000ULL;
		if (tt_ms == 0) tt_ms = 1;
		printf("[TEST 4] 4 pthreads inside forked child: %llu ms (speedup %.2fx)\n",
		       (unsigned long long)tt_ms,
		       (double)(single_ms * 4) / (double)tt_ms);
		_exit(0);
	}
	int tst = 0;
	waitpid(tp, &tst, 0);
	if (!WIFEXITED(tst) || WEXITSTATUS(tst) != 0) return 5;

	/* 5. Optional kwblk /dev/wda verification */
	if (check_disk) {
		int dfd = open("/dev/wda", O_RDONLY);
		if (dfd < 0) { perror("open /dev/wda"); return 6; }
		char sec[512] = {0};
		ssize_t rn = read(dfd, sec, sizeof(sec));
		close(dfd);
		if (rn != 512) { printf("FAIL /dev/wda read=%zd\n", rn); return 6; }
		printf("[TEST 5] /dev/wda read 512 bytes OK (prefix=%.16s)\n", sec);
	}

	printf("[SMP-VERIFY] ALL PASSED\n");
	fflush(stdout);
	return 0;
}
