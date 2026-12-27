package bridge

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"trmcast/internal/castv2"
	"trmcast/internal/config"
	"trmcast/internal/mdns"
	"trmcast/internal/slimproto"
	"trmcast/internal/stream"
)

// ============================================================================
// 1. Durably-blocking in-memory network (channels + time.AfterFunc inside synctest)
// ============================================================================

type memDeadline struct {
	mu     sync.Mutex
	timer  *time.Timer
	cancel chan struct{}
}

func newMemDeadline() *memDeadline {
	return &memDeadline{cancel: make(chan struct{})}
}

func (d *memDeadline) set(t time.Time) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.timer != nil {
		if !d.timer.Stop() {
			d.cancel = make(chan struct{}) // It goes off just now, and may not end the new deadline.
		}
		d.timer = nil
	}
	closed := false
	select {
	case <-d.cancel:
		closed = true
	default:
	}
	if t.IsZero() {
		if closed {
			d.cancel = make(chan struct{})
		}
		return
	}
	dur := time.Until(t)
	if dur <= 0 {
		if !closed {
			close(d.cancel)
		}
		return
	}
	if closed {
		d.cancel = make(chan struct{})
	}
	ch := d.cancel
	d.timer = time.AfterFunc(dur, func() {
		d.mu.Lock()
		defer d.mu.Unlock()
		select {
		case <-ch:
		default:
			close(ch)
		}
	})
}

func (d *memDeadline) wait() <-chan struct{} {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.cancel
}

func (d *memDeadline) stop() {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.timer != nil {
		d.timer.Stop()
		d.timer = nil
	}
}

type memConn struct {
	rx          chan []byte
	tx          chan []byte
	localDone   chan struct{}
	remoteDone  chan struct{}
	blackholeFn func() bool
	localAddr   net.Addr
	remoteAddr  net.Addr
	rd          *memDeadline
	wd          *memDeadline
	closeOnce   sync.Once
	rxBuf       []byte
	rxMu        sync.Mutex
}

func newMemPair(a, b net.Addr, blackholeFn func() bool) (*memConn, *memConn) {
	ab := make(chan []byte, 256)
	ba := make(chan []byte, 256)
	doneA := make(chan struct{})
	doneB := make(chan struct{})
	cA := &memConn{
		rx: ba, tx: ab, localDone: doneA, remoteDone: doneB,
		blackholeFn: blackholeFn, localAddr: a, remoteAddr: b,
		rd: newMemDeadline(), wd: newMemDeadline(),
	}
	cB := &memConn{
		rx: ab, tx: ba, localDone: doneB, remoteDone: doneA,
		blackholeFn: blackholeFn, localAddr: b, remoteAddr: a,
		rd: newMemDeadline(), wd: newMemDeadline(),
	}
	return cA, cB
}

func (c *memConn) Read(p []byte) (int, error) {
	c.rxMu.Lock()
	defer c.rxMu.Unlock()
	if len(c.rxBuf) > 0 {
		n := copy(p, c.rxBuf)
		c.rxBuf = c.rxBuf[n:]
		return n, nil
	}
	for {
		select {
		case <-c.localDone:
			return 0, net.ErrClosed
		case <-c.rd.wait():
			return 0, osTimeoutErr{}
		case chunk := <-c.rx:
			if c.blackholeFn != nil && c.blackholeFn() {
				continue // drop packets while Wi-Fi is blackholed
			}
			n := copy(p, chunk)
			if n < len(chunk) {
				c.rxBuf = append(c.rxBuf[:0], chunk[n:]...)
			}
			return n, nil
		case <-c.remoteDone:
			// Drain any buffered chunks before returning EOF.
			select {
			case chunk := <-c.rx:
				if c.blackholeFn != nil && c.blackholeFn() {
					return 0, io.EOF
				}
				n := copy(p, chunk)
				if n < len(chunk) {
					c.rxBuf = append(c.rxBuf[:0], chunk[n:]...)
				}
				return n, nil
			default:
				return 0, io.EOF
			}
		}
	}
}

func (c *memConn) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	select {
	case <-c.localDone:
		return 0, net.ErrClosed
	case <-c.remoteDone:
		return 0, io.ErrClosedPipe
	case <-c.wd.wait():
		return 0, osTimeoutErr{}
	default:
	}
	if c.blackholeFn != nil && c.blackholeFn() {
		// Silently drop outgoing packet while link is blackholed (like netem dead).
		return len(p), nil
	}
	cp := make([]byte, len(p))
	copy(cp, p)
	select {
	case <-c.localDone:
		return 0, net.ErrClosed
	case <-c.remoteDone:
		return 0, io.ErrClosedPipe
	case <-c.wd.wait():
		return 0, osTimeoutErr{}
	case c.tx <- cp:
		return len(p), nil
	}
}

func (c *memConn) Close() error {
	c.closeOnce.Do(func() {
		c.rd.stop()
		c.wd.stop()
		close(c.localDone)
	})
	return nil
}

func (c *memConn) LocalAddr() net.Addr                { return c.localAddr }
func (c *memConn) RemoteAddr() net.Addr               { return c.remoteAddr }
func (c *memConn) SetDeadline(t time.Time) error      { c.rd.set(t); c.wd.set(t); return nil }
func (c *memConn) SetReadDeadline(t time.Time) error  { c.rd.set(t); return nil }
func (c *memConn) SetWriteDeadline(t time.Time) error { c.wd.set(t); return nil }

type osTimeoutErr struct{}

func (osTimeoutErr) Error() string   { return "i/o timeout" }
func (osTimeoutErr) Timeout() bool   { return true }
func (osTimeoutErr) Temporary() bool { return true }

type memListener struct {
	addr      *net.TCPAddr
	acceptCh  chan net.Conn
	done      chan struct{}
	closeOnce sync.Once
	onClose   func()
}

func newMemListener(ip string, port int, onClose func()) *memListener {
	parsed := net.ParseIP(ip)
	if parsed == nil {
		parsed = net.IPv4(127, 0, 0, 1)
	}
	return &memListener{
		addr:     &net.TCPAddr{IP: parsed, Port: port},
		acceptCh: make(chan net.Conn, 64),
		done:     make(chan struct{}),
		onClose:  onClose,
	}
}

