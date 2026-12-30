// Package main builds libtsembed, a C archive that embeds a Tailscale node
// (tsnet) inside the TailRemote host process.
//
// It follows the same approach as tailscale/libtailscale (tsnet exported to C
// via cgo), but exposes the three things TailRemote needs that libtailscale's
// C API does not offer:
//
//   - the node's status as `tailscale status --json` would print it,
//   - an HTTPS listener with the tailnet certificate that reverse-proxies to
//     the host's loopback HTTP server (what `tailscale serve --https` does),
//   - a UDP relay so the WebRTC media socket, bound on the host OS, can be
//     reached on the embedded node's tailnet address.
//
// With this, TailRemote does not depend on a system tailscaled, so it works on
// machines whose tailnet is provided by a userspace client (Surge, tailscaled
// --tun=userspace-networking) or that have no Tailscale installed at all.
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"time"
	"unsafe"

	"tailscale.com/tsnet"
)

var (
	mu      sync.Mutex
	srv     *tsnet.Server
	lastErr string
	https   = map[int]*http.Server{}
	relays  = map[int]*udpRelay{}
)

func setErr(err error) C.int {
	if err == nil {
		lastErr = ""
		return 0
	}
	lastErr = err.Error()
	return -1
}

//export tsembed_last_error
func tsembed_last_error() *C.char {
	mu.Lock()
	defer mu.Unlock()
	return C.CString(lastErr)
}

//export tsembed_free
func tsembed_free(p *C.char) { C.free(unsafe.Pointer(p)) }

// tsembed_start brings up the embedded node. dir holds its state (identity);
// hostname is the device name shown in the admin console. authKey and
// controlURL may be empty: without an auth key the node waits for an
// interactive login whose URL appears as AuthURL in tsembed_status_json.
//
//export tsembed_start
func tsembed_start(dir, hostname, authKey, controlURL *C.char) C.int {
	mu.Lock()
	defer mu.Unlock()
	if srv != nil {
		return setErr(nil)
	}
	stateDir := C.GoString(dir)
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return setErr(err)
	}
	logFile, err := os.OpenFile(filepath.Join(stateDir, "tsnet.log"), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return setErr(err)
	}
	logf := func(format string, args ...any) {
		fmt.Fprintf(logFile, time.Now().Format("2006-01-02T15:04:05.000 ")+format+"\n", args...)
	}
	s := &tsnet.Server{
		Dir:        stateDir,
		Hostname:   C.GoString(hostname),
		AuthKey:    C.GoString(authKey),
		ControlURL: C.GoString(controlURL),
		Logf:       logf,
		UserLogf:   logf,
	}
	if err := s.Start(); err != nil {
		return setErr(err)
	}
	srv = s
	return setErr(nil)
}

//export tsembed_close
func tsembed_close() C.int {
	mu.Lock()
	defer mu.Unlock()
	for port, h := range https {
		_ = h.Close()
		delete(https, port)
	}
	for port, r := range relays {
		r.close()
		delete(relays, port)
	}
	if srv == nil {
		return setErr(nil)
	}
	err := srv.Close()
	srv = nil
	return setErr(err)
}

func server() (*tsnet.Server, error) {
	if srv == nil {
		return nil, errors.New("embedded tailnet is not started")
	}
	return srv, nil
}

// tsembed_status_json returns the node status in the same JSON shape as
// `tailscale status --json`. The caller frees the result with tsembed_free.
// Returns NULL on error (see tsembed_last_error).
//
//export tsembed_status_json
func tsembed_status_json() *C.char {
	mu.Lock()
	s, err := server()
	mu.Unlock()
	if err != nil {
		mu.Lock()
		setErr(err)
		mu.Unlock()
		return nil
	}
	lc, err := s.LocalClient()
	if err == nil {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		var st any
		if st, err = lc.Status(ctx); err == nil {
			var b []byte
			if b, err = json.Marshal(st); err == nil {
				return C.CString(string(b))
			}
		}
	}
	mu.Lock()
	setErr(err)
	mu.Unlock()
	return nil
}

