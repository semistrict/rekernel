// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Minimal zero-fork POSIX OS bridge for the self-hosted wasm64-unknown-linux-musl
// `rekernel-toolchain` driver. Compiled against programSysroot's musl headers so
// struct layouts (`dirent`, `posix_spawn_file_actions_t`, `stat`) are ABI-exact.

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

int tc_file_exists(const char *path) {
    return access(path, F_OK) == 0 ? 1 : 0;
}

uint8_t *tc_read_file(const char *path, size_t *out_len) {
    *out_len = 0;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;
    struct stat st;
    size_t cap = 4096;
    if (fstat(fd, &st) == 0 && st.st_size > 0) {
        cap = (size_t)st.st_size;
    }
    uint8_t *buf = (uint8_t *)malloc(cap > 0 ? cap : 1);
    if (!buf) {
        close(fd);
        return NULL;
    }
    size_t len = 0;
    for (;;) {
        if (len == cap) {
            size_t new_cap = cap * 2;
            if (new_cap < 4096) new_cap = 4096;
            uint8_t *nb = (uint8_t *)realloc(buf, new_cap);
            if (!nb) {
                free(buf);
                close(fd);
                return NULL;
            }
            buf = nb;
            cap = new_cap;
        }
        ssize_t n = read(fd, buf + len, cap - len);
        if (n < 0) {
            if (errno == EINTR) continue;
            free(buf);
            close(fd);
            return NULL;
        }
        if (n == 0) break;
        len += (size_t)n;
    }
    close(fd);
    *out_len = len;
    return buf;
}

int tc_write_file(const char *path, const uint8_t *data, size_t len) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return -1;
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, data + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        off += (size_t)n;
    }
    return close(fd) == 0 ? 0 : -1;
}

int tc_write_fd(int fd, const uint8_t *data, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, data + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

void tc_delete_file(const char *path) {
    (void)unlink(path);
}

void tc_delete_tree(const char *path) {
    struct stat st;
    if (lstat(path, &st) != 0) return;
    if (!S_ISDIR(st.st_mode)) {
        (void)unlink(path);
        return;
    }
    DIR *d = opendir(path);
    if (d) {
        struct dirent *de;
        char child[PATH_MAX];
        while ((de = readdir(d)) != NULL) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
            int n = snprintf(child, sizeof(child), "%s/%s", path, de->d_name);
            if (n > 0 && (size_t)n < sizeof(child)) {
                tc_delete_tree(child);
            }
        }
        closedir(d);
    }
    (void)rmdir(path);
}

int tc_mkdir_p(const char *path) {
    if (!path || !*path) return 0;
    char tmp[PATH_MAX];
    size_t len = strlen(path);
    if (len >= sizeof(tmp)) return -1;
    memcpy(tmp, path, len + 1);
    while (len > 1 && tmp[len - 1] == '/') tmp[--len] = '\0';
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return -1;
            *p = '/';
        }
    }
    if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return -1;
    return 0;
}

void tc_chmod_exec(const char *path) {
    (void)chmod(path, 0755);
}

void tc_get_random(uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = getrandom(buf + off, len - off, 0);
        if (n > 0) {
            off += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            // Fallback PRNG mixed with pid if getrandom unavailable
            uint64_t s = (uint64_t)getpid() ^ ((uint64_t)(uintptr_t)buf);
            while (off < len) {
                s = s * 6364136223846793005ULL + 1442695040888963407ULL;
                buf[off++] = (uint8_t)(s >> 32);
            }
            break;
        }
    }
}

int tc_getpid(void) {
    return (int)getpid();
}

const char *tc_getenv(const char *key) {
    return getenv(key);
}

ssize_t tc_readlink_self(char *buf, size_t len) {
    return readlink("/proc/self/exe", buf, len);
}

static void apply_env_pairs(const char *const *env_set) {
    if (!env_set) return;
    for (size_t i = 0; env_set[i] && env_set[i + 1]; i += 2) {
        setenv(env_set[i], env_set[i + 1], 1);
    }
}

int tc_exec_replace(char *const argv[], const char *const *env_set) {
    apply_env_pairs(env_set);
    execvp(argv[0], argv);
    fprintf(stderr, "rekernel-toolchain: exec %s failed: %s\n", argv[0], strerror(errno));
    return 127;
}

