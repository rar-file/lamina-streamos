package main

import (
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestDiagStore(t *testing.T) {
	dir := t.TempDir()
	d := newDiagStore(dir)
	clk := time.Unix(1000, 0)
	d.now = func() time.Time { return clk }
	d.perBoot, d.total = 100, 250
	boot := strings.Repeat("a", 32)

	if c, _ := d.put("lamina-c27fd8", boot, strings.NewReader("hello")); c != http.StatusNoContent {
		t.Fatalf("first upload: %d", c)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "lamina-c27fd8", boot+".log")); string(b) != "hello" {
		t.Fatalf("stored %q", b)
	}
	// too soon after the last one
	if c, _ := d.put("lamina-c27fd8", boot, strings.NewReader("again")); c != http.StatusTooManyRequests {
		t.Fatalf("too soon: %d", c)
	}
	clk = clk.Add(time.Minute)
	// the same boot again: replaced, not added
	if c, _ := d.put("lamina-c27fd8", boot, strings.NewReader("newer")); c != http.StatusNoContent {
		t.Fatalf("replace: %d", c)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "lamina-c27fd8", boot+".log")); string(b) != "newer" {
		t.Fatalf("replaced %q", b)
	}
	// limits and names
	for _, c := range []struct {
		node, boot, body string
		want             int
	}{
		{"lamina-x", boot, strings.Repeat("x", 101), http.StatusRequestEntityTooLarge},
		{"../etc", boot, "x", http.StatusForbidden},
		{"Lamina", boot, "x", http.StatusForbidden},
		{"lamina-y", "../../x", "x", http.StatusBadRequest},
		{"lamina-y", strings.Repeat("A", 32), "x", http.StatusBadRequest},
	} {
		clk = clk.Add(time.Minute)
		if got, why := d.put(c.node, c.boot, strings.NewReader(c.body)); got != c.want {
			t.Fatalf("%s %s: %d (%s), want %d", c.node, c.boot, got, why, c.want)
		}
	}
	// 250 bytes in all: the oldest boots go first
	for i, n := range []string{"lamina-a", "lamina-b", "lamina-c"} {
		clk = clk.Add(time.Minute)
		os.Chtimes(filepath.Join(dir, "lamina-c27fd8", boot+".log"), time.Unix(1, 0), time.Unix(1, 0))
		if c, _ := d.put(n, strings.Repeat(string(rune('b'+i)), 32), strings.NewReader(strings.Repeat("z", 100))); c != http.StatusNoContent {
			t.Fatalf("%s: %d", n, c)
		}
	}
	if _, err := os.Stat(filepath.Join(dir, "lamina-c27fd8")); !os.IsNotExist(err) {
		t.Fatalf("the oldest boot (and its empty node folder) should be gone: %v", err)
	}
	if sum := d.prune(); sum > d.total {
		t.Fatalf("store holds %d bytes, more than %d", sum, d.total)
	}
}
