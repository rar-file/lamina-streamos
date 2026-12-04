//go:build !windows

package main

import (
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"time"
)

type vddConfig struct{}

// a Linux PC (the cloud PC): -mode-cmd "prog args" W H FPS; exit 0 = done, 3 = not possible
func setScreenMode(m modeRequest, h *modeHandler) (string, string) {
	if h.cmd == "" {
		return "unsupported", "no -mode-cmd"
	}
	f := strings.Fields(h.cmd)
	args := append(f[1:], fmt.Sprint(m.W), fmt.Sprint(m.H), fmt.Sprint(m.FPS))
	cmd := exec.Command(f[0], args...)
	done := make(chan error, 1)
	if err := cmd.Start(); err != nil {
		return "unsupported", err.Error()
	}
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		var ee *exec.ExitError
		if err == nil {
			return "ok", "mode-cmd"
		} else if errors.As(err, &ee) && ee.ExitCode() == 3 {
			return "unsupported", "mode-cmd: not possible"
		}
		return "unsupported", "mode-cmd: " + err.Error()
	case <-time.After(10 * time.Second):
		cmd.Process.Kill()
		return "unsupported", "mode-cmd: no answer in 10 s"
	}
}

func newVddConfig(settings, instance string) vddConfig { return vddConfig{} }
