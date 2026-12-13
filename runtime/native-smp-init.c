// SPDX-License-Identifier: MIT
// Copyright (C) 2026 rekernel contributors
//
// Generic native-SMP multicall init & POSIX shell/coreutils runtime.
// Linked into every `--mode fast` sealed collection with Cross-Kernel LTO.
//
// Dispatches to:
//   1. Compiled-in native C/bitcode multicall apps in `kw_uk_app_table[]`
//   2. Built-in native POSIX applets (sh, uname, cat, grep, echo, ls, mount,
//      umount, mkdir, rm, cp, stat, dd, nproc, sleep, env, pwd, head, tail,
//      wc, true, false, test/[, sync, poweroff)
//   3. Executable shell scripts on PATH inside the embedded initrd / mounted fs

#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <regex.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern long kw_uk_syscall(long nr, long a0, long a1, long a2,
			  long a3, long a4, long a5);
extern void __init_libc(char **envp, char *pn);
extern char **environ;

struct uk_app_entry {
	const char *name;
	int (*entry)(int argc, char **argv, char **envp);
};

/* Generated per-seal by src/native-smp.ts (weak defaults if standalone) */
extern const struct uk_app_entry kw_uk_app_table[];
extern const char *const rekernel_default_env[] __attribute__((weak));
extern const char *const rekernel_default_argv[] __attribute__((weak));

#define MAX_INIT_ENV 256

__attribute__((visibility("default")))
int kw_uk_run_app(int (*main_fn)(int, char **), int argc, char **argv, char **envp) {
	size_t block[MAX_INIT_ENV + 1 + 16];
	unsigned char rand_bytes[16];
	size_t i = 0;

	if (kw_uk_syscall(SYS_getrandom, (long)rand_bytes, sizeof(rand_bytes),
			  0, 0, 0, 0) != (long)sizeof(rand_bytes)) {
		for (size_t k = 0; k < sizeof(rand_bytes); k++)
			rand_bytes[k] = (unsigned char)(0xa5 ^ (k * 37));
	}
	if (envp) {
		while (envp[i] && i < MAX_INIT_ENV) {
			block[i] = (size_t)envp[i];
			i++;
		}
	}
	block[i++] = 0;
	block[i++] = AT_PAGESZ; block[i++] = 4096;
	block[i++] = AT_UID;    block[i++] = 0;
	block[i++] = AT_EUID;   block[i++] = 0;
	block[i++] = AT_GID;    block[i++] = 0;
	block[i++] = AT_EGID;   block[i++] = 0;
	block[i++] = AT_RANDOM; block[i++] = (size_t)rand_bytes;
	block[i++] = AT_NULL;   block[i++] = 0;

	char *prog = (argc > 0 && argv && argv[0]) ? argv[0] : "rekernel";
	__init_libc((char **)block, prog);
	int rc = main_fn(argc, argv);
	exit(rc);
}

/* ---- Forward declarations ---- */
static int dispatch_command(int argc, char **argv, int in_child);
static int run_sh_script(const char *script, int sh_argc, char **sh_argv);

static const char *base_name(const char *s) {
	const char *p = strrchr(s, '/');
	return p ? p + 1 : s;
}

/* ---- Built-in POSIX applets ---- */

static int app_uname(int argc, char **argv) {
	struct utsname u;
	if (uname(&u) != 0) { perror("uname"); return 1; }
	int f_s = 0, f_n = 0, f_r = 0, f_v = 0, f_m = 0, f_o = 0, any = 0;
	for (int i = 1; i < argc; i++) {
		if (argv[i][0] == '-') {
			for (const char *p = argv[i] + 1; *p; p++) {
				any = 1;
				if (*p == 'a') f_s = f_n = f_r = f_v = f_m = f_o = 1;
				else if (*p == 's') f_s = 1;
				else if (*p == 'n') f_n = 1;
				else if (*p == 'r') f_r = 1;
				else if (*p == 'v') f_v = 1;
				else if (*p == 'm') f_m = 1;
				else if (*p == 'o') f_o = 1;
			}
		}
	}
	if (!any) f_s = 1;
	int first = 1;
	const char *parts[6] = {
		f_s ? u.sysname : NULL,
		f_n ? u.nodename : NULL,
		f_r ? u.release : NULL,
		f_v ? u.version : NULL,
		f_m ? u.machine : NULL,
		f_o ? "Linux" : NULL,
	};
	for (int i = 0; i < 6; i++) {
		if (!parts[i]) continue;
		if (!first) putchar(' ');
		fputs(parts[i], stdout);
		first = 0;
	}
	putchar('\n');
	fflush(stdout);
	return 0;
}

static int app_echo(int argc, char **argv) {
	int no_nl = 0;
	int i = 1;
	if (i < argc && strcmp(argv[i], "-n") == 0) { no_nl = 1; i++; }
	for (; i < argc; i++) {
		if (i > (no_nl ? 2 : 1)) putchar(' ');
		fputs(argv[i], stdout);
	}
	if (!no_nl) putchar('\n');
	fflush(stdout);
	return 0;
}

static int cat_fd(int fd) {
	char buf[8192];
	ssize_t n;
	while ((n = read(fd, buf, sizeof(buf))) > 0) {
		ssize_t off = 0;
		while (off < n) {
			ssize_t w = write(STDOUT_FILENO, buf + off, (size_t)(n - off));
			if (w <= 0) return 1;
			off += w;
		}
	}
	return n < 0 ? 1 : 0;
}

