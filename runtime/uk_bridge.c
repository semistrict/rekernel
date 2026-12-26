// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What the host (rekernel_host.zig) needs C for: the kernel that wasm2c translated (uk.h), wasm2c's
// runtime, and system headers with macros. src/native.zig includes this in the C file that it
// writes for each image, after the image's data (uk_embedded_*) and
//
//   REKERNEL_INST_ARGS   what to call wasm2c_uk_instantiate() with, of `inst` and `imports`
//   REKERNEL_HAS_*       what this kernel exports

#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/resource.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <netdb.h>
#include <stdatomic.h>
#include <time.h>
#if defined(__APPLE__)
#include <os/os_sync_wait_on_address.h>
#include <mach/mach_time.h>
extern int sandbox_init(const char *profile, uint64_t flags, char **errorbuf);
extern void sandbox_free_error(char *errorbuf);
#elif defined(__linux__)
#include <linux/futex.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#endif
#if defined(__linux__)
#include <link.h>
#include <sched.h>
#endif
#if defined(__APPLE__) || defined(__linux__)
#include <dlfcn.h>
#include <stdarg.h>
#endif
#if defined(__APPLE__) || defined(__GLIBC__)
#include <execinfo.h>
#endif
#include "uk.h"
#include "wasm-rt-exceptions.h"
#include "wasm-rt-impl.h"
static int uk_meta_hex_val(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  return -1;
}
static void uk_meta_decode_wasm_sym(const char *sym, char *out, size_t cap) {
  if (cap == 0) return;
  if (strncmp(sym, "w2c_uk_", 7) == 0) sym += 7;
  size_t j = 0;
  for (size_t i = 0; sym[i] != '\0' && j + 1 < cap;) {
    if (sym[i] == '0' && sym[i + 1] == 'x') {
      int hi = uk_meta_hex_val(sym[i + 2]);
      int lo = hi >= 0 ? uk_meta_hex_val(sym[i + 3]) : -1;
      if (hi >= 0 && lo >= 0) {
        unsigned ch = (unsigned)((hi << 4) | lo);
        if (ch >= 0x20u && ch <= 0x7eu) {
          out[j++] = (char)ch;
          i += 4;
          continue;
        }
      }
    }
    out[j++] = sym[i++];
  }
  out[j] = '\0';
}
static size_t uk_meta_append_fmt(char *buf, size_t cap, size_t off, const char *fmt, ...) {
  if (off >= cap) return cap ? cap - 1 : 0;
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(buf + off, cap - off, fmt, ap);
  va_end(ap);
  if (n < 0) return off;
  size_t next = off + (size_t)n;
  return next >= cap ? cap - 1 : next;
}
size_t uk_meta_format_backtrace(char *buf, size_t cap, uintptr_t stack_lo, uintptr_t stack_hi) {
  if (!buf || cap == 0) return 0;
  buf[0] = '\0';
  uintptr_t pcs[48];
  size_t n = 0;
  if (stack_lo < stack_hi) {
    uintptr_t fp = (uintptr_t)__builtin_frame_address(0);
    while (n < 48) {
      if (fp == 0 || (fp & (sizeof(uintptr_t) - 1u)) != 0) break;
      if (fp < stack_lo || fp + 2u * sizeof(uintptr_t) > stack_hi) break;
      const uintptr_t *frame = (const uintptr_t *)fp;
      uintptr_t next_fp = frame[0];
      uintptr_t ret_pc = frame[1];
      if (ret_pc == 0) break;
      pcs[n++] = ret_pc;
      if (next_fp <= fp || (next_fp - fp) > (2u << 20)) break;
      fp = next_fp;
    }
  }
#if defined(__APPLE__) || defined(__GLIBC__)
  if (n == 0) {
    void *raw[48];
    int cnt = backtrace(raw, 48);
    for (int i = 0; i < cnt && n < 48; i++) pcs[n++] = (uintptr_t)raw[i];
  }
#endif
  size_t off = 0;
  if (n == 0) return uk_meta_append_fmt(buf, cap, 0, "  (no frames captured)\n");
  for (size_t i = 0; i < n && off + 1 < cap; i++) {
    uintptr_t pc = pcs[i];
#if defined(__APPLE__) || defined(__linux__)
    Dl_info info;
    memset(&info, 0, sizeof(info));
    if (dladdr((const void *)pc, &info) != 0 && info.dli_sname) {
      char clean[256];
      uk_meta_decode_wasm_sym(info.dli_sname, clean, sizeof(clean));
      uintptr_t delta = pc >= (uintptr_t)info.dli_saddr ? pc - (uintptr_t)info.dli_saddr : 0;
      off = uk_meta_append_fmt(buf, cap, off, "  #%02zu  0x%016lx  %s + 0x%lx\n",
                               i, (unsigned long)pc, clean, (unsigned long)delta);
    } else if (info.dli_fname && info.dli_fbase) {
      const char *base = strrchr(info.dli_fname, '/');
      base = base ? base + 1 : info.dli_fname;
      uintptr_t delta = pc >= (uintptr_t)info.dli_fbase ? pc - (uintptr_t)info.dli_fbase : 0;
      off = uk_meta_append_fmt(buf, cap, off, "  #%02zu  0x%016lx  %s (+0x%lx)\n",
                               i, (unsigned long)pc, base, (unsigned long)delta);
    } else {
      off = uk_meta_append_fmt(buf, cap, off, "  #%02zu  0x%016lx\n", i, (unsigned long)pc);
    }
#else
    off = uk_meta_append_fmt(buf, cap, off, "  #%02zu  0x%016lx\n", i, (unsigned long)pc);
#endif
  }
  return off;
}
static _Thread_local wasm_rt_jmp_buf uk_meta_trap_jmp;
/* Not inlined: the trap handler runs on the signal stack, which has little room for this buffer. */
__attribute__((noinline)) static void uk_meta_write_trap_backtrace(void) {
  char msg[4096];
  size_t n = uk_meta_format_backtrace(msg, sizeof(msg), 0, 0);
  if (n > 0) (void)write(STDERR_FILENO, msg, n);
}
void uk_meta_trap_handler(wasm_rt_trap_t code) {
  if (getenv("REKERNEL_TRAP_BT")) uk_meta_write_trap_backtrace();
  WASM_RT_LONGJMP(uk_meta_trap_jmp, code);
}
extern const unsigned char uk_embedded_initrd[];
extern const unsigned char uk_embedded_snapshot[];
size_t uk_meta_sizeof_inst(void) { return sizeof(w2c_uk); }
static int uk_meta_shared_mem_fd = -1;
static int uk_meta_up_mmap_active = 0;
int uk_meta_create_shared_mem_fd(uint64_t size) {
  int fd = -1;
#if defined(__linux__) && defined(SYS_memfd_create)
  fd = (int)syscall(SYS_memfd_create, "rekernel-mem", 0);
  if (fd >= 0) fcntl(fd, F_SETFD, FD_CLOEXEC);
#endif
  if (fd < 0) {
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !tmp[0]) tmp = "/tmp";
    char path[512];
    int n = snprintf(path, sizeof(path), "%s/rekernel-mem-XXXXXX", tmp);
    if (n <= 0 || n >= (int)sizeof(path)) return -1;
    fd = mkstemp(path);
    if (fd >= 0) {
      unlink(path);
      fcntl(fd, F_SETFD, FD_CLOEXEC);
    }
  }
  if (fd < 0) return -1;
  if (size > 0 && ftruncate(fd, (off_t)size) != 0) {
    close(fd);
    return -1;
  }
  return fd;
}
void *uk_meta_alloc_mem_fd(uint64_t pages, uint64_t max_pages, int mem_fd) {
  uk_meta_shared_mem_fd = -1;
  uk_meta_up_mmap_active = 0;
#ifdef WASM_SMP
  wasm_rt_shared_memory_t *m = (wasm_rt_shared_memory_t *)calloc(1, sizeof(*m));
  if (!m) return NULL;
  wasm_rt_allocate_memory_shared(m, pages, max_pages, true, 65536);
  if (mem_fd >= 0) {
    if (ftruncate(mem_fd, (off_t)m->size) != 0) {
      wasm_rt_free_memory_shared(m);
      free(m);
      return NULL;
    }
    void *mapped = mmap((void *)m->data, (size_t)m->size, PROT_READ | PROT_WRITE,
                        MAP_SHARED | MAP_FIXED, mem_fd, 0);
    if (mapped != (void *)m->data) {
      wasm_rt_free_memory_shared(m);
      free(m);
      return NULL;
    }
    uk_meta_shared_mem_fd = mem_fd;
  }
#else
  wasm_rt_memory_t *m = (wasm_rt_memory_t *)calloc(1, sizeof(*m));
  if (!m) return NULL;
  wasm_rt_allocate_memory(m, pages, max_pages, true, 65536);
  if (mem_fd >= 0) {
    if (ftruncate(mem_fd, (off_t)m->size) != 0) {
      wasm_rt_free_memory(m);
      free(m);
      return NULL;
    }
    void *mapped = mmap(NULL, (size_t)m->size, PROT_READ | PROT_WRITE,
                        MAP_SHARED, mem_fd, 0);
    if (mapped == MAP_FAILED) {
      wasm_rt_free_memory(m);
      free(m);
      return NULL;
    }
    free(m->data);
    m->data = (uint8_t *)mapped;
    uk_meta_shared_mem_fd = mem_fd;
    uk_meta_up_mmap_active = 1;
  }
#endif
#if defined(__linux__) && defined(MADV_HUGEPAGE)
  madvise((void *)m->data, m->size, MADV_HUGEPAGE);
#endif
  return m;
}
void *uk_meta_alloc_mem(uint64_t pages, uint64_t max_pages) {
  return uk_meta_alloc_mem_fd(pages, max_pages, -1);
}
void uk_meta_free_mem(void *mem) {
  if (!mem) return;
#ifdef WASM_SMP
  wasm_rt_free_memory_shared((wasm_rt_shared_memory_t *)mem);
#else
  if (uk_meta_up_mmap_active) {
    wasm_rt_memory_t *m = (wasm_rt_memory_t *)mem;
    if (m->data && m->size) munmap(m->data, (size_t)m->size);
    uk_meta_up_mmap_active = 0;
  } else {
    wasm_rt_free_memory((wasm_rt_memory_t *)mem);
  }
#endif
  free(mem);
}
uint8_t *uk_meta_mem_data(void *mem) {
#ifdef WASM_SMP
  return (uint8_t *)((wasm_rt_shared_memory_t *)mem)->data;
#else
  return ((wasm_rt_memory_t *)mem)->data;
#endif
}
uint64_t uk_meta_mem_size(void *mem) {
#ifdef WASM_SMP
  return ((wasm_rt_shared_memory_t *)mem)->size;
#else
  return ((wasm_rt_memory_t *)mem)->size;
#endif
}
uint64_t uk_meta_min_mem_pages(void) {
#ifdef REKERNEL_HAS_ENV_MEM
  return wasm2c_uk_min_env_memory;
#else
  return 16;
#endif
}
uint64_t uk_meta_max_mem_pages(void) {
#ifdef REKERNEL_HAS_ENV_MEM
  return wasm2c_uk_max_env_memory;
#else
  return 65536;
#endif
}
uint32_t uk_meta_atomic_wait32(void *mem, uint64_t addr, uint32_t expected, int64_t timeout_ns) {
#ifdef WASM_SMP
  return wasm_rt_atomic_wait32((wasm_rt_shared_memory_t *)mem, addr, expected, timeout_ns);
#else
  (void)mem; (void)addr; (void)expected; (void)timeout_ns; return 2;
#endif
}
uint32_t uk_meta_atomic_notify(void *mem, uint64_t addr, uint32_t count) {
#ifdef WASM_SMP
  return wasm_rt_atomic_notify((wasm_rt_shared_memory_t *)mem, addr, count);
#else
  (void)mem; (void)addr; (void)count; return 0;
#endif
}
void uk_meta_set_fuel(int64_t fuel) { wasm_rt_set_fuel(fuel); }
int64_t uk_meta_get_fuel(void) { return wasm_rt_get_fuel(); }
void uk_meta_set_fuel_handler(void (*handler)(void)) { wasm_rt_set_fuel_exhausted_handler(handler); }
void uk_meta_set_icount_handlers(void (*on_enter)(uint64_t), void (*on_exit)(uint64_t)) { wasm_rt_set_icount_handlers(on_enter, on_exit); }
void uk_meta_set_det_atomic_hooks(
    uint32_t (*w32)(void *, uint64_t, uint32_t, int64_t),
    uint32_t (*w64)(void *, uint64_t, uint64_t, int64_t),
    uint32_t (*notify)(void *, uint64_t, uint32_t)) {
#ifdef WASM_SMP
  wasm_rt_set_det_atomic_hooks(
      (wasm_rt_det_atomic_wait32_fn)w32,
      (wasm_rt_det_atomic_wait64_fn)w64,
      (wasm_rt_det_atomic_notify_fn)notify);
#else
  (void)w32; (void)w64; (void)notify;
#endif
}
uint32_t uk_meta_futex_wait32(void *addr, uint32_t expected, int64_t timeout_ns) {
  _Atomic uint32_t *p = (_Atomic uint32_t *)addr;
  if (atomic_load_explicit(p, memory_order_acquire) != expected) return 1;
  if (timeout_ns == 0) return 2;
#if defined(__APPLE__)
  int rc;
  if (timeout_ns < 0) {
    rc = os_sync_wait_on_address(addr, expected, sizeof(uint32_t), OS_SYNC_WAIT_ON_ADDRESS_SHARED);
  } else {
    mach_timebase_info_data_t tb;
    (void)mach_timebase_info(&tb);
    uint64_t ns = (uint64_t)timeout_ns;
    uint64_t ticks = ns / tb.numer * tb.denom + (ns % tb.numer) * tb.denom / tb.numer;
    rc = os_sync_wait_on_address_with_timeout(addr, expected, sizeof(uint32_t),
      OS_SYNC_WAIT_ON_ADDRESS_SHARED, OS_CLOCK_MACH_ABSOLUTE_TIME, ticks ? ticks : 1);
  }
  if (rc >= 0) return 0;
  if (errno == ETIMEDOUT) return 2;
  return (atomic_load_explicit(p, memory_order_acquire) != expected) ? 1 : 0;
#elif defined(__linux__)
  struct timespec ts;
  struct timespec *tsp = NULL;
  if (timeout_ns > 0) {
    ts.tv_sec = (time_t)(timeout_ns / 1000000000LL);
    ts.tv_nsec = (long)(timeout_ns % 1000000000LL);
    tsp = &ts;
  }
  long rc = syscall(SYS_futex, (uint32_t *)addr, FUTEX_WAIT, expected, tsp, NULL, 0);
  if (rc == 0) return 0;
  if (errno == EAGAIN) return 1;
  if (errno == ETIMEDOUT) return 2;
  return 0;
#else
  (void)timeout_ns; return 2;
#endif
}
uint32_t uk_meta_futex_wake32(void *addr, uint32_t count) {
  if (count == 0) return 0;
#if defined(__APPLE__)
  int rc = os_sync_wake_by_address_all(addr, sizeof(uint32_t), OS_SYNC_WAKE_BY_ADDRESS_SHARED);
  return (rc == 0) ? count : 0;
#elif defined(__linux__)
  long rc = syscall(SYS_futex, (uint32_t *)addr, FUTEX_WAKE, (int)count, NULL, NULL, 0);
  return (rc > 0) ? (uint32_t)rc : 0;
#else
  (void)addr; (void)count; return 0;
#endif
}
/* The private memory of the VM's processes, and the file with what is in it at the start of a
 * program. */
