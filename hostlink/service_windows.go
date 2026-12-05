//go:build windows

package main

// Lamina Host installed: lamina-hostlink runs as a Windows service ("LaminaLink"), so Lamina Link
// is up from boot, before anyone logs in (the lock screen can be streamed too).
//
// A service lives in session 0, which has no screen. The pairing window must appear on the PC's
// own screen, so the service starts a copy of itself ("-pair-window") in the logged-in user's
// session, on the user's desktop. That copy only shows the window and passes each tapped
// pattern back over its stdin/stdout; the service checks it (the window never sees the answer).
// Nobody logged in = no window = the request is denied.

import (
	"bufio"
	"fmt"
	"log"
	"os"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc"
)

var inService bool

// runAsService runs work under the service manager if this process was started as a service;
// it returns false (and does nothing) otherwise.
func runAsService(work func()) bool {
	is, err := svc.IsWindowsService()
	if err != nil || !is {
		return false
	}
	inService = true
	if err := svc.Run("LaminaLink", &linkService{work: work}); err != nil {
		log.Printf("service: %v", err)
	}
	return true
}

type linkService struct{ work func() }

func (l *linkService) Execute(args []string, r <-chan svc.ChangeRequest, s chan<- svc.Status) (bool, uint32) {
	s <- svc.Status{State: svc.StartPending}
	go l.work()
	s <- svc.Status{State: svc.Running, Accepts: svc.AcceptStop | svc.AcceptShutdown}
	for c := range r {
		switch c.Cmd {
		case svc.Interrogate:
			s <- c.CurrentStatus
		case svc.Stop, svc.Shutdown:
			s <- svc.Status{State: svc.StopPending}
			log.Printf("service: stopping")
			return false, 0
		}
	}
	return false, 0
}

// askPattern shows Lamina Host's pairing window on this PC's screen and returns "allowed",
// "denied", "locked" or "timeout".
func askPattern(node string, try func(string) (bool, int), timeout time.Duration) string {
	if !inService {
		return askPatternHere(node, try, timeout)
	}
	return askPatternInSession(node, try, timeout)
}

var (
	wtsapi32               = windows.NewLazySystemDLL("wtsapi32.dll")
	kernel32               = windows.NewLazySystemDLL("kernel32.dll")
	pWTSQueryUserToken     = wtsapi32.NewProc("WTSQueryUserToken")
	pWTSGetActiveConsoleId = kernel32.NewProc("WTSGetActiveConsoleSessionId")
)

