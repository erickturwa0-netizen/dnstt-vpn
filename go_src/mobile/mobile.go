// Package mobile provides a mobile-friendly interface to dnstt-client
package mobile

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base32"
	"encoding/binary"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/xtaci/kcp-go/v5"
	"github.com/xtaci/smux"
	"www.bamsoftware.com/git/dnstt.git/dns"
	"www.bamsoftware.com/git/dnstt.git/noise"
	"www.bamsoftware.com/git/dnstt.git/turbotunnel"
)

const (
	// smux streams will be closed after this much time without receiving data.
	idleTimeout = 2 * time.Minute

	// Connection timeout for handshake (10 seconds for faster feedback)
	handshakeTimeout = 10 * time.Second

	// Padding configuration
	numPadding        = 3
	numPaddingForPoll = 8

	// Poll timing
	initPollDelay       = 500 * time.Millisecond
	maxPollDelay        = 10 * time.Second
	pollDelayMultiplier = 2.0
	pollLimit           = 16
)

// base32Encoding is a base32 encoding without padding.
var base32Encoding = base32.StdEncoding.WithPadding(base32.NoPadding)

// ProtectSocketFunc is a callback to protect a socket from VPN routing
type ProtectSocketFunc func(fd int) bool

// DnsttClient wraps the dnstt tunnel client
type DnsttClient struct {
	mu            sync.Mutex
	running       bool
	listener      net.Listener
	conn          net.PacketConn
	ctx           context.Context
	cancel        context.CancelFunc
	pubKey        []byte
	domain        string
	dnsAddr       string
	dnsTransport  string
	listenAddr    string
	sess          *smux.Session
	tunFd         int
	protectSocket ProtectSocketFunc
	shareProxy    bool // If true, bind to 0.0.0.0 instead of 127.0.0.1
	authoritativeMode bool
	autoTune bool
	querySize int // 0 means Full; otherwise percentage of the calculated DNS capacity
}

// NewClient creates a new dnstt client
func NewClient(dnsServer, tunnelDomain, pubKeyHex, listenAddr string) (*DnsttClient, error) {
	return NewClientWithTransport(dnsServer, tunnelDomain, pubKeyHex, listenAddr, "udp")
}

// NewClientWithTransport creates a client using UDP, TCP, DNS-over-TLS, DNS-over-HTTPS or DNS-over-QUIC.
func NewClientWithTransport(dnsServer, tunnelDomain, pubKeyHex, listenAddr, transport string) (*DnsttClient, error) {
	pubKey, err := noise.DecodeKey(pubKeyHex)
	if err != nil { return nil, fmt.Errorf("invalid public key: %v", err) }
	transport = strings.ToLower(strings.TrimSpace(transport))
	if transport != "udp" && transport != "tcp" && transport != "tcp-fast-open" && transport != "dot" && transport != "doh" && transport != "doq" && transport != "doq-v2" && transport != "dtls" && transport != "doh3" {
		return nil, fmt.Errorf("unsupported DNS transport %q", transport)
	}
	return &DnsttClient{pubKey:pubKey, domain:tunnelDomain, dnsAddr:dnsServer, dnsTransport:transport, listenAddr:listenAddr, tunFd:-1}, nil
}

// SetAuthoritativeMode enables concurrent DNS tunnel queries.
func (c *DnsttClient) SetAuthoritativeMode(enabled bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.authoritativeMode = enabled
}

// SetAutoTune enables resolver query-size probing during Start.
func (c *DnsttClient) SetAutoTune(enabled bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.autoTune = enabled
}

// SetQuerySize sets a percentage cap (50, 60, 80, 100); zero means Full.
func (c *DnsttClient) SetQuerySize(percent int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if percent == 50 || percent == 60 || percent == 80 || percent == 100 {
		c.querySize = percent
	} else {
		c.querySize = 0
	}
}

// SetTunFd sets the TUN file descriptor for routing traffic
func (c *DnsttClient) SetTunFd(fd int) {
	c.tunFd = fd
}

