/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Copyright (C) 2026 rekernel contributors */
/* Shared wire ABI structs for opt-in dynamic Wasm exec broker & builder.
 * Must match runtime/host_wire.zig byte-for-byte. */

#ifndef REKERNEL_DYN_EXEC_WIRE_H
#define REKERNEL_DYN_EXEC_WIRE_H

#include <stdint.h>

#define RK_DYN_SHM_MAGIC       0x524B4459U /* 'RKDY' */
#define RK_DYN_SHM_VERSION     1U

#define RK_DYN_STATE_IDLE          0U
#define RK_DYN_STATE_SYSCALL_REQ   1U
#define RK_DYN_STATE_SYSCALL_DONE  2U
#define RK_DYN_STATE_CHILD_EXITED  3U
#define RK_DYN_STATE_CHILD_TRAPPED 4U

#define RK_DYN_ABI_WASM64_UK       1U
#define RK_DYN_ABI_WASM32_WASIP1   2U

#define RK_DYN_FLAG_CACHE_HIT      (1U << 0)

#define RK_EXEC_CAP_WASM           (1U << 0)
#define RK_EXEC_CAP_ARM64          (1U << 1)
#define RK_EXEC_F_ALLOW_ARM64      (1U << 0)
#define RK_BUILDER_F_ALLOW_ARM64   (1U << 0)

#define RK_DYN_SHM_SIZE            (2U * 1024U * 1024U)
#define RK_DYN_MAX_WASM_BYTES      (32U * 1024U * 1024U)

struct rk_dyn_shm_hdr {
    uint32_t magic;
    uint32_t version;
    uint32_t state;
    int32_t  exit_code;
    int32_t  trap_code;
    uint32_t abi_kind;
    uint32_t flags;
    uint32_t bounce_off;
    uint32_t bounce_cap;
    uint32_t bounce_len;
    uint32_t argc;
    uint32_t envc;
    uint32_t argv_off;
    uint32_t argv_len;
    uint32_t envp_off;
    uint32_t envp_len;
    int64_t  sys_nr;
    int64_t  sys_a0;
    int64_t  sys_a1;
    int64_t  sys_a2;
    int64_t  sys_a3;
    int64_t  sys_a4;
    int64_t  sys_a5;
    int64_t  sys_ret;
};

#define RK_BUILDER_IN_MAGIC    "RKBLD001"
#define RK_BUILDER_OUT_MAGIC   "RKOUT001"
#define RK_BUILDER_IN_DATA_OFF 4096U
#define RK_BUILDER_OUT_KIND_C  1U
#define RK_BUILDER_OUT_KIND_OBJ 2U

struct rk_builder_in_hdr {
    char     magic[8];
    uint32_t wasm_len;
    uint32_t out_off;
    uint32_t out_cap;
    uint32_t flags;
};

struct rk_builder_out_hdr {
    char     magic[8];
    int32_t  status;
    uint32_t kind;
    uint32_t abi_kind;
    uint32_t hdr_len;
    uint32_t code_len;
    uint32_t err_len;
};

#endif /* REKERNEL_DYN_EXEC_WIRE_H */
