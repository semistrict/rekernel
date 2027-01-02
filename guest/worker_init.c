// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Minimal PID 1 for Cloudflare Worker SQLite Durable Object Linux guests (`--mode separate`).
 * Makes `/dev/wda` (persistent DO SQLite + R2 / CladeFS disk) the root, with all that is in it:
 * only what the kernel and the host have for this boot is elsewhere, in `/dev`, `/proc`, `/run` and `/sys`.
 * Mounts `/dev/wdb` (read-only static-stub tools disk) at `/run/w64`, symlinks what it has into `/usr`,
 * swaps to the disk of `rekernel.swap=` if there is one, and supervises `kwexecd` so the
 * Durable Object host can execute commands, PTYs, and vsock HostCommands (`hotbed`, etc.).
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/ext4.h>
#include <net/if.h>
#include <net/route.h>
#include <netinet/in.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/swap.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

#define ROOT_DISK "/dev/wda"
#define HOME "/home/agent"
#define WORKSPACE HOME "/workspace"
/* Where nothing that the user has on the disk can be in its way. */
#define TOOLS "/run/w64"
#define CA_CERTIFICATES "/etc/ssl/certs/ca-certificates.crt"

static void complain(const char *what)
{
	fprintf(stderr, "[worker-init] %s: %s\n", what, strerror(errno));
}

static void give_up(const char *what)
{
	fprintf(stderr, "[worker-init] FATAL: %s: %s\n", what, strerror(errno));
	fflush(stderr);
	reboot(RB_POWER_OFF);
	_exit(1);
}

/* What follows `name` in the word of the command line that starts with it, or NULL. */
static const char *cmdline_value(const char *name)
{
	static char words[2048];
	int fd = open("/proc/cmdline", O_RDONLY);
	if (fd < 0)
		return NULL;
	ssize_t n = read(fd, words, sizeof(words) - 1);
	close(fd);
	if (n <= 0)
		return NULL;
	words[n] = '\0';
	for (char *word = strtok(words, " \t\r\n"); word; word = strtok(NULL, " \t\r\n")) {
		if (strncmp(word, name, strlen(name)) == 0)
			return word + strlen(name);
	}
	return NULL;
}

static int cmdline_has(const char *word)
{
	const char *rest = cmdline_value(word);
	return rest && !*rest;
}

static void write_file(const char *path, const char *content)
{
	int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0 || write(fd, content, strlen(content)) < 0)
		complain(path);
	if (fd >= 0)
		close(fd);
}

/* A file that a new machine starts with, whole even if the power is cut. From then on it is the user's. */
static void provide_file(const char *path, const char *content)
{
	char new[PATH_MAX];
	struct stat st;

	if (lstat(path, &st) == 0)
		return;
	snprintf(new, sizeof(new), "%s.new", path);
	write_file(new, content);
	if (rename(new, path) != 0)
		complain(path);
}

/* Swap to a disk, which is empty at each boot: what mkswap(8) writes, and swapon(8). */
static void swap_to(const char *disk)
{
	struct {
		char boot[1024];
		uint32_t version, last_page, bad_pages;
		char rest[4096 - 1024 - 3 * sizeof(uint32_t) - 10];
		char magic[10];
	} __attribute__((packed)) header = { .version = 1 };
	int fd = open(disk, O_RDWR | O_CLOEXEC);
	off_t size = fd < 0 ? -1 : lseek(fd, 0, SEEK_END);
	header.last_page = size / (off_t)sizeof(header) - 1;
	memcpy(header.magic, "SWAPSPACE2", sizeof(header.magic));
	if (size < 0 || pwrite(fd, &header, sizeof(header), 0) != sizeof(header) || fsync(fd) != 0 ||
	    swapon(disk, SWAP_FLAG_DISCARD) != 0)
		complain(disk);
	if (fd >= 0)
		close(fd);
	/* Of the same speed as files: both are in the host's database. And no page is worth more for its neighbours. */
	write_file("/proc/sys/vm/swappiness", "100\n");
	write_file("/proc/sys/vm/page-cluster", "0\n");
}

