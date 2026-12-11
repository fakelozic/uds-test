#!/usr/bin/env bash
# Builds both engines and the Go client in release mode, then runs the
# client against each engine in turn. Extra arguments go to the client,
# e.g. ./bench.sh -n 200000 -msg "hello"
set -euo pipefail
cd "$(dirname "$0")"

echo "Building..."
(cd engine && cargo build --release --quiet)
(cd engine-zig && zig build -Doptimize=ReleaseFast)
(cd client && go build -o client .)

run() {
    local name=$1 bin=$2 sock=$3
    shift 3
    "$bin" "$sock" >/dev/null &
    local pid=$!
    # Wait for the socket to appear (up to 5 s).
    for _ in $(seq 50); do [[ -S $sock ]] && break; sleep 0.1; done
    echo
    echo "=== Go client -> $name engine"
    ./client/client -socket "$sock" "$@" || true
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null || true
    rm -f "$sock"
}

run Rust ./engine/target/release/engine /tmp/rust_engine.sock "$@"
run Zig ./engine-zig/zig-out/bin/engine-zig /tmp/zig_engine.sock "$@"
