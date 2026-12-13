#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 rekernel contributors
#
# Patch an unkernel Linux 7.3 tree (arch/wasm) to build a native full-SMP
# unikernel kit for arm64 (macOS Apple Silicon / Linux arm64) or x86_64 (Linux).
#
# Usage: python3 patch-linux.py <linux-src-dir>

import os
import sys

L = sys.argv[1]


def patch(rel: str, old: str, new: str) -> None:
    p = os.path.join(L, rel)
    s = open(p).read()
    if new in s:
        return
    assert old in s, f"Pattern not found in {rel}:\n{old}"
    s = s.replace(old, new, 1)
    open(p, "w").write(s)


def write(rel: str, content: str) -> None:
    p = os.path.join(L, rel)
    if os.path.exists(p) and open(p).read() == content:
        return
    os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, "w").write(content)


# 1. arch/wasm/include/asm/cpu_local.h (arm64 x28 + x86_64 %gs:48 + kwblk/kwvsock ops)
write("arch/wasm/include/asm/cpu_local.h", r"""/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef _ASM_WASM_CPU_LOCAL_H
#define _ASM_WASM_CPU_LOCAL_H

#ifndef __wasm__
#include <linux/types.h>

struct task_struct;

/*
 * Per-vCPU state accessed in 1 cycle with zero TLS relocations:
 *   - aarch64: reserved register x28 (-ffixed-x28)
 *   - x86_64:  %gs segment base (self pointer at offset 48, set via ARCH_SET_GS)
 *
 * Works identically across host pthreads and host fork()ed child processes.
 * Layout MUST match runtime/native-smp-host.c exactly.
 */
struct kw_cpu_local {
	struct task_struct *current_task; /* offset 0  */
	unsigned long irq_flags;          /* offset 8  */
	u32 *irq_word;                    /* offset 16 */
	unsigned long uk_tls;             /* offset 24 */
	u32 cpu_id;                       /* offset 32 */
	u32 in_userland;                  /* offset 36 */
	int host_pid;                     /* offset 40 */
	int is_fork_proc;                 /* offset 44 */
	struct kw_cpu_local *self;        /* offset 48 */
	u8 pad[128 - 56];                 /* 128-byte cache-line alignment */
};

static __always_inline struct kw_cpu_local *kw_this_cpu_local(void)
{
	struct kw_cpu_local *p;
#if defined(__aarch64__)
	__asm__ volatile("mov %0, x28" : "=r"(p));
#elif defined(__x86_64__)
	__asm__ volatile("movq %%gs:48, %0" : "=r"(p));
#else
#error "unsupported native-smp architecture"
#endif
	return p;
}

struct kw_host_ops {
	u64 (*clock_monotonic)(void);
	u64 (*clock_realtime)(void);
	void (*exit)(int code);
	long (*write)(int fd, const void *buf, unsigned long count);
	long (*read_stdin)(void *buf, unsigned long count);
	void (*idle)(long long timeout_ns);
	int (*random_get)(void *buf, unsigned long len);
	const char *(*cmdline_ptr)(void);
	const unsigned char *(*initrd_ptr)(unsigned long *len_out);
	void *(*switch_to)(void *prev, void *next, int is_new, int prev_dead);
	void (*stack_drop)(void *task);
	int (*cpu_count)(void);
	int (*cpu_start)(int cpu, void *idle);
	int (*atomic_wait32)(void *word, int expected, long long timeout_ns);
	void (*atomic_notify)(int cpu, void *word, unsigned int count, u32 bits);
	void *(*mmap_priv)(unsigned long len);
	void *(*mmap_shared)(unsigned long len);
	int (*munmap_host)(void *addr, unsigned long len);
	void *(*host_fork)(int child_cpu, void *idle_task, void *child_task, int *is_child_out);
	void (*host_exec_reset_udata)(void);
	void (*host_cpu_dead)(int cpu);
	int (*host_cpu_is_dead)(int cpu);
	int (*host_getpid)(void);
	int (*block_info)(unsigned int dev, void *info);
	int (*block_submit)(void *req);
	void *(*block_reap)(void);
	int (*vsock_init)(unsigned int guest_cid, unsigned int rx_max);
	int (*vsock_send)(const void *hdr44, const void *data, unsigned int len);
	unsigned int (*vsock_rx_len)(void);
	int (*vsock_recv)(void *buf, unsigned int max);
	int (*vsock_keep)(unsigned int guest_port, unsigned int host_port);
};

extern const struct kw_host_ops *kw_host_ops;

void kw_host_atomic_notify(int cpu, void *word, unsigned int count, u32 bits);
int kw_host_atomic_wait32(void *word, int expected, long long timeout_ns);
#endif /* !__wasm__ */
#endif /* _ASM_WASM_CPU_LOCAL_H */
""")

# 2. arch/wasm/include/asm/current.h
write("arch/wasm/include/asm/current.h", r"""/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef _ASM_WASM_CURRENT_H
#define _ASM_WASM_CURRENT_H

#include <linux/compiler.h>
#include <asm/asm.h>

struct task_struct;

#ifdef __wasm__
static __always_inline struct task_struct *get_current(void)
{
	struct task_struct *current_task;

	__asm__ ("global.get current\n\t"
		 "local.set %0\n\t"
		 : "=r"(current_task) : : "memory");

	return current_task;
}
#else
#include <asm/cpu_local.h>
static __always_inline struct task_struct *get_current(void)
{
	return kw_this_cpu_local()->current_task;
}
#endif

#define current (get_current())

#endif /* _ASM_WASM_CURRENT_H */
""")

# 3. arch/wasm/kernel/native_entry.c (arm64 + x86_64, wired kwblk + kwvsock)
write("arch/wasm/kernel/native_entry.c", r"""// SPDX-License-Identifier: GPL-2.0-only
/*
 * Native SMP entry points and host-ops dispatch (KW_NATIVE=1: arm64 & x86_64).
 */
#include <linux/init.h>
#include <linux/initrd.h>
#include <linux/memblock.h>
#include <linux/sched.h>
#include <linux/sched/task.h>
#include <linux/smp.h>
#include <linux/start_kernel.h>
#include <linux/string.h>
#include <asm/cpu_local.h>
#include <asm/irq.h>
#include <asm/irqflags.h>
#include <asm/page.h>
#include <asm/processor.h>
#include <asm/setup.h>
#include <asm/smp.h>
#include <asm/unikernel.h>
#include <asm/wasm.h>

const struct kw_host_ops *kw_host_ops;

extern unsigned long memory_start;
extern unsigned long memory_end;
extern u32 wasm_host_irqs;
extern void __ret_from_fork(struct task_struct *prev);
#ifdef CONFIG_SMP
extern asmlinkage void __noreturn kw_secondary_start(void);
extern asmlinkage void __noreturn kw_secondary_start_for_fork(unsigned int cpu,
							       struct task_struct *child);
#endif

__attribute__((visibility("default")))
void kw_native_start_kernel(unsigned long ram_start, unsigned long ram_end,
			    const struct kw_host_ops *ops)
{
	struct kw_cpu_local *cl = kw_this_cpu_local();

	kw_host_ops = ops;
	memory_start = ram_start;
	memory_end = ram_end;
	cl->current_task = &init_task;
	cl->irq_flags = ARCH_IRQ_DISABLED;
	cl->irq_word = &wasm_host_irqs;
	cl->uk_tls = 0;
	cl->cpu_id = 0;
	cl->in_userland = 0;
	start_kernel();
}

#ifdef CONFIG_SMP
__attribute__((visibility("default")))
void kw_native_secondary_entry(unsigned int cpu, struct task_struct *idle)
{
	struct kw_cpu_local *cl = kw_this_cpu_local();

	cl->current_task = idle;
	cl->irq_flags = ARCH_IRQ_DISABLED;
	cl->irq_word = kw_irq_word_of(cpu);
	cl->uk_tls = 0;
	cl->cpu_id = cpu;
	cl->in_userland = 0;
	kw_secondary_start();
}

__attribute__((visibility("default")))
void kw_native_fork_secondary_entry(unsigned int cpu, struct task_struct *idle,
				    struct task_struct *child)
{
	struct kw_cpu_local *cl = kw_this_cpu_local();

	cl->current_task = idle;
	cl->irq_flags = ARCH_IRQ_DISABLED;
	cl->irq_word = kw_irq_word_of(cpu);
	cl->uk_tls = 0;
	cl->cpu_id = cpu;
	cl->in_userland = 0;
	kw_secondary_start_for_fork(cpu, child);
}
#endif

__attribute__((visibility("default")))
void kw_native_ret_from_fork(struct task_struct *prev, struct task_struct *next)
{
	kw_this_cpu_local()->current_task = next;
	__ret_from_fork(prev);
}

__attribute__((visibility("default")))
void kw_native_user_ipi_poll(void)
{
	struct kw_cpu_local *cl = kw_this_cpu_local();

	if (!cl || !cl->in_userland)
		return;
	cl->in_userland = 0;
	barrier();
	kw_poll_now();
	barrier();
	cl->in_userland = 1;
}

struct task_struct *wasm_arch_switch(struct task_struct *prev,
				     struct task_struct *next,
				     int is_new, int prev_dead)
{
	struct task_struct *last;

	kw_this_cpu_local()->current_task = next;
	last = kw_host_ops->switch_to(prev, next, is_new, prev_dead);
	kw_this_cpu_local()->current_task = prev;
	return last;
}

void kw_host_atomic_notify(int cpu, void *word, unsigned int count, u32 bits)
{
	if (kw_host_ops && kw_host_ops->atomic_notify)
		kw_host_ops->atomic_notify(cpu, word, count, bits);
}

int kw_host_atomic_wait32(void *word, int expected, long long timeout_ns)
{
	if (kw_host_ops && kw_host_ops->atomic_wait32)
		return kw_host_ops->atomic_wait32(word, expected, timeout_ns);
	return 0;
}

unsigned long wasm_init_flag(void) { return 0; }
int wasm_cpu_count(void) { return kw_host_ops->cpu_count(); }
int wasm_cpu_start(int cpu, struct task_struct *idle) { return kw_host_ops->cpu_start(cpu, idle); }
void wasm_stack_drop(struct task_struct *task) { kw_host_ops->stack_drop(task); }

noinline long kw_uk_call_on_stack(long (*fn)(void *), void *arg, unsigned long stack_top)
{
	if (stack_top) {
		long ret;
#if defined(__aarch64__)
		register long (*r_fn)(void *) __asm__("x19") = fn;
		register void *r_arg __asm__("x20") = arg;
		register unsigned long r_sp __asm__("x21") = stack_top & ~15UL;
		__asm__ volatile(
			"mov x22, sp\n\t"
			"mov sp, %[nsp]\n\t"
			"mov x0, %[arg]\n\t"
			"blr %[fn]\n\t"
			"mov sp, x22\n\t"
			"mov %[ret], x0\n\t"
			: [ret] "=r"(ret)
			: [fn] "r"(r_fn), [arg] "r"(r_arg), [nsp] "r"(r_sp)
			: "x0","x1","x2","x3","x4","x5","x6","x7","x8","x9","x10",
			  "x11","x12","x13","x14","x15","x16","x17","x22","x30","memory"
		);
		return ret;
#elif defined(__x86_64__)
		unsigned long nsp = stack_top & ~15UL;
		__asm__ volatile(
			"movq %%rsp, %%rbx\n\t"
			"movq %[nsp], %%rsp\n\t"
			"movq %[arg], %%rdi\n\t"
			"callq *%[fn]\n\t"
			"movq %%rbx, %%rsp\n\t"
			: "=a"(ret)
			: [fn] "r"(fn), [arg] "r"(arg), [nsp] "r"(nsp)
			: "rbx", "rcx", "rdx", "rsi", "rdi", "r8", "r9", "r10", "r11", "memory"
		);
		return ret;
#else
#error "unsupported native-smp architecture"
#endif
	}
	return kw_uk_trampoline(fn, arg);
}

void __noreturn kw_uk_exit_on_kstack(void *unmap_base, unsigned long unmap_size)
{
	kw_uk_finish_thread(unmap_base, unmap_size);
}

u64 notrace wasm_cpu_clock_get_monotonic(void)
{
	return kw_host_ops->clock_monotonic();
}

u64 wasm_clock_get_realtime(void)
{
	return kw_host_ops->clock_realtime();
}

void __noreturn wasm_halt(int code)
{
	kw_host_ops->exit(code);
	for (;;)
		;
}

void __noreturn wasm_panic(const char *msg)
{
	kw_host_ops->write(2, msg, strlen(msg));
	kw_host_ops->write(2, "\n", 1);
	kw_host_ops->exit(253);
	for (;;)
		;
}

ssize_t wasm_console_write(const u8 *buf, size_t count)
{
	return kw_host_ops->write(1, buf, count);
}

ssize_t wasm_console_read(u8 *buf, size_t count)
{
	return kw_host_ops->read_stdin(buf, count);
}

void wasm_idle(long long timeout_ns)
{
	kw_host_ops->idle(timeout_ns);
}

void wasm_yield(void) {}

void __init wasm_setup_cmdline(void)
{
	const char *cmd = kw_host_ops->cmdline_ptr();
	if (cmd)
		strscpy(boot_command_line, cmd, COMMAND_LINE_SIZE);
}

#ifdef CONFIG_BLK_DEV_INITRD
void __init wasm_load_initrd(void)
{
	unsigned long size = 0;
	const unsigned char *src = kw_host_ops->initrd_ptr(&size);
	phys_addr_t base;

	if (!src || !size)
		return;
	base = memblock_phys_alloc(size, PAGE_SIZE);
	if (!base) {
		pr_err("initrd: cannot allocate %lu bytes\n", size);
		return;
	}
	memcpy(__va(base), src, size);
	initrd_start = (unsigned long)__va(base);
	initrd_end = initrd_start + size;
	initrd_below_start_ok = 1;
}
#endif

/* kwblk host driver bridge */
int wasm_driver_block_info(u32 dev, void *info)
{
	if (kw_host_ops && kw_host_ops->block_info)
		return kw_host_ops->block_info(dev, info);
	return -19;
}

int wasm_driver_block_submit(void *req)
{
	if (kw_host_ops && kw_host_ops->block_submit)
		return kw_host_ops->block_submit(req);
	return -19;
}

void *wasm_driver_block_reap(void)
{
	if (kw_host_ops && kw_host_ops->block_reap)
		return kw_host_ops->block_reap();
	return NULL;
}

/* kwvsock host driver bridge */
int wasm_driver_vsock_init(u32 guest_cid, u32 rx_max)
{
	if (kw_host_ops && kw_host_ops->vsock_init)
		return kw_host_ops->vsock_init(guest_cid, rx_max);
	return -19;
}

int wasm_driver_vsock_send(const void *hdr, const void *data, u32 len)
{
	if (kw_host_ops && kw_host_ops->vsock_send)
		return kw_host_ops->vsock_send(hdr, data, len);
	return -19;
}

int wasm_driver_vsock_keep(u32 guest_port, u32 host_port)
{
	if (kw_host_ops && kw_host_ops->vsock_keep)
		return kw_host_ops->vsock_keep(guest_port, host_port);
	return 0;
}

u32 wasm_driver_vsock_rx_len(void)
{
	if (kw_host_ops && kw_host_ops->vsock_rx_len)
		return kw_host_ops->vsock_rx_len();
	return 0;
}

int wasm_driver_vsock_recv(void *buf, u32 max)
{
	if (kw_host_ops && kw_host_ops->vsock_recv)
		return kw_host_ops->vsock_recv(buf, max);
	return 0;
}

/* Optional device stubs */
void wasm_dump_stacktrace(char *b, unsigned long m) { (void)b; (void)m; }
int wasm_snapshot_point(int r, const char *b, const unsigned long *f, unsigned long fb) { (void)r;(void)b;(void)f;(void)fb; return -38; }
unsigned int wasm_driver_console_size(void) { return (24u << 16) | 80u; }
unsigned long wasm_driver_net_init(unsigned long a) { (void)a; return (unsigned long)-19L; }
unsigned long wasm_driver_net_send(unsigned long a, unsigned long b) { (void)a;(void)b; return 0; }
unsigned long wasm_driver_net_rx_len(void) { return 0; }
unsigned long wasm_driver_net_recv(unsigned long a, unsigned long b) { (void)a;(void)b; return 0; }
unsigned int wasm_driver_shm_init(unsigned int a) { (void)a; return (unsigned int)-19; }
unsigned int wasm_driver_shm_request(unsigned long a, unsigned int b) { (void)a;(void)b; return 0; }
void wasm_driver_shm_attach(unsigned int a, unsigned int b, unsigned int c, unsigned long d, unsigned long e, unsigned int f) { (void)a;(void)b;(void)c;(void)d;(void)e;(void)f; }
void wasm_driver_shm_detach(unsigned int a) { (void)a; }
void wasm_driver_shm_reply(unsigned int a, unsigned int b) { (void)a;(void)b; }
unsigned int wasi_random_get(unsigned int a, unsigned int b) { (void)a;(void)b; return 28; }
void wasi_bad_ptr(const void *p) { (void)p; wasm_halt(253); }
""")

