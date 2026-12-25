// Throwaway prototype: guest programs in host-MMU windows, one host process. See README.md.
// The "guest kernel" here is a stub: a page allocator and one flat page table per window.
#pragma once
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef MAP_POPULATE
#define MAP_POPULATE 0
#endif
#ifndef MAP_NORESERVE
#define MAP_NORESERVE 0
#endif
#ifndef MAP_ANONYMOUS
#define MAP_ANONYMOUS MAP_ANON
#endif

#define MAX_WORKERS 64
#define WINDOW_BYTES (1ull << 32)

static inline double now_us(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1e6 + t.tv_nsec / 1e3;
}

static inline void die(const char *what) {
  perror(what);
  _exit(1);
}

static inline void *must_map(void *at, size_t len, int prot, int flags, int fd, off_t off) {
  void *p = mmap(at, len, prot, flags, fd, off);
  if (p == MAP_FAILED) die("mmap");
  return p;
}

// Shared by threads and forked workers alike.
static inline void *shared_zeroed(size_t len) {
  return must_map(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
}

static inline int ram_file(size_t bytes) {
#ifdef __linux__
  int fd = memfd_create("guest-ram", MFD_CLOEXEC);
#else
  char name[64];
  snprintf(name, sizeof name, "/rkmmu%d", getpid());
  int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
  shm_unlink(name);
#endif
  if (fd < 0) die("guest RAM file");
  if (ftruncate(fd, bytes)) die("ftruncate");
  return fd;
}

// xorshift: the same sequence on every host.
static inline uint64_t rnd(uint64_t *s) {
  uint64_t x = *s;
  x ^= x << 13;
  x ^= x >> 7;
  x ^= x << 17;
  return *s = x;
}