static int app_cat(int argc, char **argv) {
	fflush(stdout);
	if (argc <= 1) return cat_fd(STDIN_FILENO);
	int rc = 0;
	for (int i = 1; i < argc; i++) {
		if (strcmp(argv[i], "-") == 0) {
			rc |= cat_fd(STDIN_FILENO);
		} else {
			int fd = open(argv[i], O_RDONLY);
			if (fd < 0) { perror(argv[i]); rc = 1; continue; }
			rc |= cat_fd(fd);
			close(fd);
		}
	}
	return rc;
}

static int grep_stream(FILE *fp, regex_t *re, const char *fname, int multi,
		       int invert, int quiet, int count_only, int line_num) {
	char line[8192];
	int matched = 0, lno = 0;
	while (fgets(line, sizeof(line), fp)) {
		lno++;
		size_t len = strlen(line);
		int had_nl = (len > 0 && line[len - 1] == '\n');
		if (had_nl) line[len - 1] = '\0';
		int m = (regexec(re, line, 0, NULL, 0) == 0);
		if (invert) m = !m;
		if (m) {
			matched++;
			if (quiet) return 0;
			if (!count_only) {
				if (multi && fname) printf("%s:", fname);
				if (line_num) printf("%d:", lno);
				fputs(line, stdout);
				putchar('\n');
			}
		}
	}
	if (count_only && !quiet) {
		if (multi && fname) printf("%s:", fname);
		printf("%d\n", matched);
	}
	fflush(stdout);
	return matched > 0 ? 0 : 1;
}

static int app_grep(int argc, char **argv) {
	int flags = REG_NOSUB;
	int invert = 0, quiet = 0, count_only = 0, line_num = 0;
	const char *pattern = NULL;
	int i = 1;
	for (; i < argc && argv[i][0] == '-' && argv[i][1] != '\0'; i++) {
		if (strcmp(argv[i], "--") == 0) { i++; break; }
		for (const char *p = argv[i] + 1; *p; p++) {
			if (*p == 'E') flags |= REG_EXTENDED;
			else if (*p == 'i') flags |= REG_ICASE;
			else if (*p == 'v') invert = 1;
			else if (*p == 'q') quiet = 1;
			else if (*p == 'c') count_only = 1;
			else if (*p == 'n') line_num = 1;
			else if (*p == 'e' && i + 1 < argc) { pattern = argv[++i]; break; }
		}
	}
	if (!pattern) {
		if (i >= argc) { fprintf(stderr, "grep: missing pattern\n"); return 2; }
		pattern = argv[i++];
	}
	regex_t re;
	if (regcomp(&re, pattern, flags) != 0) {
		fprintf(stderr, "grep: invalid regex: %s\n", pattern);
		return 2;
	}
	int rc = 1;
	if (i >= argc) {
		rc = grep_stream(stdin, &re, NULL, 0, invert, quiet, count_only, line_num);
	} else {
		int multi = (argc - i) > 1;
		for (; i < argc; i++) {
			FILE *fp = fopen(argv[i], "r");
			if (!fp) { perror(argv[i]); continue; }
			if (grep_stream(fp, &re, argv[i], multi, invert, quiet, count_only, line_num) == 0)
				rc = 0;
			fclose(fp);
			if (quiet && rc == 0) break;
		}
	}
	regfree(&re);
	return rc;
}

static int app_ls(int argc, char **argv) {
	int show_all = 0, long_fmt = 0;
	int i = 1;
	for (; i < argc && argv[i][0] == '-' && argv[i][1] != '\0'; i++) {
		for (const char *p = argv[i] + 1; *p; p++) {
			if (*p == 'a') show_all = 1;
			else if (*p == 'l') long_fmt = 1;
		}
	}
	const char *def_target = ".";
	int ntargets = (i < argc) ? (argc - i) : 1;
	for (int t = 0; t < ntargets; t++) {
		const char *path = (i < argc) ? argv[i + t] : def_target;
		struct stat st;
		if (lstat(path, &st) != 0) { perror(path); return 1; }
		if (!S_ISDIR(st.st_mode)) {
			if (long_fmt) printf("%06o %8lld %s\n", (unsigned)(st.st_mode & 07777), (long long)st.st_size, path);
			else printf("%s\n", path);
			continue;
		}
		if (ntargets > 1) printf("%s:\n", path);
		DIR *d = opendir(path);
		if (!d) { perror(path); return 1; }
		struct dirent *de;
		while ((de = readdir(d)) != NULL) {
			if (!show_all && de->d_name[0] == '.') continue;
			if (long_fmt) {
				char full[1024];
				snprintf(full, sizeof(full), "%s/%s", path, de->d_name);
				struct stat es;
				if (lstat(full, &es) == 0) {
					char type = S_ISDIR(es.st_mode) ? 'd' : S_ISLNK(es.st_mode) ? 'l' : '-';
					printf("%c%04o %8lld %s\n", type, (unsigned)(es.st_mode & 07777),
					       (long long)es.st_size, de->d_name);
				} else {
					printf("%s\n", de->d_name);
				}
			} else {
				printf("%s\n", de->d_name);
			}
		}
		closedir(d);
	}
	fflush(stdout);
	return 0;
}

static int app_mount(int argc, char **argv) {
	const char *fstype = NULL, *opts = NULL;
	unsigned long flags = 0;
	int i = 1;
	while (i < argc && argv[i][0] == '-') {
		if (strcmp(argv[i], "-t") == 0 && i + 1 < argc) fstype = argv[++i];
		else if (strcmp(argv[i], "-o") == 0 && i + 1 < argc) {
			opts = argv[++i];
			if (strstr(opts, "ro")) flags |= MS_RDONLY;
		}
		else if (strcmp(argv[i], "-r") == 0) flags |= MS_RDONLY;
		i++;
	}
	if (i + 1 >= argc) {
		int fd = open("/proc/mounts", O_RDONLY);
		if (fd >= 0) { cat_fd(fd); close(fd); }
		return 0;
	}
	const char *src = argv[i];
	const char *tgt = argv[i + 1];
	if (mount(src, tgt, fstype, flags, opts) != 0) {
		perror("mount");
		return 1;
	}
	return 0;
}

