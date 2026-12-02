package mobile

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"

	"github.com/quic-go/quic-go"
	"github.com/quic-go/quic-go/http3"
	"strings"
	"sync"
	"syscall"
	"time"
)

// dnsStreamPacketConn adapts DNS-over-TCP, DNS-over-TLS and DNS-over-HTTPS
// request/response exchanges to the packet interface consumed by DNSTT.
type dnsStreamPacketConn struct {
	transport string
	endpoint string
	client *http.Client
	quicMu sync.Mutex
	quicConn quic.Connection
	responses chan packetResponse
	closed chan struct{}
	protect ProtectSocketFunc
	once sync.Once
	mu sync.Mutex
	deadline time.Time
}
type packetResponse struct { data []byte; addr net.Addr; err error }

func newDNSStreamPacketConn(kind, endpoint string, protect ProtectSocketFunc) (*dnsStreamPacketConn, error) {
	c := &dnsStreamPacketConn{transport: kind, endpoint: endpoint, protect: protect, responses: make(chan packetResponse, 128), closed: make(chan struct{})}
	if kind == "doh" || kind == "doh3" {
		u, err := url.Parse(endpoint)
		if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Host == "" { return nil, fmt.Errorf("DoH resolver must be an https:// URL") }
		dialer := &net.Dialer{Timeout:8*time.Second}
		if protect != nil { dialer.Control = func(_, _ string, raw syscall.RawConn) error { var callErr error; err:=raw.Control(func(fd uintptr){ if !protect(int(fd)) { callErr=fmt.Errorf("failed to protect DNS socket") } }); if err!=nil{return err}; return callErr } }
		c.client = &http.Client{Timeout:12*time.Second, Transport:&http.Transport{DialContext:dialer.DialContext, TLSClientConfig:&tls.Config{MinVersion:tls.VersionTLS12}}}
	}
	return c, nil
}
func (c *dnsStreamPacketConn) WriteTo(p []byte, addr net.Addr) (int, error) {
	select { case <-c.closed: return 0, net.ErrClosed; default: }
	packet := append([]byte(nil), p...)
	go func() {
		resp, err := c.exchange(packet)
		select { case c.responses <- packetResponse{data:resp, addr:addr, err:err}: case <-c.closed: }
	}()
	return len(p), nil
}
func (c *dnsStreamPacketConn) exchange(q []byte) ([]byte, error) {
	switch c.transport {
	case "doh":
		return c.exchangeDoH(q, c.client)
	case "doh3":
		return c.exchangeDoH3(q)
	case "doq":
		return c.exchangeDoQ(q)
	case "tcp", "dot":
		host, port := splitResolverEndpoint(c.endpoint, map[string]string{"tcp":"53","dot":"853"}[c.transport])
		d := net.Dialer{Timeout: 8*time.Second}
		if c.protect != nil {
			d.Control = func(_, _ string, raw syscall.RawConn) error {
				var callErr error
				err := raw.Control(func(fd uintptr) { if !c.protect(int(fd)) { callErr = fmt.Errorf("failed to protect DNS socket") } })
				if err != nil { return err }
				return callErr
			}
		}
		var conn net.Conn
		var err error
		if c.transport == "dot" {
			conn, err = tls.DialWithDialer(&d, "tcp", net.JoinHostPort(host, port), &tls.Config{ServerName:host, MinVersion:tls.VersionTLS12})
		} else {
			conn, err = d.Dial("tcp", net.JoinHostPort(host, port))
		}
		if err != nil { return nil, err }
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(10*time.Second))
		frame := make([]byte, 2+len(q))
		binary.BigEndian.PutUint16(frame[:2], uint16(len(q)))
		copy(frame[2:], q)
		if _, err = conn.Write(frame); err != nil { return nil, err }
		var size [2]byte
		if _, err = io.ReadFull(conn, size[:]); err != nil { return nil, err }
		n := int(binary.BigEndian.Uint16(size[:]))
		if n < 12 { return nil, fmt.Errorf("invalid DNS stream response length %d", n) }
		out := make([]byte, n)
		if _, err = io.ReadFull(conn, out); err != nil { return nil, err }
		return out, nil
	default:
		return nil, fmt.Errorf("unsupported DNS transport %q", c.transport)
	}
}

