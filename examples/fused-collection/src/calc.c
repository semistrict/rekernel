/* Multi-TU program 1 (/usr/bin/calc): shares colliding symbol names with textool. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern int calc_add(int a, int b);
extern int calc_mul(int a, int b);

/* Intentionally collides with textool.c's globals and helpers */
volatile int shared_counter = 100;
static volatile int ctor_ran = 0;

int collide_helper(int x) {
	return x * 10 + 1;
}

__attribute__((constructor))
static void init_banner(void) {
	ctor_ran = 1;
	shared_counter += 5;
}

int main(int argc, char **argv) {
	if (argc >= 4 && strcmp(argv[1], "add") == 0) {
		int a = atoi(argv[2]);
		int b = atoi(argv[3]);
		printf("calc: %d + %d = %d\n", a, b, calc_add(a, b));
		return 0;
	}
	if (argc >= 4 && strcmp(argv[1], "mul") == 0) {
		int a = atoi(argv[2]);
		int b = atoi(argv[3]);
		printf("calc: %d * %d = %d\n", a, b, calc_mul(a, b));
		return 0;
	}
	if (argc >= 3 && strcmp(argv[1], "chain") == 0) {
		/* Exercise in-guest execve() multicall lookup into another fused program */
		char path[128];
		if (argv[2][0] == '/') {
			snprintf(path, sizeof(path), "%s", argv[2]);
		} else {
			snprintf(path, sizeof(path), "/usr/bin/%s", argv[2]);
		}
		execv(path, &argv[2]);
		perror("calc: execv");
		return 127;
	}
	const char *env = getenv("COLLECTION");
	printf("calc: counter=%d helper(3)=%d ctor=%d env=%s argv0=%s\n",
	       shared_counter, collide_helper(3), ctor_ran,
	       env ? env : "(unset)", argc > 0 ? argv[0] : "");
	return 0;
}
