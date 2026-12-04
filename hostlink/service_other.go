//go:build !windows

package main

import "os"

// Lamina Host's service mode and pairing window exist on Windows only.
func runAsService(work func()) bool { return false }

func pairWindowChild(args []string) { os.Exit(2) }

var inService bool // only the Windows service mode sets it
