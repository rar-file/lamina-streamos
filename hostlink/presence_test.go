package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

type fakeClock struct{ t time.Time }

func (c *fakeClock) now() time.Time      { return c.t }
func (c *fakeClock) add(d time.Duration) { c.t = c.t.Add(d) }
func newTestPresence(on bool) (*presence, *fakeClock, *[]string) {
	clk := &fakeClock{t: time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)}
	var locked []string
	p := newPresence(on, 20*time.Second, func(r string) error { locked = append(locked, r); return nil })
	p.now = clk.now
	return p, clk, &locked
}

// streams for d, a packet every 250 ms, ticking every second like run()
func stream(p *presence, clk *fakeClock, ip string, d time.Duration) {
	for t := time.Duration(0); t < d; t += 250 * time.Millisecond {
		p.packet(ip)
		clk.add(250 * time.Millisecond)
		if t%time.Second == 0 {
			p.tick()
		}
	}
}

func idle(p *presence, clk *fakeClock, d time.Duration) {
	for t := time.Duration(0); t < d; t += time.Second {
		clk.add(time.Second)
		p.tick()
	}
}

func TestVanishLocksAfter20s(t *testing.T) {
	p, clk, locked := newTestPresence(true)
	stream(p, clk, "100.64.0.5", time.Minute)
	idle(p, clk, 19*time.Second)
	if len(*locked) != 0 {
		t.Fatalf("locked after 19 s of silence: %v", *locked)
	}
	idle(p, clk, 3*time.Second)
	if len(*locked) != 1 || !strings.Contains((*locked)[0], "gone for 20s") {
		t.Fatalf("want one lock after 20 s of silence, got %v", *locked)
	}
	idle(p, clk, 5*time.Minute)
	if len(*locked) != 1 {
		t.Fatalf("locked again while nothing happened: %v", *locked)
	}
}

func TestShortGapDoesNotLock(t *testing.T) {
	p, clk, locked := newTestPresence(true)
	stream(p, clk, "100.64.0.5", 30*time.Second)
	idle(p, clk, 15*time.Second) // e.g. a bitrate switch, a Wi-Fi to 4G handover
	stream(p, clk, "100.64.0.5", 30*time.Second)
	if len(*locked) != 0 {
		t.Fatalf("a 15 s gap locked the PC: %v", *locked)
	}
}

func TestLidLocksAtOnceAndOnlyOnce(t *testing.T) {
	p, clk, locked := newTestPresence(true)
	stream(p, clk, "100.64.0.5", time.Minute)
	if got := p.leaving("100.64.0.5", "lid closed"); got != "locked" {
		t.Fatalf("leaving = %q", got)
	}
	if len(*locked) != 1 {
		t.Fatalf("want an immediate lock, got %v", *locked)
	}
	// packets still in flight right after the lid closed must not count as streaming again
	p.packet("100.64.0.5")
	clk.add(time.Second)
	p.packet("100.64.0.5")
	idle(p, clk, time.Minute)
	if len(*locked) != 1 {
		t.Fatalf("locked twice (lid, then gone): %v", *locked)
	}
	// lid open: it streams again, then vanishes: locks again
	stream(p, clk, "100.64.0.5", 10*time.Second)
	idle(p, clk, 25*time.Second)
	if len(*locked) != 2 {
		t.Fatalf("want a second lock after it came back and vanished, got %v", *locked)
	}
}

func TestNotWhileAnotherLaminaStreams(t *testing.T) {
	p, clk, locked := newTestPresence(true)
	for i := 0; i < 240; i++ {
		p.packet("100.64.0.5")
		if i < 40 {
			p.packet("100.64.0.6")
		}
		clk.add(250 * time.Millisecond)
		if i%4 == 0 {
			p.tick()
		}
	}
	if len(*locked) != 0 {
		t.Fatalf("locked while another Lamina streams: %v", *locked)
	}
	if got := p.leaving("100.64.0.5", "lid closed"); got != "locked" {
		t.Fatalf("leaving = %q after the other one left", got)
	}
}

func TestOffNeverLocks(t *testing.T) {
	p, clk, locked := newTestPresence(false)
	stream(p, clk, "100.64.0.5", time.Minute)
	if got := p.leaving("100.64.0.5", "lid closed"); got != "off" {
		t.Fatalf("leaving = %q", got)
	}
	stream(p, clk, "100.64.0.5", time.Minute)
	idle(p, clk, time.Minute)
	if len(*locked) != 0 {
		t.Fatalf("locked with the setting off: %v", *locked)
	}
}

func TestIdlePCIsNeverLocked(t *testing.T) {
	p, clk, locked := newTestPresence(true)
	idle(p, clk, 10*time.Minute) // nobody ever streamed: someone at the desk
	if len(*locked) != 0 {
		t.Fatalf("locked a PC nobody streamed: %v", *locked)
	}
}

func TestLockEndpoint(t *testing.T) {
	p, clk, locked := newTestPresence(true)
	stream(p, clk, "100.64.0.5", 10*time.Second)
	h := &lockHandler{pres: p, caller: func(_ context.Context, remote string) (string, bool) {
		if strings.HasPrefix(remote, "100.64.0.5:") {
			return "lamina-abc123", true
		}
		return "lamina-host-pc", false
	}}
	for _, c := range []struct {
		method, path, from string
		code               int
	}{
		{"GET", "/v1/lock", "100.64.0.5:4000", 404},
		{"POST", "/v1/lock", "100.64.0.9:4000", 403}, // another PC, not a Lamina
		{"POST", "/v1/lock", "100.64.0.5:4000", 200},
	} {
		r := httptest.NewRequest(c.method, c.path, strings.NewReader(`{"reason":"lid"}`))
		r.RemoteAddr = c.from
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != c.code {
			t.Errorf("%s %s from %s: %d, want %d (%s)", c.method, c.path, c.from, w.Code, c.code, w.Body.String())
		}
		if c.code == http.StatusOK && !strings.Contains(w.Body.String(), `"locked"`) {
			t.Errorf("answer %s", w.Body.String())
		}
	}
	if len(*locked) != 1 {
		t.Fatalf("want exactly one lock, got %v", *locked)
	}
}
