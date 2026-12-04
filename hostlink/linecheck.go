package main

// Line check (the owner's pick, 4 Dec 2026). Once per new network, before its first stream there,
// a Lamina measures its line to this PC over Lamina Link: how fast this PC can send to it (that is
// the stream's direction), how fast it can send back, and how much the round trip grows while the
// line is busy (bufferbloat, as the Waveform test grades it). That sets where its stream starts
// and the ceiling its adaptive bitrate keeps under.
//
//   tcp 47903  GET  /v1/line/down?seconds=5   this PC sends as fast as it can for that long
//              POST /v1/line/up                the Lamina sends; the answer says how much arrived
//   udp 47904  echo                            round trips, measured during both
// Lamina Link only, and only for Laminas (the same caller check as pairing and lock).

import (
	"context"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

const (
	linePort    = 47904
	lineMaxSecs = 10
	lineMaxConn = 8
)

type lineHandler struct {
	caller func(ctx context.Context, remote string) (string, bool)
	open   atomic.Int32
}

var lineChunk = func() []byte { // not compressible (nothing on the way compresses, but be sure)
	b := make([]byte, 64<<10)
	x := uint32(2463534242)
	for i := range b {
		x ^= x << 13
		x ^= x >> 17
		x ^= x << 5
		b[i] = byte(x)
	}
	return b
}()

func (h *lineHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	node, ok := h.caller(r.Context(), r.RemoteAddr)
	if !ok {
		log.Printf("line check: refused %s (%q is not a Lamina)", r.RemoteAddr, node)
		http.Error(w, "denied", http.StatusForbidden)
		return
	}
	if h.open.Add(1) > lineMaxConn {
		h.open.Add(-1)
		http.Error(w, "busy", http.StatusTooManyRequests)
		return
	}
	defer h.open.Add(-1)
	switch {
	case r.Method == http.MethodGet && r.URL.Path == "/v1/line/down":
		secs, _ := strconv.Atoi(r.URL.Query().Get("seconds"))
		if secs < 1 || secs > lineMaxSecs {
			secs = 5
		}
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Header().Set("Cache-Control", "no-store")
		end := time.Now().Add(time.Duration(secs) * time.Second)
		var n int64
		for time.Now().Before(end) {
			k, err := w.Write(lineChunk)
			n += int64(k)
			if err != nil {
				break
			}
		}
		log.Printf("line check: %s down: %.1f MB in %d s", node, float64(n)/1e6, secs)
	case r.Method == http.MethodPost && r.URL.Path == "/v1/line/up":
		t := time.Now()
		ctx, cancel := context.WithTimeout(r.Context(), lineMaxSecs*time.Second)
		defer cancel()
		n, _ := io.Copy(io.Discard, readerCtx{ctx, r.Body}) // the Lamina stops after a few seconds; at most 10 s
		ms := time.Since(t).Milliseconds()
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]int64{"bytes": n, "ms": ms})
		log.Printf("line check: %s up: %.1f MB in %d ms", node, float64(n)/1e6, ms)
	default:
		http.Error(w, "GET /v1/line/down, POST /v1/line/up", http.StatusNotFound)
	}
}

type readerCtx struct {
	ctx context.Context
	r   io.Reader
}

func (r readerCtx) Read(p []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.r.Read(p)
}

// serveEcho: udp 47904, every datagram (up to 64 bytes) goes straight back to a Lamina
func serveEcho(pc net.PacketConn, isLamina func(ip string) bool) {
	var mu sync.Mutex
	known := map[string]time.Time{} // ip -> checked at (a minute)
	buf := make([]byte, 2048)
	for {
		n, addr, err := pc.ReadFrom(buf)
		if err != nil {
			return
		}
		ua, ok := addr.(*net.UDPAddr)
		if !ok || n > 64 {
			continue
		}
		ip := ua.IP.String()
		mu.Lock()
		at, seen := known[ip]
		mu.Unlock()
		if !seen || time.Since(at) > time.Minute {
			if !isLamina(ip) {
				continue
			}
			mu.Lock()
			known[ip] = time.Now()
			mu.Unlock()
		}
		pc.WriteTo(buf[:n], addr)
	}
}
