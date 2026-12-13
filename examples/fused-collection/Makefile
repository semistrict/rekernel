CC ?= rekernel-cc
CFLAGS ?= -O2
DESTDIR ?= build/layer

all: build/calc build/textool build/probe

build:
	mkdir -p build

build/calc.o: src/calc.c | build
	$(CC) $(CFLAGS) -c src/calc.c -o $@

build/calc_ops.o: src/calc_ops.c | build
	$(CC) $(CFLAGS) -c src/calc_ops.c -o $@

build/calc: build/calc.o build/calc_ops.o
	$(CC) $(CFLAGS) build/calc.o build/calc_ops.o -o $@

build/textool: src/textool.c | build
	$(CC) $(CFLAGS) src/textool.c -o $@

build/probe: src/probe.c | build
	$(CC) $(CFLAGS) src/probe.c -o $@

install: all
	mkdir -p $(DESTDIR)/usr/bin
	cp build/calc build/textool build/probe $(DESTDIR)/usr/bin/

clean:
	rm -rf build

.PHONY: all install clean
