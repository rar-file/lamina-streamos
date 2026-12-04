//go:build windows

package main

// The Lamina Host window: a small card on this PC's own screen (never anywhere else), styled like
// the approved mock (design/pairing_mock.py, option A, changed to "copy the pattern"): "A Lamina
// wants to connect. Tap the squares you see on your Lamina.", an empty 3x3 grid to tap, Deny and
// Connect. Keys: 1-9 tap a square (1 = top left), Enter = Connect, Esc = Deny. Plain Win32.

import (
	"runtime"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	user32 = windows.NewLazySystemDLL("user32.dll")
	gdi32  = windows.NewLazySystemDLL("gdi32.dll")

	pRegisterClassExW             = user32.NewProc("RegisterClassExW")
	pCreateWindowExW              = user32.NewProc("CreateWindowExW")
	pDefWindowProcW               = user32.NewProc("DefWindowProcW")
	pGetMessageW                  = user32.NewProc("GetMessageW")
	pTranslateMessage             = user32.NewProc("TranslateMessage")
	pDispatchMessageW             = user32.NewProc("DispatchMessageW")
	pPostQuitMessage              = user32.NewProc("PostQuitMessage")
	pDestroyWindow                = user32.NewProc("DestroyWindow")
	pShowWindow                   = user32.NewProc("ShowWindow")
	pUpdateWindow                 = user32.NewProc("UpdateWindow")
	pBeginPaint                   = user32.NewProc("BeginPaint")
	pEndPaint                     = user32.NewProc("EndPaint")
	pInvalidateRect               = user32.NewProc("InvalidateRect")
	pFillRect                     = user32.NewProc("FillRect")
	pDrawTextW                    = user32.NewProc("DrawTextW")
	pLoadCursorW                  = user32.NewProc("LoadCursorW")
	pSetForegroundWindow          = user32.NewProc("SetForegroundWindow")
	pGetSystemMetrics             = user32.NewProc("GetSystemMetrics")
	pSetTimer                     = user32.NewProc("SetTimer")
	pGetDpiForSystem              = user32.NewProc("GetDpiForSystem")
	pSetThreadDpiAwarenessContext = user32.NewProc("SetThreadDpiAwarenessContext")
	pCreateSolidBrush             = gdi32.NewProc("CreateSolidBrush")
	pDeleteObject                 = gdi32.NewProc("DeleteObject")
	pSelectObject                 = gdi32.NewProc("SelectObject")
	pSetBkMode                    = gdi32.NewProc("SetBkMode")
	pSetTextColor                 = gdi32.NewProc("SetTextColor")
	pCreateFontW                  = gdi32.NewProc("CreateFontW")
	pRoundRect                    = gdi32.NewProc("RoundRect")
	pCreatePen                    = gdi32.NewProc("CreatePen")
)

const (
	wsPopup, wsExTopmost, wsExAppWindow = 0x80000000, 0x00000008, 0x00040000
	wmDestroy, wmPaint, wmClose         = 0x0002, 0x000F, 0x0010
	wmEraseBkgnd, wmKeyDown, wmTimer    = 0x0014, 0x0100, 0x0113
	wmLButtonDown                       = 0x0201
	dtLeft, dtCenter, dtVCenter         = 0x0, 0x1, 0x4
	dtSingleLine, dtNoPrefix            = 0x20, 0x800
)

type wndClassEx struct {
	Size, Style                        uint32
	WndProc                            uintptr
	ClsExtra, WndExtra                 int32
	Instance, Icon, Cursor, Background windows.Handle
	MenuName, ClassName                *uint16
	IconSm                             windows.Handle
}

type winMsg struct {
	Hwnd           windows.HWND
	Message        uint32
	WParam, LParam uintptr
	Time           uint32
	X, Y           int32
	Private        uint32
}

type winRect struct{ L, T, R, B int32 }

type paintStruct struct {
	Hdc                windows.Handle
	Erase              int32
	Paint              winRect
	Restore, IncUpdate int32
	Reserved           [32]byte
}

func rgb(r, g, b uint32) uintptr { return uintptr(r | g<<8 | b<<16) }

// the mock's colours
var (
	cBg     = rgb(250, 250, 248)
	cBorder = rgb(210, 210, 214)
	cInk    = rgb(44, 45, 48)
	cText   = rgb(80, 80, 86)
	cDim    = rgb(130, 130, 136)
	cOff    = rgb(222, 222, 226)
	cButton = rgb(236, 236, 238)
	cWarn   = rgb(160, 50, 40)
)

// logical layout (96 DPI), scaled by the system DPI
const popW, popH = 520, 260

type btn struct{ x, y, w, h int32 }

var (
	btnDeny    = btn{popW - 22 - 98 - 12 - 66, popH - 54, 66, 34}
	btnConnect = btn{popW - 22 - 98, popH - 54, 98, 34}
	gridX      = int32(popW - 22 - 3*40 - 2*8)
	gridY      = int32(58)
)

const gridS, gridGap = 40, 8

