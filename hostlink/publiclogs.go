package main

// publiclogs.go (Lamina Host 0.2.5): the logs readable without an administrator. Sunshine's log and
// ours sit where only SYSTEM and administrators can read them; every 30 s their last 1 MB is copied,
// with every line that could carry a secret left out (PINs, passwords, keys, pairing values,
// certificates), to a folder every user of this PC can read (install.ps1 sets its access):
// ProgramData\Lamina Host\logs-public\sunshine.log and hostlink.log.

import (
	"bufio"
	"bytes"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"time"
)

// (whole word "pin": "ping", "stopping" and "mapping" lines stay)
var secretLine = regexp.MustCompile(`(?i)(\bpins?\b|passw|cred|secret|token|auth|key|cert|salt|challenge|signature|cookie|bearer)`)

// publicCopy: the last max bytes of src, whole lines only, without the secret-looking ones, to dst
func publicCopy(src, dst string, max int64) error {
	f, err := os.Open(src)
	if err != nil {
		return err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return err
	}
	off := st.Size() - max
	if off < 0 {
		off = 0
	}
	if _, err := f.Seek(off, io.SeekStart); err != nil {
		return err
	}
	var out bytes.Buffer
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64<<10), 1<<20)
	first := off > 0
	for sc.Scan() {
		if first { // (a cut line)
			first = false
			continue
		}
		line := sc.Bytes()
		if secretLine.Match(line) {
			continue
		}
		out.Write(line)
		out.WriteByte('\n')
	}
	tmp := dst + ".tmp"
	if err := os.WriteFile(tmp, out.Bytes(), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, dst)
}

// publicLogs: the copies, every 30 s, for good
func publicLogs(dir string, logs map[string]string) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return
	}
	for {
		for name, src := range logs {
			if src != "" {
				publicCopy(src, filepath.Join(dir, name), 1<<20)
			}
		}
		time.Sleep(30 * time.Second)
	}
}
