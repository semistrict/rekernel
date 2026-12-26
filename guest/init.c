// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// PID 1 of an image whose command is a program from a file. It is part of the kernel's image, and does what a
// container's runtime would: the file systems that programs expect, the loopback interface, a terminal that a shell
// can control. Then it runs the command, reaps the orphans, and ends as the command did, with that the machine.

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <net/if.h>
#include <netinet/in.h>
#include <signal.h>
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

/* What the kernel does not have, or what is mounted already, stays as it is. */
static void mount_all(void)
{
	static const struct {
		const char *type, *at, *options;
		mode_t mode;
	} mounts[] = {
		{ "proc", "/proc", NULL, 0755 },
		{ "sysfs", "/sys", NULL, 0755 },
		{ "devtmpfs", "/dev", NULL, 0755 },
		{ "devpts", "/dev/pts", "ptmxmode=0666", 0755 },
		{ "tmpfs", "/dev/shm", "mode=1777", 01777 },
	};
	static const char *const links[][2] = {
		{ "/proc/self/fd", "/dev/fd" },
		{ "/proc/self/fd/0", "/dev/stdin" },
		{ "/proc/self/fd/1", "/dev/stdout" },
		{ "/proc/self/fd/2", "/dev/stderr" },
	};

	for (size_t i = 0; i < sizeof(mounts) / sizeof(mounts[0]); i++) {
		(void)mkdir(mounts[i].at, mounts[i].mode);
		(void)mount(mounts[i].type, mounts[i].at, mounts[i].type, 0, mounts[i].options);
	}
	for (size_t i = 0; i < sizeof(links) / sizeof(links[0]); i++)
		(void)symlink(links[i][0], links[i][1]);
	/* The image may have it, with files in it, but without the mode. */
	(void)mkdir("/tmp", 01777);
	(void)chmod("/tmp", 01777);
}

static void loopback_up(void)
{
	struct ifreq ifr = { .ifr_name = "lo" };
	int s = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);

	if (s < 0)
		return;
	if (ioctl(s, SIOCGIFFLAGS, &ifr) == 0) {
		ifr.ifr_flags |= IFF_UP;
		(void)ioctl(s, SIOCSIFFLAGS, &ifr);
	}
	close(s);
}

static int is_program(const char *path)
{
	struct stat st;

	return stat(path, &st) == 0 && S_ISREG(st.st_mode) && access(path, X_OK) == 0;
}

static void set_defaults(void)
{
	(void)setenv("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", 0);
	(void)setenv("HOME", "/", 0);
}

/* Whether @command is one: what follows the options of the image is either a command or the arguments of the
 * image's own. */
int rk_init_finds(const char *command)
{
	char path[PATH_MAX];

	if (strchr(command, '/'))
		return is_program(command);
	set_defaults();
	for (const char *at = getenv("PATH"); *at; at += *at == ':') {
		size_t len = strcspn(at, ":");
		int size = snprintf(path, sizeof(path), "%.*s/%s", (int)len, at, command);

		if (len && size > 0 && (size_t)size < sizeof(path) && is_program(path))
			return 1;
		at += len;
	}
	return 0;
}

int rk_init_main(char **argv)
{
	int status, error;
	pid_t pid, got;

	mount_all();
	loopback_up();
	set_defaults();
	/* Its session is the command's too, whose signals from the terminal do not end PID 1. */
	(void)setsid();
	(void)ioctl(STDIN_FILENO, TIOCSCTTY, 0);

	error = posix_spawnp(&pid, argv[0], NULL, NULL, argv, environ);
	if (error) {
		fprintf(stderr, "init: %s: %s\n", argv[0], strerror(error));
		return error == ENOENT ? 127 : 126;
	}
	while ((got = wait(&status)) != pid)
		if (got < 0 && errno != EINTR) {
			perror("init: wait");
			return 126;
		}
	if (WIFSIGNALED(status)) {
		fprintf(stderr, "init: %s: %s\n", argv[0], strsignal(WTERMSIG(status)));
		return 128 + WTERMSIG(status);
	}
	return WEXITSTATUS(status);
}
