/* SPDX-License-Identifier: MIT */
/* Copyright (C) 2026 rekernel contributors */
/*
 * Native host runner for sealed rekernel multicall executables.
 * Links against libunkernel_w2c.a (unkernel_w2c.h) and forwards basename(argv[0])
 * via `kw.argv0=<name>` so BusyBox-style symlink dispatch works natively on both
 * macOS and Linux alongside --sandbox, --mem, --disk, --blk-fd, --vsock-fd, --env.
 */

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "unkernel_w2c.h"

extern const unsigned char uk_embedded_initrd[];
extern const size_t uk_embedded_initrd_len;
extern const char uk_embedded_cmdline[];
extern const size_t uk_embedded_mem_mib;

#ifndef REKERNEL_BIN_NAME
#define REKERNEL_BIN_NAME "rekernel-box"
#endif

struct fd_disk {
	int fd;
	int ro;
	int close_on_exit;
};

static int fd_disk_read(void *ctx, uint64_t offset, uint8_t *buf, size_t len) {
	struct fd_disk *d = (struct fd_disk *)ctx;
	size_t done = 0;
	while (done < len) {
		ssize_t n = pread(d->fd, buf + done, len - done, (off_t)(offset + done));
		if (n < 0) {
			if (errno == EINTR) continue;
			return -5; /* -EIO */
		}
		if (n == 0) {
			memset(buf + done, 0, len - done);
			break;
		}
		done += (size_t)n;
	}
	return 0;
}

static int fd_disk_write(void *ctx, uint64_t offset, const uint8_t *buf, size_t len) {
	struct fd_disk *d = (struct fd_disk *)ctx;
	if (d->ro) return -30; /* -EROFS */
	size_t done = 0;
	while (done < len) {
		ssize_t n = pwrite(d->fd, buf + done, len - done, (off_t)(offset + done));
		if (n < 0) {
			if (errno == EINTR) continue;
			return -5; /* -EIO */
		}
		done += (size_t)n;
	}
	return 0;
}

static int fd_disk_flush(void *ctx) {
	struct fd_disk *d = (struct fd_disk *)ctx;
	if (d->ro) return 0;
	return fsync(d->fd) == 0 ? 0 : -5;
}

static int add_fd_disk(struct fd_disk *fd_disks, kw_w2c_blk_ops_t *blk_ops,
                       size_t *num_disks, int fd, int ro, int close_on_exit) {
	if (*num_disks >= KW_W2C_MAX_DISKS) {
		fprintf(stderr, "rekernel: too many disks (max %u)\n", KW_W2C_MAX_DISKS);
		return -1;
	}
	struct stat st;
	if (fstat(fd, &st) != 0) {
		perror("rekernel: fstat disk");
		return -1;
	}
	uint64_t size = (uint64_t)st.st_size & ~511ULL;
	size_t idx = (*num_disks)++;
	fd_disks[idx].fd = fd;
	fd_disks[idx].ro = ro;
	fd_disks[idx].close_on_exit = close_on_exit;

	memset(&blk_ops[idx], 0, sizeof(blk_ops[idx]));
	blk_ops[idx].ctx = &fd_disks[idx];
	blk_ops[idx].info.size = size;
	blk_ops[idx].info.flags = ro ? KW_W2C_BLK_F_RO : KW_W2C_BLK_F_FLUSH;
	blk_ops[idx].info.block_size = 512;
	blk_ops[idx].read = fd_disk_read;
	blk_ops[idx].write = fd_disk_write;
	blk_ops[idx].flush = fd_disk_flush;
	return 0;
}

static void append_cmdline(char *dst, size_t dst_sz, const char *s) {
	size_t cur = strlen(dst);
	if (cur + 2 >= dst_sz) return;
	if (cur > 0) dst[cur++] = ' ';
	snprintf(dst + cur, dst_sz - cur, "%s", s);
}

static void append_quoted_arg(char *dst, size_t dst_sz, const char *s) {
	int needs_quote = (*s == '\0');
	for (const char *p = s; *p; p++) {
		if (*p == ' ' || *p == '\t' || *p == '"' || *p == '\\') {
			needs_quote = 1;
			break;
		}
	}
	if (!needs_quote) {
		append_cmdline(dst, dst_sz, s);
		return;
	}
	size_t cur = strlen(dst);
	if (cur + 4 >= dst_sz) return;
	if (cur > 0) dst[cur++] = ' ';
	dst[cur++] = '"';
	for (const char *p = s; *p && cur + 3 < dst_sz; p++) {
		if (*p == '"' || *p == '\\') dst[cur++] = '\\';
		dst[cur++] = *p;
	}
	dst[cur++] = '"';
	dst[cur] = '\0';
}

static const char *host_basename(const char *p) {
	if (!p || !p[0]) return REKERNEL_BIN_NAME;
	const char *slash = strrchr(p, '/');
	return slash ? slash + 1 : p;
}

static int read_all_fd(int fd, uint8_t *buf, size_t len) {
	size_t done = 0;
	while (done < len) {
		ssize_t n = read(fd, buf + done, len - done);
		if (n < 0) {
			if (errno == EINTR) continue;
			return -1;
		}
		if (n == 0) return -1;
		done += (size_t)n;
	}
	return 0;
}

