// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// PID 1 of an image whose command is a program from a file. It is part of the kernel's image, and does what a
// container's runtime would: the file systems that programs expect, the network, a terminal that a shell can
// control. Then it runs the command, and beside it what the host asks for (`rekernel exec`), reaps the orphans,
// passes SIGTERM on, and ends as the command did, with that the machine.

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include "../unkernel/guest/src/kw_exec_server.h"
#include "../unkernel/guest/src/kw_net_up.h"

/* In no header of a C library. */
#define IOCTL_VM_SOCKETS_GET_LOCAL_CID _IO(7, 0xb9)
#ifndef __WNOTHREAD
#define __WNOTHREAD 0x20000000
#endif

/* The process of the command, once there is one. */
static volatile pid_t command_pid;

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

/* Whether someone on the host has the other end of AF_VSOCK, whose sockets work without. */
static int is_controlled(void)
{
	unsigned int cid = VSOCK_ANY;
	int fd = open("/dev/vsock", O_RDONLY | O_CLOEXEC);

	if (fd < 0)
		return 0;
	if (ioctl(fd, IOCTL_VM_SOCKETS_GET_LOCAL_CID, &cid))
		cid = VSOCK_ANY;
	close(fd);
	return cid != VSOCK_ANY;
}

static void *serve_host(void *listener)
{
	kw_exec_serve((int)(intptr_t)listener);
	return NULL;
}

static int start_exec_server(void)
{
	pthread_t thread;
	int listener = kw_exec_listen();

	if (listener < 0)
		return errno;
	return pthread_create(&thread, NULL, serve_host, (void *)(intptr_t)listener);
}

static void pass_on(int sig)
{
	int error = errno;

	(void)kill(command_pid, sig);
	errno = error;
}

/* The command runs with the signals that PID 1 started with. */
static int start_command(char **argv)
{
	const struct sigaction act = { .sa_handler = pass_on };
	sigset_t term, before;
	posix_spawnattr_t attr;
	pid_t pid;
	int error;

	/* What comes before there is a command is for it all the same. */
	sigemptyset(&term);
	sigaddset(&term, SIGTERM);
	(void)sigprocmask(SIG_BLOCK, &term, &before);
	(void)sigaction(SIGTERM, &act, NULL);

	posix_spawnattr_init(&attr);
	posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK);
	posix_spawnattr_setsigmask(&attr, &before);
	error = posix_spawnp(&pid, argv[0], NULL, &attr, argv, environ);
	posix_spawnattr_destroy(&attr);
	if (!error)
		command_pid = pid;
	(void)sigprocmask(SIG_SETMASK, &before, NULL);
	return error;
}

/* The status of the command. Orphans come here too, but not what the exec server's threads have started. */
static int wait_for_command(void)
{
	int status;
	pid_t got;

	while ((got = waitpid(-1, &status, __WNOTHREAD)) != command_pid)
		if (got < 0 && errno != EINTR) {
			perror("init: wait");
			return 126 << 8;
		}
	return status;
}

/* Nobody writes to the disks any more. */
static void end_everyone(void)
{
	(void)signal(SIGTERM, SIG_IGN);
	(void)kill(-1, SIGKILL);
	while (waitpid(-1, NULL, 0) > 0 || errno == EINTR)
		;
}

int rk_init_main(char **argv)
{
	int status, error;

	mount_all();
	(void)kw_net_up();
	set_defaults();
	/* Its session is the command's too, whose signals from the terminal do not end PID 1. */
	(void)setsid();
	(void)ioctl(STDIN_FILENO, TIOCSCTTY, 0);

	if (is_controlled() && (error = start_exec_server())) {
		fprintf(stderr, "init: exec server: %s\n", strerror(error));
		return 126;
	}
	error = start_command(argv);
	if (error) {
		fprintf(stderr, "init: %s: %s\n", argv[0], strerror(error));
		return error == ENOENT ? 127 : 126;
	}
	status = wait_for_command();
	end_everyone();
	if (WIFSIGNALED(status)) {
		fprintf(stderr, "init: %s: %s\n", argv[0], strsignal(WTERMSIG(status)));
		return 128 + WTERMSIG(status);
	}
	return WEXITSTATUS(status);
}
