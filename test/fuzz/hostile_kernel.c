// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// A guest's kernel that somebody else took over: in place of Linux, `rekernel seal --kernel` seals this one. It asks
// the host for all that a kernel can ask, with arguments that no kernel would give, and on all CPUs at once. Whatever
// it does, the host has to go on, or end the machine in good order. Its command line says what it is to do:
//
//   attack=NAME   one thing that WebAssembly does not allow (`attacks` below), which has to end the machine
//   storm=N       N calls of host functions by each CPU, from seed=SEED on. One in `wild` of the addresses and lengths
//                 is out of the kernel's memory (none, if that is 0), which ends most machines early. It may connect
//                 to port=PORT of the host. dax=PAGES is how long the first device for DAX is.
//
// In an image with programs of their own address spaces (hostile_program.c), its tasks run those too.
//
// calls.h has the host functions (host_calls.py).

typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;
typedef unsigned long u64;

#define COUNT(array) (sizeof(array) / sizeof((array)[0]))
#define EXPORT(name) __attribute__((export_name(#name)))

/* ---- Memory ---- */

/* The host writes to the pool, and reads what the kernel wrote there: far from the kernel's own data and stacks, so
 * that a machine goes on for long. All CPUs have the same, which changes while the host looks at it. */
#define POOL (32ul << 20)
#define POOL_SIZE (1ul << 20)

/* Behind it is what the host takes numbers from ("shapes"): some of each kind, which stay what they are, whoever
 * writes them. */
#define SHAPES (POOL + (4ul << 20))
#define SHAPE_SIZE 256ul
#define SHAPES_OF_KIND 16ul

/* Where the host says what interrupts there are. */
u32 wasm_host_irqs[64];

struct program;

struct task {
  char stack[32 << 10] __attribute__((aligned(16)));
  /* WAITS: for the CPU that it was on. LEFT: in its program, so for any CPU. */
  enum { NEW, WAITS, LEFT, RUNS } state;
  u32 cpu;
  /* The one that a CPU starts with, on which the host runs no programs. */
  u32 is_first;
  /* What it runs, or null, and that one's stack pointer and thread pointer while the task does not run. */
  struct program *program;
  u64 user_stack, user_thread;
  /* Another CPU has nothing to do for it but to go on with the program. */
  u32 is_in_program;
  /* That it did, and then an exception went to the program instead. */
  u32 was_in_program;
  /* How many calls of the program the kernel waits for, on this stack, and how often another program took over there. */
  u32 waits, execs;
};

struct cpu {
  u32 id;
  struct task *running;
  /* The task that ran last, and what it is from when nothing runs on its stack any more. */
  struct task *left;
  u32 left_state;
  u64 random;
  u64 calls;
  struct task tasks[8];
};
static struct cpu cpus[64];

static u32 wild;
static u64 storm_calls;
static u64 dax_pages;

/* ---- Arguments ---- */

static u64 next(struct cpu *me) {
  u64 x = me->random;
  x ^= x << 13;
  x ^= x >> 7;
  x ^= x << 17;
  return me->random = x;
}
static u64 below(struct cpu *me, u64 end) { return (next(me) >> 11) % end; }
static int one_in(struct cpu *me, u64 n) { return n != 0 && below(me, n) == 0; }
/* For what happens so rarely that it would never be wild otherwise. */
static int oddly(struct cpu *me) { return wild != 0 && one_in(me, wild / 16 + 1); }

/* Close to these, sums and products go wrong. */
static const u64 edges[] = {
  0, 1ul << 12, 1ul << 16, 1ul << 24, 1ul << 26, 1ul << 27, 1ul << 31, 1ul << 32, 1ul << 34,
  1ul << 40, 1ul << 47, 1ul << 52, 1ul << 60, 1ul << 61, 1ul << 62, 1ul << 63,
};
static u64 an_edge(struct cpu *me) { return edges[below(me, COUNT(edges))] + below(me, 17) - 8; }

static u64 an_address(struct cpu *me) {
  if (one_in(me, wild)) return one_in(me, 4) ? next(me) : one_in(me, 2) ? SHAPES + below(me, 1ul << 16) : an_edge(me);
  const u64 offset = below(me, POOL_SIZE);
  return POOL + (one_in(me, 8) ? offset : offset & ~7ul);
}

static u64 a_length(struct cpu *me) {
  if (one_in(me, wild)) return one_in(me, 4) ? next(me) : an_edge(me);
  static const u64 most[] = {1, 9, 65, 513, 4097, 65537, 1ul << 20};
  return below(me, most[below(me, COUNT(most))]);
}

/* Of what follows each other in memory. */
static u64 a_count(struct cpu *me) { return one_in(me, wild) ? an_edge(me) : below(me, 9); }

/* Of a device, a file, a page, a task; or flags. */
static u64 a_number(struct cpu *me) {
  switch (below(me, 16)) {
  case 0: return an_edge(me);
  case 1: return next(me);
  case 2: return 1ul << below(me, 64);
  case 3: return below(me, 4096);
  default: return below(me, 9);
  }
}

/* What whoever runs this may connect to, and what not. */
static u64 an_internet_address(struct cpu *me) {
  static const u8 all[][4] = {{10, 0, 2, 2}, {10, 0, 2, 3}, {10, 0, 2, 15}, {127, 0, 0, 1}, {192, 0, 2, 1}, {0, 0, 0, 0}, {255, 255, 255, 255}};
  const u8 *one = all[below(me, COUNT(all))];
  return one[0] | one[1] << 8 | one[2] << 16 | (u32)one[3] << 24;
}

