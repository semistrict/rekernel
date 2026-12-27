// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// What the host (wasm2c.zig) needs C for: the kernel that wasm2c translated (uk.h), and wasm2c's
// runtime. src/native.zig includes this in the C file that it writes for each image, after the
// image's data (uk_embedded_*) and
//
//   REKERNEL_INST_ARGS   what to call wasm2c_uk_instantiate() with, of `inst` and `imports`
//   REKERNEL_IS_SNAPSHOT whether the image has the memory of a kernel that ran, for this one to go on with

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#if defined(__linux__)
#include <link.h>
#include <sys/syscall.h>
#endif
#if defined(__APPLE__) || defined(__GLIBC__)
#include <execinfo.h>
#endif
#include "uk.h"
#include "wasm-rt-impl.h"

/* ---- Where the code is ---- */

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
/*
 * By name, or by the place in the image, and never by address: the guest may read this. It is not to know where the
 * host's code is, and a machine that is replayed is to read the same again.
 */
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
    Dl_info info;
    memset(&info, 0, sizeof(info));
    char name[256] = "image";
    uintptr_t from = 0;
    if (dladdr((const void *)pc, &info) != 0) from = (uintptr_t)info.dli_fbase;
    if (info.dli_sname) {
      uk_meta_decode_wasm_sym(info.dli_sname, name, sizeof(name));
      from = (uintptr_t)info.dli_saddr;
    }
    if (from == 0 || from > pc) off = uk_meta_append_fmt(buf, cap, off, "  #%02zu  ?\n", i);
    else off = uk_meta_append_fmt(buf, cap, off, "  #%02zu  %s + 0x%lx\n", i, name, (unsigned long)(pc - from));
  }
  return off;
}
/* For uk_meta_write_trap_backtrace(): glibc loads a library at the first backtrace(), which the sandbox does not allow. */
void uk_meta_prepare_trap_backtrace(void) {
#if defined(__APPLE__) || defined(__GLIBC__)
  void *raw[1];
  (void)backtrace(raw, 1);
#endif
}
/* Not inlined: the trap handler runs on the signal stack, which has little room for this buffer. */
__attribute__((noinline)) void uk_meta_write_trap_backtrace(void) {
  char msg[4096];
  size_t n = uk_meta_format_backtrace(msg, sizeof(msg), 0, 0);
  if (n > 0) (void)write(STDERR_FILENO, msg, n);
}

/* ---- The guest's memory ---- */

/* A file of @size without a name, to map more than once. */
int uk_meta_create_shared_mem_fd(uint64_t size) {
  int fd = -1;
#if defined(__linux__)
  fd = (int)syscall(SYS_memfd_create, "rekernel-mem", 0);
  if (fd >= 0) fcntl(fd, F_SETFD, FD_CLOEXEC);
#elif defined(__APPLE__)
  /* What is written to a file goes to the disk. Shared memory does not, but nothing can write() to it. */
  for (int i = 0; fd < 0 && i < 16; i++) {
    char name[32];
    snprintf(name, sizeof(name), "/rekernel-%08x", arc4random());
    fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd >= 0) shm_unlink(name);
    else if (errno != EEXIST) break;
  }
#endif
  if (fd < 0) return -1;
  if (ftruncate(fd, (off_t)size) != 0) {
    close(fd);
    return -1;
  }
  return fd;
}
/* @fd, if it is not -1, has the size of @pages, and is the memory. */
void *uk_meta_alloc_mem(uint64_t pages, uint64_t max_pages, int fd) {
  wasm_rt_shared_memory_t *m = calloc(1, sizeof(*m));
  if (!m) return NULL;
  wasm_rt_allocate_memory_shared(m, pages, max_pages, true, 65536);
  if (fd >= 0) {
    void *mapped = mmap((void *)m->data, (size_t)m->size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, fd, 0);
    if (mapped != (void *)m->data) {
      wasm_rt_free_memory_shared(m);
      free(m);
      return NULL;
    }
  }
#if defined(__linux__) && defined(MADV_HUGEPAGE)
  madvise((void *)m->data, m->size, MADV_HUGEPAGE);
#endif
  return m;
}
void uk_meta_free_mem(void *mem) {
  wasm_rt_free_memory_shared(mem);
  free(mem);
}
uint8_t *uk_meta_mem_data(void *mem) { return (uint8_t *)((wasm_rt_shared_memory_t *)mem)->data; }
uint64_t uk_meta_mem_size(void *mem) { return ((wasm_rt_shared_memory_t *)mem)->size; }
/* A file from @phys_base on. */
int uk_meta_map_dax(void *mem, uint64_t phys_base, uint64_t map_len, uint64_t window_len, int fd, int ro) {
  return wasm_rt_map_dax_shared(mem, phys_base, map_len, window_len, fd, ro);
}
uint64_t uk_meta_min_mem_pages(void) { return wasm2c_uk_min_env_memory; }
uint64_t uk_meta_max_mem_pages(void) { return wasm2c_uk_max_env_memory; }