// SetProtectSocket sets a callback to protect sockets from VPN routing
func (c *DnsttClient) SetProtectSocket(protectFunc ProtectSocketFunc) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.protectSocket = protectFunc
}

// SetShareProxy enables or disables proxy sharing (binding to 0.0.0.0)
func (c *DnsttClient) SetShareProxy(enabled bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.shareProxy = enabled
}

// IsShareProxyEnabled returns whether proxy sharing is enabled
func (c *DnsttClient) IsShareProxyEnabled() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.shareProxy
}

// Start starts the SOCKS5 proxy
func (c *DnsttClient) Start() error {
	c.mu.Lock()
	defer c.mu.Unlock()

	if c.running {
		return nil
	}

	// Parse domain
	domain, err := dns.ParseName(c.domain)
	if err != nil {
		return fmt.Errorf("invalid domain: %v", err)
	}

	// Use a stable UDP-shaped peer address for KCP's packet queue. Stream
	// transports exchange complete DNS messages through a PacketConn adapter.
	dnsHost, dnsPort := splitResolverEndpoint(c.dnsAddr, map[string]string{"udp":"53","tcp":"53","dot":"853","doh":"443","doq":"853","doh3":"443"}[c.dnsTransport])
	remoteAddr, err := net.ResolveUDPAddr("udp", net.JoinHostPort(dnsHost, dnsPort))
	if err != nil { return fmt.Errorf("failed to resolve DNS server: %v", err) }

	var pconn net.PacketConn
	if c.dnsTransport == "udp" {
		udp, e := net.ListenUDP("udp4", &net.UDPAddr{IP:net.IPv4zero, Port:0})
		if e != nil { return fmt.Errorf("failed to create UDP socket: %v", e) }
		if c.protectSocket != nil {
			rawConn, e := udp.SyscallConn()
			if e != nil { udp.Close(); return fmt.Errorf("failed to get socket control: %v", e) }
			var protectErr error
			e = rawConn.Control(func(fd uintptr) { if !c.protectSocket(int(fd)) { protectErr=fmt.Errorf("failed to protect socket") } })
			if e != nil { udp.Close(); return e }; if protectErr != nil { udp.Close(); return protectErr }
		}
		pconn = udp
	} else {
		streamConn, e := newDNSStreamPacketConn(c.dnsTransport, c.dnsAddr, c.protectSocket)
		if e != nil { return e }
		pconn = streamConn
	}
	c.conn = pconn

	// Create context
	c.ctx, c.cancel = context.WithCancel(context.Background())

	// Calculate MTU
	capacity := dnsNameCapacity(domain)
	if c.autoTune {
		probed := probeResolverQueryCapacity(pconn, remoteAddr, domain)
		if probed > 0 {
			// Keep 10% headroom below the largest accepted question size to
			// reduce fragmentation and resolver-edge timeouts on mobile links.
			safeCapacity := probed * 90 / 100
			if safeCapacity < capacity {
				capacity = safeCapacity
			}
			log.Printf("Adaptive MTU selected safe DNS capacity: %d bytes (probe=%d)", capacity, probed)
		} else {
			// If probing is blocked or inconclusive, prefer a conservative
			// starting size. The tunnel can still be started without guessing
			// that the resolver accepts the maximum DNS name.
			capacity = capacity * 50 / 100
			log.Printf("Adaptive MTU probe inconclusive; using conservative DNS capacity: %d bytes", capacity)
		}
	}
	if c.querySize > 0 {
		capacity = capacity * c.querySize / 100
	}
	mtu := capacity - 8 - 1 - numPadding - 1
	if mtu < 80 {
		pconn.Close()
		return fmt.Errorf("domain %s leaves only %d bytes for payload", domain, mtu)
	}
	log.Printf("Packet optimizer: transport=%s DNS capacity=%d bytes KCP MTU=%d", c.dnsTransport, capacity, mtu)

	// Wrap in DNSPacketConn
	dnsConn := newDNSPacketConn(pconn, remoteAddr, domain, c.authoritativeMode)

	// Open KCP connection
	kcpConn, err := kcp.NewConn2(remoteAddr, nil, 0, 0, dnsConn)
	if err != nil {
		pconn.Close()
		return fmt.Errorf("opening KCP conn: %v", err)
	}

	// Configure KCP for a responsive, congestion-aware DNS tunnel.
	// nodelay=1, interval=10ms, fastResend=2, nc=0 (enable KCP congestion control).
	// This is KCP's native congestion control; BBR/CUBIC are TCP algorithms
	// and cannot be selected for this KCP-over-DNS packet transport.
	kcpConn.SetStreamMode(true)
	kcpConn.SetNoDelay(1, 10, 2, 0)
	kcpConn.SetWindowSize(turbotunnel.QueueSize/2, turbotunnel.QueueSize/2)
	if !kcpConn.SetMtu(mtu) {
		kcpConn.Close()
		pconn.Close()
		return fmt.Errorf("failed to set MTU")
	}

	// Create Noise channel with timeout
	type noiseResult struct {
		conn io.ReadWriteCloser
		err  error
	}
	noiseResultChan := make(chan noiseResult, 1)
	go func() {
		conn, err := noise.NewClient(kcpConn, c.pubKey)
		noiseResultChan <- noiseResult{conn, err}
	}()

	var noiseConn io.ReadWriteCloser
	select {
	case result := <-noiseResultChan:
		if result.err != nil {
			kcpConn.Close()
			pconn.Close()
			return fmt.Errorf("failed to create noise session: %v", result.err)
		}
		noiseConn = result.conn
	case <-time.After(handshakeTimeout):
		kcpConn.Close()
		pconn.Close()
		return fmt.Errorf("connection timeout: DNS server not responding")
	}

	// Start smux session
	smuxConfig := smux.DefaultConfig()
	smuxConfig.Version = 2
	// Send periodic keepalives so mobile NATs do not silently expire an otherwise
	// healthy tunnel during idle periods. The timeout remains comfortably above
	// the interval to tolerate temporary mobile-network jitter.
	smuxConfig.KeepAliveInterval = 10 * time.Second
	smuxConfig.KeepAliveTimeout = 60 * time.Second
	smuxConfig.MaxStreamBuffer = 1 * 1024 * 1024
	sess, err := smux.Client(noiseConn, smuxConfig)
	if err != nil {
		noiseConn.Close()
		pconn.Close()
		return fmt.Errorf("opening smux session: %v", err)
	}
	c.sess = sess

	// ETUZA Smart Congestion Control: observe KCP's pending-send queue and
	// reduce burstiness when the DNS path is congested. This is queue-based
	// adaptation, not a claim of TCP BBR/CUBIC or packet-loss measurement.
	go monitorKCPCongestion(c.ctx, kcpConn)

	// Determine the listen address based on proxy sharing
	listenAddr := c.listenAddr
	if c.shareProxy {
		// Replace 127.0.0.1 with 0.0.0.0 to allow connections from other devices
		if strings.HasPrefix(listenAddr, "127.0.0.1:") {
			port := strings.TrimPrefix(listenAddr, "127.0.0.1:")
			listenAddr = "0.0.0.0:" + port
			log.Printf("Proxy sharing enabled, listening on %s", listenAddr)
		}
	}

	// Start TCP listener for SOCKS5
	listener, err := net.Listen("tcp", listenAddr)
	if err != nil {
		sess.Close()
		pconn.Close()
		return fmt.Errorf("failed to start listener: %v", err)
	}
	c.listener = listener

	// Accept connections
	go c.acceptLoop()

	c.running = true
	log.Printf("dnstt client started, listening on %s", c.listenAddr)
	return nil
}

