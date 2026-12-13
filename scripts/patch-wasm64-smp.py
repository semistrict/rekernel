#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 rekernel contributors
#
# Patch an unkernel Linux 7.3 tree (arch/wasm) for pure Wasm64 SFI SMP +
# Process-Split COW fork() (CONFIG_KW_UNIKERNEL=y + CONFIG_SMP=y +
# CONFIG_HOTPLUG_CPU=y). Zero ARM, zero unsandboxed native execution.
#
# Usage: python3 patch-wasm64-smp.py <linux-src-dir>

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


# 1. arch/wasm/Kconfig: HOTPLUG_CPU + NR_CPUS up to 64 + !ARCH_TASKS_STAY_ON_CPU under KW_UNIKERNEL
patch(
    "arch/wasm/Kconfig",
    "\tselect GENERIC_SMP_IDLE_THREAD if SMP\n"
    "\tselect ARCH_USE_QUEUED_RWLOCKS if SMP\n"
    "\tselect ARCH_TASKS_STAY_ON_CPU if SMP",
    "\tselect GENERIC_SMP_IDLE_THREAD if SMP\n"
    "\tselect ARCH_USE_QUEUED_RWLOCKS if SMP\n"
    "\tselect ARCH_TASKS_STAY_ON_CPU if SMP\n"
    "\tselect HOTPLUG_CPU if SMP",
)

patch(
    "arch/wasm/Kconfig",
    'config NR_CPUS\n\tint "Maximum number of CPUs (2-32)" if SMP\n\trange 2 32 if SMP\n\tdefault 16 if SMP',
    'config NR_CPUS\n\tint "Maximum number of CPUs (2-64)" if SMP\n\trange 2 64 if SMP\n\tdefault 32 if SMP\n\n'
    'config HOTPLUG_CPU\n\tbool "Support for hot-pluggable CPUs"\n\tdepends on SMP\n\tdefault y',
)

# 2. arch/wasm/include/asm/wasm.h: COW fork host imports
patch(
    "arch/wasm/include/asm/wasm.h",
    "/* Bits set by the host in wasm_host_irqs (see irq.h). */",
    "#ifdef CONFIG_KW_UNIKERNEL\n"
    "int wasm_uk_cow_init(unsigned long cow_start, unsigned long cow_size)\n"
    "\t__unkernel_import(wasm_uk_cow_init);\n"
    "void *wasm_uk_fork(int child_cpu, struct task_struct *idle,\n"
    "\t\t   struct task_struct *child, int *is_child_out)\n"
    "\t__unkernel_import(wasm_uk_fork);\n"
    "void wasm_uk_cpu_dead(int cpu)\n"
    "\t__unkernel_import(wasm_uk_cpu_dead);\n"
    "int wasm_uk_cpu_is_dead(int cpu)\n"
    "\t__unkernel_import(wasm_uk_cpu_is_dead);\n"
    "#endif\n\n"
    "/* Bits set by the host in wasm_host_irqs (see irq.h). */",
)

# 3. arch/wasm/include/asm/processor.h & thread_info.h
patch(
    "arch/wasm/include/asm/processor.h",
    "\tint __user *uk_clear_child_tid;\n#endif",
    "\tint __user *uk_clear_child_tid;\n\tint uk_fork_cpu;\n\tunsigned int stack_gen;\n#endif",
)

patch(
    "arch/wasm/include/asm/thread_info.h",
    "#define THREAD_SIZE_ORDER\t(2)",
    "#define THREAD_SIZE_ORDER\t(3)",
)

# 4. arch/wasm/include/asm/smp.h
patch(
    "arch/wasm/include/asm/smp.h",
    "/* ... and every other CPU's pending interrupts (irq.c). */\nvoid kw_irq_words_reset(void);",
    "/* ... and every other CPU's pending interrupts (irq.c). */\nvoid kw_irq_words_reset(void);\n"
    "extern unsigned int kw_cpu_gen[NR_CPUS];\n"
    "#ifdef CONFIG_HOTPLUG_CPU\nint __cpu_disable(void);\nvoid __cpu_die(unsigned int cpu);\n#endif",
)

# 4b. arch/wasm/kernel/entry.S: wasm_arch_uk_fork saves/restores __stack_pointer across host COW fork fiberSwap
patch(
    "arch/wasm/kernel/entry.S",
    "\tlocal.get 5\n\tend_function\n",
    "\tlocal.get 5\n\tend_function\n\n"
    "#ifdef CONFIG_KW_UNIKERNEL\n"
    ".functype wasm_uk_fork(i32, iLONG, iLONG, iLONG) -> (iLONG)\n"
    ".import_module wasm_uk_fork, unkernel\n"
    ".import_name wasm_uk_fork, wasm_uk_fork\n"
    ".globl wasm_arch_uk_fork\n"
    "wasm_arch_uk_fork:\n"
    "\t.functype wasm_arch_uk_fork(i32, iLONG, iLONG, iLONG) -> (iLONG)\n"
    "\t.local iLONG, iLONG /* 4: saved __stack_pointer, 5: prev */\n\n"
    "\tglobal.get __stack_pointer\n"
    "\tlocal.set 4\n\n"
    "\tlocal.get 0\n"
    "\tlocal.get 1\n"
    "\tlocal.get 2\n"
    "\tlocal.get 3\n"
    "\tcall wasm_uk_fork\n"
    "\tlocal.set 5\n\n"
    "\tlocal.get 4\n"
    "\tglobal.set __stack_pointer\n\n"
    "\tlocal.get 5\n"
    "\tend_function\n"
    "#endif\n",
)

