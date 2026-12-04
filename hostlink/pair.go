package main

// Lamina Host pairing: "copy the pattern" (v0.6, the owner's choice of 4 Dec 2026).
//
// A Lamina that is not paired yet shows a 3x3 pattern on its own screen (3 to 6 of the 9 squares
// lit: 420 possibilities, new and random for every attempt, sent nowhere) and starts an ordinary
// Sunshine pairing with a random PIN. Over Lamina Link it sends this PC a request with
//   - a commitment to the pattern: SHA-256("lamina-pair-v1|" + nonce + "|" + pattern + "|" + fp),
//     where fp is the SHA-256 fingerprint of its client certificate and pattern is 9 characters
//     of 0/1, row by row from the top left;
//   - the PIN of the Sunshine pairing it has started.
// A small window on this PC's own screen shows an EMPTY grid: "Tap the squares you see on your
// Lamina". Only when the tapped squares match the commitment does this program accept that
// Sunshine pairing (POST /api/pin with the pending pairing_id and the PIN). Nobody types a PIN.
//
// Layers: only devices on the owner's Lamina Link can reach this port at all (tsnet, and the
// caller must be a lamina-* node); one request at a time; 3 wrong patterns lock pairing for 10
// minutes; the window only ever appears on this PC's screen; every attempt is logged, never the
// pattern or the PIN.

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"

	"tailscale.com/client/local"
)

const (
	pairPort     = 47903
	pairTries    = 3
	pairLockTime = 10 * time.Minute
	pairAskTime  = 5 * time.Minute
)

type pairRequest struct {
	Name        string `json:"name"`
	Fingerprint string `json:"fingerprint"`
	Nonce       string `json:"nonce"`
	Commitment  string `json:"commitment"`
	Pin         string `json:"pin"`
}

type pairAnswer struct {
	Result  string `json:"result"` // allowed, denied, locked, busy, timeout, error
	Seconds int    `json:"seconds,omitempty"`
	Detail  string `json:"detail,omitempty"`
}

// commitment is what the Lamina sends; the same function checks what the person tapped.
func commitment(nonce, pattern, fingerprint string) string {
	h := sha256.Sum256([]byte("lamina-pair-v1|" + nonce + "|" + pattern + "|" + fingerprint))
	return hex.EncodeToString(h[:])
}

var (
	reHex  = regexp.MustCompile(`^[0-9a-f]+$`)
	rePin  = regexp.MustCompile(`^[0-9]{4}$`)
	reName = regexp.MustCompile(`^[A-Za-z0-9 ._-]{0,32}$`)
)

func (r *pairRequest) valid() bool {
	return len(r.Fingerprint) == 64 && reHex.MatchString(r.Fingerprint) &&
		len(r.Nonce) == 32 && reHex.MatchString(r.Nonce) &&
		len(r.Commitment) == 64 && reHex.MatchString(r.Commitment) &&
		rePin.MatchString(r.Pin) && reName.MatchString(r.Name)
}

// patternOK: what a Lamina may show (3 to 6 of 9 lit)
func patternOK(p string) bool {
	if len(p) != 9 {
		return false
	}
	n := 0
	for _, c := range p {
		switch c {
		case '1':
			n++
		case '0':
		default:
			return false
		}
	}
	return n >= 3 && n <= 6
}

type pairer struct {
	mu          sync.Mutex
	busy        bool
	wrong       int
	lockedUntil time.Time
	lc          *local.Client
	sun         *sunshine
}

func (p *pairer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	reply := func(code int, a pairAnswer) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(code)
		json.NewEncoder(w).Encode(a)
	}
	if r.Method != http.MethodPost || r.URL.Path != "/v1/pair" {
		reply(http.StatusNotFound, pairAnswer{Result: "error", Detail: "POST /v1/pair"})
		return
	}
	var req pairRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&req); err != nil || !req.valid() {
		reply(http.StatusBadRequest, pairAnswer{Result: "error", Detail: "bad request"})
		return
	}
	// who is asking: a Lamina on Lamina Link (never another PC, never anything else)
	node := ""
	if who, err := p.lc.WhoIs(r.Context(), r.RemoteAddr); err == nil && who.Node != nil {
		node = who.Node.Hostinfo.Hostname()
	}
	if !strings.HasPrefix(node, "lamina-") || strings.HasPrefix(node, "lamina-host") {
		log.Printf("pair: refused a request from %s (%q is not a Lamina)", r.RemoteAddr, node)
		reply(http.StatusForbidden, pairAnswer{Result: "denied", Detail: "not a Lamina"})
		return
	}
	p.mu.Lock()
	if left := time.Until(p.lockedUntil); left > 0 {
		p.mu.Unlock()
		log.Printf("pair: %s asked while pairing is locked (%d s left)", node, int(left.Seconds()))
		reply(http.StatusLocked, pairAnswer{Result: "locked", Seconds: int(left.Seconds()) + 1})
		return
	}
	if p.busy {
		p.mu.Unlock()
		log.Printf("pair: %s asked while another request is open", node)
		reply(http.StatusConflict, pairAnswer{Result: "busy"})
		return
	}
	p.busy = true
	p.mu.Unlock()
	defer func() { p.mu.Lock(); p.busy = false; p.mu.Unlock() }()

	log.Printf("pair: %s (%s) asks to pair; showing the window", node, strings.Split(r.RemoteAddr, ":")[0])
	try := func(pattern string) (bool, int) {
		ok := subtle.ConstantTimeCompare([]byte(commitment(req.Nonce, pattern, req.Fingerprint)), []byte(req.Commitment)) == 1
		p.mu.Lock()
		defer p.mu.Unlock()
		if ok {
			p.wrong = 0
			return true, pairTries
		}
		p.wrong++
		left := pairTries - p.wrong
		if left <= 0 {
			p.lockedUntil = time.Now().Add(pairLockTime)
			p.wrong, left = 0, 0
			log.Printf("pair: %s: wrong pattern, %d wrong in a row: pairing locked for %v", node, pairTries, pairLockTime)
		} else {
			log.Printf("pair: %s: wrong pattern (%d tries left)", node, left)
		}
		return false, left
	}
	switch res := askPattern(node, try, pairAskTime); res {
	case "allowed":
		// the Lamina starts its Sunshine pairing only now (so a Deny leaves nothing waiting);
		// give Sunshine the PIN as soon as that pairing request shows up
		log.Printf("pair: %s: pattern matched", node)
		reply(http.StatusOK, pairAnswer{Result: "allowed"})
		go func() {
			if err := p.sun.acceptPin(req.Pin, "Lamina "+strings.TrimPrefix(node, "lamina-")); err != nil {
				log.Printf("pair: %s: Sunshine did not take the pairing: %v", node, err)
				return
			}
			log.Printf("pair: %s: paired with Sunshine", node)
		}()
	case "locked":
		reply(http.StatusLocked, pairAnswer{Result: "locked", Seconds: int(pairLockTime.Seconds())})
	default:
		log.Printf("pair: %s: %s", node, res)
		reply(http.StatusOK, pairAnswer{Result: res})
	}
}