// Stop stops the client
func (c *DnsttClient) Stop() {
	c.mu.Lock()
	defer c.mu.Unlock()

	if !c.running {
		return
	}

	if c.cancel != nil {
		c.cancel()
	}
	if c.sess != nil {
		c.sess.Close()
	}
	if c.listener != nil {
		c.listener.Close()
	}
	if c.conn != nil {
		c.conn.Close()
	}

	c.running = false
	log.Printf("dnstt client stopped")
}

// IsRunning returns whether the client is running
func (c *DnsttClient) IsRunning() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.running
}

// DialTunnel creates a connection through the tunnel to the specified address
func (c *DnsttClient) DialTunnel(address string) (net.Conn, error) {
	c.mu.Lock()
	sess := c.sess
	c.mu.Unlock()

	if sess == nil {
		return nil, fmt.Errorf("tunnel not connected")
	}

	stream, err := sess.OpenStream()
	if err != nil {
		return nil, err
	}

	return stream, nil
}

func (c *DnsttClient) acceptLoop() {
	for {
		select {
		case <-c.ctx.Done():
			return
		default:
		}

		conn, err := c.listener.Accept()
		if err != nil {
			if c.ctx.Err() != nil {
				return
			}
			continue
		}

		go c.handleConnection(conn.(*net.TCPConn))
	}
}

