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
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/quic-go/quic-go"
	"github.com/quic-go/quic-go/http3"
	"github.com/pion/dtls/v3"
	"golang.org/x/sys/unix"
)

// dnsStreamPacketConn adapts DNS-over-TCP, DNS-over-TLS, DNS-over-HTTPS and
// DNS-over-QUIC request/response exchanges to the packet interface consumed by DNSTT.
type dnsStreamPacketConn struct {
	transport string
	endpoint string
	client *http.Client
	responses chan packetResponse
	closed chan struct{}
	protect ProtectSocketFunc
	once sync.Once
	mu sync.Mutex
	deadline time.Time
	quicMu sync.Mutex
	quicConn *quic.Conn
	quicTransport *quic.Transport
	quicUDPConn *net.UDPConn
	h3Transport *http3.Transport
	h3Mu sync.Mutex
	h3Transports []*quic.Transport
}
type packetResponse struct { data []byte; addr net.Addr; err error }

type temporaryTransportError struct { err error }

func (e temporaryTransportError) Error() string { return e.err.Error() }
func (e temporaryTransportError) Unwrap() error { return e.err }
func (e temporaryTransportError) Timeout() bool {
	if netErr, ok := e.err.(net.Error); ok {
		return netErr.Timeout()
	}
	return false
}
func (e temporaryTransportError) Temporary() bool { return true }

