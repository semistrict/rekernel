// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors
//
// The disks of an image, before its first program runs. The environment names them:
//
//   REKERNEL_ROOT=DEVICE         has what programs write to the root directory. The files of the image are below it,
//                                as the layers of a container are, so that they are always the image's own
//   REKERNEL_DAX_MOUNT=DIR       has REKERNEL_DAX_DEV (/dev/kwdax0) mounted on it
//   REKERNEL_DISK_MOUNT=DIR      has REKERNEL_DISK_DEV (/dev/wda) mounted on it
//
// A disk that cannot be mounted is an error: programs would write to memory what they mean to keep.

#include "disks.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

#define BLKROGET _IO(0x12, 94)
#define FIFREEZE _IOWR('X', 119, int)
#define FITHAW _IOWR('X', 120, int)
#define BLKGETSIZE64 _IOR(0x12, 114, uint64_t)

struct xfs_growfs_data {
	uint64_t newblocks;
	uint32_t imaxpct;
};
#define XFS_IOC_FSGROWFSDATA _IOW('X', 110, struct xfs_growfs_data)

struct disk {
	const char *type; /* of its file system */
	uint32_t block_size;
	uint64_t blocks; /* that it knows of */
	uint64_t size;	 /* in bytes */
	int read_only;
};

/* What to unmount, in this order. */
static char mounted[2][PATH_MAX];
static int mounted_count;

static int complain(const char *device, const char *what, const char *why)
{
	fprintf(stderr, "rekernel: %s: %s: %s\n", device, what, why);
	return -1;
}

static uint64_t big_endian(const uint8_t *at, int bytes)
{
	uint64_t value = 0;

	while (bytes--)
		value = value << 8 | *at++;
	return value;
}

static int read_disk(const char *device, struct disk *disk)
{
	uint8_t head[2048];
	int fd = open(device, O_RDONLY | O_CLOEXEC), error = 0;

	if (fd < 0)
		return complain(device, "open", strerror(errno));
	if (pread(fd, head, sizeof(head), 0) != sizeof(head) || ioctl(fd, BLKGETSIZE64, &disk->size) ||
	    ioctl(fd, BLKROGET, &disk->read_only))
		error = errno ? errno : EIO;
	close(fd);
	if (error)
		return complain(device, "read", strerror(error));

	if (!memcmp(head, "XFSB", 4)) {
		disk->type = "xfs";
		disk->block_size = (uint32_t)big_endian(head + 4, 4);
		disk->blocks = big_endian(head + 8, 8);
		return 0;
	}
	if (head[1024 + 56] == 0x53 && head[1024 + 57] == 0xef) {
		disk->type = "ext4";
		disk->block_size = 1024u << (head[1024 + 24] & 31);
		return 0;
	}
	return complain(device, "mount", "neither XFS nor ext4 is on it");
}

/*
 * The file system of a new disk is of the least size, whatever the size of the disk. Its new size is only in the log at
 * first, with what is written to the new part. A mount that finds both there (nobody unmounts the disk of the root)
 * would read that part before it knows of it, and fail. To freeze the file system writes the size to its place.
 */
static void grow_xfs(const char *device, const char *at, const struct disk *disk)
{
	struct xfs_growfs_data to = { .newblocks = disk->size / disk->block_size, .imaxpct = 25 };
	int fd;

	if (to.newblocks <= disk->blocks)
		return;
	fd = open(at, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	/* EINVAL: what is left at the end is too little to be of use. */
	if (fd < 0 || (ioctl(fd, XFS_IOC_FSGROWFSDATA, &to) && errno != EINVAL) || ioctl(fd, FIFREEZE, 0) ||
	    ioctl(fd, FITHAW, 0))
		(void)complain(device, "grow", strerror(errno));
	if (fd >= 0)
		close(fd);
}

static int mount_disk(const char *device, const char *at)
{
	struct disk disk = { 0 };
	const char *options = NULL;

	if (read_disk(device, &disk))
		return -1;
	/* Its blocks are pages, or there is no mapping them. */
	if (!strncmp(device, "/dev/kwdax", 10) && disk.block_size == (uint32_t)sysconf(_SC_PAGESIZE))
		options = "dax=always";
	if (mount(device, at, disk.type, MS_NOATIME | (disk.read_only ? MS_RDONLY : 0), options))
		return complain(device, at, strerror(errno));
	if (!disk.read_only && !strcmp(disk.type, "xfs"))
		grow_xfs(device, at, &disk);
	return 0;
}

static void make_directories(const char *path)
{
	char part[PATH_MAX];

	for (const char *end = strchr(path + 1, '/');; end = strchr(end + 1, '/')) {
		snprintf(part, sizeof(part), "%.*s", end ? (int)(end - path) : PATH_MAX - 1, path);
		(void)mkdir(part, 0755);
		if (!end)
			return;
	}
}

/* The root becomes what @device has, over the files of the image. */
static int enter_root(const char *device)
{
	/* What the kernel or the image has mounted already goes along. */
	static const char *const mounts[] = { "dev", "proc", "sys" };

	/* The one directory that is certain to be there needs to be there only until the root is another. */
	(void)mkdir("/tmp", 01777);
	if (mount_disk(device, "/tmp"))
		return -1;
	(void)mkdir("/tmp/upper", 0755);
	(void)mkdir("/tmp/work", 0755);
	if (mount("overlay", "/tmp", "overlay", MS_NOATIME, "lowerdir=/,upperdir=/tmp/upper,workdir=/tmp/work"))
		return complain(device, "mount over the files of the image", strerror(errno));
	if (chdir("/tmp"))
		return complain(device, "root", strerror(errno));
	for (size_t i = 0; i < sizeof(mounts) / sizeof(mounts[0]); i++) {
		char from[8];

		snprintf(from, sizeof(from), "/%s", mounts[i]);
		(void)mkdir(mounts[i], 0755);
		(void)mount(from, mounts[i], NULL, MS_MOVE, NULL); /* EINVAL: nothing is mounted there */
	}
	if (mount(".", "/", NULL, MS_MOVE, NULL) || chroot(".") || chdir("/"))
		return complain(device, "root", strerror(errno));
	return 0;
}

static const char *variable(const char *name, const char *otherwise)
{
	const char *value = getenv(name);

	return value && value[0] ? value : otherwise;
}

static int mount_at(const char *directory, const char *device)
{
	if (!directory)
		return 0;
	if (directory[0] != '/' || strlen(directory) >= PATH_MAX)
		return complain(device, directory, "is not the path of a directory");
	make_directories(directory);
	if (mount_disk(device, directory))
		return -1;
	strcpy(mounted[mounted_count++], directory);
	return 0;
}

int rk_mount_disks(void)
{
	const char *root = variable("REKERNEL_ROOT", NULL);

	if (root && enter_root(root))
		return -1;
	(void)unsetenv("REKERNEL_ROOT");
	if (mount_at(variable("REKERNEL_DAX_MOUNT", NULL), variable("REKERNEL_DAX_DEV", "/dev/kwdax0")))
		return -1;
	return mount_at(variable("REKERNEL_DISK_MOUNT", NULL), variable("REKERNEL_DISK_DEV", "/dev/wda"));
}

void rk_unmount_disks(void)
{
	sync();
	for (int i = mounted_count; i-- > 0;)
		(void)umount(mounted[i]);
}