// one window at a time (the pairer allows one request at a time)
var pop struct {
	mu     sync.Mutex
	hwnd   windows.HWND
	scale  float64
	node   string
	cells  [9]bool
	status string
	warn   bool
	result string
	try    func(string) (bool, int)
}

var wndProcOnce sync.Once
var wndProcPtr uintptr

func sc(v int32) int32 { return int32(float64(v)*pop.scale + 0.5) }

func font(px int32, bold bool) uintptr {
	w := uintptr(400)
	if bold {
		w = 700
	}
	face, _ := windows.UTF16PtrFromString("Segoe UI")
	h, _, _ := pCreateFontW.Call(uintptr(-sc(px)), 0, 0, 0, w, 0, 0, 0, 1, 0, 0, 5, 0, uintptr(unsafe.Pointer(face)))
	return h
}

func fillRect(hdc uintptr, x, y, w, h int32, color uintptr) {
	br, _, _ := pCreateSolidBrush.Call(color)
	r := winRect{sc(x), sc(y), sc(x + w), sc(y + h)}
	pFillRect.Call(hdc, uintptr(unsafe.Pointer(&r)), br)
	pDeleteObject.Call(br)
}

func roundRect(hdc uintptr, b btn, fill uintptr) {
	br, _, _ := pCreateSolidBrush.Call(fill)
	pen, _, _ := pCreatePen.Call(0, 1, fill)
	ob, _, _ := pSelectObject.Call(hdc, br)
	op, _, _ := pSelectObject.Call(hdc, pen)
	pRoundRect.Call(hdc, uintptr(sc(b.x)), uintptr(sc(b.y)), uintptr(sc(b.x+b.w)), uintptr(sc(b.y+b.h)), uintptr(sc(16)), uintptr(sc(16)))
	pSelectObject.Call(hdc, ob)
	pSelectObject.Call(hdc, op)
	pDeleteObject.Call(br)
	pDeleteObject.Call(pen)
}

func text(hdc uintptr, s string, x, y, w, h int32, px int32, bold bool, color uintptr, flags uintptr) {
	f := font(px, bold)
	of, _, _ := pSelectObject.Call(hdc, f)
	pSetTextColor.Call(hdc, color)
	u, _ := windows.UTF16FromString(s)
	r := winRect{sc(x), sc(y), sc(x + w), sc(y + h)}
	pDrawTextW.Call(hdc, uintptr(unsafe.Pointer(&u[0])), uintptr(len(u)-1), uintptr(unsafe.Pointer(&r)), flags|dtSingleLine|dtNoPrefix|dtVCenter)
	pSelectObject.Call(hdc, of)
	pDeleteObject.Call(f)
}

func paint(hwnd windows.HWND) {
	var ps paintStruct
	hdc, _, _ := pBeginPaint.Call(uintptr(hwnd), uintptr(unsafe.Pointer(&ps)))
	pSetBkMode.Call(hdc, 1) // transparent
	fillRect(hdc, 0, 0, popW, popH, cBorder)
	fillRect(hdc, 2, 2, popW-4, popH-4, cBg)
	text(hdc, "Lamina Host", 22, 12, 300, 26, 18, true, cInk, dtLeft)
	text(hdc, "A Lamina wants to connect.", 22, 50, 330, 24, 17, false, cText, dtLeft)
	text(hdc, "Tap the squares you see", 22, 76, 330, 24, 17, false, cText, dtLeft)
	text(hdc, "on your Lamina, then Connect.", 22, 102, 330, 24, 17, false, cText, dtLeft)
	text(hdc, pop.node, 22, 136, 330, 20, 13, false, cDim, dtLeft)
	if pop.status != "" {
		col := cText
		if pop.warn {
			col = cWarn
		}
		text(hdc, pop.status, 22, 162, 330, 22, 15, pop.warn, col, dtLeft)
	}
	for i := int32(0); i < 9; i++ {
		x, y := gridX+(i%3)*(gridS+gridGap), gridY+(i/3)*(gridS+gridGap)
		c := cOff
		if pop.cells[i] {
			c = cInk
		}
		fillRect(hdc, x, y, gridS, gridS, c)
	}
	roundRect(hdc, btnDeny, cButton)
	text(hdc, "Deny", btnDeny.x, btnDeny.y, btnDeny.w, btnDeny.h, 15, true, cInk, dtCenter)
	roundRect(hdc, btnConnect, cInk)
	text(hdc, "Connect", btnConnect.x, btnConnect.y, btnConnect.w, btnConnect.h, 15, true, rgb(255, 255, 255), dtCenter)
	pEndPaint.Call(uintptr(hwnd), uintptr(unsafe.Pointer(&ps)))
}

func finish(hwnd windows.HWND, result string) {
	if pop.result == "" {
		pop.result = result
	}
	pDestroyWindow.Call(uintptr(hwnd))
}

