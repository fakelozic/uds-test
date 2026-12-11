// Command client benchmarks round trips to a UDS engine.
//
// Each message is a 4-byte little-endian length followed by that many bytes.
// The engine replies in the same framing with
// "PROCESSED: [<UPPERCASED>] <16-hex work hash>", and the client checks every
// reply in full.
//
// It runs -conns connections at once, each sending its next message as soon
// as the last reply arrives, either -n messages per connection or for
// -duration. With -mix the messages vary in size like real traffic.
package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math/rand/v2"
	"net"
	"slices"
	"sync"
	"syscall"
	"time"
)

// workRounds must match the engines: how many times the hash runs over the payload.
const workRounds = 4

func main() {
	socketPath := flag.String("socket", "/tmp/rust_engine.sock", "path of the engine's Unix socket")
	conns := flag.Int("conns", 1, "connections open at once, each with its own goroutine")
	n := flag.Int("n", 100_000, "timed round trips per connection (ignored with -duration)")
	duration := flag.Duration("duration", 0, "run for this long instead of -n round trips")
	warmup := flag.Duration("warmup", time.Second, "untimed warm-up before measuring")
	msgFlag := flag.String("msg", "high performance byte payload", "payload to send (without -mix)")
	mix := flag.Bool("mix", false, "send a realistic mix of message sizes instead of -msg")
	csv := flag.Bool("csv", false, "print one line: round_trips_per_s,avg_ns,p50_ns,p99_ns,p999_ns,max_ns")
	flag.Parse()

	if *conns < 1 || (*duration <= 0 && *n < 1) {
		log.Fatal("-conns and -n (or -duration) must be at least 1")
	}

	var pool []message
	if *mix {
		pool = mixedPool(1024)
	} else {
		pool = []message{newMessage([]byte(*msgFlag))}
	}

	// Connect everything before the clock starts.
	workers := make([]*worker, *conns)
	for i := range workers {
		conn, err := dial(*socketPath)
		if err != nil {
			log.Fatalf("connect %d to %s: %v", i, *socketPath, err)
		}
		defer conn.Close()
		workers[i] = newWorker(conn, pool, uint64(i))
	}

	// Phases: warm-up (not recorded), then the timed run.
	var wg sync.WaitGroup
	run := func(record bool, until time.Time, count int) time.Duration {
		start := time.Now()
		for _, w := range workers {
			wg.Go(func() { w.loop(record, until, count) })
		}
		wg.Wait()
		return time.Since(start)
	}
	if *warmup > 0 {
		run(false, time.Now().Add(*warmup), 0)
	}
	var total time.Duration
	if *duration > 0 {
		total = run(true, time.Now().Add(*duration), 0)
	} else {
		total = run(true, time.Time{}, *n)
	}

	var samples []time.Duration
	for _, w := range workers {
		samples = append(samples, w.samples...)
	}
	if len(samples) == 0 {
		log.Fatal("no round trips completed")
	}
	slices.Sort(samples)
	pct := func(p float64) time.Duration { return samples[int(p*float64(len(samples)-1))] }
	var sum time.Duration
	for _, s := range samples {
		sum += s
	}
	avg := sum / time.Duration(len(samples))
	rate := float64(len(samples)) / total.Seconds()

	if *csv {
		fmt.Printf("%.0f,%d,%d,%d,%d,%d\n", rate, avg.Nanoseconds(), pct(0.50).Nanoseconds(),
			pct(0.99).Nanoseconds(), pct(0.999).Nanoseconds(), samples[len(samples)-1].Nanoseconds())
		return
	}

	fmt.Printf("Socket:      %s\n", *socketPath)
	fmt.Printf("Connections: %d   Messages: %s\n", *conns, map[bool]string{true: "mixed sizes", false: fmt.Sprintf("%q", *msgFlag)}[*mix])
	fmt.Printf("Round trips: %d in %v (%.0f round trips/s)\n", len(samples), total.Round(time.Millisecond), rate)
	fmt.Printf("Latency:     avg %v  p50 %v  p99 %v  p99.9 %v  max %v\n",
		avg, pct(0.50), pct(0.99), pct(0.999), samples[len(samples)-1])
}