# 5. arch/wasm/kernel/setup.c: reserve contiguous 64 KiB-aligned MAP_PRIVATE COW arena right after _end
patch(
    "arch/wasm/kernel/setup.c",
    "\tmemblock_add(memory_start, memory_end - memory_start);\n"
    "\tmemblock_reserve(memory_start, kernel_end - memory_start);",
    "\tmemblock_add(memory_start, memory_end - memory_start);\n"
    "\tmemblock_reserve(memory_start, kernel_end - memory_start);\n"
    "#ifdef CONFIG_KW_UNIKERNEL\n"
    "\t{\n"
    "\t\textern unsigned long kw_uk_cow_heap_start, kw_uk_cow_heap_end;\n"
    "\t\tunsigned long arena_base = ALIGN(kernel_end, 65536UL);\n"
    "\t\tunsigned long avail = (memory_end > arena_base) ? (memory_end - arena_base) : 0;\n"
    "\t\tunsigned long arena_sz = min_t(unsigned long, 192UL << 20, ALIGN_DOWN(avail / 2, 65536UL));\n"
    "\t\tif (arena_sz >= (16UL << 20)) {\n"
    "\t\t\tmemblock_reserve(arena_base, arena_sz);\n"
    "\t\t\tkw_uk_cow_heap_start = arena_base;\n"
    "\t\t\tkw_uk_cow_heap_end = arena_base + arena_sz;\n"
    "\t\t}\n"
    "\t}\n"
    "#endif",
)

# 6. arch/wasm/mm/tlb.c: secondary CPU kw_cpu_start early return under CONFIG_KW_UNIKERNEL
patch(
    "arch/wasm/mm/tlb.c",
    "void kw_cpu_start(void)\n{\n",
    "void kw_cpu_start(void)\n{\n#ifdef CONFIG_KW_UNIKERNEL\n\tkw_loaded_mm = &init_mm;\n\treturn;\n#endif\n",
)

# 7. arch/wasm/kernel/process.c: gate CONFIG_ARCH_TASKS_STAY_ON_CPU cleanly
patch(
    "arch/wasm/kernel/process.c",
    "#ifdef CONFIG_SMP\n\tint cpu = smp_processor_id();",
    "#ifdef CONFIG_ARCH_TASKS_STAY_ON_CPU\n\tint cpu = smp_processor_id();",
)

patch(
    "arch/wasm/kernel/process.c",
    "#else\n\tif (task_thread_info(next)->flags & _TIF_NEVER_RUN) {\n"
    "\t\ttask_thread_info(next)->flags &= ~_TIF_NEVER_RUN;\n"
    "\t\tis_new = 1;\n\t}\n#endif",
    "#else\n\tif (test_ti_thread_flag(task_thread_info(next), TIF_NEVER_RUN)) {\n"
    "\t\tclear_ti_thread_flag(task_thread_info(next), TIF_NEVER_RUN);\n"
    "\t\tis_new = 1;\n\t}\n#endif",
)

patch(
    "arch/wasm/kernel/process.c",
    "asmlinkage void __ret_from_fork(struct task_struct *prev)\n{\n"
    "\tstruct pt_regs *regs = current_pt_regs();\n\n#ifdef CONFIG_SMP",
    "asmlinkage void __ret_from_fork(struct task_struct *prev)\n{\n"
    "\tstruct pt_regs *regs = current_pt_regs();\n\n#ifdef CONFIG_ARCH_TASKS_STAY_ON_CPU",
)

patch(
    "arch/wasm/kernel/process.c",
    "#ifdef CONFIG_SMP\n/*\n * A kthread is about to sleep",
    "#ifdef CONFIG_ARCH_TASKS_STAY_ON_CPU\n/*\n * A kthread is about to sleep",
)

patch(
    "arch/wasm/kernel/process.c",
    "\tp->thread.restart_fn = NULL;\n}\n#endif\n\n/*\n * Called from ret_from_fork",
    "\tp->thread.restart_fn = NULL;\n}\n#elif defined(CONFIG_SMP)\n"
    "void kw_exit_to_user_schedule(void) { schedule(); }\n"
    "void kw_exit_to_user_move(void) {}\n#endif\n\n/*\n * Called from ret_from_fork",
)