static int uk_meta_cow_taken = 0; /* by a VM */
static int uk_meta_cow_fd = -1;
static uint8_t *uk_meta_cow_base = NULL;
static uint64_t uk_meta_cow_offset = 0;
static uint64_t uk_meta_cow_size = 0;
static uint64_t uk_meta_cow_last_nz_end = 0;
static uint64_t uk_meta_cow_heap_off = 0;
static uint64_t uk_meta_cow_heap_len = 0;
#if defined(__linux__) && defined(MADV_HUGEPAGE)
static int uk_meta_text_hp_cb(struct dl_phdr_info *info, size_t size, void *data) {
  (void)size; (void)data;
  if (info->dlpi_name && info->dlpi_name[0] != '\0') return 0;
  long ps = sysconf(_SC_PAGESIZE);
  if (ps <= 0) return 0;
  for (ElfW(Half) i = 0; i < info->dlpi_phnum; i++) {
    const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
    if (ph->p_type == PT_LOAD && (ph->p_flags & PF_X) && ph->p_memsz >= (2u << 20)) {
      uintptr_t start = (uintptr_t)(info->dlpi_addr + ph->p_vaddr) & ~((uintptr_t)ps - 1u);
      uintptr_t end = ((uintptr_t)(info->dlpi_addr + ph->p_vaddr + ph->p_memsz) + (uintptr_t)ps - 1u) & ~((uintptr_t)ps - 1u);
      if (end > start) (void)madvise((void *)start, (size_t)(end - start), MADV_HUGEPAGE);
    }
  }
  return 0;
}
#endif
/* The program is mostly the guest's code. */
void uk_meta_hugepage_text(void) {
#if defined(__linux__) && defined(MADV_HUGEPAGE)
  dl_iterate_phdr(uk_meta_text_hp_cb, NULL);
#endif
}
/* The next VM of this process has memory of its own. */
void uk_meta_close_cow(void) {
  if (uk_meta_cow_fd >= 0) close(uk_meta_cow_fd);
  uk_meta_cow_fd = -1;
  uk_meta_cow_base = NULL;
  uk_meta_cow_offset = uk_meta_cow_size = uk_meta_cow_last_nz_end = 0;
  uk_meta_cow_heap_off = uk_meta_cow_heap_len = 0;
  __atomic_store_n(&uk_meta_cow_taken, 0, __ATOMIC_RELEASE);
}
/* Before the sandbox, which lets no file be opened. Fails while another VM has it. */
int uk_meta_open_cow(void) {
  if (__atomic_exchange_n(&uk_meta_cow_taken, 1, __ATOMIC_ACQUIRE)) { errno = EBUSY; return -1; }
  uk_meta_cow_fd = uk_meta_create_shared_mem_fd(0);
  if (uk_meta_cow_fd >= 0) return 0;
  int e = errno;
  uk_meta_close_cow();
  errno = e;
  return -1;
}
static int uk_meta_pwrite_all(int fd, const uint8_t *buf, size_t len, off_t off) {
  size_t done = 0;
  while (done < len) {
    ssize_t n = pwrite(fd, buf + done, len - done, off + (off_t)done);
    if (n < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    if (n == 0) return -1;
    done += (size_t)n;
  }
  return 0;
}
static int uk_meta_page_nonzero(const uint8_t *p, size_t len) {
  const uint64_t *w = (const uint64_t *)p;
  size_t nw = len / sizeof(uint64_t);
  for (size_t i = 0; i < nw; i++) {
    if (w[i] != 0) return 1;
  }
  for (size_t i = nw * sizeof(uint64_t); i < len; i++) {
    if (p[i] != 0) return 1;
  }
  return 0;
}
int uk_meta_configure_cow(void *mem, uint64_t cow_offset, uint64_t cow_size) {
#ifdef WASM_SMP
  wasm_rt_shared_memory_t *m = (wasm_rt_shared_memory_t *)mem;
  if (!m || !m->data || cow_size == 0 || uk_meta_cow_fd < 0) return -1;
  uint64_t ram_bytes = (m->ram_size != 0 && m->ram_size <= m->size) ? m->ram_size : m->size;
  if (cow_offset > ram_bytes || cow_size > ram_bytes - cow_offset) return -1;
  long ps = sysconf(_SC_PAGESIZE);
  if (ps <= 0 || (cow_offset % (uint64_t)ps) != 0 || (cow_size % (uint64_t)ps) != 0) return -1;
  uint8_t *base = (uint8_t *)m->data;
  /* Populate sparse pristine COW backing fd: skip all-zero .uk.user.bss pages
   * except the final page (so file size == cow_size) so BSS stays sparse in tmpfs. */
  size_t step = (size_t)ps;
  uint64_t last_nz_end = cow_offset;
  for (uint64_t off = 0; off < cow_size; off += step) {
    int is_last = (off + step >= cow_size);
    int nz = uk_meta_page_nonzero(base + cow_offset + off, step);
    if (nz) last_nz_end = cow_offset + off + step;
    if (is_last || nz) {
      if (uk_meta_pwrite_all(uk_meta_cow_fd, base + cow_offset + off, step, (off_t)off) != 0) {
        return -1;
      }
    }
  }
  if (mmap(base + cow_offset, (size_t)cow_size, PROT_READ | PROT_WRITE,
           MAP_PRIVATE | MAP_FIXED, uk_meta_cow_fd, 0) != (void *)(base + cow_offset)) {
    return -1;
  }
  uk_meta_cow_base = base + cow_offset;
  uk_meta_cow_offset = cow_offset;
  uk_meta_cow_size = cow_size;
  uk_meta_cow_last_nz_end = last_nz_end;
  uk_meta_cow_heap_off = 0;
  uk_meta_cow_heap_len = 0;
#if defined(__APPLE__)
  if (uk_meta_shared_mem_fd >= 0) {
    if (cow_offset > 0) {
      if (mmap(base, (size_t)cow_offset, PROT_READ | PROT_WRITE,
               MAP_SHARED | MAP_FIXED, uk_meta_shared_mem_fd, 0) != (void *)base) return -1;
    }
    uint64_t tail_off = cow_offset + cow_size;
    if (tail_off < ram_bytes) {
      if (mmap(base + tail_off, (size_t)(ram_bytes - tail_off), PROT_READ | PROT_WRITE,
               MAP_SHARED | MAP_FIXED, uk_meta_shared_mem_fd, (off_t)tail_off) != (void *)(base + tail_off)) return -1;
    }
    close(uk_meta_shared_mem_fd);
    uk_meta_shared_mem_fd = -1;
  }
#endif
  return 0;
#else
  (void)mem; (void)cow_offset; (void)cow_size; return -1;
#endif
}
/* Forget what was written to private memory: it is as in @fd again, or zero without one. */
static int uk_meta_forget(uint8_t *addr, size_t len, int fd, off_t off) {
  if (len == 0) return 0;
#if defined(__linux__) && defined(MADV_DONTNEED)
  if (madvise(addr, len, MADV_DONTNEED) == 0) return 0;
#endif
  return mmap(addr, len, PROT_READ | PROT_WRITE,
              MAP_PRIVATE | MAP_FIXED | (fd < 0 ? MAP_ANONYMOUS : 0), fd, off) == (void *)addr ? 0 : -1;
}
/* Give [reset_offset, +size) of the private memory back as it was in the snapshot.
 * reset_size: bits 0-47 the size, bit 62 the heap too, bit 63 take the snapshot
 * instead, with bits 48-60 the main stack's size in 64 KiB (it is not heap). */
int uk_meta_reset_cow(uint64_t reset_offset, uint64_t reset_size) {
#ifdef WASM_SMP
  if (!uk_meta_cow_base || uk_meta_cow_size == 0 || uk_meta_cow_fd < 0) return -1;
  long ps = sysconf(_SC_PAGESIZE);
  if (ps <= 0) return -1;
  int is_snapshot = ((reset_size & (1ULL << 63)) != 0);
  int reset_heap = ((reset_size & (1ULL << 62)) != 0);
  uint64_t stack_reserve = is_snapshot ? (((reset_size >> 48) & 0x1fffULL) << 16) : 0ULL;
  uint64_t raw_size = reset_size & ((1ULL << 48) - 1ULL);
  uint64_t cow_end = uk_meta_cow_offset + uk_meta_cow_size;
  uint64_t lo = reset_offset;
  uint64_t hi = reset_offset + raw_size;
  if (lo < uk_meta_cow_offset) lo = uk_meta_cow_offset;
  if (hi > cow_end) hi = cow_end;
  lo &= ~((uint64_t)ps - 1ULL);
  hi = (hi + (uint64_t)ps - 1ULL) & ~((uint64_t)ps - 1ULL);
  if (hi > cow_end) hi = cow_end;
  if (raw_size == 0 || hi < lo) hi = lo;
  uint64_t rel = lo - uk_meta_cow_offset;
  size_t len = (size_t)(hi - lo);
  uint8_t *addr = uk_meta_cow_base + rel;
  if (is_snapshot) {
    /* Refresh pristine snapshot in uk_meta_cow_fd (captures post-uk_priv_init
     * kernel state such as uk_priv_cur/uk_priv_end before userland starts). */
    size_t step = (size_t)ps;
    for (size_t off = 0; off < len; off += step) {
      if (uk_meta_page_nonzero(addr + off, step)) {
        if (uk_meta_pwrite_all(uk_meta_cow_fd, addr + off, step, (off_t)(rel + off)) != 0) {
          return -1;
        }
      }
    }
    /* Remap the all-zero dynamic COW heap [hstart .. hend) as MAP_PRIVATE | MAP_ANONYMOUS
     * with MADV_HUGEPAGE so parallel forked children allocate 2 MiB THPs with zero
     * shared memfd inode contention or 4 KiB page-fault storms. Exclude the top
     * stack_reserve region [hend .. cow_end) where PID 1's live user stack sits. */
    uint64_t hstart = hi > uk_meta_cow_last_nz_end ? hi : uk_meta_cow_last_nz_end;
    hstart = (hstart + 65535ULL) & ~65535ULL;
    uint64_t hend = (stack_reserve < cow_end) ? (cow_end - stack_reserve) : cow_end;
    if (hstart < hend) {
      uint64_t hlen = hend - hstart;
      uint8_t *haddr = uk_meta_cow_base + (hstart - uk_meta_cow_offset);
      if (mmap(haddr, (size_t)hlen, PROT_READ | PROT_WRITE,
               MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) != (void *)haddr) return -1;
#if defined(__linux__) && defined(MADV_HUGEPAGE)
      (void)madvise(haddr, (size_t)hlen, MADV_HUGEPAGE);
#endif
      uk_meta_cow_heap_off = hstart;
      uk_meta_cow_heap_len = hlen;
    }
    return 0;
  }
  if (uk_meta_forget(addr, len, uk_meta_cow_fd, (off_t)rel) != 0) return -1;
  if (!reset_heap || uk_meta_cow_heap_len == 0) return 0;
  return uk_meta_forget(uk_meta_cow_base + (uk_meta_cow_heap_off - uk_meta_cow_offset),
                        (size_t)uk_meta_cow_heap_len, -1, 0);
#else
  (void)reset_offset; (void)reset_size;
  return -1;
#endif
}
int uk_meta_apply_cc_sandbox(const char *job_dir) {
  struct rlimit rl;
  rl.rlim_cur = 120; rl.rlim_max = 120;
  setrlimit(RLIMIT_CPU, &rl);
  rl.rlim_cur = 512ULL * 1024 * 1024; rl.rlim_max = 512ULL * 1024 * 1024;
  setrlimit(RLIMIT_FSIZE, &rl);
#if defined(__APPLE__)
  char resolved[1024];
  const char *wdir = job_dir ? job_dir : "/tmp";
  if (realpath(wdir, resolved) != NULL) wdir = resolved;
  char prof[2048];
  /* Deny all network and all host writes outside the single ephemeral job_dir. */
  int n = snprintf(prof, sizeof(prof),
    "(version 1)\n"
    "(allow default)\n"
    "(deny network*)\n"
    "(deny file-write*)\n"
    "(allow file-write* (subpath \"%s\"))\n"
    "(allow file-write* (literal \"/dev/null\"))\n",
    wdir);
  if (n <= 0 || n >= (int)sizeof(prof)) return -1;
  char *err = NULL;
  int rc = sandbox_init(prof, 0, &err);
  if (err) sandbox_free_error(err);
  return rc;
#elif defined(__linux__)
  (void)job_dir;
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return -1;
  /* Block network socket creation (socket/connect/bind/listen/accept/accept4) via seccomp-bpf. */
#if defined(__x86_64__)
  const uint32_t nr_socket = 41, nr_connect = 42, nr_accept = 43, nr_bind = 49, nr_listen = 50, nr_accept4 = 288;
#elif defined(__aarch64__)
  const uint32_t nr_socket = 198, nr_connect = 203, nr_accept = 202, nr_bind = 200, nr_listen = 201, nr_accept4 = 242;
#else
  return 0;
#endif
  struct sock_filter filter[] = {
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, (uint32_t)offsetof(struct seccomp_data, nr)),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr_socket, 5, 0),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr_connect, 4, 0),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr_accept, 3, 0),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr_bind, 2, 0),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr_listen, 1, 0),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, nr_accept4, 0, 1),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
  };
  struct sock_fprog prog = { (unsigned short)(sizeof(filter) / sizeof(filter[0])), filter };
  return prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog, 0, 0);
