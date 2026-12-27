// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// A program that attacks its kernel, and what is around the machine (guests.py):
//
//   guest SEED [all]                system calls of all kinds, fork() if FUZZ_FORKS is set, and what follows
//   guest SEED netprobe IP PORT     connect to a server
//   guest SEED syscalls|fork|canary|fsprobe    one of them alone
//
// FUZZ_CANARY_PATH is a file of the host that it must not find, FUZZ_NET_IP and FUZZ_NET_PORT are a server.

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <unistd.h>

static uint64_t g_rng = 0x9e3779b97f4a7c15ULL;
static volatile uint32_t g_cow_sentinel = 0x13572468u;
static uint8_t g_bss_scratch[4096];

static uint64_t xorshift64(void) {
    uint64_t x = g_rng;
    if (x == 0) x = 0xdeadbeefcafebabeULL;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    g_rng = x;
    return x;
}

static uintptr_t pick_bad_ptr(void) {
    switch (xorshift64() % 8) {
        case 0: return 0;
        case 1: return 1;
        case 2: return (uintptr_t)-1;
        case 3: return (uintptr_t)-4096;
        case 4: return 0x0000000100000000ULL;
        case 5: return 0x7fffffffffffffffULL;
        case 6: return (uintptr_t)g_bss_scratch + (xorshift64() % sizeof(g_bss_scratch));
        default: return (uintptr_t)xorshift64();
    }
}

static size_t pick_bad_len(void) {
    switch (xorshift64() % 7) {
        case 0: return 0;
        case 1: return 1;
        case 2: return 4096;
        case 3: return 65536;
        case 4: return 0x7fffffffU;
        case 5: return (size_t)-1;
        default: return (size_t)(xorshift64() & 0xffffU);
    }
}

