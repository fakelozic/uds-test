package main

import (
	"fmt"
	"log"
	"net"
	"time"
)

// func main() {
// 	socketPath := "/tmp/rust_engine.sock"

// 	// 1. Connect to Rust via Unix Domain Socket
// 	conn, err := net.Dial("unix", socketPath)
// 	if err != nil {
// 		log.Fatalf("Failed to connect to Rust UDS: %v", err)
// 	}
// 	defer conn.Close()

// 	payload := "high performance byte payload"

// 	// Measure round-trip execution latency!
// 	start := time.Now()

// 	// 2. Send bytes to Rust
// 	_, err = conn.Write([]byte(payload))
// 	if err != nil {
// 		log.Fatalf("Failed to write to UDS: %v", err) // 	}
// 	// 3. Read response bytes from Rust
// 	buffer := make([]byte, 1024)
// 	n, err := conn.Read(buffer)
// 	if err != nil {
// 		log.Fatalf("Failed to read from UDS: %v", err)
// 	}
// 	elapsed := time.Since(start)

// 	fmt.Printf("Go Sent: %s\n", payload)
// 	fmt.Printf("Go Received: %s\n", string(buffer[:n]))
// 	fmt.Printf("Round-Trip Latency: %v (%d Microseconds! and %d Nanoseconds!)\n", elapsed, elapsed.Microseconds(), elapsed.Nanoseconds())
// }

func main() {
	socketPath := "/tmp/rust_engine.sock"

	// 1. Dial ONCE(Establish connection before timer status)
	conn, err := net.Dial("unix", socketPath)
	if err != nil {
		log.Fatalf("Failed to connect: %v", err)
	}
	defer conn.Close()

	payload := []byte("high performance byte payload")
	buffer := make([]byte, 1024)

	// 2. Warm up the socket and CPU core
	conn.Write(payload)
	conn.Read(buffer)

	iterations := 100_000

	// 3. Benchmark 100_000 round-trips over the ALREADY OPEN socket!
	start := time.Now()

	for range iterations {
		conn.Write(payload)
		conn.Read(buffer)
	}

	totalTime := time.Since(start)
	avgLatency := totalTime / time.Duration(iterations)

	fmt.Printf("Total time for %d messages: %v\n", iterations, totalTime)
	fmt.Printf("Average Per-Message Latency: %v (%d Nanoseconds!)\n", avgLatency, avgLatency.Nanoseconds())
}