func askPatternInSession(node string, try func(string) (bool, int), timeout time.Duration) string {
	sid, _, _ := pWTSGetActiveConsoleId.Call()
	if uint32(sid) == 0xFFFFFFFF {
		log.Printf("pair: %s: no one at this PC's screen; denied", node)
		return "denied"
	}
	var tok windows.Token
	if r, _, err := pWTSQueryUserToken.Call(sid, uintptr(unsafe.Pointer(&tok))); r == 0 {
		log.Printf("pair: %s: nobody is logged in to show the window (%v); denied", node, err)
		return "denied"
	}
	defer tok.Close()
	env, err := tok.Environ(false)
	if err != nil {
		env = nil
	}

	// pipes: the window's stdin (our answers) and stdout (its taps)
	sa := &windows.SecurityAttributes{InheritHandle: 1}
	sa.Length = uint32(unsafe.Sizeof(*sa))
	var inR, inW, outR, outW windows.Handle
	if err := windows.CreatePipe(&inR, &inW, sa, 0); err != nil {
		log.Printf("pair: pipe: %v", err)
		return "denied"
	}
	if err := windows.CreatePipe(&outR, &outW, sa, 0); err != nil {
		windows.CloseHandle(inR)
		windows.CloseHandle(inW)
		log.Printf("pair: pipe: %v", err)
		return "denied"
	}
	windows.SetHandleInformation(inW, windows.HANDLE_FLAG_INHERIT, 0) // our ends stay ours
	windows.SetHandleInformation(outR, windows.HANDLE_FLAG_INHERIT, 0)
	self, _ := os.Executable()
	cmdLine := fmt.Sprintf(`"%s" -pair-window "%s" %d`, self, strings.ReplaceAll(node, `"`, ""), int(timeout.Seconds()))
	desk, _ := windows.UTF16PtrFromString(`winsta0\default`)
	si := &windows.StartupInfo{Desktop: desk, Flags: windows.STARTF_USESTDHANDLES | startfForceOffFeedback, StdInput: inR, StdOutput: outW, StdErr: outW}
	si.Cb = uint32(unsafe.Sizeof(*si))
	pi := &windows.ProcessInformation{}
	cl, _ := windows.UTF16PtrFromString(cmdLine)
	var envBlock *uint16
	flags := uint32(windows.CREATE_NO_WINDOW)
	if env != nil {
		envBlock = makeEnvBlock(env)
		flags |= windows.CREATE_UNICODE_ENVIRONMENT
	}
	err = windows.CreateProcessAsUser(tok, nil, cl, nil, nil, true, flags, envBlock, nil, si, pi)
	windows.CloseHandle(inR)
	windows.CloseHandle(outW)
	if err != nil {
		windows.CloseHandle(inW)
		windows.CloseHandle(outR)
		log.Printf("pair: %s: could not open the window in session %d: %v; denied", node, sid, err)
		return "denied"
	}
	windows.CloseHandle(pi.Thread)
	proc := pi.Process
	defer windows.CloseHandle(proc)
	in := os.NewFile(uintptr(inW), "pair-window-in")
	out := os.NewFile(uintptr(outR), "pair-window-out")
	defer in.Close()
	defer out.Close()
	log.Printf("pair: %s: window shown in session %d", node, sid)

	result := make(chan string, 1)
	go func() {
		sc := bufio.NewScanner(out)
		for sc.Scan() {
			f := strings.Fields(sc.Text())
			switch {
			case len(f) == 2 && f[0] == "try" && patternOK(f[1]):
				ok, left := try(f[1])
				answer := "no"
				if ok {
					answer = "ok"
				}
				fmt.Fprintf(in, "%s %d\n", answer, left)
			case len(f) == 2 && f[0] == "result":
				result <- f[1]
				return
			}
		}
		result <- "denied"
	}()
	select {
	case res := <-result:
		switch res {
		case "allowed", "denied", "locked", "timeout":
		default:
			res = "denied"
		}
		windows.WaitForSingleObject(proc, 5000)
		return res
	case <-time.After(timeout + 30*time.Second):
		windows.TerminateProcess(proc, 1)
		return "timeout"
	}
}

// makeEnvBlock: KEY=value strings -> a Windows environment block (UTF-16, double-NUL ended).
func makeEnvBlock(env []string) *uint16 {
	var b []uint16
	for _, kv := range env {
		u, err := syscall.UTF16FromString(kv)
		if err != nil {
			continue
		}
		b = append(b, u...) // includes its NUL
	}
	b = append(b, 0)
	return &b[0]
}

// pairWindowChild: "-pair-window NODE SECONDS", started by the service in the user's session.
// Shows the window; every tap of Connect goes to the service as "try <pattern>", whose answer
// ("ok N" / "no N", N = tries left) comes back on stdin. Ends with "result <...>".
func pairWindowChild(args []string) {
	if len(args) < 2 {
		os.Exit(2)
	}
	secs, _ := strconv.Atoi(args[1])
	if secs <= 0 || secs > 600 {
		secs = 300
	}
	answers := bufio.NewScanner(os.Stdin)
	res := askPatternHere(args[0], func(p string) (bool, int) {
		fmt.Printf("try %s\n", p)
		if !answers.Scan() {
			return false, 0
		}
		f := strings.Fields(answers.Text())
		if len(f) != 2 {
			return false, 0
		}
		left, _ := strconv.Atoi(f[1])
		return f[0] == "ok", left
	}, time.Duration(secs)*time.Second)
	fmt.Printf("result %s\n", res)
}