int main(int argc, char **argv) {
	size_t mem_mib = uk_embedded_mem_mib ? uk_embedded_mem_mib : 128;
	char cmdline[16384];
	snprintf(cmdline, sizeof(cmdline), "%s",
	         uk_embedded_cmdline[0] ? uk_embedded_cmdline : "console=hvc0 quiet");

	const char *argv0_base = host_basename(argc > 0 ? argv[0] : REKERNEL_BIN_NAME);
	int is_symlink_invoke = (strcmp(argv0_base, REKERNEL_BIN_NAME) != 0);

	/* Pass basename(argv[0]) to the guest via kw.argv0=<name> before `--`. */
	char argv0_tok[512];
	snprintf(argv0_tok, sizeof(argv0_tok), "kw.argv0=%s", argv0_base);
	append_quoted_arg(cmdline, sizeof(cmdline), argv0_tok);

	struct fd_disk fd_disks[KW_W2C_MAX_DISKS];
	kw_w2c_blk_ops_t blk_ops[KW_W2C_MAX_DISKS];
	size_t num_disks = 0;

	uint8_t *initrd_buf = NULL;
	size_t initrd_len = 0;
	int enable_sandbox = 0;
	int passthrough = is_symlink_invoke ? 1 : 0;
	int have_app_args = 0;
	char env_buf[4096];

	for (int i = 1; i < argc; i++) {
		if (!passthrough && strcmp(argv[i], "--") == 0) {
			passthrough = 1;
			continue;
		}
		if (!passthrough && strcmp(argv[i], "--mem") == 0 && i + 1 < argc) {
			mem_mib = (size_t)strtoul(argv[++i], NULL, 10);
			continue;
		}
		if (!passthrough && strcmp(argv[i], "--cmdline") == 0 && i + 1 < argc) {
			snprintf(cmdline, sizeof(cmdline), "%s", argv[++i]);
			append_quoted_arg(cmdline, sizeof(cmdline), argv0_tok);
			have_app_args = 0;
			continue;
		}
		if (!passthrough && strcmp(argv[i], "--initrd") == 0 && i + 1 < argc) {
			const char *p = argv[++i];
			int fd = open(p, O_RDONLY);
			if (fd < 0) { perror("rekernel: open initrd"); return 1; }
			struct stat st;
			if (fstat(fd, &st) != 0) { perror("rekernel: fstat initrd"); close(fd); return 1; }
			free(initrd_buf);
			initrd_len = (size_t)st.st_size;
			initrd_buf = (uint8_t *)malloc(initrd_len ? initrd_len : 1);
			if (!initrd_buf || read_all_fd(fd, initrd_buf, initrd_len) != 0) {
				perror("rekernel: read initrd");
				close(fd);
				return 1;
			}
			close(fd);
			continue;
		}
		if (!passthrough && strcmp(argv[i], "--disk") == 0 && i + 1 < argc) {
			const char *spec = argv[++i];
			size_t slen = strlen(spec);
			int ro = 0;
			char pathbuf[4096];
			if (slen > 3 && strcmp(spec + slen - 3, ":ro") == 0) {
				ro = 1;
				slen -= 3;
			}
			if (slen >= sizeof(pathbuf)) { fprintf(stderr, "rekernel: disk path too long\n"); return 1; }
			memcpy(pathbuf, spec, slen);
			pathbuf[slen] = '\0';
			int fd = open(pathbuf, ro ? O_RDONLY : O_RDWR);
			if (fd < 0) { perror("rekernel: open disk"); return 1; }
			if (add_fd_disk(fd_disks, blk_ops, &num_disks, fd, ro, 1) != 0) return 1;
			continue;
		}
		if (!passthrough && strcmp(argv[i], "--blk-fd") == 0 && i + 1 < argc) {
			const char *spec = argv[++i];
			char *end = NULL;
			int fd = (int)strtol(spec, &end, 10);
			int ro = (end && strcmp(end, ":ro") == 0);
			if (fd < 0 || add_fd_disk(fd_disks, blk_ops, &num_disks, fd, ro, 0) != 0) return 1;
			continue;
		}
		if (!passthrough && strcmp(argv[i], "--sandbox") == 0) {
			enable_sandbox = 1;
			continue;
		}
		if (!passthrough && strcmp(argv[i], "--env") == 0 && i + 1 < argc) {
			snprintf(env_buf, sizeof(env_buf), "kw.env.%s", argv[++i]);
			append_quoted_arg(cmdline, sizeof(cmdline), env_buf);
			continue;
		}
		/* Once the first subcommand / positional arg appears, pass all remaining flags to guest */
		passthrough = 1;
		if (!have_app_args) {
			if (!strstr(cmdline, " -- "))
				append_cmdline(cmdline, sizeof(cmdline), "--");
			have_app_args = 1;
		}
		append_quoted_arg(cmdline, sizeof(cmdline), argv[i]);
	}

	kw_w2c_config_t cfg;
	memset(&cfg, 0, sizeof(cfg));
	cfg.mem_mib = mem_mib;
	cfg.cmdline = cmdline;
	cfg.initrd = initrd_buf;
	cfg.initrd_len = initrd_len;
	cfg.disks = num_disks ? blk_ops : NULL;
	cfg.num_disks = num_disks;
	cfg.stdin_fd = STDIN_FILENO;

	kw_w2c_vm_t *vm = kw_w2c_create(&cfg);
	if (!vm) {
		fprintf(stderr, "rekernel: failed to create VM\n");
		free(initrd_buf);
		return 1;
	}
	if (enable_sandbox && kw_w2c_apply_sandbox() != 0) {
		perror("rekernel: kw_w2c_apply_sandbox");
		kw_w2c_destroy(vm);
		free(initrd_buf);
		return 1;
	}

	int rc = kw_w2c_run(vm);
	if (rc == KW_W2C_ERR_TRAP) {
		fprintf(stderr, "rekernel: guest trapped (code=%d)\n", kw_w2c_last_trap(vm));
		rc = 134;
	} else if (rc < 0) {
		rc = 1;
	}

	kw_w2c_destroy(vm);
	for (size_t i = 0; i < num_disks; i++) {
		if (fd_disks[i].close_on_exit) close(fd_disks[i].fd);
	}
	free(initrd_buf);
	return rc;
}
