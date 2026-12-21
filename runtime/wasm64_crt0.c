// SPDX-License-Identifier: GPL-2.0-or-later
// Standalone wasm64-unknown-linux-musl CRT + full posix_spawn (with file
// actions: dup2, open, close, chdir) helpers for kwwasm64 Web Workers.
// Avoids referencing `main` directly so 0-arg, 2-arg, and 3-arg `main` all
// link cleanly with zero Wasm function signature mismatch.

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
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

/* Self-contained posix_spawn_file_actions implementation backed by W64_SYS_SPAWN (nr=9001). */
enum rk_fdop_kind {
    RK_FDOP_CLOSE = 1,
    RK_FDOP_DUP2 = 2,
    RK_FDOP_OPEN = 3,
    RK_FDOP_CHDIR = 4,
    RK_FDOP_FCHDIR = 5,
};

struct rk_fdop {
    struct rk_fdop *next;
    int kind;
    int fd;
    int srcfd;
    int oflag;
    mode_t mode;
    char path[];
};

static int rk_fa_append(posix_spawn_file_actions_t *fa, struct rk_fdop *op) {
    if (!fa || !op) return EINVAL;
    op->next = NULL;
    if (!fa->__actions) {
        fa->__actions = op;
    } else {
        struct rk_fdop *cur = (struct rk_fdop *)fa->__actions;
        while (cur->next) cur = cur->next;
        cur->next = op;
    }
    return 0;
}

int posix_spawn_file_actions_init(posix_spawn_file_actions_t *fa) {
    if (!fa) return EINVAL;
    memset(fa, 0, sizeof(*fa));
    return 0;
}

int posix_spawn_file_actions_destroy(posix_spawn_file_actions_t *fa) {
    if (!fa) return EINVAL;
    struct rk_fdop *cur = (struct rk_fdop *)fa->__actions;
    while (cur) {
        struct rk_fdop *next = cur->next;
        free(cur);
        cur = next;
    }
    fa->__actions = NULL;
    return 0;
}

int posix_spawn_file_actions_addclose(posix_spawn_file_actions_t *fa, int fd) {
    if (fd < 0) return EBADF;
    struct rk_fdop *op = (struct rk_fdop *)calloc(1, sizeof(*op));
    if (!op) return ENOMEM;
    op->kind = RK_FDOP_CLOSE;
    op->fd = fd;
    return rk_fa_append(fa, op);
}

int posix_spawn_file_actions_adddup2(posix_spawn_file_actions_t *fa, int srcfd, int fd) {
    if (srcfd < 0 || fd < 0) return EBADF;
    struct rk_fdop *op = (struct rk_fdop *)calloc(1, sizeof(*op));
    if (!op) return ENOMEM;
    op->kind = RK_FDOP_DUP2;
    op->srcfd = srcfd;
    op->fd = fd;
    return rk_fa_append(fa, op);
}

int posix_spawn_file_actions_addopen(posix_spawn_file_actions_t *__restrict fa, int fd,
                                     const char *__restrict path, int oflag, mode_t mode) {
    if (fd < 0) return EBADF;
    if (!path) return EINVAL;
    size_t plen = strlen(path);
    struct rk_fdop *op = (struct rk_fdop *)calloc(1, sizeof(*op) + plen + 1);
    if (!op) return ENOMEM;
    op->kind = RK_FDOP_OPEN;
    op->fd = fd;
    op->oflag = oflag;
    op->mode = mode;
    memcpy(op->path, path, plen + 1);
    return rk_fa_append(fa, op);
}

int posix_spawn_file_actions_addchdir_np(posix_spawn_file_actions_t *__restrict fa,
                                         const char *__restrict path) {
    if (!path) return EINVAL;
    size_t plen = strlen(path);
    struct rk_fdop *op = (struct rk_fdop *)calloc(1, sizeof(*op) + plen + 1);
    if (!op) return ENOMEM;
    op->kind = RK_FDOP_CHDIR;
    memcpy(op->path, path, plen + 1);
    return rk_fa_append(fa, op);
}

int posix_spawn_file_actions_addfchdir_np(posix_spawn_file_actions_t *fa, int fd) {
    if (fd < 0) return EBADF;
    struct rk_fdop *op = (struct rk_fdop *)calloc(1, sizeof(*op));
    if (!op) return ENOMEM;
    op->kind = RK_FDOP_FCHDIR;
    op->fd = fd;
    return rk_fa_append(fa, op);
}