func (l *memListener) Accept() (net.Conn, error) {
	select {
	case <-l.done:
		return nil, net.ErrClosed
	case c := <-l.acceptCh:
		return c, nil
	}
}

func (l *memListener) Close() error {
	l.closeOnce.Do(func() {
		close(l.done)
		if l.onClose != nil {
			l.onClose()
		}
	})
	return nil
}

func (l *memListener) Addr() net.Addr { return l.addr }

func (l *memListener) enqueue(c net.Conn) error {
	select {
	case <-l.done:
		return net.ErrClosed
	case l.acceptCh <- c:
		return nil
	}
}

// virtNet routes all in-bubble TCP connections via memConn/memListener.
type virtNet struct {
	mu        sync.Mutex
	listeners map[string]*memListener
	blackhole map[string]bool // by addr or host
	refuse    map[string]bool // by addr
	nextPort  int
}

func newVirtNet() *virtNet {
	return &virtNet{
		listeners: make(map[string]*memListener),
		blackhole: make(map[string]bool),
		refuse:    make(map[string]bool),
		nextPort:  40000,
	}
}

func (v *virtNet) Listen(network, address string) (net.Listener, error) {
	host, portStr, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	if host == "" || host == "0.0.0.0" {
		host = "127.0.0.1"
	}
	port, _ := strconv.Atoi(portStr)
	v.mu.Lock()
	if port == 0 {
		v.nextPort++
		port = v.nextPort
	}
	key := net.JoinHostPort(host, strconv.Itoa(port))
	var ln *memListener
	ln = newMemListener(host, port, func() {
		v.mu.Lock()
		if v.listeners[key] == ln {
			delete(v.listeners, key)
		}
		v.mu.Unlock()
	})
	v.listeners[key] = ln
	v.mu.Unlock()
	return ln, nil
}

func (v *virtNet) setBlackhole(addr string, on bool) {
	v.mu.Lock()
	if on {
		v.blackhole[addr] = true
	} else {
		delete(v.blackhole, addr)
	}
	v.mu.Unlock()
}

func (v *virtNet) setRefuse(addr string, on bool) {
	v.mu.Lock()
	if on {
		v.refuse[addr] = true
	} else {
		delete(v.refuse, addr)
	}
	v.mu.Unlock()
}

func (v *virtNet) isBlackholed(addr string) bool {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.blackhole[addr] {
		return true
	}
	h, _, err := net.SplitHostPort(addr)
	return err == nil && v.blackhole[h]
}

func (v *virtNet) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	if v.isBlackholed(address) {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	v.mu.Lock()
	if v.refuse[address] {
		v.mu.Unlock()
		return nil, errors.New("connection refused")
	}
	ln := v.listeners[address]
	v.mu.Unlock()
	if ln == nil {
		return nil, fmt.Errorf("no virtual listener on %s", address)
	}
	cliAddr := &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 50000}
	bh := func() bool { return v.isBlackholed(address) }
	cliConn, srvConn := newMemPair(cliAddr, ln.Addr(), bh)
	if err := ln.enqueue(srvConn); err != nil {
		_ = cliConn.Close()
		_ = srvConn.Close()
		return nil, err
	}
	return cliConn, nil
}

func (v *virtNet) installHooks() func() {
	oldCast := castv2.DialContext
	oldSlim := slimproto.DialContext
	oldListen := stream.ListenTCP
	oldStreamDial := stream.DialContext
	oldMDNS := mdns.HTTPTransport

	tr := &http.Transport{
		DialContext:       v.DialContext,
		DisableKeepAlives: true,
	}
	castv2.DialContext = v.DialContext
	slimproto.DialContext = v.DialContext
	stream.ListenTCP = v.Listen
	stream.DialContext = v.DialContext
	mdns.HTTPTransport = tr

	return func() {
		tr.CloseIdleConnections()
		castv2.DialContext = oldCast
		slimproto.DialContext = oldSlim
		stream.ListenTCP = oldListen
		stream.DialContext = oldStreamDial
		mdns.HTTPTransport = oldMDNS
	}
}

// Cached self-signed TLS config generated once per test binary (outside synctest bubble).
var (
	stTLSOnce sync.Once
	stTLSCfg  *tls.Config
)

func synctestTLSConfig(t *testing.T) *tls.Config {
	t.Helper()
	stTLSOnce.Do(func() {
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			panic(err)
		}
		tmpl := &x509.Certificate{
			SerialNumber: big.NewInt(1),
			Subject:      pkix.Name{CommonName: "synctest-cast"},
			NotBefore:    time.Date(1999, 1, 1, 0, 0, 0, 0, time.UTC),
			NotAfter:     time.Date(2099, 1, 1, 0, 0, 0, 0, time.UTC),
			KeyUsage:     x509.KeyUsageKeyEncipherment | x509.KeyUsageDigitalSignature,
			ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
			IPAddresses:  []net.IP{net.IPv4(127, 0, 0, 1)},
		}
		der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
		if err != nil {
			panic(err)
		}
		stTLSCfg = &tls.Config{
			Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}},
		}
	})
	return stTLSCfg.Clone()
}

// ============================================================================
// 2. Simulated Chromecast (simCast) running inside synctest over virtNet
// ============================================================================

type castSoundEvent struct {
	At     time.Time
	State  string
	Volume float64
}

type castLoad struct {
	CurrentTime float64 `json:"currentTime"`
	Media       struct {
		ContentID  string  `json:"contentId"`
		StreamType string  `json:"streamType"`
		Duration   float64 `json:"duration"`
		Metadata   struct {
			Title  string `json:"title"`
			Artist string `json:"artist"`
			Images []struct {
				URL string `json:"url"`
			} `json:"images"`
		} `json:"metadata"`
	} `json:"media"`
}

