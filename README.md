## Testing UDS (Unix Domain Sockets) with Go, Rust, Zig, C and C++

A Go client sends messages over a Unix domain socket to an "engine" and times
the round trips. There are seven engines that behave the same way:

| Folder | Engine | Default socket |
|--------|--------|----------------|
| `engine-rust/` (`src/main.rs`) | Rust (tokio, one task per connection) | `/tmp/rust_engine.sock` |
| `engine-rust/` (`src/bin/engine-rust-std.rs`) | Rust (std only, one thread per connection) | `/tmp/rust_std_engine.sock` |
| `engine-zig/` (`src/main.zig`) | Zig 0.17 (`std.Io`, one thread per connection) | `/tmp/zig_engine.sock` |
| `engine-zig/` (`src/raw.zig`) | Zig 0.17 (raw Linux system calls, one thread per connection) | `/tmp/zig_raw_engine.sock` |
| `engine-zig/` (`src/epoll.zig`) | Zig 0.17 (epoll, one worker thread per CPU, like tokio) | `/tmp/zig_epoll_engine.sock` |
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
engine-zig/zig-out/bin/engine-zig-epoll               # or this one (after zig build)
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
i.e. two physical cores each, median of 3 runs; sorted by the 1,000-client
throughput; engines within about 1% share a row):

| Engine | 1 conn | 10 conns | 100 conns | 1000 conns | p99 at 100 | p99 at 1000 |
|--------|-------:|---------:|----------:|-----------:|-----------:|------------:|
| Zig (epoll workers) | 51k/s | 228k/s | **251k/s** | **231k/s** | 1.09 ms | **6.0 ms** |
| Rust (tokio) | 50k/s | **231k/s** | 238k/s | 222k/s | **0.93 ms** | 17 ms |
| C (pthreads) ≈ C++ (std::thread) | 51k/s | 215k/s | 219k/s | 201–202k/s | 5.6–5.9 ms | 56–58 ms |
| Zig (raw syscalls) ≈ Zig (std.Io threads) | 52k/s | 209k/s | 212–213k/s | 197–198k/s | 5.7 ms | 56–58 ms |
| Rust (std threads) | 52k/s | 210k/s | 212k/s | 194k/s | 5.5 ms | 59 ms |

What changes under real load:

- **Event-driven engines win once there are many clients.** tokio and the
  epoll Zig engine run one worker thread per CPU (4 here) and switch between
  connections inside them. The thread-per-connection engines run up to 1,000
  OS threads on 4 CPUs, and the kernel's switching between them costs
  throughput and, above all, fairness: their median is lower, but their
  slowest 1% is about 10× worse than the epoll engine's at 1,000 clients.
- **The epoll Zig engine leads from 100 clients up**, about 5% ahead of tokio
  on throughput, with the tightest tail of all (p99 6 ms at 1,000 clients
  against tokio's 17 ms): each worker serves its ready connections in turn,
  one read each per round, so nobody waits long. tokio is a hair ahead at 10
  clients.
- **The thread-per-connection engines are all within about 4%** (C and C++
  slightly ahead), whatever the language.
- With one client, all seven are within about 4%: one connection can only use
  one CPU, and the hashing sets the pace.

#### Zig 0.16/0.17 don't auto-vectorize (and how the engines handle it)

In the first scale runs every Zig engine was 5–15% behind C. Timing the
per-message work alone showed the hash was identical (about 4 ns per payload
byte in every language) but the uppercase loop was not: Zig's
`std.ascii.upperString` ran at 0.33 ns/byte against 0.03 in C. The assembly
showed why: no SIMD instructions at all. Zig 0.16 and 0.17 switch off LLVM's
loop vectorizer to work around an LLVM miscompile (0.17.0 release notes, "Loop
Vectorization Disabled to Work Around Regression"); it returns in 0.18. Even a
plain byte-sum loop stays scalar.

The Zig engines now uppercase with explicit SIMD (`@Vector` + `@select` in
`engine-zig/src/proto.zig`, tested against `std.ascii.upperString` on every
byte value and length). That alone lifted threaded Zig from ~181k to ~213k
round trips/s at 100 clients and the epoll engine from ~208k to ~251k.

What the hot loops compile to (x86-64, `-march=native` or the Zig default):

| Loop | Zig 0.17 (LLVM) | C / C++ (GCC 16) | Rust (LLVM) |
|------|-----------------|------------------|-------------|
| FNV hash | unrolled 8 bytes × 4 rounds, scalar `imul` | 6-instruction scalar loop | unrolled like Zig |
| uppercase | 32-byte `ymm` loop (explicit `@Vector`) | auto-vectorized `ymm` loop | auto-vectorized, unrolled `ymm` |

The hash can't be vectorized in any language (each byte depends on the last
result), so LLVM's unrolling and GCC's tight loop run at the same speed.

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