func newDNSStreamPacketConn(kind, endpoint string, protect ProtectSocketFunc) (*dnsStreamPacketConn, error) {
	c := &dnsStreamPacketConn{transport: kind, endpoint: endpoint, protect: protect, responses: make(chan packetResponse, 128), closed: make(chan struct{})}
	if kind == "doh" || kind == "doh3" {
		u, err := url.Parse(endpoint)
		if err != nil || u.Scheme != "https" || u.Host == "" {
			return nil, fmt.Errorf("%s resolver must be an https:// URL", strings.ToUpper(kind))
		}
		if kind == "doh" {
			dialer := &net.Dialer{Timeout:8*time.Second}
			if protect != nil { dialer.Control = func(_, _ string, raw syscall.RawConn) error { var callErr error; err:=raw.Control(func(fd uintptr){ if !protect(int(fd)) { callErr=fmt.Errorf("failed to protect DNS socket") } }); if err!=nil{return err}; return callErr } }
			c.client = &http.Client{Timeout:12*time.Second, Transport:&http.Transport{DialContext:dialer.DialContext, TLSClientConfig:&tls.Config{MinVersion:tls.VersionTLS12}}}
		} else {
			h3 := &http3.Transport{
				TLSClientConfig: &tls.Config{MinVersion:tls.VersionTLS13, NextProtos: []string{http3.NextProtoH3}},
				QUICConfig: &quic.Config{HandshakeIdleTimeout:8*time.Second, MaxIdleTimeout:2*time.Minute, KeepAlivePeriod:30*time.Second},
				Dial: func(ctx context.Context, addr string, tlsConf *tls.Config, quicConf *quic.Config) (*quic.Conn, error) {
					remote, err := net.ResolveUDPAddr("udp", addr)
					if err != nil { return nil, fmt.Errorf("resolve DoH3 resolver: %w", err) }
					udpConn, err := net.ListenUDP("udp", nil)
					if err != nil { return nil, fmt.Errorf("open DoH3 UDP socket: %w", err) }
					if protect != nil {
						rawConn, controlErr := udpConn.SyscallConn()
						if controlErr != nil { _ = udpConn.Close(); return nil, controlErr }
						var protectErr error
						controlErr = rawConn.Control(func(fd uintptr) { if !protect(int(fd)) { protectErr = fmt.Errorf("failed to protect DoH3 socket") } })
						if controlErr != nil || protectErr != nil {
							_ = udpConn.Close()
							if controlErr != nil { return nil, controlErr }
							return nil, protectErr
						}
					}
					qt := &quic.Transport{Conn: udpConn}
					conn, err := qt.Dial(ctx, remote, tlsConf, quicConf)
					if err != nil { _ = qt.Close(); _ = udpConn.Close(); return nil, fmt.Errorf("DoH3 QUIC/HTTP3 handshake: %w", err) }
					c.h3Mu.Lock()
					c.h3Transports = append(c.h3Transports, qt)
					c.h3Mu.Unlock()
					return conn, nil
				},
			}
			c.h3Transport = h3
			c.client = &http.Client{Timeout:12*time.Second, Transport:h3}
		}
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

func (c *dnsStreamPacketConn) doqConnection(ctx context.Context) (*quic.Conn, error) {
	c.quicMu.Lock()
	defer c.quicMu.Unlock()

	select {
	case <-c.closed:
		return nil, net.ErrClosed
	default:
	}

	if c.quicConn != nil {
		select {
		case <-c.quicConn.Context().Done():
			c.closeDoQLocked()
		default:
			return c.quicConn, nil
		}
	}

	host, port := splitResolverEndpoint(c.endpoint, "853")
	if host == "" {
		return nil, fmt.Errorf("DoQ resolver host is empty")
	}
	remote, err := net.ResolveUDPAddr("udp", net.JoinHostPort(host, port))
	if err != nil {
		return nil, fmt.Errorf("resolve DoQ server: %w", err)
	}

	udpConn, err := net.ListenUDP("udp", nil)
	if err != nil {
		return nil, fmt.Errorf("open DoQ UDP socket: %w", err)
	}
	if c.protect != nil {
		rawConn, controlErr := udpConn.SyscallConn()
		if controlErr != nil {
			_ = udpConn.Close()
			return nil, fmt.Errorf("get DoQ socket control: %w", controlErr)
		}
		var protectErr error
		controlErr = rawConn.Control(func(fd uintptr) {
			if !c.protect(int(fd)) {
				protectErr = fmt.Errorf("failed to protect DoQ socket")
			}
		})
		if controlErr != nil || protectErr != nil {
			_ = udpConn.Close()
			if controlErr != nil {
				return nil, controlErr
			}
			return nil, protectErr
		}
	}

	transport := &quic.Transport{Conn: udpConn}
	quicConfig := &quic.Config{HandshakeIdleTimeout: 8 * time.Second, MaxIdleTimeout: 2 * time.Minute, KeepAlivePeriod: 30 * time.Second}
	if c.transport == "doq-v2" { quicConfig.Versions = []quic.Version{quic.Version2, quic.Version1} }
	conn, err := transport.Dial(ctx, remote, &tls.Config{ServerName: host, MinVersion: tls.VersionTLS13, NextProtos: []string{"doq"}}, quicConfig)
	if err != nil {
		_ = transport.Close()
		_ = udpConn.Close()
		return nil, fmt.Errorf("DoQ QUIC/TLS handshake: %w", err)
	}
	if negotiated := conn.ConnectionState().TLS.NegotiatedProtocol; negotiated != "doq" {
		_ = conn.CloseWithError(quic.ApplicationErrorCode(0), "DoQ ALPN required")
		_ = transport.Close()
		_ = udpConn.Close()
		return nil, fmt.Errorf("resolver negotiated ALPN %q, expected doq", negotiated)
	}

	c.quicConn = conn
	c.quicTransport = transport
	c.quicUDPConn = udpConn
	return conn, nil
}

func (c *dnsStreamPacketConn) closeDoQLocked() {
	if c.quicConn != nil {
		_ = c.quicConn.CloseWithError(quic.ApplicationErrorCode(0), "DNS transport closed")
	}
	if c.quicTransport != nil {
		_ = c.quicTransport.Close()
	}
	if c.quicUDPConn != nil {
		_ = c.quicUDPConn.Close()
	}
	c.quicConn = nil
	c.quicTransport = nil
	c.quicUDPConn = nil
}

func (c *dnsStreamPacketConn) invalidateDoQConnection(conn *quic.Conn) {
	c.quicMu.Lock()
	defer c.quicMu.Unlock()
	if c.quicConn == conn {
		c.closeDoQLocked()
	}
}

// prepareDoQQuery enforces RFC 9250's zero DNS Message ID and keeps the
// original ID so the packet adapter can restore it for its caller.
func prepareDoQQuery(q []byte) ([]byte, [2]byte, error) {
	var id [2]byte
	if len(q) < 12 || len(q) > 65535 {
		return nil, id, fmt.Errorf("invalid DNS query length %d", len(q))
	}
	id[0], id[1] = q[0], q[1]
	query := append([]byte(nil), q...)
	query[0], query[1] = 0, 0
	return query, id, nil
}

func restoreDoQResponse(response []byte, id [2]byte) ([]byte, error) {
	if len(response) < 12 {
		return nil, fmt.Errorf("invalid DoQ DNS response length %d", len(response))
	}
	if response[0] != 0 || response[1] != 0 {
		return nil, fmt.Errorf("DoQ response used a non-zero DNS Message ID")
	}
	response[0], response[1] = id[0], id[1]
	return response, nil
}

func (c *dnsStreamPacketConn) exchangeDoQ(q []byte) ([]byte, error) {
	query, originalID, err := prepareDoQQuery(q)
	if err != nil {
		return nil, err
	}

	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()

	conn, err := c.doqConnection(ctx)
	if err != nil {
		return nil, err
	}
	stream, err := conn.OpenStreamSync(ctx)
	if err != nil {
		c.invalidateDoQConnection(conn)
		return nil, fmt.Errorf("open DoQ stream: %w", err)
	}
	_ = stream.SetDeadline(time.Now().Add(12 * time.Second))

	frame := make([]byte, 2+len(query))
	binary.BigEndian.PutUint16(frame[:2], uint16(len(query)))
	copy(frame[2:], query)
	if n, writeErr := stream.Write(frame); writeErr != nil {
		c.invalidateDoQConnection(conn)
		return nil, fmt.Errorf("write DoQ query: %w", writeErr)
	} else if n != len(frame) {
		c.invalidateDoQConnection(conn)
		return nil, io.ErrShortWrite
	}
	if err := stream.Close(); err != nil {
		c.invalidateDoQConnection(conn)
		return nil, fmt.Errorf("finish DoQ query stream: %w", err)
	}

	var size [2]byte
	if _, err := io.ReadFull(stream, size[:]); err != nil {
		c.invalidateDoQConnection(conn)
		return nil, fmt.Errorf("read DoQ response length: %w", err)
	}
	n := int(binary.BigEndian.Uint16(size[:]))
	if n < 12 {
		c.invalidateDoQConnection(conn)
		return nil, fmt.Errorf("invalid DoQ response length %d", n)
	}
	response := make([]byte, n)
	if _, err := io.ReadFull(stream, response); err != nil {
		c.invalidateDoQConnection(conn)
		return nil, fmt.Errorf("read DoQ DNS response: %w", err)
	}
	response, err = restoreDoQResponse(response, originalID)
	if err != nil {
		c.invalidateDoQConnection(conn)
		return nil, err
	}

	// A regular DNS query has one response. Consume the stream FIN so completed
	// request streams can be released while the QUIC connection stays reusable.
	var extra [1]byte
	for {
		readN, readErr := stream.Read(extra[:])
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			c.invalidateDoQConnection(conn)
			return nil, fmt.Errorf("finish DoQ response stream: %w", readErr)
		}
		if readN > 0 {
			c.invalidateDoQConnection(conn)
			return nil, fmt.Errorf("DoQ resolver returned more than one DNS response")
		}
	}
	return response, nil
}

func (c *dnsStreamPacketConn) exchange(q []byte) ([]byte, error) {
	switch c.transport {
	case "doh", "doh3":
		req, err := http.NewRequest(http.MethodPost, c.endpoint, bytes.NewReader(q)); if err != nil { return nil, err }
		req.Header.Set("Content-Type", "application/dns-message")
		req.Header.Set("Accept", "application/dns-message")
		resp, err := c.client.Do(req); if err != nil { return nil, err }; defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK { return nil, fmt.Errorf("DoH HTTP status %s", resp.Status) }
		if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(strings.ToLower(ct), "application/dns-message") { return nil, fmt.Errorf("unexpected %s content type %q", strings.ToUpper(c.transport), ct) }
		return io.ReadAll(io.LimitReader(resp.Body, 65535))
	case "doq", "doq-v2":
		return c.exchangeDoQ(q)
	case "dtls":
		host, port := splitResolverEndpoint(c.endpoint, "853")
		remote, err := net.ResolveUDPAddr("udp", net.JoinHostPort(host, port))
		if err != nil { return nil, fmt.Errorf("resolve DNS-over-DTLS server: %w", err) }
		udpConn, err := net.ListenUDP("udp", nil)
		if err != nil { return nil, fmt.Errorf("open DNS-over-DTLS socket: %w", err) }
		if c.protect != nil {
			rawConn, controlErr := udpConn.SyscallConn()
			if controlErr != nil { _ = udpConn.Close(); return nil, controlErr }
			var protectErr error
			controlErr = rawConn.Control(func(fd uintptr) { if !c.protect(int(fd)) { protectErr = fmt.Errorf("failed to protect DNS-over-DTLS socket") } })
			if controlErr != nil || protectErr != nil { _ = udpConn.Close(); if controlErr != nil { return nil, controlErr }; return nil, protectErr }
		}
		dtlsConn, err := dtls.ClientWithOptions(udpConn, remote, dtls.WithServerName(host))
		if err != nil { _ = udpConn.Close(); return nil, fmt.Errorf("create DNS-over-DTLS client: %w", err) }
		defer dtlsConn.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if err := dtlsConn.HandshakeContext(ctx); err != nil { return nil, fmt.Errorf("DNS-over-DTLS handshake: %w", err) }
		_ = dtlsConn.SetDeadline(time.Now().Add(10*time.Second))
		if _, err = dtlsConn.Write(q); err != nil { return nil, fmt.Errorf("write DNS-over-DTLS query: %w", err) }
		out := make([]byte, 4096)
		n, err := dtlsConn.Read(out)
		if err != nil { return nil, fmt.Errorf("read DNS-over-DTLS response: %w", err) }
		if n < 12 { return nil, fmt.Errorf("invalid DNS-over-DTLS response length %d", n) }
		return out[:n], nil
	case "tcp", "tcp-fast-open", "dot":
		host, port := splitResolverEndpoint(c.endpoint, map[string]string{"tcp":"53","dot":"853"}[c.transport])
		d := net.Dialer{Timeout: 8*time.Second}
		if c.protect != nil { d.Control = func(_, _ string, raw syscall.RawConn) error { var callErr error; err:=raw.Control(func(fd uintptr){ if !c.protect(int(fd)) { callErr=fmt.Errorf("failed to protect DNS socket") } }); if err!=nil{return err}; return callErr } }
		var conn net.Conn; var err error
		if c.transport == "tcp-fast-open" {
			originalControl := d.Control
			d.Control = func(network, address string, raw syscall.RawConn) error {
				if originalControl != nil { if err := originalControl(network, address, raw); err != nil { return err } }
				var optionErr error
				if err := raw.Control(func(fd uintptr) { optionErr = unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_FASTOPEN_CONNECT, 1) }); err != nil { return err }
				return optionErr
			}
			conn, err = d.Dial("tcp", net.JoinHostPort(host,port))
			if err != nil { d.Control = originalControl; conn, err = d.Dial("tcp", net.JoinHostPort(host,port)) }
		} else if c.transport == "dot" {
			conn, err = tls.DialWithDialer(&d, "tcp", net.JoinHostPort(host,port), &tls.Config{ServerName:host, MinVersion:tls.VersionTLS12})
		} else { conn, err = d.Dial("tcp", net.JoinHostPort(host,port)) }
		if err != nil { return nil, err }; defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(10*time.Second))
		frame := make([]byte, 2+len(q)); binary.BigEndian.PutUint16(frame[:2], uint16(len(q))); copy(frame[2:],q)
		if _,err=conn.Write(frame); err != nil { return nil,err }
		var size [2]byte; if _,err=io.ReadFull(conn,size[:]); err != nil { return nil,err }
		n:=int(binary.BigEndian.Uint16(size[:])); if n<12 { return nil,fmt.Errorf("invalid DNS stream response length %d",n) }
		out:=make([]byte,n); if _,err=io.ReadFull(conn,out); err != nil { return nil,err }; return out,nil
	default: return nil,fmt.Errorf("unsupported DNS transport %q",c.transport)
	}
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
	case r:=<-c.responses: if r.err!=nil { return 0,r.addr,temporaryTransportError{err:r.err} }; n:=copy(p,r.data); return n,r.addr,nil
	case <-c.closed: return 0,nil,net.ErrClosed
	case <-timer: return 0,nil,timeoutError{}
	}
}
func (c *dnsStreamPacketConn) Close() error {
	c.once.Do(func() {
		close(c.closed)
		c.quicMu.Lock()
		c.closeDoQLocked()
		c.quicMu.Unlock()
		if c.h3Transport != nil { _ = c.h3Transport.Close() }
		c.h3Mu.Lock()
		for _, transport := range c.h3Transports { _ = transport.Close() }
		c.h3Transports = nil
		c.h3Mu.Unlock()
	})
	return nil
}
func (c *dnsStreamPacketConn) LocalAddr() net.Addr { return &net.TCPAddr{} }
func (c *dnsStreamPacketConn) SetDeadline(t time.Time) error { c.mu.Lock(); c.deadline=t; c.mu.Unlock(); return nil }
func (c *dnsStreamPacketConn) SetReadDeadline(t time.Time) error { return c.SetDeadline(t) }
func (c *dnsStreamPacketConn) SetWriteDeadline(time.Time) error { return nil }
type timeoutError struct{}
func (timeoutError) Error() string { return "DNS transport read timeout" }
func (timeoutError) Timeout() bool { return true }
func (timeoutError) Temporary() bool { return true }
var _ net.PacketConn = (*dnsStreamPacketConn)(nil)