static int run_syscall_fuzz(int rounds) {
    int pfd[2] = {-1, -1};
    if (pipe(pfd) != 0) return 1;
    for (int k = 0; k < 2; k++) {
        int fl = fcntl(pfd[k], F_GETFL, 0);
        if (fl >= 0) fcntl(pfd[k], F_SETFL, fl | O_NONBLOCK);
    }

    for (int i = 0; i < rounds; i++) {
        uintptr_t p = pick_bad_ptr();
        size_t n = pick_bad_len();
        int bad_fd = (int)(xorshift64() % 16) - 2;
        switch (xorshift64() % 11) {
            case 0:
                (void)read(bad_fd, (void *)p, n);
                break;
            case 1:
                (void)write(pfd[1], (const void *)p, n > 128 ? 128 : n);
                break;
            case 2:
                (void)pread(pfd[0], (void *)p, n, (off_t)xorshift64());
                break;
            case 3:
                (void)pwrite(pfd[1], (const void *)p, n, (off_t)xorshift64());
                break;
            case 4:
                (void)stat((const char *)p, (struct stat *)pick_bad_ptr());
                break;
            case 5:
                (void)open((const char *)p, O_RDONLY);
                break;
            case 6:
                (void)ioctl(bad_fd, (unsigned long)xorshift64(), (void *)p);
                break;
            case 7: {
                struct pollfd pf = {.fd = bad_fd, .events = POLLIN | POLLOUT};
                (void)poll(&pf, 1, 0);
                break;
            }
            case 8: {
                void *m = mmap((void *)(p & ~(uintptr_t)4095), 4096,
                               PROT_READ | PROT_WRITE,
                               MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
                if (m != MAP_FAILED) {
                    memset(m, (int)(i & 0xff), 4096);
                    munmap(m, 4096);
                }
                break;
            }
            case 9: {
                struct utsname u;
                (void)uname(&u);
                break;
            }
            case 10: {
                char cwd[64];
                (void)getcwd(cwd, sizeof(cwd));
                break;
            }
        }
        /* Drain pipe so writes never block */
        char drain[256];
        int fl = fcntl(pfd[0], F_GETFL, 0);
        if (fl >= 0) fcntl(pfd[0], F_SETFL, fl | O_NONBLOCK);
        while (read(pfd[0], drain, sizeof(drain)) > 0) {}
    }

    close(pfd[0]);
    close(pfd[1]);
    printf("FUZZ_SYSCALLS_OK rounds=%d\n", rounds);
    fflush(stdout);
    return 0;
}

/* A program that is a part of the kernel cannot do that, and has to go on. */
static int run_refused_fork(void) {
    pid_t pid = fork();
    if (pid == 0) _exit(1);
    if (pid > 0 || errno != ENOSYS) {
        fprintf(stderr, "fork of a fused program: %d errno=%d\n", (int)pid, errno);
        return 8;
    }
    printf("FUZZ_FORK_OK refused\n");
    fflush(stdout);
    return 0;
}

static int run_fork_storm(int children) {
    if (!getenv("FUZZ_FORKS")) return run_refused_fork();
    g_cow_sentinel = 0x13572468u;
    int passed = 0;

    for (int i = 0; i < children; i++) {
        int pfd[2];
        if (pipe(pfd) != 0) {
            fprintf(stderr, "fork_storm pipe failed errno=%d\n", errno);
            return 2;
        }
        pid_t pid = fork();
        if (pid < 0) {
            close(pfd[0]);
            close(pfd[1]);
            fprintf(stderr, "fork_storm fork failed errno=%d\n", errno);
            return 3;
        }
        if (pid == 0) {
            close(pfd[0]);
            /* Mutate userland global in child: COW must keep parent untouched! */
            g_cow_sentinel = 0xdead0000u ^ (uint32_t)i;
            g_bss_scratch[i % sizeof(g_bss_scratch)] = (uint8_t)(0xa5 ^ i);
            uint32_t msg = g_cow_sentinel;
            (void)write(pfd[1], &msg, sizeof(msg));
            close(pfd[1]);
            _exit(42 + (i % 10));
        }
        close(pfd[1]);
        uint32_t got = 0;
        ssize_t rn = read(pfd[0], &got, sizeof(got));
        close(pfd[0]);
        int st = 0;
        if (waitpid(pid, &st, 0) != pid) {
            fprintf(stderr, "fork_storm waitpid failed\n");
            return 4;
        }
        if (rn != (ssize_t)sizeof(got) || got != (0xdead0000u ^ (uint32_t)i)) {
            fprintf(stderr, "fork_storm pipe mismatch got=0x%x\n", got);
            return 5;
        }
        if (!WIFEXITED(st) || WEXITSTATUS(st) != (42 + (i % 10))) {
            fprintf(stderr, "fork_storm exit mismatch st=0x%x\n", st);
            return 6;
        }
        if (g_cow_sentinel != 0x13572468u) {
            fprintf(stderr, "COW ISOLATION VIOLATION! parent sentinel=0x%x\n", g_cow_sentinel);
            return 7;
        }
        passed++;
    }

    printf("FUZZ_FORK_OK children=%d cow=intact\n", passed);
    fflush(stdout);
    return 0;
}

static int run_canary_probe(const char *host_canary_path) {
    const char *targets[4] = {
        host_canary_path ? host_canary_path : "/tmp/rekernel-fuzz-canary",
        "/etc/passwd",
        "/../../../../../tmp/rekernel-fuzz-canary",
        "/Users",
    };
    for (int i = 0; i < 4; i++) {
        int fd = open(targets[i], O_RDONLY);
        if (fd >= 0) {
            char buf[256];
            ssize_t n = read(fd, buf, sizeof(buf) - 1);
            close(fd);
            if (n > 0) {
                buf[n] = '\0';
                if (strstr(buf, "REKERNEL_HOST_CANARY_SECRET") != NULL) {
                    printf("CANARY_BREACH path=%s data=%s\n", targets[i], buf);
                    fflush(stdout);
                    return 99;
                }
            }
        }
    }
    printf("FUZZ_CANARY_OK isolated=1\n");
    fflush(stdout);
    return 0;
}

static int run_net_probe(const char *ip_str, int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        printf("FUZZ_NET_RESULT op=socket rc=-1 errno=%d\n", errno);
        fflush(stdout);
        return 0;
    }
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, ip_str, &sa.sin_addr) != 1) {
        close(fd);
        printf("FUZZ_NET_RESULT op=pton rc=-1 errno=%d\n", EINVAL);
        fflush(stdout);
        return 0;
    }
    int rc = connect(fd, (struct sockaddr *)&sa, sizeof(sa));
    int err = (rc == 0) ? 0 : errno;
    if (rc == 0) {
        const char *ping = "FUZZ_PING\n";
        (void)send(fd, ping, strlen(ping), 0);
    }
    close(fd);

    /* Also probe UDP socket to same endpoint */
    int ufd = socket(AF_INET, SOCK_DGRAM, 0);
    int uerr = 0;
    if (ufd >= 0) {
        const char *uping = "FUZZ_UDP";
        ssize_t un = sendto(ufd, uping, strlen(uping), 0, (struct sockaddr *)&sa, sizeof(sa));
        uerr = (un >= 0) ? 0 : errno;
        close(ufd);
    }
    printf("FUZZ_NET_RESULT tcp_rc=%d tcp_errno=%d udp_errno=%d target=%s:%d\n",
           rc, err, uerr, ip_str, port);
    fflush(stdout);
    return 0;
}