func connect(hwnd windows.HWND) {
	p := make([]byte, 9)
	n := 0
	for i, on := range pop.cells {
		p[i] = '0'
		if on {
			p[i] = '1'
			n++
		}
	}
	if n == 0 {
		pop.status, pop.warn = "Tap the squares first.", false
		pInvalidateRect.Call(uintptr(hwnd), 0, 0)
		return
	}
	ok, left := pop.try(string(p))
	switch {
	case ok:
		finish(hwnd, "allowed")
		return
	case left == 0:
		finish(hwnd, "locked")
		return
	case left == 1:
		pop.status = "That's not the pattern. 1 try left."
	default:
		pop.status = "That's not the pattern. " + string(rune('0'+left)) + " tries left."
	}
	pop.warn = true
	pop.cells = [9]bool{}
	pInvalidateRect.Call(uintptr(hwnd), 0, 0)
}

func hit(b btn, x, y int32) bool { return x >= b.x && x < b.x+b.w && y >= b.y && y < b.y+b.h }

func wndProc(hwnd windows.HWND, msg uint32, wp, lp uintptr) uintptr {
	switch msg {
	case wmPaint:
		paint(hwnd)
		return 0
	case wmEraseBkgnd:
		return 1
	case wmLButtonDown:
		x := int32(float64(int16(lp&0xffff)) / pop.scale)
		y := int32(float64(int16((lp>>16)&0xffff)) / pop.scale)
		for i := int32(0); i < 9; i++ {
			cx, cy := gridX+(i%3)*(gridS+gridGap), gridY+(i/3)*(gridS+gridGap)
			if x >= cx && x < cx+gridS && y >= cy && y < cy+gridS {
				pop.cells[i] = !pop.cells[i]
				if pop.warn {
					pop.status, pop.warn = "", false
				}
				pInvalidateRect.Call(uintptr(hwnd), 0, 0)
				return 0
			}
		}
		if hit(btnConnect, x, y) {
			connect(hwnd)
		} else if hit(btnDeny, x, y) {
			finish(hwnd, "denied")
		}
		return 0
	case wmKeyDown:
		switch {
		case wp == 0x1B: // Esc
			finish(hwnd, "denied")
		case wp == 0x0D: // Enter
			connect(hwnd)
		case wp >= '1' && wp <= '9', wp >= 0x61 && wp <= 0x69: // 1-9, numpad 1-9
			i := int(wp - '1')
			if wp >= 0x61 {
				i = int(wp - 0x61)
			}
			pop.cells[i] = !pop.cells[i]
			if pop.warn {
				pop.status, pop.warn = "", false
			}
			pInvalidateRect.Call(uintptr(hwnd), 0, 0)
		}
		return 0
	case wmTimer:
		finish(hwnd, "timeout")
		return 0
	case wmClose:
		finish(hwnd, "denied")
		return 0
	case wmDestroy:
		pPostQuitMessage.Call(0)
		return 0
	}
	r, _, _ := pDefWindowProcW.Call(uintptr(hwnd), uintptr(msg), wp, lp)
	return r
}

// askPatternHere shows the window in this process (this must be the user's own session) and
// returns "allowed", "denied", "locked" or "timeout". See askPattern (service_windows.go).
func askPatternHere(node string, try func(string) (bool, int), timeout time.Duration) string {
	done := make(chan string, 1)
	go func() {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		pSetThreadDpiAwarenessContext.Call(^uintptr(3)) // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 (-4)
		dpi, _, _ := pGetDpiForSystem.Call()
		if dpi == 0 {
			dpi = 96
		}
		pop.mu.Lock()
		pop.scale = float64(dpi) / 96
		pop.node, pop.cells, pop.status, pop.warn, pop.result, pop.try = "from "+node, [9]bool{}, "", false, "", try
		pop.mu.Unlock()

		cls, _ := windows.UTF16PtrFromString("LaminaHostPair")
		wndProcOnce.Do(func() {
			wndProcPtr = windows.NewCallback(wndProc)
			cur, _, _ := pLoadCursorW.Call(0, 32512) // arrow
			wc := wndClassEx{WndProc: wndProcPtr, Cursor: windows.Handle(cur), ClassName: cls}
			wc.Size = uint32(unsafe.Sizeof(wc))
			pRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))
		})
		w, h := sc(popW), sc(popH)
		sw, _, _ := pGetSystemMetrics.Call(0)
		sh, _, _ := pGetSystemMetrics.Call(1)
		title, _ := windows.UTF16PtrFromString("Lamina Host")
		hwnd, _, _ := pCreateWindowExW.Call(wsExTopmost|wsExAppWindow, uintptr(unsafe.Pointer(cls)), uintptr(unsafe.Pointer(title)),
			wsPopup, uintptr((int32(sw)-w)/2), uintptr((int32(sh)-h)/2), uintptr(w), uintptr(h), 0, 0, 0, 0)
		if hwnd == 0 {
			done <- "denied"
			return
		}
		pop.hwnd = windows.HWND(hwnd)
		pShowWindow.Call(hwnd, 5)
		pUpdateWindow.Call(hwnd)
		pSetForegroundWindow.Call(hwnd)
		pSetTimer.Call(hwnd, 1, uintptr(timeout.Milliseconds()), 0)
		var m winMsg
		for {
			r, _, _ := pGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
			if int32(r) <= 0 {
				break
			}
			pTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
			pDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
		}
		res := pop.result
		if res == "" {
			res = "denied"
		}
		done <- res
	}()
	return <-done
}