type simCast struct {
	vn     *virtNet
	addr   string
	port   int
	ln     net.Listener
	tlsCfg *tls.Config

	mu          sync.Mutex
	conns       []net.Conn
	appID       string // "", DefaultMediaReceiverAppID, or "233637DE" (other app)
	transportID string
	session     int
	ownSession  int // last session created by LOAD (distinguished from other sender)
	state       string
	volume      float64
	jumpTo      float64
	log         []string
	soundLog    []castSoundEvent
	volLog      []float64
	closed      bool
	standby     bool
	lag         time.Duration // before anything the device says is heard
	last        time.Time
	jitter      func() time.Duration // on top of lag
	work        time.Duration        // before a command is carried out
	media       string               // contentId, told when it is set
	loads       []castLoad
	pos         float64   // where in the track the device was at runs, or is when it stands still
	runs        time.Time // since when the track has been running, zero when it stands still
}

func (s *simCast) positionLocked() float64 {
	if s.runs.IsZero() {
		return s.pos
	}
	return s.pos + time.Since(s.runs).Seconds()
}

// run starts or stops the clock of the track without telling anybody, like a device whose buffer runs
// empty or is filled again.
func (s *simCast) run(on bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.runLocked(on)
}

func (s *simCast) runLocked(on bool) {
	s.pos = s.positionLocked()
	s.runs = time.Time{}
	if on {
		s.runs = time.Now()
	}
}

func newSimCast(t *testing.T, vn *virtNet, initialVol float64) *simCast {
	ln, err := vn.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	s := &simCast{
		vn:     vn,
		addr:   net.JoinHostPort("127.0.0.1", strconv.Itoa(port)),
		port:   port,
		ln:     ln,
		tlsCfg: synctestTLSConfig(t),
		state:  "IDLE",
		volume: initialVol,
	}
	go s.acceptLoop()
	return s
}

func (s *simCast) close() {
	s.mu.Lock()
	s.closed = true
	s.mu.Unlock()
	_ = s.ln.Close()
	s.dropLinks()
}

func (s *simCast) acceptLoop() {
	for {
		raw, err := s.ln.Accept()
		if err != nil {
			return
		}
		tc := tls.Server(raw, s.tlsCfg)
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			_ = tc.Close()
			return
		}
		s.conns = append(s.conns, tc)
		s.mu.Unlock()
		go s.serve(tc)
	}
}

func (s *simCast) dropLinks() {
	s.mu.Lock()
	conns := s.conns
	s.conns = nil
	s.mu.Unlock()
	for _, c := range conns {
		_ = c.Close()
	}
}

func (s *simCast) setRefuse(on bool)    { s.vn.setRefuse(s.addr, on) }
func (s *simCast) setBlackhole(on bool) { s.vn.setBlackhole(s.addr, on) }

func (s *simCast) powerOff() {
	s.setRefuse(true)
	s.mu.Lock()
	s.appID = ""
	s.transportID = ""
	s.session = 0
	s.ownSession = 0
	s.state = "IDLE"
	s.mu.Unlock()
	s.dropLinks()
}

func (s *simCast) powerOn(bootVolume float64) {
	s.mu.Lock()
	s.appID = ""
	s.transportID = ""
	s.session = 0
	s.ownSession = 0
	s.state = "IDLE"
	s.volume = bootVolume
	s.mu.Unlock()
	s.setRefuse(false)
}

func (s *simCast) takeoverOtherApp(vol float64) {
	s.mu.Lock()
	s.appID = "233637DE"
	s.transportID = "other-app-1"
	s.session = 900
	s.state = "PLAYING"
	s.volume = vol
	conns := slices.Clone(s.conns)
	s.mu.Unlock()
	for _, c := range conns {
		s.sendStatus(c, 0)
	}
}

func (s *simCast) takeoverOtherSender(newTransport bool) int {
	s.mu.Lock()
	s.appID = castv2.DefaultMediaReceiverAppID
	if newTransport || s.transportID == "" {
		s.transportID = fmt.Sprintf("web-other-%d", s.session+1)
	}
	s.session += 50
	id := s.session
	s.state = "PLAYING"
	conns := slices.Clone(s.conns)
	s.mu.Unlock()
	for _, c := range conns {
		s.sendStatus(c, 0)
		s.sendMedia(c, 0, id, "PLAYING", "")
	}
	return id
}

func (s *simCast) setDeviceVolume(vol float64) {
	s.mu.Lock()
	s.volume = vol
	conns := slices.Clone(s.conns)
	s.mu.Unlock()
	for _, c := range conns {
		s.sendStatus(c, 0)
	}
}

func (s *simCast) setJumpBeforeSound(vol float64) {
	s.mu.Lock()
	s.jumpTo = vol
	s.mu.Unlock()
}

func (s *simCast) devPlaySelf() {
	s.mu.Lock()
	s.state = "PLAYING"
	s.runLocked(true)
	s.soundLog = append(s.soundLog, castSoundEvent{At: time.Now(), State: "PLAYING", Volume: s.volume})
	sess := s.session
	conns := slices.Clone(s.conns)
	s.mu.Unlock()
	for _, c := range conns {
		s.sendMedia(c, 0, sess, "PLAYING", "")
	}
}

func (s *simCast) emitIdle(reason string) {
	s.mu.Lock()
	s.state = "IDLE"
	sess := s.session
	conns := slices.Clone(s.conns)
	s.mu.Unlock()
	for _, c := range conns {
		s.sendMedia(c, 0, sess, "IDLE", reason)
	}
}

func (s *simCast) quitApp() {
	s.mu.Lock()
	s.appID = ""
	s.transportID = ""
	s.session = 0
	s.state = "IDLE"
	conns := slices.Clone(s.conns)
	s.mu.Unlock()
	for _, c := range conns {
		s.sendStatus(c, 0)
	}
}

func (s *simCast) playerState() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.state
}

func (s *simCast) currentApp() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.appID
}

func (s *simCast) currentSession() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.session
}

func (s *simCast) level() float64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.volume
}

func (s *simCast) countCmd(kind string) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := 0
	for _, c := range s.log {
		if c == kind {
			n++
		}
	}
	return n
}

func (s *simCast) cmdsSince(n int) []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if n >= len(s.log) {
		return nil
	}
	return slices.Clone(s.log[n:])
}

func (s *simCast) cmdCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.log)
}

func (s *simCast) soundsSince(since time.Time) []castSoundEvent {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out []castSoundEvent
	for _, ev := range s.soundLog {
		if !ev.At.Before(since) {
			out = append(out, ev)
		}
	}
	return out
}

