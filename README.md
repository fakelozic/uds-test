## Testing UDS (Unix Domain Sockets) with Go, Rust and Zig

A Go client sends messages over a Unix domain socket to an "engine" and times
the round trips. There are three engines that behave the same way:

| Folder | Engine | Default socket |
|--------|--------|----------------|
| `engine/` (`src/main.rs`) | Rust (tokio, one task per connection) | `/tmp/rust_engine.sock` |
| `engine/` (`src/bin/engine-std.rs`) | Rust (std only, one thread per connection) | `/tmp/rust_std_engine.sock` |
| `engine-zig/` | Zig 0.17 (`std.Io`, one thread per connection) | `/tmp/zig_engine.sock` |
| `client/` | Go benchmark client | |

### Protocol

Every message, in both directions, is a 4-byte little-endian length followed
by that many bytes. The engine replies to `hello` with `PROCESSED: [HELLO]`.
A connection stays open for any number of messages. Payloads over 64 KiB close
the connection.

The length prefix matters: a stream socket doesn't keep message boundaries, so
one `read` can return half a message or two messages at once.

### Run it

Needs Go, Rust (cargo) and Zig 0.17.1.

```sh
./bench.sh                    # build everything, 5 runs per engine, print the medians
./bench.sh -n 500000 -msg hi  # extra flags go to the client
RUNS=10 PIN=0 ./bench.sh      # 10 runs each, no CPU pinning
```

`bench.sh` alternates the engines run by run (Rust, Rust-std, Zig, Rust, ...)
so background noise hits them all equally, and pins the engine and the client to two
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
| Rust (tokio) | ~209k | 4.8 µs | 4.6 µs | 8.4 µs | 8.1–8.8 µs |
| Rust (std threads) | ~264k | 3.8 µs | 3.1 µs | 7.6 µs | 7.4–8.1 µs |
| Zig (std.Io threads) | ~249k | 4.0 µs | 3.1–4.3 µs | 7.8 µs | 7.6–8.3 µs |

The gap is the I/O model, not the language: Rust with plain blocking threads
is as fast as Zig with blocking threads (within noise; Rust std was ahead by
about 5% here). tokio adds about 1 µs per round trip for parking a worker and
waking it through epoll; it pays that back when there are thousands of
connections, not with one busy one.

Notes from tuning:

- The Rust engines build with `lto = "fat"`, `codegen-units = 1`,
  `panic = "abort"` and `target-cpu=native` (`engine/.cargo/config.toml`),
  because `zig build` targets the native CPU by default. That gained 2–4%.
- tokio's `current_thread` runtime gained about 4% but limits tokio to one
  core, so the engine keeps the default multi-threaded runtime.
- All three engines make one read and one write system call per message.
- The p50 of both thread-based engines flips between ~3.1 and ~4.2 µs from
  run to run (one mode per run), even with the `performance` governor. It
  comes from the CPU and scheduler, not the engines. Holding the CPU out of
  idle states (`/dev/cpu_dma_latency` = 0) made every engine slower (~5.8 µs)
  and all three equal, probably because idle hyper-threads then spin and
  take resources from the busy ones.