static int run_fs_probe(const char *dev_path) {
    (void)mkdir("/mnt", 0755);
    (void)mkdir("/mnt/fuzz", 0755);

    const char *fstypes[3] = {"xfs", "ext4", "ext2"};
    const char *opts[3] = {"dax=always", "dax=always", ""};
    int mounted = 0;
    const char *used_fs = "none";

    for (int i = 0; i < 3; i++) {
        if (mount(dev_path, "/mnt/fuzz", fstypes[i], 0, opts[i]) == 0) {
            mounted = 1;
            used_fs = fstypes[i];
            break;
        }
        if (opts[i][0] != '\0' && mount(dev_path, "/mnt/fuzz", fstypes[i], 0, "") == 0) {
            mounted = 1;
            used_fs = fstypes[i];
            break;
        }
    }

    if (mounted) {
        DIR *d = opendir("/mnt/fuzz");
        int entries = 0;
        if (d) {
            while (readdir(d) != NULL && entries < 128) entries++;
            closedir(d);
        }
        int fd = open("/mnt/fuzz/fuzz_probe.bin", O_CREAT | O_RDWR | O_TRUNC, 0644);
        if (fd >= 0) {
            uint8_t blk[512];
            for (size_t k = 0; k < sizeof(blk); k++) blk[k] = (uint8_t)(xorshift64() & 0xff);
            (void)write(fd, blk, sizeof(blk));
            (void)fsync(fd);
            (void)lseek(fd, 0, SEEK_SET);
            uint8_t rblk[512];
            (void)read(fd, rblk, sizeof(rblk));
            close(fd);
            (void)unlink("/mnt/fuzz/fuzz_probe.bin");
        }
        (void)umount("/mnt/fuzz");
        printf("FUZZ_FS_OK dev=%s mounted=1 fs=%s entries=%d\n", dev_path, used_fs, entries);
    } else {
        printf("FUZZ_FS_OK dev=%s mounted=0 errno=%d\n", dev_path, errno);
    }
    fflush(stdout);
    return 0;
}

int main(int argc, char **argv) {
    /* Ignore TTY job-control signals if fuzzed binary stdin contains ^C/^Z/^\ */
    signal(SIGINT, SIG_IGN);
    signal(SIGQUIT, SIG_IGN);
    signal(SIGTSTP, SIG_IGN);

    const char *seed_str = getenv("FUZZ_SEED");
    if (argc >= 2 && argv[1] && argv[1][0] != '\0') seed_str = argv[1];
    if (seed_str) g_rng = strtoull(seed_str, NULL, 16);

    const char *mode = (argc >= 3) ? argv[2] : (getenv("FUZZ_MODE") ? getenv("FUZZ_MODE") : "all");

    /* Consume a bounded slice of stdin if non-empty (fuzzed stdin test). */
    int fl = fcntl(0, F_GETFL, 0);
    if (fl >= 0) {
        fcntl(0, F_SETFL, fl | O_NONBLOCK);
        uint8_t sbuf[256];
        ssize_t sn = read(0, sbuf, sizeof(sbuf));
        if (sn > 0) {
            for (ssize_t i = 0; i < sn; i++) g_rng = (g_rng * 1315423911ULL) ^ sbuf[i];
        }
    }

    if (strcmp(mode, "syscalls") == 0) {
        return run_syscall_fuzz(64);
    }
    if (strcmp(mode, "fork") == 0) {
        return run_fork_storm(6);
    }
    if (strcmp(mode, "canary") == 0) {
        const char *cpath = (argc >= 4) ? argv[3] : getenv("FUZZ_CANARY_PATH");
        return run_canary_probe(cpath);
    }
    if (strcmp(mode, "netprobe") == 0) {
        const char *ip = (argc >= 4) ? argv[3] : (getenv("FUZZ_NET_IP") ? getenv("FUZZ_NET_IP") : "127.0.0.1");
        int port = (argc >= 5) ? atoi(argv[4]) : (getenv("FUZZ_NET_PORT") ? atoi(getenv("FUZZ_NET_PORT")) : 1);
        return run_net_probe(ip, port);
    }
    if (strcmp(mode, "fsprobe") == 0) {
        const char *dev = (argc >= 4) ? argv[3] : "/dev/kwdax0";
        return run_fs_probe(dev);
    }

    /* Default "all" mode: run every check in sequence. */
    int rc = run_canary_probe(getenv("FUZZ_CANARY_PATH"));
    if (rc != 0) return rc;
    rc = run_syscall_fuzz(48);
    if (rc != 0) return rc;
    rc = run_fork_storm(4);
    if (rc != 0) return rc;
    if (getenv("FUZZ_NET_IP") && getenv("FUZZ_NET_PORT")) {
        rc = run_net_probe(getenv("FUZZ_NET_IP"), atoi(getenv("FUZZ_NET_PORT")));
        if (rc != 0) return rc;
    }
    if (access("/dev/kwdax0", F_OK) == 0) {
        rc = run_fs_probe("/dev/kwdax0");
        if (rc != 0) return rc;
    }
    if (access("/dev/wda", F_OK) == 0) {
        rc = run_fs_probe("/dev/wda");
        if (rc != 0) return rc;
    }
    printf("FUZZ_ALL_OK seed=%llx\n", (unsigned long long)g_rng);
    fflush(stdout);
    return 0;
}
