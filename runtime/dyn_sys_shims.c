/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Auto-generated wasm2c env.kw_sys_* shims for rekernel_dyn_host (libdynhost.a). */
#include <stdint.h>

struct w2c_env;
extern uint64_t w2c_env_kw_uk_syscall(struct w2c_env *env, uint64_t nr,
                                      uint64_t a0, uint64_t a1, uint64_t a2,
                                      uint64_t a3, uint64_t a4, uint64_t a5);

uint64_t w2c_env_kw_sys_io_setup(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 0ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_io_destroy(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 1ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_io_submit(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 2ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_io_cancel(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 3ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_io_getevents(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 4ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_setxattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 5ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_lsetxattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 6ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_fsetxattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 7ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_getxattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 8ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_lgetxattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 9ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fgetxattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 10ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_listxattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 11ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_llistxattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 12ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_flistxattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 13ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_removexattr(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 14ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_lremovexattr(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 15ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fremovexattr(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 16ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getcwd(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 17ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_eventfd2(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 19ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_epoll_create1(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 20ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_epoll_ctl(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 21ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_epoll_pwait(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 22ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_dup(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 23ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_dup3(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 24ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fcntl(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 25ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_inotify_init1(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 26ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_inotify_add_watch(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 27ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_inotify_rm_watch(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 28ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_ioctl(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 29ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_ioprio_set(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 30ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_ioprio_get(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 31ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_flock(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 32ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mknodat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 33ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mkdirat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 34ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_unlinkat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 35ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_symlinkat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 36ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_linkat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 37ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_renameat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 38ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_umount2(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 39ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mount(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 40ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_pivot_root(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 41ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_statfs(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 43ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fstatfs(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 44ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_truncate(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 45ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_ftruncate(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 46ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fallocate(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 47ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_faccessat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 48ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_chdir(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 49ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fchdir(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 50ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_chroot(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 51ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fchmod(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 52ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fchmodat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 53ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fchownat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 54ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_fchown(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 55ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_openat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 56ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_close(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 57ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_vhangup(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 58ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_pipe2(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 59ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_quotactl(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 60ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getdents64(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 61ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_lseek(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 62ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_read(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 63ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_write(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 64ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_readv(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 65ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_writev(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 66ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_pread64(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 67ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_pwrite64(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 68ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_preadv(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 69ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_pwritev(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 70ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_sendfile(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 71ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_pselect6(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 72ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_ppoll(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 73ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_signalfd4(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 74ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_vmsplice(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 75ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_splice(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 76ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_tee(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 77ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_readlinkat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 78ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_newfstatat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 79ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fstat(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 80ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sync(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 81ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fsync(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 82ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fdatasync(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 83ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sync_file_range(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 84ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_timerfd_create(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 85ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_timerfd_settime(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 86ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_timerfd_gettime(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 87ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_utimensat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 88ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_acct(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 89ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_capget(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 90ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_capset(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 91ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_personality(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 92ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_exit(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 93ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_exit_group(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 94ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_waitid(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 95ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_set_tid_address(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 96ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_unshare(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 97ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_futex(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 98ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_set_robust_list(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 99ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_get_robust_list(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 100ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_nanosleep(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 101ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getitimer(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 102ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setitimer(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 103ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_kexec_load(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 104ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_init_module(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 105ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_delete_module(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 106ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_timer_create(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 107ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_timer_gettime(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 108ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_timer_getoverrun(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 109ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_timer_settime(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 110ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_timer_delete(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 111ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_clock_settime(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 112ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_clock_gettime(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 113ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_clock_getres(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 114ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_clock_nanosleep(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 115ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_syslog(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 116ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_ptrace(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 117ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sched_setparam(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 118ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sched_setscheduler(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 119ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sched_getscheduler(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 120ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sched_getparam(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 121ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sched_setaffinity(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 122ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sched_getaffinity(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 123ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sched_yield(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 124ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sched_get_priority_max(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 125ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sched_get_priority_min(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 126ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sched_rr_get_interval(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 127ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_restart_syscall(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 128ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_kill(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 129ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_tkill(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 130ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_tgkill(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 131ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sigaltstack(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 132ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_rt_sigsuspend(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 133ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_rt_sigaction(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 134ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_rt_sigprocmask(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 135ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_rt_sigpending(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 136ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_rt_sigtimedwait(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 137ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_rt_sigqueueinfo(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 138ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_rt_sigreturn(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 139ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setpriority(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 140ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getpriority(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 141ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_reboot(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 142ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setregid(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 143ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setgid(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 144ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setreuid(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 145ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setuid(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 146ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setresuid(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 147ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getresuid(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 148ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setresgid(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 149ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getresgid(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 150ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setfsuid(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 151ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setfsgid(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 152ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_times(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 153ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setpgid(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 154ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getpgid(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 155ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getsid(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 156ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setsid(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 157ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getgroups(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 158ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setgroups(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 159ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_uname(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 160ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sethostname(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 161ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setdomainname(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 162ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getrlimit(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 163ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setrlimit(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 164ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getrusage(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 165ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_umask(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 166ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_prctl(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 167ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_getcpu(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 168ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_gettimeofday(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 169ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_settimeofday(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 170ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_adjtimex(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 171ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getpid(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 172ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getppid(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 173ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getuid(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 174ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_geteuid(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 175ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getgid(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 176ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getegid(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 177ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_gettid(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 178ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sysinfo(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 179ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mq_open(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 180ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mq_unlink(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 181ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mq_timedsend(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 182ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_mq_timedreceive(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 183ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_mq_notify(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 184ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mq_getsetattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 185ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_msgget(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 186ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_msgctl(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 187ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_msgrcv(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 188ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_msgsnd(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 189ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_semget(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 190ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_semctl(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 191ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_semtimedop(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 192ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_semop(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 193ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_shmget(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 194ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_shmctl(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 195ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_shmat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 196ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_shmdt(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 197ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_socket(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 198ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_socketpair(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 199ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_bind(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 200ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_listen(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 201ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_accept(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 202ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_connect(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 203ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getsockname(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 204ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getpeername(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 205ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sendto(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 206ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_recvfrom(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 207ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_setsockopt(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 208ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_getsockopt(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 209ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_shutdown(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 210ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sendmsg(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 211ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_recvmsg(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 212ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_readahead(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 213ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_brk(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 214ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_munmap(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 215ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mremap(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 216ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_add_key(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 217ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_request_key(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 218ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_keyctl(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 219ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_clone(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 220ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_execve(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 221ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mmap(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 222ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_fadvise64(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 223ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_swapon(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 224ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_swapoff(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 225ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mprotect(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 226ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_msync(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 227ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mlock(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 228ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_munlock(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 229ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mlockall(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 230ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_munlockall(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 231ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mincore(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 232ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_madvise(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 233ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_remap_file_pages(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 234ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_mbind(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 235ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_get_mempolicy(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 236ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_set_mempolicy(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 237ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_migrate_pages(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 238ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_move_pages(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 239ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_rt_tgsigqueueinfo(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 240ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_perf_event_open(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 241ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_accept4(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 242ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_recvmmsg(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 243ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_wait4(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 260ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_prlimit64(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 261ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fanotify_init(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 262ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fanotify_mark(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 263ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_name_to_handle_at(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 264ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_open_by_handle_at(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 265ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_clock_adjtime(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 266ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_syncfs(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 267ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setns(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 268ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sendmmsg(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 269ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_process_vm_readv(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 270ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_process_vm_writev(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 271ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_kcmp(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 272ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_finit_module(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 273ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sched_setattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 274ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_sched_getattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 275ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_renameat2(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 276ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_seccomp(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 277ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_getrandom(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 278ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_memfd_create(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 279ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_bpf(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 280ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_execveat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 281ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_userfaultfd(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 282ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_membarrier(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 283ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mlock2(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 284ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_copy_file_range(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 285ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_preadv2(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 286ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_pwritev2(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 287ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_pkey_mprotect(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 288ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_pkey_alloc(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 289ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_pkey_free(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 290ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_statx(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 291ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_io_pgetevents(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 292ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_rseq(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 293ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_kexec_file_load(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 294ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_pidfd_send_signal(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 424ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_io_uring_setup(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 425ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_io_uring_enter(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 426ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_io_uring_register(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 427ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_open_tree(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 428ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_move_mount(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 429ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_fsopen(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 430ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fsconfig(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 431ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_fsmount(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 432ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fspick(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 433ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_pidfd_open(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 434ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_clone3(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 435ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_close_range(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 436ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_openat2(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 437ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_pidfd_getfd(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 438ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_faccessat2(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 439ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_process_madvise(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 440ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_epoll_pwait2(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 441ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_mount_setattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 442ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_quotactl_fd(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 443ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_landlock_create_ruleset(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 444ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_landlock_add_rule(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 445ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_landlock_restrict_self(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 446ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_memfd_secret(struct w2c_env *env, uint64_t a0) { return w2c_env_kw_uk_syscall(env, 447ULL, a0, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_process_mrelease(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 448ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_futex_waitv(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 449ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_set_mempolicy_home_node(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 450ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_cachestat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 451ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fchmodat2(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 452ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_map_shadow_stack(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 453ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_futex_wake(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 454ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_futex_wait(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 455ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_futex_requeue(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 456ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_statmount(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 457ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_listmount(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 458ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_lsm_get_self_attr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 459ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_lsm_set_self_attr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 460ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_lsm_list_modules(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 461ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_mseal(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2) { return w2c_env_kw_uk_syscall(env, 462ULL, a0, a1, a2, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_setxattrat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 463ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_getxattrat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) { return w2c_env_kw_uk_syscall(env, 464ULL, a0, a1, a2, a3, a4, a5); }
uint64_t w2c_env_kw_sys_listxattrat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 465ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_removexattrat(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 466ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_open_tree_attr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 467ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_file_getattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 468ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_file_setattr(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4) { return w2c_env_kw_uk_syscall(env, 469ULL, a0, a1, a2, a3, a4, 0ULL); }
uint64_t w2c_env_kw_sys_listns(struct w2c_env *env, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) { return w2c_env_kw_uk_syscall(env, 470ULL, a0, a1, a2, a3, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_rseq_slice_yield(struct w2c_env *env) { return w2c_env_kw_uk_syscall(env, 471ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL); }
uint64_t w2c_env_kw_sys_fchroot(struct w2c_env *env, uint64_t a0, uint64_t a1) { return w2c_env_kw_uk_syscall(env, 472ULL, a0, a1, 0ULL, 0ULL, 0ULL, 0ULL); }
