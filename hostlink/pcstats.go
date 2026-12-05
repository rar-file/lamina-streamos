package main

// pcstats.go: GET /v1/stats (v0.7.8), this PC's numbers for the Lamina's lag meter (its "system"
// page, once a second while it is shown): CPU and memory, and the GPU, its video encoder and its
// temperature where the GPU says (nvidia-smi). Laminas only, numbers only. Measured only while a
// Lamina asks: the CPU share is over the time since the last ask; the GPU numbers are kept 2 s.

import (
	"context"
	"encoding/json"
	"net/http"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"
)

type pcStats struct {
	Kind     string  `json:"kind"`
	CPU      float64 `json:"cpu_pct"`
	RAMUsed  int     `json:"ram_used_mb"`
	RAMTotal int     `json:"ram_total_mb"`
	GPU      int     `json:"gpu_pct"`
	Encoder  int     `json:"encoder_pct"`
	GPUTemp  int     `json:"gpu_temp_c"`
}

type statsHandler struct {
	caller func(ctx context.Context, remote string) (string, bool)
	mu     sync.Mutex
	cpu    cpuSampler
	gpuAt  time.Time
	gpu    [3]int
}

func (h *statsHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if _, ok := h.caller(r.Context(), r.RemoteAddr); !ok {
		http.Error(w, "Laminas only", http.StatusForbidden)
		return
	}
	h.mu.Lock()
	s := pcStats{Kind: statsKind(), GPU: -1, Encoder: -1, GPUTemp: -1}
	s.CPU = h.cpu.percent()
	s.RAMUsed, s.RAMTotal = memoryMB()
	if time.Since(h.gpuAt) > 2*time.Second {
		h.gpu = nvidiaSmi()
		h.gpuAt = time.Now()
	}
	s.GPU, s.Encoder, s.GPUTemp = h.gpu[0], h.gpu[1], h.gpu[2]
	h.mu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(s)
}

// nvidiaSmi: GPU %, encoder %, GPU temperature (C) from nvidia-smi, or -1 each (no NVIDIA GPU)
func nvidiaSmi() [3]int {
	out := [3]int{-1, -1, -1}
	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	b, err := exec.CommandContext(ctx, "nvidia-smi", "--query-gpu=utilization.gpu,utilization.encoder,temperature.gpu",
		"--format=csv,noheader,nounits").Output()
	if err != nil {
		return out
	}
	f := strings.Split(strings.SplitN(strings.TrimSpace(string(b)), "\n", 2)[0], ",")
	for i := 0; i < 3 && i < len(f); i++ {
		if v, err := strconv.Atoi(strings.TrimSpace(f[i])); err == nil {
			out[i] = v
		}
	}
	return out
}
