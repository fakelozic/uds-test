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
./bench.sh                    # build everything, run the client against both engines
./bench.sh -n 500000 -msg hi  # extra flags go to the client
```

Or by hand:

```sh
cd engine && cargo run --release                      # terminal 1
cd engine-zig && zig build run -Doptimize=ReleaseFast # or this one
cd client && go run . -socket /tmp/zig_engine.sock    # terminal 2
```

Client flags: `-socket` (path), `-n` (timed round trips, default 100000),
`-warmup` (default 1000) and `-msg` (payload). It checks the reply, then
prints the throughput and the average, p50, p99, p99.9 and max latency.

Zig engine tests: `cd engine-zig && zig build test`.

### Sample result

Fedora, i5-12400F, 100,000 round trips of a 29-byte message:

| Engine | Round trips/s | avg | p50 | p99 |
|--------|---------------|-----|-----|-----|
| Rust | ~208k | 4.8 µs | 4.8 µs | 6.8 µs |
| Zig | ~240k | 4.2 µs | 3.7 µs | 8.3 µs |

Most of each round trip is the kernel and the scheduler waking the other side,
so the numbers move a little between runs.
