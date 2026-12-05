package main

// Lock on leave (the owner's pick, 4 Dec 2026): this PC locks itself when its Lamina goes away.
//
//   - The Lamina says so: when its lid closes it sends POST /v1/lock (tcp 47903, Lamina Link only,
//     the caller must be a lamina-* node) just before it goes to sleep. The PC locks at once.
//   - Or it simply vanishes: a Lamina that was streaming (its UDP stream packets: video and audio
//     pings, input, control, several a second) sends nothing for -lock-after (20 s): battery died,
//     out of range, switched off. The PC locks.
//
// Never while another Lamina is still streaming this PC. A PC that is not streaming is never
// locked by this (someone using it at the desk is left alone). Setting: -lock-on-leave (default
// on), -lock-after (default 20 s).
//
// Windows: LockWorkStation in the user's own session (lamina-hostlink runs as the normal user, no
// admin). Run as a service (session 0) it disconnects the console session instead, which also
// leaves the PC at its lock screen. Elsewhere (a Linux cloud PC): -lock-cmd, e.g.
// "loginctl lock-sessions".

import (
	"context"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"tailscale.com/client/local"
)

type laminaState struct {
	name       string
	last       time.Time // last stream packet
	streaming  bool
	leftAt     time.Time // it said it was going (lid closed)
	everStream bool
}

type presence struct {
	mu      sync.Mutex
	enabled bool
	after   time.Duration
	now     func() time.Time
	lock    func(reason string) error
	nameOf  func(ip string) string // the Lamina's node name, for the log (may be slow: called outside mu)
	onStart func(ip string)        // a Lamina's stream started (the zoom for its panel)
	onGone  func(ip string)        // a Lamina has gone, before any lock (the zoom given back)
	laminas map[string]*laminaState
	locks   int // how many times this PC was locked (for tests and the log)
}

// goneGrace: stream packets still in flight after "lid closed" do not make it count as streaming
const goneGrace = 3 * time.Second

func newPresence(enabled bool, after time.Duration, lock func(string) error) *presence {
	return &presence{enabled: enabled, after: after, now: time.Now, lock: lock, laminas: map[string]*laminaState{}}
}

func (p *presence) state(ip string) *laminaState {
	st := p.laminas[ip]
	if st == nil {
		st = &laminaState{}
		p.laminas[ip] = st
	}
	return st
}

// packet: a stream packet from the Lamina at ip arrived (called at most a few times a second per Lamina)
func (p *presence) packet(ip string) {
	p.mu.Lock()
	st := p.state(ip)
	now := p.now()
	if !st.leftAt.IsZero() && now.Sub(st.leftAt) < goneGrace {
		p.mu.Unlock()
		return
	}
	st.last = now
	started := !st.streaming
	st.streaming, st.everStream, st.leftAt = true, true, time.Time{}
	p.mu.Unlock()
	if started {
		log.Printf("lock: %s is streaming this PC (lock when it leaves: %s)", p.label(ip), p.mode())
		if p.onStart != nil {
			p.onStart(ip)
		}
	}
}

func (p *presence) mode() string {
	if !p.enabled {
		return "off"
	}
	return "lid closed, or gone for " + p.after.String()
}

func (p *presence) label(ip string) string {
	if p.nameOf != nil {
		if n := p.nameOf(ip); n != "" {
			return n + " (" + ip + ")"
		}
	}
	return ip
}

// anyStreaming: is a Lamina streaming this PC now? (Lamina Host updates itself only when not)
func (p *presence) anyStreaming() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, st := range p.laminas {
		if st.streaming {
			return true
		}
	}
	return false
}

// othersStreaming: is any Lamina other than ip still streaming? (caller holds mu)
func (p *presence) othersStreaming(ip string) bool {
	for k, st := range p.laminas {
		if k != ip && st.streaming {
			return true
		}
	}
	return false
}