func (c *dnsStreamPacketConn) exchangeDoH(q []byte, client *http.Client) ([]byte, error) {
	req, err := http.NewRequest(http.MethodPost, c.endpoint, bytes.NewReader(q))
	if err != nil { return nil, err }
	req.Header.Set("Content-Type", "application/dns-message")
	req.Header.Set("Accept", "application/dns-message")
	resp, err := client.Do(req)
	if err != nil { return nil, err }
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK { return nil, fmt.Errorf("DoH HTTP status %s", resp.Status) }
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(strings.ToLower(ct), "application/dns-message") {
		return nil, fmt.Errorf("unexpected DoH content type %q", ct)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 65535))
}

// exchangeDoH3 sends a DNS message using DNS-over-HTTPS over HTTP/3.
// A dedicated UDP socket is protected before QUIC starts, preventing the
// resolver connection from being routed back into the VPN TUN interface.
func (c *dnsStreamPacketConn) exchangeDoH3(q []byte) ([]byte, error) {
	if len(q) < 12 || len(q) > 65535 {
		return nil, fmt.Errorf("invalid DoH3 DNS message length %d", len(q))
	}
	u, err := url.Parse(c.endpoint)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" {
		return nil, fmt.Errorf("DoH over HTTP/3 resolver must be an https:// URL")
	}
	host := u.Hostname()
	port := u.Port()
	if port == "" { port = "443" }
	remote, err := net.ResolveUDPAddr("udp", net.JoinHostPort(host, port))
	if err != nil { return nil, fmt.Errorf("resolve DoH3 endpoint: %w", err) }
	udp, err := net.ListenUDP("udp", &net.UDPAddr{})
	if err != nil { return nil, fmt.Errorf("create DoH3 UDP socket: %w", err) }
	defer udp.Close()
	if c.protect != nil {
		raw, e := udp.SyscallConn()
		if e != nil { return nil, fmt.Errorf("get DoH3 socket control: %w", e) }
		var protectErr error
		e = raw.Control(func(fd uintptr) { if !c.protect(int(fd)) { protectErr = fmt.Errorf("failed to protect DoH3 UDP socket") } })
		if e != nil { return nil, e }
		if protectErr != nil { return nil, protectErr }
	}
	qt := &quic.Transport{Conn: udp}
	defer qt.Close()
	tlsConfig := &tls.Config{ServerName: host, MinVersion: tls.VersionTLS13, NextProtos: []string{http3.NextProtoH3}}
	quicConfig := &quic.Config{HandshakeIdleTimeout: 8*time.Second, MaxIdleTimeout: 20*time.Second}
	h3 := &http3.Transport{
		TLSClientConfig: tlsConfig,
		QUICConfig: quicConfig,
		Dial: func(ctx context.Context, _ string, tlsCfg *tls.Config, cfg *quic.Config) (quic.EarlyConnection, error) {
			return qt.DialEarly(ctx, remote, tlsCfg, cfg)
		},
	}
	defer h3.Close()
	client := &http.Client{Transport: h3, Timeout: 12*time.Second}
	req, err := http.NewRequest(http.MethodPost, c.endpoint, bytes.NewReader(q))
	if err != nil { return nil, err }
	req.Header.Set("Content-Type", "application/dns-message")
	req.Header.Set("Accept", "application/dns-message")
	resp, err := client.Do(req)
	if err != nil { return nil, fmt.Errorf("DoH3 request: %w", err) }
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK { return nil, fmt.Errorf("DoH3 HTTP status %s", resp.Status) }
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(strings.ToLower(ct), "application/dns-message") {
		return nil, fmt.Errorf("unexpected DoH3 content type %q", ct)
	}
	out, err := io.ReadAll(io.LimitReader(resp.Body, 65535))
	if err != nil { return nil, err }
	if len(out) < 12 { return nil, fmt.Errorf("invalid DoH3 DNS response length %d", len(out)) }
	return out, nil
}

