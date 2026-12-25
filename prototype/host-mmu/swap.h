// Native stacks for guest tasks: save the callee-saved registers and the stack, take another's.
#pragma once
#include <stdint.h>
#include <string.h>

struct ctx {
#if defined(__aarch64__)
  uint64_t x19_x30[12], sp, d8_d15[8];
#else
  uint64_t rbx, rbp, r12, r13, r14, r15, rsp, rip;
#endif
};

void rk_swap(struct ctx *from, struct ctx *to);
#ifdef __APPLE__
#define SYM "_rk_swap"
#else
#define SYM "rk_swap"
#endif
#if defined(__aarch64__)
__asm__(".text\n.p2align 2\n.globl " SYM "\n" SYM ":\n"
        "stp x19,x20,[x0]\nstp x21,x22,[x0,#16]\nstp x23,x24,[x0,#32]\nstp x25,x26,[x0,#48]\n"
        "stp x27,x28,[x0,#64]\nstp x29,x30,[x0,#80]\nmov x9,sp\nstr x9,[x0,#96]\n"
        "stp d8,d9,[x0,#104]\nstp d10,d11,[x0,#120]\nstp d12,d13,[x0,#136]\nstp d14,d15,[x0,#152]\n"
        "ldp x19,x20,[x1]\nldp x21,x22,[x1,#16]\nldp x23,x24,[x1,#32]\nldp x25,x26,[x1,#48]\n"
        "ldp x27,x28,[x1,#64]\nldp x29,x30,[x1,#80]\nldr x9,[x1,#96]\nmov sp,x9\n"
        "ldp d8,d9,[x1,#104]\nldp d10,d11,[x1,#120]\nldp d12,d13,[x1,#136]\nldp d14,d15,[x1,#152]\nret\n");
#else
__asm__(".text\n.p2align 4\n.globl " SYM "\n" SYM ":\n"
        "movq %rbx,(%rdi)\nmovq %rbp,8(%rdi)\nmovq %r12,16(%rdi)\nmovq %r13,24(%rdi)\nmovq %r14,32(%rdi)\n"
        "movq %r15,40(%rdi)\nleaq 8(%rsp),%rax\nmovq %rax,48(%rdi)\nmovq (%rsp),%rax\nmovq %rax,56(%rdi)\n"
        "movq (%rsi),%rbx\nmovq 8(%rsi),%rbp\nmovq 16(%rsi),%r12\nmovq 24(%rsi),%r13\nmovq 32(%rsi),%r14\n"
        "movq 40(%rsi),%r15\nmovq 48(%rsi),%rsp\njmpq *56(%rsi)\n");
#endif

// A context that starts in `entry`, which must not return, on the stack that ends at `top`.
static inline void ctx_init(struct ctx *c, void *top, void (*entry)(void)) {
  uintptr_t sp = (uintptr_t)top & ~(uintptr_t)15;
  memset(c, 0, sizeof *c);
#if defined(__aarch64__)
  c->sp = sp;
  c->x19_x30[11] = (uintptr_t)entry;
#else
  sp -= 8;
  *(uint64_t *)sp = 0;
  c->rsp = sp;
  c->rip = (uintptr_t)entry;
#endif
}