// tick: once a second. A streaming Lamina silent for longer than -lock-after has gone.
func (p *presence) tick() {
	p.mu.Lock()
	now := p.now()
	var gone []string
	for ip, st := range p.laminas {
		if st.streaming && now.Sub(st.last) > p.after {
			st.streaming = false
			gone = append(gone, ip)
		}
	}
	lockFor := ""
	for _, ip := range gone {
		if !p.othersStreaming(ip) {
			lockFor = ip
		}
	}
	p.mu.Unlock()
	for _, ip := range gone {
		log.Printf("lock: %s sent nothing for %s", p.label(ip), p.after)
		if p.onGone != nil {
			p.onGone(ip)
		}
	}
	if lockFor != "" {
		p.doLock("Lamina " + p.label(lockFor) + " gone for " + p.after.String())
	} else if len(gone) > 0 {
		log.Printf("lock: not locking, another Lamina is still streaming")
	}
}

// leaving: the Lamina at ip says it is going away (lid closed). Returns what happened.
func (p *presence) leaving(ip, why string) string {
	p.mu.Lock()
	st := p.state(ip)
	st.streaming = false
	st.leftAt = p.now()
	others := p.othersStreaming(ip)
	p.mu.Unlock()
	if p.onGone != nil {
		p.onGone(ip)
	}
	switch {
	case !p.enabled:
		log.Printf("lock: %s: %s; lock on leave is off", p.label(ip), why)
		return "off"
	case others:
		log.Printf("lock: %s: %s; not locking, another Lamina is still streaming", p.label(ip), why)
		return "kept"
	}
	if err := p.doLock("Lamina " + p.label(ip) + ": " + why); err != nil {
		return "error"
	}
	return "locked"
}

func (p *presence) doLock(reason string) error {
	if !p.enabled {
		log.Printf("lock: %s (lock on leave is off)", reason)
		return nil
	}
	err := p.lock(reason)
	p.mu.Lock()
	p.locks++
	n := p.locks
	p.mu.Unlock()
	if err != nil {
		log.Printf("lock: %s: could not lock this PC: %v", reason, err)
		return err
	}
	log.Printf("lock: %s: this PC is locked (%d)", reason, n)
	return nil
}

func (p *presence) run() {
	for range time.Tick(time.Second) {
		p.tick()
	}
}

// laminaCaller: the node name of who is calling, if it is a Lamina on Lamina Link (never a PC)
func laminaCaller(ctx context.Context, lc *local.Client, remote string) (string, bool) {
	who, err := lc.WhoIs(ctx, remote)
	if err != nil || who.Node == nil {
		return "", false
	}
	node := who.Node.Hostinfo.Hostname()
	return node, strings.HasPrefix(node, "lamina-") && !strings.HasPrefix(node, "lamina-host")
}

// lockHandler: POST /v1/lock {"reason":"lid"} from a Lamina on Lamina Link
type lockHandler struct {
	pres   *presence
	caller func(ctx context.Context, remote string) (string, bool)
}

func (h *lockHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	reply := func(code int, result string) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(code)
		json.NewEncoder(w).Encode(map[string]string{"result": result})
	}
	if r.Method != http.MethodPost || r.URL.Path != "/v1/lock" {
		reply(http.StatusNotFound, "error")
		return
	}
	node, ok := h.caller(r.Context(), r.RemoteAddr)
	if !ok {
		log.Printf("lock: refused a request from %s (%q is not a Lamina)", r.RemoteAddr, node)
		reply(http.StatusForbidden, "denied")
		return
	}
	var req struct {
		Reason string `json:"reason"`
	}
	json.NewDecoder(io.LimitReader(r.Body, 1024)).Decode(&req)
	why := "lid closed"
	switch req.Reason {
	case "sleep":
		why = "going to sleep"
	case "off":
		why = "switching off"
	}
	ip, _, _ := net.SplitHostPort(r.RemoteAddr)
	reply(http.StatusOK, h.pres.leaving(ip, why))
}
