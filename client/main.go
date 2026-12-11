// Command client benchmarks round trips to a UDS engine (Rust or Zig).
//
// Each message is a 4-byte little-endian length followed by that many bytes.
// The engine replies in the same framing with "PROCESSED: [<UPPERCASED>]".
package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"slices"
	"time"
)

func main() {
	socketPath := flag.String("socket", "/tmp/rust_engine.sock", "path of the engine's Unix socket")
	iterations := flag.Int("n", 100_000, "number of timed round trips")
	warmup := flag.Int("warmup", 1_000, "untimed round trips before measuring")
	message := flag.String("msg", "high performance byte payload", "payload to send")
	csv := flag.Bool("csv", false, "print one line: round_trips_per_s,avg_ns,p50_ns,p99_ns,p999_ns,max_ns")
	flag.Parse()

	if *iterations < 1 {
		log.Fatal("-n must be at least 1")
	}

	conn, err := net.Dial("unix", *socketPath)
	if err != nil {
		log.Fatalf("connect to %s: %v", *socketPath, err)
	}
	defer conn.Close()

	payload := []byte(*message)
	request := frame(payload)
	want := []byte("PROCESSED: [" + string(bytes.ToUpper(payload)) + "]")

	r := bufio.NewReaderSize(conn, len(want)+4)
	reply := make([]byte, len(want))

	roundTrip := func() {
		if _, err := conn.Write(request); err != nil {
			log.Fatalf("write: %v", err)
		}
		var header [4]byte
		if _, err := io.ReadFull(r, header[:]); err != nil {
			log.Fatalf("read reply length: %v", err)
		}
		if n := binary.LittleEndian.Uint32(header[:]); int(n) != len(want) {
			log.Fatalf("reply length %d, want %d", n, len(want))
		}
		if _, err := io.ReadFull(r, reply); err != nil {
			log.Fatalf("read reply: %v", err)
		}
	}

	// Check the reply once, then warm up the socket, the scheduler and the CPU caches.
	roundTrip()
	if !bytes.Equal(reply, want) {
		log.Fatalf("unexpected reply %q, want %q", reply, want)
	}
	for range *warmup {
		roundTrip()
	}

	samples := make([]time.Duration, *iterations)
	start := time.Now()
	for i := range samples {
		t := time.Now()
		roundTrip()
		samples[i] = time.Since(t)
	}
	total := time.Since(start)

	// Make sure the last reply was right too, outside the timed loop.
	if !bytes.Equal(reply, want) {
		log.Fatalf("unexpected reply %q, want %q", reply, want)
	}

	slices.Sort(samples)
	pct := func(p float64) time.Duration { return samples[int(p*float64(len(samples)-1))] }
	avg := total / time.Duration(*iterations)
	rate := float64(*iterations) / total.Seconds()

	if *csv {
		fmt.Printf("%.0f,%d,%d,%d,%d,%d\n", rate, avg.Nanoseconds(), pct(0.50).Nanoseconds(),
			pct(0.99).Nanoseconds(), pct(0.999).Nanoseconds(), samples[len(samples)-1].Nanoseconds())
		return
	}

	fmt.Printf("Socket:   %s\n", *socketPath)
	fmt.Printf("Reply:    %s\n", reply)
	fmt.Printf("Messages: %d in %v (%.0f round trips/s)\n",
		*iterations, total.Round(time.Millisecond), rate)
	fmt.Printf("Latency:  avg %v  p50 %v  p99 %v  p99.9 %v  max %v\n",
		avg, pct(0.50), pct(0.99), pct(0.999), samples[len(samples)-1])
}

// frame prefixes payload with its length as a 4-byte little-endian integer.
func frame(payload []byte) []byte {
	out := binary.LittleEndian.AppendUint32(make([]byte, 0, 4+len(payload)), uint32(len(payload)))
	return append(out, payload...)
}
