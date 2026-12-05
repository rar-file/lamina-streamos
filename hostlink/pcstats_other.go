//go:build !windows

package main

import (
	"bufio"
	"os"
	"runtime"
	"strconv"
	"strings"
	"time"
)

// a Linux PC; the cloud PC is a container: its own cgroup (CPU against its CPU limit, memory
// against its memory limit), else the machine's
func statsKind() string {
	if _, err := os.Stat("/sys/fs/cgroup/memory.max"); err == nil {
		return "cloud"
	}
	return "linux"
}

type cpuSampler struct {
	usage uint64 // cgroup usage_usec, or /proc/stat busy jiffies
	all   uint64
	at    time.Time
}

func readUint(path string) (uint64, bool) {
	b, err := os.ReadFile(path)
	if err != nil {
		return 0, false
	}
	v, err := strconv.ParseUint(strings.TrimSpace(string(b)), 10, 64)
	return v, err == nil
}

func (c *cpuSampler) percent() float64 {
	// the container: usage_usec over wall time and its CPU limit (cpu.max "quota period")
	if f, err := os.Open("/sys/fs/cgroup/cpu.stat"); err == nil {
		defer f.Close()
		var usage uint64
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			if v, ok := strings.CutPrefix(sc.Text(), "usage_usec "); ok {
				usage, _ = strconv.ParseUint(v, 10, 64)
			}
		}
		cpus := float64(runtime.NumCPU())
		if b, err := os.ReadFile("/sys/fs/cgroup/cpu.max"); err == nil {
			if f := strings.Fields(string(b)); len(f) == 2 && f[0] != "max" {
				q, _ := strconv.ParseFloat(f[0], 64)
				p, _ := strconv.ParseFloat(f[1], 64)
				if q > 0 && p > 0 {
					cpus = q / p
				}
			}
		}
		now := time.Now()
		pct := -1.0
		if !c.at.IsZero() && usage >= c.usage {
			pct = 100 * float64(usage-c.usage) / (float64(now.Sub(c.at).Microseconds()) * cpus)
		}
		c.usage, c.at = usage, now
		return pct
	}
	// the machine: /proc/stat
	b, err := os.ReadFile("/proc/stat")
	if err != nil {
		return -1
	}
	f := strings.Fields(strings.SplitN(string(b), "\n", 2)[0])
	var busy, all uint64
	for i, s := range f[1:] {
		v, _ := strconv.ParseUint(s, 10, 64)
		all += v
		if i != 3 && i != 4 { // idle, iowait
			busy += v
		}
	}
	pct := -1.0
	if c.all != 0 && all > c.all {
		pct = 100 * float64(busy-c.usage) / float64(all-c.all)
	}
	c.usage, c.all = busy, all
	return pct
}

func memoryMB() (used, total int) {
	if cur, ok := readUint("/sys/fs/cgroup/memory.current"); ok {
		max, ok2 := readUint("/sys/fs/cgroup/memory.max")
		if !ok2 { // "max": no limit, the machine's memory
			_, max0 := procMem()
			max = uint64(max0) << 20
		}
		return int(cur >> 20), int(max >> 20)
	}
	return procMem()
}

func procMem() (used, total int) {
	f, err := os.Open("/proc/meminfo")
	if err != nil {
		return -1, -1
	}
	defer f.Close()
	var t, a int
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		fs := strings.Fields(sc.Text())
		if len(fs) < 2 {
			continue
		}
		v, _ := strconv.Atoi(fs[1])
		switch fs[0] {
		case "MemTotal:":
			t = v
		case "MemAvailable:":
			a = v
		}
	}
	return (t - a) >> 10, t >> 10
}
