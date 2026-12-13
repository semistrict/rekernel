/* Program 3 (/usr/bin/probe): 0-arg `int main(void)` + conflicting symbol names + uname(). */
#include <stdio.h>
#include <sys/utsname.h>

int shared_counter = 42;

int collide_helper(int x) {
	return x + 42;
}

int main(void) {
	struct utsname u;
	if (uname(&u) != 0) {
		perror("probe: uname");
		return 1;
	}
	printf("probe: sys=%s machine=%s counter=%d helper(3)=%d\n",
	       u.sysname, u.machine, shared_counter, collide_helper(3));
	return 0;
}