/* Have the ext4 of `disk`, mounted at `path`, take all of it: the disk may have become larger since the last boot. */
static void grow(const char *disk, const char *path)
{
	struct {
		uint32_t inodes, blocks_low;
		char between[0x150 - 2 * sizeof(uint32_t)];
		uint32_t blocks_high;
	} super;
	int fd = open(disk, O_RDONLY | O_CLOEXEC), root = -1;
	off_t size = fd < 0 ? -1 : lseek(fd, 0, SEEK_END);
	if (size < 0 || pread(fd, &super, sizeof(super), 1024) != sizeof(super)) {
		complain(disk);
	} else {
		uint64_t blocks = size / 4096;
		if (((uint64_t)super.blocks_high << 32 | super.blocks_low) < blocks &&
		    ((root = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)) < 0 ||
		     ioctl(root, EXT4_IOC_RESIZE_FS, &blocks) != 0))
			complain("cannot use all of the disk");
	}
	if (root >= 0)
		close(root);
	if (fd >= 0)
		close(fd);
}

/* The kernel has mounted some of them itself. */
static void mount_kernel(const char *type, const char *path, const char *options)
{
	if (mount(type, path, type, 0, options) != 0 && errno != EBUSY)
		complain(path);
}

static void make_directories(const char *const *paths)
{
	for (; *paths; paths++) {
		if (mkdir(*paths, 0755) != 0 && errno != EEXIST)
			complain(*paths);
	}
}

/* What is there already stays: it is the same link, or the user's own. */
static void provide_link(const char *target, const char *path)
{
	if (symlink(target, path) != 0 && errno != EEXIST)
		complain(path);
}

/* A link in `to` for each entry of a directory of the tools, and none for what these no longer have. */
static void link_tools(const char *from, const char *to)
{
	struct dirent *entry;
	char target[PATH_MAX], path[PATH_MAX];
	DIR *dir = opendir(from);

	while (dir && (entry = readdir(dir))) {
		if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, ".."))
			continue;
		snprintf(target, sizeof(target), "%s/%s", from, entry->d_name);
		snprintf(path, sizeof(path), "%s/%s", to, entry->d_name);
		provide_link(target, path);
	}
	if (dir)
		closedir(dir);

	dir = opendir(to);
	while (dir && (entry = readdir(dir))) {
		char ours[PATH_MAX];
		snprintf(ours, sizeof(ours), "%s/%s", from, entry->d_name);
		snprintf(path, sizeof(path), "%s/%s", to, entry->d_name);
		ssize_t n = readlink(path, target, sizeof(target) - 1);
		if (n < 0)
			continue;
		target[n] = '\0';
		if (!strcmp(target, ours) && access(target, F_OK) != 0 && unlink(path) != 0)
			complain(path);
	}
	if (dir)
		closedir(dir);
}

/*
 * Gives the disk in the working directory the layout of a root. Disks used to be the home directory: what such a one
 * has goes to where it was seen. The power may be cut at any point, and the next boot then goes on from there. How far
 * it is says an attribute of the disk's top directory, for any name could be one of the user's: there is none at
 * first, then it has the name of the directory that becomes /home, and nothing once that is done.
 */
