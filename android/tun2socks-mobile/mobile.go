package etuzatun

import (
	"errors"
	"fmt"
	"sync"

	"github.com/xjasonlyu/tun2socks/v2/engine"
)

// Tun2SocksEngine owns one gVisor-backed TUN-to-SOCKS5 data plane.
// The Android TUN descriptor passed to Start must be a duplicated FD;
// engine.Stop closes that duplicated descriptor.
type Tun2SocksEngine struct {
	mu      sync.Mutex
	running bool
}

func (e *Tun2SocksEngine) Start(tunFD int, proxyAddress string, mtu int) error {
	e.mu.Lock()
	defer e.mu.Unlock()

	if e.running {
		return errors.New("tun2socks engine is already running")
	}
	if tunFD < 0 {
		return errors.New("invalid TUN file descriptor")
	}
	if proxyAddress == "" {
		return errors.New("SOCKS5 proxy address is required")
	}
	if mtu < 576 || mtu > 9000 {
		return errors.New("invalid TUN MTU")
	}

	key := &engine.Key{
		Device:                   fmt.Sprintf("fd://%d", tunFD),
		Proxy:                    proxyAddress,
		MTU:                      mtu,
		LogLevel:                 "info",
		TCPModerateReceiveBuffer: true,
		TCPSendBufferSize:        "4MB",
		TCPReceiveBufferSize:     "4MB",
	}
	engine.Insert(key)
	// upstream engine.Start() has no error return; startup failures are logged
	// by the engine itself. Validate all caller-controlled inputs above.
	engine.Start()
	e.running = true
	return nil
}

func (e *Tun2SocksEngine) Stop() error {
	e.mu.Lock()
	defer e.mu.Unlock()

	if !e.running {
		return nil
	}
	engine.Stop()
	e.running = false
	return nil
}