func (c *DnsttClient) handleConnection(local *net.TCPConn) {
	defer local.Close()

	stream, err := c.sess.OpenStream()
	if err != nil {
		log.Printf("failed to open stream: %v", err)
		return
	}
	defer stream.Close()

	log.Printf("new stream opened")

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		io.Copy(stream, local)
		local.CloseRead()
		stream.Close()
	}()
	go func() {
		defer wg.Done()
		io.Copy(local, stream)
		local.CloseWrite()
	}()
	wg.Wait()
}


// kcpTunable is the small portion of the KCP session used by the adaptive
// congestion controller.
type kcpTunable interface {
	GetSRTT() int32
	GetSRTTVar() int32
	SetNoDelay(nodelay, interval, resend, nc int)
}

// monitorKCPCongestion adapts KCP's flush cadence to its smoothed RTT and
// RTT variance. Rising latency/variance indicates a congested or unstable
// DNS path; this is a latency-based heuristic, not direct packet-loss sensing.
func monitorKCPCongestion(ctx context.Context, conn kcpTunable) {
	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()

	lastProfile := -1
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			srtt := conn.GetSRTT()
			rttVar := conn.GetSRTTVar()
			profile := 0
			nodelay, interval, fastResend := 1, 10, 2
			if srtt >= 350 || rttVar >= 180 {
				profile = 2
				nodelay, interval, fastResend = 0, 25, 0
			} else if srtt >= 180 || rttVar >= 90 {
				profile = 1
				nodelay, interval, fastResend = 1, 15, 1
			}
			if profile != lastProfile {
				conn.SetNoDelay(nodelay, interval, fastResend, 0)
				log.Printf("ETUZA Smart Congestion Control: srtt=%dms rttVar=%dms profile=%d interval=%dms fastResend=%d", srtt, rttVar, profile, interval, fastResend)
				lastProfile = profile
			}
		}
	}
}

// dnsNameCapacity returns the number of bytes remaining for encoded data
func dnsNameCapacity(domain dns.Name) int {
	capacity := 255
	capacity -= 1 // null terminator
	for _, label := range domain {
		capacity -= len(label) + 1
	}
	capacity = capacity * 63 / 64
	capacity = capacity * 5 / 8
	return capacity
}


var dnsQuerySlots = make(chan struct{}, 16)

// This caches Auto-Tune probe metadata only. DNSTT TXT responses contain
// changing encrypted tunnel data and must never be response-cached.
var resolverProbeCache = struct {
	sync.Mutex
	entries map[string]resolverProbeCacheEntry
}{entries: make(map[string]resolverProbeCacheEntry)}

type resolverProbeCacheEntry struct {
	capacity int
	expires time.Time
}