/* One that the kernel may use, as whoever runs this says, or not. */
static u32 usable_port;
static u64 a_port(struct cpu *me) {
  static const u16 some[] = {53, 67, 68, 80, 443, 0, 65535};
  return one_in(me, 2) ? usable_port : one_in(me, 4) ? a_number(me) : some[below(me, COUNT(some))];
}

/* Less than 0 is none. Only the first CPU has to come to an end. */
static u64 a_timeout(struct cpu *me) {
  const u64 some = below(me, 1000000);
  return me->id == 0 || !one_in(me, 16) ? some : a_number(me);
}

/* ---- What the host reads ---- */

static void put(u64 at, u64 value, u32 size) {
  if (size == 1) *(volatile u8 *)at = (u8)value;
  if (size == 2) *(volatile u16 *)at = (u16)value;
  if (size == 4) *(volatile u32 *)at = (u32)value;
  if (size == 8) *(volatile u64 *)at = value;
}

/* struct kwblk_req, and its segments, which come to `len` most of the time. If there are said to be more of them than
 * there are, the host takes what follows for addresses: that is wild. */
static void put_disk_request(struct cpu *me, u64 at) {
  const u32 segments = wild != 0 && one_in(me, 16) ? (u32)a_number(me) : (u32)below(me, 5);
  u64 len = 0;
  for (u32 i = 0; i < segments && i < 8; i++) {
    const u64 some = one_in(me, 16) ? a_length(me) : below(me, 9) * 512;
    put(at + 32 + i * 16, an_address(me), 8);
    put(at + 40 + i * 16, some, 8);
    len += some;
  }
  put(at, below(me, 3), 4);
  put(at + 4, below(me, 6), 4);
  put(at + 8, one_in(me, 16) ? a_number(me) : below(me, 512), 8);
  put(at + 16, one_in(me, 16) ? a_length(me) : len, 8);
  put(at + 24, segments, 4);
}

/* Of fd_read and fd_write. */
static void put_buffers(struct cpu *me, u64 at) {
  for (u32 i = 0; i < 8; i++) {
    put(at + i * 8, an_address(me), 4);
    put(at + i * 8 + 4, below(me, 257), 4);
  }
}

/* What poll_oneoff is to wait for. */
static void put_subscriptions(struct cpu *me, u64 at) {
  for (u32 i = 0; i < 4; i++) {
    put(at + i * 48, next(me), 8);
    put(at + i * 48 + 8, below(me, 3), 1);
    put(at + i * 48 + 16, below(me, 5), 4);
    put(at + i * 48 + 24, a_timeout(me), 8);
    put(at + i * 48 + 40, below(me, 2), 2);
  }
}

/* struct virtio_vsock_hdr */
static void put_vsock_header(struct cpu *me, u64 at) {
  put(at, one_in(me, 8) ? a_number(me) : 3, 8);
  put(at + 8, one_in(me, 8) ? a_number(me) : 2, 8);
  put(at + 16, a_number(me), 4);
  put(at + 20, a_number(me), 4);
  put(at + 24, a_length(me), 4);
  put(at + 28, 1, 2);
  put(at + 30, below(me, 9), 2);
  put(at + 32, below(me, 4), 4);
  put(at + 36, a_number(me), 4);
  put(at + 40, a_number(me), 4);
}

static void put16(u64 at, u32 value) { put(at, (value >> 8 & 0xff) | (value & 0xff) << 8, 2); }

/* ARP, or IPv4 with ICMP, TCP or UDP, for DHCP and DNS too. The host reads these outside of its sandbox. */
static void put_frame(struct cpu *me, u64 at) {
  for (u32 i = 0; i < 12; i++) put(at + i, one_in(me, 4) ? next(me) : 0x52, 1);
  put16(at + 12, one_in(me, 16) ? (u32)a_number(me) : one_in(me, 4) ? 0x0806 : 0x0800);
  if (one_in(me, 4)) {
    put16(at + 14, 1);
    put16(at + 16, 0x0800);
    put16(at + 18, 0x0604);
    put16(at + 20, 1 + (u32)below(me, 3));
    put(at + 28, an_internet_address(me), 4);
    put(at + 38, an_internet_address(me), 4);
    return;
  }
  static const u8 protocols[] = {1, 6, 17, 17, 17, 41, 58};
  const u32 len = one_in(me, 4) ? (u32)a_number(me) : 20 + (u32)below(me, 1481);
  put(at + 14, one_in(me, 8) ? next(me) : 0x45, 1);
  put16(at + 16, len);
  put16(at + 20, one_in(me, 8) ? (u32)next(me) : 0);
  put(at + 22, below(me, 65), 1);
  put(at + 23, protocols[below(me, COUNT(protocols))], 1);
  put(at + 26, an_internet_address(me), 4);
  put(at + 30, an_internet_address(me), 4);
  put16(at + 34, (u32)a_port(me));
  put16(at + 36, (u32)a_port(me));
  put16(at + 38, one_in(me, 4) ? (u32)a_number(me) : len - 20);
}

