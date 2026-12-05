package main

// zoom.go: the PC's zoom follows the Lamina's panel (v0.7.8, the owner's rule "the PC's screen
// always matches the device", now with the zoom). The Lamina sends its panel's size and the zoom
// to use with its mode request (/v1/mode: mm_w, mm_h, ppi, scale). When that Lamina's stream starts,
// the PC's screen for it (Lamina Host: the virtual display; a cloud PC: its X screen) gets that zoom,
// and the zoom it had before comes back when the Lamina has gone (before the PC locks itself).
//
//	Windows: the user's own DPI scale of the virtual display ("-dpi", dpi_windows.go)
//	elsewhere: -zoom-cmd "prog args" + "get" | "set N" (default: -mode-cmd's program + "zoom")
//
// Both answer one JSON line: {"found":true,"cur":100,"rec":100,"now":150}.

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"os/exec"
	"strings"
	"sync"
	"time"
)

// the scales Windows offers, in order; "relative" values count steps from the recommended one
var dpiVals = []int{100, 125, 150, 175, 200, 225, 250, 300, 350, 400, 450, 500}

// dpiResult: what "-dpi" (or a -zoom-cmd) answers, one JSON line
type dpiResult struct {
	Found bool   `json:"found"`
	Name  string `json:"name,omitempty"`
	Cur   int    `json:"cur,omitempty"` // the zoom now, percent
	Rec   int    `json:"rec,omitempty"` // the one the system recommends for this screen
	Max   int    `json:"max,omitempty"` // the largest it allows
	Now   int    `json:"now,omitempty"` // after a set: read back
	Err   string `json:"err,omitempty"`
}

// cmdZoom: a -zoom-cmd ("prog args"), run with "get" or "set N"
func cmdZoom(cmd string) func(args ...string) (dpiResult, error) {
	return func(args ...string) (dpiResult, error) {
		f := strings.Fields(cmd)
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		out, err := exec.CommandContext(ctx, f[0], append(f[1:], args...)...).Output()
		if err != nil {
			return dpiResult{}, fmt.Errorf("zoom-cmd: %v", err)
		}
		return parseDpiResult(string(out))
	}
}

// zoomCmdFor: -zoom-cmd, or else -mode-cmd's program with "zoom" (the cloud PC's res.sh)
func zoomCmdFor(zoomCmd, modeCmd string) string {
	if zoomCmd != "" || modeCmd == "" {
		return zoomCmd
	}
	return strings.Fields(modeCmd)[0] + " zoom"
}

type zoomWant struct {
	node     string
	scale    int
	mmW, mmH int
	ppi      int
}

type zoomer struct {
	mu     sync.Mutex
	run    func(args ...string) (dpiResult, error) // "get" | "set", "N"
	wants  map[string]zoomWant                     // by the Lamina's address
	setFor string                                  // the Lamina whose zoom is on now ("" = none)
	prev   int                                     // the zoom before ours (0 = not known)
	retry  time.Duration
	tries  int
	// refresh: after the zoom changed, the screen is started afresh (Windows: the virtual display
	// restarted). Installer CI 47575859964: after a live zoom change the virtual display's pointer
	// was drawn into the picture (every frame changed everywhere: the Lamina converted whole frames,
	// 27-36 fps where 55 before), and stayed so for the next Lamina too
	refresh func() (time.Duration, error)
}

func newZoomer(run func(args ...string) (dpiResult, error)) *zoomer {
	return &zoomer{run: run, wants: map[string]zoomWant{}, retry: 2 * time.Second, tries: 15}
}

func validScale(s int) bool {
	for _, v := range dpiVals {
		if v == s && v <= 250 {
			return true
		}
	}
	return false
}

// want: a Lamina's mode request said its panel and zoom
func (z *zoomer) want(ip string, w zoomWant) {
	if z == nil || !validScale(w.scale) {
		return
	}
	z.mu.Lock()
	z.wants[ip] = w
	z.mu.Unlock()
}

// started: that Lamina's stream began; its screen exists now (or within a few seconds)
func (z *zoomer) started(ip string) {
	if z == nil {
		return
	}
	z.mu.Lock()
	w, ok := z.wants[ip]
	z.mu.Unlock()
	if !ok {
		return
	}
	go func() {
		var r dpiResult
		var err error
		for i := 0; i < z.tries; i++ {
			if r, err = z.run("get"); err == nil && r.Found {
				break
			}
			time.Sleep(z.retry)
		}
		if err != nil || !r.Found {
			log.Printf("zoom: %s: no screen to zoom (%v%s)", w.node, err, map[bool]string{true: "; " + r.Err, false: ""}[r.Err != ""])
			return
		}
		z.mu.Lock()
		if z.setFor == "" {
			z.prev = r.Cur // the user's own zoom, to give back when the Lamina has gone
		}
		prev := z.prev
		z.setFor = ip
		z.mu.Unlock()
		now := r.Cur
		if r.Cur != w.scale {
			s, err := z.run("set", fmt.Sprint(w.scale))
			if err != nil || s.Err != "" {
				log.Printf("zoom: %s: could not set %d%% (%v %s)", w.node, w.scale, err, s.Err)
				return
			}
			now = s.Now
		}
		log.Printf("zoom: %s: panel %dx%d mm, %d ppi: %s %d%% (was %d%%, recommended %d%%), now %d%%",
			w.node, w.mmW, w.mmH, w.ppi, r.Name, w.scale, prev, r.Rec, now)
		if r.Cur != w.scale {
			z.afresh()
		}
	}()
}

// gone: that Lamina has gone (or its lid closed): the zoom it had before comes back
func (z *zoomer) gone(ip string) {
	if z == nil {
		return
	}
	z.mu.Lock()
	if z.setFor != ip || z.prev == 0 {
		z.mu.Unlock()
		return
	}
	prev, w := z.prev, z.wants[ip]
	z.setFor = ""
	z.mu.Unlock()
	s, err := z.run("set", fmt.Sprint(prev))
	if err != nil || s.Err != "" {
		log.Printf("zoom: %s has gone: could not give the zoom back to %d%% (%v %s)", w.node, prev, err, s.Err)
		return
	}
	log.Printf("zoom: %s has gone: %s back to %d%% (restored), now %d%%", w.node, s.Name, prev, s.Now)
	if s.Now != 0 && w.scale != prev {
		z.afresh()
	}
}

// afresh: the screen started afresh after a zoom change (its pointer as before the change)
func (z *zoomer) afresh() {
	if z.refresh == nil {
		return
	}
	d, err := z.refresh()
	if err != nil {
		log.Printf("zoom: the screen could not be started afresh after the zoom change: %v", err)
		return
	}
	log.Printf("zoom: the screen started afresh after the zoom change (%d ms)", d.Milliseconds())
}

func parseDpiResult(out string) (dpiResult, error) {
	var r dpiResult
	lines := strings.Split(strings.TrimSpace(out), "\n")
	if len(lines) == 0 {
		return r, fmt.Errorf("no answer")
	}
	err := json.Unmarshal([]byte(strings.TrimSpace(lines[len(lines)-1])), &r)
	return r, err
}