// message is one request, framed, with the exact reply the engine must send.
type message struct {
	request []byte
	reply   []byte
}

func newMessage(payload []byte) message {
	var reply []byte
	reply = append(reply, "PROCESSED: ["...)
	reply = append(reply, bytes.ToUpper(payload)...)
	reply = append(reply, "] "...)
	reply = fmt.Appendf(reply, "%016x", workHash(payload))
	return message{request: frame(payload), reply: reply}
}

// mixedPool makes count messages with a size mix like real traffic:
// 70% 64–512 B, 25% 1–8 KiB, 5% 16–64 KiB. The seed is fixed, so every
// engine gets the same messages.
func mixedPool(count int) []message {
	rng := rand.New(rand.NewPCG(1, 2))
	const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789 "
	pool := make([]message, count)
	for i := range pool {
		var size int
		switch p := rng.IntN(100); {
		case p < 70:
			size = 64 + rng.IntN(512-64+1)
		case p < 95:
			size = 1024 + rng.IntN(8*1024-1024+1)
		default:
			size = 16*1024 + rng.IntN(64*1024-16*1024+1)
		}
		payload := make([]byte, size)
		for j := range payload {
			payload[j] = alphabet[rng.IntN(len(alphabet))]
		}
		pool[i] = newMessage(payload)
	}
	return pool
}

// workHash is 64-bit FNV-1a over payload, workRounds times in a row.
func workHash(payload []byte) uint64 {
	h := uint64(0xcbf29ce484222325)
	for range workRounds {
		for _, b := range payload {
			h ^= uint64(b)
			h *= 0x100000001b3
		}
	}
	return h
}

// frame prefixes payload with its length as a 4-byte little-endian integer.
func frame(payload []byte) []byte {
	out := binary.LittleEndian.AppendUint32(make([]byte, 0, 4+len(payload)), uint32(len(payload)))
	return append(out, payload...)
}

// dial connects, retrying briefly if the engine's accept queue is full.
func dial(path string) (net.Conn, error) {
	for attempt := 0; ; attempt++ {
		conn, err := net.Dial("unix", path)
		if err == nil || attempt == 200 || !errors.Is(err, syscall.EAGAIN) {
			return conn, err
		}
		time.Sleep(5 * time.Millisecond)
	}
}

type worker struct {
	conn    net.Conn
	r       *bufio.Reader
	pool    []message
	rng     *rand.Rand
	reply   []byte
	samples []time.Duration
}

func newWorker(conn net.Conn, pool []message, seed uint64) *worker {
	return &worker{
		conn: conn,
		r:    bufio.NewReaderSize(conn, 64*1024+64),
		pool: pool,
		rng:  rand.New(rand.NewPCG(seed, 99)),
	}
}

// loop sends messages until the deadline (or count round trips), checking every reply.
func (w *worker) loop(record bool, until time.Time, count int) {
	for i := 0; ; i++ {
		if until.IsZero() {
			if i == count {
				return
			}
		} else if i%16 == 0 && time.Now().After(until) {
			return
		}
		m := &w.pool[w.rng.IntN(len(w.pool))]
		t := time.Now()
		w.roundTrip(m)
		if record {
			w.samples = append(w.samples, time.Since(t))
		}
	}
}

func (w *worker) roundTrip(m *message) {
	if _, err := w.conn.Write(m.request); err != nil {
		log.Fatalf("write: %v", err)
	}
	var header [4]byte
	if _, err := io.ReadFull(w.r, header[:]); err != nil {
		log.Fatalf("read reply length: %v", err)
	}
	if got := binary.LittleEndian.Uint32(header[:]); int(got) != len(m.reply) {
		log.Fatalf("reply length %d, want %d", got, len(m.reply))
	}
	if cap(w.reply) < len(m.reply) {
		w.reply = make([]byte, len(m.reply))
	}
	reply := w.reply[:len(m.reply)]
	if _, err := io.ReadFull(w.r, reply); err != nil {
		log.Fatalf("read reply: %v", err)
	}
	if !bytes.Equal(reply, m.reply) {
		log.Fatalf("unexpected reply %.60q..., want %.60q...", reply, m.reply)
	}
}