// exchangeDoQ sends one DNS message on one bidirectional QUIC stream (RFC 9250).
// The QUIC connection is reused across DNS queries; each query gets its own stream.
func (c *dnsStreamPacketConn) exchangeDoQ(q []byte) ([]byte, error) {
	if len(q) == 0 || len(q) > 65535 {
		return nil, fmt.Errorf("invalid DoQ DNS message length %d", len(q))
	}
	host, port := splitResolverEndpoint(c.endpoint, "853")
	address := net.JoinHostPort(host, port)

	c.quicMu.Lock()
	conn := c.quicConn
	if conn == nil {
		ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
		defer cancel()
		created, err := quic.DialAddr(ctx, address, &tls.Config{
			ServerName: host,
			MinVersion: tls.VersionTLS13,
			NextProtos: []string{"doq"},
		}, &quic.Config{HandshakeIdleTimeout: 8*time.Second, MaxIdleTimeout: 30*time.Second})
		if err != nil {
			c.quicMu.Unlock()
			return nil, fmt.Errorf("DoQ QUIC handshake: %w", err)
		}
		c.quicConn = created
		conn = created
	}
	c.quicMu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	stream, err := conn.OpenStreamSync(ctx)
	if err != nil {
		c.resetQUIC(conn)
		return nil, fmt.Errorf("DoQ open stream: %w", err)
	}
	_ = stream.SetWriteDeadline(time.Now().Add(8*time.Second))
	frame := make([]byte, 2+len(q))
	binary.BigEndian.PutUint16(frame[:2], uint16(len(q)))
	copy(frame[2:], q)
	if _, err = stream.Write(frame); err != nil {
		stream.CancelRead(0x2)
		c.resetQUIC(conn)
		return nil, fmt.Errorf("DoQ write query: %w", err)
	}
	if err = stream.Close(); err != nil {
		stream.CancelRead(0x2)
		c.resetQUIC(conn)
		return nil, fmt.Errorf("DoQ finish query stream: %w", err)
	}
	_ = stream.SetReadDeadline(time.Now().Add(10*time.Second))
	var size [2]byte
	if _, err = io.ReadFull(stream, size[:]); err != nil {
		stream.CancelRead(0x2)
		c.resetQUIC(conn)
		return nil, fmt.Errorf("DoQ read response length: %w", err)
	}
	n := int(binary.BigEndian.Uint16(size[:]))
	if n < 12 {
		stream.CancelRead(0x2)
		return nil, fmt.Errorf("invalid DoQ response length %d", n)
	}
	response := make([]byte, n)
	if _, err = io.ReadFull(stream, response); err != nil {
		stream.CancelRead(0x2)
		c.resetQUIC(conn)
		return nil, fmt.Errorf("DoQ read response: %w", err)
	}
	return response, nil
}

func (c *dnsStreamPacketConn) resetQUIC(conn quic.Connection) {
	c.quicMu.Lock()
	if c.quicConn == conn {
		c.quicConn = nil
	}
	c.quicMu.Unlock()
	_ = conn.CloseWithError(0x1, "reconnect")
}

func splitResolverEndpoint(endpoint, defaultPort string) (string,string) {
	if strings.Contains(endpoint, "://") { if u,e:=url.Parse(endpoint); e==nil { h:=u.Hostname(); p:=u.Port(); if p=="" { p=defaultPort }; return h,p } }
	h,p,e:=net.SplitHostPort(endpoint); if e==nil { return h,p }
	if strings.Count(endpoint,":")==0 { return endpoint,defaultPort }
	return strings.Trim(endpoint,"[]"),defaultPort
}
func (c *dnsStreamPacketConn) ReadFrom(p []byte) (int,net.Addr,error) {
	c.mu.Lock(); deadline:=c.deadline; c.mu.Unlock()
	var timer <-chan time.Time
	var t *time.Timer
	if !deadline.IsZero() { d:=time.Until(deadline); if d<=0 { return 0,nil,timeoutError{} }; t=time.NewTimer(d); defer t.Stop(); timer=t.C }
	select {
	case r:=<-c.responses: if r.err!=nil { return 0,r.addr,r.err }; n:=copy(p,r.data); return n,r.addr,nil
	case <-c.closed: return 0,nil,net.ErrClosed
	case <-timer: return 0,nil,timeoutError{}
	}
}
func (c *dnsStreamPacketConn) Close() error { c.once.Do(func(){close(c.closed); c.quicMu.Lock(); if c.quicConn != nil { _ = c.quicConn.CloseWithError(0, "closed"); c.quicConn = nil }; c.quicMu.Unlock() }); return nil }
func (c *dnsStreamPacketConn) LocalAddr() net.Addr { return &net.TCPAddr{} }
func (c *dnsStreamPacketConn) SetDeadline(t time.Time) error { c.mu.Lock(); c.deadline=t; c.mu.Unlock(); return nil }
func (c *dnsStreamPacketConn) SetReadDeadline(t time.Time) error { return c.SetDeadline(t) }
func (c *dnsStreamPacketConn) SetWriteDeadline(time.Time) error { return nil }
type timeoutError struct{}
func (timeoutError) Error() string { return "DNS transport read timeout" }
func (timeoutError) Timeout() bool { return true }
func (timeoutError) Temporary() bool { return true }
var _ net.PacketConn = (*dnsStreamPacketConn)(nil)

