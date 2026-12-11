#!/usr/bin/env bash
# Builds the engines and the Go client in release mode, then benchmarks the
# client against each engine: Rust on tokio, Zig on epoll, and Rust (std),
# Zig (std.Io), Zig (raw syscalls), C and C++ on plain threads. Runs alternate
# between the engines so background noise hits them all equally, and the
# summary shows the median of all runs.
#
# Settings (environment variables):
#   RUNS=5          runs per engine
#   PIN=1           pin the engine and the client to fixed CPUs (0 = off)
#   ENGINE_CPU=4    CPU for the engine (with PIN=1)
#   CLIENT_CPU=8    CPU for the client (with PIN=1); use a different physical core
# Extra arguments go to the client, e.g. ./bench.sh -n 200000 -msg hello
set -euo pipefail
cd "$(dirname "$0")"

RUNS=${RUNS:-5}
PIN=${PIN:-1}
ENGINE_CPU=${ENGINE_CPU:-4}
CLIENT_CPU=${CLIENT_CPU:-8}

echo "Building..."
(cd engine-rust && cargo build --release --quiet)
(cd engine-zig && zig build -Doptimize=ReleaseFast)
make -s -C engine-c
make -s -C engine-cpp
(cd client && go build -o client .)

engine_pin=() client_pin=()
if [[ $PIN == 1 ]]; then
    engine_pin=(taskset -c "$ENGINE_CPU")
    client_pin=(taskset -c "$CLIENT_CPU")
    echo "Pinned: engine on CPU $ENGINE_CPU, client on CPU $CLIENT_CPU"
fi

governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)
echo "CPU governor: $governor"
if [[ $governor != performance && $governor != unknown ]]; then
    echo "  (for steadier numbers: sudo cpupower frequency-set -g performance, and set it back after)"
fi

names=(Rust Rust-std Zig Zig-raw Zig-epoll C C++)
bins=(./engine-rust/target/release/engine-rust ./engine-rust/target/release/engine-rust-std ./engine-zig/zig-out/bin/engine-zig
    ./engine-zig/zig-out/bin/engine-zig-raw ./engine-zig/zig-out/bin/engine-zig-epoll ./engine-c/engine-c
    ./engine-cpp/engine-cpp)
socks=(/tmp/rust_engine.sock /tmp/rust_std_engine.sock /tmp/zig_engine.sock /tmp/zig_raw_engine.sock
    /tmp/zig_epoll_engine.sock /tmp/c_engine.sock /tmp/cpp_engine.sock)
pids=()
results=$(mktemp -p "${XDG_RUNTIME_DIR:-/tmp}" uds-bench.XXXXXX)

cleanup() {
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
    wait 2>/dev/null || true
    rm -f "${socks[@]}" "$results"
}
trap cleanup EXIT

for i in "${!names[@]}"; do
    "${engine_pin[@]}" "${bins[$i]}" "${socks[$i]}" >/dev/null &
    pids+=($!)
done
for i in "${!names[@]}"; do
    for _ in $(seq 50); do [[ -S ${socks[$i]} ]] && break; sleep 0.1; done
done

echo
printf '%-9s %-4s %12s %9s %9s %9s %9s %9s\n' engine run "round trips/s" avg p50 p99 p99.9 max
for run in $(seq "$RUNS"); do
    for i in "${!names[@]}"; do
        line=$("${client_pin[@]}" ./client/client -socket "${socks[$i]}" -csv "$@")
        echo "${names[$i]},$line" >>"$results"
        IFS=, read -r rate avg p50 p99 p999 max <<<"$line"
        printf '%-9s %-4s %12s %7.2fµs %7.2fµs %7.2fµs %7.2fµs %7.2fµs\n' "${names[$i]}" "$run" "$rate" \
            "$(bc -l <<<"$avg/1000")" "$(bc -l <<<"$p50/1000")" "$(bc -l <<<"$p99/1000")" \
            "$(bc -l <<<"$p999/1000")" "$(bc -l <<<"$max/1000")"
    done
done

# Median of each column per engine, plus the p99 range to show how noisy the runs were.
echo
echo "Median of $RUNS runs:"
printf '%-9s %12s %9s %9s %9s %9s   %s\n' engine "round trips/s" avg p50 p99 p99.9 "p99 range"
for name in "${names[@]}"; do
    median() { grep "^$name," "$results" | cut -d, -f"$1" | sort -n | awk '{a[NR]=$1} END {print (NR%2 ? a[(NR+1)/2] : (a[NR/2]+a[NR/2+1])/2)}'; }
    lo=$(grep "^$name," "$results" | cut -d, -f5 | sort -n | head -1)
    hi=$(grep "^$name," "$results" | cut -d, -f5 | sort -n | tail -1)
    printf '%-9s %12.0f %7.2fµs %7.2fµs %7.2fµs %7.2fµs   %.2f–%.2fµs\n' "$name" "$(median 2)" \
        "$(bc -l <<<"$(median 3)/1000")" "$(bc -l <<<"$(median 4)/1000")" "$(bc -l <<<"$(median 5)/1000")" \
        "$(bc -l <<<"$(median 6)/1000")" "$(bc -l <<<"$lo/1000")" "$(bc -l <<<"$hi/1000")"
done
