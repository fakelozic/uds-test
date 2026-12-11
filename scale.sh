#!/usr/bin/env bash
# "Real-world" scale test: every engine under a growing number of clients,
# with mixed message sizes and real CPU work per message (see the README).
#
# For each run, each level and each engine (engines alternate, so background
# noise hits them all equally), the client keeps LEVEL connections busy for
# DURATION after a WARMUP, and checks every reply. The summary shows the
# median of all runs per level.
#
# Settings (environment variables):
#   LEVELS="1 10 100 1000"   connections open at once
#   DURATION=10s WARMUP=1s   timed part and untimed warm-up of each measurement
#   RUNS=3                   runs per engine per level
#   ENGINE_CPUS=2-5          CPUs for the engines (taskset list)
#   CLIENT_CPUS=6-9          CPUs for the client; keep them apart from the engines'
set -euo pipefail
cd "$(dirname "$0")"

LEVELS=${LEVELS:-"1 10 100 1000"}
DURATION=${DURATION:-10s}
WARMUP=${WARMUP:-1s}
RUNS=${RUNS:-3}
ENGINE_CPUS=${ENGINE_CPUS:-2-5}
CLIENT_CPUS=${CLIENT_CPUS:-6-9}

echo "Building..."
(cd engine-rust && cargo build --release --quiet)
(cd engine-zig && zig build -Doptimize=ReleaseFast)
make -s -C engine-c
make -s -C engine-cpp
(cd client && go build -o client .)

echo "Engines on CPUs $ENGINE_CPUS, client on CPUs $CLIENT_CPUS"
echo "CPU governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)"
echo "Levels: $LEVELS connections; $DURATION each after a $WARMUP warm-up; $RUNS runs"

names=(Rust Rust-std Zig Zig-raw Zig-epoll C C++)
bins=(./engine-rust/target/release/engine-rust ./engine-rust/target/release/engine-rust-std ./engine-zig/zig-out/bin/engine-zig
    ./engine-zig/zig-out/bin/engine-zig-raw ./engine-zig/zig-out/bin/engine-zig-epoll ./engine-c/engine-c
    ./engine-cpp/engine-cpp)
socks=(/tmp/rust_engine.sock /tmp/rust_std_engine.sock /tmp/zig_engine.sock /tmp/zig_raw_engine.sock
    /tmp/zig_epoll_engine.sock /tmp/c_engine.sock /tmp/cpp_engine.sock)
pids=()
results=$(mktemp -p "${XDG_RUNTIME_DIR:-/tmp}" uds-scale.XXXXXX)

cleanup() {
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
    wait 2>/dev/null || true
    rm -f "${socks[@]}" "$results"
}
trap cleanup EXIT

for i in "${!names[@]}"; do
    taskset -c "$ENGINE_CPUS" "${bins[$i]}" "${socks[$i]}" >/dev/null &
    pids+=($!)
done
for i in "${!names[@]}"; do
    for _ in $(seq 50); do [[ -S ${socks[$i]} ]] && break; sleep 0.1; done
done

# Formats nanoseconds as µs or ms.
fmt_ns() { awk -v ns="$1" 'BEGIN { if (ns >= 1000000) printf "%.2fms", ns / 1e6; else printf "%.1fµs", ns / 1e3 }'; }

for run in $(seq "$RUNS"); do
    for level in $LEVELS; do
        for i in "${!names[@]}"; do
            line=$(taskset -c "$CLIENT_CPUS" ./client/client -socket "${socks[$i]}" -conns "$level" \
                -duration "$DURATION" -warmup "$WARMUP" -mix -csv)
            echo "${names[$i]},$level,$line" >>"$results"
            IFS=, read -r rate avg p50 p99 p999 max <<<"$line"
            printf 'run %s  %4s conns  %-9s %8s/s  p50 %9s  p99 %9s\n' "$run" "$level" "${names[$i]}" "$rate" \
                "$(fmt_ns "$p50")" "$(fmt_ns "$p99")"
        done
    done
done

echo
echo "Median of $RUNS runs (round trips/s, then latency):"
for level in $LEVELS; do
    echo
    echo "$level connection(s):"
    printf '  %-9s %14s %10s %10s %10s\n' engine "round trips/s" p50 p99 p99.9
    for name in "${names[@]}"; do
        median() { grep "^$name,$level," "$results" | cut -d, -f"$1" | sort -n |
            awk '{a[NR]=$1} END {print (NR%2 ? a[(NR+1)/2] : (a[NR/2]+a[NR/2+1])/2)}'; }
        printf '  %-9s %14.0f %10s %10s %10s\n' "$name" "$(median 3)" "$(fmt_ns "$(median 5)")" \
            "$(fmt_ns "$(median 6)")" "$(fmt_ns "$(median 7)")"
    done
done
