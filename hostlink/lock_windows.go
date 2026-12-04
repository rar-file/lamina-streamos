//go:build windows

package main

import (
	"errors"
	"fmt"
	"log"
	"os"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	pLockWorkStation              = user32.NewProc("LockWorkStation")
	pWTSDisconnectSession         = windows.NewLazySystemDLL("wtsapi32.dll").NewProc("WTSDisconnectSession")
	pWTSGetActiveConsoleSessionId = windows.NewLazySystemDLL("kernel32.dll").NewProc("WTSGetActiveConsoleSessionId")
)

// lockScreen: how this PC locks itself. In the user's own session (lamina-hostlink as the normal
// user): LockWorkStation, exactly like Win+L. As a service (session 0, where LockWorkStation
// cannot reach the user's desktop): a copy of itself ("-lock-now") in the signed-in user's session
// calls LockWorkStation there, so the session stays (Sunshine keeps running, and a Lamina that
// comes back reconnects at once: disconnecting the session restarted Sunshine, which cost the
// returning Lamina ~25 s in CI run 47392048904). Only if that copy cannot start, the console
// session is disconnected, which also leaves the PC at its lock screen. No privilege is asked for.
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
			err := lockInSession(uint32(cs))
			if err == nil {
				log.Printf("lock: locked session %d (its own lock screen; Sunshine keeps running)", cs)
				return nil
			}
			log.Printf("lock: could not lock session %d from inside (%v): disconnecting it instead", cs, err)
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

// lockInSession: "-lock-now" in that session (the signed-in user's token), which calls
// LockWorkStation on the user's own desktop
func lockInSession(sid uint32) error {
	var tok windows.Token
	if r, _, err := pWTSQueryUserToken.Call(uintptr(sid), uintptr(unsafe.Pointer(&tok))); r == 0 {
		return fmt.Errorf("no user token in session %d: %v", sid, err)
	}
	defer tok.Close()
	self, err := os.Executable()
	if err != nil {
		return err
	}
	desk, _ := windows.UTF16PtrFromString(`winsta0\default`)
	si := &windows.StartupInfo{Desktop: desk}
	si.Cb = uint32(unsafe.Sizeof(*si))
	pi := &windows.ProcessInformation{}
	cl, _ := windows.UTF16PtrFromString(fmt.Sprintf(`"%s" -lock-now`, self))
	if err := windows.CreateProcessAsUser(tok, nil, cl, nil, nil, false, windows.CREATE_NO_WINDOW, nil, nil, si, pi); err != nil {
		return err
	}
	defer windows.CloseHandle(pi.Process)
	windows.CloseHandle(pi.Thread)
	if ev, _ := windows.WaitForSingleObject(pi.Process, uint32((5 * time.Second).Milliseconds())); ev != windows.WAIT_OBJECT_0 {
		return errors.New("-lock-now did not finish")
	}
	var code uint32
	if err := windows.GetExitCodeProcess(pi.Process, &code); err != nil || code != 0 {
		return fmt.Errorf("-lock-now: exit %d", code)
	}
	return nil
}

// lockNowChild: "-lock-now", started in the user's session: lock this desktop like Win+L
func lockNowChild() {
	if r, _, _ := pLockWorkStation.Call(); r == 0 {
		os.Exit(1)
	}
	os.Exit(0)
}
