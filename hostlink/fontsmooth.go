package main

// fontsmooth.go (Lamina Host 0.2.3): ClearType off while a Lamina streams. ClearType draws text with
// coloured sub-pixel edges for the PC's own monitor; in a video stream (4:2:0) they come out as
// soft, coloured fringes. While at least one Lamina streams, the signed-in user's font smoothing is
// greyscale; when the last one has gone, the user's own setting comes back. Crash-safe: the
// original is written down before the change and given back at the next start if it is still there.
//
//	Windows: "-fontsmooth get|set N" in the user's session (fontsmooth_windows.go); N: 1 greyscale, 2 ClearType

import (
	"log"
	"os"
	"strconv"
	"strings"
	"sync"
)

type fontSmoother struct {
	mu     sync.Mutex
	run    func(args ...string) (int, error) // get -> the type now; set N -> the type read back
	saved  string                            // file with the user's own type while ours is on
	active map[string]bool                   // the Laminas streaming now
	orig   int                               // the user's own type (0 = ours is not on)
}

func newFontSmoother(run func(args ...string) (int, error), saved string) *fontSmoother {
	if run == nil {
		return nil
	}
	f := &fontSmoother{run: run, saved: saved, active: map[string]bool{}}
	f.restoreLeftover()
	return f
}

func fontName(t int) string {
	switch t {
	case 1:
		return "greyscale"
	case 2:
		return "ClearType"
	}
	return "type " + strconv.Itoa(t)
}

// restoreLeftover: a change of ours still on from before a crash or a restart: give it back
func (f *fontSmoother) restoreLeftover() {
	b, err := os.ReadFile(f.saved)
	if err != nil {
		return
	}
	orig, err := strconv.Atoi(strings.TrimSpace(string(b)))
	if err != nil || orig < 1 || orig > 2 {
		os.Remove(f.saved)
		return
	}
	now, err := f.run("set", strconv.Itoa(orig))
	if err != nil {
		log.Printf("cleartype: could not give back %s after a restart (%v); trying again at the next stream", fontName(orig), err)
		return
	}
	os.Remove(f.saved)
	log.Printf("cleartype: back to %s after a restart (restored, now %s)", fontName(orig), fontName(now))
}

// started: a Lamina's stream began
func (f *fontSmoother) started(ip string) {
	if f == nil {
		return
	}
	f.mu.Lock()
	first := len(f.active) == 0
	f.active[ip] = true
	f.mu.Unlock()
	if !first {
		return
	}
	go func() {
		cur, err := f.run("get")
		if err != nil {
			log.Printf("cleartype: could not read the font smoothing (%v)", err)
			return
		}
		if b, err := os.ReadFile(f.saved); err == nil && strings.TrimSpace(string(b)) == "2" {
			// ours from before (not given back yet: nobody was signed in at the restart)
			f.mu.Lock()
			f.orig = 2
			f.mu.Unlock()
			if cur != 1 {
				f.run("set", "1")
			}
			log.Printf("cleartype: off while a Lamina streams (the user's ClearType written down from before)")
			return
		}
		if cur != 2 {
			log.Printf("cleartype: already %s here; nothing to change", fontName(cur))
			return
		}
		if err := os.WriteFile(f.saved, []byte("2\n"), 0o600); err != nil {
			log.Printf("cleartype: could not write down the user's own setting (%v); leaving it", err)
			return
		}
		now, err := f.run("set", "1")
		if err != nil {
			os.Remove(f.saved)
			log.Printf("cleartype: could not turn it off (%v)", err)
			return
		}
		f.mu.Lock()
		f.orig = 2
		f.mu.Unlock()
		log.Printf("cleartype: off while a Lamina streams (was ClearType, now %s)", fontName(now))
	}()
}

// gone: a Lamina has gone; when it was the last, the user's own setting comes back
func (f *fontSmoother) gone(ip string) {
	if f == nil {
		return
	}
	f.mu.Lock()
	delete(f.active, ip)
	last := len(f.active) == 0
	orig := f.orig
	if last {
		f.orig = 0
	}
	f.mu.Unlock()
	if !last || orig == 0 {
		return
	}
	now, err := f.run("set", strconv.Itoa(orig))
	if err != nil {
		log.Printf("cleartype: could not give back %s (%v); it comes back at the next start", fontName(orig), err)
		return
	}
	os.Remove(f.saved)
	log.Printf("cleartype: the last Lamina has gone: back to %s (restored, now %s)", fontName(orig), fontName(now))
}
