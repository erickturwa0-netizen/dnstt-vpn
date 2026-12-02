package mobile

import (
	"fmt"
	"net"
	"os"
	"strings"
	"sync"
	"sync/atomic"

	"golang.org/x/sys/unix"
	"gvisor.dev/gvisor/pkg/tcpip/stack"

	"github.com/xjasonlyu/tun2socks/v2/core"
	"github.com/xjasonlyu/tun2socks/v2/core/device/iobased"
	"github.com/xjasonlyu/tun2socks/v2/core/option"
	tunproxy "github.com/xjasonlyu/tun2socks/v2/proxy"
	"github.com/xjasonlyu/tun2socks/v2/tunnel"
	"github.com/xjasonlyu/tun2socks/v2/tunnel/statistic"
)

// countedTunFile wraps Android's duplicated VPN descriptor. Read is device ->
// proxy (upload); Write is proxy -> device (download).
type countedTunFile struct {
	file     *os.File
	txBytes  atomic.Int64
	rxBytes  atomic.Int64
	closeOnce sync.Once
}

func (d *countedTunFile) Read(p []byte) (int, error) {
	n, err := d.file.Read(p)
	if n > 0 {
		d.txBytes.Add(int64(n))
	}
	return n, err
}

func (d *countedTunFile) Write(p []byte) (int, error) {
	n, err := d.file.Write(p)
	if n > 0 {
		d.rxBytes.Add(int64(n))
	}
	return n, err
}

func (d *countedTunFile) Close() error {
	var closeErr error
	d.closeOnce.Do(func() { closeErr = d.file.Close() })
	return closeErr
}

type tun2SocksRuntime struct {
	device   *countedTunFile
	endpoint *iobased.Endpoint
	stack    *stack.Stack
	router   *tunnel.Tunnel
	stopOnce sync.Once
}

func (r *tun2SocksRuntime) stop() {
	if r == nil {
		return
	}
	r.stopOnce.Do(func() {
		// Stop accepting new TCP/UDP flows, then close the duplicated FD so
		// gVisor's packet reader can exit before the stack is joined.
		r.router.Close()
		_ = r.device.Close()
		r.stack.Close()
		r.stack.Wait()
		r.endpoint.Wait()
	})
}

var (
	tun2SocksMu      sync.Mutex
	activeTun2Socks  *tun2SocksRuntime
	tun2SocksLastErr string
)

// StartTun2Socks attaches a gVisor TCP/IP stack to Android VpnService's TUN
// descriptor and forwards its TCP/UDP flows through the app's local SOCKS5
// proxy. The descriptor is duplicated so Kotlin retains ownership of its PFD.
func StartTun2Socks(fd int, mtu int, socksAddress string, socksUsername string, socksPassword string) bool {
	tun2SocksMu.Lock()
	defer tun2SocksMu.Unlock()

	tun2SocksLastErr = ""
	if activeTun2Socks != nil {
		tun2SocksLastErr = "gVisor TUN engine is already running"
		return false
	}
	if fd < 0 {
		tun2SocksLastErr = "invalid Android TUN file descriptor"
		return false
	}
	if mtu < 576 || mtu > 1500 {
		tun2SocksLastErr = fmt.Sprintf("invalid TUN MTU: %d", mtu)
		return false
	}
	if strings.TrimSpace(socksAddress) == "" {
		tun2SocksLastErr = "local SOCKS5 address is empty"
		return false
	}
	if _, _, err := net.SplitHostPort(socksAddress); err != nil {
		tun2SocksLastErr = fmt.Sprintf("invalid local SOCKS5 address: %v", err)
		return false
	}

	dupFD, err := unix.Dup(fd)
	if err != nil {
		tun2SocksLastErr = fmt.Sprintf("duplicate Android TUN descriptor: %v", err)
		return false
	}
	file := os.NewFile(uintptr(dupFD), "etuza-vpn-tun")
	if file == nil {
		_ = unix.Close(dupFD)
		tun2SocksLastErr = "could not wrap duplicated Android TUN descriptor"
		return false
	}
	device := &countedTunFile{file: file}

	endpoint, err := iobased.New(device, uint32(mtu), 0)
	if err != nil {
		_ = device.Close()
		tun2SocksLastErr = fmt.Sprintf("create gVisor TUN endpoint: %v", err)
		return false
	}

	socks, err := tunproxy.NewSocks5(socksAddress, socksUsername, socksPassword)
	if err != nil {
		_ = device.Close()
		tun2SocksLastErr = fmt.Sprintf("create local SOCKS5 dialer: %v", err)
		return false
	}

	router := tunnel.New(socks, statistic.DefaultManager)
	router.ProcessAsync()

	netStack, err := core.CreateStack(&core.Config{
		LinkEndpoint:     endpoint,
		TransportHandler: router,
		Options: []option.Option{
			option.WithTCPCongestionControl("cubic"),
			option.WithTCPModerateReceiveBuffer(true),
		},
	})
	if err != nil {
		router.Close()
		_ = device.Close()
		tun2SocksLastErr = fmt.Sprintf("create gVisor TCP/IP stack: %v", err)
		return false
	}

	activeTun2Socks = &tun2SocksRuntime{
		device:   device,
		endpoint: endpoint,
		stack:    netStack,
		router:   router,
	}
	return true
}

// StopTun2Socks stops the gVisor forwarding stack without closing Kotlin's
// original ParcelFileDescriptor.
func StopTun2Socks() {
	tun2SocksMu.Lock()
	runtime := activeTun2Socks
	activeTun2Socks = nil
	tun2SocksMu.Unlock()
	if runtime != nil {
		runtime.stop()
	}
}

func IsTun2SocksRunning() bool {
	tun2SocksMu.Lock()
	defer tun2SocksMu.Unlock()
	return activeTun2Socks != nil
}

func LastTun2SocksError() string {
	tun2SocksMu.Lock()
	defer tun2SocksMu.Unlock()
	return tun2SocksLastErr
}

func Tun2SocksTxBytes() int64 {
	tun2SocksMu.Lock()
	runtime := activeTun2Socks
	tun2SocksMu.Unlock()
	if runtime == nil {
		return 0
	}
	return runtime.device.txBytes.Load()
}

func Tun2SocksRxBytes() int64 {
	tun2SocksMu.Lock()
	runtime := activeTun2Socks
	tun2SocksMu.Unlock()
	if runtime == nil {
		return 0
	}
	return runtime.device.rxBytes.Load()
}
