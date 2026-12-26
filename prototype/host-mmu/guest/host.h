// The host of a real guest kernel whose programs run in windows: shared by host.c and the generated programs.c.
#pragma once
#include "../hostmmu.h"
#include "uk.h"  // the guest kernel, by wasm2c

struct cpu;

// What the kernel's and each program's instance import `env` from.
struct w2c_env {
  struct cpu *cpu;
  w2c_uk *kernel;
  wasm_rt_shared_memory_t *memory;  // the guest's RAM, or the program's window
  uint64_t memory_base, table_base;
};

// A program that was compiled ahead of time. The guest's file only names it.
struct program {
  const char *name;
  size_t instance_size;
  uint64_t mem_size, mem_align;
  void (*instantiate)(void *, struct w2c_env *);
  u64 (*start)(void *, u64 sp);
  void (*init_data)(void *);
  u32 (*call_clone)(void *, u64 fn, u64 arg);
  void (*call_sighandler)(void *, u64 fn, u32 sig);
  void (*call_sigaction)(void *, u64 fn, u32 sig, u64 info, u64 uc);
  u32 *(*fork_state)(void *);  // not 0 while fork() unwinds its stack; NULL if it has no fork()
};
extern const struct program programs[];
extern const int program_count;

_Noreturn void missing_import(const char *name);