patch(
    "arch/wasm/kernel/process.c",
    "\t} else if (unlikely(next->thread.stack_cpu != cpu)) {\n"
    "\t\t/* Moved while released: start it here, drop the old stack there. */\n"
    "\t\tWARN_ON_ONCE(!next->thread.movable && !next->thread.restart_fn);\n"
    "\t\tkw_stack_drop(next->thread.stack_cpu, next);",
    "\t} else if (unlikely(next->thread.stack_cpu != cpu ||\n"
    "\t\t\t    next->thread.stack_gen != kw_cpu_gen[cpu])) {\n"
    "\t\t/* Moved while released, or CPU recycled into a fresh host process. */\n"
    "\t\tWARN_ON_ONCE(!next->thread.movable && !next->thread.restart_fn);\n"
    "\t\tif (next->thread.stack_cpu != cpu)\n"
    "\t\t\tkw_stack_drop(next->thread.stack_cpu, next);",
)

patch(
    "arch/wasm/kernel/process.c",
    "\tif (is_new)\n\t\tnext->thread.stack_cpu = cpu;",
    "\tif (is_new) {\n\t\tnext->thread.stack_cpu = cpu;\n\t\tnext->thread.stack_gen = kw_cpu_gen[cpu];\n\t}",
)

# 8. arch/wasm/kernel/smp.c: skip 9 MiB kwemu alloc, on-demand CPUs for KW_UNIKERNEL, HOTPLUG_CPU
patch(
    "arch/wasm/kernel/smp.c",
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
    "\t\tset_cpu_possible(cpu, true);\n\t\tset_cpu_present(cpu, true);\n\t}",
)

# Under CONFIG_KW_UNIKERNEL, CPUs 1..N are brought up on-demand by fork(), not eagerly at boot!
patch(
    "arch/wasm/kernel/smp.c",
    "static void kw_smp_bringup_fn(struct work_struct *work)\n{",
    "static void kw_smp_bringup_fn(struct work_struct *work)\n{\n#ifdef CONFIG_KW_UNIKERNEL\n\treturn;\n#endif",
)

patch(
    "arch/wasm/kernel/smp.c",
    "static DECLARE_COMPLETION(cpu_running);",
    "static struct completion kw_cpu_running[NR_CPUS];\n"
    "static atomic_t kw_fork_go[NR_CPUS];\n"
    "unsigned int kw_cpu_gen[NR_CPUS];\n\n"
    "void kw_fork_init_completion(unsigned int cpu)\n{\n"
    "\tinit_completion(&kw_cpu_running[cpu]);\n"
    "\tatomic_set(&kw_fork_go[cpu], 0);\n"
    "\tkw_cpu_gen[cpu]++;\n}",
)

patch(
    "arch/wasm/kernel/smp.c",
    "int __cpu_up(unsigned int cpu, struct task_struct *tidle)\n{\n\tint ret;\n\n\ttidle->thread_info.cpu = cpu;\n\tret = wasm_cpu_start(cpu, tidle);",
    "int kw_fork_started_cpu = -1;\n\n"
    "int __cpu_up(unsigned int cpu, struct task_struct *tidle)\n{\n\tint ret = 0;\n\n\ttidle->thread_info.cpu = cpu;\n"
    "\tif (READ_ONCE(kw_fork_started_cpu) == (int)cpu) {\n"
    "\t\tWRITE_ONCE(kw_fork_started_cpu, -1);\n"
    "\t\tatomic_set_release(&kw_fork_go[cpu], 1);\n"
    "\t} else {\n"
    "\t\tinit_completion(&kw_cpu_running[cpu]);\n"
    "\t\tatomic_set_release(&kw_fork_go[cpu], 1);\n"
    "\t\tret = wasm_cpu_start(cpu, tidle);\n"
    "\t}",
)

patch(
    "arch/wasm/kernel/smp.c",
    "\tkw_irq_word_set(kw_irq_word_of(cpu));\n\t/* The idle task runs on this, the thread's first stack. */",
    "\tkw_irq_word_set(kw_irq_word_of(cpu));\n"
    "\twhile (!atomic_read_acquire(&kw_fork_go[cpu]))\n"
    "\t\tcpu_relax();\n"
    "\t/* The idle task runs on this, the thread's first stack. */",
)

patch(
    "arch/wasm/kernel/smp.c",
    "\tcurrent->thread.stack_cpu = cpu;",
    "\tcurrent->thread.stack_cpu = cpu;\n\tcurrent->thread.stack_gen = kw_cpu_gen[cpu];",
)

patch(
    "arch/wasm/kernel/smp.c",
    "wait_for_completion_timeout(&cpu_running, secs_to_jiffies(30));",
    "wait_for_completion_timeout(&kw_cpu_running[cpu], secs_to_jiffies(30));",
)

patch(
    "arch/wasm/kernel/smp.c",
    "complete(&cpu_running);",
    "complete(&kw_cpu_running[cpu]);",
)