// probeResolverQueryCapacity tests progressively larger DNS questions against
// the selected resolver. A syntactically valid response indicates acceptance.
func probeResolverQueryCapacity(transport net.PacketConn, remote net.Addr, domain dns.Name) int {
	cacheKey := remote.String() + "|" + fmt.Sprint(domain)
	now := time.Now()
	resolverProbeCache.Lock()
	if cached, found := resolverProbeCache.entries[cacheKey]; found && now.Before(cached.expires) {
		resolverProbeCache.Unlock()
		log.Printf("Adaptive MTU cache hit: resolver capacity %d bytes", cached.capacity)
		return cached.capacity
	}
	resolverProbeCache.Unlock()

	maxName := dnsNameCapacity(domain)
	// Probe the real selected transport (UDP, TCP, DoT, DoH, DoQ or DoH3). This measures
	// accepted DNS question sizes without sending test traffic through KCP.
	best := 0
	for _, percent := range []int{100, 80, 60, 50} {
		target := maxName * percent / 100
		if target < 8 {
			continue
		}
		labels := append(chunks(bytes.Repeat([]byte("a"), target), 63), domain...)
		name, err := dns.NewName(labels)
		if err != nil {
			continue
		}
		var idBytes [2]byte
		if _, err := rand.Read(idBytes[:]); err != nil {
			continue
		}
		query := &dns.Message{
			ID: binary.BigEndian.Uint16(idBytes[:]),
			Flags: 0x0100,
			Question: []dns.Question{{Name: name, Type: dns.RRTypeTXT, Class: dns.ClassIN}},
		}
		wire, err := query.WireFormat()
		if err != nil {
			continue
		}
		_ = transport.SetDeadline(time.Now().Add(1200 * time.Millisecond))
		if _, err = transport.WriteTo(wire, remote); err != nil {
			log.Printf("Adaptive MTU probe %d%% write failed: %v", percent, err)
			continue
		}
		buf := make([]byte, 4096)
		n, _, readErr := transport.ReadFrom(buf)
		if readErr != nil || n < 12 {
			log.Printf("Adaptive MTU probe %d%% not accepted: %v", percent, readErr)
			continue
		}
		resp, parseErr := dns.MessageFromWireFormat(buf[:n])
		if parseErr == nil && resp.ID == query.ID && resp.Flags&0x8000 == 0x8000 {
			best = target
			log.Printf("Adaptive MTU probe accepted %d%% (%d bytes)", percent, target)
			break
		}
	}
	_ = transport.SetDeadline(time.Time{})

	resolverProbeCache.Lock()
	resolverProbeCache.entries[cacheKey] = resolverProbeCacheEntry{capacity: best, expires: time.Now().Add(10 * time.Minute)}
	if len(resolverProbeCache.entries) > 128 {
		for key, entry := range resolverProbeCache.entries {
			if time.Now().After(entry.expires) {
				delete(resolverProbeCache.entries, key)
			}
		}
	}
	resolverProbeCache.Unlock()
	log.Printf("Adaptive MTU cache: stored resolver capacity %d bytes for 10 minutes", best)
	return best
}

// DNSPacketConn wraps a PacketConn to do DNS encoding/decoding
type dnsPacketConn struct {
	clientID turbotunnel.ClientID
	domain   dns.Name
	pollChan chan struct{}
	authoritative bool
	*turbotunnel.QueuePacketConn
}

func newDNSPacketConn(transport net.PacketConn, addr net.Addr, domain dns.Name, authoritative bool) *dnsPacketConn {
	clientID := turbotunnel.NewClientID()
	c := &dnsPacketConn{
		clientID:        clientID,
		domain:          domain,
		pollChan:        make(chan struct{}, pollLimit),
		QueuePacketConn: turbotunnel.NewQueuePacketConn(clientID, 0),
		authoritative: authoritative,
	}
	go c.recvLoop(transport)
	go c.sendLoop(transport, addr)
	return c
}