func (s *simCast) volCmdsSince(n int) []float64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	if n >= len(s.volLog) {
		return nil
	}
	return slices.Clone(s.volLog[n:])
}

func (s *simCast) volCmdCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.volLog)
}

func (s *simCast) sendFrame(c net.Conn, src, ns string, v any) {
	raw, _ := json.Marshal(v)
	var frame bytes.Buffer // Several goroutines write, so a frame is written in one piece.
	_ = castv2.WriteFrame(&frame, &castv2.CastMessage{
		ProtocolVersion: castv2.ProtocolVersionCastV2_1_0,
		SourceID:        src,
		DestinationID:   "*",
		Namespace:       ns,
		PayloadType:     castv2.PayloadTypeString,
		PayloadUTF8:     string(raw),
	})
	s.mu.Lock()
	due := time.Now().Add(s.lag)
	if s.jitter != nil {
		due = due.Add(s.jitter())
	}
	if !due.After(s.last) {
		due = s.last.Add(time.Microsecond) // The frames stay in order.
	}
	if due.After(time.Now()) {
		s.last = due
		time.AfterFunc(time.Until(due), func() { _, _ = c.Write(frame.Bytes()) })
		s.mu.Unlock()
		return
	}
	s.mu.Unlock()
	_, _ = c.Write(frame.Bytes())
}

func (s *simCast) sendStatus(c net.Conn, reqID int64) {
	s.mu.Lock()
	apps := []any{}
	if s.appID != "" {
		apps = append(apps, map[string]any{
			"appId":       s.appID,
			"transportId": s.transportID,
			"sessionId":   "sess-" + s.transportID,
		})
	}
	st := map[string]any{
		"applications": apps,
		"volume":       map[string]any{"level": s.volume, "muted": false},
		"isStandBy":    s.standby,
	}
	s.mu.Unlock()
	s.sendFrame(c, castv2.DefaultReceiverID, castv2.NamespaceReceiver, map[string]any{
		"type":      "RECEIVER_STATUS",
		"requestId": reqID,
		"status":    st,
	})
}

func (s *simCast) sendMedia(c net.Conn, reqID int64, session int, state, reason string) {
	s.mu.Lock()
	tid := s.transportID
	if tid == "" {
		tid = "web-1"
	}
	position, media := s.positionLocked(), s.media
	s.mu.Unlock()
	st := map[string]any{"mediaSessionId": session, "playerState": state, "currentTime": position}
	if media != "" {
		st["media"] = map[string]any{"contentId": media}
	}
	if reason != "" {
		st["idleReason"] = reason
	}
	s.sendFrame(c, tid, castv2.NamespaceMedia, map[string]any{
		"type":      "MEDIA_STATUS",
		"requestId": reqID,
		"status":    []any{st},
	})
}

func (s *simCast) serve(c net.Conn) {
	defer func() {
		_ = c.Close()
		s.mu.Lock()
		for i, cc := range s.conns {
			if cc == c {
				s.conns = append(s.conns[:i], s.conns[i+1:]...)
				break
			}
		}
		s.mu.Unlock()
	}()
	joined := ""
	for {
		msg, err := castv2.ReadFrame(c)
		if err != nil {
			return
		}
		var env struct {
			Type      string `json:"type"`
			RequestID int64  `json:"requestId"`
			Session   int    `json:"mediaSessionId"`
			Volume    struct {
				Level float64 `json:"level"`
			} `json:"volume"`
		}
		_ = json.Unmarshal([]byte(msg.PayloadUTF8), &env)
		s.mu.Lock()
		work := s.work
		s.mu.Unlock()
		if work > 0 && msg.Namespace == castv2.NamespaceMedia {
			time.Sleep(work)
		}

		switch msg.Namespace {
		case castv2.NamespaceConnection:
			if env.Type == "CONNECT" && msg.DestinationID != castv2.DefaultReceiverID {
				joined = msg.DestinationID
			}
		case castv2.NamespaceHeartbeat:
			if env.Type == "PING" {
				s.sendFrame(c, castv2.DefaultReceiverID, msg.Namespace, map[string]any{"type": "PONG"})
			}
		case castv2.NamespaceReceiver:
			s.mu.Lock()
			if env.Type != "GET_STATUS" {
				s.log = append(s.log, env.Type)
			}
			switch env.Type {
			case "LAUNCH":
				s.appID = castv2.DefaultMediaReceiverAppID
				s.transportID = "web-1"
			case "SET_VOLUME":
				s.volume = env.Volume.Level
				s.volLog = append(s.volLog, env.Volume.Level)
			case "STOP":
				s.appID = ""
				s.transportID = ""
				s.session = 0
				s.state = "IDLE"
			}
			s.mu.Unlock()
			s.sendStatus(c, env.RequestID)
		case castv2.NamespaceMedia:
			s.mu.Lock()
			tid := s.transportID
			if joined == "" || joined != tid {
				s.mu.Unlock()
				continue
			}
			if env.Type != "GET_STATUS" {
				s.log = append(s.log, env.Type)
			}
			jump := 0.0
			if s.jumpTo > 0 && (env.Type == "LOAD" || env.Type == "PLAY") {
				s.volume, jump, s.jumpTo = s.jumpTo, s.jumpTo, 0
			}
			s.mu.Unlock()
			if jump > 0 {
				s.sendStatus(c, 0)
			}
			switch env.Type {
			case "GET_STATUS":
				s.mu.Lock()
				sess, st := s.session, s.state
				s.mu.Unlock()
				if sess == 0 || st == "IDLE" {
					s.sendFrame(c, tid, msg.Namespace, map[string]any{
						"type": "MEDIA_STATUS", "requestId": env.RequestID, "status": []any{},
					})
				} else {
					s.sendMedia(c, env.RequestID, sess, st, "")
				}
			case "LOAD":
				s.mu.Lock()
				s.session++
				s.ownSession = s.session
				s.state = "PLAYING"
				var load castLoad
				_ = json.Unmarshal([]byte(msg.PayloadUTF8), &load)
				s.loads = append(s.loads, load)
				s.pos, s.runs = load.CurrentTime, time.Now()
				sess := s.session
				s.soundLog = append(s.soundLog, castSoundEvent{At: time.Now(), State: "PLAYING", Volume: s.volume})
				s.mu.Unlock()
				s.sendMedia(c, env.RequestID, sess, "PLAYING", "")
			case "PAUSE":
				s.mu.Lock()
				s.state = "PAUSED"
				s.runLocked(false)
				sess := s.session
				s.mu.Unlock()
				s.sendMedia(c, env.RequestID, sess, "PAUSED", "")
			case "PLAY":
				s.mu.Lock()
				s.state = "PLAYING"
				s.runLocked(true)
				sess := s.session
				s.soundLog = append(s.soundLog, castSoundEvent{At: time.Now(), State: "PLAYING", Volume: s.volume})
				s.mu.Unlock()
				s.sendMedia(c, env.RequestID, sess, "PLAYING", "")
			case "STOP":
				s.mu.Lock()
				sess := env.Session
				if s.session == sess {
					s.state = "IDLE"
				}
				s.mu.Unlock()
				s.sendMedia(c, env.RequestID, sess, "IDLE", "CANCELLED")
			}
		}
	}
}

