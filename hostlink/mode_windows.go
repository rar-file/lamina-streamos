//go:build windows

package main

import (
	"fmt"
	"log"
	"os/exec"
	"strings"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// vddConfig: Lamina Host's virtual display (VDD, MIT): where its settings are and which device it is
type vddConfig struct {
	settings string // C:\VirtualDisplayDriver\vdd_settings.xml
	instance string // its PnP instance id (ROOT\DISPLAY\0000), to restart it after a new mode
}

var (
	procEnumDisplayDevice = user32.NewProc("EnumDisplayDevicesW")
	procEnumDisplaySet    = user32.NewProc("EnumDisplaySettingsW")
)

type displayDevice struct {
	Cb           uint32
	DeviceName   [32]uint16
	DeviceString [128]uint16
	StateFlags   uint32
	DeviceID     [128]uint16
	DeviceKey    [128]uint16
}

type devMode struct {
	DeviceName         [32]uint16
	SpecVersion        uint16
	DriverVersion      uint16
	Size               uint16
	DriverExtra        uint16
	Fields             uint32
	PositionX          int32
	PositionY          int32
	DisplayOrientation uint32
	DisplayFixedOutput uint32
	Color              int16
	Duplex             int16
	YResolution        int16
	TTOption           int16
	Collate            int16
	FormName           [32]uint16
	LogPixels          uint16
	BitsPerPel         uint32
	PelsWidth          uint32
	PelsHeight         uint32
	DisplayFlags       uint32
	DisplayFrequency   uint32
	ICMMethod          uint32
	ICMIntent          uint32
	MediaType          uint32
	DitherType         uint32
	Reserved1          uint32
	Reserved2          uint32
	PanningWidth       uint32
	PanningHeight      uint32
}

// the virtual display's adapter name (\\.\DISPLAYn), or "" if Windows does not list it now
func vddDisplayName() string {
	var found string
	for i := uint32(0); i < 32; i++ {
		var dd displayDevice
		dd.Cb = uint32(unsafe.Sizeof(dd))
		if r, _, _ := procEnumDisplayDevice.Call(0, uintptr(i), uintptr(unsafe.Pointer(&dd)), 0); r == 0 {
			break
		}
		name := windows.UTF16ToString(dd.DeviceName[:])
		str := windows.UTF16ToString(dd.DeviceString[:])
		id := windows.UTF16ToString(dd.DeviceID[:])
		if found == "" && (strings.Contains(strings.ToLower(id), "mttvdd") || strings.Contains(str, "Virtual Display")) {
			found = name
		}
	}
	return found
}

func listDisplays() string {
	var out []string
	for i := uint32(0); i < 32; i++ {
		var dd displayDevice
		dd.Cb = uint32(unsafe.Sizeof(dd))
		if r, _, _ := procEnumDisplayDevice.Call(0, uintptr(i), uintptr(unsafe.Pointer(&dd)), 0); r == 0 {
			break
		}
		out = append(out, fmt.Sprintf("%s %q %s flags 0x%x", windows.UTF16ToString(dd.DeviceName[:]),
			windows.UTF16ToString(dd.DeviceString[:]), windows.UTF16ToString(dd.DeviceID[:]), dd.StateFlags))
	}
	return strings.Join(out, "; ")
}

// does this display offer exactly W x H at FPS?
func displayHasMode(display string, m modeRequest) bool {
	name, err := windows.UTF16PtrFromString(display)
	if err != nil {
		return false
	}
	for i := uint32(0); i < 4096; i++ {
		var dm devMode
		dm.Size = uint16(unsafe.Sizeof(dm))
		if r, _, _ := procEnumDisplaySet.Call(uintptr(unsafe.Pointer(name)), uintptr(i), uintptr(unsafe.Pointer(&dm))); r == 0 {
			return false
		}
		if int(dm.PelsWidth) == m.W && int(dm.PelsHeight) == m.H && int(dm.DisplayFrequency) == m.FPS {
			return true
		}
	}
	return false
}

func setScreenMode(m modeRequest, h *modeHandler) (string, string) {
	disp := vddDisplayName()
	if disp != "" && displayHasMode(disp, m) {
		return "ok", "the virtual display has it"
	}
	if h.vdd.settings == "" || h.vdd.instance == "" {
		return "unsupported", "no virtual display configured (-vdd-settings / -vdd-instance)"
	}
	if err := addVddMode(h.vdd.settings, m); err != nil {
		return "unsupported", "settings: " + err.Error()
	}
	// the driver reads its settings when its device starts: restart it (a second or two; the
	// virtual display keeps its identity, so Sunshine's output_name still finds it)
	out, err := exec.Command("pnputil.exe", "/restart-device", h.vdd.instance).CombinedOutput()
	if err != nil {
		return "unsupported", fmt.Sprintf("pnputil /restart-device: %v: %s", err, strings.TrimSpace(string(out)))
	}
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if d := vddDisplayName(); d != "" && displayHasMode(d, m) {
			return "ok", "added to the virtual display"
		}
		time.Sleep(250 * time.Millisecond)
	}
	log.Printf("mode: the virtual display does not offer %dx%d@%d after its restart; displays: %s", m.W, m.H, m.FPS, listDisplays())
	return "unsupported", "not offered after the restart"
}

func newVddConfig(settings, instance string) vddConfig {
	return vddConfig{settings: settings, instance: instance}
}
