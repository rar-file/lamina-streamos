//go:build !windows

package main

import (
	"log"
	"time"
)

// askPattern: Lamina Host's window exists on Windows only; elsewhere every request is denied.
func askPattern(node string, try func(string) (bool, int), timeout time.Duration) string {
	log.Printf("pair: %s: no window on this system, denied", node)
	return "denied"
}