// ============================================================================
// 3. Simulated Lyrion server (simLyrion) modeling Silence.pm & sync groups
// ============================================================================

type simRoomState struct {
	mac              string
	conn             net.Conn
	mode             string // "play", "pause", "stop"
	power            bool
	volume           int
	isRadio          bool
	playlistIdx      int
	playlistLen      int
	syncGroup        []string // MACs synced with this room
	touchReadyNext   bool     // models a synced Touch already ready for next track (n_mixed_group)
	touchStartedNext bool
	events           []string
	nextTrackSent    int
}

type simLyrion struct {
	hung       chan struct{} // not nil while Lyrion hangs
	goesOn     bool          // Lyrion restarts the track when a playing room comes back as new
	alarmState string
	vn         *virtNet
	httpLn     net.Listener
	httpSrv    *http.Server
	slimLn     net.Listener
	httpPort   int
	slimPort   int
	resumeOn   bool // powerOnResume: PauseOff-ResumeOn vs PauseOff-NoneOn
	silenceOn  bool // Silence.pm guard (true on c3..c6; false on c2)
	blockRPC   bool // simulate iptables REJECT on :9000 (n_mixed_group round 2)

	mu    sync.Mutex
	rooms map[string]*simRoomState
	conns []net.Conn
}

func newSimLyrion(t *testing.T, vn *virtNet, resumeOn, silenceOn bool) *simLyrion {
	httpLn, err := vn.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	slimLn, err := vn.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	l := &simLyrion{
		vn:        vn,
		httpLn:    httpLn,
		slimLn:    slimLn,
		httpPort:  httpLn.Addr().(*net.TCPAddr).Port,
		slimPort:  slimLn.Addr().(*net.TCPAddr).Port,
		resumeOn:  resumeOn,
		silenceOn: silenceOn,
		rooms:     make(map[string]*simRoomState),
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/jsonrpc.js", l.handleRPC)
	mux.HandleFunc("/stream", l.handleStream)
	mux.HandleFunc("/radio", l.handleRadio)
	l.httpSrv = &http.Server{Handler: mux}
	go func() { _ = l.httpSrv.Serve(httpLn) }()
	go l.acceptSlim()
	return l
}

func (l *simLyrion) close() {
	_ = l.slimLn.Close()
	_ = l.httpLn.Close()
	_ = l.httpSrv.Close()
	l.mu.Lock()
	conns := l.conns
	l.conns = nil
	l.mu.Unlock()
	for _, c := range conns {
		_ = c.Close()
	}
}

// hang makes Lyrion stop answering. The kernel still accepts connections, and Lyrion does what it was
// asked to in the meantime when it wakes up.
func (l *simLyrion) hang() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.hung = make(chan struct{})
}

func (l *simLyrion) wake() {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.hung != nil {
		close(l.hung)
		l.hung = nil
	}
}

func (l *simLyrion) waitAwake() {
	l.mu.Lock()
	hung := l.hung
	l.mu.Unlock()
	if hung != nil {
		<-hung
	}
}

func (l *simLyrion) setBlockRPC(on bool) {
	l.mu.Lock()
	l.blockRPC = on
	l.mu.Unlock()
}

func (l *simLyrion) room(mac string) *simRoomState {
	l.mu.Lock()
	defer l.mu.Unlock()
	r := l.rooms[mac]
	if r == nil {
		r = &simRoomState{mac: mac, mode: "stop", power: true, volume: 20, playlistLen: 3}
		l.rooms[mac] = r
	}
	return r
}

func (l *simLyrion) handleStream(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "audio/flac")
	_, _ = w.Write(bytes.Repeat([]byte{0x55}, 64*1024))
}

func (l *simLyrion) handleRadio(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "audio/mpeg")
	_, _ = w.Write(bytes.Repeat([]byte{0xAA}, 32*1024))
}