# 4. Full-SMP arch/wasm/kernel/unikernel.c (with all SMP fork/kstack/reap/signal/pthread fixes)
write("arch/wasm/kernel/unikernel.c", r"""// SPDX-License-Identifier: GPL-2.0-only
/*
 * Native SMP unikernel support (CONFIG_KW_UNIKERNEL + KW_NATIVE).
 *
 * Full-SMP multi-process (host COW fork() + dedicated Linux CPU slot),
 * execve() with __UKUDATA reset, pthreads, signals, shared futexes, and
 * 32 KiB MAP_SHARED kernel stack syscall trampoline.
 */

#include <linux/cpu.h>
#include <linux/cpuhotplug.h>
#include <linux/delay.h>
#include <linux/errno.h>
#include <linux/fdtable.h>
#include <linux/file.h>
#include <linux/fs.h>
#include <linux/futex.h>
#include <linux/hrtimer.h>
#include <linux/if.h>
#include <linux/in.h>
#include <linux/init.h>
#include <linux/kthread.h>
#include <linux/list.h>
#include <linux/mm.h>
#include <linux/mman.h>
#include <linux/mutex.h>
#include <linux/net.h>
#include <linux/printk.h>
#include <linux/route.h>
#include <linux/sched.h>
#include <linux/sched/signal.h>
#include <linux/sched/task.h>
#include <linux/sched/task_stack.h>
#include <linux/signal.h>
#include <linux/slab.h>
#include <linux/smp.h>
#include <linux/sockios.h>
#include <linux/spinlock.h>
#include <linux/string.h>
#include <linux/syscalls.h>
#include <linux/time64.h>
#include <linux/uaccess.h>
#include <linux/vmalloc.h>
#include <linux/wait.h>
#include <linux/workqueue.h>
#include <asm/cpu_local.h>
#include <asm/irq.h>
#include <asm/processor.h>
#include <asm/ptrace.h>
#include <asm/syscall.h>
#include <asm/unikernel.h>
#include <asm/unistd.h>
#include <asm/wasm.h>

extern void * const sys_call_table[];
extern struct task_struct *kw_uk_fork_prepare(unsigned long clone_flags, int target_cpu);
extern void kw_uk_fork_wake(struct task_struct *p);
extern pid_t kw_uk_clone_pinned(struct kernel_clone_args *args, int target_cpu);
extern void schedule_tail(struct task_struct *prev);

#ifdef CONFIG_SMP
extern int kw_fork_started_cpu;
extern int kw_uk_cpu_up_target(unsigned int cpu, enum cpuhp_state target);
#ifdef CONFIG_HOTPLUG_CPU
extern int kw_uk_cpu_down(unsigned int cpu);
#endif
extern void kw_fork_init_completion(unsigned int cpu);
static DEFINE_MUTEX(uk_fork_bringup_lock);
#endif

struct uk_app_entry {
	const char *name;
	int (*entry)(int argc, char **argv, char **envp);
};

/* Weak default multicall table (overridden by sealed collection) */
const struct uk_app_entry __weak kw_uk_app_table[] = {
	{ NULL, NULL }
};

int __weak kw_unikernel_entry(int argc, char **argv, char **envp)
{
	pr_info("unkernel: no application linked (weak kw_unikernel_entry)\n");
	return 0;
}

long kw_uk_trampoline(long (*fn)(void *), void *arg)
{
	return fn(arg);
}

static inline bool uk_valid_ptr(unsigned long addr, unsigned long len)
{
#ifdef __wasm__
	return addr >= memory_start && addr <= memory_end && len <= memory_end - addr;
#else
	return addr >= 4096UL && addr + len >= addr;
#endif
}

static inline unsigned long uk_kstack_top(void)
{
	return ((unsigned long)task_stack_page(current) + THREAD_SIZE - 64) & ~15UL;
}

/* -------------------------------------------------------------------------
 * Per-process MAP_PRIVATE state (lives in __UKUDATA via .udata.* section)
 * ------------------------------------------------------------------------- */
struct uk_sig_slot {
	void (*handler)(int);
	unsigned long flags;
};

static struct uk_sig_slot uk_sigactions[65] __section(".udata.uk_priv");
static unsigned long uk_brk_base __section(".udata.uk_priv");
static unsigned long uk_brk_cur __section(".udata.uk_priv");
static unsigned long uk_brk_end __section(".udata.uk_priv");

static long uk_sys_mmap(unsigned long addr, unsigned long len,
			unsigned long prot, unsigned long flags,
			unsigned long fd, unsigned long off)
{
	void *ptr;

	(void)prot;
	if (!len)
		return -EINVAL;
	len = PAGE_ALIGN(len);

	if ((flags & MAP_FIXED) && addr) {
		if (!uk_valid_ptr(addr, len))
			return -ENOMEM;
		if (flags & MAP_ANONYMOUS)
			memset((void *)addr, 0, len);
		return (long)addr;
	}

	if (flags & MAP_SHARED)
		ptr = kw_host_ops->mmap_shared(len);
	else
		ptr = kw_host_ops->mmap_priv(len);
	if (!ptr)
		return -ENOMEM;

	if (!(flags & MAP_ANONYMOUS) && (long)fd >= 0) {
		struct file *f = fget(fd);
		loff_t pos = off;

		if (!f) {
			kw_host_ops->munmap_host(ptr, len);
			return -EBADF;
		}
		kernel_read(f, ptr, len, &pos);
		fput(f);
	}
	return (long)ptr;
}

static long uk_sys_munmap(unsigned long addr, unsigned long len)
{
	if (!addr || !len)
		return 0;
	kw_host_ops->munmap_host((void *)addr, PAGE_ALIGN(len));
	return 0;
}

static long uk_sys_mremap(unsigned long old_addr, unsigned long old_len,
			  unsigned long new_len, unsigned long flags)
{
	long new_addr;
	size_t copy_len;

	if (!new_len)
		return -EINVAL;
	if (PAGE_ALIGN(new_len) <= PAGE_ALIGN(old_len))
		return (long)old_addr;
	if (!(flags & MREMAP_MAYMOVE))
		return -ENOMEM;

	new_addr = uk_sys_mmap(0, new_len, PROT_READ | PROT_WRITE,
			       MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (new_addr < 0)
		return new_addr;
	copy_len = min(old_len, new_len);
	memcpy((void *)new_addr, (const void *)old_addr, copy_len);
	uk_sys_munmap(old_addr, old_len);
	return new_addr;
}

static long uk_sys_brk(unsigned long new_brk)
{
	if (!uk_brk_base) {
		size_t sz = 64UL << 20;
		void *p = kw_host_ops->mmap_priv(sz);
		if (!p)
			return -ENOMEM;
		uk_brk_base = (unsigned long)p;
		uk_brk_cur = uk_brk_base;
		uk_brk_end = uk_brk_base + sz;
	}
	if (new_brk >= uk_brk_base && new_brk <= uk_brk_end)
		uk_brk_cur = new_brk;
	return (long)uk_brk_cur;
}

/* -------------------------------------------------------------------------
 * Shared linear-address futex (works across threads AND forked processes)
 * ------------------------------------------------------------------------- */

#define UK_FUTEX_BUCKETS 128

struct uk_futex_bucket {
	spinlock_t lock;
	wait_queue_head_t wq;
};

static struct uk_futex_bucket uk_futex_table[UK_FUTEX_BUCKETS];
static bool uk_futex_inited;

static void uk_futex_init_once(void)
{
	int i;

	if (uk_futex_inited)
		return;
	for (i = 0; i < UK_FUTEX_BUCKETS; i++) {
		spin_lock_init(&uk_futex_table[i].lock);
		init_waitqueue_head(&uk_futex_table[i].wq);
	}
	uk_futex_inited = true;
}

static struct uk_futex_bucket *uk_futex_bucket_for(const void *uaddr)
{
	unsigned long h = ((unsigned long)uaddr >> 2) ^ ((unsigned long)uaddr >> 10);
	return &uk_futex_table[h & (UK_FUTEX_BUCKETS - 1)];
}

static int uk_futex_wake_addr(const void *uaddr, int nr_wake)
{
	struct uk_futex_bucket *b = uk_futex_bucket_for(uaddr);
	unsigned long flags;

	if (nr_wake <= 0)
		return 0;
	spin_lock_irqsave(&b->lock, flags);
	if (nr_wake >= INT_MAX / 2)
		wake_up_all_locked(&b->wq);
	else
		__wake_up_locked(&b->wq, TASK_NORMAL, nr_wake);
	spin_unlock_irqrestore(&b->lock, flags);
	return nr_wake;
}

static long uk_sys_futex(u32 *uaddr, int op, u32 val,
			 const struct __kernel_timespec *utime,
			 u32 *uaddr2, u32 val3)
{
	int cmd = op & FUTEX_CMD_MASK;
	struct uk_futex_bucket *b;
	unsigned long flags;

	if (!uaddr || !uk_valid_ptr((unsigned long)uaddr, sizeof(u32)))
		return -EFAULT;

	b = uk_futex_bucket_for(uaddr);

	switch (cmd) {
	case FUTEX_WAIT:
	case FUTEX_WAIT_BITSET: {
		DEFINE_WAIT(wait);
		ktime_t expires = 0;
		enum hrtimer_mode mode = HRTIMER_MODE_REL;
		int ret = 0;

		if (utime) {
			if (!uk_valid_ptr((unsigned long)utime, sizeof(*utime)))
				return -EFAULT;
			if (utime->tv_sec < 0 || utime->tv_nsec < 0 ||
			    utime->tv_nsec >= NSEC_PER_SEC)
				return -EINVAL;
			expires = timespec64_to_ktime(
				(struct timespec64){ utime->tv_sec, utime->tv_nsec });
			if (cmd == FUTEX_WAIT_BITSET) {
				mode = HRTIMER_MODE_ABS;
				if (op & FUTEX_CLOCK_REALTIME) {
					ktime_t now = ktime_get_real();
					ktime_t delta = ktime_sub(expires, now);
					expires = ktime_compare(delta, 0) > 0 ? delta : 0;
					mode = HRTIMER_MODE_REL;
				}
			}
		}

		spin_lock_irqsave(&b->lock, flags);
		if (READ_ONCE(*uaddr) != val) {
			spin_unlock_irqrestore(&b->lock, flags);
			return -EAGAIN;
		}
		__add_wait_queue_entry_tail(&b->wq, &wait);
		set_current_state(TASK_INTERRUPTIBLE);
		spin_unlock_irqrestore(&b->lock, flags);

		if (utime) {
			if (!schedule_hrtimeout_range(&expires, 0, mode))
				ret = -ETIMEDOUT;
		} else {
			schedule();
		}

		spin_lock_irqsave(&b->lock, flags);
		list_del_init(&wait.entry);
		spin_unlock_irqrestore(&b->lock, flags);
		__set_current_state(TASK_RUNNING);

		if (ret == 0 && signal_pending(current))
			ret = -EINTR;
		return ret;
	}
	case FUTEX_WAKE:
	case FUTEX_WAKE_BITSET:
		return uk_futex_wake_addr(uaddr, (int)val);
	case FUTEX_REQUEUE:
	case FUTEX_CMP_REQUEUE: {
		int nr_wake = (int)val;
		int nr_requeue = (int)(unsigned long)utime;

		if (cmd == FUTEX_CMP_REQUEUE && READ_ONCE(*uaddr) != val3)
			return -EAGAIN;
		uk_futex_wake_addr(uaddr, nr_wake + nr_requeue);
		if (uaddr2 && uk_valid_ptr((unsigned long)uaddr2, sizeof(u32)))
			uk_futex_wake_addr(uaddr2, nr_requeue);
		return nr_wake;
	}
	default:
		return -ENOSYS;
	}
}

/* -------------------------------------------------------------------------
 * Per-CPU TLS, signals, fork CPU-slot allocator, and hot-unplug reaper
 * ------------------------------------------------------------------------- */

unsigned long kw_uk_current_tls;

unsigned long kw_uk_tls_get(void)
{
	return kw_this_cpu_local()->uk_tls;
}

void kw_uk_tls_set(unsigned long tp)
{
	current->thread.uk_tls = tp;
	kw_this_cpu_local()->uk_tls = tp;
}

void kw_uk_poll(void)
{
	kw_poll_now();
	cond_resched();
}

#ifdef CONFIG_SMP
static DEFINE_SPINLOCK(uk_cpu_slot_lock);
static unsigned long uk_cpu_slot_used;

static int uk_alloc_cpu_slot(void)
{
	unsigned long flags;
	int cpu, chosen = -1;

	spin_lock_irqsave(&uk_cpu_slot_lock, flags);
	for (cpu = 1; cpu < nr_cpu_ids && cpu < 64; cpu++) {
		if (!cpu_possible(cpu))
			continue;
		if (!cpu_online(cpu) && !(uk_cpu_slot_used & (1UL << cpu))) {
			uk_cpu_slot_used |= (1UL << cpu);
			chosen = cpu;
			break;
		}
	}
	spin_unlock_irqrestore(&uk_cpu_slot_lock, flags);
	return chosen;
}

static void uk_free_cpu_slot(int cpu)
{
	unsigned long flags;

	if (cpu <= 0 || cpu >= 64)
		return;
	spin_lock_irqsave(&uk_cpu_slot_lock, flags);
	uk_cpu_slot_used &= ~(1UL << cpu);
	spin_unlock_irqrestore(&uk_cpu_slot_lock, flags);
}

struct uk_reap_work {
	struct work_struct work;
	struct task_struct *task;
	int cpu;
};

static struct workqueue_struct *uk_reap_wq;

static void uk_reap_cpu_fn(struct work_struct *w)
{
	struct uk_reap_work *rw = container_of(w, struct uk_reap_work, work);
	struct task_struct *t = rw->task;
	int cpu = rw->cpu;

	kfree(rw);
	if (t) {
		while (READ_ONCE(t->__state) != TASK_DEAD || READ_ONCE(t->on_cpu))
			usleep_range(20, 100);
		put_task_struct(t);
	}
	mutex_lock(&uk_fork_bringup_lock);
#ifdef CONFIG_HOTPLUG_CPU
	if (cpu_online(cpu))
		kw_uk_cpu_down(cpu);
#endif
	uk_free_cpu_slot(cpu);
	mutex_unlock(&uk_fork_bringup_lock);
}

static void uk_schedule_cpu_reap(int cpu)
{
	struct uk_reap_work *rw;

	if (cpu <= 0)
		return;
	rw = kmalloc(sizeof(*rw), GFP_KERNEL);
	if (!rw)
		return;
	INIT_WORK(&rw->work, uk_reap_cpu_fn);
	get_task_struct(current);
	rw->task = current;
	rw->cpu = cpu;
	queue_work_on(0, uk_reap_wq ? uk_reap_wq : system_percpu_wq, &rw->work);
}

static void uk_flush_cpu_reap(void)
{
	if (uk_reap_wq)
		flush_workqueue(uk_reap_wq);
}
#endif

/* -------------------------------------------------------------------------
 * Real Unix signal registration & delivery on syscall return
 * ------------------------------------------------------------------------- */

struct uk_kernel_sigaction {
	void (*sa_handler)(int);
	unsigned long sa_flags;
	void (*sa_restorer)(void);
	sigset_t sa_mask;
};

static long uk_sys_rt_sigaction(int sig, const struct uk_kernel_sigaction *act,
				struct uk_kernel_sigaction *oact, size_t sigsetsize)
{
	struct pt_regs regs;
	struct uk_kernel_sigaction kact;
	typedef long (*uk_sys_fn_t)(const struct pt_regs *);

	if (sig < 1 || sig > 64 || sig == SIGKILL || sig == SIGSTOP)
		return -EINVAL;
	if (oact) {
		memset(oact, 0, sizeof(*oact));
		oact->sa_handler = uk_sigactions[sig].handler;
		oact->sa_flags = uk_sigactions[sig].flags;
	}
	if (act) {
		uk_sigactions[sig].handler = act->sa_handler;
		uk_sigactions[sig].flags = act->sa_flags;
		kact = *act;
		memset(&regs, 0, sizeof(regs));
		regs.orig_x0 = (u64)sig;
		regs.user.x[0] = (u64)sig;
		regs.user.x[1] = (u64)(unsigned long)&kact;
		regs.user.x[2] = 0;
		regs.user.x[3] = (u64)sigsetsize;
		regs.user.x[8] = __NR_rt_sigaction;
		return ((uk_sys_fn_t)sys_call_table[__NR_rt_sigaction])(&regs);
	}
	return 0;
}

static int uk_deliver_pending_signals(long *retp)
{
	struct ksignal ksig;
	struct kw_cpu_local *cl = kw_this_cpu_local();
	long ret = *retp;
	int need_restart = (ret == -ERESTARTSYS || ret == -ERESTARTNOINTR ||
			    ret == -ERESTARTNOHAND || ret == -ERESTART_RESTARTBLOCK);
	int delivered = 0;
	int allow_restart = 1;

	if (likely(!signal_pending(current))) {
		if (unlikely(need_restart)) {
			if (ret == -ERESTART_RESTARTBLOCK) {
				*retp = -EINTR;
				return 0;
			}
			return 1;
		}
		return 0;
	}
	while (get_signal(&ksig)) {
		int sig = ksig.sig;
		void (*handler)(int) = (sig >= 1 && sig <= 64) ? uk_sigactions[sig].handler : SIG_DFL;

		if (handler && handler != SIG_DFL && handler != SIG_IGN) {
			sigset_t oldmask = current->blocked;
			sigset_t newmask = oldmask;

			delivered = 1;
			if (ret == -ERESTARTNOHAND || ret == -ERESTART_RESTARTBLOCK)
				allow_restart = 0;
			else if (ret == -ERESTARTSYS && !(ksig.ka.sa.sa_flags & SA_RESTART))
				allow_restart = 0;

			sigorsets(&newmask, &newmask, &ksig.ka.sa.sa_mask);
			if (!(ksig.ka.sa.sa_flags & SA_NODEFER))
				sigaddset(&newmask, sig);
			set_current_blocked(&newmask);

			cl->in_userland = 1;
			barrier();
			handler(sig);
			barrier();
			cl->in_userland = 0;

			set_current_blocked(&oldmask);
		}
	}
	if (unlikely(need_restart)) {
		if (!delivered) {
			if (ret == -ERESTART_RESTARTBLOCK) {
				*retp = -EINTR;
				return 0;
			}
			return 1;
		}
		if (allow_restart)
			return 1;
		*retp = -EINTR;
	}
	return 0;
}

/* -------------------------------------------------------------------------
 * Threads (kw_uk_clone) and safe thread exit
 * ------------------------------------------------------------------------- */

void __noreturn kw_uk_finish_thread(void *unmap_base, unsigned long unmap_size)
{
	if (current->thread.uk_clear_child_tid) {
		int *tidp = (int *)current->thread.uk_clear_child_tid;
		current->thread.uk_clear_child_tid = NULL;
		WRITE_ONCE(*tidp, 0);
		uk_futex_wake_addr(tidp, 1);
	}
	if (unmap_base && unmap_size)
		uk_sys_munmap((unsigned long)unmap_base, unmap_size);
	if (current->thread.uk_stack) {
		void *s = current->thread.uk_stack;
		size_t sz = current->thread.uk_stack_size;
		current->thread.uk_stack = NULL;
		current->thread.uk_stack_size = 0;
		kw_host_ops->munmap_host(s, sz);
	}
#ifdef CONFIG_SMP
	if (current->thread.uk_fork_cpu > 0)
		uk_schedule_cpu_reap(current->thread.uk_fork_cpu);
#endif
	kthread_exit(0);
}

void kw_uk_unmap_exit(void *base, unsigned long size)
{
	kw_uk_exit_on_kstack(base, size);
}

struct uk_thread_ctx {
	int (*fn)(void *);
	void *arg;
	void *stack_top;
	void *owned_stack;
	size_t owned_stack_size;
	unsigned long tls;
	int *ptid;
	int *ctid;
	int flags;
	int target_cpu;
};

static long uk_thread_call_adapter(void *p)
{
	struct uk_thread_ctx *ctx = p;
	int (*fn)(void *) = ctx->fn;
	void *arg = ctx->arg;
	long rc;

	kfree(ctx);
	kw_this_cpu_local()->in_userland = 1;
	barrier();
	rc = fn(arg);
	barrier();
	kw_this_cpu_local()->in_userland = 0;
	return rc;
}

static int uk_thread_entry(void *p)
{
	struct uk_thread_ctx *ctx = p;
	unsigned long stack_top = (unsigned long)ctx->stack_top;

	set_thread_flag(TIF_UNIKERNEL);
	current->thread.uk_tls = ctx->tls;
	kw_this_cpu_local()->uk_tls = ctx->tls;
	current->thread.uk_stack = ctx->owned_stack;
	current->thread.uk_stack_size = ctx->owned_stack_size;
	current->thread.uk_fork_cpu = ctx->target_cpu;
	if ((ctx->flags & CLONE_CHILD_SETTID) && ctx->ctid)
		WRITE_ONCE(*ctx->ctid, task_pid_vnr(current));
	if ((ctx->flags & CLONE_CHILD_CLEARTID) && ctx->ctid)
		current->thread.uk_clear_child_tid = (int __user *)ctx->ctid;

	kw_uk_call_on_stack(uk_thread_call_adapter, ctx, stack_top & ~15UL);
	kw_uk_finish_thread(NULL, 0);
}

struct uk_clone_call {
	int (*fn)(void *);
	void *stack;
	int flags;
	void *arg;
	int *ptid;
	void *tls;
	int *ctid;
};

static long uk_clone_kstack(void *p)
{
	struct uk_clone_call *c = p;
	struct uk_thread_ctx *ctx;
	struct kernel_clone_args kargs = {
		.flags = CLONE_VM | CLONE_FS | CLONE_FILES |
			 CLONE_SIGHAND | CLONE_THREAD,
		.exit_signal = 0,
		.fn = uk_thread_entry,
		.kthread = 1,
	};
	pid_t tid;
	int target_cpu = -1;

	if (!c->fn)
		return -EINVAL;

	ctx = kzalloc(sizeof(*ctx), GFP_KERNEL);
	if (!ctx)
		return -ENOMEM;

	ctx->fn = c->fn;
	ctx->arg = c->arg;
	ctx->tls = (c->flags & CLONE_SETTLS) ? (unsigned long)c->tls : current->thread.uk_tls;
	ctx->ptid = c->ptid;
	ctx->ctid = c->ctid;
	ctx->flags = c->flags;
	ctx->target_cpu = -1;

	if (c->stack) {
		ctx->stack_top = c->stack;
	} else {
		size_t sz = 512UL << 10;
		void *s = kw_host_ops->mmap_priv(sz);
		if (!s) {
			kfree(ctx);
			return -ENOMEM;
		}
		ctx->owned_stack = s;
		ctx->owned_stack_size = sz;
		ctx->stack_top = (char *)s + sz;
	}

#ifdef CONFIG_SMP
	target_cpu = uk_alloc_cpu_slot();
	if (target_cpu < 0) {
		uk_flush_cpu_reap();
		target_cpu = uk_alloc_cpu_slot();
	}
	if (target_cpu > 0) {
		int err;
		mutex_lock(&uk_fork_bringup_lock);
		/* Bring CPU up to BRINGUP_CPU-1 first so idle_thread_get(target_cpu)
		 * is allocated, then start the host pthread directly inside the
		 * calling host process so the thread shares the caller's MAP_PRIVATE
		 * stacks/heap/__UKUDATA (essential inside forked children!). */
		err = kw_uk_cpu_up_target(target_cpu, CPUHP_BRINGUP_CPU - 1);
		if (!err) {
			struct task_struct *idle = idle_task(target_cpu);
			kw_fork_init_completion(target_cpu);
			WRITE_ONCE(kw_fork_started_cpu, target_cpu);
			err = kw_host_ops->cpu_start(target_cpu, idle);
			if (!err) {
				err = kw_uk_cpu_up_target(target_cpu, CPUHP_ONLINE);
			} else {
				WRITE_ONCE(kw_fork_started_cpu, -1);
			}
		}
		mutex_unlock(&uk_fork_bringup_lock);
		if (err) {
			uk_free_cpu_slot(target_cpu);
			target_cpu = -1;
		}
	}
	if (target_cpu < 0)
		target_cpu = smp_processor_id();
#endif
	ctx->target_cpu = (target_cpu == smp_processor_id()) ? -1 : target_cpu;

	kargs.fn_arg = ctx;
	tid = kw_uk_clone_pinned(&kargs, target_cpu);
	if (tid < 0) {
		if (ctx->owned_stack)
			kw_host_ops->munmap_host(ctx->owned_stack, ctx->owned_stack_size);
		kfree(ctx);
		return tid;
	}
	if ((c->flags & CLONE_PARENT_SETTID) && c->ptid)
		WRITE_ONCE(*c->ptid, tid);
	return tid;
}

long kw_uk_clone(int (*fn)(void *), void *stack, int flags, void *arg,
		 int *ptid, void *tls, int *ctid)
{
	struct uk_clone_call call = {
		.fn = fn, .stack = stack, .flags = flags, .arg = arg,
		.ptid = ptid, .tls = tls, .ctid = ctid,
	};
	return kw_uk_call_on_stack(uk_clone_kstack, &call, uk_kstack_top());
}

/* -------------------------------------------------------------------------
 * Full-SMP fork() (host COW process + dedicated Linux CPU slot) & execve()
 * ------------------------------------------------------------------------- */

#ifdef CONFIG_SMP
struct uk_fork_step {
	unsigned long clone_flags;
	int child_cpu;
	struct task_struct *child;
	struct task_struct *prev;
	long rc;
};

static long uk_fork_phase1_kstack(void *arg)
{
	struct uk_fork_step *st = arg;
	int err;

	st->child_cpu = uk_alloc_cpu_slot();
	for (int retry = 0; st->child_cpu < 0 && retry < 8; retry++) {
		uk_flush_cpu_reap();
		st->child_cpu = uk_alloc_cpu_slot();
		if (st->child_cpu < 0)
			msleep(1);
	}
	if (st->child_cpu < 0) {
		pr_warn("unkernel: fork: no free SMP CPU slots (NR_CPUS=%d)\n", nr_cpu_ids);
		return -EAGAIN;
	}

	mutex_lock(&uk_fork_bringup_lock);
	err = kw_uk_cpu_up_target(st->child_cpu, CPUHP_BRINGUP_CPU - 1);
	if (err) {
		mutex_unlock(&uk_fork_bringup_lock);
		uk_free_cpu_slot(st->child_cpu);
		return err;
	}

	st->child = kw_uk_fork_prepare(st->clone_flags & ~CSIGNAL, st->child_cpu);
	if (IS_ERR(st->child)) {
		long e = PTR_ERR(st->child);
		mutex_unlock(&uk_fork_bringup_lock);
		uk_free_cpu_slot(st->child_cpu);
		return e;
	}

	kw_fork_init_completion(st->child_cpu);
	WRITE_ONCE(kw_fork_started_cpu, st->child_cpu);
	return 0;
}

static long uk_fork_parent_finish_kstack(void *arg)
{
	struct uk_fork_step *st = arg;
	int err;

	if (st->rc < 0) {
		WRITE_ONCE(kw_fork_started_cpu, -1);
		mutex_unlock(&uk_fork_bringup_lock);
		uk_free_cpu_slot(st->child_cpu);
		return st->rc;
	}
	err = kw_uk_cpu_up_target(st->child_cpu, CPUHP_ONLINE);
	mutex_unlock(&uk_fork_bringup_lock);
	if (err)
		return err;
	kw_uk_fork_wake(st->child);
	return task_pid_vnr(st->child);
}

static long uk_fork_child_finish_kstack(void *arg)
{
	struct uk_fork_step *st = arg;

	schedule_tail(st->prev);
	kw_this_cpu_local()->uk_tls = current->thread.uk_tls;
	return 0;
}
#endif

static long uk_sys_fork(unsigned long clone_flags)
{
#ifdef CONFIG_SMP
	struct uk_fork_step st;
	void *prev;
	int is_child = 0;
	long err;

	memset(&st, 0, sizeof(st));
	st.clone_flags = clone_flags;

	err = kw_uk_call_on_stack(uk_fork_phase1_kstack, &st, uk_kstack_top());
	if (err < 0)
		return err;

	/* Run host fork() on the MAP_PRIVATE user stack so child inherits COW user stack! */
	prev = kw_host_ops->host_fork(st.child_cpu, idle_task(st.child_cpu), st.child, &is_child);
	if (!is_child) {
		st.rc = (long)prev;
		return kw_uk_call_on_stack(uk_fork_parent_finish_kstack, &st, uk_kstack_top());
	}

	st.prev = (struct task_struct *)prev;
	return kw_uk_call_on_stack(uk_fork_child_finish_kstack, &st, uk_kstack_top());
#else
	return -ENOSYS;
#endif
}

#define UK_MAX_ARGS 128
#define UK_MAX_ENV  64

struct uk_exec_ctx {
	int (*entry)(int, char **, char **);
	int argc;
	char **argv;
	char **envp;
};

static long uk_exec_call_adapter(void *p)
{
	struct uk_exec_ctx *c = p;
	int (*entry)(int, char **, char **) = c->entry;
	int argc = c->argc;
	char **argv = c->argv;
	char **envp = c->envp;
	long rc;

	kw_this_cpu_local()->in_userland = 1;
	barrier();
	rc = entry(argc, argv, envp);
	barrier();
	kw_this_cpu_local()->in_userland = 0;
	return rc;
}

static long uk_sys_execve(const char *filename, char *const argv[], char *const envp[])
{
	const struct uk_app_entry *app = NULL;
	const char *base;
	char *kbuf, *p;
	char **kargv, **kenvp;
	int argc = 0, envc = 0, i;
	size_t total = 0, alloc_sz;
	void *new_stack;
	struct uk_exec_ctx ctx;
	long rc;

	if (!filename)
		return -EFAULT;
	base = strrchr(filename, '/');
	base = base ? base + 1 : filename;

	for (i = 0; kw_uk_app_table[i].name; i++) {
		if (strcmp(kw_uk_app_table[i].name, filename) == 0 ||
		    strcmp(kw_uk_app_table[i].name, base) == 0) {
			app = &kw_uk_app_table[i];
			break;
		}
	}
	if (!app)
		return -ENOENT;

	if (argv) {
		while (argc < UK_MAX_ARGS && argv[argc]) {
			total += strlen(argv[argc]) + 1;
			argc++;
		}
	}
	if (envp) {
		while (envc < UK_MAX_ENV && envp[envc]) {
			total += strlen(envp[envc]) + 1;
			envc++;
		}
	}
	alloc_sz = PAGE_ALIGN(total + (argc + envc + 4) * sizeof(char *) + 256);
	kbuf = kw_host_ops->mmap_priv(alloc_sz);
	if (!kbuf)
		return -ENOMEM;

	kargv = (char **)kbuf;
	kenvp = kargv + argc + 1;
	p = (char *)(kenvp + envc + 1);
	for (i = 0; i < argc; i++) {
		size_t l = strlen(argv[i]) + 1;
		memcpy(p, argv[i], l);
		kargv[i] = p;
		p += l;
	}
	kargv[argc] = NULL;
	for (i = 0; i < envc; i++) {
		size_t l = strlen(envp[i]) + 1;
		memcpy(p, envp[i], l);
		kenvp[i] = p;
		p += l;
	}
	kenvp[envc] = NULL;

	if (current->files) {
		struct fdtable *fdt;
		unsigned int max_fds, fd;

		rcu_read_lock();
		fdt = files_fdtable(current->files);
		max_fds = fdt->max_fds;
		rcu_read_unlock();
		for (fd = 0; fd < max_fds; fd++) {
			bool cloexec;
			rcu_read_lock();
			fdt = files_fdtable(current->files);
			cloexec = (fd < fdt->max_fds) &&
				  test_bit(fd, fdt->close_on_exec);
			rcu_read_unlock();
			if (cloexec)
				close_fd(fd);
		}
	}

	kw_host_ops->host_exec_reset_udata();
	kw_this_cpu_local()->uk_tls = 0;
	current->thread.uk_tls = 0;

	new_stack = kw_host_ops->mmap_priv(2UL << 20);
	if (!new_stack)
		return -ENOMEM;

	ctx.entry = app->entry;
	ctx.argc = argc;
	ctx.argv = kargv;
	ctx.envp = kenvp;

	rc = kw_uk_call_on_stack(uk_exec_call_adapter, &ctx,
				 ((unsigned long)new_stack + (2UL << 20)) & ~15UL);
	kw_uk_syscall(__NR_exit_group, rc & 0xff, 0, 0, 0, 0, 0);
	for (;;)
		;
}

static void __noreturn uk_do_process_exit(long code)
{
	if (task_pid_nr(current) == 1) {
		ksys_sync();
		wasm_halt((int)(code & 0xff));
	}
#ifdef CONFIG_SMP
	if (current->thread.uk_fork_cpu > 0)
		uk_schedule_cpu_reap(current->thread.uk_fork_cpu);
#endif
	do_exit((code & 0xff) << 8);
}

/* -------------------------------------------------------------------------
 * Direct Linux syscall entry (executed on MAP_SHARED 32 KiB kernel stack)
 * ------------------------------------------------------------------------- */

typedef long (*uk_sys_fn_t)(const struct pt_regs *);

struct uk_syscall_args {
	long nr, a0, a1, a2, a3, a4, a5;
};

static long uk_syscall_body(void *arg)
{
	struct uk_syscall_args *u = arg;
	struct pt_regs regs;
	long nr = u->nr;
	long ret;

restart:
	switch (nr) {
	case __NR_mmap:
		ret = uk_sys_mmap(u->a0, u->a1, u->a2, u->a3, u->a4, u->a5);
		goto out;
	case __NR_munmap:
		ret = uk_sys_munmap(u->a0, u->a1);
		goto out;
	case __NR_mremap:
		ret = uk_sys_mremap(u->a0, u->a1, u->a2, u->a3);
		goto out;
	case __NR_mprotect:
	case __NR_madvise:
	case __NR_set_robust_list:
	case __NR_get_robust_list:
	case __NR_sigaltstack:
		ret = 0;
		goto out;
	case __NR_membarrier:
		ret = -ENOSYS;
		goto out;
	case __NR_brk:
		ret = uk_sys_brk(u->a0);
		goto out;
	case __NR_futex:
		ret = uk_sys_futex((u32 *)u->a0, (int)u->a1, (u32)u->a2,
				   (const struct __kernel_timespec *)u->a3,
				   (u32 *)u->a4, (u32)u->a5);
		goto out;
	case __NR_set_tid_address:
		current->thread.uk_clear_child_tid = (int __user *)u->a0;
		ret = task_pid_vnr(current);
		goto out;
	case __NR_execve:
		ret = uk_sys_execve((const char *)u->a0, (char *const *)u->a1,
				    (char *const *)u->a2);
		goto out;
	case __NR_rt_sigaction:
		ret = uk_sys_rt_sigaction((int)u->a0,
					  (const struct uk_kernel_sigaction *)u->a1,
					  (struct uk_kernel_sigaction *)u->a2,
					  (size_t)u->a3);
		goto out;
	case __NR_exit_group:
		uk_do_process_exit(u->a0);
	case __NR_exit:
		if (task_pid_nr(current) == 1 || current == current->group_leader)
			uk_do_process_exit(u->a0);
		kw_uk_exit_on_kstack(NULL, 0);
	default:
		break;
	}

	if (nr < 0 || nr >= __NR_syscalls) {
		ret = -ENOSYS;
		goto out;
	}

	regs.orig_x0 = (u64)u->a0;
	regs.user.x[0] = (u64)u->a0;
	regs.user.x[1] = (u64)u->a1;
	regs.user.x[2] = (u64)u->a2;
	regs.user.x[3] = (u64)u->a3;
	regs.user.x[4] = (u64)u->a4;
	regs.user.x[5] = (u64)u->a5;
	regs.user.x[8] = (u64)nr;

	ret = ((uk_sys_fn_t)sys_call_table[nr])(&regs);

out:
	if (unlikely(uk_deliver_pending_signals(&ret)))
		goto restart;
	kw_poll_now();
	return ret;
}

long kw_uk_syscall(long nr, long a0, long a1, long a2,
		   long a3, long a4, long a5)
{
	struct kw_cpu_local *cl = kw_this_cpu_local();
	struct uk_syscall_args u = { nr, a0, a1, a2, a3, a4, a5 };
	long ret;

	cl->in_userland = 0;
	barrier();

	if (nr == __NR_clone && !(a0 & CLONE_VM)) {
		ret = uk_sys_fork((unsigned long)a0);
		kw_this_cpu_local()->in_userland = 1;
		return ret;
	}

	/* Run syscall body on MAP_SHARED kernel stack so waitqueues/completions are shared across forks */
	ret = kw_uk_call_on_stack(uk_syscall_body, &u, uk_kstack_top());

	barrier();
	kw_this_cpu_local()->in_userland = 1;
	return ret;
}

static void uk_setup_fs(void)
{
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/dev", 0755, 0, 0, 0);
	kw_uk_syscall(__NR_mount, (long)"devtmpfs", (long)"/dev", (long)"devtmpfs", 0, 0, 0);
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/proc", 0755, 0, 0, 0);
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/sys", 0755, 0, 0, 0);
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/tmp", 01777, 0, 0, 0);
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/mnt", 0755, 0, 0, 0);
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/etc", 0755, 0, 0, 0);
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/dev/shm", 01777, 0, 0, 0);

	kw_uk_syscall(__NR_mount, (long)"proc", (long)"/proc", (long)"proc", 0, 0, 0);
	kw_uk_syscall(__NR_mount, (long)"sysfs", (long)"/sys", (long)"sysfs", 0, 0, 0);
	kw_uk_syscall(__NR_mount, (long)"tmpfs", (long)"/tmp", (long)"tmpfs", 0, 0, 0);
	kw_uk_syscall(__NR_mount, (long)"tmpfs", (long)"/dev/shm", (long)"tmpfs", 0, 0, 0);

	if (kw_uk_syscall(__NR_fcntl, 1, F_GETFD, 0, 0, 0, 0) < 0) {
		long cfd = kw_uk_syscall(__NR_openat, AT_FDCWD, (long)"/dev/console", O_RDWR, 0, 0, 0);
		if (cfd >= 0) {
			if (cfd != 0) kw_uk_syscall(__NR_dup3, cfd, 0, 0, 0, 0, 0);
			if (cfd != 1) kw_uk_syscall(__NR_dup3, cfd, 1, 0, 0, 0, 0);
			if (cfd != 2) kw_uk_syscall(__NR_dup3, cfd, 2, 0, 0, 0, 0);
			if (cfd > 2) kw_uk_syscall(__NR_close, cfd, 0, 0, 0, 0, 0);
		}
	}
}

#ifdef CONFIG_INET
static void uk_set_ipv4(int sfd, const char *ifname, u32 ip_be, u32 mask_be)
{
	struct ifreq ifr;
	struct sockaddr_in *sin = (struct sockaddr_in *)&ifr.ifr_addr;

	memset(&ifr, 0, sizeof(ifr));
	strscpy(ifr.ifr_name, ifname, IFNAMSIZ);
	if (kw_uk_syscall(__NR_ioctl, sfd, SIOCGIFINDEX, (long)&ifr, 0, 0, 0) < 0)
		return;

	memset(&ifr, 0, sizeof(ifr));
	strscpy(ifr.ifr_name, ifname, IFNAMSIZ);
	sin->sin_family = AF_INET;
	sin->sin_addr.s_addr = ip_be;
	kw_uk_syscall(__NR_ioctl, sfd, SIOCSIFADDR, (long)&ifr, 0, 0, 0);

	memset(&ifr, 0, sizeof(ifr));
	strscpy(ifr.ifr_name, ifname, IFNAMSIZ);
	sin->sin_family = AF_INET;
	sin->sin_addr.s_addr = mask_be;
	kw_uk_syscall(__NR_ioctl, sfd, SIOCSIFNETMASK, (long)&ifr, 0, 0, 0);

	memset(&ifr, 0, sizeof(ifr));
	strscpy(ifr.ifr_name, ifname, IFNAMSIZ);
	ifr.ifr_flags = IFF_UP | IFF_RUNNING;
	kw_uk_syscall(__NR_ioctl, sfd, SIOCSIFFLAGS, (long)&ifr, 0, 0, 0);
}

static void uk_setup_net(void)
{
	int sfd = (int)kw_uk_syscall(__NR_socket, AF_INET, SOCK_DGRAM, 0, 0, 0, 0);
	if (sfd < 0)
		return;
	uk_set_ipv4(sfd, "lo", htonl(0x7f000001U), htonl(0xff000000U));
	kw_uk_syscall(__NR_close, sfd, 0, 0, 0, 0, 0);
}
#else
static void uk_setup_net(void) {}
#endif

struct uk_main_ctx {
	int argc;
	char **argv;
	char **envp;
};

static long uk_run_main(void *p)
{
	struct uk_main_ctx *c = p;
	long rc;

	kw_this_cpu_local()->in_userland = 1;
	barrier();
	rc = kw_unikernel_entry(c->argc, c->argv, c->envp);
	barrier();
	kw_this_cpu_local()->in_userland = 0;
	return rc;
}

static char *uk_next_tok(char **p)
{
	char *s = *p, *start, *dst;

	while (*s == ' ' || *s == '\t')
		s++;
	if (!*s) {
		*p = s;
		return NULL;
	}
	start = s;
	dst = s;
	if (*s == '"') {
		s++;
		while (*s && *s != '"') {
			if (*s == '\\' && s[1])
				s++;
			*dst++ = *s++;
		}
		if (*s == '"')
			s++;
	} else {
		while (*s && *s != ' ' && *s != '\t')
			*dst++ = *s++;
	}
	if (*s)
		s++;
	*dst = '\0';
	*p = s;
	return start;
}

int kw_unikernel_exec(void)
{
	static char cmd_buf[COMMAND_LINE_SIZE];
	static char *argv_buf[UK_MAX_ARGS + 1];
	static char *envp_buf[UK_MAX_ENV + 4];
	int argc = 0, envc = 0;
	size_t stack_kb = 2048;
	char *p, *tok;
	bool after_sep = false;
	void *stack;
	struct uk_main_ctx ctx;
	long rc;

	uk_futex_init_once();
#ifdef CONFIG_SMP
	uk_reap_wq = alloc_workqueue("uk_reap", WQ_PERCPU, 1);
#endif
	set_thread_flag(TIF_UNIKERNEL);
	current->flags &= ~PF_KTHREAD;

	uk_setup_fs();
#ifdef CONFIG_SMP
	set_cpus_allowed_ptr(current, cpumask_of(0));
#endif
	uk_setup_net();

	argv_buf[argc++] = "rekernel";
	envp_buf[envc++] = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
	envp_buf[envc++] = "HOME=/";
	envp_buf[envc++] = "TERM=xterm-256color";

	strscpy(cmd_buf, saved_command_line ? saved_command_line : "", sizeof(cmd_buf));
	p = cmd_buf;
	while ((tok = uk_next_tok(&p)) != NULL) {
		if (!after_sep) {
			if (strcmp(tok, "--") == 0) {
				after_sep = true;
			} else if (strncmp(tok, "kw.env.", 7) == 0 && envc < UK_MAX_ENV) {
				envp_buf[envc++] = tok + 7;
			} else if (strncmp(tok, "kw.argv0=", 9) == 0) {
				argv_buf[0] = tok + 9;
			} else if (strncmp(tok, "kw.stack=", 9) == 0) {
				unsigned long v = 0;
				if (!kstrtoul(tok + 9, 10, &v) && v >= 64 && v <= 16384)
					stack_kb = v;
			}
		} else if (argc < UK_MAX_ARGS) {
			argv_buf[argc++] = tok;
		}
	}
	argv_buf[argc] = NULL;
	envp_buf[envc] = NULL;

	stack = kw_host_ops->mmap_priv(stack_kb << 10);
	if (!stack)
		panic("unkernel: failed to allocate %zu KiB user stack", stack_kb);

	ctx.argc = argc;
	ctx.argv = argv_buf;
	ctx.envp = envp_buf;

	rc = kw_uk_call_on_stack(uk_run_main, &ctx,
				 ((unsigned long)stack + (stack_kb << 10)) & ~15UL);
	kw_host_ops->munmap_host(stack, stack_kb << 10);

	ksys_sync();
	wasm_halt((int)(rc & 0xff));
	return 0;
}
""")