/* W64_SYS_SPAWN = 9001: pack (flags, exe, argc, argv[], envc, envp[], [smode[3], cwd]) -> child pid or -errno */
#define RK_MAX_TRACKED_FD 64

static int rk_push_opened_fd(int **list, size_t *count, size_t *cap, int fd) {
    if (*count == *cap) {
        size_t new_cap = (*cap == 0) ? 16 : (*cap * 2);
        int *nl = (int *)realloc(*list, new_cap * sizeof(int));
        if (!nl) return ENOMEM;
        *list = nl;
        *cap = new_cap;
    }
    (*list)[(*count)++] = fd;
    return 0;
}

static int rk_posix_spawn_impl(pid_t *pid_out, const char *path, int search_path,
                               const posix_spawn_file_actions_t *fa,
                               char *const argv[], char *const envp[]) {
    if (!path) return EINVAL;

    int32_t smode[3] = { -1, -1, -1 }; /* -1 = inherit, -3 = /dev/null, >=0 = dup2(fd, i) */
    int vfd[RK_MAX_TRACKED_FD];        /* -1 = inherit, -2 = closed, >=0 = mapped parent fd */
    uint8_t dirty_high[RK_MAX_TRACKED_FD];
    for (int i = 0; i < RK_MAX_TRACKED_FD; i++) {
        vfd[i] = -1;
        dirty_high[i] = 0;
    }
    int *opened_fds = NULL;
    size_t n_opened = 0, cap_opened = 0;
    char cwd[PATH_MAX];
    cwd[0] = '\0';
    int has_ext = 0;
    int err = 0;

    if (fa && fa->__actions) {
        has_ext = 1;
        for (struct rk_fdop *op = (struct rk_fdop *)fa->__actions; op; op = op->next) {
            if (op->kind == RK_FDOP_DUP2) {
                if (op->srcfd < 0 || op->fd < 0) {
                    err = EBADF;
                    goto cleanup_fds;
                }
                if (op->srcfd < RK_MAX_TRACKED_FD && vfd[op->srcfd] == -2) {
                    err = EBADF;
                    goto cleanup_fds;
                }
                int real_src = (op->srcfd < RK_MAX_TRACKED_FD && vfd[op->srcfd] >= 0)
                    ? vfd[op->srcfd]
                    : op->srcfd;
                if (op->fd < RK_MAX_TRACKED_FD) {
                    vfd[op->fd] = real_src;
                    if (op->fd >= 3) dirty_high[op->fd] = (real_src != op->fd) ? 1 : 0;
                } else if (real_src != op->fd) {
                    err = ENOTSUP;
                    goto cleanup_fds;
                }
            } else if (op->kind == RK_FDOP_CLOSE) {
                if (op->fd < 0) {
                    err = EBADF;
                    goto cleanup_fds;
                }
                if (op->fd < RK_MAX_TRACKED_FD) {
                    vfd[op->fd] = -2;
                    if (op->fd >= 3) dirty_high[op->fd] = 0;
                }
            } else if (op->kind == RK_FDOP_OPEN) {
                if (op->fd < 0) {
                    err = EBADF;
                    goto cleanup_fds;
                }
                int ofd = -1;
                if (op->path[0] != '/' && cwd[0] != '\0') {
                    int dfd = open(cwd, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
                    if (dfd < 0) {
                        err = errno ? errno : ENOENT;
                        goto cleanup_fds;
                    }
                    ofd = openat(dfd, op->path, op->oflag | O_CLOEXEC, op->mode);
                    int saved_errno = errno;
                    close(dfd);
                    errno = saved_errno;
                } else {
                    ofd = open(op->path, op->oflag | O_CLOEXEC, op->mode);
                }
                if (ofd < 0) {
                    err = errno ? errno : EIO;
                    goto cleanup_fds;
                }
                err = rk_push_opened_fd(&opened_fds, &n_opened, &cap_opened, ofd);
                if (err != 0) {
                    close(ofd);
                    goto cleanup_fds;
                }
                if (op->fd < RK_MAX_TRACKED_FD) {
                    vfd[op->fd] = ofd;
                    if (op->fd >= 3) dirty_high[op->fd] = 1;
                } else {
                    err = ENOTSUP;
                    goto cleanup_fds;
                }
            } else if (op->kind == RK_FDOP_CHDIR) {
                if (op->path[0] == '/' || cwd[0] == '\0') {
                    size_t cl = strlen(op->path);
                    if (cl >= sizeof(cwd)) {
                        err = ENAMETOOLONG;
                        goto cleanup_fds;
                    }
                    memcpy(cwd, op->path, cl + 1);
                } else {
                    size_t base_len = strlen(cwd);
                    size_t add_len = strlen(op->path);
                    if (base_len + 1 + add_len >= sizeof(cwd)) {
                        err = ENAMETOOLONG;
                        goto cleanup_fds;
                    }
                    if (cwd[base_len - 1] != '/') cwd[base_len++] = '/';
                    memcpy(cwd + base_len, op->path, add_len + 1);
                }
            } else if (op->kind == RK_FDOP_FCHDIR) {
                if (op->fd < 0 || (op->fd < RK_MAX_TRACKED_FD && vfd[op->fd] == -2)) {
                    err = EBADF;
                    goto cleanup_fds;
                }
                int real_fd = (op->fd < RK_MAX_TRACKED_FD && vfd[op->fd] >= 0) ? vfd[op->fd] : op->fd;
                char proc_fd[64];
                snprintf(proc_fd, sizeof(proc_fd), "/proc/self/fd/%d", real_fd);
                ssize_t n = readlink(proc_fd, cwd, sizeof(cwd) - 1);
                if (n <= 0) {
                    err = errno ? errno : EBADF;
                    goto cleanup_fds;
                }
                cwd[n] = '\0';
            }
        }
        /* Reject unclosed file actions targeting fd >= 3 that W64_SYS_SPAWN cannot remap. */
        for (int i = 3; i < RK_MAX_TRACKED_FD; i++) {
            if (dirty_high[i]) {
                err = ENOTSUP;
                goto cleanup_fds;
            }
        }
        for (int i = 0; i < 3; i++) {
            smode[i] = (vfd[i] == -2) ? -3 : vfd[i];
        }
    }

    char *const *ev = envp ? envp : environ;
    uint32_t argc = 0, envc = 0;
    if (argv) while (argv[argc]) argc++;
    if (ev) while (ev[envc]) envc++;
    uint32_t plen = (uint32_t)strlen(path);
    uint32_t cwd_len = has_ext ? (uint32_t)strlen(cwd) : 0;
    size_t sz = 4 + 4 + plen + 4 + 4 + (has_ext ? (12 + 4 + cwd_len) : 0);
    for (uint32_t i = 0; i < argc; i++) sz += 4 + strlen(argv[i]);
    for (uint32_t i = 0; i < envc; i++) sz += 4 + strlen(ev[i]);
    uint8_t *buf = (uint8_t *)malloc(sz);
    if (!buf) {
        err = ENOMEM;
        goto cleanup_fds;
    }
    size_t off = 0;
    uint32_t fl = (search_path ? 1U : 0U) | (has_ext ? 2U : 0U);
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
    if (has_ext) {
        memcpy(buf + off, smode, 12); off += 12;
        memcpy(buf + off, &cwd_len, 4); off += 4;
        if (cwd_len > 0) {
            memcpy(buf + off, cwd, cwd_len); off += cwd_len;
        }
    }
    long rc = kw_uk_syscall(9001, (long)(uintptr_t)buf, (long)off, 0, 0, 0, 0);
    free(buf);
    if (rc < 0) {
        err = (int)(-rc);
    } else if (pid_out) {
        *pid_out = (pid_t)rc;
    }

cleanup_fds:
    for (size_t i = 0; i < n_opened; i++) close(opened_fds[i]);
    free(opened_fds);
    return err;
}

int posix_spawn(pid_t *pid, const char *path,
                const posix_spawn_file_actions_t *fa,
                const posix_spawnattr_t *attr,
                char *const argv[], char *const envp[]) {
    (void)attr;
    return rk_posix_spawn_impl(pid, path, 0, fa, argv, envp);
}

int posix_spawnp(pid_t *pid, const char *file,
                 const posix_spawn_file_actions_t *fa,
                 const posix_spawnattr_t *attr,
                 char *const argv[], char *const envp[]) {
    (void)attr;
    return rk_posix_spawn_impl(pid, file, 1, fa, argv, envp);
}
