// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
// Minimal PID 1 init for 4-CPU pic-mmu multi-process server tests (PostgreSQL 17, Redis 8, git, make).

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <net/if.h>
#include <netinet/in.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static void write_file_str(const char *path, const char *content)
{
	int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd >= 0) {
		(void)write(fd, content, strlen(content));
		close(fd);
	}
}

static void setup_loopback(void)
{
	int s = socket(AF_INET, SOCK_DGRAM, 0);
	if (s < 0)
		return;

	struct ifreq ifr;
	memset(&ifr, 0, sizeof(ifr));
	strcpy(ifr.ifr_name, "lo");
	struct sockaddr_in *sin = (struct sockaddr_in *)&ifr.ifr_addr;
	sin->sin_family = AF_INET;
	inet_pton(AF_INET, "127.0.0.1", &sin->sin_addr);
	(void)ioctl(s, SIOCSIFADDR, &ifr);
	inet_pton(AF_INET, "255.0.0.0", &sin->sin_addr);
	(void)ioctl(s, SIOCSIFNETMASK, &ifr);
	if (ioctl(s, SIOCGIFFLAGS, &ifr) == 0) {
		ifr.ifr_flags |= IFF_UP | IFF_RUNNING;
		(void)ioctl(s, SIOCSIFFLAGS, &ifr);
	}
	close(s);
}

static void link_entries(const char *from, const char *to)
{
	DIR *d = opendir(from);
	struct dirent *de;
	if (!d)
		return;
	mkdir(to, 0755);
	while ((de = readdir(d)) != NULL) {
		char target[PATH_MAX], path[PATH_MAX];
		if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0)
			continue;
		snprintf(target, sizeof(target), "%s/%s", from, de->d_name);
		snprintf(path, sizeof(path), "%s/%s", to, de->d_name);
		(void)unlink(path);
		(void)symlink(target, path);
	}
	closedir(d);
}

int main(void)
{
	mkdir("/proc", 0755);
	mkdir("/sys", 0755);
	mkdir("/dev", 0755);
	mkdir("/tmp", 01777);
	mkdir("/run", 0755);
	mkdir("/etc", 0755);
	mkdir("/bin", 0755);
	mkdir("/usr", 0755);
	mkdir("/usr/bin", 0755);
	mkdir("/opt", 0755);
	mkdir("/opt/w64", 0755);

	(void)mount("proc", "/proc", "proc", 0, NULL);
	(void)mount("sysfs", "/sys", "sysfs", 0, NULL);
	(void)mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
	(void)mount("tmpfs", "/tmp", "tmpfs", 0, "mode=1777");
	mkdir("/dev/shm", 01777);
	(void)mount("tmpfs", "/dev/shm", "tmpfs", 0, "mode=1777");
	(void)symlink("/proc/self/fd", "/dev/fd");
	(void)symlink("/proc/self/fd/0", "/dev/stdin");
	(void)symlink("/proc/self/fd/1", "/dev/stdout");
	(void)symlink("/proc/self/fd/2", "/dev/stderr");

	setup_loopback();
	write_file_str("/etc/hosts", "127.0.0.1 localhost\n::1 localhost\n");
	write_file_str("/etc/passwd",
		       "root:x:0:0:root:/tmp:/bin/sh\n"
		       "postgres:x:70:70:postgres:/tmp:/bin/sh\n");
	write_file_str("/etc/group", "root:x:0:\npostgres:x:70:\n");

	if (mount("/dev/wda", "/opt/w64", "ext4", MS_RDONLY, NULL) != 0) {
		printf("init: mount /dev/wda failed: %s\n", strerror(errno));
		fflush(stdout);
		return 1;
	}

	link_entries("/opt/w64/bin", "/usr/bin");
	(void)symlink("/opt/w64/bin/bash", "/bin/bash");
	(void)symlink("/opt/w64/bin/sh", "/bin/sh");
	(void)symlink("/opt/w64/bin/env", "/usr/bin/env");

	char cmdline[2048] = "";
	int fd = open("/proc/cmdline", O_RDONLY);
	if (fd >= 0) {
		ssize_t n = read(fd, cmdline, sizeof(cmdline) - 1);
		if (n > 0)
			cmdline[n] = '\0';
		close(fd);
	}

	char script[256] = "/opt/w64/share/server-tests/test-postgres.sh";
	const char *p = cmdline;
	while (*p) {
		while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')
			p++;
		if (!*p)
			break;
		size_t tok_len = strcspn(p, " \t\r\n");
		if (tok_len >= 4 && strncmp(p, "run=", 4) == 0) {
			size_t val_len = tok_len - 4;
			if (val_len == 0 || val_len >= sizeof(script)) {
				printf("init: invalid run= length (%zu)\n", val_len);
				fflush(stdout);
				return 1;
			}
			memcpy(script, p + 4, val_len);
			script[val_len] = '\0';
			break;
		}
		p += tok_len;
	}

	char *argv[] = { "/bin/bash", script, NULL };
	char *envp[] = {
		"PATH=/usr/bin:/bin:/opt/w64/bin",
		"HOME=/tmp",
		"TMPDIR=/tmp",
		"USER=root",
		"LANG=C",
		"LC_ALL=C",
		NULL,
	};

	pid_t pid = -1;
	int err = posix_spawn(&pid, "/bin/bash", NULL, NULL, argv, envp);
	if (err != 0) {
		printf("init: cannot spawn /bin/bash %s: %s\n", script, strerror(err));
		fflush(stdout);
		return 1;
	}

	int status = 0;
	pid_t got;
	while ((got = wait(&status)) != pid) {
		if (got < 0 && errno != EINTR)
			break;
	}
	printf("init: status %d signal %d\n",
	       WIFEXITED(status) ? WEXITSTATUS(status) : -1,
	       WIFSIGNALED(status) ? WTERMSIG(status) : 0);
	fflush(stdout);
	return 0;
}
