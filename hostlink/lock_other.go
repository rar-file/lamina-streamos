//go:build !windows

package main

import (
	"errors"
	"os"
)

// lockScreen: on a Linux PC (e.g. a Lamina cloud PC) the lock is a command, e.g.
// -lock-cmd "loginctl lock-sessions"
func lockScreen(cmd string) func(string) error {
	if cmd != "" {
		return runLockCmd(cmd)
	}
	return func(string) error { return errors.New("no way to lock this system (set -lock-cmd)") }
}

// lockNowChild: only the Windows service starts "-lock-now"
func lockNowChild() { os.Exit(2) }
