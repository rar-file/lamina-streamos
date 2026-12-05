//go:build !windows

package main

import "time"

// zoomRunner: a Linux PC (the cloud PC) zooms with its -zoom-cmd (default: -mode-cmd's program
// with "zoom", e.g. res.sh zoom get|set N); none = no zoom here
func zoomRunner(zoomCmd, modeCmd string) func(args ...string) (dpiResult, error) {
	if c := zoomCmdFor(zoomCmd, modeCmd); c != "" {
		return cmdZoom(c)
	}
	return nil
}

func dpiChild(args []string) {}

// screenAfresh: nothing to restart here (an X screen keeps its pointer over a zoom change)
func screenAfresh(instance string) func() (time.Duration, error) { return nil }