# 5. Kbuild / Makefile / Kconfig patches
patch("scripts/Makefile.clang",
    "CLANG_TARGET_FLAGS_wasm\t\t:= wasm-linux-musl",
    "ifeq ($(KW_NATIVE_ARCH),arm64)\n"
    "CLANG_TARGET_FLAGS_wasm\t\t:= aarch64-linux-gnu\n"
    "else ifeq ($(KW_NATIVE_ARCH),x86_64)\n"
    "CLANG_TARGET_FLAGS_wasm\t\t:= x86_64-linux-gnu\n"
    "else\n"
    "CLANG_TARGET_FLAGS_wasm\t\t:= wasm-linux-musl\n"
    "endif")

patch("scripts/Makefile.build",
    "cmd_cc_s_c = $(CC) $(filter-out $(DEBUG_CFLAGS) $(CC_FLAGS_LTO), $(c_flags)) -fverbose-asm -S -o $@ $<",
    "cmd_cc_s_c = $(CC) $(filter-out $(DEBUG_CFLAGS) $(CC_FLAGS_LTO) -flto=thin, $(c_flags)) -fverbose-asm -S -o $@ $<")

mod_mk = os.path.join(L, "scripts/mod/Makefile")
if "CFLAGS_empty.o += -fno-lto" not in open(mod_mk).read():
    with open(mod_mk, "a") as f:
        f.write("\nCFLAGS_empty.o += -fno-lto\n")

