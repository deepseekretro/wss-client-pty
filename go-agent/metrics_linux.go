//go:build linux

package main

import (
	"math"
	"os"
	"runtime"
	"strconv"
	"strings"
	"syscall"
)

type SysMetrics struct {
	CPUCount    int     `json:"cpuCount,omitempty"`
	Load1       float64 `json:"load1,omitempty"`
	MemTotalMB  uint64  `json:"memTotalMB,omitempty"`
	MemUsedMB   uint64  `json:"memUsedMB,omitempty"`
	MemPct      float64 `json:"memPct,omitempty"`
	DiskTotalGB float64 `json:"diskTotalGB,omitempty"`
	DiskUsedGB  float64 `json:"diskUsedGB,omitempty"`
	DiskPct     float64 `json:"diskPct,omitempty"`
	UptimeSec   uint64  `json:"uptimeSec,omitempty"`
}

func round1(v float64) float64 {
	return math.Round(v*10) / 10
}

func collectMetrics() *SysMetrics {
	m := &SysMetrics{CPUCount: runtime.NumCPU()}

	if raw, err := os.ReadFile("/proc/loadavg"); err == nil {
		fields := strings.Fields(string(raw))
		if len(fields) >= 1 {
			if v, err := strconv.ParseFloat(fields[0], 64); err == nil {
				m.Load1 = math.Round(v*100) / 100
			}
		}
	}

	if raw, err := os.ReadFile("/proc/uptime"); err == nil {
		fields := strings.Fields(string(raw))
		if len(fields) >= 1 {
			if v, err := strconv.ParseFloat(fields[0], 64); err == nil {
				m.UptimeSec = uint64(v)
			}
		}
	}

	if raw, err := os.ReadFile("/proc/meminfo"); err == nil {
		var totalKB, availKB uint64
		for _, line := range strings.Split(string(raw), "\n") {
			if strings.HasPrefix(line, "MemTotal:") {
				fields := strings.Fields(line)
				if len(fields) >= 2 {
					totalKB, _ = strconv.ParseUint(fields[1], 10, 64)
				}
			} else if strings.HasPrefix(line, "MemAvailable:") {
				fields := strings.Fields(line)
				if len(fields) >= 2 {
					availKB, _ = strconv.ParseUint(fields[1], 10, 64)
				}
			}
		}
		if totalKB > 0 {
			usedKB := uint64(0)
			if totalKB > availKB {
				usedKB = totalKB - availKB
			}
			m.MemTotalMB = totalKB / 1024
			m.MemUsedMB = usedKB / 1024
			m.MemPct = round1(float64(usedKB) * 100.0 / float64(totalKB))
		}
	}

	var st syscall.Statfs_t
	if err := syscall.Statfs("/", &st); err == nil && st.Blocks > 0 {
		total := uint64(st.Blocks) * uint64(st.Bsize)
		avail := uint64(st.Bavail) * uint64(st.Bsize)
		used := uint64(0)
		if total > avail {
			used = total - avail
		}
		const gb = 1024.0 * 1024.0 * 1024.0
		m.DiskTotalGB = round1(float64(total) / gb)
		m.DiskUsedGB = round1(float64(used) / gb)
		m.DiskPct = round1(float64(used) * 100.0 / float64(total))
	}

	return m
}
