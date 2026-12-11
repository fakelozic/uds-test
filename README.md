## Testing UDS (Unix Domain Sockets) with Go, Rust, Zig, C and C++

A Go client sends messages over a Unix domain socket to an "engine" and times
the round trips. There are six engines that behave the same way:

| Folder | Engine | Default socket |
|--------|--------|----------------|
| `engine-rust/` (`src/main.rs`) | Rust (tokio, one task per connection) | `/tmp/rust_engine.sock` |
| `engine-rust/` (`src/bin/engine-rust-std.rs`) | Rust (std only, one thread per connection) | `/tmp/rust_std_engine.sock` |
| `engine-zig/` (`src/main.zig`) | Zig 0.17 (`std.Io`, one thread per connection) | `/tmp/zig_engine.sock` |
| `engine-zig/` (`src/raw.zig`) | Zig 0.17 (raw Linux system calls, one thread per connection) | `/tmp/zig_raw_engine.sock` |
| `engine-c/` | C17 (POSIX sockets, one pthread per connection) | `/tmp/c_engine.sock` |
| `engine-cpp/` | C++23 (POSIX sockets, one `std::thread` per connection) | `/tmp/cpp_engine.sock` |
| `client/` | Go benchmark client | |

### Protocol

Every message, in both directions, is a 4-byte little-endian length followed
by that many bytes. The engine replies to `hello` with
`PROCESSED: [HELLO] <hash>`, where `<hash>` is 16 lowercase hex digits of a
64-bit FNV-1a hash run over the payload 4 times in a row (the per-message "CPU
work"; the hash keeps running from one round to the next, so no round can be
skipped). A connection stays open for any number of messages. Payloads over
64 KiB close the connection. The client checks every reply byte for byte.

The length prefix matters: a stream socket doesn't keep message boundaries, so
one `read` can return half a message or two messages at once.

### Run it

Needs Go, Rust (cargo), Zig 0.17.1, and GCC with make for C and C++.

Two benchmarks:

- `bench.sh`: latency. One connection, one small message at a time.
- `scale.sh`: "real world". Many connections at once, mixed message sizes,
  fixed time per measurement (see "Scale test" below).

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
cd engine-rust && cargo run --release                 # terminal 1
cd engine-rust && cargo run --release --bin engine-rust-std  # or this one
cd engine-zig && zig build run -Doptimize=ReleaseFast # or this one
engine-zig/zig-out/bin/engine-zig-raw                 # or this one (after zig build)
make -C engine-c && engine-c/engine-c                 # or this one
make -C engine-cpp && engine-cpp/engine-cpp           # or this one
cd client && go run . -socket /tmp/zig_engine.sock    # terminal 2
```

Client flags: `-socket` (path), `-conns` (connections at once, default 1),
`-n` (timed round trips per connection, default 100000), `-duration` (run for
a fixed time instead of `-n`), `-warmup` (untimed, default 1s), `-msg`
(payload), `-mix` (realistic message sizes instead of `-msg`) and `-csv` (one
machine-readable line, used by the scripts). It checks every reply, then
prints the throughput and the average, p50, p99, p99.9 and max latency.

Zig engine tests: `cd engine-zig && zig build test`.

### Sample result

Fedora, i5-12400F, `performance` governor, engine and client pinned to two
physical cores, median of 10 runs of 1,000,000 round trips each with a
29-byte message (`RUNS=10 ./bench.sh -n 1000000`). Measured before the hash
work was added; on a 29-byte message it adds well under 0.1 µs.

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

### Scale test

`scale.sh` puts every engine under 1, 10, 100 and 1,000 clients at once. Each
client sends its next message as soon as the reply arrives. Message sizes
follow a fixed mix like real traffic: 70% are 64–512 B, 25% are 1–8 KiB and 5%
are 16–64 KiB (about 3.4 KiB on average), so each message costs about 12 µs of
hashing. Every measurement runs for 10 s after a 1 s warm-up.

```sh
./scale.sh                                   # 4 levels x 6 engines x 3 runs, ~14 minutes
LEVELS="100 1000" DURATION=5s RUNS=1 ./scale.sh
```

Result (`performance` governor, engines on logical CPUs 2–5, client on 6–9,
i.e. two physical cores each, median of 3 runs):

| Engine | 1 conn | 10 conns | 100 conns | 1000 conns | p99 at 100 | p99 at 1000 |
|--------|-------:|---------:|----------:|-----------:|-----------:|------------:|
| Rust (tokio) | 48k/s | **225k/s** | **236k/s** | **218k/s** | **0.95 ms** | **17 ms** |
| Rust (std threads) | 49k/s | 203k/s | 209k/s | 192k/s | 5.8 ms | 69 ms |
| C (pthreads) | 48k/s | 213k/s | 217k/s | 198k/s | 5.6 ms | 62 ms |
| C++ (std::thread) | 48k/s | 213k/s | 217k/s | 198k/s | 5.6 ms | 61 ms |
| Zig (raw syscalls) | 46k/s | 179k/s | 182k/s | 173k/s | 6.9 ms | 74 ms |
| Zig (std.Io threads) | 46k/s | 179k/s | 181k/s | 172k/s | 6.9 ms | 74 ms |

What changes under real load:

- **tokio wins once there are many clients.** It runs 4 worker threads (one
  per CPU it's given) and switches between connections inside them. The
  thread-per-connection engines run up to 1,000 OS threads on 4 CPUs, and the
  kernel's switching between them costs throughput and, above all, fairness:
  their median is lower, but their slowest 1% is 4–6× worse (p99 of 62–74 ms
  against 17 ms at 1,000 clients). This is the case tokio is built for.
- **The `std.Io` layer stops mattering.** Both Zig engines are equal here: when
  each message carries real work, a few nanoseconds per system call vanish.
- **Zig is about 15% behind C on throughput,** and both Zig engines are, so it
  comes from the compute part (the hash and uppercase loops), not the I/O.
  The cause hasn't been pinned down yet.
- With one client, all six are within about 5%: one connection can only use
  one CPU, and the hashing sets the pace.

Notes from tuning:

- C and C++ build with `-O3 -march=native`. Zig builds with
  `-Doptimize=ReleaseFast`, which targets the native CPU by default.
- The Rust engines build with `lto = "fat"`, `codegen-units = 1`,
  `panic = "abort"` and `target-cpu=native` (`engine-rust/.cargo/config.toml`),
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