smp_c = os.path.join(L, "arch/wasm/kernel/smp.c")
if "arch_cpu_idle_dead" not in open(smp_c).read():
    with open(smp_c, "a") as f:
        f.write(r"""
#ifdef CONFIG_HOTPLUG_CPU
#include <linux/cpuhotplug.h>
#include <linux/sched/hotplug.h>

int __cpu_disable(void)
{
	unsigned int cpu = smp_processor_id();

	set_cpu_online(cpu, false);
	return 0;
}

void __cpu_die(unsigned int cpu)
{
	int tries = 200000;
#ifdef CONFIG_KW_UNIKERNEL
	while (tries-- > 0 && !wasm_uk_cpu_is_dead(cpu))
		udelay(10);
#endif
}

void __noreturn arch_cpu_idle_dead(void)
{
	unsigned int cpu = smp_processor_id();

	idle_task_exit();
	cpuhp_ap_report_dead();
#ifdef CONFIG_KW_UNIKERNEL
	wasm_uk_cpu_dead(cpu);
#endif
	for (;;)
		;
}
#endif
""")

# 8b. arch/wasm/kernel/time.c: cleanly unbind & re-attach clockevent when a hotplugged CPU recycles
patch(
    "arch/wasm/kernel/time.c",
    "\tce->cpumask = cpumask_of(smp_processor_id());\n"
    "\tce->irq = WASM_IRQ_TIMER;\n"
    "\tclockevents_config_and_register(ce, NSEC_PER_SEC, 1000, ULONG_MAX);",
    "\tif (ce->cpumask) {\n"
    "\t\tclockevents_unbind_device(ce, smp_processor_id());\n"
    "\t\t*ce = (struct clock_event_device)WASM_CLOCKEVENT_INIT;\n"
    "\t}\n"
    "\tce->cpumask = cpumask_of(smp_processor_id());\n"
    "\tce->irq = WASM_IRQ_TIMER;\n"
    "\tclockevents_config_and_register(ce, NSEC_PER_SEC, 1000, ULONG_MAX);",
)

# 9. kernel/cpu.c & kernel/fork.c helpers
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
	{
		extern unsigned int kw_cpu_gen[NR_CPUS];
		p->thread.stack_cpu = target_cpu;
		p->thread.stack_gen = kw_cpu_gen[target_cpu];
	}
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

# 9a. kernel/kthread.c: parked per-CPU kthreads must be restartable on recycled hotplug CPUs
patch(
    "kernel/kthread.c",
    "void kthread_parkme(void)\n{\n\t__kthread_parkme(to_kthread(current));\n}",
    "void kthread_parkme(void)\n{\n\t__kthread_parkme_restartable(to_kthread(current));\n}",
)

# 9b. kernel/sched/core.c: under ARCH_TASKS_STAY_ON_CPU, per-CPU kthreads (including cpuhp/N
# and migration/N) hold migrate_disable() for their Wasm stack, so hotplug_wait wakeup,
# balance_hotplug_wait(), and sched_cpu_dying() must check rq->nr_running without rq_has_pinned_tasks().
patch(
    "kernel/sched/core.c",
    "\t\tif (!rq->nr_running && !rq_has_pinned_tasks(rq) &&\n"
    "\t\t    rcuwait_active(&rq->hotplug_wait)) {",
    "#ifdef CONFIG_ARCH_TASKS_STAY_ON_CPU\n"
    "\t\tif (!rq->nr_running && rcuwait_active(&rq->hotplug_wait)) {\n"
    "#else\n"
    "\t\tif (!rq->nr_running && !rq_has_pinned_tasks(rq) &&\n"
    "\t\t    rcuwait_active(&rq->hotplug_wait)) {\n"
    "#endif",
)

patch(
    "kernel/sched/core.c",
    "\trcuwait_wait_event(&rq->hotplug_wait,\n"
    "\t\t\t   rq->nr_running == 1 && !rq_has_pinned_tasks(rq),\n"
    "\t\t\t   TASK_UNINTERRUPTIBLE);",
    "#ifdef CONFIG_ARCH_TASKS_STAY_ON_CPU\n"
    "\trcuwait_wait_event(&rq->hotplug_wait,\n"
    "\t\t\t   rq->nr_running == 1,\n"
    "\t\t\t   TASK_UNINTERRUPTIBLE);\n"
    "#else\n"
    "\trcuwait_wait_event(&rq->hotplug_wait,\n"
    "\t\t\t   rq->nr_running == 1 && !rq_has_pinned_tasks(rq),\n"
    "\t\t\t   TASK_UNINTERRUPTIBLE);\n"
    "#endif",
)

patch(
    "kernel/sched/core.c",
    "\tif (rq->nr_running != 1 || rq_has_pinned_tasks(rq)) {\n"
    "\t\tWARN(true, \"Dying CPU not properly vacated!\");",
    "#ifdef CONFIG_ARCH_TASKS_STAY_ON_CPU\n"
    "\tif (rq->nr_running != 1) {\n"
    "#else\n"
    "\tif (rq->nr_running != 1 || rq_has_pinned_tasks(rq)) {\n"
    "#endif\n"
    "\t\tWARN(true, \"Dying CPU not properly vacated!\");",
)