func (c *dnsPacketConn) recvLoop(transport net.PacketConn) {
	for {
		var buf [4096]byte
		n, addr, err := transport.ReadFrom(buf[:])
		if err != nil {
			if err, ok := err.(net.Error); ok && err.Temporary() {
				continue
			}
			return
		}

		resp, err := dns.MessageFromWireFormat(buf[:n])
		if err != nil {
			continue
		}

		payload := c.dnsResponsePayload(&resp)
		if payload == nil {
			continue
		}

		r := bytes.NewReader(payload)
		any := false
		for {
			p, err := c.nextPacket(r)
			if err != nil {
				break
			}
			any = true
			c.QueuePacketConn.QueueIncoming(p, addr)
		}

		if any {
			select {
			case c.pollChan <- struct{}{}:
			default:
			}
		}
	}
}

func (c *dnsPacketConn) dnsResponsePayload(resp *dns.Message) []byte {
	if resp.Flags&0x8000 != 0x8000 {
		return nil
	}
	if resp.Flags&0x000f != dns.RcodeNoError {
		return nil
	}
	if len(resp.Answer) != 1 {
		return nil
	}
	answer := resp.Answer[0]
	_, ok := answer.Name.TrimSuffix(c.domain)
	if !ok {
		return nil
	}
	if answer.Type != dns.RRTypeTXT {
		return nil
	}
	payload, err := dns.DecodeRDataTXT(answer.Data)
	if err != nil {
		return nil
	}
	return payload
}

func (c *dnsPacketConn) nextPacket(r *bytes.Reader) ([]byte, error) {
	var n uint16
	err := binary.Read(r, binary.BigEndian, &n)
	if err != nil {
		return nil, err
	}
	p := make([]byte, n)
	_, err = io.ReadFull(r, p)
	if err == io.EOF {
		err = io.ErrUnexpectedEOF
	}
	return p, err
}

func (c *dnsPacketConn) sendLoop(transport net.PacketConn, addr net.Addr) {
	pollDelay := initPollDelay
	pollTimer := time.NewTimer(pollDelay)
	for {
		var p []byte
		outgoing := c.QueuePacketConn.OutgoingQueue(addr)
		pollTimerExpired := false

		select {
		case p = <-outgoing:
		default:
			select {
			case p = <-outgoing:
			case <-c.pollChan:
			case <-pollTimer.C:
				pollTimerExpired = true
			}
		}

		if len(p) > 0 {
			select {
			case <-c.pollChan:
			default:
			}
		}

		if pollTimerExpired {
			pollDelay = time.Duration(float64(pollDelay) * pollDelayMultiplier)
			if pollDelay > maxPollDelay {
				pollDelay = maxPollDelay
			}
		} else {
			if !pollTimer.Stop() {
				<-pollTimer.C
			}
			pollDelay = initPollDelay
		}
		pollTimer.Reset(pollDelay)

		if c.authoritative {
			// Bound parallelism to avoid flooding a resolver while allowing
			// independent DNS queries to be in flight concurrently.
			select {
			case dnsQuerySlots <- struct{}{}:
				go func(packet []byte) {
					defer func() { <-dnsQuerySlots }()
					if err := c.send(transport, packet, addr); err != nil {
						log.Printf("parallel DNS send: %v", err)
					}
				}(append([]byte(nil), p...))
			default:
				log.Printf("authoritative DNS query queue saturated; packet deferred")
				go func(packet []byte) {
					select {
					case dnsQuerySlots <- struct{}{}:
						defer func() { <-dnsQuerySlots }()
						if err := c.send(transport, packet, addr); err != nil {
							log.Printf("parallel DNS send: %v", err)
						}
					case <-time.After(2 * time.Second):
						log.Printf("authoritative DNS query dropped after backpressure")
					}
				}(append([]byte(nil), p...))
			}
		} else {
			if err := c.send(transport, p, addr); err != nil {
				log.Printf("send: %v", err)
			}
		}
	}
}

