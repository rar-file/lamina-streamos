//go:build windows

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

var pSystemParametersInfo = user32.NewProc("SystemParametersInfoW")

const (
	spiGetFontSmoothingType = 0x200A
	spiSetFontSmoothingType = 0x200B
	spifUpdateAndSend       = 0x3 // SPIF_UPDATEINIFILE | SPIF_SENDWININICHANGE: the user's own setting, told to every window
)

// fontSmoothRunner: the signed-in user's font smoothing type, read and set in that user's session
// (as a service, "-fontsmooth" runs there, started like the zoom's "-dpi": no window, no "app
// starting" pointer)
func fontSmoothRunner() func(args ...string) (int, error) {
	return func(args ...string) (int, error) {
		var out string
		var sid uint32
		if err := windows.ProcessIdToSessionId(windows.GetCurrentProcessId(), &sid); err == nil && sid == 0 {
			cs, _, _ := pWTSGetActiveConsoleSessionId.Call()
			if uint32(cs) == 0xFFFFFFFF {
				return 0, errors.New("nobody is signed in at this PC")
			}
			o, err := runInSession(uint32(cs), append([]string{"-fontsmooth"}, args...)...)
			if err != nil {
				return 0, err
			}
			out = o
		} else {
			out = fontSmoothChildOut(args)
		}
		var r struct {
			Type int    `json:"type"`
			Err  string `json:"err"`
		}
		lines := strings.Split(strings.TrimSpace(out), "\n")
		if err := json.Unmarshal([]byte(strings.TrimSpace(lines[len(lines)-1])), &r); err != nil {
			return 0, fmt.Errorf("no answer (%v)", err)
		}
		if r.Err != "" {
			return 0, errors.New(r.Err)
		}
		return r.Type, nil
	}
}

func fontSmoothNow() (int, error) {
	var t uint32
	if r, _, err := pSystemParametersInfo.Call(spiGetFontSmoothingType, 0, uintptr(unsafe.Pointer(&t)), 0); r == 0 {
		return 0, fmt.Errorf("SPI_GETFONTSMOOTHINGTYPE: %v", err)
	}
	return int(t), nil
}

func fontSmoothChildOut(args []string) string {
	res := map[string]any{}
	t, err := fontSmoothNow()
	if err == nil && len(args) >= 2 && args[0] == "set" {
		n, _ := strconv.Atoi(args[1])
		if n == 1 || n == 2 {
			if r, _, e := pSystemParametersInfo.Call(spiSetFontSmoothingType, 0, uintptr(n), spifUpdateAndSend); r == 0 {
				err = fmt.Errorf("SPI_SETFONTSMOOTHINGTYPE: %v", e)
			} else {
				t, err = fontSmoothNow()
			}
		}
	}
	if err != nil {
		res["err"] = err.Error()
	}
	res["type"] = t
	b, _ := json.Marshal(res)
	return string(b) + "\n"
}

// fontSmoothChild: "-fontsmooth get" or "-fontsmooth set N" in the user's session; one JSON line
func fontSmoothChild(args []string) {
	os.Stdout.WriteString(fontSmoothChildOut(args))
	os.Exit(0)
}
