package main

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
	"time"
)

func performSelfUpgrade(downloadURL, expectedSHA256 string, restart bool) {
	log.Printf("[upgrade] starting download from %s", downloadURL)
	exePath, err := os.Executable()
	if err != nil {
		log.Printf("[upgrade] locate executable failed: %v", err)
		return
	}
	exePath, _ = filepath.EvalSymlinks(exePath)

	client := &http.Client{Timeout: 120 * time.Second}
	resp, err := client.Get(downloadURL)
	if err != nil {
		log.Printf("[upgrade] download failed: %v", err)
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		log.Printf("[upgrade] bad status: %s", resp.Status)
		return
	}

	tmpPath := exePath + ".upgrade.tmp"
	f, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o755)
	if err != nil {
		log.Printf("[upgrade] create tmp failed: %v", err)
		return
	}
	h := sha256.New()
	if _, err := io.Copy(io.MultiWriter(f, h), resp.Body); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		log.Printf("[upgrade] write tmp failed: %v", err)
		return
	}
	_ = f.Close()

	gotSum := hex.EncodeToString(h.Sum(nil))
	if expectedSHA256 != "" && gotSum != expectedSHA256 {
		_ = os.Remove(tmpPath)
		log.Printf("[upgrade] sha256 mismatch: expected=%s got=%s", expectedSHA256, gotSum)
		return
	}

	if err := os.Rename(tmpPath, exePath); err != nil {
		_ = os.Remove(tmpPath)
		log.Printf("[upgrade] replace binary failed: %v", err)
		return
	}
	log.Printf("[upgrade] binary updated successfully (sha256=%s)", gotSum[:12])

	if restart && runtime.GOOS != "windows" {
		log.Printf("[upgrade] restarting via syscall.Exec...")
		_ = syscall.Exec(exePath, os.Args, os.Environ())
		fmt.Fprintf(os.Stderr, "[upgrade] exec failed, exiting for supervisor restart\n")
		os.Exit(0)
	}
}
