//go:build !windows

package main

// fontSmoothRunner: only Windows has ClearType to turn off (an X screen's fonts are the cloud PC's own)
func fontSmoothRunner() func(args ...string) (int, error) { return nil }

func fontSmoothChild(args []string) {}