// ------------------------------------------------------------------ Sunshine's web API (this PC)
type sunshine struct {
	base, user, pass string
	client           *http.Client
}

// newSunshine reads SUNSHINE_USER / SUNSHINE_PASS lines from credFile; TLS is pinned to
// Sunshine's own CA (caFile, its config/credentials/cacert.pem) when given.
func newSunshine(credFile, caFile string) (*sunshine, error) {
	raw, err := os.ReadFile(credFile)
	if err != nil {
		return nil, err
	}
	s := &sunshine{base: "https://localhost:47990"}
	for _, l := range strings.Split(string(raw), "\n") {
		l = strings.TrimSpace(l)
		if v, ok := strings.CutPrefix(l, "SUNSHINE_USER="); ok {
			s.user = v
		} else if v, ok := strings.CutPrefix(l, "SUNSHINE_PASS="); ok {
			s.pass = v
		}
	}
	if s.user == "" || s.pass == "" {
		return nil, errors.New("SUNSHINE_USER / SUNSHINE_PASS missing")
	}
	tc := &tls.Config{InsecureSkipVerify: true} // localhost only; pinned below when we can
	if caFile != "" {
		pem, err := os.ReadFile(caFile)
		if err != nil {
			return nil, err
		}
		pool := x509.NewCertPool()
		if !pool.AppendCertsFromPEM(pem) {
			return nil, errors.New("no certificate in " + caFile)
		}
		tc.VerifyPeerCertificate = func(certs [][]byte, _ [][]*x509.Certificate) error {
			if len(certs) == 0 {
				return errors.New("no certificate from Sunshine")
			}
			c, err := x509.ParseCertificate(certs[0])
			if err != nil {
				return err
			}
			_, err = c.Verify(x509.VerifyOptions{Roots: pool}) // Sunshine's cert names no host: chain only
			return err
		}
	}
	s.client = &http.Client{Timeout: 10 * time.Second, Transport: &http.Transport{TLSClientConfig: tc}}
	return s, nil
}

func (s *sunshine) call(method, path string, body any, out any) error {
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, s.base+path, rd)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Basic "+base64.StdEncoding.EncodeToString([]byte(s.user+":"+s.pass)))
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := s.client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return fmt.Errorf("%s %s: HTTP %d", method, path, res.StatusCode)
	}
	return json.NewDecoder(io.LimitReader(res.Body, 1<<20)).Decode(out)
}

// acceptPin gives Sunshine the PIN for the one pairing that is waiting. The Lamina starts that
// pairing when it hears "allowed", so wait up to 30 s for it; never guess between two.
func (s *sunshine) acceptPin(pin, name string) error {
	deadline := time.Now().Add(30 * time.Second)
	for {
		var pend struct {
			Pairings []struct {
				ID json.RawMessage `json:"id"`
			} `json:"pairings"`
		}
		if err := s.call("GET", "/api/pin", nil, &pend); err != nil {
			return err
		}
		switch n := len(pend.Pairings); {
		case n == 1:
			var res struct {
				Status any `json:"status"`
			}
			body := map[string]any{"pairing_id": pend.Pairings[0].ID, "pin": pin, "name": name}
			if err := s.call("POST", "/api/pin", body, &res); err != nil {
				return err
			}
			if res.Status == true || res.Status == "true" {
				return nil
			}
			return errors.New("Sunshine refused the PIN")
		case n > 1:
			return fmt.Errorf("%d pairing requests are waiting in Sunshine: not guessing which", n)
		}
		if time.Now().After(deadline) {
			return errors.New("no pairing request from the Lamina reached Sunshine")
		}
		time.Sleep(time.Second)
	}
}
