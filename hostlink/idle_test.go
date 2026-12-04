package main

import (
	"testing"
	"time"
)

func TestIdleFor(t *testing.T) {
	// by Sunshine's base port: a second Sunshine at a port offset gets the same limits
	for port, want := range map[int]time.Duration{
		47984: 30 * time.Second,
		47989: 6 * time.Minute,
		48010: 6 * time.Minute,
		47901: 6 * time.Minute,
	} {
		if got := idleFor(port); got != want {
			t.Errorf("idleFor(%d) = %v, want %v", port, got, want)
		}
	}
}