/* ---- What the code of all threads calls ---- */

void uk_meta_set_fuel(int64_t fuel) { wasm_rt_set_fuel(fuel); }
int64_t uk_meta_get_fuel(void) { return wasm_rt_get_fuel(); }
void uk_meta_set_fuel_handler(void (*handler)(void)) { wasm_rt_set_fuel_exhausted_handler(handler); }
/* What memory.atomic.wait32, .wait64 and .notify do: waits.zig, or replay.zig. */
void uk_meta_set_waits(uint32_t (*wait32)(void *memory, uint64_t address, uint32_t expected, int64_t timeout_ns),
                       uint32_t (*wait64)(void *memory, uint64_t address, uint64_t expected, int64_t timeout_ns),
                       uint32_t (*notify)(void *memory, uint64_t address, uint32_t count)) {
  wasm_rt_set_det_atomic_hooks((wasm_rt_det_atomic_wait32_fn)wait32, (wasm_rt_det_atomic_wait64_fn)wait64,
                               (wasm_rt_det_atomic_notify_fn)notify);
}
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

/* ---- An instance of the kernel, for one CPU ---- */

size_t uk_meta_sizeof_inst(void) { return sizeof(w2c_uk); }
/* Every module that it imports from is the CPU (machine.zig). */
void uk_meta_instantiate(void *inst, void *imports) {
  (void)imports;
  wasm2c_uk_instantiate(REKERNEL_INST_ARGS);
}
void uk_meta_free_inst(void *inst) { wasm2c_uk_free((w2c_uk *)inst); }
/* A snapshot goes on where its memory was saved, and cannot boot. It was that of a machine with one CPU, so that the
 * others are new in either case. */
#if REKERNEL_IS_SNAPSHOT
void uk_meta_start(void *inst) { w2c_uk_kw_resume((w2c_uk *)inst); }
#else
void uk_meta_start(void *inst) { w2c_uk_0x5Fstart((w2c_uk *)inst); }
#endif
void uk_meta_start_other(void *inst, uint64_t idle) { w2c_uk_kw_secondary_entry((w2c_uk *)inst, idle); }
void uk_meta_ret_from_fork(void *inst, uint64_t prev, uint64_t next) { w2c_uk_ret_from_fork((w2c_uk *)inst, prev, next); }
/* Addresses in the guest's memory. */
uint64_t uk_meta_irq_word_addr(void *inst) { return (uint64_t)*w2c_uk_wasm_host_irqs((w2c_uk *)inst); }
uint64_t uk_meta_init_flag_addr(void *inst) { return (uint64_t)*w2c_uk_0x5F_wasm_init_memory_flag((w2c_uk *)inst); }

/* ---- The image ---- */

/* Files that the assembler includes. */
extern const unsigned char uk_embedded_initrd[];
extern const unsigned char uk_embedded_snapshot[];
const uint8_t *uk_meta_embedded_initrd(void) { return uk_embedded_initrd; }
size_t uk_meta_embedded_initrd_len(void) { return uk_embedded_initrd_len; }
const uint8_t *uk_meta_embedded_snapshot(void) { return uk_embedded_snapshot; }
size_t uk_meta_embedded_snapshot_len(void) { return uk_embedded_snapshot_len; }
const char *uk_meta_embedded_cmdline(void) { return uk_embedded_cmdline; }
const char *uk_meta_embedded_ports(void) { return uk_embedded_ports; }
size_t uk_meta_embedded_mem_mib(void) { return uk_embedded_mem_mib; }

/* ---- Profiles (--pgo-gen) ---- */

#ifdef REKERNEL_PGO_GEN
extern int __llvm_profile_set_file_object(FILE *File, int EnableMerge);
extern int __llvm_profile_write_file(void);
static FILE *uk_pgo_file;
/* Before the sandbox, which lets no file be opened. */
void uk_meta_pgo_init(void) {
  const char *dir = getenv("REKERNEL_PGO_DIR");
  char path[512];
  if (!dir || !dir[0]) return;
  snprintf(path, sizeof(path), "%s/rk-%d.profraw", dir, (int)getpid());
  uk_pgo_file = fopen(path, "wb");
}
/* Once, at the end. */
void uk_meta_pgo_flush(void) {
  FILE *const file = uk_pgo_file;
  if (!file) return;
  uk_pgo_file = NULL;
  __llvm_profile_set_file_object(file, 0);
  (void)__llvm_profile_write_file();
  fflush(file);
}
#else
void uk_meta_pgo_init(void) {}
void uk_meta_pgo_flush(void) {}
#endif