patch("arch/wasm/Kconfig",
    "\tselect GENERIC_SMP_IDLE_THREAD if SMP\n"
    "\tselect ARCH_USE_QUEUED_RWLOCKS if SMP\n"
    "\tselect ARCH_TASKS_STAY_ON_CPU if SMP",
    "\tselect GENERIC_SMP_IDLE_THREAD if SMP\n"
    "\tselect ARCH_USE_QUEUED_RWLOCKS if SMP\n"
    "\tselect ARCH_TASKS_STAY_ON_CPU if SMP && !KW_UNIKERNEL\n"
    "\tselect HOTPLUG_CPU if SMP")

patch("arch/wasm/Kconfig",
    "config NR_CPUS\n\tint \"Maximum number of CPUs (2-32)\" if SMP\n\trange 2 32 if SMP\n\tdefault 16 if SMP",
    "config NR_CPUS\n\tint \"Maximum number of CPUs (2-64)\" if SMP\n\trange 2 64 if SMP\n\tdefault 32 if SMP\n\n"
    "config HOTPLUG_CPU\n\tbool \"Support for hot-pluggable CPUs\"\n\tdepends on SMP\n\tdefault y")

patch("arch/wasm/Makefile",
    "KCFLAGS += -nostdlib -fno-builtin\n"
    "KCFLAGS += -march=wasm64\n"
    "KAFLAGS += -march=wasm64\n"
    "KBUILD_LDFLAGS += -mwasm64\n\n"
    "# An SMP kernel (CONFIG_SMP) always links against a shared memory.\n"
    "ifeq ($(CONFIG_SMP),y)\n"
    "KW_SHARED_MEMORY := 1\n"
    "endif",
    "ifeq ($(KW_NATIVE_ARCH),arm64)\n"
    "UTS_MACHINE := aarch64\n"
    "KCFLAGS := $(filter-out -msimd128 -mrelaxed-simd -mtail-call -mextended-const,$(KCFLAGS))\n"
    "KCFLAGS += -O3 -march=armv8.2-a -mno-outline-atomics -flto=thin -fPIE -fvisibility=hidden -ffixed-x18 -ffixed-x28 -fno-builtin -Wno-gnu-variable-sized-type-not-at-end -DKW_NATIVE=1 -DKW_NATIVE_ARM64=1\n"
    "KAFLAGS += -fPIE -ffixed-x18 -ffixed-x28\n"
    "KW_ATOMICS := 0\n"
    "KW_SHARED_MEMORY := 0\n"
    "else ifeq ($(KW_NATIVE_ARCH),x86_64)\n"
    "UTS_MACHINE := x86_64\n"
    "KCFLAGS := $(filter-out -msimd128 -mrelaxed-simd -mtail-call -mextended-const,$(KCFLAGS))\n"
    "KCFLAGS += -O3 -flto=thin -fPIE -fvisibility=hidden -mno-red-zone -fno-builtin -Wno-gnu-variable-sized-type-not-at-end -DKW_NATIVE=1 -DKW_NATIVE_X86_64=1\n"
    "KAFLAGS += -fPIE\n"
    "KW_ATOMICS := 0\n"
    "KW_SHARED_MEMORY := 0\n"
    "else\n"
    "KCFLAGS += -nostdlib -fno-builtin\n"
    "KCFLAGS += -march=wasm64\n"
    "KAFLAGS += -march=wasm64\n"
    "KBUILD_LDFLAGS += -mwasm64\n\n"
    "# An SMP kernel (CONFIG_SMP) always links against a shared memory.\n"
    "ifeq ($(CONFIG_SMP),y)\n"
    "KW_SHARED_MEMORY := 1\n"
    "endif\n"
    "endif")

