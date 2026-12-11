# -march=native: build for this machine's CPU, as zig build and the Rust engine do.
CXX = g++
CXXFLAGS ?= -O3 -march=native -std=c++23 -Wall -Wextra -Wpedantic -Werror
LDFLAGS ?= -pthread

engine-cpp: engine.cpp
	$(CXX) $(CXXFLAGS) -pthread -o $@ $< $(LDFLAGS)

clean:
	rm -f engine-cpp

.PHONY: clean