func (c *dnsPacketConn) send(transport net.PacketConn, p []byte, addr net.Addr) error {
	var decoded []byte
	{
		if len(p) >= 224 {
			return fmt.Errorf("packet too long")
		}
		var buf bytes.Buffer
		buf.Write(c.clientID[:])
		n := numPadding
		if len(p) == 0 {
			n = numPaddingForPoll
		}
		buf.WriteByte(byte(224 + n))
		io.CopyN(&buf, rand.Reader, int64(n))
		if len(p) > 0 {
			buf.WriteByte(byte(len(p)))
			buf.Write(p)
		}
		decoded = buf.Bytes()
	}

	encoded := make([]byte, base32Encoding.EncodedLen(len(decoded)))
	base32Encoding.Encode(encoded, decoded)
	encoded = bytes.ToLower(encoded)
	labels := chunks(encoded, 63)
	labels = append(labels, c.domain...)
	name, err := dns.NewName(labels)
	if err != nil {
		return err
	}

	var id uint16
	binary.Read(rand.Reader, binary.BigEndian, &id)
	query := &dns.Message{
		ID:    id,
		Flags: 0x0100,
		Question: []dns.Question{
			{
				Name:  name,
				Type:  dns.RRTypeTXT,
				Class: dns.ClassIN,
			},
		},
		Additional: []dns.RR{
			{
				Name:  dns.Name{},
				Type:  dns.RRTypeOPT,
				Class: 4096,
				TTL:   0,
				Data:  []byte{},
			},
		},
	}
	wireData, err := query.WireFormat()
	if err != nil {
		return err
	}

	_, err = transport.WriteTo(wireData, addr)
	// Don't return error on network failures - just log and continue
	// This prevents temporary network issues from killing the tunnel
	if err != nil && !isNetworkClosedError(err) {
		return err
	}
	return nil
}

func isNetworkClosedError(err error) bool {
	if err == nil {
		return false
	}
	// Check for "use of closed network connection" and similar errors
	errStr := err.Error()
	return strings.Contains(errStr, "closed network connection") ||
		strings.Contains(errStr, "broken pipe") ||
		strings.Contains(errStr, "connection refused")
}

func chunks(p []byte, n int) [][]byte {
	var result [][]byte
	for len(p) > 0 {
		sz := len(p)
		if sz > n {
			sz = n
		}
		result = append(result, p[:sz])
		p = p[sz:]
	}
	return result
}

// GetLocalIPAddresses returns a comma-separated list of local IP addresses
func GetLocalIPAddresses() string {
	var ips []string
	ifaces, err := net.Interfaces()
	if err != nil {
		return ""
	}

	for _, iface := range ifaces {
		// Skip down interfaces and loopback
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}

		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}

		for _, addr := range addrs {
			var ip net.IP
			switch v := addr.(type) {
			case *net.IPNet:
				ip = v.IP
			case *net.IPAddr:
				ip = v.IP
			}

			// Skip IPv6 and loopback addresses
			if ip == nil || ip.IsLoopback() || ip.To4() == nil {
				continue
			}

			// Only include private network addresses
			if isPrivateIP(ip) {
				ips = append(ips, ip.String())
			}
		}
	}

	return strings.Join(ips, ",")
}

// isPrivateIP checks if the IP is a private network address
func isPrivateIP(ip net.IP) bool {
	privateBlocks := []string{
		"10.0.0.0/8",
		"172.16.0.0/12",
		"192.168.0.0/16",
	}

	for _, block := range privateBlocks {
		_, subnet, err := net.ParseCIDR(block)
		if err != nil {
			continue
		}
		if subnet.Contains(ip) {
			return true
		}
	}
	return false
}

// ConnectWithTunFd starts the tunnel using a TUN file descriptor from Android
// This allows the Go code to handle TCP/IP directly
func ConnectWithTunFd(fd int, dnsServer, tunnelDomain, pubKeyHex, socksAddr string) error {
	// Create a file from the fd
	tunFile := os.NewFile(uintptr(fd), "tun")
	if tunFile == nil {
		return fmt.Errorf("invalid tun fd")
	}

	log.Printf("TUN fd received: %d", fd)

	// For now, we don't use gvisor netstack - that would require more dependencies
	// Instead, we just log that this feature needs tun2socks integration
	log.Printf("Note: Full TUN integration requires tun2socks - using SOCKS5 proxy mode")

	return nil
}
