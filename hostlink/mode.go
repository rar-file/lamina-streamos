// mode.go: POST /v1/mode {"w":2560,"h":1600,"fps":60} on tcp 47903 (Lamina Link only, Lamina
// callers only). Before each stream a Lamina says its exact screen mode, and this PC makes that mode
// on its own screen first, so the picture fills the Lamina's screen exactly (no bars, no scaling);
// Sunshine then switches to it as the stream starts (dd_resolution_option = auto).
//
//	Windows (Lamina Host): the virtual display (VDD) gets the mode in its settings and restarts.
//	elsewhere: -mode-cmd "prog args" is run with W H FPS added (exit 0 = done, 3 = not possible).
//
// Answer: {"result":"ok"} or {"result":"unsupported"}. An older Lamina never calls it.
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"
)

type modeHandler struct {
	caller func(ctx context.Context, remote string) (string, bool)
	cmd    string // -mode-cmd (not Windows)
	vdd    vddConfig
	zoom   *zoomer   // the zoom for the Lamina's panel (nil: none here)
	mu     sync.Mutex // one mode change at a time
}

type modeRequest struct {
	W   int `json:"w"`
	H   int `json:"h"`
	FPS int `json:"fps"`
	// v0.7.8: the Lamina's panel and the zoom for it (older Laminas send none)
	MmW   int `json:"mm_w"`
	MmH   int `json:"mm_h"`
	PPI   int `json:"ppi"`
	Scale int `json:"scale"`
}

func (m modeRequest) valid() bool {
	return m.W >= 320 && m.W <= 8192 && m.H >= 200 && m.H <= 8192 && m.FPS >= 24 && m.FPS <= 240
}

func (h *modeHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	node, ok := h.caller(r.Context(), r.RemoteAddr)
	if !ok {
		http.Error(w, "Laminas only", http.StatusForbidden)
		return
	}
	if r.Method != http.MethodPost {
		http.Error(w, "POST {\"w\":..,\"h\":..,\"fps\":..}", http.StatusMethodNotAllowed)
		return
	}
	var req modeRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 512)).Decode(&req); err != nil || !req.valid() {
		http.Error(w, "bad mode", http.StatusBadRequest)
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	t := time.Now()
	res, detail := setScreenMode(req, h)
	log.Printf("mode: %s asks %dx%d@%d: %s (%s, %d ms)", node, req.W, req.H, req.FPS, res, detail, time.Since(t).Milliseconds())
	if req.Scale > 0 && h.zoom != nil {
		ip := r.RemoteAddr
		if i := strings.LastIndex(ip, ":"); i > 0 {
			ip = strings.Trim(ip[:i], "[]")
		}
		h.zoom.want(ip, zoomWant{node: node, scale: req.Scale, mmW: req.MmW, mmH: req.MmH, ppi: req.PPI})
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"result": res})
}

func newModeHandler(caller func(ctx context.Context, remote string) (string, bool), cmd, vddSettings, vddInstance string) *modeHandler {
	h := &modeHandler{caller: caller, cmd: cmd}
	h.vdd = newVddConfig(vddSettings, vddInstance)
	return h
}

var laminaModeBlock = regexp.MustCompile(`(?s)\s*<!-- lamina: asked by a Lamina -->\s*<resolution>.*?</resolution>`)

