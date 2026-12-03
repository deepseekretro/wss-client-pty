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
	Env         string  `json:"env,omitempty"` // vps | docker | lxc | container
	CPUCount    float64 `json:"cpuCount,omitempty"`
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

func detectEnv() string {
	if _, err := os.Stat("/.dockerenv"); err == nil {
		return "docker"
	}
	if _, err := os.Stat("/run/.containerenv"); err == nil {
		return "container"
	}
	if raw, err := os.ReadFile("/proc/1/cgroup"); err == nil {
		s := strings.ToLower(string(raw))
		switch {
		case strings.Contains(s, "docker"), strings.Contains(s, "containerd"), strings.Contains(s, "kubepods"):
			return "docker"
		case strings.Contains(s, "lxc"):
			return "lxc"
		}
	}
	if raw, err := os.ReadFile("/proc/1/environ"); err == nil {
		s := strings.ToLower(string(raw))
		if strings.Contains(s, "container=lxc") {
			return "lxc"
		}
		if strings.Contains(s, "container=") {
			return "container"
		}
	}
	return "vps"
}

func readUintFile(path string) (uint64, bool) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return 0, false
	}
	s := strings.TrimSpace(string(raw))
	if s == "" || s == "max" {
		return 0, false
	}
	v, err := strconv.ParseUint(s, 10, 64)
	if err != nil {
		return 0, false
	}
	return v, true
}

func detectCgroupCPU(hostCPUs float64) float64 {
	// cgroup v2: /sys/fs/cgroup/cpu.max -> "<quota> <period>"
	if raw, err := os.ReadFile("/sys/fs/cgroup/cpu.max"); err == nil {
		fields := strings.Fields(string(raw))
		if len(fields) == 2 && fields[0] != "max" {
			q, err1 := strconv.ParseFloat(fields[0], 64)
			p, err2 := strconv.ParseFloat(fields[1], 64)
			if err1 == nil && err2 == nil && q > 0 && p > 0 {
				v := round1(q / p)
				if v > 0 && v < hostCPUs {
					return v
				}
			}
		}
	}
	// cgroup v1: cpu.cfs_quota_us / cpu.cfs_period_us
	if qRaw, err1 := os.ReadFile("/sys/fs/cgroup/cpu/cpu.cfs_quota_us"); err1 == nil {
		if pRaw, err2 := os.ReadFile("/sys/fs/cgroup/cpu/cpu.cfs_period_us"); err2 == nil {
			q, e1 := strconv.ParseFloat(strings.TrimSpace(string(qRaw)), 64)
			p, e2 := strconv.ParseFloat(strings.TrimSpace(string(pRaw)), 64)
			if e1 == nil && e2 == nil && q > 0 && p > 0 {
				v := round1(q / p)
				if v > 0 && v < hostCPUs {
					return v
				}
			}
		}
	}
	return hostCPUs
}

func detectCgroupMem(hostTotalBytes uint64) (totalBytes, usedBytes uint64, ok bool) {
	// cgroup v2
	if limit, lok := readUintFile("/sys/fs/cgroup/memory.max"); lok && limit > 0 && (hostTotalBytes == 0 || limit < hostTotalBytes) {
		if cur, cok := readUintFile("/sys/fs/cgroup/memory.current"); cok {
			// Subtract inactive_file if available (matches docker stats)
			if statRaw, err := os.ReadFile("/sys/fs/cgroup/memory.stat"); err == nil {
				for _, line := range strings.Split(string(statRaw), "\n") {
					if strings.HasPrefix(line, "inactive_file ") {
						if fields := strings.Fields(line); len(fields) >= 2 {
							if inact, err := strconv.ParseUint(fields[1], 10, 64); err == nil && cur > inact {
								cur -= inact
							}
						}
						break
					}
				}
			}
			return limit, cur, true
		}
	}
	// cgroup v1
	if limit, lok := readUintFile("/sys/fs/cgroup/memory/memory.limit_in_bytes"); lok && limit > 0 && (hostTotalBytes == 0 || limit < hostTotalBytes) {
		if cur, cok := readUintFile("/sys/fs/cgroup/memory/memory.usage_in_bytes"); cok {
			return limit, cur, true
		}
	}
	return 0, 0, false
}

func collectMetrics() *SysMetrics {
	hostCPUs := float64(runtime.NumCPU())
	m := &SysMetrics{
		Env:      detectEnv(),
		CPUCount: detectCgroupCPU(hostCPUs),
	}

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

	var hostTotalKB, hostAvailKB uint64
	if raw, err := os.ReadFile("/proc/meminfo"); err == nil {
		for _, line := range strings.Split(string(raw), "\n") {
			if strings.HasPrefix(line, "MemTotal:") {
				if fields := strings.Fields(line); len(fields) >= 2 {
					hostTotalKB, _ = strconv.ParseUint(fields[1], 10, 64)
				}
			} else if strings.HasPrefix(line, "MemAvailable:") {
				if fields := strings.Fields(line); len(fields) >= 2 {
					hostAvailKB, _ = strconv.ParseUint(fields[1], 10, 64)
				}
			}
		}
	}

	if cgTotal, cgUsed, ok := detectCgroupMem(hostTotalKB * 1024); ok {
		m.MemTotalMB = cgTotal / (1024 * 1024)
		m.MemUsedMB = cgUsed / (1024 * 1024)
		if cgTotal > 0 {
			m.MemPct = round1(float64(cgUsed) * 100.0 / float64(cgTotal))
		}
	} else if hostTotalKB > 0 {
		usedKB := uint64(0)
		if hostTotalKB > hostAvailKB {
			usedKB = hostTotalKB - hostAvailKB
		}
		m.MemTotalMB = hostTotalKB / 1024
		m.MemUsedMB = usedKB / 1024
		m.MemPct = round1(float64(usedKB) * 100.0 / float64(hostTotalKB))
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
