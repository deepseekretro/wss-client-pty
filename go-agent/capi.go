//go:build cgo

package main

import "C"
import (
	"encoding/json"
	"io"
	"log"
	"sync"
)

var (
	capiMu     sync.Mutex
	capiStopCh chan struct{}
)

func parseCOpts(cfgJSON *C.char) AgentOptions {
	// Embedded .so/.node mode stays silent by default so host stdout/stderr stays clean.
	log.SetOutput(io.Discard)
	opts := AgentOptions{NoDaemon: true, StateDir: "memory"}
	if cfgJSON != nil {
		raw := C.GoString(cfgJSON)
		if raw != "" {
			_ = json.Unmarshal([]byte(raw), &opts)
		}
	}
	return opts
}

//export RBStart
func RBStart(cfgJSON *C.char) C.int {
	opts := parseCOpts(cfgJSON)
	capiMu.Lock()
	if capiStopCh != nil {
		capiMu.Unlock()
		return 0
	}
	stopCh := make(chan struct{})
	capiStopCh = stopCh
	capiMu.Unlock()

	go func() {
		if err := StartAgent(opts, stopCh); err != nil {
			log.Printf("[capi] agent stopped with error: %v", err)
		}
		capiMu.Lock()
		if capiStopCh == stopCh {
			capiStopCh = nil
		}
		capiMu.Unlock()
	}()
	return 0
}

//export RBRunBlocking
func RBRunBlocking(cfgJSON *C.char) C.int {
	opts := parseCOpts(cfgJSON)
	capiMu.Lock()
	if capiStopCh != nil {
		capiMu.Unlock()
		return -1
	}
	stopCh := make(chan struct{})
	capiStopCh = stopCh
	capiMu.Unlock()

	err := StartAgent(opts, stopCh)
	capiMu.Lock()
	if capiStopCh == stopCh {
		capiStopCh = nil
	}
	capiMu.Unlock()
	if err != nil {
		log.Printf("[capi] agent error: %v", err)
		return -1
	}
	return 0
}

//export RBStop
func RBStop() {
	capiMu.Lock()
	if capiStopCh != nil {
		close(capiStopCh)
		capiStopCh = nil
	}
	capiMu.Unlock()
}
