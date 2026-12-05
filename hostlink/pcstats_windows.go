//go:build windows

package main

import (
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	kernel32Stats         = windows.NewLazySystemDLL("kernel32.dll")
	pGetSystemTimes       = kernel32Stats.NewProc("GetSystemTimes")
	pGlobalMemoryStatusEx = kernel32Stats.NewProc("GlobalMemoryStatusEx")
)

func statsKind() string { return "windows" }

// cpuSampler: the whole PC's CPU share since the last call (GetSystemTimes)
type cpuSampler struct{ idle, total uint64 }

func (c *cpuSampler) percent() float64 {
	var idle, kern, user windows.Filetime
	if r, _, _ := pGetSystemTimes.Call(uintptr(unsafe.Pointer(&idle)), uintptr(unsafe.Pointer(&kern)), uintptr(unsafe.Pointer(&user))); r == 0 {
		return -1
	}
	ft := func(f windows.Filetime) uint64 { return uint64(f.HighDateTime)<<32 | uint64(f.LowDateTime) }
	i, t := ft(idle), ft(kern)+ft(user) // kernel time includes idle time
	pct := -1.0
	if c.total != 0 && t > c.total {
		pct = 100 * (1 - float64(i-c.idle)/float64(t-c.total))
	}
	c.idle, c.total = i, t
	return pct
}

type memoryStatusEx struct {
	Length               uint32
	MemoryLoad           uint32
	TotalPhys, AvailPhys uint64
	TotalPageFile        uint64
	AvailPageFile        uint64
	TotalVirtual         uint64
	AvailVirtual         uint64
	AvailExtendedVirtual uint64
}

func memoryMB() (used, total int) {
	m := memoryStatusEx{}
	m.Length = uint32(unsafe.Sizeof(m))
	if r, _, _ := pGlobalMemoryStatusEx.Call(uintptr(unsafe.Pointer(&m))); r == 0 {
		return -1, -1
	}
	return int((m.TotalPhys - m.AvailPhys) >> 20), int(m.TotalPhys >> 20)
}
