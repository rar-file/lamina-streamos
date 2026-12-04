package main

// The connections this PC's Sunshine holds through Lamina Link, by Lamina. When a Lamina leaves
// Lamina Link for good (switched off by its owner: its node expired or removed), its connections
// are closed at once instead of waiting out their idle time: a Sunshine with a vanished client's
// connection open was seen to stop answering others (4 Dec 2026, CI: a Lamina switched off and on
// again could not pair for minutes).

import (
	"context"
	"log"
	"net"
	"sync"
	"time"

	"tailscale.com/client/local"
)

type connTrack struct {
	mu   sync.Mutex
	byIP map[string]map[net.Conn]struct{}
}

var tracked = &connTrack{byIP: map[string]map[net.Conn]struct{}{}}

func remoteIP(c net.Conn) string {
	if a, ok := c.RemoteAddr().(*net.TCPAddr); ok {
		return a.IP.String()
	}
	h, _, _ := net.SplitHostPort(c.RemoteAddr().String())
	return h
}

func (t *connTrack) add(ip string, cs ...net.Conn) {
	t.mu.Lock()
	defer t.mu.Unlock()
	m := t.byIP[ip]
	if m == nil {
		m = map[net.Conn]struct{}{}
		t.byIP[ip] = m
	}
	for _, c := range cs {
		m[c] = struct{}{}
	}
}

func (t *connTrack) remove(ip string, cs ...net.Conn) {
	t.mu.Lock()
	defer t.mu.Unlock()
	for _, c := range cs {
		delete(t.byIP[ip], c)
	}
	if len(t.byIP[ip]) == 0 {
		delete(t.byIP, ip)
	}
}

// dropGone closes every connection of an address that is no longer a peer; returns how many
func (t *connTrack) dropGone(present map[string]bool) int {
	t.mu.Lock()
	defer t.mu.Unlock()
	n := 0
	for ip, m := range t.byIP {
		if present[ip] {
			continue
		}
		for c := range m {
			c.Close()
			n++
		}
		delete(t.byIP, ip)
	}
	return n
}

// watchPeers: every 5 s, the Laminas still on Lamina Link (not expired)
func watchPeers(lc *local.Client) {
	for range time.Tick(5 * time.Second) {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		st, err := lc.Status(ctx)
		cancel()
		if err != nil {
			continue
		}
		present := map[string]bool{}
		for _, p := range st.Peer {
			if p.Expired {
				continue
			}
			for _, a := range p.TailscaleIPs {
				present[a.String()] = true
			}
		}
		if n := tracked.dropGone(present); n > 0 {
			log.Printf("closed %d connection(s) of a Lamina that left Lamina Link", n)
		}
	}
}