# 6. arch/wasm header guards for !__wasm__
patch("arch/wasm/include/asm/asm.h",
    "#ifdef __ASSEMBLER__\n#define __ASM_DECL(name, type) .globaltype name, type\n#else\n"
    "#define __ASM_DECL(name, type) __asm__ (\".globaltype \" #name \", \" type \"\\n\\t\");\n#endif\n\n"
    "__ASM_DECL(__stack_pointer, iLONG)\n__ASM_DECL(current, iLONG)",
    "#ifdef __wasm__\n#ifdef __ASSEMBLER__\n#define __ASM_DECL(name, type) .globaltype name, type\n#else\n"
    "#define __ASM_DECL(name, type) __asm__ (\".globaltype \" #name \", \" type \"\\n\\t\");\n#endif\n\n"
    "__ASM_DECL(__stack_pointer, iLONG)\n__ASM_DECL(current, iLONG)\n#else\n#define __ASM_DECL(name, type)\n#endif")

patch("arch/wasm/include/asm/irqflags.h",
    "#define arch_local_save_flags arch_local_save_flags\n"
    "static __always_inline unsigned long arch_local_save_flags(void)\n{\n"
    "\tunsigned int flags;\n\n"
    "\t__asm__ volatile(\"global.get kw_irq_flags\\n\\t\"\n"
    "\t\t\t \"local.set %0\" : \"=r\"(flags));\n\treturn flags;\n}\n\n"
    "static __always_inline void kw_irq_flags_set(unsigned long flags)\n{\n"
    "\t__asm__ volatile(\"local.get %0\\n\\t\"\n"
    "\t\t\t \"global.set kw_irq_flags\" : : \"r\"((unsigned int)flags) : \"memory\");\n}\n\n"
    "/* This CPU's word of pending interrupts and IPIs (non-zero: something to take). */\n"
    "static __always_inline unsigned int kw_irq_pending(void)\n{\n"
    "\tconst volatile unsigned int *word;\n\n"
    "\t__asm__ volatile(\"global.get kw_irq_word\\n\\t\"\n"
    "\t\t\t \"local.set %0\" : \"=r\"(word));\n\treturn *word;\n}",
    "#ifdef __wasm__\n"
    "#define arch_local_save_flags arch_local_save_flags\n"
    "static __always_inline unsigned long arch_local_save_flags(void)\n{\n"
    "\tunsigned int flags;\n\n"
    "\t__asm__ volatile(\"global.get kw_irq_flags\\n\\t\"\n"
    "\t\t\t \"local.set %0\" : \"=r\"(flags));\n\treturn flags;\n}\n\n"
    "static __always_inline void kw_irq_flags_set(unsigned long flags)\n{\n"
    "\t__asm__ volatile(\"local.get %0\\n\\t\"\n"
    "\t\t\t \"global.set kw_irq_flags\" : : \"r\"((unsigned int)flags) : \"memory\");\n}\n\n"
    "static __always_inline unsigned int kw_irq_pending(void)\n{\n"
    "\tconst volatile unsigned int *word;\n\n"
    "\t__asm__ volatile(\"global.get kw_irq_word\\n\\t\"\n"
    "\t\t\t \"local.set %0\" : \"=r\"(word));\n\treturn *word;\n}\n"
    "#else\n"
    "#include <asm/cpu_local.h>\n"
    "#define arch_local_save_flags arch_local_save_flags\n"
    "static __always_inline unsigned long arch_local_save_flags(void)\n{\n"
    "\treturn kw_this_cpu_local()->irq_flags;\n}\n\n"
    "static __always_inline void kw_irq_flags_set(unsigned long flags)\n{\n"
    "\tkw_this_cpu_local()->irq_flags = flags;\n"
    "\t__asm__ volatile(\"\" ::: \"memory\");\n}\n\n"
    "static __always_inline unsigned int kw_irq_pending(void)\n{\n"
    "\tconst volatile unsigned int *word = kw_this_cpu_local()->irq_word;\n"
    "\treturn word ? *word : 0;\n}\n"
    "#endif")