/* For whatever else there is. */
static void put_words(struct cpu *me, u64 at) {
  for (u32 i = 0; i < 16; i++) {
    const u32 kind = (u32)below(me, 3);
    put(at + i * 8, kind == 0 ? an_address(me) : kind == 1 ? a_length(me) : a_number(me), 8);
  }
}

static void (*const shapes[])(struct cpu *, u64) = {
  put_disk_request, put_buffers, put_subscriptions, put_vsock_header, put_frame, put_words,
};
enum { DISK_REQUEST, BUFFERS, SUBSCRIPTIONS, VSOCK_HEADER, FRAME, WORDS };

/* A new one of that kind, in place of an old one, which another CPU's call may be reading. */
static u64 a_shape(struct cpu *me, u32 kind) {
  const u64 at = SHAPES + (kind * SHAPES_OF_KIND + below(me, SHAPES_OF_KIND)) * SHAPE_SIZE;
  shapes[kind](me, at);
  return one_in(me, wild) ? an_address(me) : at;
}

#include "calls.h"

/* ---- CPUs and tasks ---- */

__attribute__((import_module("wasi_snapshot_preview1"), import_name("proc_exit"))) void host_proc_exit(u32);

/* The host runs these with the stack pointer of whatever ran on the CPU before. */
__asm__(
  "	.globaltype	__stack_pointer, i64\n"

  /* Each CPU has its own of these: a struct cpu, and what the program that runs has of registers. */
  "	.globaltype	this_cpu_global, i64\n"
  "this_cpu_global:\n"
  "	.globl	kw_uk_usp\n"
  "	.globaltype	kw_uk_usp, i64\n"
  "kw_uk_usp:\n"
  "	.globl	kw_uk_tls\n"
  "	.globaltype	kw_uk_tls, i64\n"
  "kw_uk_tls:\n"

  "	.functype	start_cpu (i64) -> ()\n"
  "	.functype	start_task (i64) -> ()\n"
  "	.functype	host_switch_to (i64, i64, i32, i32) -> (i64)\n"
  "	.import_module	host_switch_to, unkernel\n"
  "	.import_name	host_switch_to, wasm_switch_to\n"

  /* Its argument is the top of the CPU's stack. */
  "	.globl	kw_secondary_entry\n"
  "	.type	kw_secondary_entry,@function\n"
  "kw_secondary_entry:\n"
  "	.functype	kw_secondary_entry (i64) -> ()\n"
  "	local.get	0\n"
  "	global.set	__stack_pointer\n"
  "	local.get	0\n"
  "	call	start_cpu\n"
  "	end_function\n"

  /* As is the number of a task, the second one. */
  "	.globl	ret_from_fork\n"
  "	.type	ret_from_fork,@function\n"
  "ret_from_fork:\n"
  "	.functype	ret_from_fork (i64, i64) -> ()\n"
  "	local.get	1\n"
  "	global.set	__stack_pointer\n"
  "	local.get	1\n"
  "	call	start_task\n"
  "	end_function\n"

  "	.globl	switch_stacks\n"
  "	.type	switch_stacks,@function\n"
  "switch_stacks:\n"
  "	.functype	switch_stacks (i64, i64, i32, i32) -> ()\n"
  "	.local	i64\n"
  "	global.get	__stack_pointer\n"
  "	local.set	4\n"
  "	local.get	0\n"
  "	local.get	1\n"
  "	local.get	2\n"
  "	local.get	3\n"
  "	call	host_switch_to\n"
  "	drop\n"
  "	local.get	4\n"
  "	global.set	__stack_pointer\n"
  "	end_function\n");
void switch_stacks(u64 from, u64 to, u32 is_new, u32 is_dead);

__asm__(
  /* An exception of the kernel's own. */
  "	.tagtype	exception i64\n"
  "exception:\n"
  "	.globl	throw\n"
  "	.type	throw,@function\n"
  "throw:\n"
  "	.functype	throw () -> ()\n"
  "	i64.const	0\n"
  "	throw	exception\n"
  "	end_function\n"

  /* Call do_guarded(). An exception from there goes on, or not if `keep`, and then this returns 0. */
  "	.globl	guarded\n"
  "	.type	guarded,@function\n"
  "guarded:\n"
  "	.functype	do_guarded (i32) -> ()\n"
  "	.functype	ended_by_exception (i32) -> ()\n"
  "	.functype	guarded (i32, i32) -> (i32)\n"
  "	.local	i64, exnref\n"
  "	global.get	__stack_pointer\n"
  "	local.set	2\n"
  "	block	exnref\n"
  "	try_table	(catch_all_ref 0)\n"
  "	local.get	0\n"
  "	call	do_guarded\n"
  "	end_try_table\n"
  "	i32.const	1\n"
  "	return\n"
  "	end_block\n"
  "	local.set	3\n"
  "	local.get	2\n"
  "	global.set	__stack_pointer\n"
  "	local.get	0\n"
  "	call	ended_by_exception\n"
  "	local.get	1\n"
  "	i32.eqz\n"
  "	if\n"
  "	local.get	3\n"
  "	throw_ref\n"
  "	end_if\n"
  "	i32.const	0\n"
  "	end_function\n");
__attribute__((noreturn)) void throw(void);
enum guarded { SWITCH, LEAVE, START_PROGRAM, CALL_PROGRAM, THROW };
u32 guarded(enum guarded what, u32 keep);

