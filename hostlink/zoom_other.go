//go:build !windows

package main

// zoomRunner: a Linux PC (the cloud PC) zooms with its -zoom-cmd (default: -mode-cmd's program
// with "zoom", e.g. res.sh zoom get|set N); none = no zoom here
func zoomRunner(zoomCmd, modeCmd string) func(args ...string) (dpiResult, error) {
	if c := zoomCmdFor(zoomCmd, modeCmd); c != "" {
		return cmdZoom(c)
	}
	return nil
}

func dpiChild(args []string) {}