static int app_umount(int argc, char **argv) {
	if (argc < 2) return 1;
	if (umount2(argv[1], 0) != 0) { perror("umount"); return 1; }
	return 0;
}

static int mkdir_p(const char *path, mode_t mode) {
	char tmp[1024];
	snprintf(tmp, sizeof(tmp), "%s", path);
	for (char *p = tmp + 1; *p; p++) {
		if (*p == '/') {
			*p = '\0';
			mkdir(tmp, mode);
			*p = '/';
		}
	}
	return (mkdir(tmp, mode) == 0 || errno == EEXIST) ? 0 : -1;
}

static int app_mkdir(int argc, char **argv) {
	int parents = 0, i = 1;
	if (i < argc && strcmp(argv[i], "-p") == 0) { parents = 1; i++; }
	int rc = 0;
	for (; i < argc; i++) {
		int r = parents ? mkdir_p(argv[i], 0755) : mkdir(argv[i], 0755);
		if (r != 0 && !(parents && errno == EEXIST)) { perror(argv[i]); rc = 1; }
	}
	return rc;
}

static int app_rm(int argc, char **argv) {
	int force = 0, i = 1;
	for (; i < argc && argv[i][0] == '-'; i++) {
		if (strchr(argv[i], 'f')) force = 1;
	}
	int rc = 0;
	for (; i < argc; i++) {
		if (unlink(argv[i]) != 0 && rmdir(argv[i]) != 0 && !force) {
			perror(argv[i]);
			rc = 1;
		}
	}
	return rc;
}