int tc_spawn_wait(char *const argv[], const char *const *env_set) {
    char **child_env = environ;
    char **alloc_env = NULL;
    if (env_set && env_set[0]) {
        // Build a merged env array without mutating parent environ
        size_t base_n = 0;
        while (environ && environ[base_n]) base_n++;
        size_t extra_n = 0;
        while (env_set[extra_n * 2] && env_set[extra_n * 2 + 1]) extra_n++;
        alloc_env = (char **)calloc(base_n + extra_n + 1, sizeof(char *));
        if (!alloc_env) return 1;
        size_t out_n = 0;
        for (size_t i = 0; i < base_n; i++) {
            const char *eq = strchr(environ[i], '=');
            size_t klen = eq ? (size_t)(eq - environ[i]) : strlen(environ[i]);
            int overridden = 0;
            for (size_t j = 0; j < extra_n; j++) {
                if (strlen(env_set[j * 2]) == klen && memcmp(environ[i], env_set[j * 2], klen) == 0) {
                    overridden = 1;
                    break;
                }
            }
            if (!overridden) alloc_env[out_n++] = environ[i];
        }
        for (size_t j = 0; j < extra_n; j++) {
            size_t kl = strlen(env_set[j * 2]);
            size_t vl = strlen(env_set[j * 2 + 1]);
            char *kv = (char *)malloc(kl + vl + 2);
            if (kv) {
                memcpy(kv, env_set[j * 2], kl);
                kv[kl] = '=';
                memcpy(kv + kl + 1, env_set[j * 2 + 1], vl + 1);
                alloc_env[out_n++] = kv;
            }
        }
        child_env = alloc_env;
    }

    pid_t pid = -1;
    int rc = posix_spawnp(&pid, argv[0], NULL, NULL, argv, child_env);
    if (alloc_env) {
        // Free only the newly allocated strings at the end
        size_t base_n = 0;
        while (environ && environ[base_n]) base_n++;
        for (size_t i = 0; alloc_env[i]; i++) {
            int is_orig = 0;
            for (size_t k = 0; k < base_n; k++) {
                if (alloc_env[i] == environ[k]) {
                    is_orig = 1;
                    break;
                }
            }
            if (!is_orig) free(alloc_env[i]);
        }
        free(alloc_env);
    }
    if (rc != 0) {
        fprintf(stderr, "rekernel-toolchain: spawn %s failed: %s\n", argv[0], strerror(rc));
        return 127;
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno == EINTR) continue;
        return 1;
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) {
        fprintf(stderr, "rekernel: %s was ended by signal %d\n", argv[0], WTERMSIG(status));
        return 128 + WTERMSIG(status);
    }
    return 1;
}

uint8_t *tc_spawn_capture(char *const argv[], size_t *out_len) {
    *out_len = 0;
    int fds[2];
    if (pipe(fds) != 0) return NULL;
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addclose(&fa, fds[0]);
    posix_spawn_file_actions_adddup2(&fa, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&fa, fds[1]);

    pid_t pid = -1;
    int rc = posix_spawnp(&pid, argv[0], &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(fds[1]);
    if (rc != 0) {
        close(fds[0]);
        return NULL;
    }

    size_t cap = 512, len = 0;
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (!buf) {
        close(fds[0]);
        int st = 0;
        (void)waitpid(pid, &st, 0);
        return NULL;
    }
    for (;;) {
        if (len == cap) {
            cap *= 2;
            uint8_t *nb = (uint8_t *)realloc(buf, cap);
            if (!nb) {
                free(buf);
                close(fds[0]);
                int st = 0;
                (void)waitpid(pid, &st, 0);
                return NULL;
            }
            buf = nb;
        }
        ssize_t n = read(fds[0], buf + len, cap - len);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        len += (size_t)n;
    }
    close(fds[0]);
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) break;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        free(buf);
        return NULL;
    }
    *out_len = len;
    return buf;
}

extern int tc_guest_main(int argc, char **argv);

int main(int argc, char **argv) {
    return tc_guest_main(argc, argv);
}