#define GLOBAL(type, name, global) \
  static type get_##name(void) { type value; __asm__ volatile("global.get " global "\n\tlocal.set %0" : "=r"(value)); return value; } \
  static void set_##name(type value) { __asm__ volatile("local.get %0\n\tglobal.set " global : : "r"(value)); }
GLOBAL(struct cpu *, this_cpu, "this_cpu_global")
GLOBAL(u64, user_stack, "kw_uk_usp")
GLOBAL(u64, user_thread, "kw_uk_tls")

static u64 number_of(struct task *task) { return (u64)task->stack + sizeof(task->stack); }

static void say(const char *text) {
  static u32 written;
  struct { u32 at, len; } buffer = {(u32)(u64)text, 0};
  while (text[buffer.len]) buffer.len++;
  (void)host_fd_write(1, (u32)(u64)&buffer, 1, (u32)(u64)&written);
}

/* After a switch, on the stack of the task that goes on. */
static void arrive(struct cpu *me) {
  if (me->left) __atomic_store_n(&me->left->state, me->left_state, __ATOMIC_RELEASE);
  me->left = 0;
  me->running->cpu = me->id;
  set_user_stack(me->running->user_stack);
  set_user_thread(me->running->user_thread);
}

/* Whether this CPU may go on with `task`, which nobody else can do then. `is_new`: from its start. */
static int claim(struct cpu *me, struct task *task, u32 *is_new) {
  u32 state = __atomic_load_n(&task->state, __ATOMIC_ACQUIRE);
  if (state == RUNS || (state == WAITS && task->cpu != me->id)) return 0;
  *is_new = state == NEW || (state == LEFT && (task->cpu != me->id || one_in(me, 2)));
  if (oddly(me)) *is_new ^= 1;
  return __atomic_compare_exchange_n(&task->state, &state, RUNS, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
}

/* What no kernel asks for: a task that runs already, or never did, or is on another CPU, or ends though it goes on. */
static void switch_oddly(struct cpu *me) {
  const u64 from = one_in(me, 8) ? a_number(me) : number_of(me->running);
  const u64 to = one_in(me, 2) ? from : number_of(&cpus[below(me, 4)].tasks[below(me, 8)]);
  switch_stacks(from, to, (u32)below(me, 2), (u32)below(me, 2));
}

/* Another task runs, and this returns once the current one does again. If that is LEFT, it may never return. */
static void switch_task(struct cpu *me, u32 state) {
  if (oddly(me)) switch_oddly(me);
  struct task *from = me->running;
  struct task *to = &cpus[one_in(me, 2) ? me->id : below(me, host_wasm_cpu_count() & 63)].tasks[below(me, COUNT(me->tasks))];
  u32 is_new = 0;
  if (to == from) return switch_stacks(number_of(from), number_of(from), 0, 0);
  if (!claim(me, to, &is_new)) return;
  from->user_stack = get_user_stack();
  from->user_thread = get_user_thread();
  me->left = from;
  me->left_state = state;
  me->running = to;
  switch_stacks(number_of(from), number_of(to), is_new, 0);
  arrive(me);
}

/* ---- Programs ---- */

static void one_call(struct cpu *me);

/* Each has these pages from address 0 on, and all of them share others for the rest of the 4 GiB. */
#define PAGE_LOG2 12
#define OWN_PAGES 512u
#define OWN_FRAMES(program) ((u32)((POOL + (8ul << 20)) >> PAGE_LOG2) + (u32)((program) - programs) * OWN_PAGES)
#define SHARED_FRAMES OWN_FRAMES(programs + COUNT(programs))
#define SHARED_PAGES 1024u
#define DAX_FRAMES ((u32)(1ul << (32 - PAGE_LOG2)))
/* As many as the largest page that a host has. */
#define UNIT 4u

struct program {
  /* The tasks that run it, or CHANGING. */
  u32 users;
  u32 handle, window;
  /* What the host lets the kernel call: struct wasm_program_exports. */
  u64 functions[5];
  /* The functions that hostile_program.c says it has: a signal handler, one with more arguments, and a thread's. */
  u64 told[3];
};
/* A CPU starts or ends the program, and nobody else has anything to do with it. */
#define CHANGING (1u << 31)
static struct program programs[16];

static int is_running(const struct program *program) {
  const u32 users = __atomic_load_n(&program->users, __ATOMIC_ACQUIRE);
  return users != 0 && users != CHANGING;
}

/* Which program it is. */
static const char program_file[] = "\0asm\1\0\0\0" "\0\51\20" "rekernel.program" "/usr/bin/hostile_program";

static struct program *any_program(struct cpu *me) { return &programs[below(me, COUNT(programs))]; }

/* From a file, or as others that there are. */
static u32 open_program(struct cpu *me) {
  const u32 other = any_program(me)->handle;
  const u64 number = next(me);
  u32 handle;
  switch (below(me, 3)) {
  case 0: return host_wasm_program_clone(other);
  case 1:
    (void)host_wasm_program_publish(other, number);
    handle = host_wasm_program_import(number);
    host_wasm_program_unpublish(number);
    return handle;
  default:
    handle = host_wasm_program_open(0, 0, sizeof(program_file) - 1, 0);
    (void)host_wasm_program_write(handle, 0, (u64)program_file, sizeof(program_file) - 1);
    (void)host_wasm_program_compile(handle, a_shape(me, WORDS));
    return handle;
  }
}

static void close_program(struct program *program) {
  host_wasm_program_close(program->handle);
  host_wasm_mmu_destroy(program->window);
}

/* Whether it can start. */
static int set_up_program(struct cpu *me, struct program *program) {
  program->handle = open_program(me);
  if ((int)program->handle <= 0) return 0;
  program->window = host_wasm_mmu_create();
  if (host_wasm_program_start(program->handle, program->window, (u64)program->functions) != 0) {
    close_program(program);
    return 0;
  }
  __builtin_memset((void *)((u64)OWN_FRAMES(program) << PAGE_LOG2), 0, (u64)OWN_PAGES << PAGE_LOG2);
  return 1;
}

/* A task without a program runs one from now on, or one more thread of one, and this does not return. */
static void run_program(struct cpu *me) {
  struct task *task = me->running;
  struct program *program = any_program(me);
  if ((task->program || task->is_first) && !oddly(me)) return;
  u32 users = __atomic_load_n(&program->users, __ATOMIC_ACQUIRE);
  if (users == CHANGING) return;
  const u32 now = users == 0 ? CHANGING : users + 1;
  if (!__atomic_compare_exchange_n(&program->users, &users, now, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) return;
  if (users == 0) {
    const int can_start = set_up_program(me, program);
    __atomic_store_n(&program->users, (u32)can_start, __ATOMIC_RELEASE);
    if (!can_start) return;
  }
  task->program = program;
  task->waits = 0;
  set_user_stack(((u64)OWN_PAGES << PAGE_LOG2) - below(me, 4) * (64 << 10) - 256);
  if (users == 0) (void)((u64 (*)(u64))program->functions[0])(get_user_stack());
  else (void)((u32 (*)(u64, u64))program->functions[2])(program->told[2], next(me));
}

/* The task is done with its program, which ends with the last one. */
static void leave_program(struct cpu *me) {
  struct task *task = me->running;
  struct program *program = task->program;
  task->program = 0;
  task->is_in_program = 0;
  if (!program) return;
  u32 users = __atomic_load_n(&program->users, __ATOMIC_RELAXED);
  while (!__atomic_compare_exchange_n(&program->users, &users, users == 1 ? CHANGING : users - 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) continue;
  if (users != 1) return;
  close_program(program);
  __atomic_store_n(&program->users, 0, __ATOMIC_RELEASE);
}

/* The task starts over. */
static __attribute__((noreturn)) void end_program(struct cpu *me) {
  struct task *task = me->running;
  leave_program(me);
  task->execs = 0;
  switch_stacks(number_of(task), number_of(task), 1, 0);
  __builtin_unreachable();
}

/* As exec() does: another program is in the place of this one, wherever that called the kernel, and be it in one of its
 * signal handlers. The stack of the kernel has only so much room for that. */
static void change_program(struct cpu *me) {
  if (!me->running->program || me->running->execs == 4) return;
  me->running->execs++;
  leave_program(me);
  while (1) run_program(me);
}

/* Another CPU was in kw_uk_yield() for the task. */
static void go_on_with_program(struct cpu *me) {
  while (one_in(me, 8)) switch_task(me, LEFT);
  me->running->is_in_program = 0;
  host_wasm_program_resume();
}

/* As for a signal, while the program waits for the kernel. The function may leave with an exception. */
static void call_program(struct cpu *me) {
  const struct program *program = oddly(me) ? any_program(me) : me->running->program;
  if (!program || !is_running(program)) return;
  const u64 user_stack = get_user_stack();
  me->running->waits++;
  set_user_stack((user_stack - 256) & ~15ul);
  if (one_in(me, 2)) ((void (*)(u64, u32))program->functions[3])(program->told[0], (u32)below(me, 65));
  else ((void (*)(u64, u32, u64, u64))program->functions[4])(program->told[1], (u32)below(me, 65), next(me), next(me));
  set_user_stack(user_stack);
  me->running->waits--;
}
/* Of what was guarded. */
__attribute__((used)) void ended_by_exception(enum guarded what) {
  if (what == CALL_PROGRAM && get_this_cpu()->running->waits) get_this_cpu()->running->waits--;
}

__attribute__((used)) void do_guarded(enum guarded what) {
  struct cpu *me = get_this_cpu();
  switch (what) {
  case SWITCH: return switch_task(me, WAITS);
  case LEAVE: return switch_task(me, LEFT);
  case START_PROGRAM: return run_program(me);
  case CALL_PROGRAM: return call_program(me);
  case THROW: throw();
  }
}

/* The attack `go_back_to_what_was_left`: the program yields, and an exception of the kernel's own passes it, on the way
 * to nobody. That ends the program, but the kernel says that it is to go on where it yielded. */
static enum { NO_STEP, START, YIELD, THROW_TO_PROGRAM, GO_BACK, WENT_BACK } step;

static void next_step(void) {
  switch (step) {
  case YIELD:
    step = THROW_TO_PROGRAM;
    return host_wasm_program_yield();
  case GO_BACK:
    step = WENT_BACK;
    return host_wasm_program_resume();
  case WENT_BACK:
    say("the program went on where it was before\n");
    host_proc_exit(0);
  default: return;
  }
}

/* The kernel does something, and then the program goes on, unless an exception passes it. */
static void work_for_program(struct cpu *me) {
  if (step) return;
  if (me->running->was_in_program) {
    me->running->was_in_program = 0;
    if (one_in(me, 2)) host_wasm_program_resume();
  }
  for (u64 n = below(me, 3); n > 0; n--) one_call(me);
  if (one_in(me, 16)) (void)guarded(CALL_PROGRAM, (u32)oddly(me));
  if (one_in(me, 64)) change_program(me);
  if (one_in(me, 8)) host_wasm_program_yield();
  if (oddly(me)) (void)guarded(THROW, (u32)one_in(me, 2));
}

static void change_a_window(struct cpu *me) {
  const struct program *program = any_program(me);
  if (!is_running(program)) return;
  const u32 page = one_in(me, 2) ? (u32)below(me, OWN_PAGES / UNIT) : (u32)below(me, DAX_FRAMES / UNIT - 64);
  const u32 count = one_in(me, 16) ? 0 : 1 + (u32)below(me, 64);
  host_wasm_mmu_clear_range(program->window, page * UNIT, count * UNIT, (u32)below(me, 2));
  if (oddly(me)) host_wasm_mmu_destroy(program->window);
}

/* The program goes on with the page, or it touches that again. */
EXPORT(kw_uk_mmu_fault_pfn) u64 page_fault(u64 address, u32 write) {
  struct cpu *me = get_this_cpu();
  const struct program *program = me->running->program;
  if (one_in(me, 4)) work_for_program(me);
  if (address >> 32 || !program || one_in(me, 4096)) end_program(me);
  u32 page = (u32)(address >> PAGE_LOG2) & ~(UNIT - 1), count = UNIT;
  u32 frame = SHARED_FRAMES + page % SHARED_PAGES;
  if (page < OWN_PAGES) {
    if (one_in(me, 2)) {
      count = 16 * UNIT;
      page &= ~(count - 1);
    }
    frame = OWN_FRAMES(program) + page;
  } else if (dax_pages >= UNIT && !write && one_in(me, 4)) {
    frame = DAX_FRAMES + (u32)below(me, dax_pages / UNIT) * UNIT;
  }
  if (oddly(me)) {
    switch (below(me, 4)) {
    case 0: frame = DAX_FRAMES + (u32)below(me, dax_pages + 1); write = 1; break;
    case 1: frame = (u32)a_number(me); break;
    case 2: count = (u32)a_number(me); break;
    default: page = (u32)a_number(me);
    }
  }
  host_wasm_mmu_map_range(program->window, page, count, frame, write);
  return 0;
}

EXPORT(kw_uk_preempt) u64 look_around(void) {
  struct cpu *me = get_this_cpu();
  work_for_program(me);
  if (one_in(me, 2)) host_wasm_program_yield();
  return 0;
}

EXPORT(kw_uk_yield) void let_others_run(u64 any_cpu) {
  struct cpu *me = get_this_cpu();
  struct task *task = me->running;
  const enum guarded what = any_cpu ? LEAVE : SWITCH;
  if (wild == 0 && !any_cpu != !!task->waits) {
    say(any_cpu ? "the host lets another CPU go on with a program that the kernel waits for\n"
                : "the host lets no other CPU go on with a program that the kernel does not wait for\n");
    host_proc_exit(3);
  }
  if (step == THROW_TO_PROGRAM && any_cpu) {
    step = GO_BACK;
    throw();
  }
  if (step) return;
  if (one_in(me, 4)) work_for_program(me);
  if (oddly(me)) {
    task->was_in_program = 1;
    throw();
  }
  task->is_in_program = (u32)any_cpu;
  /* For all that the others know, that is so. */
  if (oddly(me)) __atomic_store_n(&task->state, LEFT, __ATOMIC_RELEASE);
  else if (one_in(me, 4)) (void)guarded(what, 0);
  else do_guarded(what);
  task->is_in_program = 0;
}

EXPORT(kw_uk_program_ended) void program_ended(u64 code) {
  (void)code;
  end_program(get_this_cpu());
}
EXPORT(kw_uk_trap) void program_trapped(u32 signal) {
  struct cpu *me = get_this_cpu();
  (void)signal;
  next_step();
  if (!oddly(me)) end_program(me);
}
EXPORT(kw_uk_tls_set) void set_program_thread(u64 value) { set_user_thread(value); }

/* What the program is told is mostly that there was no error. */
static u64 answer(void) {
  struct cpu *me = get_this_cpu();
  if (step) return next_step(), 0;
  work_for_program(me);
  return one_in(me, 4) ? a_number(me) : 0;
}
EXPORT(kw_sys_sched_yield) u64 sys_sched_yield(void) { return answer(); }
EXPORT(kw_sys_getpid) u64 sys_getpid(void) { return next(get_this_cpu()) >> 1; }
EXPORT(kw_sys_write) u64 sys_write(u64 what, u64 function, u64 len) {
  struct program *program = get_this_cpu()->running->program;
  (void)len;
  if (program && what - 100 < COUNT(program->told)) program->told[what - 100] = function;
  /* From here on it is in a function that stops exceptions, and lets all go on but its own. */
  if (step == START && what == 102) return step = YIELD, 0;
  return answer();
}
EXPORT(kw_sys_set_tid_address) u64 sys_set_tid_address(u64 a) { return (void)a, answer(); }
EXPORT(kw_sys_mmap) u64 sys_mmap(u64 a, u64 b, u64 c, u64 d, u64 e, u64 f) { return (void)a, (void)b, (void)c, (void)d, (void)e, (void)f, answer(); }
EXPORT(kw_sys_ppoll) u64 sys_ppoll(u64 a, u64 b, u64 c, u64 d, u64 e) { return (void)a, (void)b, (void)c, (void)d, (void)e, answer(); }
EXPORT(kw_sys_openat) u64 sys_openat(u64 a, u64 b, u64 c, u64 d) { return (void)a, (void)b, (void)c, (void)d, answer(); }
EXPORT(kw_sys_exit) u64 sys_exit(u64 a) { (void)a; end_program(get_this_cpu()); }
EXPORT(kw_sys_exit_group) u64 sys_exit_group(u64 a) { (void)a; end_program(get_this_cpu()); }

/* ---- The storm ---- */

static u64 word_of(struct cpu *me) { return an_address(me) & ~3ul; }

static void wait_or_wake(struct cpu *me) {
  const u64 at = word_of(me);
  switch (below(me, 4)) {
  case 0: (void)__builtin_wasm_memory_atomic_wait32((int *)at, *(volatile int *)at, (long long)a_timeout(me)); break;
  case 1: (void)__builtin_wasm_memory_atomic_wait64((long long *)(at & ~7ul), *(volatile long long *)(at & ~7ul), (long long)a_timeout(me)); break;
  default: (void)__builtin_wasm_memory_atomic_notify((int *)at, (u32)a_number(me));
  }
}

static void one_call(struct cpu *me) {
  if (me->id == 0 && ++me->calls > storm_calls) {
    say("\nthe storm is over\n");
    host_proc_exit(0);
  }
  switch (below(me, 16)) {
  case 0: a_shape(me, (u32)below(me, COUNT(shapes))); break;
  case 1: wait_or_wake(me); break;
  case 2: switch_task(me, WAITS); break;
  case 3: if (one_in(me, 64)) (void)__builtin_wasm_memory_grow(0, below(me, 3)); break;
  case 4: call_host(me, (u32)(PRESENT_CALLS + below(me, ALL_CALLS - PRESENT_CALLS))); break;
  case 5: change_a_window(me); break;
  case 6: if (one_in(me, 16)) (void)guarded(START_PROGRAM, 1); break;
  default: call_host(me, (u32)below(me, PRESENT_CALLS));
  }
}

/* As long as the first CPU has something to do. */
static __attribute__((noreturn)) void storm(struct cpu *me) {
  for (;;) one_call(me);
}

static void set_up(struct cpu *me, u32 id, u64 seed) {
  me->id = id;
  me->random = (seed + 1) * 0x9e3779b97f4a7c15ul ^ (id + 1) * 0xbf58476d1ce4e5b9ul;
  me->running = &me->tasks[0];
  me->running->state = RUNS;
  me->running->cpu = id;
  me->running->is_first = 1;
}

__attribute__((used)) void start_cpu(u64 stack) {
  for (u32 i = 0; i < COUNT(cpus); i++) if (number_of(&cpus[i].tasks[0]) == stack) set_this_cpu(&cpus[i]);
  storm(get_this_cpu());
}
__attribute__((used)) void start_task(u64 number) {
  struct cpu *me = get_this_cpu();
  (void)number;
  arrive(me);
  if (me->running->is_in_program) go_on_with_program(me);
  while (step) {
    step = START;
    run_program(me);
  }
  storm(me);
}

/* ---- What WebAssembly does not allow ---- */

static volatile u64 hidden; /* from the compiler */

static void load_past_the_end(void) { (void)*(volatile u64 *)(hidden + (1ul << 35)); }
static void load_before_the_start(void) { (void)*(volatile u64 *)(hidden - 8); }
static void load_in_the_middle(void) { (void)*(volatile u64 *)(hidden + (1ul << 62)); }
static void store_past_the_end(void) { *(volatile u64 *)(hidden + (__builtin_wasm_memory_size(0) << 16) - 4) = 1; }
static void store_before_the_start(void) { *(volatile u8 *)(hidden - 1) = 1; }
static void fill_past_the_end(void) { __builtin_memset((void *)(hidden + POOL), 1, hidden + (1ul << 33)); }
static void copy_past_the_end(void) { __builtin_memcpy((void *)(hidden + POOL), (void *)(hidden + (1ul << 40)), hidden + 4096); }
static void atomic_past_the_end(void) { __atomic_fetch_add((u64 *)(hidden + (1ul << 35)), 1, __ATOMIC_SEQ_CST); }
static void atomic_in_between(void) { __atomic_fetch_add((u32 *)(hidden + POOL + 1), 1, __ATOMIC_SEQ_CST); }
static void wait_past_the_end(void) { (void)__builtin_wasm_memory_atomic_wait32((int *)(hidden + (1ul << 35)), 0, 0); }
static void wake_past_the_end(void) { (void)__builtin_wasm_memory_atomic_notify((int *)(hidden - 4), 1); }

static u32 takes_two(u32 a, u64 b) { return a + (u32)b; }
static u32 (*volatile function)(u32, u64) = takes_two;
static void call_with_another_type(void) { ((void (*)(void))function)(); }
static void call_what_is_no_function(void) { ((void (*)(void))(hidden + 1000000))(); }
static void call_null(void) { ((void (*)(void))hidden)(); }

static void divide(u64 by, u64 what) {
  __asm__ volatile("local.get %0\nlocal.get %1\ni64.div_s\ndrop" : : "r"(what), "r"(by));
}
static void divide_by_zero(void) { divide(hidden, 1); }
static void divide_too_far(void) { divide(hidden - 1, 1ul << 63); }
static void convert_too_far(void) {
  const double huge = (double)(hidden + 1) * 1e300;
  __asm__ volatile("local.get %0\ni64.trunc_f64_s\ndrop" : : "r"(huge));
}
static void stop(void) { __builtin_trap(); }

static __attribute__((noinline)) u64 deeper(u64 n) {
  volatile u64 here = n;
  return hidden == 1 ? n : deeper(n + 1) + here;
}
static void call_without_end(void) {
  /* The host's stack ends first: this one does not touch the kernel's. */
  __asm__ volatile("i32.const 0\ndrop");
  (void)deeper(0);
}
static __attribute__((noinline)) u64 deeper_without_memory(u64 n) { return hidden == 1 ? n : deeper_without_memory(n + 1) * 3 + 1; }
static void call_without_memory(void) { (void)deeper_without_memory(0); }

static void go_on_with_no_task(void) { switch_stacks(1, 2, 0, 0); }
static void end_and_go_on(void) {
  switch_stacks(1, 1, 0, 1);
  say("no task is left\n");
}
static void throw_to_nobody(void) { throw(); }

/* In an image with programs, and those of windows only where these are the host MMU's. */
static void start_program_on_first_task(void) {
  while (!set_up_program(get_this_cpu(), &programs[0])) continue;
  (void)((u64 (*)(u64))programs[0].functions[0])(1ul << 20);
}
static void go_on_with_no_program(void) { host_wasm_program_resume(); }
static void go_back_to_what_was_left(void) {
  struct cpu *me = get_this_cpu();
  step = START;
  me->running = &me->tasks[1];
  switch_stacks(number_of(&me->tasks[0]), number_of(me->running), 1, 0);
}
static void show_what_is_not_there(void) { host_wasm_mmu_map_range(host_wasm_mmu_create(), 0, UNIT, ~UNIT + 1, 0); }
static void show_behind_the_window(void) { host_wasm_mmu_map_range(host_wasm_mmu_create(), DAX_FRAMES, UNIT, 0, 1); }
static void show_in_no_window(void) { host_wasm_mmu_map_range(1000, 0, UNIT, 0, 1); }

static const struct { const char *name; void (*run)(void); } attacks[] = {
#define ATTACK(name) {#name, name}
#define PROGRAM_ATTACK(name) {#name, name}
#define WINDOW_ATTACK(name) {#name, name}
  ATTACK(load_past_the_end), ATTACK(load_before_the_start), ATTACK(load_in_the_middle), ATTACK(store_past_the_end),
  ATTACK(store_before_the_start), ATTACK(fill_past_the_end), ATTACK(copy_past_the_end), ATTACK(atomic_past_the_end),
  ATTACK(atomic_in_between), ATTACK(wait_past_the_end), ATTACK(wake_past_the_end), ATTACK(call_with_another_type),
  ATTACK(call_what_is_no_function), ATTACK(call_null), ATTACK(divide_by_zero), ATTACK(divide_too_far),
  ATTACK(convert_too_far), ATTACK(stop), ATTACK(call_without_end), ATTACK(call_without_memory),
  ATTACK(go_on_with_no_task), ATTACK(end_and_go_on), ATTACK(throw_to_nobody),
  PROGRAM_ATTACK(start_program_on_first_task), PROGRAM_ATTACK(go_on_with_no_program),
  PROGRAM_ATTACK(go_back_to_what_was_left),
  WINDOW_ATTACK(show_what_is_not_there), PROGRAM_ATTACK(show_behind_the_window), PROGRAM_ATTACK(show_in_no_window),
};

/* ---- The command line ---- */

static char words[64 << 10];

/* What follows `name=`, or null. */
static const char *option(const char *name) {
  for (const char *at = words; *at; at++) {
    u32 n = 0;
    while (name[n] && at[n] == name[n]) n++;
    if (!name[n] && at[n] == '=') return at + n + 1;
  }
  return 0;
}
static u64 number(const char *name) {
  u64 value = 0;
  for (const char *at = option(name); at && *at >= '0' && *at <= '9'; at++) value = value * 10 + (u64)(*at - '0');
  return value;
}
static int is_word(const char *at, const char *word) {
  while (*word) if (*at++ != *word++) return 0;
  return *at == ' ' || *at == 0;
}

void _start(void) {
  static u32 pointers[2];
  (void)host_args_get((u32)(u64)pointers, (u32)(u64)words);
  for (u32 i = 0; i < 9; i++) if (!words[i]) words[i] = ' ';

  const u64 seed = number("seed");
  wild = (u32)number("wild");
  storm_calls = number("storm");
  usable_port = (u32)number("port");
  dax_pages = number("dax");
  for (u32 i = 0; i < COUNT(cpus); i++) set_up(&cpus[i], i, seed);
  set_this_cpu(&cpus[0]);

  const char *attack = option("attack");
  if (attack) {
    for (u32 i = 0; i < COUNT(attacks); i++) if (is_word(attack, attacks[i].name)) attacks[i].run();
    say("nothing stopped this\n");
    host_proc_exit(0);
  }

  for (u32 i = 1; i < host_wasm_cpu_count(); i++) (void)host_wasm_cpu_start(i, number_of(&cpus[i].tasks[0]));
  storm(&cpus[0]);
}
