# -march=native: build for this machine's CPU, as zig build and the Rust engine do.
CC = gcc
CFLAGS ?= -O3 -march=native -std=c17 -Wall -Wextra -Wpedantic -Werror
LDFLAGS ?= -pthread

engine-c: engine.c
	$(CC) $(CFLAGS) -pthread -o $@ $< $(LDFLAGS)

clean:
	rm -f engine-c

.PHONY: clean
