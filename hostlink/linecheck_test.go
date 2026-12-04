package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func lineTestServer() *httptest.Server {
	h := &lineHandler{caller: func(_ context.Context, remote string) (string, bool) {
		return "lamina-abc123", true
	}}
	return httptest.NewServer(h)
}

func TestLineDownAndUp(t *testing.T) {
	srv := lineTestServer()
	defer srv.Close()
	t0 := time.Now()
	res, err := http.Get(srv.URL + "/v1/line/down?seconds=1")
	if err != nil {
		t.Fatal(err)
	}
	n := 0
	buf := make([]byte, 1<<20)
	for {
		k, err := res.Body.Read(buf)
		n += k
		if err != nil {
			break
		}
	}
	res.Body.Close()
	if d := time.Since(t0); n < 1<<20 || d < 900*time.Millisecond || d > 3*time.Second {
		t.Fatalf("down: %d bytes in %v", n, d)
	}
	body := strings.NewReader(strings.Repeat("x", 3<<20))
	res, err = http.Post(srv.URL+"/v1/line/up", "application/octet-stream", body)
	if err != nil {
		t.Fatal(err)
	}
	var ans map[string]int64
	json.NewDecoder(res.Body).Decode(&ans)
	res.Body.Close()
	if ans["bytes"] != 3<<20 {
		t.Fatalf("up: the PC counted %d bytes", ans["bytes"])
	}
}

func TestLineOnlyForLaminas(t *testing.T) {
	h := &lineHandler{caller: func(_ context.Context, remote string) (string, bool) { return "lamina-host-other", false }}
	srv := httptest.NewServer(h)
	defer srv.Close()
	res, err := http.Get(srv.URL + "/v1/line/down?seconds=1")
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusForbidden {
		t.Fatalf("a non-Lamina got %d", res.StatusCode)
	}
}