patch("arch/wasm/include/asm/page.h",
    "#define ARCH_PFN_OFFSET\t\t(0UL)",
    "#ifdef __wasm__\n#define ARCH_PFN_OFFSET\t\t(0UL)\n#else\nextern unsigned long memory_start;\n#define ARCH_PFN_OFFSET\t\t(memory_start >> PAGE_SHIFT)\n#endif")

patch("arch/wasm/include/asm/wasi.h",
    "#define __wasi_import(name) \\\n\t__attribute__((import_module(\"wasi_snapshot_preview1\"), import_name(#name)))",
    "#ifdef __wasm__\n#define __wasi_import(name) \\\n\t__attribute__((import_module(\"wasi_snapshot_preview1\"), import_name(#name)))\n#else\n#define __wasi_import(name)\n#endif")

patch("arch/wasm/include/asm/wasm.h",
    "#define __unkernel_import(name) \\\n\t__attribute__((import_module(\"unkernel\"), import_name(#name)))",
    "#ifdef __wasm__\n#define __unkernel_import(name) \\\n\t__attribute__((import_module(\"unkernel\"), import_name(#name)))\n#else\n#define __unkernel_import(name)\n#endif")

patch("arch/wasm/include/asm/processor.h",
    "\tint __user *uk_clear_child_tid;\n#endif",
    "\tint __user *uk_clear_child_tid;\n\tint uk_fork_cpu;\n\tint uk_host_pid;\n#endif")