#else
  (void)job_dir;
  return 0;
#endif
}
int uk_meta_map_dax(void *mem, uint64_t phys_base, uint64_t map_len, uint64_t window_len, int fd, int ro) {
#ifdef WASM_SMP
  return wasm_rt_map_dax_shared((wasm_rt_shared_memory_t *)mem, phys_base, map_len, window_len, fd, ro);
#else
  (void)mem; (void)phys_base; (void)map_len; (void)window_len; (void)fd; (void)ro; return -1;
#endif
}
/* Every module that it imports from is the CPU (rekernel_host.zig). */
void uk_meta_instantiate(void *inst, void *imports) {
  (void)imports;
  wasm2c_uk_instantiate(REKERNEL_INST_ARGS);
}
void uk_meta_free_inst(void *inst) { wasm2c_uk_free((w2c_uk *)inst); }
void uk_meta_start(void *inst) {
#ifdef REKERNEL_HAS_START
  w2c_uk_0x5Fstart((w2c_uk *)inst);
#else
  (void)inst;
#endif
}
void uk_meta_resume(void *inst) {
#ifdef REKERNEL_HAS_RESUME
  w2c_uk_kw_resume((w2c_uk *)inst);
#else
  (void)inst;
#endif
}
void uk_meta_secondary_entry(void *inst, uint64_t idle) {
#ifdef REKERNEL_HAS_SEC_ENTRY
  w2c_uk_kw_secondary_entry((w2c_uk *)inst, idle);
#else
  (void)inst; (void)idle;
#endif
}
void uk_meta_secondary_resume(void *inst, uint64_t idle) {
#ifdef REKERNEL_HAS_SEC_RESUME
  w2c_uk_kw_secondary_resume((w2c_uk *)inst, idle);
#else
  (void)inst; (void)idle;
#endif
}
void uk_meta_ret_from_fork(void *inst, uint64_t prev, uint64_t next) {
#ifdef REKERNEL_HAS_RET_FROM_FORK
  w2c_uk_ret_from_fork((w2c_uk *)inst, prev, next);
#else
  (void)inst; (void)prev; (void)next;
#endif
}
uint64_t uk_meta_irq_word_addr(void *inst) {
#ifdef REKERNEL_HAS_HOST_IRQS
  return (uint64_t)*w2c_uk_wasm_host_irqs((w2c_uk *)inst);
#else
  (void)inst; return 0;
#endif
}
uint64_t uk_meta_init_flag_addr(void *inst) {
#ifdef REKERNEL_HAS_INIT_FLAG
  return (uint64_t)*w2c_uk_0x5F_wasm_init_memory_flag((w2c_uk *)inst);
#else
  (void)inst; return 0;
#endif
}
static _Thread_local sigjmp_buf tls_exit_jmp;
static _Thread_local int tls_exit_code = 0;
void uk_meta_exit_longjmp(int kind, int code) {
  tls_exit_code = code;
  siglongjmp(tls_exit_jmp, kind);
}
int uk_meta_run_guarded(void (*fn)(void *), void *arg, int *trap_out, int *exit_code_out) {
  int trap = WASM_RT_SETJMP(uk_meta_trap_jmp);
  if (trap != 0) { if (trap_out) *trap_out = trap; return -1; }
  int ex = sigsetjmp(tls_exit_jmp, 0);
  if (ex != 0) { if (exit_code_out) *exit_code_out = tls_exit_code; return ex; }
  fn(arg);
  return 0;
}
void *uk_meta_get_unwind_target(void) { return (void *)wasm_rt_get_unwind_target(); }
void uk_meta_set_unwind_target(void *t) { wasm_rt_set_unwind_target((WASM_RT_UNWIND_TARGET *)t); }
const uint8_t *uk_meta_embedded_initrd(void) { return uk_embedded_initrd; }
size_t uk_meta_embedded_initrd_len(void) { return uk_embedded_initrd_len; }
const uint8_t *uk_meta_embedded_snapshot(void) { return uk_embedded_snapshot; }
size_t uk_meta_embedded_snapshot_len(void) { return uk_embedded_snapshot_len; }
const char *uk_meta_embedded_cmdline(void) { return uk_embedded_cmdline; }
const char *uk_meta_embedded_ports(void) { return uk_embedded_ports; }
size_t uk_meta_embedded_mem_mib(void) { return uk_embedded_mem_mib; }
static int uk_meta_errno_to_linux(int e) {
  switch (e) {
    case 0: return 0;
    case EACCES: case EPERM: return 13;
    case EINVAL: return 22;
    case EAGAIN: return 11;
    case EINPROGRESS: return 115;
    case ECONNREFUSED: return 111;
    case EHOSTUNREACH: return 113;
    case ENETUNREACH: return 101;
    case ETIMEDOUT: return 110;
    case ECONNRESET: return 104;
    case EPIPE: return 32;
    case EAFNOSUPPORT: return 97;
    case EPROTONOSUPPORT: return 93;
    case EMFILE: case ENFILE: return 24;
    default: return 5;
  }
}
int uk_meta_send_fd(int sock, const void *buf, size_t len, int fd) {
  struct iovec iov = { (void *)buf, len };
  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;
  char cbuf[CMSG_SPACE(sizeof(int))];
  if (fd >= 0) {
    memset(cbuf, 0, sizeof(cbuf));
    msg.msg_control = cbuf;
    msg.msg_controllen = sizeof(cbuf);
    struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
    cm->cmsg_level = SOL_SOCKET;
    cm->cmsg_type = SCM_RIGHTS;
    cm->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(cm), &fd, sizeof(int));
  }
  ssize_t n;
  do { n = sendmsg(sock, &msg, 0); } while (n < 0 && errno == EINTR);
  return (n == (ssize_t)len) ? 0 : -1;
}
int uk_meta_recv_fd(int sock, void *buf, size_t len, int *fd_out) {
  if (fd_out) *fd_out = -1;
  struct iovec iov = { buf, len };
  char cbuf[CMSG_SPACE(sizeof(int))];
  struct msghdr msg;
  memset(&msg, 0, sizeof(msg));
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;
  msg.msg_control = cbuf;
  msg.msg_controllen = sizeof(cbuf);
  ssize_t n;
  do { n = recvmsg(sock, &msg, 0); } while (n < 0 && errno == EINTR);
  if (n != (ssize_t)len) return -1;
  for (struct cmsghdr *cm = CMSG_FIRSTHDR(&msg); cm; cm = CMSG_NXTHDR(&msg, cm)) {
    if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SCM_RIGHTS &&
        cm->cmsg_len >= CMSG_LEN(sizeof(int))) {
      int rfd = -1;
      memcpy(&rfd, CMSG_DATA(cm), sizeof(int));
      if (rfd >= 0) {
        fcntl(rfd, F_SETFD, FD_CLOEXEC);
        if (fd_out) *fd_out = rfd; else close(rfd);
      }
      break;
    }
  }
  return 0;
}
int uk_meta_get_so_error(int fd) {
  int err = 0;
  socklen_t slen = sizeof(err);
  if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &slen) != 0)
    return uk_meta_errno_to_linux(errno);
  return uk_meta_errno_to_linux(err);
}
int uk_meta_broker_connect(int linux_af, int sock_type, const uint8_t *addr16, uint16_t port_be, int nonblock, int *out_fd) {
  if (out_fd) *out_fd = -1;
  int host_af = (linux_af == 2) ? AF_INET : ((linux_af == 10) ? AF_INET6 : -1);
  int host_type = (sock_type == 1) ? SOCK_STREAM : ((sock_type == 2) ? SOCK_DGRAM : -1);
  if (host_af < 0 || host_type < 0) return -97;
  int fd = socket(host_af, host_type, 0);
  if (fd < 0) return -uk_meta_errno_to_linux(errno);
  int fl = fcntl(fd, F_GETFL, 0);
  if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  if (host_type == SOCK_STREAM) {
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
  }
  struct sockaddr_storage ss;
  socklen_t slen = 0;
  memset(&ss, 0, sizeof(ss));
  if (host_af == AF_INET) {
    struct sockaddr_in *sin = (struct sockaddr_in *)&ss;
    sin->sin_family = AF_INET;
    sin->sin_port = port_be;
    memcpy(&sin->sin_addr, addr16, 4);
    slen = sizeof(*sin);
  } else {
    struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)&ss;
    sin6->sin6_family = AF_INET6;
    sin6->sin6_port = port_be;
    memcpy(&sin6->sin6_addr, addr16, 16);
    slen = sizeof(*sin6);
  }
  int rc = connect(fd, (struct sockaddr *)&ss, slen);
  if (rc == 0) {
    if (out_fd) *out_fd = fd;
    return 0;
  }
  int e = errno;
  if (e == EINPROGRESS) {
    if (nonblock) {
      if (out_fd) *out_fd = fd;
      return 1;
    }
    struct pollfd pfd = { fd, POLLOUT, 0 };
    int pr;
    do { pr = poll(&pfd, 1, 15000); } while (pr < 0 && errno == EINTR);
    if (pr <= 0) {
      close(fd);
      return -110;
    }
    int so_err = 0;
    socklen_t elen = sizeof(so_err);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &elen) != 0 || so_err != 0) {
      close(fd);
      return -uk_meta_errno_to_linux(so_err ? so_err : errno);
    }
    if (out_fd) *out_fd = fd;
    return 0;
  }
  close(fd);
  return -uk_meta_errno_to_linux(e);
}
int uk_meta_resolve_host(const char *host, uint8_t *out_af, uint8_t *out_addrs16, int max_addrs) {
  struct addrinfo hints, *res = NULL;
  memset(&hints, 0, sizeof(hints));
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  if (getaddrinfo(host, NULL, &hints, &res) != 0 || !res) return 0;
  int count = 0;
  for (struct addrinfo *p = res; p && count < max_addrs; p = p->ai_next) {
    if (p->ai_family == AF_INET) {
      struct sockaddr_in *sin = (struct sockaddr_in *)p->ai_addr;
      out_af[count] = 2;
      memset(out_addrs16 + count * 16, 0, 16);
      memcpy(out_addrs16 + count * 16, &sin->sin_addr, 4);
      count++;
    } else if (p->ai_family == AF_INET6) {
      struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)p->ai_addr;
      out_af[count] = 10;
      memcpy(out_addrs16 + count * 16, &sin6->sin6_addr, 16);
      count++;
    }
  }
  freeaddrinfo(res);
  return count;
}
#ifdef REKERNEL_PGO_GEN
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
extern void __llvm_profile_set_filename(const char *Name);
extern int __llvm_profile_set_file_object(FILE *File, int EnableMerge);
extern int __llvm_profile_write_file(void);
#define UK_PGO_MAX_SLOTS 256
static FILE *uk_pgo_files[UK_PGO_MAX_SLOTS];
static volatile int *uk_pgo_slot = NULL;
void uk_meta_pgo_init(void) {
  const char *dir = getenv("REKERNEL_PGO_DIR");
  if (!dir || !dir[0]) return;
  void *p = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
  if (p == MAP_FAILED) return;
  uk_pgo_slot = (volatile int *)p;
  *uk_pgo_slot = 0;
  for (int i = 0; i < UK_PGO_MAX_SLOTS; i++) {
    char buf[512];
    snprintf(buf, sizeof(buf), "%s/rk-%03d.profraw", dir, i);
    uk_pgo_files[i] = fopen(buf, "wb");
  }
}
void uk_meta_pgo_flush(void) {
  if (!uk_pgo_slot) return;
  int slot = __sync_fetch_and_add(uk_pgo_slot, 1);
  if (slot < 0 || slot >= UK_PGO_MAX_SLOTS || !uk_pgo_files[slot]) return;
  __llvm_profile_set_filename("rk.profraw");
  __llvm_profile_set_file_object(uk_pgo_files[slot], 0);
  (void)__llvm_profile_write_file();
  fflush(uk_pgo_files[slot]);
}
#else
void uk_meta_pgo_init(void) {}
void uk_meta_pgo_flush(void) {}
#endif
