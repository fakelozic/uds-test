## Testing UDS (Unix Domain Sockets) with Go, Rust, Zig, C and C++

A Go client sends messages over a Unix domain socket to an "engine" and times
the round trips. There are six engines that behave the same way:

| Folder | Engine | Default socket |
|--------|--------|----------------|
| `engine/` (`src/main.rs`) | Rust (tokio, one task per connection) | `/tmp/rust_engine.sock` |
| `engine/` (`src/bin/engine-std.rs`) | Rust (std only, one thread per connection) | `/tmp/rust_std_engine.sock` |
| `engine-zig/` (`src/main.zig`) | Zig 0.17 (`std.Io`, one thread per connection) | `/tmp/zig_engine.sock` |
| `engine-zig/` (`src/raw.zig`) | Zig 0.17 (raw Linux system calls, one thread per connection) | `/tmp/zig_raw_engine.sock` |
| `engine-c/` | C17 (POSIX sockets, one pthread per connection) | `/tmp/c_engine.sock` |
| `engine-cpp/` | C++23 (POSIX sockets, one `std::thread` per connection) | `/tmp/cpp_engine.sock` |
| `client/` | Go benchmark client | |

### Protocol

Every message, in both directions, is a 4-byte little-endian length followed
by that many bytes. The engine replies to `hello` with `PROCESSED: [HELLO]`.
A connection stays open for any number of messages. Payloads over 64 KiB close
the connection.

The length prefix matters: a stream socket doesn't keep message boundaries, so
one `read` can return half a message or two messages at once.

### Run it

Needs Go, Rust (cargo), Zig 0.17.1, and GCC with make for C and C++.

```sh
./bench.sh                    # build everything, 5 runs per engine, print the medians
./bench.sh -n 500000 -msg hi  # extra flags go to the client
RUNS=10 PIN=0 ./bench.sh      # 10 runs each, no CPU pinning
```

`bench.sh` alternates the engines run by run (Rust, Rust-std, Zig, Zig-raw,
C, C++, Rust, ...) so background noise hits them all equally, and pins the engine and the client to two
different physical cores (`ENGINE_CPU=4`, `CLIENT_CPU=8` by default; check
`lscpu -e` on your machine). It prints every run, then the median of each
column and the range of p99 across runs.

For steadier tail latency (p99 and up), close busy apps while it runs and
switch the CPU governor to `performance` for the duration
(`sudo cpupower frequency-set -g performance`, then back to `powersave`).

Or by hand:

```sh
cd engine && cargo run --release                      # terminal 1
cd engine && cargo run --release --bin engine-std     # or this one
cd engine-zig && zig build run -Doptimize=ReleaseFast # or this one
engine-zig/zig-out/bin/engine-zig-raw                 # or this one (after zig build)
make -C engine-c && engine-c/engine-c                 # or this one
make -C engine-cpp && engine-cpp/engine-cpp           # or this one
cd client && go run . -socket /tmp/zig_engine.sock    # terminal 2
```

Client flags: `-socket` (path), `-n` (timed round trips, default 100000),
`-warmup` (default 1000), `-msg` (payload) and `-csv` (one machine-readable
line, used by `bench.sh`). It checks the reply, then prints the throughput and
the average, p50, p99, p99.9 and max latency.

Zig engine tests: `cd engine-zig && zig build test`.

### Sample result

Fedora, i5-12400F, `performance` governor, engine and client pinned to two
physical cores, median of 10 runs of 1,000,000 round trips each with a
29-byte message (`RUNS=10 ./bench.sh -n 1000000`):

| Engine | Round trips/s | avg | p50 | p99 | p99 range over runs |
|--------|---------------|-----|-----|-----|---------------------|
| Zig (raw syscalls) | ~255k | 3.9 µs | 3.1 µs | 7.9 µs | 7.6–8.5 µs |
| Rust (std threads) | ~255k | 3.9 µs | 3.1 µs | 7.9 µs | 7.6–8.8 µs |
| C (pthreads) | ~253k | 4.0 µs | 3.2 µs | 7.8 µs | 7.6–8.3 µs |
| C++ (std::thread) | ~251k | 4.0 µs | 3.2 µs | 8.0 µs | 7.6–9.3 µs |
| Zig (std.Io threads) | ~241k | 4.2 µs | 4.2 µs | 8.2 µs | 8.0–8.9 µs |
| Rust (tokio) | ~201k | 5.0 µs | 4.7 µs | 8.7 µs | 8.6–9.2 µs |

The thread-per-connection engines written against the OS directly (Zig raw,
Rust std, C, C++) are tied: the language doesn't matter, because most of each
round trip is the kernel waking the other side.

The two Zig engines differ only in the I/O layer. Zig on raw system calls is
at the top; the same work through `std.Io` costs about 6%. Its p50 also landed
in the slower ~4.2 µs mode in 8 of 10 runs, against 2 of 10 for raw Zig and 4
of 10 for C. `std.Io` wraps each system call with cancellation bookkeeping and
goes through the `Io.Reader` / `Io.Writer` interfaces.

tokio adds about 1 µs per round trip for parking a worker and waking it
through epoll; it pays that back when there are thousands of connections, not
with one busy one.

Notes from tuning:

- C and C++ build with `-O3 -march=native`. Zig builds with
  `-Doptimize=ReleaseFast`, which targets the native CPU by default.
- The Rust engines build with `lto = "fat"`, `codegen-units = 1`,
  `panic = "abort"` and `target-cpu=native` (`engine/.cargo/config.toml`),
  because `zig build` targets the native CPU by default. That gained 2–4%.
- tokio's `current_thread` runtime gained about 4% but limits tokio to one
  core, so the engine keeps the default multi-threaded runtime.
- Every thread-based engine makes one read and one write system call per
  message. The C and C++ engines pass the edge tests under AddressSanitizer
  and UndefinedBehaviorSanitizer too, and raw Zig passes them in a Debug
  build (with Zig's safety checks).
- The p50 of the thread-based engines flips between ~3.1 and ~4.2 µs from
  run to run (one mode per run), even with the `performance` governor. It
  comes from the CPU and scheduler, not the engines. Holding the CPU out of
  idle states (`/dev/cpu_dma_latency` = 0) made every engine slower (~5.8 µs)
  and all of them equal, probably because idle hyper-threads then spin and
  take resources from the busy ones.