# 10. arch/wasm/kernel/unikernel.c: full Wasm64 SFI SMP + COW fork() + MAP_PRIVATE/MAP_SHARED + signals
write("arch/wasm/kernel/unikernel.c", r"""// SPDX-License-Identifier: GPL-2.0-only
/*
 * Native wasm64 unikernel support (CONFIG_KW_UNIKERNEL) with Process-Split
 * Wasm64 SFI SMP + hardware MAP_PRIVATE COW fork().
 */

#include <linux/cpuhotplug.h>
#include <linux/delay.h>
#include <linux/errno.h>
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
#include <linux/rcupdate.h>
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
#include <asm/irq.h>
#include <asm/processor.h>
#include <asm/ptrace.h>
#include <asm/syscall.h>
#include <asm/unikernel.h>
#include <asm/unistd.h>
#include <asm/wasm.h>

extern void * const sys_call_table[];
extern char __uk_cow_start[] __weak;
extern struct task_struct *kw_uk_fork_prepare(unsigned long clone_flags, int target_cpu);
extern void kw_uk_fork_wake(struct task_struct *p);
extern pid_t kw_uk_clone_pinned(struct kernel_clone_args *args, int target_cpu);
extern void schedule_tail(struct task_struct *prev);
extern void *wasm_arch_uk_fork(int child_cpu, struct task_struct *idle,
			       struct task_struct *child, int *is_child_out);

#ifdef CONFIG_SMP
extern int kw_fork_started_cpu;
extern int kw_uk_cpu_up_target(unsigned int cpu, enum cpuhp_state target);
#ifdef CONFIG_HOTPLUG_CPU
extern int kw_uk_cpu_down(unsigned int cpu);
#endif
extern void kw_fork_init_completion(unsigned int cpu);
static DEFINE_MUTEX(uk_fork_bringup_lock);
#endif

/* Set by setup.c right after kernel_end (MAP_SHARED metadata read before COW init). */
unsigned long kw_uk_cow_heap_start;
unsigned long kw_uk_cow_heap_end;

int __weak kw_unikernel_entry(int argc, char **argv, char **envp)
{
	pr_info("unkernel: no application linked (weak kw_unikernel_entry)\n");
	return 0;
}

long kw_uk_trampoline(long (*fn)(void *), void *arg)
{
	return fn(arg);
}

static inline unsigned long uk_kstack_top(void)
{
	return ((unsigned long)task_stack_page(current) + THREAD_SIZE - 64) & ~15UL;
}

/* -------------------------------------------------------------------------
 * Per-process MAP_PRIVATE state (lives in .uk.user.bss -> COW on fork()!)
 * ------------------------------------------------------------------------- */
struct uk_sig_slot {
	void (*handler)(int);
	unsigned long flags;
};

struct uk_priv_node {
	unsigned long addr;
	unsigned long size;
};

#define UK_PRIV_MAX_FREES 512

static struct uk_sig_slot uk_sigactions[65] __section(".uk.user.bss");
static unsigned long uk_priv_cur __section(".uk.user.bss");
static unsigned long uk_priv_end __section(".uk.user.bss");
static struct uk_priv_node uk_priv_frees[UK_PRIV_MAX_FREES] __section(".uk.user.bss");
static unsigned int uk_priv_free_cnt __section(".uk.user.bss");
static unsigned long uk_brk_base __section(".uk.user.bss");
static unsigned long uk_brk_cur __section(".uk.user.bss");
static unsigned long uk_brk_end __section(".uk.user.bss");

static void uk_priv_init(void)
{
	if (kw_uk_cow_heap_start && kw_uk_cow_heap_end > kw_uk_cow_heap_start) {
		uk_priv_cur = kw_uk_cow_heap_start;
		uk_priv_end = kw_uk_cow_heap_end;
	}
}

static void *uk_priv_alloc(size_t size)
{
	unsigned int i;

	size = PAGE_ALIGN(size);
	if (!size)
		return NULL;

	/* First-fit from process-private free list (zero locks needed per-process,
	 * though threads in one process share this space so keep it simple). */
	for (i = 0; i < uk_priv_free_cnt; i++) {
		if (uk_priv_frees[i].size >= size) {
			unsigned long addr = uk_priv_frees[i].addr;
			if (uk_priv_frees[i].size == size) {
				uk_priv_frees[i] = uk_priv_frees[--uk_priv_free_cnt];
			} else {
				uk_priv_frees[i].addr += size;
				uk_priv_frees[i].size -= size;
			}
			memset((void *)addr, 0, size);
			return (void *)addr;
		}
	}

	if (uk_priv_cur && size <= uk_priv_end - uk_priv_cur) {
		unsigned long addr = uk_priv_cur;
		uk_priv_cur += size;
		memset((void *)addr, 0, size);
		return (void *)addr;
	}
	return NULL;
}

static bool uk_priv_owns(unsigned long addr)
{
	return kw_uk_cow_heap_start && addr >= kw_uk_cow_heap_start && addr < kw_uk_cow_heap_end;
}

static void uk_priv_free(unsigned long addr, size_t size)
{
	size = PAGE_ALIGN(size);
	if (!size || !uk_priv_owns(addr))
		return;
	if (addr + size == uk_priv_cur) {
		uk_priv_cur = addr;
		return;
	}
	if (uk_priv_free_cnt < UK_PRIV_MAX_FREES) {
		uk_priv_frees[uk_priv_free_cnt].addr = addr;
		uk_priv_frees[uk_priv_free_cnt].size = size;
		uk_priv_free_cnt++;
	}
}

/* -------------------------------------------------------------------------
 * Shared linear memory allocator for MAP_SHARED mmap (Postgres shared_buffers!)
 * ------------------------------------------------------------------------- */
struct uk_alloc {
	struct list_head list;
	void *addr;
	size_t size;
	bool exact_pages;
};

static DEFINE_MUTEX(uk_alloc_lock);
static LIST_HEAD(uk_alloc_list);

static void *uk_alloc_pages_raw(size_t size, bool *exact_out)
{
	size_t max_exact = (size_t)PAGE_SIZE << MAX_PAGE_ORDER;

	if (size <= max_exact) {
		void *p = alloc_pages_exact(size, GFP_KERNEL | __GFP_ZERO | __GFP_NOWARN);
		if (p) {
			*exact_out = true;
			return p;
		}
	}
	*exact_out = false;
	return vzalloc(size);
}

static void uk_free_pages_raw(void *addr, size_t size, bool exact)
{
	if (exact)
		free_pages_exact(addr, size);
	else
		vfree(addr);
}

static long uk_sys_mmap(unsigned long addr, unsigned long len,
			unsigned long prot, unsigned long flags,
			unsigned long fd, unsigned long off)
{
	struct uk_alloc *rec;
	bool exact = false;
	void *ptr;

	(void)prot;
	if (!len)
		return -EINVAL;
	len = PAGE_ALIGN(len);

	if ((flags & MAP_FIXED) && addr) {
		if (addr < memory_start || addr > memory_end || len > memory_end - addr)
			return -ENOMEM;
		if (flags & MAP_ANONYMOUS)
			memset((void *)addr, 0, len);
		return (long)addr;
	}

	if (!(flags & MAP_SHARED) && uk_priv_cur) {
		ptr = uk_priv_alloc(len);
		if (ptr) {
			if (!(flags & MAP_ANONYMOUS) && (long)fd >= 0) {
				struct file *f = fget(fd);
				loff_t pos = off;
				if (!f) {
					uk_priv_free((unsigned long)ptr, len);
					return -EBADF;
				}
				kernel_read(f, ptr, len, &pos);
				fput(f);
			}
			return (long)ptr;
		}
	}

	ptr = uk_alloc_pages_raw(len, &exact);
	if (!ptr)
		return -ENOMEM;

	if (!(flags & MAP_ANONYMOUS) && (long)fd >= 0) {
		struct file *f = fget(fd);
		loff_t pos = off;
		if (!f) {
			uk_free_pages_raw(ptr, len, exact);
			return -EBADF;
		}
		kernel_read(f, ptr, len, &pos);
		fput(f);
	}

	rec = kmalloc(sizeof(*rec), GFP_KERNEL);
	if (!rec) {
		uk_free_pages_raw(ptr, len, exact);
		return -ENOMEM;
	}
	rec->addr = ptr;
	rec->size = len;
	rec->exact_pages = exact;

	mutex_lock(&uk_alloc_lock);
	list_add(&rec->list, &uk_alloc_list);
	mutex_unlock(&uk_alloc_lock);

	return (long)ptr;
}

static long uk_sys_munmap(unsigned long addr, unsigned long len)
{
	struct uk_alloc *rec, *tmp;
	void *free_addr = NULL;
	size_t free_size = 0;
	bool free_exact = false;

	if (!addr)
		return 0;
	if (uk_priv_owns(addr)) {
		uk_priv_free(addr, len);
		return 0;
	}

	mutex_lock(&uk_alloc_lock);
	list_for_each_entry_safe(rec, tmp, &uk_alloc_list, list) {
		if ((unsigned long)rec->addr == addr) {
			list_del(&rec->list);
			free_addr = rec->addr;
			free_size = rec->size;
			free_exact = rec->exact_pages;
			kfree(rec);
			break;
		}
	}
	mutex_unlock(&uk_alloc_lock);

	if (free_addr)
		uk_free_pages_raw(free_addr, free_size, free_exact);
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
		size_t sz = 32UL << 20;
		void *p = uk_priv_alloc(sz);
		if (!p) {
			bool exact = false;
			sz = 2UL << 20;
			p = uk_alloc_pages_raw(sz, &exact);
		}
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
 * Shared linear-address futex (works across threads AND forked processes!)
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

	if (!uaddr || (unsigned long)uaddr < memory_start ||
	    (unsigned long)uaddr + sizeof(u32) > memory_end)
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
			if ((unsigned long)utime < memory_start ||
			    (unsigned long)utime + sizeof(*utime) > memory_end)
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
		if (uaddr2 && (unsigned long)uaddr2 >= memory_start &&
		    (unsigned long)uaddr2 + sizeof(u32) <= memory_end)
			uk_futex_wake_addr(uaddr2, nr_requeue);
		return nr_wake;
	}
	default:
		return -ENOSYS;
	}
}

/* -------------------------------------------------------------------------
 * Per-task SMP-safe TLS, CPU slot allocator, and hot-unplug reaper
 * ------------------------------------------------------------------------- */
unsigned long kw_uk_current_tls;

unsigned long kw_uk_tls_get(void)
{
	return current->thread.uk_tls;
}

void kw_uk_tls_set(unsigned long tp)
{
	current->thread.uk_tls = tp;
	kw_uk_current_tls = tp;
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
 * Unix signals (rt_sigaction + delivery on syscall return for Postgres!)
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

			handler(sig);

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
 * Threads (kw_uk_clone — pinned to caller's CPU so MAP_PRIVATE memory matches!)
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
		uk_sys_munmap((unsigned long)s, sz);
	}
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
};

static long uk_thread_call_adapter(void *p)
{
	struct uk_thread_ctx *ctx = p;
	int (*fn)(void *) = ctx->fn;
	void *arg = ctx->arg;

	kfree(ctx);
	return fn(arg);
}

static int uk_thread_entry(void *p)
{
	struct uk_thread_ctx *ctx = p;
	unsigned long stack_top = (unsigned long)ctx->stack_top;

	set_thread_flag(TIF_UNIKERNEL);
	current->thread.uk_tls = ctx->tls;
	current->thread.uk_stack = ctx->owned_stack;
	current->thread.uk_stack_size = ctx->owned_stack_size;
	if ((ctx->flags & CLONE_CHILD_SETTID) && ctx->ctid)
		WRITE_ONCE(*ctx->ctid, task_pid_vnr(current));
	if ((ctx->flags & CLONE_CHILD_CLEARTID) && ctx->ctid)
		current->thread.uk_clear_child_tid = (int __user *)ctx->ctid;

	kw_uk_call_on_stack(uk_thread_call_adapter, ctx, stack_top & ~15UL);
	kw_uk_finish_thread(NULL, 0);
}

long kw_uk_clone(int (*fn)(void *), void *stack, int flags, void *arg,
		 int *ptid, void *tls, int *ctid)
{
	struct uk_thread_ctx *ctx;
	struct kernel_clone_args kargs = {
		.flags = CLONE_VM | CLONE_FS | CLONE_FILES |
			 CLONE_SIGHAND | CLONE_THREAD,
		.exit_signal = 0,
		.fn = uk_thread_entry,
		.kthread = 1,
	};
	pid_t tid;

	if (!fn)
		return -EINVAL;

	ctx = kzalloc(sizeof(*ctx), GFP_KERNEL);
	if (!ctx)
		return -ENOMEM;

	ctx->fn = fn;
	ctx->arg = arg;
	ctx->tls = (flags & CLONE_SETTLS) ? (unsigned long)tls : current->thread.uk_tls;
	ctx->ptid = ptid;
	ctx->ctid = ctid;
	ctx->flags = flags;

	if (stack) {
		ctx->stack_top = stack;
	} else {
		size_t sz = 256UL << 10;
		void *s = (void *)uk_sys_mmap(0, sz, PROT_READ | PROT_WRITE,
					      MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
		if (IS_ERR_VALUE((unsigned long)s)) {
			kfree(ctx);
			return -ENOMEM;
		}
		ctx->owned_stack = s;
		ctx->owned_stack_size = sz;
		ctx->stack_top = (char *)s + sz;
	}

	kargs.fn_arg = ctx;
	tid = kw_uk_clone_pinned(&kargs, smp_processor_id());
	if (tid < 0) {
		if (ctx->owned_stack)
			uk_sys_munmap((unsigned long)ctx->owned_stack, ctx->owned_stack_size);
		kfree(ctx);
		return tid;
	}
	if ((flags & CLONE_PARENT_SETTID) && ptid)
		WRITE_ONCE(*ptid, tid);
	return tid;
}

/* -------------------------------------------------------------------------
 * Process-Split Wasm64 SFI COW fork() (one host OS process per guest process!)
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
	for (int retry = 0; st->child_cpu < 0 && retry < 16; retry++) {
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

	kw_fork_init_completion(st->child_cpu);
	idle_task(st->child_cpu)->thread_info.cpu = st->child_cpu;

	st->child = kw_uk_fork_prepare(st->clone_flags & ~CSIGNAL, st->child_cpu);
	if (IS_ERR(st->child)) {
		long e = PTR_ERR(st->child);
		mutex_unlock(&uk_fork_bringup_lock);
		uk_free_cpu_slot(st->child_cpu);
		return e;
	}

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

	/* Run host fork() directly on the MAP_PRIVATE COW user stack so child inherits
	 * both native C call stack and Wasm shadow stack with zero-copy hardware COW! */
	prev = wasm_arch_uk_fork(st.child_cpu, idle_task(st.child_cpu), st.child, &is_child);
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
 * Direct Linux syscall entry (arm64 ABI numbers)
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
	/* Handle process fork() on the user stack BEFORE switching to kernel stack! */
	if (nr == __NR_clone && !(a0 & CLONE_VM))
		return uk_sys_fork((unsigned long)a0);

	struct uk_syscall_args u = { nr, a0, a1, a2, a3, a4, a5 };
	return kw_uk_call_on_stack(uk_syscall_body, &u, uk_kstack_top());
}

/* -------------------------------------------------------------------------
 * Boot-time VFS/network setup, COW region activation, and PID 1 entry
 * ------------------------------------------------------------------------- */
static void uk_setup_fs(void)
{
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/dev", 0755, 0, 0, 0);
	kw_uk_syscall(__NR_mount, (long)"devtmpfs", (long)"/dev", (long)"devtmpfs", 0, 0, 0);
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/proc", 0755, 0, 0, 0);
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/sys", 0755, 0, 0, 0);
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/tmp", 01777, 0, 0, 0);
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/etc", 0755, 0, 0, 0);
	kw_uk_syscall(__NR_mkdirat, AT_FDCWD, (long)"/dev/shm", 01777, 0, 0, 0);

	kw_uk_syscall(__NR_mount, (long)"proc", (long)"/proc", (long)"proc", 0, 0, 0);
	kw_uk_syscall(__NR_mount, (long)"sysfs", (long)"/sys", (long)"sysfs", 0, 0, 0);
	kw_uk_syscall(__NR_mount, (long)"tmpfs", (long)"/tmp", (long)"tmpfs", 0, 0, 0);
	kw_uk_syscall(__NR_mount, (long)"tmpfs", (long)"/dev/shm", (long)"tmpfs", 0, 0, 0);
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

#define UK_MAX_ARGS 128
#define UK_MAX_ENV  64

struct uk_main_ctx {
	int argc;
	char **argv;
	char **envp;
};

static long uk_run_main(void *p)
{
	struct uk_main_ctx *c = p;
	return kw_unikernel_entry(c->argc, c->argv, c->envp);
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
	{
		extern void rcu_expedite_gp(void);
		rcu_expedite_gp();
	}
	uk_reap_wq = alloc_workqueue("uk_reap", WQ_PERCPU, 1);
	set_cpus_allowed_ptr(current, cpumask_of(0));

	/* Activate hardware MAP_PRIVATE COW over [__uk_cow_start, kw_uk_cow_heap_end)
	 * BEFORE userland runs or forks! Everything outside stays MAP_SHARED. */
	if (kw_uk_cow_heap_end > kw_uk_cow_heap_start) {
		unsigned long cow_start = __uk_cow_start ? (unsigned long)__uk_cow_start : kw_uk_cow_heap_start;
		unsigned long cow_size = kw_uk_cow_heap_end - cow_start;
		int cow_rc = wasm_uk_cow_init(cow_start, cow_size);
		if (cow_rc != 0)
			pr_warn("unkernel: wasm_uk_cow_init(0x%lx, 0x%lx) failed: %d\n", cow_start, cow_size, cow_rc);
	}
#endif
	uk_priv_init();

	set_thread_flag(TIF_UNIKERNEL);
	current->flags &= ~PF_KTHREAD;

	uk_setup_fs();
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

	stack = uk_priv_alloc(stack_kb << 10);
	if (!stack)
		stack = vzalloc(stack_kb << 10);
	if (!stack)
		panic("unkernel: failed to allocate %zu KiB user stack", stack_kb);

	ctx.argc = argc;
	ctx.argv = argv_buf;
	ctx.envp = envp_buf;

	rc = kw_uk_call_on_stack(uk_run_main, &ctx,
				 ((unsigned long)stack + (stack_kb << 10)) & ~15UL);
	if (uk_priv_owns((unsigned long)stack))
		uk_priv_free((unsigned long)stack, stack_kb << 10);
	else
		vfree(stack);

	ksys_sync();
	wasm_halt((int)(rc & 0xff));
	return 0;
}
""")

# 11. arch/wasm/configs/kw_unikernel_smp_defconfig
write("arch/wasm/configs/kw_unikernel_smp_defconfig", r"""# rekernel: pure wasm64 SFI SMP + Process-Split COW fork() unikernel (zero ARM)
# CONFIG_LOCALVERSION_AUTO is not set
CONFIG_DEFAULT_HOSTNAME="rekernel"
CONFIG_SMP=y
CONFIG_NR_CPUS=32
CONFIG_HOTPLUG_CPU=y
CONFIG_KW_UNIKERNEL=y
CONFIG_SYSVIPC=y
CONFIG_POSIX_MQUEUE=y
CONFIG_PAGE_BLOCK_MAX_ORDER=10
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

print("patch-wasm64-smp: ALL_PATCHES_OK")