// add W x H @ FPS at the top of the VDD's resolutions (the driver reports at most 100 modes; the
// asked one comes first); only the 4 most recently asked are kept
func addVddMode(path string, m modeRequest) error {
	b, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	s := string(b)
	i := strings.Index(s, "<resolutions>")
	if i < 0 {
		return fmt.Errorf("no <resolutions> in %s", path)
	}
	blocks := laminaModeBlock.FindAllStringIndex(s, -1)
	for len(blocks) >= 4 { // drop the oldest (the last one in the file)
		last := blocks[len(blocks)-1]
		s = s[:last[0]] + s[last[1]:]
		blocks = laminaModeBlock.FindAllStringIndex(s, -1)
	}
	i = strings.Index(s, "<resolutions>") + len("<resolutions>")
	add := fmt.Sprintf("\r\n        <!-- lamina: asked by a Lamina -->\r\n        <resolution>\r\n            <width>%d</width>\r\n"+
		"            <height>%d</height>\r\n            <refresh_rate>%d</refresh_rate>\r\n        </resolution>", m.W, m.H, m.FPS)
	s = s[:i] + add + s[i:]
	tmp := path + ".lamina.tmp"
	if err := os.WriteFile(tmp, []byte(s), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

var (
	vddResBlock = regexp.MustCompile(`(?s)<resolution>(.*?)</resolution>`)
	vddWidth    = regexp.MustCompile(`<width>\s*(\d+)\s*</width>`)
	vddHeight   = regexp.MustCompile(`<height>\s*(\d+)\s*</height>`)
	vddRate     = regexp.MustCompile(`<refresh_rate>\s*(\d+)\s*</refresh_rate>`)
	vddGlobal   = regexp.MustCompile(`<g_refresh_rate>\s*(\d+)\s*</g_refresh_rate>`)
)

// does the VDD's settings file already give W x H at FPS (its own refresh rate, or a global one)?
func vddSettingsHave(xml string, m modeRequest) bool {
	globals := map[string]bool{}
	for _, g := range vddGlobal.FindAllStringSubmatch(xml, -1) {
		globals[g[1]] = true
	}
	w, h, f := fmt.Sprint(m.W), fmt.Sprint(m.H), fmt.Sprint(m.FPS)
	for _, b := range vddResBlock.FindAllStringSubmatch(xml, -1) {
		bw, bh, br := vddWidth.FindStringSubmatch(b[1]), vddHeight.FindStringSubmatch(b[1]), vddRate.FindStringSubmatch(b[1])
		if bw == nil || bh == nil || bw[1] != w || bh[1] != h {
			continue
		}
		if (br != nil && br[1] == f) || globals[f] {
			return true
		}
	}
	return false
}

// GET /v1/capture (tcp 47903, Lamina Link, Laminas only): what this PC's Sunshine captures now,
// from its own log ("Desktop resolution [WxH]", then "Display refresh rate [N Hz]"). Sunshine
// always sends the size a Lamina asks for and scales when its screen differs (a locked Windows
// refuses mode changes; a PC without a virtual display keeps its monitor's size), so only this
// tells the Lamina's meter whether the picture is scaled.
type captureHandler struct {
	caller func(ctx context.Context, remote string) (string, bool)
	log    string // Sunshine's sunshine.log
}

var (
	capRes  = regexp.MustCompile(`Desktop resolution \[(\d+)x(\d+)\]`)
	capRate = regexp.MustCompile(`Display refresh rate \[(\d+)Hz\]`)
)

// the last capture size in Sunshine's log text, and the refresh rate logged after it
func lastCapture(text string) (w, h, hz int, ok bool) {
	all := capRes.FindAllStringSubmatchIndex(text, -1)
	if len(all) == 0 {
		return 0, 0, 0, false
	}
	m := all[len(all)-1]
	fmt.Sscan(text[m[2]:m[3]], &w)
	fmt.Sscan(text[m[4]:m[5]], &h)
	if r := capRate.FindStringSubmatch(text[m[1]:]); r != nil {
		fmt.Sscan(r[1], &hz)
	}
	return w, h, hz, true
}

func (h *captureHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if _, ok := h.caller(r.Context(), r.RemoteAddr); !ok {
		http.Error(w, "Laminas only", http.StatusForbidden)
		return
	}
	if h.log == "" {
		http.Error(w, "no -sunshine-log", http.StatusNotFound)
		return
	}
	f, err := os.Open(h.log)
	if err != nil {
		http.Error(w, "no log", http.StatusNotFound)
		return
	}
	defer f.Close()
	const tail = 512 << 10
	if st, err := f.Stat(); err == nil && st.Size() > tail {
		f.Seek(st.Size()-tail, io.SeekStart)
	}
	b, _ := io.ReadAll(io.LimitReader(f, tail))
	cw, ch, hz, ok := lastCapture(string(b))
	if !ok {
		http.Error(w, "not capturing yet", http.StatusNotFound)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]int{"w": cw, "h": ch, "hz": hz})
}