static void lay_out_root(void)
{
	static const char state[] = "trusted.rekernel.home";
	char home[] = ".home-XXXXXX", agent[sizeof(home) + sizeof("/agent")];
	ssize_t n = getxattr(".", state, home, sizeof(home) - 1);

	if (n == 0)
		return;
	if (n < 0) {
		if (errno != ENODATA)
			give_up(state);
		/* Of a new disk. One that has something in it stays. */
		(void)rmdir("lost+found");
		if (!mkdtemp(home) || chmod(home, 0755) != 0)
			give_up(home);
	}
	snprintf(agent, sizeof(agent), "%s/agent", home);
	if (n < 0) {
		struct stat was;
		if (stat(".", &was) != 0 || mkdir(agent, 0700) != 0 || chown(agent, was.st_uid, was.st_gid) != 0 ||
		    chmod(agent, was.st_mode & 07777) != 0 || setxattr(".", state, home, strlen(home), 0) != 0)
			give_up(agent);
	}

	if (access(home, F_OK) == 0) {
		DIR *dir = opendir(".");
		int to = open(agent, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
		if (!dir || to < 0)
			give_up(agent);
		for (struct dirent *entry; (entry = readdir(dir));) {
			const char *name = entry->d_name;
			if (strcmp(name, ".") && strcmp(name, "..") && strcmp(name, home) &&
			    renameat(AT_FDCWD, name, to, name) != 0)
				give_up(name);
		}
		closedir(dir);
		close(to);
		if (chown(".", 0, 0) != 0 || chmod(".", 0755) != 0 || rename(home, "home") != 0)
			give_up(HOME);
	}
	if (setxattr(".", state, "", 0, 0) != 0)
		give_up(state);
}

/* Leaves the root in memory, which the kernel starts with, for the one on the disk. */
static void enter_root(void)
{
	static const char *const taken_along[] = { "/dev", "/proc", "/sys", NULL };
	static const char new_root[] = "/root";

	/*
	 * A new disk reads as zeros, so nobody has to write any to its inode tables. Without `discard`: the guest would wait
	 * for the host at each file that is deleted, and it took four times as long to make a git clone and delete it.
	 */
	if (mount(ROOT_DISK, new_root, "ext4", MS_NOATIME | MS_NODIRATIME, "commit=1,nodelalloc,noinit_itable") != 0) {
		if (!cmdline_has("rekernel.ephemeral_ok=1"))
			give_up("cannot mount the persistent disk " ROOT_DISK " (rekernel.ephemeral_ok=1 does without)");
		complain("WARNING: nothing will persist, " ROOT_DISK);
		if (mount("tmpfs", new_root, "tmpfs", 0, "mode=755") != 0 || chdir(new_root) != 0)
			give_up("tmpfs");
	} else {
		if (chdir(new_root) != 0)
			give_up(new_root);
		/* First, for the old file system may be full. */
		grow(ROOT_DISK, new_root);
		lay_out_root();
	}
	for (const char *const *path = taken_along; *path; path++) {
		if ((mkdir(&(*path)[1], 0755) != 0 && errno != EEXIST) || mount(*path, &(*path)[1], NULL, MS_MOVE, NULL) != 0)
			give_up(*path);
	}
	if (mount(".", "/", NULL, MS_MOVE, NULL) != 0 || chroot(".") != 0 || chdir("/") != 0)
		give_up("/");
}

static struct sockaddr ipv4_sockaddr(const char *text)
{
	struct sockaddr_in in = { .sin_family = AF_INET };
	struct sockaddr addr;
	(void)inet_pton(AF_INET, text, &in.sin_addr);
	memcpy(&addr, &in, sizeof(addr));
	return addr;
}

static void net_up_eth0(const char *address, const char *gateway)
{
	int s = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
	if (s < 0)
		return;
	struct ifreq req;
	memset(&req, 0, sizeof(req));
	strncpy(req.ifr_name, "eth0", sizeof(req.ifr_name) - 1);
	req.ifr_addr = ipv4_sockaddr(address);
	if (ioctl(s, SIOCSIFADDR, &req) == 0) {
		req.ifr_netmask = ipv4_sockaddr("255.255.255.0");
		if (ioctl(s, SIOCSIFNETMASK, &req) == 0 && ioctl(s, SIOCGIFFLAGS, &req) == 0) {
			req.ifr_flags |= IFF_UP;
			if (ioctl(s, SIOCSIFFLAGS, &req) == 0 && gateway) {
				struct rtentry route;
				memset(&route, 0, sizeof(route));
				route.rt_flags = RTF_UP | RTF_GATEWAY;
				route.rt_dev = (char *)"eth0";
				route.rt_dst = ipv4_sockaddr("0.0.0.0");
				route.rt_genmask = ipv4_sockaddr("0.0.0.0");
				route.rt_gateway = ipv4_sockaddr(gateway);
				(void)ioctl(s, SIOCADDRT, &route);
			}
		}
	}
	close(s);
}

int main(void)
{
	static const char *const in_memory[] = { "/dev", "/proc", "/root", "/sys", NULL };
	static const char *const directories[] = {
		"/dev/pts", "/etc", "/etc/ssl", "/etc/ssl/certs",
		"/home", HOME, WORKSPACE, "/root", "/run",
		"/usr", "/usr/bin", "/usr/lib", "/usr/libexec",
		"/usr/local", "/usr/local/bin", "/usr/share", "/var", NULL,
	};
	static const char *const in_run[] = { "/run/kw", "/run/kw/bin", TOOLS, NULL };

	make_directories(in_memory);
	mount_kernel("devtmpfs", "/dev", NULL);
	mount_kernel("proc", "/proc", NULL);
	mount_kernel("sysfs", "/sys", NULL);

	const char *swap = cmdline_value("rekernel.swap=");
	if (swap)
		swap_to(swap);
	/* Flush dirty pages quickly since DO evictions act like power cuts. */
	write_file("/proc/sys/vm/dirty_expire_centisecs", "100\n");
	write_file("/proc/sys/vm/dirty_writeback_centisecs", "100\n");

	enter_root();
	make_directories(directories);
	mode_t mask = umask(0);
	if (mkdir("/tmp", 01777) != 0 && errno != EEXIST)
		complain("/tmp");
	umask(mask);
	mount_kernel("tmpfs", "/run", "mode=755");
	make_directories(in_run);
	mount_kernel("devpts", "/dev/pts", "gid=5,mode=0620,ptmxmode=0666");

	provide_link("/dev/pts/ptmx", "/dev/ptmx");
	provide_link("/proc/self/fd", "/dev/fd");
	provide_link("/proc/self/fd/0", "/dev/stdin");
	provide_link("/proc/self/fd/1", "/dev/stdout");
	provide_link("/proc/self/fd/2", "/dev/stderr");
	provide_link("usr/bin", "/bin");
	provide_link("/tmp", "/var/tmp");

	provide_file("/etc/passwd",
		     "root:x:0:0:root:/root:/bin/bash\n"
		     "agent:x:1000:1000:agent:" HOME ":/bin/bash\n"
		     "nobody:x:65534:65534:nobody:/:/bin/false\n");
	provide_file("/etc/group",
		     "root:x:0:\n"
		     "tty:x:5:\n"
		     "agent:x:1000:\n"
		     "nogroup:x:65534:\n");
	provide_file("/etc/hosts", "127.0.0.1 localhost worker\n::1 localhost\n");
	provide_file("/etc/hostname", "worker\n");
	(void)sethostname("worker", strlen("worker"));
	provide_file("/etc/resolv.conf", "nameserver 10.0.2.3\n");
	net_up_eth0("10.0.2.15", "10.0.2.2");

	if (mount("/dev/wdb", TOOLS, "ext4", MS_RDONLY, NULL) != 0)
		complain("/dev/wdb (tools)");
	link_tools(TOOLS "/bin", "/usr/bin");
	link_tools(TOOLS "/lib", "/usr/lib");
	link_tools(TOOLS "/libexec", "/usr/libexec");
	link_tools(TOOLS "/share", "/usr/share");
	provide_link("bash", "/usr/bin/sh");
	provide_link(TOOLS CA_CERTIFICATES, CA_CERTIFICATES);

	setenv("HOME", HOME, 1);
	setenv("USER", "root", 1);
	setenv("LOGNAME", "root", 1);
	setenv("PATH", "/usr/local/bin:/usr/bin:/bin:/run/kw/bin", 1);
	setenv("SHELL", "/bin/bash", 1);
	setenv("TERM", "xterm-256color", 1);
	setenv("SSL_CERT_FILE", CA_CERTIFICATES, 1);

	if (chdir(WORKSPACE) != 0)
		complain(WORKSPACE);

	fprintf(stderr, "[worker-init] ready, starting kwexecd\n");

	/* Supervise kwexecd and reap orphans forever. */
	pid_t kwexecd_pid = -1;
	time_t last_start = 0;
	for (;;) {
		if (kwexecd_pid < 0) {
			if (last_start && time(NULL) - last_start < 1)
				sleep(1);
			last_start = time(NULL);
			char *argv[] = { "kwexecd", NULL };
			/* Not its link in /usr/bin, which the user may have replaced. */
			errno = posix_spawn(&kwexecd_pid, TOOLS "/bin/kwexecd", NULL, NULL, argv, environ);
			if (errno) {
				complain(TOOLS "/bin/kwexecd");
				kwexecd_pid = -1;
				sleep(1);
				continue;
			}
		}
		int status;
		pid_t pid = wait(&status);
		if (pid == kwexecd_pid) {
			fprintf(stderr, "[worker-init] kwexecd exited (%d), restarting\n", status);
			kwexecd_pid = -1;
		} else if (pid < 0 && errno != EINTR) {
			sleep(1);
		}
	}
}
