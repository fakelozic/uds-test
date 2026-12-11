## Testing UDS (Unix Domain Sockets) with Go, Rust and Zig

A Go client sends messages over a Unix domain socket to an "engine" and times
the round trips. There are two engines that behave the same way:

| Folder | Engine | Default socket |
|--------|--------|----------------|
| `engine/` | Rust (tokio, one task per connection) | `/tmp/rust_engine.sock` |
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

`bench.sh` alternates the engines run by run (Rust, Zig, Rust, Zig, ...) so
background noise hits both equally, and pins the engine and the client to two
different physical cores (`ENGINE_CPU=4`, `CLIENT_CPU=8` by default; check
`lscpu -e` on your machine). It prints every run, then the median of each
column and the range of p99 across runs.

For steadier tail latency (p99 and up), close busy apps while it runs and
switch the CPU governor to `performance` for the duration
(`sudo cpupower frequency-set -g performance`, then back to `powersave`).

Or by hand:

```sh
cd engine && cargo run --release                      # terminal 1
cd engine-zig && zig build run -Doptimize=ReleaseFast # or this one
cd client && go run . -socket /tmp/zig_engine.sock    # terminal 2
```

Client flags: `-socket` (path), `-n` (timed round trips, default 100000),
`-warmup` (default 1000), `-msg` (payload) and `-csv` (one machine-readable
line, used by `bench.sh`). It checks the reply, then prints the throughput and
the average, p50, p99, p99.9 and max latency.

Zig engine tests: `cd engine-zig && zig build test`.

### Sample result

Fedora, i5-12400F, `powersave` governor, pinned, median of 5 runs of 100,000
round trips with a 29-byte message:

| Engine | Round trips/s | avg | p50 | p99 | p99 range over runs |
|--------|---------------|-----|-----|-----|---------------------|
| Rust | ~205k | 4.9 µs | 4.6 µs | 8.5 µs | 8.2–10.4 µs |
| Zig | ~249k | 4.0 µs | 3.2 µs | 7.9 µs | 7.7–11.0 µs |

Zig is consistently faster at the median. The p99 ranges overlap, so the
tails are about the same: most of each round trip is the kernel and the
scheduler waking the other side, and one busy moment on the desktop moves p99
more than the engine does.
