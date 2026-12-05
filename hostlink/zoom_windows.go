//go:build windows

package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// zoomRunner: how this PC reads and sets the virtual display's zoom. The DPI scale is the
// signed-in user's own setting: as a service (session 0) "-dpi" runs in that user's session; in
// the user's own session it runs there directly. A -zoom-cmd replaces it.
func zoomRunner(zoomCmd, modeCmd string) func(args ...string) (dpiResult, error) {
	if zoomCmd != "" {
		return cmdZoom(zoomCmd)
	}
	return func(args ...string) (dpiResult, error) {
		var sid uint32
		if err := windows.ProcessIdToSessionId(windows.GetCurrentProcessId(), &sid); err == nil && sid == 0 {
			cs, _, _ := pWTSGetActiveConsoleSessionId.Call()
			if uint32(cs) == 0xFFFFFFFF {
				return dpiResult{}, errors.New("nobody is signed in at this PC")
			}
			out, err := runInSession(uint32(cs), append([]string{"-dpi"}, args...)...)
			if err != nil {
				return dpiResult{}, err
			}
			return parseDpiResult(out)
		}
		self, _ := os.Executable()
		out, err := exec.Command(self, append([]string{"-dpi"}, args...)...).Output()
		if err != nil {
			return dpiResult{}, err
		}
		return parseDpiResult(string(out))
	}
}

// startfForceOffFeedback (STARTF_FORCEOFFFEEDBACK): no "app starting" pointer while a program of
// ours starts in the user's session. Installer CI: with the zoom's "-dpi get" child started at
// each stream's start, every frame changed everywhere for the rest of the stream (17-36 fps, whole
// frames converted on the Lamina; 47575859964, 47577790870, 47577810378); the same build without
// that child streamed 55 fps (47579737143, 47579715227). The suspect: the animated "app starting"
// pointer, which the virtual display cannot show as its hardware cursor, so the pointer is drawn
// into the picture from then on (what a software cursor did in 0.2.1's tests).
const startfForceOffFeedback = 0x00000080

// runInSession: this program with args in session sid (the signed-in user's token), its output
func runInSession(sid uint32, args ...string) (string, error) {
	var tok windows.Token
	if r, _, err := pWTSQueryUserToken.Call(uintptr(sid), uintptr(unsafe.Pointer(&tok))); r == 0 {
		return "", fmt.Errorf("no user token in session %d: %v", sid, err)
	}
	defer tok.Close()
	self, err := os.Executable()
	if err != nil {
		return "", err
	}
	sa := &windows.SecurityAttributes{InheritHandle: 1}
	sa.Length = uint32(unsafe.Sizeof(*sa))
	var rd, wr windows.Handle
	if err := windows.CreatePipe(&rd, &wr, sa, 0); err != nil {
		return "", err
	}
	rf := os.NewFile(uintptr(rd), "child")
	defer rf.Close()
	windows.SetHandleInformation(rd, windows.HANDLE_FLAG_INHERIT, 0)
	desk, _ := windows.UTF16PtrFromString(`winsta0\default`)
	si := &windows.StartupInfo{Desktop: desk, Flags: windows.STARTF_USESTDHANDLES | startfForceOffFeedback, StdOutput: wr, StdErr: wr}
	si.Cb = uint32(unsafe.Sizeof(*si))
	pi := &windows.ProcessInformation{}
	cl, _ := windows.UTF16PtrFromString(fmt.Sprintf(`"%s" %s`, self, strings.Join(args, " ")))
	err = windows.CreateProcessAsUser(tok, nil, cl, nil, nil, true, windows.CREATE_NO_WINDOW, nil, nil, si, pi)
	windows.CloseHandle(wr)
	if err != nil {
		return "", err
	}
	defer windows.CloseHandle(pi.Process)
	windows.CloseHandle(pi.Thread)
	done := make(chan []byte, 1)
	go func() {
		b, _ := io.ReadAll(io.LimitReader(rf, 64<<10))
		done <- b
	}()
	if ev, _ := windows.WaitForSingleObject(pi.Process, uint32((15 * time.Second).Milliseconds())); ev != windows.WAIT_OBJECT_0 {
		windows.TerminateProcess(pi.Process, 1)
		return "", fmt.Errorf("%s did not finish", args[0])
	}
	select {
	case b := <-done:
		return string(b), nil
	case <-time.After(2 * time.Second):
		return "", fmt.Errorf("%s: no answer", args[0])
	}
}
