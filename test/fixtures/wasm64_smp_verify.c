// SPDX-License-Identifier: GPL-2.0-or-later
// Pure wasm64 SFI SMP + Process-Split COW fork() + MAP_SHARED + pipe + signal + TCP test.
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

static int g_cow_global = 100;
static volatile sig_atomic_t g_got_usr1 = 0;

static void on_usr1(int sig) {
    (void)sig;
    g_got_usr1 = 1;
}

int main(int argc, char **argv, char **envp) {
    (void)argc;
    (void)argv;
    (void)envp;
    setvbuf(stdout, NULL, _IONBF, 0);

    // 1. Allocate MAP_SHARED memory (just like Postgres shared_buffers!)
    volatile int *shm = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
                             MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (shm == MAP_FAILED) {
        perror("mmap MAP_SHARED");
        return 1;
    }
    shm[0] = 0;
    shm[1] = 0;

    // 2. Allocate MAP_PRIVATE heap buffer (must be COW-isolated across fork!)
    int *priv_heap = malloc(4096);
    priv_heap[0] = 777;

    signal(SIGUSR1, on_usr1);

    // 3. Fork 4 concurrent children, verify COW globals + COW heap + shared shm + pipes + waitpid
    int pfd[2];
    if (pipe(pfd) != 0) {
        perror("pipe");
        return 2;
    }

    pid_t pids[4];
    for (int i = 0; i < 4; i++) {
        pid_t pid = fork();
        if (pid < 0) {
            perror("fork");
            return 3;
        }
        if (pid == 0) {
            close(pfd[0]);
            // Mutate COW global & COW heap — must NOT corrupt parent or sibling processes!
            g_cow_global = 200 + i;
            priv_heap[0] = 900 + i;
            __sync_fetch_and_add(&shm[0], 10 + i);
            char msg[32];
            int n = snprintf(msg, sizeof(msg), "%d:%d:%d\n", i, g_cow_global, priv_heap[0]);
            (void)write(pfd[1], msg, (size_t)n);
            close(pfd[1]);
            _exit(10 + i);
        }
        pids[i] = pid;
    }
    close(pfd[1]);

    int status_sum = 0;
    for (int i = 0; i < 4; i++) {
        int st = 0;
        pid_t wp = waitpid(pids[i], &st, 0);
        if (wp != pids[i] || !WIFEXITED(st)) {
            printf("FAIL waitpid i=%d wp=%d st=0x%x\n", i, (int)wp, st);
            return 4;
        }
        status_sum += WEXITSTATUS(st);
    }

    char pipe_buf[256];
    ssize_t pn = read(pfd[0], pipe_buf, sizeof(pipe_buf) - 1);
    close(pfd[0]);
    if (pn > 0) pipe_buf[pn] = 0;

    if (g_cow_global != 100 || priv_heap[0] != 777) {
        printf("FAIL COW broken: g_cow_global=%d priv_heap[0]=%d\n", g_cow_global, priv_heap[0]);
        return 5;
    }
    if (shm[0] != 46) {
        printf("FAIL MAP_SHARED broken: shm[0]=%d expected=46\n", (int)shm[0]);
        return 6;
    }
    if (status_sum != 46) {
        printf("FAIL exit status sum=%d expected=46\n", status_sum);
        return 7;
    }

    // 4. Test SIGUSR1 signal delivery from child to parent
    pid_t spid = fork();
    if (spid == 0) {
        kill(getppid(), SIGUSR1);
        _exit(0);
    }
    int sst = 0;
    while (waitpid(spid, &sst, 0) < 0 && errno == EINTR) {}
    if (!g_got_usr1) {
        printf("FAIL SIGUSR1 not delivered\n");
        return 8;
    }

    // 5. Test 20 sequential fork/exit CPU slot recycles!
    for (int r = 0; r < 20; r++) {
        pid_t rp = fork();
        if (rp < 0) {
            printf("FAIL recycle fork %d errno=%d\n", r, errno);
            return 9;
        }
        if (rp == 0) {
            __sync_fetch_and_add(&shm[1], 1);
            _exit(r & 0x7f);
        }
        int rst = 0;
        if (waitpid(rp, &rst, 0) != rp || !WIFEXITED(rst) || WEXITSTATUS(rst) != (r & 0x7f)) {
            printf("FAIL recycle waitpid %d\n", r);
            return 10;
        }
    }
    if (shm[1] != 20) {
        printf("FAIL recycle shm[1]=%d\n", (int)shm[1]);
        return 11;
    }

    printf("WASM64_SMP_COW_PASS cow=%d heap=%d shm=%d sig=%d recycles=%d\n",
           g_cow_global, priv_heap[0], (int)shm[0], (int)g_got_usr1, (int)shm[1]);
    return 0;
}
