//go:build !linux

package main

import "runtime"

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

func collectMetrics() *SysMetrics {
	return &SysMetrics{CPUCount: runtime.NumCPU()}
}