static int app_cp(int argc, char **argv) {
	if (argc < 3) return 1;
	int in = open(argv[1], O_RDONLY);
	if (in < 0) { perror(argv[1]); return 1; }
	int out = open(argv[2], O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (out < 0) { perror(argv[2]); close(in); return 1; }
	char buf[8192];
	ssize_t n;
	while ((n = read(in, buf, sizeof(buf))) > 0) {
		if (write(out, buf, (size_t)n) != n) { perror("write"); close(in); close(out); return 1; }
	}
	close(in);
	close(out);
	return 0;
}

static int app_nproc(int argc, char **argv) {
	(void)argc; (void)argv;
	int count = 0;
	FILE *fp = fopen("/sys/devices/system/cpu/online", "r");
	if (fp) {
		char buf[256] = {0};
		if (fgets(buf, sizeof(buf), fp)) {
			char *p = buf;
			while (*p) {
				while (*p && !isdigit((unsigned char)*p)) p++;
				if (!*p) break;
				int a = (int)strtol(p, &p, 10);
				if (*p == '-') {
					p++;
					int b = (int)strtol(p, &p, 10);
					count += (b - a + 1);
				} else {
					count += 1;
				}
			}
		}
		fclose(fp);
	}
	if (count <= 0) {
		long sc = sysconf(_SC_NPROCESSORS_ONLN);
		count = sc > 0 ? (int)sc : 1;
	}
	printf("%d\n", count);
	fflush(stdout);
	return 0;
}

static int app_sleep(int argc, char **argv) {
	if (argc < 2) return 0;
	double secs = strtod(argv[1], NULL);
	if (secs <= 0) return 0;
	struct timespec ts;
	ts.tv_sec = (time_t)secs;
	ts.tv_nsec = (long)((secs - (double)ts.tv_sec) * 1e9);
	nanosleep(&ts, NULL);
	return 0;
}

static int app_pwd(int argc, char **argv) {
	(void)argc; (void)argv;
	char buf[1024];
	if (getcwd(buf, sizeof(buf))) {
		puts(buf);
		fflush(stdout);
		return 0;
	}
	return 1;
}

static int app_env(int argc, char **argv) {
	(void)argc; (void)argv;
	for (char **e = environ; e && *e; e++)
		puts(*e);
	fflush(stdout);
	return 0;
}

static int app_wc(int argc, char **argv) {
	int only_l = 0, i = 1;
	if (i < argc && strcmp(argv[i], "-l") == 0) { only_l = 1; i++; }
	FILE *fp = (i < argc) ? fopen(argv[i], "r") : stdin;
	if (!fp) { perror(argv[i]); return 1; }
	long lines = 0, words = 0, bytes = 0;
	int in_w = 0, c;
	while ((c = fgetc(fp)) != EOF) {
		bytes++;
		if (c == '\n') lines++;
		if (isspace(c)) in_w = 0;
		else if (!in_w) { in_w = 1; words++; }
	}
	if (fp != stdin) fclose(fp);
	if (only_l) printf("%ld\n", lines);
	else printf("%ld %ld %ld\n", lines, words, bytes);
	fflush(stdout);
	return 0;
}

static int app_head(int argc, char **argv) {
	int limit = 10, i = 1;
	if (i + 1 < argc && strcmp(argv[i], "-n") == 0) { limit = atoi(argv[i + 1]); i += 2; }
	FILE *fp = (i < argc) ? fopen(argv[i], "r") : stdin;
	if (!fp) { perror(argv[i]); return 1; }
	char line[8192];
	for (int n = 0; n < limit && fgets(line, sizeof(line), fp); n++)
		fputs(line, stdout);
	if (fp != stdin) fclose(fp);
	fflush(stdout);
	return 0;
}

static int app_test(int argc, char **argv) {
	int end = argc;
	if (strcmp(base_name(argv[0]), "[") == 0 && end > 1 && strcmp(argv[end - 1], "]") == 0)
		end--;
	int n = end - 1;
	if (n <= 0) return 1;
	if (n == 1) return argv[1][0] ? 0 : 1;
	if (n == 2) {
		struct stat st;
		if (strcmp(argv[1], "-z") == 0) return argv[2][0] == '\0' ? 0 : 1;
		if (strcmp(argv[1], "-n") == 0) return argv[2][0] != '\0' ? 0 : 1;
		if (strcmp(argv[1], "-e") == 0) return stat(argv[2], &st) == 0 ? 0 : 1;
		if (strcmp(argv[1], "-f") == 0) return (stat(argv[2], &st) == 0 && S_ISREG(st.st_mode)) ? 0 : 1;
		if (strcmp(argv[1], "-d") == 0) return (stat(argv[2], &st) == 0 && S_ISDIR(st.st_mode)) ? 0 : 1;
		if (strcmp(argv[1], "!") == 0) return argv[2][0] == '\0' ? 0 : 1;
	}
	if (n == 3) {
		if (strcmp(argv[2], "=") == 0 || strcmp(argv[2], "==") == 0) return strcmp(argv[1], argv[3]) == 0 ? 0 : 1;
		if (strcmp(argv[2], "!=") == 0) return strcmp(argv[1], argv[3]) != 0 ? 0 : 1;
		long a = strtol(argv[1], NULL, 10), b = strtol(argv[3], NULL, 10);
		if (strcmp(argv[2], "-eq") == 0) return a == b ? 0 : 1;
		if (strcmp(argv[2], "-ne") == 0) return a != b ? 0 : 1;
		if (strcmp(argv[2], "-gt") == 0) return a > b ? 0 : 1;
		if (strcmp(argv[2], "-ge") == 0) return a >= b ? 0 : 1;
		if (strcmp(argv[2], "-lt") == 0) return a < b ? 0 : 1;
		if (strcmp(argv[2], "-le") == 0) return a <= b ? 0 : 1;
	}
	return 1;
}

static int app_stat(int argc, char **argv) {
	int rc = 0;
	for (int i = 1; i < argc; i++) {
		struct stat st;
		if (stat(argv[i], &st) != 0) { perror(argv[i]); rc = 1; continue; }
		printf("  File: %s\n  Size: %lld\tMode: %04o\n",
		       argv[i], (long long)st.st_size, (unsigned)(st.st_mode & 07777));
	}
	fflush(stdout);
	return rc;
}

static int app_dd(int argc, char **argv) {
	const char *ifp = NULL, *ofp = NULL;
	size_t bs = 512, count = (size_t)-1;
	for (int i = 1; i < argc; i++) {
		if (strncmp(argv[i], "if=", 3) == 0) ifp = argv[i] + 3;
		else if (strncmp(argv[i], "of=", 3) == 0) ofp = argv[i] + 3;
		else if (strncmp(argv[i], "bs=", 3) == 0) bs = (size_t)strtoull(argv[i] + 3, NULL, 10);
		else if (strncmp(argv[i], "count=", 6) == 0) count = (size_t)strtoull(argv[i] + 6, NULL, 10);
	}
	int in = ifp ? open(ifp, O_RDONLY) : STDIN_FILENO;
	if (in < 0) { perror(ifp); return 1; }
	int out = ofp ? open(ofp, O_WRONLY | O_CREAT | O_TRUNC, 0644) : STDOUT_FILENO;
	if (out < 0) { perror(ofp); if (ifp) close(in); return 1; }
	char *buf = malloc(bs ? bs : 512);
	if (!buf) return 1;
	for (size_t n = 0; n < count; n++) {
		ssize_t r = read(in, buf, bs);
		if (r <= 0) break;
		if (write(out, buf, (size_t)r) != r) { perror("dd write"); break; }
	}
	free(buf);
	if (ifp) close(in);
	if (ofp) close(out);
	return 0;
}

static int app_sync(int argc, char **argv) { (void)argc; (void)argv; sync(); return 0; }
static int app_true(int argc, char **argv) { (void)argc; (void)argv; return 0; }
static int app_false(int argc, char **argv) { (void)argc; (void)argv; return 1; }
static int app_poweroff(int argc, char **argv) { (void)argc; (void)argv; sync(); _exit(0); }

/* ---- Native POSIX subset shell (real fork, pipe, dup2, waitpid, $(), vars) ---- */

struct sh_ctx {
	int argc;
	char **argv;
	int last_status;
	int should_exit;
	int exit_code;
};

static int eval_sh_list(struct sh_ctx *ctx, const char *src);

static char *sh_capture_cmd(struct sh_ctx *ctx, const char *cmd) {
	int pfd[2];
	if (pipe(pfd) != 0) return strdup("");
	fflush(stdout);
	pid_t pid = fork();
	if (pid == 0) {
		close(pfd[0]);
		dup2(pfd[1], STDOUT_FILENO);
		close(pfd[1]);
		int rc = eval_sh_list(ctx, cmd);
		fflush(stdout);
		_exit(rc & 0xff);
	}
	close(pfd[1]);
	size_t cap = 4096, len = 0;
	char *out = malloc(cap);
	if (!out) { close(pfd[0]); waitpid(pid, NULL, 0); return strdup(""); }
	ssize_t n;
	while ((n = read(pfd[0], out + len, cap - len - 1)) > 0) {
		len += (size_t)n;
		if (len + 64 >= cap) {
			cap *= 2;
			char *nb = realloc(out, cap);
			if (!nb) break;
			out = nb;
		}
	}
	close(pfd[0]);
	int st = 0;
	if (pid > 0) waitpid(pid, &st, 0);
	while (len > 0 && (out[len - 1] == '\n' || out[len - 1] == '\r')) len--;
	out[len] = '\0';
	return out;
}

static void sb_append(char **buf, size_t *len, size_t *cap, const char *s, size_t n) {
	if (*len + n + 1 >= *cap) {
		while (*len + n + 1 >= *cap) *cap = (*cap ? *cap * 2 : 128);
		*buf = realloc(*buf, *cap);
	}
	memcpy(*buf + *len, s, n);
	*len += n;
	(*buf)[*len] = '\0';
}

static char *sh_expand_word(struct sh_ctx *ctx, const char *raw) {
	char *out = malloc(128);
	size_t len = 0, cap = 128;
	out[0] = '\0';
	int in_sq = 0, in_dq = 0;

	for (size_t i = 0; raw[i]; i++) {
		char c = raw[i];
		if (c == '\'' && !in_dq) { in_sq = !in_sq; continue; }
		if (c == '"' && !in_sq) { in_dq = !in_dq; continue; }
		if (c == '\\' && !in_sq && raw[i + 1]) {
			sb_append(&out, &len, &cap, &raw[++i], 1);
			continue;
		}
		if (c == '$' && !in_sq) {
			if (raw[i + 1] == '(') {
				int depth = 1;
				size_t start = i + 2, j = start;
				while (raw[j] && depth > 0) {
					if (raw[j] == '(') depth++;
					else if (raw[j] == ')') depth--;
					if (depth > 0) j++;
				}
				char *sub = strndup(raw + start, j - start);
				char *val = sh_capture_cmd(ctx, sub);
				sb_append(&out, &len, &cap, val, strlen(val));
				free(val);
				free(sub);
				i = raw[j] ? j : j - 1;
				continue;
			}
			if (raw[i + 1] == '{') {
				size_t start = i + 2, j = start;
				while (raw[j] && raw[j] != '}') j++;
				char *expr = strndup(raw + start, j - start);
				char *colon = strstr(expr, ":-");
				const char *def = NULL;
				if (colon) { *colon = '\0'; def = colon + 2; }
				const char *val = NULL;
				if (isdigit((unsigned char)expr[0]) && expr[1] == '\0') {
					int idx = expr[0] - '0';
					if (idx < ctx->argc) val = ctx->argv[idx];
				} else if (strcmp(expr, "?") == 0) {
					char nb[16]; snprintf(nb, sizeof(nb), "%d", ctx->last_status);
					sb_append(&out, &len, &cap, nb, strlen(nb));
					free(expr);
					i = raw[j] ? j : j - 1;
					continue;
				} else {
					val = getenv(expr);
				}
				if (val && val[0]) sb_append(&out, &len, &cap, val, strlen(val));
				else if (def) {
					char *edef = sh_expand_word(ctx, def);
					sb_append(&out, &len, &cap, edef, strlen(edef));
					free(edef);
				}
				free(expr);
				i = raw[j] ? j : j - 1;
				continue;
			}
			if (raw[i + 1] == '?') {
				char nb[16]; snprintf(nb, sizeof(nb), "%d", ctx->last_status);
				sb_append(&out, &len, &cap, nb, strlen(nb));
				i++;
				continue;
			}
			if (raw[i + 1] == '#') {
				char nb[16]; snprintf(nb, sizeof(nb), "%d", ctx->argc > 0 ? ctx->argc - 1 : 0);
				sb_append(&out, &len, &cap, nb, strlen(nb));
				i++;
				continue;
			}
			if (raw[i + 1] == '$') {
				char nb[16]; snprintf(nb, sizeof(nb), "%d", (int)getpid());
				sb_append(&out, &len, &cap, nb, strlen(nb));
				i++;
				continue;
			}
			if (isdigit((unsigned char)raw[i + 1])) {
				int idx = raw[++i] - '0';
				if (idx < ctx->argc && ctx->argv[idx])
					sb_append(&out, &len, &cap, ctx->argv[idx], strlen(ctx->argv[idx]));
				continue;
			}
			if (isalpha((unsigned char)raw[i + 1]) || raw[i + 1] == '_') {
				size_t start = i + 1, j = start;
				while (isalnum((unsigned char)raw[j]) || raw[j] == '_') j++;
				char *name = strndup(raw + start, j - start);
				const char *val = getenv(name);
				if (val) sb_append(&out, &len, &cap, val, strlen(val));
				free(name);
				i = j - 1;
				continue;
			}
		}
		sb_append(&out, &len, &cap, &c, 1);
	}
	return out;
}

static int run_simple_cmd(struct sh_ctx *ctx, const char *seg, int in_child) {
	/* Tokenize preserving quotes and $(...) */
	char *raw_toks[128];
	int nraw = 0;
	const char *p = seg;
	while (*p && nraw < 127) {
		while (*p == ' ' || *p == '\t') p++;
		if (!*p || *p == '#') break;
		const char *start = p;
		int in_sq = 0, in_dq = 0, paren = 0;
		while (*p) {
			if (*p == '\'' && !in_dq) in_sq = !in_sq;
			else if (*p == '"' && !in_sq) in_dq = !in_dq;
			else if (*p == '\\' && !in_sq && p[1]) { p += 2; continue; }
			else if (!in_sq && *p == '$' && p[1] == '(') { paren++; p += 2; continue; }
			else if (!in_sq && paren > 0 && *p == '(') paren++;
			else if (!in_sq && paren > 0 && *p == ')') paren--;
			else if (!in_sq && !in_dq && paren == 0 && (*p == ' ' || *p == '\t')) break;
			p++;
		}
		raw_toks[nraw++] = strndup(start, (size_t)(p - start));
	}
	if (nraw == 0) return 0;

	/* Expand tokens and handle redirections (>, >>, <, 2>&1) */
	char *argv[128];
	int argc = 0;
	const char *redir_out = NULL, *redir_in = NULL;
	int redir_append = 0, redir_err_to_out = 0;

	for (int i = 0; i < nraw; i++) {
		if (strcmp(raw_toks[i], "2>&1") == 0) { redir_err_to_out = 1; continue; }
		if (strcmp(raw_toks[i], ">") == 0 && i + 1 < nraw) {
			redir_out = sh_expand_word(ctx, raw_toks[++i]); redir_append = 0; continue;
		}
		if (strcmp(raw_toks[i], ">>") == 0 && i + 1 < nraw) {
			redir_out = sh_expand_word(ctx, raw_toks[++i]); redir_append = 1; continue;
		}
		if (strcmp(raw_toks[i], "<") == 0 && i + 1 < nraw) {
			redir_in = sh_expand_word(ctx, raw_toks[++i]); continue;
		}
		/* Handle "$@" expansion */
		if (strcmp(raw_toks[i], "\"$@\"") == 0 || strcmp(raw_toks[i], "$@") == 0) {
			for (int k = 1; k < ctx->argc && argc < 127; k++)
				argv[argc++] = strdup(ctx->argv[k]);
			continue;
		}
		argv[argc++] = sh_expand_word(ctx, raw_toks[i]);
	}
	for (int i = 0; i < nraw; i++) free(raw_toks[i]);
	argv[argc] = NULL;

	int rc = 0;
	if (argc == 0) goto cleanup;

	/* Leading VAR=VAL assignment */
	if (argc == 1 && strchr(argv[0], '=') && isalpha((unsigned char)argv[0][0])) {
		char *eq = strchr(argv[0], '=');
		*eq = '\0';
		setenv(argv[0], eq + 1, 1);
		goto cleanup;
	}
	if (strcmp(argv[0], "export") == 0) {
		for (int i = 1; i < argc; i++) {
			char *eq = strchr(argv[i], '=');
			if (eq) { *eq = '\0'; setenv(argv[i], eq + 1, 1); }
		}
		goto cleanup;
	}
	if (strcmp(argv[0], "cd") == 0) {
		if (chdir(argc > 1 ? argv[1] : "/") != 0) { perror("cd"); rc = 1; }
		goto cleanup;
	}
	if (strcmp(argv[0], "exit") == 0) {
		ctx->should_exit = 1;
		ctx->exit_code = argc > 1 ? atoi(argv[1]) : ctx->last_status;
		rc = ctx->exit_code;
		goto cleanup;
	}
	if (strcmp(argv[0], "wait") == 0) {
		int st;
		while (waitpid(-1, &st, 0) > 0) {}
		goto cleanup;
	}

	int saved_out = -1, saved_in = -1, saved_err = -1;
	if (redir_out) {
		fflush(stdout);
		saved_out = dup(STDOUT_FILENO);
		int fd = open(redir_out, O_WRONLY | O_CREAT | (redir_append ? O_APPEND : O_TRUNC), 0644);
		if (fd < 0) { perror(redir_out); rc = 1; goto restore_fd; }
		dup2(fd, STDOUT_FILENO);
		close(fd);
	}
	if (redir_in) {
		saved_in = dup(STDIN_FILENO);
		int fd = open(redir_in, O_RDONLY);
		if (fd < 0) { perror(redir_in); rc = 1; goto restore_fd; }
		dup2(fd, STDIN_FILENO);
		close(fd);
	}
	if (redir_err_to_out) {
		fflush(stderr);
		saved_err = dup(STDERR_FILENO);
		dup2(STDOUT_FILENO, STDERR_FILENO);
	}

	rc = dispatch_command(argc, argv, in_child);

restore_fd:
	fflush(stdout);
	fflush(stderr);
	if (saved_err >= 0) { dup2(saved_err, STDERR_FILENO); close(saved_err); }
	if (saved_out >= 0) { dup2(saved_out, STDOUT_FILENO); close(saved_out); }
	if (saved_in >= 0)  { dup2(saved_in, STDIN_FILENO); close(saved_in); }

cleanup:
	free((void *)redir_out);
	free((void *)redir_in);
	for (int i = 0; i < argc; i++) free(argv[i]);
	ctx->last_status = rc;
	return rc;
}

static int run_pipeline(struct sh_ctx *ctx, const char *line, int background) {
	/* Split on single '|' outside quotes and $(...) */
	char *stages[32];
	int nstages = 0;
	const char *p = line, *start = line;
	int in_sq = 0, in_dq = 0, paren = 0;
	while (*p && nstages < 31) {
		if (*p == '\'' && !in_dq) in_sq = !in_sq;
		else if (*p == '"' && !in_sq) in_dq = !in_dq;
		else if (*p == '\\' && !in_sq && p[1]) { p += 2; continue; }
		else if (!in_sq && *p == '$' && p[1] == '(') { paren++; p += 2; continue; }
		else if (!in_sq && paren > 0 && *p == '(') paren++;
		else if (!in_sq && paren > 0 && *p == ')') paren--;
		else if (!in_sq && !in_dq && paren == 0 && *p == '|' && p[1] != '|') {
			stages[nstages++] = strndup(start, (size_t)(p - start));
			start = p + 1;
		}
		p++;
	}
	stages[nstages++] = strdup(start);

	int rc = 0;
	if (nstages == 1 && !background) {
		rc = run_simple_cmd(ctx, stages[0], 0);
	} else {
		pid_t pids[32];
		int prev_rd = -1;
		for (int i = 0; i < nstages; i++) {
			int pfd[2] = { -1, -1 };
			if (i + 1 < nstages && pipe(pfd) != 0) { perror("pipe"); break; }
			fflush(stdout);
			fflush(stderr);
			pid_t pid = fork();
			if (pid == 0) {
				if (prev_rd >= 0) { dup2(prev_rd, STDIN_FILENO); close(prev_rd); }
				if (pfd[1] >= 0) { dup2(pfd[1], STDOUT_FILENO); close(pfd[1]); }
				if (pfd[0] >= 0) close(pfd[0]);
				int crc = run_simple_cmd(ctx, stages[i], 1);
				fflush(stdout);
				fflush(stderr);
				_exit(crc & 0xff);
			}
			pids[i] = pid;
			if (prev_rd >= 0) close(prev_rd);
			if (pfd[1] >= 0) close(pfd[1]);
			prev_rd = pfd[0];
		}
		if (prev_rd >= 0) close(prev_rd);
		if (!background) {
			for (int i = 0; i < nstages; i++) {
				int st = 0;
				if (pids[i] > 0) waitpid(pids[i], &st, 0);
				if (i == nstages - 1) rc = WIFEXITED(st) ? WEXITSTATUS(st) : 1;
			}
		}
	}
	for (int i = 0; i < nstages; i++) free(stages[i]);
	ctx->last_status = rc;
	return rc;
}

static int eval_sh_list(struct sh_ctx *ctx, const char *src) {
	/* Split into statements separated by ';', '\n', '&&', '||', '&' outside quotes/parens */
	const char *p = src;
	int rc = 0;
	while (*p && !ctx->should_exit) {
		while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r' || *p == ';') p++;
		if (!*p) break;
		if (*p == '#') {
			while (*p && *p != '\n') p++;
			continue;
		}
		const char *start = p;
		int in_sq = 0, in_dq = 0, paren = 0;
		int sep_kind = 0; /* 0=end, 1=seq, 2=and, 3=or, 4=bg */
		while (*p) {
			if (*p == '\'' && !in_dq) in_sq = !in_sq;
			else if (*p == '"' && !in_sq) in_dq = !in_dq;
			else if (*p == '\\' && !in_sq && p[1]) { p += 2; continue; }
			else if (!in_sq && *p == '$' && p[1] == '(') { paren++; p += 2; continue; }
			else if (!in_sq && paren > 0 && *p == '(') paren++;
			else if (!in_sq && paren > 0 && *p == ')') paren--;
			else if (!in_sq && !in_dq && paren == 0) {
				if (*p == '&' && p[1] == '&') { sep_kind = 2; break; }
				if (*p == '|' && p[1] == '|') { sep_kind = 3; break; }
				if (*p == '&') { sep_kind = 4; break; }
				if (*p == ';' || *p == '\n') { sep_kind = 1; break; }
			}
			p++;
		}
		char *stmt = strndup(start, (size_t)(p - start));
		if (sep_kind == 2 || sep_kind == 3) p += 2;
		else if (sep_kind == 1 || sep_kind == 4) p += 1;

		rc = run_pipeline(ctx, stmt, sep_kind == 4);
		free(stmt);

		if (sep_kind == 2 && rc != 0) {
			/* Skip next statement on failed && */
			while (*p && *p != ';' && *p != '\n') p++;
		} else if (sep_kind == 3 && rc == 0) {
			/* Skip next statement on succeeded || */
			while (*p && *p != ';' && *p != '\n') p++;
		}
	}
	return rc;
}

static int run_sh_script(const char *script, int sh_argc, char **sh_argv) {
	struct sh_ctx ctx;
	memset(&ctx, 0, sizeof(ctx));
	ctx.argc = sh_argc;
	ctx.argv = sh_argv;
	int rc = eval_sh_list(&ctx, script);
	return ctx.should_exit ? ctx.exit_code : rc;
}

static int app_sh(int argc, char **argv) {
	if (argc >= 3 && strcmp(argv[1], "-c") == 0) {
		char *sh_argv[128];
		int sh_argc = 0;
		sh_argv[sh_argc++] = (argc >= 4) ? argv[3] : argv[0];
		for (int i = 4; i < argc && sh_argc < 127; i++)
			sh_argv[sh_argc++] = argv[i];
		sh_argv[sh_argc] = NULL;
		return run_sh_script(argv[2], sh_argc, sh_argv);
	}
	if (argc >= 2) {
		int fd = open(argv[1], O_RDONLY);
		if (fd < 0) { perror(argv[1]); return 127; }
		struct stat st;
		if (fstat(fd, &st) != 0) { perror(argv[1]); close(fd); return 127; }
		size_t sz = (size_t)st.st_size;
		char *buf = malloc(sz + 1);
		if (!buf) { close(fd); return 1; }
		ssize_t n = read(fd, buf, sz);
		close(fd);
		if (n < 0) { free(buf); return 1; }
		buf[n] = '\0';
		int rc = run_sh_script(buf, argc - 1, argv + 1);
		free(buf);
		return rc;
	}
	/* Read commands from stdin */
	char line[4096];
	int rc = 0;
	while (fgets(line, sizeof(line), stdin))
		rc = run_sh_script(line, argc, argv);
	return rc;
}

static int find_script_on_path(const char *cmd, char *out, size_t out_sz) {
	if (strchr(cmd, '/')) {
		struct stat st;
		if (stat(cmd, &st) == 0 && S_ISREG(st.st_mode)) {
			snprintf(out, out_sz, "%s", cmd);
			return 1;
		}
		return 0;
	}
	const char *path_env = getenv("PATH");
	if (!path_env) path_env = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
	char *copy = strdup(path_env);
	char *save = NULL;
	for (char *dir = strtok_r(copy, ":", &save); dir; dir = strtok_r(NULL, ":", &save)) {
		snprintf(out, out_sz, "%s/%s", dir, cmd);
		struct stat st;
		if (stat(out, &st) == 0 && S_ISREG(st.st_mode)) {
			free(copy);
			return 1;
		}
	}
	free(copy);
	return 0;
}

static int dispatch_command(int argc, char **argv, int in_child) {
	if (argc <= 0 || !argv[0]) return 0;
	const char *cmd = argv[0];
	const char *base = base_name(cmd);

	/* 1. Compiled-in native multicall apps (kw_uk_app_table[]) */
	for (int i = 0; kw_uk_app_table[i].name; i++) {
		if (strcmp(kw_uk_app_table[i].name, cmd) == 0 ||
		    strcmp(kw_uk_app_table[i].name, base) == 0) {
			if (in_child) {
				execve(kw_uk_app_table[i].name, argv, environ);
				_exit(127);
			}
			pid_t pid = fork();
			if (pid == 0) {
				execve(kw_uk_app_table[i].name, argv, environ);
				_exit(127);
			}
			if (pid < 0) { perror("fork"); return 126; }
			int st = 0;
			waitpid(pid, &st, 0);
			if (WIFEXITED(st)) return WEXITSTATUS(st);
			if (WIFSIGNALED(st)) return 128 + WTERMSIG(st);
			return 1;
		}
	}

	/* 2. Built-in native POSIX applets */
	if (strcmp(base, "sh") == 0)       return app_sh(argc, argv);
	if (strcmp(base, "uname") == 0)    return app_uname(argc, argv);
	if (strcmp(base, "echo") == 0)     return app_echo(argc, argv);
	if (strcmp(base, "cat") == 0)      return app_cat(argc, argv);
	if (strcmp(base, "grep") == 0)     return app_grep(argc, argv);
	if (strcmp(base, "ls") == 0)       return app_ls(argc, argv);
	if (strcmp(base, "mount") == 0)    return app_mount(argc, argv);
	if (strcmp(base, "umount") == 0)   return app_umount(argc, argv);
	if (strcmp(base, "mkdir") == 0)    return app_mkdir(argc, argv);
	if (strcmp(base, "rm") == 0)       return app_rm(argc, argv);
	if (strcmp(base, "cp") == 0)       return app_cp(argc, argv);
	if (strcmp(base, "nproc") == 0)    return app_nproc(argc, argv);
	if (strcmp(base, "sleep") == 0)    return app_sleep(argc, argv);
	if (strcmp(base, "pwd") == 0)      return app_pwd(argc, argv);
	if (strcmp(base, "env") == 0)      return app_env(argc, argv);
	if (strcmp(base, "wc") == 0)       return app_wc(argc, argv);
	if (strcmp(base, "head") == 0)     return app_head(argc, argv);
	if (strcmp(base, "stat") == 0)     return app_stat(argc, argv);
	if (strcmp(base, "dd") == 0)       return app_dd(argc, argv);
	if (strcmp(base, "test") == 0 || strcmp(base, "[") == 0) return app_test(argc, argv);
	if (strcmp(base, "sync") == 0)     return app_sync(argc, argv);
	if (strcmp(base, "true") == 0)     return app_true(argc, argv);
	if (strcmp(base, "false") == 0)    return app_false(argc, argv);
	if (strcmp(base, "poweroff") == 0) return app_poweroff(argc, argv);

	/* 3. Scripts on PATH inside the embedded initrd / mounted filesystems */
	char script_path[1024];
	if (find_script_on_path(cmd, script_path, sizeof(script_path))) {
		char *sh_argv[130];
		int sh_argc = 0;
		sh_argv[sh_argc++] = "sh";
		sh_argv[sh_argc++] = script_path;
		for (int i = 1; i < argc && sh_argc < 129; i++)
			sh_argv[sh_argc++] = argv[i];
		sh_argv[sh_argc] = NULL;
		return app_sh(sh_argc, sh_argv);
	}

	fprintf(stderr, "rekernel: command not found: %s\n", cmd);
	return 127;
}

static int rekernel_init_main(int argc, char **argv) {
	/* Apply baked ENV defaults without overwriting host --env overrides */
	if (rekernel_default_env) {
		for (int i = 0; rekernel_default_env[i]; i++) {
			const char *kv = rekernel_default_env[i];
			const char *eq = strchr(kv, '=');
			if (!eq) continue;
			char *k = strndup(kv, (size_t)(eq - kv));
			setenv(k, eq + 1, 0);
			free(k);
		}
	}

	if (argc > 1) {
		/* Subcommand or symlink argv[0] dispatch */
		return dispatch_command(argc - 1, argv + 1, 0);
	}

	/* Default ENTRYPOINT + CMD from Rekernelfile */
	if (rekernel_default_argv && rekernel_default_argv[0]) {
		char *dargv[128];
		int dargc = 0;
		while (rekernel_default_argv[dargc] && dargc < 127) {
			dargv[dargc] = (char *)rekernel_default_argv[dargc];
			dargc++;
		}
		dargv[dargc] = NULL;
		return dispatch_command(dargc, dargv, 0);
	}

	char *sh_only[] = { "/bin/sh", NULL };
	return app_sh(1, sh_only);
}

__attribute__((visibility("default")))
int kw_unikernel_entry(int argc, char **argv, char **envp) {
	return kw_uk_run_app(rekernel_init_main, argc, argv, envp);
}
