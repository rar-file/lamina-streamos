package main

import (
	"fmt"
	"strconv"
	"sync"
	"testing"
	"time"
)

// a screen whose zoom starts at 100 %: the Lamina's 150 % while it streams, 100 % again after
func TestZoomSetAndGiveBack(t *testing.T) {
	var mu sync.Mutex
	cur, calls := 100, []string{}
	run := func(args ...string) (dpiResult, error) {
		mu.Lock()
		defer mu.Unlock()
		calls = append(calls, fmt.Sprint(args))
		if args[0] == "set" {
			cur, _ = strconv.Atoi(args[1])
			return dpiResult{Found: true, Name: "VDD by MTT", Cur: cur, Rec: 100, Now: cur}, nil
		}
		return dpiResult{Found: true, Name: "VDD by MTT", Cur: cur, Rec: 100}, nil
	}
	z := newZoomer(run)
	z.retry = time.Millisecond
	z.want("100.64.0.128", zoomWant{node: "lamina-3e0267", scale: 150, mmW: 294, mmH: 165, ppi: 166})
	z.want("100.64.0.9", zoomWant{node: "bad", scale: 137}) // not a Windows scale: ignored
	z.started("100.64.0.128")
	for i := 0; i < 200; i++ {
		mu.Lock()
		c := cur
		mu.Unlock()
		if c == 150 {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	if cur != 150 {
		t.Fatalf("zoom %d%%, want 150 (calls %v)", cur, calls)
	}
	z.gone("100.64.0.9") // another address: nothing
	if cur != 150 {
		t.Fatalf("someone else leaving changed the zoom to %d", cur)
	}
	z.gone("100.64.0.128")
	if cur != 100 {
		t.Fatalf("zoom %d%% after the Lamina left, want 100 back", cur)
	}
	if _, ok := z.wants["100.64.0.9"]; ok {
		t.Fatal("a scale Windows does not have was kept")
	}
}