# Bump THREAD_SIZE_ORDER to 3 (32 KiB MAP_SHARED kernel stack per task)
patch("arch/wasm/include/asm/thread_info.h",
    "#define THREAD_SIZE_ORDER\t(2)",
    "#define THREAD_SIZE_ORDER\t(3)")

# 7. arch/wasm/kernel/Makefile
patch("arch/wasm/kernel/Makefile",
    "obj-y += entry.o\nobj-y += head.o",
    "ifneq ($(KW_NATIVE_ARCH),)\nobj-y += native_entry.o\nelse\nobj-y += entry.o\nobj-y += head.o\nendif")

patch("arch/wasm/kernel/Makefile",
    "obj-y += wasi.o",
    "ifeq ($(KW_NATIVE_ARCH),)\nobj-y += wasi.o\nendif")

# 8. irq.c, wait.c, park.c, smp.c, time.c, setup.c, random.c, fault.c, tlb.c, process.c
patch("arch/wasm/kernel/irq.c",
    "\tatomic_or(bits, (atomic_t *)word);\n"
    "\t/* Ends an idle wait: memory.atomic.wait32 there, Atomics.waitAsync on CPU 0. */\n"
    "\t__builtin_wasm_memory_atomic_notify((int *)word, ~0U);",
    "\tatomic_or(bits, (atomic_t *)word);\n#ifdef __wasm__\n"
    "\t__builtin_wasm_memory_atomic_notify((int *)word, ~0U);\n#else\n"
    "\tkw_host_atomic_notify(cpu, (int *)word, ~0U, bits);\n#endif")

patch("arch/wasm/kernel/irq.c",
    "static u32 *kw_this_irq_word(void)\n{\n\tu32 *word;\n\n"
    "\t__asm__ volatile(\"global.get kw_irq_word\\n\\t\"\n"
    "\t\t\t \"local.set %0\" : \"=r\"(word));\n\treturn word;\n}",
    "static u32 *kw_this_irq_word(void)\n{\n#ifdef __wasm__\n\tu32 *word;\n\n"
    "\t__asm__ volatile(\"global.get kw_irq_word\\n\\t\"\n"
    "\t\t\t \"local.set %0\" : \"=r\"(word));\n\treturn word;\n#else\n"
    "\treturn kw_this_cpu_local()->irq_word;\n#endif\n}")

patch("arch/wasm/kernel/irq.c",
    "\t\t\t__builtin_wasm_memory_atomic_wait32((int *)kw_this_irq_word(),\n\t\t\t\t\t\t\t    0, timeout);",
    "#ifdef __wasm__\n\t\t\t__builtin_wasm_memory_atomic_wait32((int *)kw_this_irq_word(),\n\t\t\t\t\t\t\t    0, timeout);\n#else\n"
    "\t\t\tkw_host_atomic_wait32((int *)kw_this_irq_word(), 0, timeout);\n#endif")

patch("arch/wasm/kernel/wait.c",
    "static __always_inline u32 *kw_word(void)\n{\n\tu32 *word;\n\n"
    "\t__asm__ volatile(\"global.get kw_irq_word\\n\\t\"\n"
    "\t\t\t \"local.set %0\" : \"=r\"(word));\n\treturn word;\n}",
    "static __always_inline u32 *kw_word(void)\n{\n#ifdef __wasm__\n\tu32 *word;\n\n"
    "\t__asm__ volatile(\"global.get kw_irq_word\\n\\t\"\n"
    "\t\t\t \"local.set %0\" : \"=r\"(word));\n\treturn word;\n#else\n"
    "\treturn kw_this_cpu_local()->irq_word;\n#endif\n}")

patch("arch/wasm/kernel/wait.c",
    "\t__builtin_wasm_memory_atomic_wait32((int *)word, (int)cur,\n\t\t\t(u64)READ_ONCE(kw_spin_sleep_us) * NSEC_PER_USEC);",
    "#ifdef __wasm__\n\t__builtin_wasm_memory_atomic_wait32((int *)word, (int)cur,\n\t\t\t(u64)READ_ONCE(kw_spin_sleep_us) * NSEC_PER_USEC);\n#else\n"
    "\tkw_host_atomic_wait32((int *)word, (int)cur,\n\t\t\t(long long)READ_ONCE(kw_spin_sleep_us) * NSEC_PER_USEC);\n#endif")

patch("arch/wasm/kernel/park.c",
    "\t\t__builtin_wasm_memory_atomic_wait32((int *)word, (int)cur, wait);",
    "#ifdef __wasm__\n\t\t__builtin_wasm_memory_atomic_wait32((int *)word, (int)cur, wait);\n#else\n"
    "\t\tkw_host_atomic_wait32((int *)word, (int)cur, wait);\n#endif")

patch("arch/wasm/include/asm/smp.h",
    "/* ... and every other CPU's pending interrupts (irq.c). */\nvoid kw_irq_words_reset(void);",
    "/* ... and every other CPU's pending interrupts (irq.c). */\nvoid kw_irq_words_reset(void);\n"
    "#ifdef CONFIG_HOTPLUG_CPU\nint __cpu_disable(void);\nvoid __cpu_die(unsigned int cpu);\n#endif")

patch("arch/wasm/kernel/smp.c",
    "\tfor (cpu = 1; cpu < n; cpu++) {\n"
    "\t\t/* kwemu's state (KW_CPU_SIZE, 9 MiB) for each further CPU. */\n"
    "\t\tkw_cpus[cpu] = memblock_alloc_raw(KW_CPU_SIZE, SMP_CACHE_BYTES);\n"
    "\t\tif (!kw_cpus[cpu]) {\n"
    "\t\t\tpr_warn(\"smp: no memory for CPU%d's kwemu state\\n\", cpu);\n"
    "\t\t\tbreak;\n\t\t}\n"
    "\t\tset_cpu_possible(cpu, true);\n\t\tset_cpu_present(cpu, true);\n\t}",
    "\tfor (cpu = 1; cpu < n; cpu++) {\n#ifndef CONFIG_KW_UNIKERNEL\n"
    "\t\tkw_cpus[cpu] = memblock_alloc_raw(KW_CPU_SIZE, SMP_CACHE_BYTES);\n"
    "\t\tif (!kw_cpus[cpu]) {\n"
    "\t\t\tpr_warn(\"smp: no memory for CPU%d's kwemu state\\n\", cpu);\n"
    "\t\t\tbreak;\n\t\t}\n#endif\n"
    "\t\tset_cpu_possible(cpu, true);\n\t\tset_cpu_present(cpu, true);\n\t}")

patch("arch/wasm/kernel/smp.c",
    "static void kw_irq_word_set(u32 *word)\n{\n"
    "\t__asm__ volatile(\"local.get %0\\n\\t\"\n"
    "\t\t\t \"global.set kw_irq_word\" : : \"r\"(word) : \"memory\");\n}",
    "static void kw_irq_word_set(u32 *word)\n{\n#ifdef __wasm__\n"
    "\t__asm__ volatile(\"local.get %0\\n\\t\"\n"
    "\t\t\t \"global.set kw_irq_word\" : : \"r\"(word) : \"memory\");\n#else\n"
    "\tkw_this_cpu_local()->irq_word = word;\n#endif\n}")

patch("arch/wasm/kernel/smp.c",
    "\t\t} else\n\t\t\t__builtin_wasm_memory_atomic_wait32(&never, 0, -1);",
    "\t\t} else {\n#ifdef __wasm__\n\t\t\t__builtin_wasm_memory_atomic_wait32(&never, 0, -1);\n#else\n\t\t\tkw_host_atomic_wait32(&never, 0, -1);\n#endif\n\t\t}")

patch("arch/wasm/kernel/smp.c",
    "static DECLARE_COMPLETION(cpu_running);",
    "static struct completion kw_cpu_running[NR_CPUS];\n\n"
    "void kw_fork_init_completion(unsigned int cpu)\n{\n"
    "\tinit_completion(&kw_cpu_running[cpu]);\n}")

patch("arch/wasm/kernel/smp.c",
    "int __cpu_up(unsigned int cpu, struct task_struct *tidle)\n{\n\tint ret;\n\n\ttidle->thread_info.cpu = cpu;\n\tret = wasm_cpu_start(cpu, tidle);",
    "int kw_fork_started_cpu = -1;\n\n"
    "int __cpu_up(unsigned int cpu, struct task_struct *tidle)\n{\n\tint ret = 0;\n\n\ttidle->thread_info.cpu = cpu;\n"
    "\tif (READ_ONCE(kw_fork_started_cpu) == (int)cpu) {\n"
    "\t\tWRITE_ONCE(kw_fork_started_cpu, -1);\n"
    "\t} else {\n"
    "\t\tinit_completion(&kw_cpu_running[cpu]);\n"
    "\t\tret = wasm_cpu_start(cpu, tidle);\n"
    "\t}")

patch("arch/wasm/kernel/smp.c",
    "wait_for_completion_timeout(&cpu_running, secs_to_jiffies(30));",
    "wait_for_completion_timeout(&kw_cpu_running[cpu], secs_to_jiffies(30));")

patch("arch/wasm/kernel/smp.c",
    "complete(&cpu_running);",
    "complete(&kw_cpu_running[cpu]);")

smp_c = os.path.join(L, "arch/wasm/kernel/smp.c")
if "kw_secondary_start_for_fork" not in open(smp_c).read():
    with open(smp_c, "a") as f:
        f.write(r"""
#ifndef __wasm__
#include <linux/sched/hotplug.h>
#include <linux/cpuhotplug.h>
#include <linux/delay.h>

extern void kw_uk_fork_wake(struct task_struct *p);

asmlinkage void __noreturn kw_secondary_start_for_fork(unsigned int cpu,
						       struct task_struct *child)
{
	struct mm_struct *mm = &init_mm;

	current->thread_info.cpu = cpu;
	kw_irq_word_set(kw_irq_word_of(cpu));
	current_thread_info()->flags &= ~_TIF_NEVER_RUN;
	current->thread.stack_cpu = cpu;
	kw_cpu_start();

	mmgrab(mm);
	current->active_mm = mm;

	notify_cpu_starting(cpu);
	kw_timer_start_cpu();
	set_cpu_online(cpu, true);
	complete(&kw_cpu_running[cpu]);

	local_irq_enable();
	(void)child;
	cpu_startup_entry(CPUHP_AP_ONLINE_IDLE);
}

#ifdef CONFIG_HOTPLUG_CPU
int __cpu_disable(void)
{
	unsigned int cpu = smp_processor_id();

	set_cpu_online(cpu, false);
	return 0;
}

void __cpu_die(unsigned int cpu)
{
	int tries = 200000;
	while (tries-- > 0 && kw_host_ops && kw_host_ops->host_cpu_is_dead &&
	       !kw_host_ops->host_cpu_is_dead(cpu))
		udelay(10);
}

void __noreturn arch_cpu_idle_dead(void)
{
	unsigned int cpu = smp_processor_id();

	idle_task_exit();
	cpuhp_ap_report_dead();
	if (kw_host_ops && kw_host_ops->host_cpu_dead)
		kw_host_ops->host_cpu_dead(cpu);
	for (;;)
		;
}
#endif
#endif
""")