func (l *simLyrion) handleRPC(w http.ResponseWriter, r *http.Request) {
	l.waitAwake()
	l.mu.Lock()
	blocked := l.blockRPC
	l.mu.Unlock()
	if blocked {
		http.Error(w, "blocked", http.StatusServiceUnavailable)
		return
	}
	var req struct {
		Params []any `json:"params"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)
	mac, _ := req.Params[0].(string)
	words, _ := req.Params[1].([]any)
	if len(words) == 0 {
		_, _ = io.WriteString(w, `{"result":{}}`)
		return
	}
	cmd0, _ := words[0].(string)
	if cmd0 == "status" {
		l.mu.Lock()
		rm := l.rooms[mac]
		dur := 300
		if rm != nil && rm.isRadio {
			dur = 0
		}
		l.mu.Unlock()
		if slices.Contains(words, any("alarmData:1")) { // Lyrion leaves it out otherwise.
			_, _ = fmt.Fprintf(w, `{"result":{"alarm_state":%q}}`, l.alarmState)
		} else if dur > 0 {
			_, _ = fmt.Fprintf(w, `{"result":{"playlist_loop":[{"title":"Track","duration":%d}]}}`, dur)
		} else {
			_, _ = io.WriteString(w, `{"result":{"playlist_loop":[{"title":"NRK P2","remote":1}]}}`)
		}
		return
	}
	if cmd0 == "trmcast" {
		_, _ = io.WriteString(w, `{"result":{"index":"0"}}`)
		return
	}
	raw, _ := json.Marshal(words)
	l.mu.Lock()
	rm := l.rooms[mac]
	if rm == nil {
		rm = &simRoomState{mac: mac, mode: "stop", power: true, volume: 20, playlistLen: 3}
		l.rooms[mac] = rm
	}
	rm.events = append(rm.events, "cmd "+string(raw))
	switch cmd0 {
	case "stop":
		rm.mode = "stop"
		c := rm.conn
		l.mu.Unlock()
		if c != nil {
			_ = stSendSlimFrame(c, "strm", stMakeStrmSimple('q'))
		}
		_, _ = io.WriteString(w, `{"result":{}}`)
		return
	case "pause":
		if len(words) > 1 && fmt.Sprint(words[1]) == "1" {
			rm.mode = "pause"
		} else if len(words) > 1 && fmt.Sprint(words[1]) == "0" {
			rm.mode = "play"
		}
	case "mixer":
		if len(words) >= 3 && fmt.Sprint(words[1]) == "volume" {
			if v, err := strconv.Atoi(fmt.Sprint(words[2])); err == nil {
				rm.volume = v
			}
		}
	case "time", "playlist":
		// Lyrion starts/continues the track in response to "time +0" or "playlist index +0"
		rm.mode = "play"
		rm.nextTrackSent++
		c := rm.conn
		isRadio := rm.isRadio
		port := l.httpPort
		l.mu.Unlock()
		if c != nil {
			_ = stSendSlimFrame(c, "strm", stMakeStrmSimple('q'))
			path, fmtB := "/stream", byte('f')
			if isRadio {
				path, fmtB = "/radio", byte('m')
			}
			_ = stSendSlimFrame(c, "strm", stMakeStrmStart(uint16(port), fmtB, path, '1'))
		}
		_, _ = io.WriteString(w, `{"result":{}}`)
		return
	}
	l.mu.Unlock()
	_, _ = io.WriteString(w, `{"result":{}}`)
}

func (l *simLyrion) acceptSlim() {
	for {
		c, err := l.slimLn.Accept()
		if err != nil {
			return
		}
		l.mu.Lock()
		l.conns = append(l.conns, c)
		l.mu.Unlock()
		go l.serveSlim(c)
	}
}

func (l *simLyrion) serveSlim(c net.Conn) {
	hbStop := make(chan struct{})
	defer func() {
		close(hbStop)
		_ = c.Close()
	}()
	go func() {
		tk := time.NewTicker(10 * time.Second)
		defer tk.Stop()
		for {
			select {
			case <-hbStop:
				return
			case <-tk.C:
				l.waitAwake()
				if stSendSlimFrame(c, "strm", stMakeStrmSimple('t')) != nil {
					return
				}
			}
		}
	}()
	var mac string
	var hdr [8]byte
	for {
		if _, err := io.ReadFull(c, hdr[:]); err != nil {
			return
		}
		body := make([]byte, binary.BigEndian.Uint32(hdr[4:]))
		if _, err := io.ReadFull(c, body); err != nil {
			return
		}
		op := string(hdr[:4])
		l.waitAwake()
		switch op {
		case "HELO":
			if len(body) >= 26 {
				mac = fmt.Sprintf("%02x:%02x:%02x:%02x:%02x:%02x", body[2], body[3], body[4], body[5], body[6], body[7])
				flags := binary.BigEndian.Uint16(body[24:26])
				l.mu.Lock()
				rm := l.rooms[mac]
				if rm == nil {
					rm = &simRoomState{mac: mac, mode: "stop", power: true, volume: 20, playlistLen: 3}
					l.rooms[mac] = rm
				}
				// The connections a hanging Lyrion finds when it wakes up are read in the order they came.
				if rm.conn == nil || slices.Index(l.conns, c) > slices.Index(l.conns, rm.conn) {
					rm.conn = c
				}
				rm.events = append(rm.events, fmt.Sprintf("HELO %04x", flags))
				vol := rm.volume
				goesOn := l.goesOn && flags&0x4000 == 0 && rm.mode == "play" && rm.conn == c
				l.mu.Unlock()
				if goesOn {
					l.sendPlay(mac, false, '1') // "restarting play on pseudo-reconnect" in Squeezebox.pm
				}
				// Real Lyrion sends audg (volume) to every player on HELO connect!
				_ = stSendAudg(c, vol)
			}
		case "STAT":
			if len(body) >= 4 && mac != "" {
				ev := string(body[:4])
				if ev == "STMt" {
					continue
				}
				l.onStat(mac, ev)
			}
		case "SETD":
			if mac != "" && len(body) > 1 {
				l.mu.Lock()
				l.rooms[mac].events = append(l.rooms[mac].events, "SETD "+string(body[1:]))
				l.mu.Unlock()
			}
		}
	}
}

// onStat models Lyrion's StreamingController reactions to STMd / STMu / STMn / STMs.
func (l *simLyrion) onStat(mac, ev string) {
	l.mu.Lock()
	rm := l.rooms[mac]
	if rm == nil {
		l.mu.Unlock()
		return
	}
	rm.events = append(rm.events, ev)
	var sendNextTo []*simRoomState

	switch ev {
	case "STMd", "STMn":
		// Without Silence.pm (c2), Lyrion advances to the next track even if paused!
		// With Silence.pm (c3..c6), a paused room never gets a next track.
		if rm.mode == "play" || (!l.silenceOn && rm.mode == "pause") {
			rm.playlistIdx++
			rm.mode = "play"
			rm.nextTrackSent++
			sendNextTo = append(sendNextTo, rm)
		}
	case "STMu":
		// In a mixed sync group where an ordinary Touch player is already ready for next track,
		// STMu from the Cast master causes Lyrion to advance the whole group to the next track!
		if rm.touchReadyNext && rm.mode == "play" {
			rm.touchStartedNext = true
			rm.playlistIdx++
			rm.nextTrackSent++
			sendNextTo = append(sendNextTo, rm)
		} else if !l.silenceOn && rm.mode == "pause" {
			rm.playlistIdx++
			rm.mode = "play"
			rm.nextTrackSent++
			sendNextTo = append(sendNextTo, rm)
		}
	}
	port := l.httpPort
	l.mu.Unlock()

	for _, target := range sendNextTo {
		if target.conn != nil {
			_ = stSendSlimFrame(target.conn, "strm", stMakeStrmStart(uint16(port), 'f', "/stream", '1'))
		}
	}
}

func (l *simLyrion) sendPlay(mac string, isRadio bool, autostart byte) {
	l.mu.Lock()
	rm := l.rooms[mac]
	rm.mode = "play"
	rm.power = true
	rm.isRadio = isRadio
	c := rm.conn
	port := l.httpPort
	l.mu.Unlock()
	if c == nil {
		return
	}
	_ = stSendSlimFrame(c, "strm", stMakeStrmSimple('q'))
	path, fmtB := "/stream", byte('f')
	if isRadio {
		path, fmtB = "/radio", byte('m')
	}
	_ = stSendSlimFrame(c, "strm", stMakeStrmStart(uint16(port), fmtB, path, autostart))
}

func (l *simLyrion) sendPause(mac string) {
	l.mu.Lock()
	rm := l.rooms[mac]
	rm.mode = "pause"
	c := rm.conn
	l.mu.Unlock()
	if c != nil {
		_ = stSendSlimFrame(c, "strm", stMakeStrmSimple('p'))
	}
}

func (l *simLyrion) sendSyncAdjustPause(mac string, ms uint32) {
	l.mu.Lock()
	c := l.rooms[mac].conn
	l.mu.Unlock()
	if c != nil {
		p := stMakeStrmSimple('p')
		binary.BigEndian.PutUint32(p[14:18], ms)
		_ = stSendSlimFrame(c, "strm", p)
	}
}

func (l *simLyrion) sendUnpause(mac string) {
	l.mu.Lock()
	rm := l.rooms[mac]
	rm.mode = "play"
	c := rm.conn
	l.mu.Unlock()
	if c != nil {
		_ = stSendSlimFrame(c, "strm", stMakeStrmSimple('u'))
	}
}

func (l *simLyrion) sendStop(mac string) {
	l.mu.Lock()
	rm := l.rooms[mac]
	rm.mode = "stop"
	c := rm.conn
	l.mu.Unlock()
	if c != nil {
		_ = stSendSlimFrame(c, "strm", stMakeStrmSimple('q'))
	}
}

func (l *simLyrion) sendPowerOff(mac string) {
	l.mu.Lock()
	rm := l.rooms[mac]
	rm.power = false
	if rm.mode == "play" {
		rm.mode = "pause"
	}
	c := rm.conn
	l.mu.Unlock()
	if c != nil {
		_ = stSendSlimFrame(c, "strm", stMakeStrmSimple('p'))
		_ = stSendSlimFrame(c, "aude", []byte{0, 0})
	}
}

func (l *simLyrion) sendVolume(mac string, v int) {
	l.mu.Lock()
	rm := l.rooms[mac]
	rm.volume = v
	c := rm.conn
	l.mu.Unlock()
	if c != nil {
		_ = stSendAudg(c, v)
	}
}

func (l *simLyrion) roomVolume(mac string) int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.rooms[mac].volume
}

func (l *simLyrion) roomMode(mac string) string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.rooms[mac].mode
}

func (l *simLyrion) roomEvents(mac string) string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return strings.Join(l.rooms[mac].events, ", ")
}

func (l *simLyrion) roomHasEvent(mac, ev string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return slices.Contains(l.rooms[mac].events, ev)
}

func (l *simLyrion) dropSlimLinks() {
	l.mu.Lock()
	conns := l.conns
	l.conns = nil
	l.mu.Unlock()
	for _, c := range conns {
		_ = c.Close()
	}
}

// ============================================================================
// 4. SlimProto frame helpers (version-independent across c2..c6)
// ============================================================================

func stSendSlimFrame(c net.Conn, op string, payload []byte) error {
	frameLen := 4 + len(payload)
	buf := make([]byte, 2+frameLen)
	binary.BigEndian.PutUint16(buf[0:2], uint16(frameLen))
	copy(buf[2:6], op)
	copy(buf[6:], payload)
	_, err := c.Write(buf)
	return err
}

func stMakeStrmSimple(cmd byte) []byte {
	p := make([]byte, 24)
	p[0] = cmd
	return p
}

func stMakeStrmStart(httpPort uint16, format byte, path string, autostart byte) []byte {
	req := fmt.Sprintf("GET %s HTTP/1.0\r\nHost: 127.0.0.1:%d\r\n\r\n", path, httpPort)
	p := make([]byte, 24+len(req))
	p[0] = 's'
	p[1] = autostart
	p[2] = format
	binary.BigEndian.PutUint16(p[18:20], httpPort)
	copy(p[20:24], net.IPv4(127, 0, 0, 1).To4())
	copy(p[24:], req)
	return p
}

func stSendAudg(c net.Conn, v int) error {
	if v < 0 {
		v = 0
	}
	if v > 100 {
		v = 100
	}
	g := uint32(lyrionGain(v))
	coarse := lyrionOldGain[v]
	p := make([]byte, 18)
	binary.BigEndian.PutUint32(p[0:4], coarse)
	binary.BigEndian.PutUint32(p[4:8], coarse)
	p[8] = 1 // adjust
	p[9] = 255
	binary.BigEndian.PutUint32(p[10:14], g)
	binary.BigEndian.PutUint32(p[14:18], g)
	return stSendSlimFrame(c, "audg", p)
}

// ============================================================================
// 5. Harness helper: multi-room synctest rig
// ============================================================================

type syncRig struct {
	vn    *virtNet
	lms   *simLyrion
	proxy *stream.Proxy
	cfg   *config.Config
	rooms []*syncRoom
}

type syncRoom struct {
	id     int
	mac    string
	vol    int
	cast   *simCast
	player *Player
}

func newSyncRig(t *testing.T, numRooms int, resumeOn bool) (*syncRig, func()) {
	t.Helper()
	vn := newVirtNet()
	restoreHooks := vn.installHooks()
	// Detect whether we are running on c2 (no Silence.pm) vs c3..c6 (has Silence.pm).
	silenceOn := config.Version != "0.2.2.c2"
	lms := newSimLyrion(t, vn, resumeOn, silenceOn)
	proxy, err := stream.NewProxy("127.0.0.1", 0)
	if err != nil {
		restoreHooks()
		lms.close()
		t.Fatal(err)
	}
	cfg := config.Default()
	cfg.BindIP = "127.0.0.1"
	cfg.LMSHost = "127.0.0.1"
	cfg.LMSSlimprotoPort = lms.slimPort
	cfg.LMSHTTPPort = lms.httpPort
	cfg.StartDebounceMs = 100

	vols := []int{20, 25, 30, 35, 40}
	rig := &syncRig{vn: vn, lms: lms, proxy: proxy, cfg: cfg}
	var transports []*http.Transport

	for i := 0; i < numRooms; i++ {
		mac := fmt.Sprintf("cc:cc:00:00:00:%02x", i+1)
		vol := vols[i%len(vols)]
		cast := newSimCast(t, vn, float64(vol)/100.0)
		dev := config.DeviceConfig{
			UDN:     fmt.Sprintf("udn-%d", i+1),
			Name:    fmt.Sprintf("Rom%d", i+1),
			MAC:     mac,
			Enabled: true,
		}
		cfg.Devices = append(cfg.Devices, dev)
		lms.room(mac).volume = vol
		p, err := NewPlayer(cfg, dev, proxy)
		if err != nil {
			t.Fatal(err)
		}
		tr := &http.Transport{DialContext: vn.DialContext, DisableKeepAlives: true}
		transports = append(transports, tr)
		p.httpCli = &http.Client{Timeout: 3 * time.Second, Transport: tr}
		p.UpdateEndpoint("127.0.0.1", cast.port, mdns.HealthResult{HealthState: "ready"})
		p.Start(context.Background())
		rig.rooms = append(rig.rooms, &syncRoom{id: i + 1, mac: mac, vol: vol, cast: cast, player: p})
	}

	// Wait for all players to register over SlimProto (uses fake clock!)
	rig.waitFor(t, "slimproto connect", 5*time.Second, func() bool {
		for _, r := range rig.rooms {
			if !lms.roomHasEvent(r.mac, "SETD "+fmt.Sprintf("Rom%d", r.id)) {
				return false
			}
		}
		return true
	})

	cleanup := func() {
		for _, r := range rig.rooms {
			r.player.Stop()
		}
		for _, tr := range transports {
			tr.CloseIdleConnections()
		}
		_ = proxy.Close()
		for _, r := range rig.rooms {
			r.cast.close()
		}
		lms.close()
		restoreHooks()
		synctest.Wait()
	}
	return rig, cleanup
}

func (rig *syncRig) waitFor(t *testing.T, what string, limit time.Duration, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(limit)
	for time.Now().Before(deadline) {
		synctest.Wait()
		if cond() {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	synctest.Wait()
	if !cond() {
		t.Fatalf("synctest timed out waiting for: %s", what)
	}
}

func (rig *syncRig) restartBridge(t *testing.T, r *syncRoom) {
	t.Helper()
	r.player.Stop()
	synctest.Wait()
	dev := rig.cfg.Devices[r.id-1]
	p, err := NewPlayer(rig.cfg, dev, rig.proxy)
	if err != nil {
		t.Fatal(err)
	}
	tr := &http.Transport{DialContext: rig.vn.DialContext, DisableKeepAlives: true}
	p.httpCli = &http.Client{Timeout: 3 * time.Second, Transport: tr}
	p.UpdateEndpoint("127.0.0.1", r.cast.port, mdns.HealthResult{HealthState: "ready"})
	p.Start(context.Background())
	r.player = p
	rig.waitFor(t, "bridge reconnect", 5*time.Second, func() bool {
		return p.slim.IsConnected()
	})
}

// setupFiveRooms puts rooms in the exact 5-room state of suite.py:
// Room 1 & 2: paused, Room 3: playing, Room 4: powered off (paused+aude 0,0), Room 5: stopped.
func (rig *syncRig) setupFiveRooms(t *testing.T) {
	t.Helper()
	for _, r := range rig.rooms {
		rig.lms.sendPlay(r.mac, false, '1')
	}
	rig.waitFor(t, "5 rooms playing", 8*time.Second, func() bool {
		for _, r := range rig.rooms {
			if r.cast.playerState() != "PLAYING" {
				return false
			}
		}
		return true
	})
	time.Sleep(2 * time.Second)
	rig.lms.sendPause(rig.rooms[0].mac)
	rig.lms.sendPause(rig.rooms[1].mac)
	rig.lms.sendPowerOff(rig.rooms[3].mac)
	rig.lms.sendStop(rig.rooms[4].mac)
	rig.waitFor(t, "5 rooms settled", 8*time.Second, func() bool {
		return rig.rooms[0].cast.playerState() == "PAUSED" &&
			rig.rooms[1].cast.playerState() == "PAUSED" &&
			rig.rooms[2].cast.playerState() == "PLAYING" &&
			rig.rooms[4].cast.playerState() == "IDLE"
	})
	time.Sleep(3 * time.Second)
}

func (rig *syncRig) assertSilentRooms(t *testing.T, since time.Time, roomIndices ...int) {
	t.Helper()
	for _, idx := range roomIndices {
		r := rig.rooms[idx]
		if evs := r.cast.soundsSince(since); len(evs) > 0 {
			t.Fatalf("Rom%d (mac=%s) spilte uønsket lyd etter %v: %+v (Lyrion=%s)", r.id, r.mac, since, evs, rig.lms.roomEvents(r.mac))
		}
		if r.cast.playerState() == "PLAYING" {
			t.Fatalf("Rom%d står fortsatt som PLAYING", r.id)
		}
		if gotVol := rig.lms.roomVolume(r.mac); gotVol != r.vol {
			t.Fatalf("Rom%d Lyrion-volum endret seg fra %d til %d", r.id, r.vol, gotVol)
		}
	}
}
