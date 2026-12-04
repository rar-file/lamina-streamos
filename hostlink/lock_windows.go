//go:build windows

package main

import (
	"errors"

	"golang.org/x/sys/windows"
)

var (
	pLockWorkStation              = user32.NewProc("LockWorkStation")
	pWTSDisconnectSession         = windows.NewLazySystemDLL("wtsapi32.dll").NewProc("WTSDisconnectSession")
	pWTSGetActiveConsoleSessionId = windows.NewLazySystemDLL("kernel32.dll").NewProc("WTSGetActiveConsoleSessionId")
)

// lockScreen: how this PC locks itself. In the user's own session (lamina-hostlink as the normal
// user): LockWorkStation, exactly like Win+L. As a service (session 0, where LockWorkStation
// cannot reach the user's desktop): disconnect the console session, which also leaves the PC at
// its lock screen (the user signs in again to get their desktop back). No privilege is asked for.
func lockScreen(cmd string) func(string) error {
	if cmd != "" {
		return runLockCmd(cmd)
	}
	return func(string) error {
		var sid uint32
		if err := windows.ProcessIdToSessionId(windows.GetCurrentProcessId(), &sid); err == nil && sid == 0 {
			cs, _, _ := pWTSGetActiveConsoleSessionId.Call()
			if uint32(cs) == 0xFFFFFFFF {
				return errors.New("nobody is signed in at this PC")
			}
			if r, _, err := pWTSDisconnectSession.Call(0, cs, 0); r == 0 {
				return err
			}
			return nil
		}
		if r, _, err := pLockWorkStation.Call(); r == 0 {
			return err
		}
		return nil
	}
}