// tsembed_serve_https listens on the node's tailnet address at port with the
// tailnet's HTTPS certificate and reverse-proxies every request to target
// (a loopback http:// URL). The original Host header is kept and
// X-Forwarded-For carries the viewer's tailnet IP, as with `tailscale serve`.
//
//export tsembed_serve_https
func tsembed_serve_https(port C.int, target, proxyKey *C.char) C.int {
	mu.Lock()
	defer mu.Unlock()
	s, err := server()
	if err != nil {
		return setErr(err)
	}
	p := int(port)
	if _, ok := https[p]; ok {
		return setErr(nil)
	}
	u, err := url.Parse(C.GoString(target))
	if err != nil {
		return setErr(err)
	}
	key := C.GoString(proxyKey)
	if key == "" || u.Scheme != "http" || u.Hostname() != "127.0.0.1" {
		return setErr(errors.New("embedded proxy requires a key and a loopback target"))
	}
	ln, err := s.ListenTLS("tcp", ":"+strconv.Itoa(p))
	if err != nil {
		return setErr(err)
	}
	proxy := &httputil.ReverseProxy{
		Rewrite: func(r *httputil.ProxyRequest) {
			r.SetURL(u)
			r.Out.Host = r.In.Host
			r.Out.Header.Set("X-TailRemote-Proxy", key) // overwrite any viewer-supplied value
			r.SetXForwarded()                           // replaces any client-supplied X-Forwarded-For
		},
		FlushInterval: -1,
		ErrorLog:      nil,
	}
	h := &http.Server{Handler: proxy, ReadHeaderTimeout: 15 * time.Second}
	https[p] = h
	go func() { _ = h.Serve(ln) }()
	return setErr(nil)
}

// udpRelay bridges one TailRTC media socket (bound on the host OS) to the
// embedded node. Packets arriving on the node's tailnet address at the same
// port are forwarded to 127.0.0.1:port from a per-viewer loopback socket, and
// whatever TailRTC sends back to that loopback socket goes out to the viewer
// over the tailnet. TailRTC therefore sees each viewer as a loopback peer.
type udpRelay struct {
	pc    net.PacketConn
	local *net.UDPAddr
	mu    sync.Mutex
	peers map[netip.AddrPort]*net.UDPConn
	done  bool
}

func (r *udpRelay) run() {
	buf := make([]byte, 65535)
	for {
		n, from, err := r.pc.ReadFrom(buf)
		if err != nil {
			return
		}
		ua, ok := from.(*net.UDPAddr)
		if !ok {
			continue
		}
		key := ua.AddrPort()
		conn, err := r.peer(key, from)
		if err != nil {
			continue
		}
		_, _ = conn.Write(buf[:n])
	}
}

func (r *udpRelay) peer(key netip.AddrPort, from net.Addr) (*net.UDPConn, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.done {
		return nil, net.ErrClosed
	}
	if c, ok := r.peers[key]; ok {
		return c, nil
	}
	c, err := net.DialUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)}, r.local)
	if err != nil {
		return nil, err
	}
	_ = c.SetReadBuffer(1 << 20)
	_ = c.SetWriteBuffer(1 << 20)
	r.peers[key] = c
	go func() {
		buf := make([]byte, 65535)
		for {
			n, err := c.Read(buf)
			if err != nil {
				if errors.Is(err, net.ErrClosed) || errors.Is(err, io.EOF) {
					return
				}
				// ECONNREFUSED from a not-yet-ready socket: keep going.
				r.mu.Lock()
				closed := r.done
				r.mu.Unlock()
				if closed {
					return
				}
				continue
			}
			_, _ = r.pc.WriteTo(buf[:n], from)
		}
	}()
	return c, nil
}

func (r *udpRelay) close() {
	r.mu.Lock()
	r.done = true
	for _, c := range r.peers {
		_ = c.Close()
	}
	r.peers = nil
	r.mu.Unlock()
	_ = r.pc.Close()
}

// tsembed_udp_relay_start opens the relay for a TailRTC socket bound on
// localPort, listening on the node's IPv4 tailnet address at the same port.
//
//export tsembed_udp_relay_start
func tsembed_udp_relay_start(localPort C.int) C.int {
	mu.Lock()
	defer mu.Unlock()
	s, err := server()
	if err != nil {
		return setErr(err)
	}
	p := int(localPort)
	if _, ok := relays[p]; ok {
		return setErr(nil)
	}
	ip4, _ := s.TailscaleIPs()
	if !ip4.IsValid() {
		return setErr(errors.New("embedded tailnet has no IPv4 address yet"))
	}
	pc, err := s.ListenPacket("udp4", netip.AddrPortFrom(ip4, uint16(p)).String())
	if err != nil {
		return setErr(err)
	}
	r := &udpRelay{
		pc:    pc,
		local: &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: p},
		peers: map[netip.AddrPort]*net.UDPConn{},
	}
	relays[p] = r
	go r.run()
	return setErr(nil)
}

//export tsembed_udp_relay_stop
func tsembed_udp_relay_stop(localPort C.int) C.int {
	mu.Lock()
	defer mu.Unlock()
	if r, ok := relays[int(localPort)]; ok {
		r.close()
		delete(relays, int(localPort))
	}
	return setErr(nil)
}

func main() {}
