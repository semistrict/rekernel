// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Minimal PID 1 for Cloudflare Worker SQLite Durable Object Linux guests (`--mode separate`).
 * Mounts kernel filesystems, mounts `/dev/wda` (persistent DO SQLite + R2 / CladeFS disk)
 * at `/home/agent`, mounts `/dev/wdb` (read-only static-stub tools disk) at `/opt/w64`,
 * swaps to the disk of `rekernel.swap=` if there is one,
 * symlinks `/opt/w64/bin/*` into `/usr/bin` and `/bin`, and supervises `kwexecd` so the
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
#include <time.h>
#include <unistd.h>

#define HOME "/home/agent"
#define WORKSPACE HOME "/workspace"
#define TOOLS "/opt/w64"
#define CA_CERTIFICATES "/etc/ssl/certs/ca-certificates.crt"

static void complain(const char *what)
{
	fprintf(stderr, "[worker-init] %s: %s\n", what, strerror(errno));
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

static void make_directories(const char *const *paths)
{
	for (; *paths; paths++) {
		if (mkdir(*paths, 0755) != 0 && errno != EEXIST)
			complain(*paths);
	}
}

static void link_as(const char *target, const char *path)
{
	if (access(target, F_OK) != 0)
		return;
	(void)unlink(path);
	if (symlink(target, path) != 0)
		complain(path);
}

static void link_entries(const char *from, const char *to)
{
	DIR *dir = opendir(from);
	if (!dir)
		return;
	for (struct dirent *entry; (entry = readdir(dir));) {
		char target[PATH_MAX], path[PATH_MAX];
		if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, ".."))
			continue;
		snprintf(target, sizeof(target), "%s/%s", from, entry->d_name);
		snprintf(path, sizeof(path), "%s/%s", to, entry->d_name);
		link_as(target, path);
	}
	closedir(dir);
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
	static const char *const directories[] = {
		"/bin", "/dev", "/dev/pts", "/etc", "/etc/ssl", "/etc/ssl/certs",
		"/home", HOME, "/opt", TOOLS, "/proc", "/root", "/run",
		"/run/kw", "/run/kw/bin", "/sys", "/tmp",
		"/usr", "/usr/bin", "/usr/lib", "/usr/libexec",
		"/usr/local", "/usr/local/bin", "/usr/share", "/var", NULL,
	};
	make_directories(directories);

	if (mount("proc", "/proc", "proc", 0, NULL) != 0)
		complain("/proc");
	if (mount("sysfs", "/sys", "sysfs", 0, NULL) != 0)
		complain("/sys");
	if (mount("tmpfs", "/tmp", "tmpfs", 0, "mode=1777") != 0)
		complain("/tmp");
	if (mount("devpts", "/dev/pts", "devpts", 0, "gid=5,mode=0620,ptmxmode=0666") != 0)
		complain("/dev/pts");
	if (access("/dev/ptmx", F_OK) != 0)
		(void)symlink("/dev/pts/ptmx", "/dev/ptmx");
	(void)symlink("/proc/self/fd", "/dev/fd");
	(void)symlink("/proc/self/fd/0", "/dev/stdin");
	(void)symlink("/proc/self/fd/1", "/dev/stdout");
	(void)symlink("/proc/self/fd/2", "/dev/stderr");
	(void)symlink("/tmp", "/var/tmp");

	write_file("/etc/passwd",
		   "root:x:0:0:root:/root:/bin/bash\n"
		   "agent:x:1000:1000:agent:" HOME ":/bin/bash\n"
		   "nobody:x:65534:65534:nobody:/:/bin/false\n");
	write_file("/etc/group",
		   "root:x:0:\n"
		   "tty:x:5:\n"
		   "agent:x:1000:\n"
		   "nogroup:x:65534:\n");
	write_file("/etc/hosts", "127.0.0.1 localhost worker\n::1 localhost\n");
	write_file("/etc/resolv.conf", "nameserver 10.0.2.3\n");
	write_file("/etc/hostname", "worker\n");
	(void)sethostname("worker", strlen("worker"));
	net_up_eth0("10.0.2.15", "10.0.2.2");

	/* Flush dirty pages quickly since DO evictions act like power cuts. */
	write_file("/proc/sys/vm/dirty_expire_centisecs", "100\n");
	write_file("/proc/sys/vm/dirty_writeback_centisecs", "100\n");

	const char *swap = cmdline_value("rekernel.swap=");
	if (swap)
		swap_to(swap);

	/* A new disk reads as zeros, so nobody has to write any to its inode tables. */
	if (mount("/dev/wda", HOME, "ext4", MS_NOATIME | MS_NODIRATIME, "commit=1,nodelalloc,noinit_itable") != 0) {
		int mount_err = errno;
		if (cmdline_has("rekernel.ephemeral_ok=1")) {
			fprintf(stderr,
				"[worker-init] WARNING: /dev/wda mount failed (%s); mounting ephemeral tmpfs at %s because rekernel.ephemeral_ok=1\n",
				strerror(mount_err), HOME);
			if (mount("tmpfs", HOME, "tmpfs", 0, "mode=755") != 0) {
				complain(HOME);
				fflush(stderr);
				reboot(RB_POWER_OFF);
				_exit(1);
			}
		} else {
			fprintf(stderr,
				"[worker-init] FATAL: failed to mount persistent disk /dev/wda at %s: %s (pass rekernel.ephemeral_ok=1 to allow tmpfs fallback)\n",
				HOME, strerror(mount_err));
			fflush(stderr);
			reboot(RB_POWER_OFF);
			_exit(1);
		}
	} else {
		grow("/dev/wda", HOME);
	}
	if (mkdir(WORKSPACE, 0755) != 0 && errno != EEXIST)
		complain(WORKSPACE);

	if (mount("/dev/wdb", TOOLS, "ext4", MS_RDONLY, NULL) != 0)
		complain("/dev/wdb (tools)");
	link_entries(TOOLS "/bin", "/usr/bin");
	link_entries(TOOLS "/bin", "/bin");
	link_entries(TOOLS "/lib", "/usr/lib");
	link_entries(TOOLS "/libexec", "/usr/libexec");
	link_entries(TOOLS "/share", "/usr/share");
	link_as(TOOLS CA_CERTIFICATES, CA_CERTIFICATES);

	/* Ensure /bin/sh exists even if bash was installed without a sh symlink. */
	if (access("/bin/sh", F_OK) != 0)
		link_as("/bin/bash", "/bin/sh");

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
			errno = posix_spawn(&kwexecd_pid, "/usr/bin/kwexecd", NULL, NULL, argv, environ);
			if (errno) {
				complain("/usr/bin/kwexecd");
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
