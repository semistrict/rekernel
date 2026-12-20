// SPDX-License-Identifier: GPL-2.0-or-later
// Standalone wasm64-unknown-linux-musl CRT + posix_spawn helpers for kwwasm64
// Web Workers. Avoids referencing `main` directly so 0-arg, 2-arg, and 3-arg
// `main` all link cleanly with zero Wasm function signature mismatch.

#define _GNU_SOURCE
#include <errno.h>
#include <spawn.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern void __init_libc(char **envp, char *pn);
extern void __wasm_call_ctors(void) __attribute__((weak));
extern long kw_uk_syscall(long nr, long a0, long a1, long a2, long a3, long a4, long a5);
extern char **environ;

__attribute__((export_name("_rk_init")))
void _rk_init(char **envp, char *pn) {
    static char fallback[] = "wasm64";
    __init_libc(envp, pn ? pn : fallback);
    if (__wasm_call_ctors) __wasm_call_ctors();
}

__attribute__((export_name("_rk_exit")))
void _rk_exit(int rc) {
    exit(rc);
}

/* W64_SYS_SPAWN = 9001: pack (flags, exe, argc, argv[], envc, envp[]) -> child pid or -errno */
static int rk_posix_spawn_impl(pid_t *pid_out, const char *path, int search_path,
                               char *const argv[], char *const envp[]) {
    if (!path) return EINVAL;
    char *const *ev = envp ? envp : environ;
    uint32_t argc = 0, envc = 0;
    if (argv) while (argv[argc]) argc++;
    if (ev) while (ev[envc]) envc++;
    uint32_t plen = (uint32_t)strlen(path);
    size_t sz = 4 + 4 + plen + 4 + 4;
    for (uint32_t i = 0; i < argc; i++) sz += 4 + strlen(argv[i]);
    for (uint32_t i = 0; i < envc; i++) sz += 4 + strlen(ev[i]);
    uint8_t *buf = (uint8_t *)malloc(sz);
    if (!buf) return ENOMEM;
    size_t off = 0;
    uint32_t fl = search_path ? 1U : 0U;
    memcpy(buf + off, &fl, 4); off += 4;
    memcpy(buf + off, &plen, 4); off += 4;
    memcpy(buf + off, path, plen); off += plen;
    memcpy(buf + off, &argc, 4); off += 4;
    for (uint32_t i = 0; i < argc; i++) {
        uint32_t l = (uint32_t)strlen(argv[i]);
        memcpy(buf + off, &l, 4); off += 4;
        memcpy(buf + off, argv[i], l); off += l;
    }
    memcpy(buf + off, &envc, 4); off += 4;
    for (uint32_t i = 0; i < envc; i++) {
        uint32_t l = (uint32_t)strlen(ev[i]);
        memcpy(buf + off, &l, 4); off += 4;
        memcpy(buf + off, ev[i], l); off += l;
    }
    long rc = kw_uk_syscall(9001, (long)(uintptr_t)buf, (long)off, 0, 0, 0, 0);
    free(buf);
    if (rc < 0) return (int)(-rc);
    if (pid_out) *pid_out = (pid_t)rc;
    return 0;
}

int posix_spawn(pid_t *pid, const char *path,
                const posix_spawn_file_actions_t *fa,
                const posix_spawnattr_t *attr,
                char *const argv[], char *const envp[]) {
    (void)fa; (void)attr;
    return rk_posix_spawn_impl(pid, path, 0, argv, envp);
}

int posix_spawnp(pid_t *pid, const char *file,
                 const posix_spawn_file_actions_t *fa,
                 const posix_spawnattr_t *attr,
                 char *const argv[], char *const envp[]) {
    (void)fa; (void)attr;
    return rk_posix_spawn_impl(pid, file, 1, argv, envp);
}
