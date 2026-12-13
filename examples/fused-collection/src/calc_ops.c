/* Second translation unit of /usr/bin/calc (tests cross-TU bitcode LTO). */
int calc_add(int a, int b) {
	return a + b;
}

int calc_mul(int a, int b) {
	return a * b;
}
