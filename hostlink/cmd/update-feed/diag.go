package main

// Diagnostics from Laminas (lamina-diag, v0.7.6): POST /diag with this boot's logs, text, at most
// 2 MB. The node is who Lamina Link says it is (WhoIs), never what it says itself; the boot is
// X-Lamina-Boot (32 hex). Kept as <dir>/<node>/<boot>.log (the newest upload replaces the boot's
// earlier one), at most perBoot each and total in all: the oldest files go first. One upload per
// node every minSpacing at most.

import (
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"sync"
	"time"
)

var (
	nodeRe = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,62}$`)
	bootRe = regexp.MustCompile(`^[0-9a-f]{32}$`)
)

type diagStore struct {
	dir        string
	perBoot    int64
	total      int64
	minSpacing time.Duration
	mu         sync.Mutex
	last       map[string]time.Time
	now        func() time.Time
}

func newDiagStore(dir string) *diagStore {
	return &diagStore{dir: dir, perBoot: 2 << 20, total: 200 << 20, minSpacing: 20 * time.Second,
		last: map[string]time.Time{}, now: time.Now}
}

// put keeps one upload; the int is the HTTP status for the Lamina.
func (d *diagStore) put(node, boot string, body io.Reader) (int, string) {
	if !nodeRe.MatchString(node) {
		return http.StatusForbidden, "not a Lamina Link node name"
	}
	if !bootRe.MatchString(boot) {
		return http.StatusBadRequest, "X-Lamina-Boot must be 32 hex digits"
	}
	b, err := io.ReadAll(io.LimitReader(body, d.perBoot+1))
	if err != nil {
		return http.StatusBadRequest, "body: " + err.Error()
	}
	if int64(len(b)) > d.perBoot {
		return http.StatusRequestEntityTooLarge, fmt.Sprintf("at most %d bytes per boot", d.perBoot)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if t, ok := d.last[node]; ok && d.now().Sub(t) < d.minSpacing {
		return http.StatusTooManyRequests, "one upload a minute is plenty"
	}
	d.last[node] = d.now()
	nd := filepath.Join(d.dir, node)
	if err := os.MkdirAll(nd, 0o700); err != nil {
		return http.StatusInternalServerError, "store: " + err.Error()
	}
	f := filepath.Join(nd, boot+".log")
	tmp := f + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return http.StatusInternalServerError, "store: " + err.Error()
	}
	if err := os.Rename(tmp, f); err != nil {
		os.Remove(tmp)
		return http.StatusInternalServerError, "store: " + err.Error()
	}
	d.prune()
	return http.StatusNoContent, fmt.Sprintf("%d bytes", len(b))
}

// prune keeps the whole store under total, dropping the oldest boots first (mu held).
func (d *diagStore) prune() (sum int64) {
	type ent struct {
		path string
		size int64
		mod  time.Time
	}
	var all []ent
	filepath.Walk(d.dir, func(p string, fi os.FileInfo, err error) error {
		if err == nil && fi.Mode().IsRegular() && filepath.Ext(p) == ".log" {
			all = append(all, ent{p, fi.Size(), fi.ModTime()})
			sum += fi.Size()
		}
		return nil
	})
	sort.Slice(all, func(i, j int) bool { return all[i].mod.Before(all[j].mod) })
	for _, e := range all {
		if sum <= d.total {
			break
		}
		if os.Remove(e.path) == nil {
			sum -= e.size
			os.Remove(filepath.Dir(e.path)) // only if that node has nothing left
		}
	}
	return sum
}
