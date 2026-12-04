//go:build windows

// The Windows side of Lamina Host's self-update (see hostupdate.go). lamina-hostlink runs as the
// LaminaLink service (SYSTEM), so it can update Lamina Host with no prompt:
//   - every few hours it reads the signed host manifest from the update feed (over Lamina Link);
//   - a newer version is downloaded and checked (size, SHA-256 from the signed manifest);
//   - it is put in place only while no Lamina is streaming: the tree as it is goes to
//     <data>\updates\previous (Sunshine's config folder is never touched), the Lamina Host and
//     Lamina Cam services stop, the new files go in (its own program is renamed, which Windows
//     allows while it runs), an update.ps1 in the package may adjust settings, the services
//     start again, and Lamina Link restarts into the new lamina-hostlink;
//   - the new one keeps itself only if Sunshine answers and the services run within 90 s;
//     otherwise it puts the previous version back and that version is never tried again. If the
//     new one does not even start, a guard (the old program) does that after 150 s.
package main

import (
	"archive/zip"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

type hostUpdater struct {
	feed    func() (string, *http.Client) // the channel's base URL ("" = not reachable now) and the client for it
	channel string
	install string // C:\Program Files\Lamina Host
	data    string // C:\ProgramData\Lamina Host
	every   time.Duration
	idle    func() bool // no Lamina is streaming
	said    string
}

type hostUpdateState struct {
	Trying   string `json:"trying"`
	Previous string `json:"previous"`
	Since    int64  `json:"since"`
}

func (u *hostUpdater) dir() string { return filepath.Join(u.data, "updates") }

func (u *hostUpdater) current() string {
	b, _ := os.ReadFile(filepath.Join(u.install, "VERSION"))
	return strings.TrimSpace(string(b))
}

func (u *hostUpdater) readState() hostUpdateState {
	var s hostUpdateState
	if b, err := os.ReadFile(filepath.Join(u.dir(), "state.json")); err == nil {
		json.Unmarshal(b, &s)
	}
	return s
}

func (u *hostUpdater) writeState(s hostUpdateState) {
	b, _ := json.Marshal(s)
	p := filepath.Join(u.dir(), "state.json")
	os.WriteFile(p+".tmp", b, 0o600)
	os.Rename(p+".tmp", p)
}

func (u *hostUpdater) isBad(v string) bool {
	b, _ := os.ReadFile(filepath.Join(u.dir(), "bad"))
	for _, l := range strings.Split(string(b), "\n") {
		if strings.TrimSpace(l) == v {
			return true
		}
	}
	return false
}

func (u *hostUpdater) note(file, line string) {
	f, err := os.OpenFile(filepath.Join(u.dir(), file), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err == nil {
		fmt.Fprintln(f, line)
		f.Close()
	}
}

func (u *hostUpdater) once(format string, a ...any) {
	if s := fmt.Sprintf(format, a...); s != u.said {
		log.Print(s)
		u.said = s
	}
}

// run: settle a version on trial, then look for updates now and every u.every
func (u *hostUpdater) run() {
	os.MkdirAll(u.dir(), 0o700)
	if m, _ := filepath.Glob(filepath.Join(u.install, "link", "lamina-hostlink.exe.old-*")); len(m) > 0 {
		for _, f := range m {
			os.Remove(f) // fails while a guard still runs from it: then next time
		}
	}
	u.settle()
	time.Sleep(20 * time.Second)
	for {
		if err := u.check(); err != nil {
			u.once("host update: %v", err)
		}
		time.Sleep(u.every)
	}
}

func fetch(c *http.Client, url string, max int64, timeout time.Duration) ([]byte, error) {
	cl := *c
	cl.Timeout = timeout
	r, err := cl.Get(url)
	if err != nil {
		return nil, err
	}
	defer r.Body.Close()
	if r.StatusCode != 200 {
		return nil, fmt.Errorf("%s: HTTP %d", url, r.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(r.Body, max+1))
	if err == nil && int64(len(b)) > max {
		err = fmt.Errorf("%s: more than %d bytes", url, max)
	}
	return b, err
}

func fileSha(p string) (int64, string) {
	f, err := os.Open(p)
	if err != nil {
		return -1, ""
	}
	defer f.Close()
	h := sha256.New()
	n, _ := io.Copy(h, f)
	return n, hex.EncodeToString(h.Sum(nil))
}

func (u *hostUpdater) check() error {
	base, client := u.feed()
	if base == "" {
		return errors.New("the update feed is not reachable yet")
	}
	body, err := fetch(client, base+"/manifest.json", 64<<10, 30*time.Second)
	if err != nil {
		return err
	}
	sig, err := fetch(client, base+"/manifest.json.sig", 1024, 30*time.Second)
	if err != nil {
		return err
	}
	pub, err := hostUpdatePub()
	if err != nil {
		return err
	}
	m, err := verifyHostManifest(pub, body, sig, u.channel)
	if err != nil {
		return fmt.Errorf("%v; ignored", err)
	}
	cur := u.current()
	switch {
	case !versionNewer(m.Version, cur):
		u.once("host update: up to date (v%s; the feed has v%s)", cur, m.Version)
		return nil
	case u.isBad(m.Version):
		u.once("host update: v%s skipped (it failed before)", m.Version)
		return nil
	case m.MinInstaller != "" && versionNewer(m.MinInstaller, cur):
		u.once("host update: v%s needs the installer (v%s or newer); this is v%s", m.Version, m.MinInstaller, cur)
		return nil
	}
	zp := filepath.Join(u.dir(), m.File)
	if n, h := fileSha(zp); n != m.Size || h != m.Sha256 {
		log.Printf("host update: found v%s (%d KB), downloading", m.Version, m.Size/1024)
		b, err := fetch(client, base+"/"+m.File, m.Size, 30*time.Minute)
		if err != nil {
			return fmt.Errorf("download of v%s failed: %v", m.Version, err)
		}
		sum := sha256.Sum256(b)
		if int64(len(b)) != m.Size || hex.EncodeToString(sum[:]) != m.Sha256 {
			return fmt.Errorf("v%s download does not match its signed checksum; dropped", m.Version)
		}
		if err := os.WriteFile(zp, b, 0o600); err != nil {
			return err
		}
	}
	// only while no Lamina streams (looked at every 30 s, for up to one check period)
	for t := time.Now(); !u.idle(); {
		if time.Since(t) > u.every {
			return fmt.Errorf("v%s ready; waiting for a moment when no Lamina streams", m.Version)
		}
		u.once("host update: v%s ready; waiting for a moment when no Lamina streams", m.Version)
		time.Sleep(30 * time.Second)
	}
	return u.apply(m, zp)
}

func unzip(zp, dst string) error {
	r, err := zip.OpenReader(zp)
	if err != nil {
		return err
	}
	defer r.Close()
	for _, f := range r.File {
		name := filepath.FromSlash(f.Name)
		if filepath.IsAbs(name) || strings.Contains(name, "..") || strings.Contains(name, ":") {
			return fmt.Errorf("bad path in the package: %q", f.Name)
		}
		p := filepath.Join(dst, name)
		if f.FileInfo().IsDir() {
			os.MkdirAll(p, 0o755)
			continue
		}
		os.MkdirAll(filepath.Dir(p), 0o755)
		rc, err := f.Open()
		if err != nil {
			return err
		}
		w, err := os.Create(p)
		if err == nil {
			_, err = io.Copy(w, rc)
			w.Close()
		}
		rc.Close()
		if err != nil {
			return err
		}
	}
	return nil
}

// keepOut: what an update never replaces or carries: Sunshine's own settings and state, and our
// renamed programs
func keepOut(rel string) bool {
	r := strings.ToLower(rel)
	return r == `sunshine\config` || strings.HasPrefix(r, `sunshine\config\`) ||
		strings.HasSuffix(r, ".old") || strings.Contains(r, ".old-") || strings.HasSuffix(r, ".bad")
}

func copyTree(src, dst string) error {
	if err := os.MkdirAll(dst, 0o755); err != nil {
		return err
	}
	return filepath.Walk(src, func(p string, fi os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(src, p)
		if rel == "." {
			return nil
		}
		if keepOut(rel) {
			if fi.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		t := filepath.Join(dst, rel)
		if fi.IsDir() {
			return os.MkdirAll(t, 0o755)
		}
		in, err := os.Open(p)
		if err != nil {
			return err
		}
		defer in.Close()
		out, err := os.Create(t)
		if err != nil {
			return err
		}
		_, err = io.Copy(out, in)
		if cerr := out.Close(); err == nil {
			err = cerr
		}
		return err
	})
}

func serviceTo(name string, start bool) {
	m, err := mgr.Connect()
	if err != nil {
		return
	}
	defer m.Disconnect()
	s, err := m.OpenService(name)
	if err != nil {
		return // not installed (e.g. Lamina Cam before Windows 11)
	}
	defer s.Close()
	want := svc.Stopped
	if start {
		want = svc.Running
		s.Start()
	} else {
		s.Control(svc.Stop)
	}
	for i := 0; i < 60; i++ {
		if st, err := s.Query(); err != nil || st.State == want {
			return
		}
		time.Sleep(500 * time.Millisecond)
	}
}

func serviceRunning(name string) (bool, bool) { // (installed, running)
	m, err := mgr.Connect()
	if err != nil {
		return false, false
	}
	defer m.Disconnect()
	s, err := m.OpenService(name)
	if err != nil {
		return false, false
	}
	defer s.Close()
	st, err := s.Query()
	return true, err == nil && st.State == svc.Running
}

func (u *hostUpdater) stopHost() {
	serviceTo("LaminaHost", false)
	serviceTo("LaminaCam", false)
	// Windows' camera service keeps Lamina Cam's DLL loaded after an app used it
	serviceTo("FrameServerMonitor", false)
	serviceTo("FrameServer", false)
}

func (u *hostUpdater) startHost() {
	serviceTo("LaminaHost", true)
	serviceTo("LaminaCam", true)
}

// startDetached: a program that outlives this service process (the guard)
func startDetached(exe string, args ...string) error {
	c := exec.Command(exe, args...)
	c.SysProcAttr = &windows.SysProcAttr{CreationFlags: windows.CREATE_NEW_PROCESS_GROUP | windows.DETACHED_PROCESS}
	return c.Start()
}

func (u *hostUpdater) apply(m *hostManifest, zp string) error {
	cur := u.current()
	nd := filepath.Join(u.dir(), m.Version)
	os.RemoveAll(nd)
	if err := unzip(zp, nd); err != nil {
		return fmt.Errorf("v%s package: %v", m.Version, err)
	}
	if v, _ := os.ReadFile(filepath.Join(nd, "VERSION")); strings.TrimSpace(string(v)) != m.Version {
		return fmt.Errorf("v%s package says it is v%s; dropped", m.Version, strings.TrimSpace(string(v)))
	}
	for _, f := range []string{`sunshine\sunshine.exe`, `link\lamina-hostlink.exe`} {
		if _, err := os.Stat(filepath.Join(nd, f)); err != nil {
			return fmt.Errorf("v%s package lacks %s; dropped", m.Version, f)
		}
	}
	prev := filepath.Join(u.dir(), "previous")
	os.RemoveAll(prev)
	if err := copyTree(u.install, prev); err != nil {
		return fmt.Errorf("could not keep v%s: %v", cur, err)
	}
	// this program moves aside first (Windows lets a running program be renamed): if that fails,
	// nothing has been stopped yet. The previous update's guard may still run from ".old" (it
	// waits 150 s), so that name may be taken: then a name of its own.
	self := filepath.Join(u.install, "link", "lamina-hostlink.exe")
	old := self + ".old"
	if os.Remove(old) != nil && fileExists(old) {
		old = fmt.Sprintf("%s.old-%d", self, time.Now().Unix())
	}
	if err := os.Rename(self, old); err != nil {
		return fmt.Errorf("could not move this program aside: %v", err)
	}
	log.Printf("host update: installing v%s over v%s (no Lamina is streaming)", m.Version, cur)
	u.stopHost()
	if err := copyTree(nd, u.install); err != nil {
		log.Printf("host update: copying v%s failed (%v); putting v%s back", m.Version, err, cur)
		os.Rename(self, self+".bad")
		copyTree(prev, u.install)
		u.startHost()
		return err
	}
	if ps := filepath.Join(nd, "update.ps1"); fileExists(ps) {
		out, err := exec.Command("powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", ps,
			"-Install", u.install, "-Data", u.data, "-From", cur).CombinedOutput()
		log.Printf("host update: update.ps1: %v %s", err, strings.TrimSpace(string(out)))
	}
	u.writeState(hostUpdateState{Trying: m.Version, Previous: cur, Since: time.Now().Unix()})
	if err := startDetached(old, "-host-guard", u.data, u.install); err != nil {
		log.Printf("host update: no guard (%v)", err)
	}
	u.startHost()
	u.note("history", fmt.Sprintf("%s installed v%s over v%s", time.Now().UTC().Format(time.RFC3339), m.Version, cur))
	log.Printf("host update: v%s in place; Lamina Link restarts into it", m.Version)
	os.Exit(3) // the service manager starts LaminaLink again (its failure action), now the new program
	return nil
}

func fileExists(p string) bool { _, err := os.Stat(p); return err == nil }

// healthy: Sunshine answers on this PC and the services run, within d
func (u *hostUpdater) healthy(d time.Duration) (bool, string) {
	why := "Sunshine does not answer"
	for t := time.Now(); time.Since(t) < d; time.Sleep(2 * time.Second) {
		if inst, run := serviceRunning("LaminaHost"); inst && !run {
			why = "the Lamina Host service does not run"
			continue
		}
		if inst, run := serviceRunning("LaminaCam"); inst && !run {
			why = "the Lamina Cam service does not run"
			continue
		}
		c := http.Client{Timeout: 3 * time.Second}
		r, err := c.Get("http://127.0.0.1:47989/serverinfo")
		if err != nil {
			why = "Sunshine does not answer"
			continue
		}
		r.Body.Close()
		if r.StatusCode == 200 {
			return true, ""
		}
		why = fmt.Sprintf("Sunshine answers %d", r.StatusCode)
	}
	return false, why
}

// settle: a version on trial is kept or put back
func (u *hostUpdater) settle() {
	st := u.readState()
	if st.Trying == "" {
		return
	}
	if st.Trying != u.current() {
		u.writeState(hostUpdateState{})
		return
	}
	if ok, why := u.healthy(90 * time.Second); ok {
		u.writeState(hostUpdateState{})
		u.note("history", fmt.Sprintf("%s confirmed v%s (was v%s)", time.Now().UTC().Format(time.RFC3339), st.Trying, st.Previous))
		log.Printf("host update: v%s confirmed (was v%s)", st.Trying, st.Previous)
		return
	} else {
		u.rollback(st, why)
		os.Exit(3) // Lamina Link starts again: the previous program
	}
}

// rollback: the previous version back in place; the failed one is never tried again
func (u *hostUpdater) rollback(st hostUpdateState, why string) {
	log.Printf("host update: v%s failed (%s); going back to v%s", st.Trying, why, st.Previous)
	u.stopHost()
	self := filepath.Join(u.install, "link", "lamina-hostlink.exe")
	os.Remove(self + ".bad")
	os.Rename(self, self+".bad") // may be the program that is running now
	if err := copyTree(filepath.Join(u.dir(), "previous"), u.install); err != nil {
		log.Printf("host update: putting v%s back: %v", st.Previous, err)
	}
	u.note("bad", st.Trying)
	u.writeState(hostUpdateState{})
	u.startHost()
	u.note("history", fmt.Sprintf("%s v%s failed (%s); back on v%s", time.Now().UTC().Format(time.RFC3339), st.Trying, why, st.Previous))
	log.Printf("host update: back on v%s; v%s will not be tried again", st.Previous, st.Trying)
}

// hostGuard: "-host-guard DATA INSTALL", the previous program, started just before Lamina Link
// restarts into a new version: if that version has not kept itself after 150 s (it never started,
// or hangs), it is put back from here
func hostGuard(args []string) {
	if len(args) < 2 {
		return
	}
	u := &hostUpdater{data: args[0], install: args[1]}
	if f, err := os.OpenFile(filepath.Join(u.data, "hostlink.log"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600); err == nil {
		log.SetOutput(f)
	}
	time.Sleep(150 * time.Second)
	st := u.readState()
	if st.Trying == "" {
		return
	}
	log.Printf("host update: guard: v%s did not keep itself within 150 s", st.Trying)
	serviceTo("LaminaLink", false)
	u.rollback(st, "the new Lamina Link did not confirm itself within 150 s")
	serviceTo("LaminaLink", true)
}
