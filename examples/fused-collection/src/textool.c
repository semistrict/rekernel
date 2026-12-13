/* Program 2 (/usr/bin/textool): intentionally defines identical colliding symbols as calc.c. */
#include <ctype.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* Intentionally collides with calc.c's globals, helpers, and ctor */
volatile int shared_counter = 777;
static volatile int ctor_ran = 0;

int collide_helper(int x) {
	return x * 100 + 7;
}

__attribute__((constructor))
static void init_banner(void) {
	ctor_ran = 1;
	shared_counter += 11;
}

int main(int argc, char **argv) {
	if (argc >= 3 && strcmp(argv[1], "upper") == 0) {
		const char *s = argv[2];
		for (size_t i = 0; s[i]; i++) {
			putchar(toupper((unsigned char)s[i]));
		}
		putchar('\n');
		return 0;
	}
	if (argc >= 2 && strcmp(argv[1], "fs") == 0) {
		int fd = open("/tmp/rekernel-test.txt", O_CREAT | O_RDWR | O_TRUNC, 0644);
		if (fd < 0) {
			perror("textool: open");
			return 1;
		}
		const char *msg = "fused-vfs-ok";
		if (write(fd, msg, strlen(msg)) != (ssize_t)strlen(msg)) {
			perror("textool: write");
			close(fd);
			return 1;
		}
		lseek(fd, 0, SEEK_SET);
		char buf[64] = {0};
		ssize_t n = read(fd, buf, sizeof(buf) - 1);
		close(fd);
		printf("textool: fs=%s (%ld bytes)\n", buf, (long)n);
		return 0;
	}
	const char *env = getenv("COLLECTION");
	printf("textool: counter=%d helper(3)=%d ctor=%d env=%s argv0=%s\n",
	       shared_counter, collide_helper(3), ctor_ran,
	       env ? env : "(unset)", argc > 0 ? argv[0] : "");
	return 0;
}