# Export kw_uk_cpu_up_target in kernel/cpu.c
cpu_c = os.path.join(L, "kernel/cpu.c")
if "kw_uk_cpu_up_target" not in open(cpu_c).read():
    with open(cpu_c, "a") as f:
        f.write(r"""
#ifdef CONFIG_KW_UNIKERNEL
#ifdef CONFIG_SMP
int kw_uk_cpu_up_target(unsigned int cpu, enum cpuhp_state target)
{
	return cpu_up(cpu, target);
}
#ifdef CONFIG_HOTPLUG_CPU
int kw_uk_cpu_down(unsigned int cpu)
{
	return cpu_down(cpu, CPUHP_OFFLINE);
}
#endif
#endif
#endif
""")

patch("arch/wasm/kernel/setup.c",
    "__visible unsigned long wasm_memory_size(void)\n{\n"
    "\treturn __builtin_wasm_memory_size(0);\n}\n\n"
    "__visible unsigned long wasm_memory_grow(unsigned long delta_pages)\n{\n"
    "\treturn __builtin_wasm_memory_grow(0, delta_pages);\n}",
    "__visible unsigned long wasm_memory_size(void)\n{\n#ifdef __wasm__\n"
    "\treturn __builtin_wasm_memory_size(0);\n#else\n"
    "\treturn (memory_end - memory_start) >> WASM_PAGE_SHIFT;\n#endif\n}\n\n"
    "__visible unsigned long wasm_memory_grow(unsigned long delta_pages)\n{\n#ifdef __wasm__\n"
    "\treturn __builtin_wasm_memory_grow(0, delta_pages);\n#else\n"
    "\treturn (unsigned long)-1;\n#endif\n}")

patch("arch/wasm/kernel/setup.c",
    "\tmemblock_add(memory_start, memory_end - memory_start);\n"
    "\tmemblock_reserve(memory_start, kernel_end - memory_start);",
    "\tmemblock_add(memory_start, memory_end - memory_start);\n#ifdef __wasm__\n"
    "\tmemblock_reserve(memory_start, kernel_end - memory_start);\n#endif")

patch("arch/wasm/kernel/random.c",
    "\tint err = wasi_random_get(wasi_ptr(rng_seed), sizeof(rng_seed));",
    "#ifdef __wasm__\n\tint err = wasi_random_get(wasi_ptr(rng_seed), sizeof(rng_seed));\n#else\n"
    "\tint err = kw_host_ops->random_get(rng_seed, sizeof(rng_seed));\n#endif")

patch("arch/wasm/mm/fault.c",
    "static inline bool kw_uk_ptr_ok(unsigned long addr, unsigned long len)\n{\n"
    "\treturn addr >= memory_start && addr <= memory_end &&\n"
    "\t       len <= memory_end - addr;\n}",
    "static inline bool kw_uk_ptr_ok(unsigned long addr, unsigned long len)\n{\n#ifdef __wasm__\n"
    "\treturn addr >= memory_start && addr <= memory_end &&\n"
    "\t       len <= memory_end - addr;\n#else\n"
    "\treturn addr >= 4096UL && addr + len >= addr;\n#endif\n}")

patch("arch/wasm/mm/tlb.c",
    "void kw_cpu_start(void)\n{\n",
    "void kw_cpu_start(void)\n{\n#ifdef CONFIG_KW_UNIKERNEL\n\tkw_loaded_mm = &init_mm;\n\treturn;\n#endif\n")

# process.c: per-CPU TLS + CONFIG_ARCH_TASKS_STAY_ON_CPU gating
patch("arch/wasm/kernel/process.c",
    "#ifdef CONFIG_KW_UNIKERNEL\nextern unsigned long kw_uk_current_tls;\n#endif",
    "#ifdef CONFIG_KW_UNIKERNEL\n#ifdef __wasm__\nextern unsigned long kw_uk_current_tls;\n"
    "#define kw_uk_set_cpu_tls(v) (kw_uk_current_tls = (v))\n#else\n#include <asm/cpu_local.h>\n"
    "#define kw_uk_set_cpu_tls(v) (kw_this_cpu_local()->uk_tls = (v))\n#endif\n#endif")

patch("arch/wasm/kernel/process.c",
    "#ifdef CONFIG_KW_UNIKERNEL\n\tkw_uk_current_tls = next->thread.uk_tls;\n\t{\n"
    "\t\tstruct task_struct *last = wasm_arch_switch(prev, next, is_new,\n"
    "\t\t\t\tREAD_ONCE(prev->__state) == TASK_DEAD);\n"
    "\t\tkw_uk_current_tls = current->thread.uk_tls;\n\t\treturn last;\n\t}",
    "#ifdef CONFIG_KW_UNIKERNEL\n\tkw_uk_set_cpu_tls(next->thread.uk_tls);\n\t{\n"
    "\t\tstruct task_struct *last = wasm_arch_switch(prev, next, is_new,\n"
    "\t\t\t\tREAD_ONCE(prev->__state) == TASK_DEAD);\n"
    "\t\tkw_uk_set_cpu_tls(current->thread.uk_tls);\n\t\treturn last;\n\t}")

patch("arch/wasm/kernel/process.c",
    "#ifdef CONFIG_SMP\n\tint cpu = smp_processor_id();",
    "#ifdef CONFIG_ARCH_TASKS_STAY_ON_CPU\n\tint cpu = smp_processor_id();")

patch("arch/wasm/kernel/process.c",
    "#else\n\tif (task_thread_info(next)->flags & _TIF_NEVER_RUN) {\n"
    "\t\ttask_thread_info(next)->flags &= ~_TIF_NEVER_RUN;\n"
    "\t\tis_new = 1;\n\t}\n#endif",
    "#else\n\tif (test_ti_thread_flag(task_thread_info(next), TIF_NEVER_RUN)) {\n"
    "\t\tclear_ti_thread_flag(task_thread_info(next), TIF_NEVER_RUN);\n"
    "\t\tis_new = 1;\n\t}\n#endif")

patch("arch/wasm/kernel/process.c",
    "asmlinkage void __ret_from_fork(struct task_struct *prev)\n{\n"
    "\tstruct pt_regs *regs = current_pt_regs();\n\n#ifdef CONFIG_SMP",
    "asmlinkage void __ret_from_fork(struct task_struct *prev)\n{\n"
    "\tstruct pt_regs *regs = current_pt_regs();\n\n#ifdef CONFIG_ARCH_TASKS_STAY_ON_CPU")

patch("arch/wasm/kernel/process.c",
    "#ifdef CONFIG_SMP\n/*\n * A kthread is about to sleep",
    "#ifdef CONFIG_ARCH_TASKS_STAY_ON_CPU\n/*\n * A kthread is about to sleep")

patch("arch/wasm/kernel/process.c",
    "\tp->thread.restart_fn = NULL;\n}\n#endif\n\n/*\n * Called from ret_from_fork",
    "\tp->thread.restart_fn = NULL;\n}\n#elif defined(CONFIG_SMP)\n"
    "void kw_exit_to_user_schedule(void) { schedule(); }\n"
    "void kw_exit_to_user_move(void) {}\n#endif\n\n/*\n * Called from ret_from_fork")

# kernel/fork.c helpers
fork_c = os.path.join(L, "kernel/fork.c")
if "kw_uk_fork_prepare" not in open(fork_c).read():
    with open(fork_c, "a") as f:
        f.write(r"""
#ifdef CONFIG_KW_UNIKERNEL
struct task_struct *kw_uk_fork_prepare(unsigned long clone_flags, int target_cpu)
{
	struct kernel_clone_args args = {
		.flags = clone_flags,
		.exit_signal = SIGCHLD,
	};
	struct task_struct *p;

	p = copy_process(NULL, 0, NUMA_NO_NODE, &args);
	if (IS_ERR(p))
		return p;
	p->flags &= ~PF_KTHREAD;
	task_thread_info(p)->flags &= ~_TIF_NEVER_RUN;
	set_ti_thread_flag(task_thread_info(p), TIF_UNIKERNEL);
	p->thread.uk_tls = current->thread.uk_tls;
	p->thread.uk_fork_cpu = target_cpu;
#ifdef CONFIG_SMP
	p->thread.stack_cpu = target_cpu;
	p->thread_info.cpu = target_cpu;
	cpumask_copy(&p->cpus_mask, cpumask_of(target_cpu));
	p->cpus_ptr = &p->cpus_mask;
	p->nr_cpus_allowed = 1;
#endif
	return p;
}

void kw_uk_fork_wake(struct task_struct *p)
{
	wake_up_new_task(p);
}

pid_t kw_uk_clone_pinned(struct kernel_clone_args *args, int target_cpu)
{
	struct task_struct *p;
	pid_t nr;

	p = copy_process(NULL, 0, NUMA_NO_NODE, args);
	if (IS_ERR(p))
		return PTR_ERR(p);
#ifdef CONFIG_SMP
	if (target_cpu >= 0) {
		p->thread_info.cpu = target_cpu;
		cpumask_copy(&p->cpus_mask, cpumask_of(target_cpu));
		p->cpus_ptr = &p->cpus_mask;
		p->nr_cpus_allowed = 1;
	}
#endif
	nr = task_pid_vnr(p);
	wake_up_new_task(p);
	return nr;
}
#endif
""")

# 9. arch/wasm/configs/kw_unikernel_smp_defconfig (SMP + ext4 + xfs + kwblk + kwvsock + inet)
write("arch/wasm/configs/kw_unikernel_smp_defconfig", r"""# CONFIG_LOCALVERSION_AUTO is not set
CONFIG_DEFAULT_HOSTNAME="rekernel"
CONFIG_SMP=y
CONFIG_NR_CPUS=64
CONFIG_HOTPLUG_CPU=y
CONFIG_KW_UNIKERNEL=y
CONFIG_SYSVIPC=y
CONFIG_POSIX_MQUEUE=y
CONFIG_PAGE_BLOCK_MAX_ORDER=6
CONFIG_CONTIG_ALLOC=y
CONFIG_NO_HZ_IDLE=y
CONFIG_HIGH_RES_TIMERS=y
CONFIG_BLK_DEV_INITRD=y
# CONFIG_RD_BZIP2 is not set
# CONFIG_RD_LZMA is not set
# CONFIG_RD_XZ is not set
# CONFIG_RD_LZO is not set
# CONFIG_RD_LZ4 is not set
# CONFIG_RD_ZSTD is not set
CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE=y
CONFIG_INIT_STACK_NONE=y
CONFIG_EXPERT=y
# CONFIG_KALLSYMS is not set
# CONFIG_IO_URING is not set
# CONFIG_BPF_SYSCALL is not set
# CONFIG_SWAP is not set
# CONFIG_COREDUMP is not set
# CONFIG_MODULES is not set
# CONFIG_BINFMT_ELF is not set
# CONFIG_BINFMT_SCRIPT is not set
# CONFIG_BINFMT_MISC is not set
CONFIG_NET=y
CONFIG_UNIX=y
CONFIG_INET=y
# CONFIG_IPV6 is not set
CONFIG_NETDEVICES=y
# CONFIG_ETHERNET is not set
# CONFIG_WLAN is not set
# CONFIG_WIRELESS is not set
CONFIG_KWNET=y
CONFIG_VSOCKETS=y
CONFIG_KWVSOCK=y
CONFIG_BLOCK=y
CONFIG_BLK_DEV=y
CONFIG_BLK_DEV_KWBLK=y
CONFIG_EXT4_FS=y
CONFIG_XFS_FS=y
CONFIG_KWSHM=y
CONFIG_TTY=y
# CONFIG_VT is not set
# CONFIG_INPUT is not set
# CONFIG_HID_SUPPORT is not set
# CONFIG_USB_SUPPORT is not set
# CONFIG_SOUND is not set
CONFIG_HVC_WASM=y
# CONFIG_LEGACY_PTYS is not set
# CONFIG_HW_RANDOM is not set
CONFIG_PROC_FS=y
CONFIG_SYSFS=y
CONFIG_TMPFS=y
CONFIG_TMPFS_POSIX_ACL=y
CONFIG_DEVTMPFS=y
CONFIG_DEVTMPFS_MOUNT=y
CONFIG_PRINTK=y
CONFIG_FRAME_WARN=3072
""")

print("patch-linux: ALL_PATCHES_OK")
