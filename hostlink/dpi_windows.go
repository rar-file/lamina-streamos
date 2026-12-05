//go:build windows

package main

// The zoom (DPI scale) of the virtual display, the way Windows' own Settings app sets it:
// DisplayConfigGetDeviceInfo / DisplayConfigSetDeviceInfo with the (undocumented but stable since
// Windows 10 1607) DPI-scale device-info types -3 (get) and -4 (set), relative to the scale
// Windows recommends for that monitor; as in the open-source SetDPI tool. It is the signed-in
// user's own setting, so this runs in that user's session ("-dpi get|set N", started by the
// service; see runInSession).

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

var (
	pGetDisplayConfigBufferSizes = user32.NewProc("GetDisplayConfigBufferSizes")
	pQueryDisplayConfig          = user32.NewProc("QueryDisplayConfig")
	pDisplayConfigGetDeviceInfo  = user32.NewProc("DisplayConfigGetDeviceInfo")
	pDisplayConfigSetDeviceInfo  = user32.NewProc("DisplayConfigSetDeviceInfo")
)

const (
	qdcOnlyActivePaths   = 2
	infoGetTargetName    = 2
	infoGetDpiScale      = -3
	infoSetDpiScale      = -4
	pathInfoSize         = 72
	modeInfoSize         = 64
	targetNameStructSize = 420
)

type dcHeader struct {
	Type      int32
	Size      uint32
	AdapterLo uint32
	AdapterHi int32
	ID        uint32
}

type dpiGet struct {
	H             dcHeader
	Min, Cur, Max int32
}

type dpiSet struct {
	H     dcHeader
	Scale int32
}

// the virtual display's source on its adapter: (adapter LUID, source id, monitor name)
func vddSource() (lo uint32, hi int32, src uint32, name string, err error) {
	var np, nm uint32
	if r, _, _ := pGetDisplayConfigBufferSizes.Call(qdcOnlyActivePaths, uintptr(unsafe.Pointer(&np)), uintptr(unsafe.Pointer(&nm))); r != 0 {
		return 0, 0, 0, "", fmt.Errorf("GetDisplayConfigBufferSizes: %d", r)
	}
	if np == 0 {
		return 0, 0, 0, "", errors.New("no active display")
	}
	paths := make([]byte, int(np)*pathInfoSize)
	modes := make([]byte, int(nm)*modeInfoSize+1)
	if r, _, _ := pQueryDisplayConfig.Call(qdcOnlyActivePaths, uintptr(unsafe.Pointer(&np)), uintptr(unsafe.Pointer(&paths[0])),
		uintptr(unsafe.Pointer(&nm)), uintptr(unsafe.Pointer(&modes[0])), 0); r != 0 {
		return 0, 0, 0, "", fmt.Errorf("QueryDisplayConfig: %d", r)
	}
	var names []string
	for i := 0; i < int(np); i++ {
		p := paths[i*pathInfoSize:]
		srcLo := *(*uint32)(unsafe.Pointer(&p[0]))
		srcHi := *(*int32)(unsafe.Pointer(&p[4]))
		srcID := *(*uint32)(unsafe.Pointer(&p[8]))
		tgtLo := *(*uint32)(unsafe.Pointer(&p[20]))
		tgtHi := *(*int32)(unsafe.Pointer(&p[24]))
		tgtID := *(*uint32)(unsafe.Pointer(&p[28]))
		tn := make([]byte, targetNameStructSize)
		h := (*dcHeader)(unsafe.Pointer(&tn[0]))
		*h = dcHeader{Type: infoGetTargetName, Size: targetNameStructSize, AdapterLo: tgtLo, AdapterHi: tgtHi, ID: tgtID}
		if r, _, _ := pDisplayConfigGetDeviceInfo.Call(uintptr(unsafe.Pointer(&tn[0]))); r != 0 {
			continue
		}
		friendly := windows.UTF16ToString((*[64]uint16)(unsafe.Pointer(&tn[36]))[:])
		names = append(names, friendly)
		u := strings.ToUpper(friendly)
		if strings.Contains(u, "VDD") || strings.Contains(u, "MTT") || strings.Contains(u, "VIRTUAL DISPLAY") {
			return srcLo, srcHi, srcID, friendly, nil
		}
	}
	return 0, 0, 0, "", fmt.Errorf("the virtual display is not active (screens now: %s)", strings.Join(names, ", "))
}

func dpiNow(lo uint32, hi int32, src uint32) (cur, rec, max int, err error) {
	g := dpiGet{H: dcHeader{Type: infoGetDpiScale, Size: uint32(unsafe.Sizeof(dpiGet{})), AdapterLo: lo, AdapterHi: hi, ID: src}}
	if r, _, _ := pDisplayConfigGetDeviceInfo.Call(uintptr(unsafe.Pointer(&g))); r != 0 {
		return 0, 0, 0, fmt.Errorf("get DPI scale: %d", r)
	}
	recIdx := int(-g.Min)
	at := func(i int) int {
		if i < 0 {
			i = 0
		}
		if i >= len(dpiVals) {
			i = len(dpiVals) - 1
		}
		return dpiVals[i]
	}
	return at(recIdx + int(g.Cur)), at(recIdx), at(recIdx + int(g.Max)), nil
}

func dpiSetAbs(lo uint32, hi int32, src uint32, pct int) error {
	g := dpiGet{H: dcHeader{Type: infoGetDpiScale, Size: uint32(unsafe.Sizeof(dpiGet{})), AdapterLo: lo, AdapterHi: hi, ID: src}}
	if r, _, _ := pDisplayConfigGetDeviceInfo.Call(uintptr(unsafe.Pointer(&g))); r != 0 {
		return fmt.Errorf("get DPI scale: %d", r)
	}
	idx := -1
	for i, v := range dpiVals {
		if v == pct {
			idx = i
		}
	}
	if idx < 0 {
		return fmt.Errorf("%d%% is not a Windows scale", pct)
	}
	rel := int32(idx) + g.Min // relative to the recommended one (Min is minus its index)
	if rel < g.Min {
		rel = g.Min
	}
	if rel > g.Max {
		rel = g.Max
	}
	s := dpiSet{H: dcHeader{Type: infoSetDpiScale, Size: uint32(unsafe.Sizeof(dpiSet{})), AdapterLo: lo, AdapterHi: hi, ID: src}, Scale: rel}
	if r, _, _ := pDisplayConfigSetDeviceInfo.Call(uintptr(unsafe.Pointer(&s))); r != 0 {
		return fmt.Errorf("set DPI scale: %d", r)
	}
	return nil
}

// dpiChild: "-dpi get" or "-dpi set N", in the user's session; one JSON line on stdout
func dpiChild(args []string) {
	var res dpiResult
	defer func() {
		b, _ := json.Marshal(res)
		os.Stdout.Write(append(b, '\n'))
		os.Exit(0)
	}()
	lo, hi, src, name, err := vddSource()
	if err != nil {
		res.Err = err.Error()
		return
	}
	res.Found, res.Name = true, name
	if res.Cur, res.Rec, res.Max, err = dpiNow(lo, hi, src); err != nil {
		res.Err = err.Error()
		return
	}
	if len(args) >= 2 && args[0] == "set" {
		pct, _ := strconv.Atoi(args[1])
		if err := dpiSetAbs(lo, hi, src, pct); err != nil {
			res.Err = err.Error()
			return
		}
		res.Now, _, _, _ = dpiNow(lo, hi, src)
	}
}
