/* SPDX-License-Identifier: MIT */
/* Contiguous 16 KiB-aligned PIE layout for native-smp (arm64 & x86_64):
 *   [0, __kdata_start)             -> __UKTEXT  (RX, MAP_PRIVATE)
 *   [__kdata_start, __udata_start) -> __UKKDATA (RW, MAP_SHARED across forks)
 *   [__udata_start, __udata_end)   -> __UKUDATA (RW, MAP_PRIVATE COW per proc)
 */
SECTIONS
{
  . = 0x0;
  __text_start = .;
  _stext = .;
  .text : {
    *(.text .text.*)
    _sinittext = .;
    *(.head.text)
    *(.init.text .init.text.*)
    _einittext = .;
    __sched_text_start = .; *(.sched.text) __sched_text_end = .;
    __lock_text_start = .; *(.spinlock.text) __lock_text_end = .;
    __kprobes_text_start = .; *(.kprobes.text) __kprobes_text_end = .;
    __entry_text_start = .; *(.entry.text) __entry_text_end = .;
    __irqentry_text_start = .; *(.irqentry.text) __irqentry_text_end = .;
    __softirqentry_text_start = .; *(.softirqentry.text) __softirqentry_text_end = .;
    __cpuidle_text_start = .; *(.cpuidle.text) __cpuidle_text_end = .;
    __noinstr_text_start = .; *(.noinstr.text) __noinstr_text_end = .;
    _etext = .;
  }
  .rodata : ALIGN(64) {
    __start_rodata = .;
    *(.rodata .rodata.*)
    . = ALIGN(32);
    __dtb_start = .; KEEP(*(.dtb.init.rodata)) __dtb_end = .;
    __end_rodata = .;
  }

  . = ALIGN(0x4000);
  __kdata_start = .;
  _sdata = .;

  .got : { *(.got .got.plt) }
  .data.rel.ro : ALIGN(64) {
    *(.data.rel.ro .data.rel.ro.*)
    *(.init.rodata .init.rodata.*)
    . = ALIGN(32);
    __sched_class_highest = .;
    *(__stop_sched_class)
    *(__dl_sched_class)
    *(__rt_sched_class)
    *(__fair_sched_class)
    *(__ext_sched_class)
    *(__idle_sched_class)
    __sched_class_lowest = .;
    . = ALIGN(8);
    __start_ro_after_init = .; *(.data..ro_after_init)
    . = ALIGN(8);
    __start___jump_table = .; KEEP(*(__jump_table)) __stop___jump_table = .;
    __end_ro_after_init = .;
    . = ALIGN(8);
    __start___tracepoints_ptrs = .; KEEP(*(__tracepoints_ptrs)) __stop___tracepoints_ptrs = .;
    *(__tracepoints_strings)
    __start_pci_fixups_early = .; __end_pci_fixups_early = .;
    __start_pci_fixups_header = .; __end_pci_fixups_header = .;
    __start_pci_fixups_final = .; __end_pci_fixups_final = .;
    __start_pci_fixups_enable = .; __end_pci_fixups_enable = .;
    __start_pci_fixups_resume = .; __end_pci_fixups_resume = .;
    __start_pci_fixups_suspend = .; __end_pci_fixups_suspend = .;
    __start_pci_fixups_resume_early = .; __end_pci_fixups_resume_early = .;
    __start_pci_fixups_suspend_late = .; __end_pci_fixups_suspend_late = .;
    __start_builtin_fw = .; KEEP(*(.builtin_fw)) __end_builtin_fw = .;
    __start___ksymtab = .; KEEP(*(SORT(___ksymtab+*))) __stop___ksymtab = .;
    __start___kcrctab = .; KEEP(*(SORT(___kcrctab+*))) __stop___kcrctab = .;
    __start___kflagstab = .; KEEP(*(SORT(___kflagstab+*))) __stop___kflagstab = .;
    __start___param = .; KEEP(*(__param)) __stop___param = .;
    __start___modver = .; KEEP(*(__modver)) __stop___modver = .;
    __start_notes = .; __stop_notes = .;
    __init_array_start = .; KEEP(*(.init_array .init_array.*)) __init_array_end = .;
    __fini_array_start = .; KEEP(*(.fini_array .fini_array.*)) __fini_array_end = .;
  }

  .kw_init_data : ALIGN(64) {
    __init_begin = .;
    *(.init.data .init.data.*)
    . = ALIGN(8);
    __kunit_init_suites_start = .; KEEP(*(.kunit_init_test_suites)) __kunit_init_suites_end = .;
    . = ALIGN(16);
    __setup_start = .; KEEP(*(.init.setup)) __setup_end = .;
    __initcall_start = .;
    KEEP(*(.initcallearly.init))
    __initcall0_start = .; KEEP(*(.initcall0.init)) KEEP(*(.initcall0s.init))
    __initcall1_start = .; KEEP(*(.initcall1.init)) KEEP(*(.initcall1s.init))
    __initcall2_start = .; KEEP(*(.initcall2.init)) KEEP(*(.initcall2s.init))
    __initcall3_start = .; KEEP(*(.initcall3.init)) KEEP(*(.initcall3s.init))
    __initcall4_start = .; KEEP(*(.initcall4.init)) KEEP(*(.initcall4s.init))
    __initcall5_start = .; KEEP(*(.initcall5.init)) KEEP(*(.initcall5s.init))
    __initcallrootfs_start = .; KEEP(*(.initcallrootfs.init)) KEEP(*(.initcallrootfss.init))
    __initcall6_start = .; KEEP(*(.initcall6.init)) KEEP(*(.initcall6s.init))
    __initcall7_start = .; KEEP(*(.initcall7.init)) KEEP(*(.initcall7s.init))
    __initcall_end = .;
    __con_initcall_start = .; KEEP(*(.con_initcall.init)) __con_initcall_end = .;
    . = ALIGN(4);
    __initramfs_start = .; KEEP(*(.init.ramfs)) . = ALIGN(8); KEEP(*(.init.ramfs.info))
    __init_end = .;
  }

  .kw_percpu : ALIGN(4096) {
    __per_cpu_start = .;
    . = ALIGN(4096); *(.data..percpu..page_aligned)
    . = ALIGN(64); __per_cpu_hot_start = .; *(.data..percpu..hot.*) __per_cpu_hot_end = .;
    . = ALIGN(64); *(.data..percpu..read_mostly)
    . = ALIGN(64); *(.data..percpu) *(.data..percpu..shared_aligned)
    __per_cpu_end = .;
  }

  .data : ALIGN(64) {
    . = ALIGN(32768);
    __start_init_stack = .;
    init_thread_union = .;
    init_stack = .;
    KEEP(*(.data..init_thread_info))
    . = init_stack + 32768;
    __end_init_stack = .;
    . = ALIGN(4096);
    __nosave_begin = .; *(.data..nosave) __nosave_end = .;
    *(.data..page_aligned)
    . = ALIGN(64); *(.data..hot.*) *(.data..cacheline_aligned) *(.data..read_mostly)
    *(.ref.data) *(.data..shared_aligned) *(.data..unlikely)
    __start_once = .; *(.data..once) __end_once = .; *(.data..do_once)
    . = ALIGN(32); *(__tracepoints)
    . = ALIGN(8);
    __start___dyndbg_classes = .; KEEP(*(__dyndbg_classes)) __stop___dyndbg_classes = .;
    __start___dyndbg = .; KEEP(*(__dyndbg)) __stop___dyndbg = .;
    __kunit_suites_start = .; KEEP(*(.kunit_test_suites)) __kunit_suites_end = .;
    . = ALIGN(128); *(.data..kw_irq0)
    *(.data .data.*)
    _edata = .;
    . = ALIGN(16);
    __start___ex_table = .; KEEP(*(__ex_table)) __stop___ex_table = .;
  }

  .bss : ALIGN(64) {
    __bss_start = .;
    *(.bss..page_aligned)
    *(.bss .bss.*)
    *(COMMON)
    __bss_stop = .;
    _end = .;
  }

  . = ALIGN(0x4000);
  __udata_start = .;
  .udata : {
    *(.udata .udata.*)
    *(.ubss .ubss.*)
  }
  . = ALIGN(0x4000);
  __udata_end = .;

  /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) *(.discard*) *(.modinfo) *(.export_symbol) }
}
jiffies = jiffies_64;
