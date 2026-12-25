package stream

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	// Retain the first 2 MiB from byte 0 so Chromecast probe-GET + play-GET (or Range: bytes=0-)
	// can always replay from byte 0 without 410 Gone or re-opening Lyrion.
	headCacheLimit = 2 * 1024 * 1024
	// Ring buffer for everything beyond headCacheLimit. When it is full, Write blocks, which makes
	// TCP slow Lyrion down to the speed of the Chromecast.
	tailWindowLimit = 3 * 1024 * 1024
	// Bytes kept behind the reader, so that a dropped HTTP connection can continue with a Range GET.
	// Must cover sendQueue (Linux doubles it) and what the device had received but not used.
	resumeKeep = 1024 * 1024
	sendQueue  = 128 * 1024
	// A reader that has not asked for data for this long no longer holds back the others.
	staleReaderAfter = 10 * time.Second
)

var (
	errFellBehind    = errors.New("stream reader fell behind buffer window")
	errSessionClosed = errors.New("stream session closed")
)

// Tests with an artificial clock replace these.
var (
	DialContext = (&net.Dialer{Timeout: 8 * time.Second}).DialContext
	ListenTCP   = net.Listen
)

type PCMFormat struct {
	SampleSize byte // '0'=8, '1'=16, '2'=24, '3'=32
	SampleRate byte // SlimProto rate code
	Channels   byte // '1'=mono, '2'=stereo
	Endianness byte // '0'=big, '1'=little
}

type SessionSpec struct {
	PlayerKey      string
	AdvertiseIP    string // Local IP to place in stream URL (empty -> proxy bindIP)
	UpstreamHost   string
	UpstreamPort   int
	UseTLS         bool
	RawHTTPRequest string
	FormatByte     byte // 'f', 'm', 'a', 'o', 'p'
	PCM            PCMFormat
	OnHeaders      func(rawHeaders []byte)
	OnMetadata     func(block []byte) // Shoutcast/ICY metadata, such as StreamTitle='...';
	OnBytesRead    func(n int64)
	OnUpstreamEOF  func(err error)
}

// replayBuffer supports multiple sequential or concurrent HTTP GET readers on the same stream URL.
// Closing reader #1 (e.g. a Chromecast header probe GET) NEVER cancels the upstream Lyrion reader.
//
// Bytes [0, headCacheLimit) are kept for the whole session. Later bytes live in a ring buffer that
// holds [tailOff, total). A byte is only overwritten once the active readers have passed it; until
// then Write blocks. Nothing is dropped while there is no reader at all.
type replayBuffer struct {
	mu      sync.Mutex
	cond    *sync.Cond
	head    []byte
	ring    []byte
	tailOff int64
	total   int64
	eof     bool
	err     error
	closed  bool
	readers map[*bufferReader]struct{}
}

// bufferReader is one HTTP GET. Its position decides how much the writer may overwrite.
type bufferReader struct {
	rb       *replayBuffer
	pos      int64
	lastRead time.Time
	waiting  bool
}

func newReplayBuffer() *replayBuffer {
	rb := &replayBuffer{
		tailOff: headCacheLimit,
		readers: make(map[*bufferReader]struct{}),
	}
	rb.cond = sync.NewCond(&rb.mu)
	return rb
}

// keepFrom returns the lowest offset that must stay in the ring. Caller holds rb.mu.
func (rb *replayBuffer) keepFrom() int64 {
	if len(rb.readers) == 0 {
		return rb.tailOff
	}
	lowest := func(onlyActive bool) (int64, bool) {
		var low int64
		found := false
		for r := range rb.readers {
			if onlyActive && !r.waiting && time.Since(r.lastRead) > staleReaderAfter {
				continue
			}
			if !found || r.pos < low {
				low = r.pos
				found = true
			}
		}
		return low, found
	}
	low, ok := lowest(true)
	if !ok {
		// Nobody is reading right now (e.g. pause), so holding back costs nothing.
		low, _ = lowest(false)
	}
	return low - resumeKeep
}

// Write stores p and blocks while the ring is full of bytes the readers still need.
func (rb *replayBuffer) Write(p []byte) error {
	rb.mu.Lock()
	defer rb.mu.Unlock()
	for len(p) > 0 {
		if rb.closed {
			return context.Canceled
		}
		if len(rb.head) < headCacheLimit {
			n := min(len(p), headCacheLimit-len(rb.head))
			rb.head = append(rb.head, p[:n]...)
			rb.total += int64(n)
			p = p[n:]
			rb.cond.Broadcast()
			continue
		}
		if rb.ring == nil {
			rb.ring = make([]byte, tailWindowLimit)
		}
		free := int64(len(rb.ring)) - (rb.total - rb.tailOff)
		if need := int64(len(p)) - free; need > 0 {
			if drop := min(need, rb.keepFrom()-rb.tailOff); drop > 0 {
				rb.tailOff += drop
				free += drop
			}
		}
		if free == 0 {
			// Wake up now and then: a silent reader turns stale without any event.
			t := time.AfterFunc(time.Second, rb.wake)
			rb.cond.Wait()
			t.Stop()
			continue
		}
		at := rb.total % int64(len(rb.ring))
		n := copy(rb.ring[at:], p[:min(int64(len(p)), free)])
		rb.total += int64(n)
		p = p[n:]
		rb.cond.Broadcast()
	}
	return nil
}

func (rb *replayBuffer) wake() {
	rb.mu.Lock()
	rb.cond.Broadcast()
	rb.mu.Unlock()
}

func (rb *replayBuffer) Finish(err error) {
	rb.mu.Lock()
	rb.eof = true
	rb.err = err
	rb.cond.Broadcast()
	rb.mu.Unlock()
}

func (rb *replayBuffer) Close() {
	rb.mu.Lock()
	rb.closed = true
	rb.cond.Broadcast()
	rb.mu.Unlock()
}

// extent returns the number of bytes received so far and whether that is the whole stream.
func (rb *replayBuffer) extent() (total int64, complete bool) {
	rb.mu.Lock()
	defer rb.mu.Unlock()
	return rb.total, rb.eof && rb.err == nil
}

func (rb *replayBuffer) newReader(offset int64) *bufferReader {
	r := &bufferReader{rb: rb, pos: offset, lastRead: time.Now()}
	rb.mu.Lock()
	rb.readers[r] = struct{}{}
	rb.mu.Unlock()
	return r
}

func (r *bufferReader) Close() {
	r.rb.mu.Lock()
	delete(r.rb.readers, r)
	r.rb.cond.Broadcast()
	r.rb.mu.Unlock()
}

// Read copies the next bytes into dst, waiting for Lyrion when necessary.
func (r *bufferReader) Read(ctx context.Context, dst []byte) (int, error) {
	rb := r.rb
	stop := context.AfterFunc(ctx, rb.wake)
	defer stop()

	rb.mu.Lock()
	defer rb.mu.Unlock()
	for {
		r.lastRead = time.Now()
		n := 0
		switch {
		case ctx.Err() != nil:
			return 0, ctx.Err()
		case rb.closed:
			return 0, errSessionClosed
		case r.pos < int64(len(rb.head)):
			n = copy(dst, rb.head[r.pos:])
		case r.pos < rb.tailOff && r.pos < rb.total:
			return 0, errFellBehind
		case r.pos < rb.total:
			at := r.pos % int64(len(rb.ring))
			n = copy(dst[:min(int64(len(dst)), rb.total-r.pos)], rb.ring[at:])
		case rb.eof:
			if rb.err != nil {
				return 0, rb.err
			}
			return 0, io.EOF
		}
		if n > 0 {
			r.pos += int64(n)
			rb.cond.Broadcast()
			return n, nil
		}
		r.waiting = true
		rb.cond.Wait()
		r.waiting = false
	}
}

type activeSession struct {
	token       string
	playerKey   string
	contentType string
	ext         string
	ctx         context.Context
	cancel      context.CancelFunc
	buf         *replayBuffer
}

type picture struct {
	path string
	jpeg []byte
}

// Proxy exposes a single fixed HTTP port for all Cast players, eliminating random
// ephemeral ports and supporting multi-GET / probe-GET playback.
type Proxy struct {
	bindIP   string
	port     int
	listener net.Listener
	server   *http.Server

	mu       sync.Mutex
	sessions map[string]*activeSession
	byPlayer map[string]*activeSession
	pictures map[string][2]picture // per screen, newest first
}

func NewProxy(bindIP string, port int) (*Proxy, error) {
	listenHost := bindIP
	if listenHost == "" {
		listenHost = "0.0.0.0"
	}
	addr := net.JoinHostPort(listenHost, fmt.Sprintf("%d", port))
	ln, err := ListenTCP("tcp", addr)
	if err != nil {
		return nil, fmt.Errorf("stream proxy listen %s: %w", addr, err)
	}
	actualPort := ln.Addr().(*net.TCPAddr).Port
	p := &Proxy{
		bindIP:   bindIP,
		port:     actualPort,
		listener: ln,
		sessions: make(map[string]*activeSession),
		byPlayer: make(map[string]*activeSession),
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		_, _ = w.Write([]byte("ok\n"))
	})
	mux.HandleFunc("/stream/", p.handleStream)
	mux.HandleFunc("/picture/", p.handlePicture)
	p.server = &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
		ConnContext: func(ctx context.Context, c net.Conn) context.Context {
			// Without a limit Linux may queue several MB, which are lost with a broken connection.
			if tc, ok := c.(*net.TCPConn); ok {
				_ = tc.SetWriteBuffer(sendQueue)
			}
			return ctx
		},
	}
	go func() {
		_ = p.server.Serve(ln)
	}()
	return p, nil
}

// SetPicture makes a JPEG available for the screen with this key and returns its path. The path is new
// every time, so that no screen shows an old picture from its cache. The previous picture is kept
// for a screen that is still fetching it.
func (p *Proxy) SetPicture(key string, jpeg []byte) string {
	id := make([]byte, 12)
	_, _ = rand.Read(id)
	pic := picture{path: "/picture/" + hex.EncodeToString(id) + ".jpg", jpeg: jpeg}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.pictures == nil {
		p.pictures = make(map[string][2]picture)
	}
	p.pictures[key] = [2]picture{pic, p.pictures[key][0]}
	return pic.path
}

func (p *Proxy) handlePicture(w http.ResponseWriter, r *http.Request) {
	var jpeg []byte
	p.mu.Lock()
	for _, pics := range p.pictures {
		for _, pic := range pics {
			if pic.path == r.URL.Path {
				jpeg = pic.jpeg
			}
		}
	}
	p.mu.Unlock()
	if jpeg == nil {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Header().Set("Content-Type", "image/jpeg")
	http.ServeContent(w, r, "", time.Time{}, bytes.NewReader(jpeg))
}

func (p *Proxy) Port() int {
	return p.port
}

func (p *Proxy) Close() error {
	p.mu.Lock()
	for _, s := range p.sessions {
		s.cancel()
		s.buf.Close()
	}
	p.sessions = make(map[string]*activeSession)
	p.byPlayer = make(map[string]*activeSession)
	p.mu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	return p.server.Shutdown(ctx)
}

func (p *Proxy) CancelPlayer(playerKey string) {
	p.mu.Lock()
	old := p.byPlayer[playerKey]
	if old != nil {
		delete(p.byPlayer, playerKey)
		delete(p.sessions, old.token)
	}
	p.mu.Unlock()
	if old != nil {
		old.cancel()
		old.buf.Close()
	}
}

func FormatInfo(formatByte byte) (contentType, ext string) {
	switch formatByte {
	case 'f':
		return "audio/flac", "flac"
	case 'm':
		return "audio/mpeg", "mp3"
	case 'a':
		return "audio/aac", "aac"
	case 'o':
		return "audio/ogg", "ogg"
	case 'p':
		return "audio/wav", "wav"
	default:
		return "audio/mpeg", "mp3"
	}
}

func randomToken() string {
	var b [8]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

// StartSession connects upstream (Lyrion or remote HTTP/HTTPS server), parses headers,
// strips any ICY metadata framing, wraps raw PCM in a WAV header if needed, and feeds
// a multi-reader replayBuffer so Chromecast probe-GET + play-GET both get 200 OK.
func (p *Proxy) StartSession(ctx context.Context, spec SessionSpec) (streamURL, contentType string, cancel context.CancelFunc, err error) {
	p.CancelPlayer(spec.PlayerKey)

	ct, ext := FormatInfo(spec.FormatByte)
	sessCtx, sessCancel := context.WithCancel(ctx)

	upConn, err := dialUpstream(sessCtx, spec.UpstreamHost, spec.UpstreamPort, spec.UseTLS)
	if err != nil {
		sessCancel()
		return "", "", nil, err
	}
	// A cancelled start must not hang in the header phase below.
	context.AfterFunc(sessCtx, func() { _ = upConn.Close() })

	reqStr := sanitizeUpstreamRequest(spec.RawHTTPRequest)
	_ = upConn.SetWriteDeadline(time.Now().Add(8 * time.Second))
	if _, err := io.WriteString(upConn, reqStr); err != nil {
		_ = upConn.Close()
		sessCancel()
		return "", "", nil, fmt.Errorf("write upstream request: %w", err)
	}
	_ = upConn.SetWriteDeadline(time.Time{})

	br := bufio.NewReaderSize(upConn, 64*1024)
	_ = upConn.SetReadDeadline(time.Now().Add(12 * time.Second))
	rawHdr, hdrMap, err := readRawHTTPHeaders(br)
	if err != nil {
		_ = upConn.Close()
		sessCancel()
		return "", "", nil, fmt.Errorf("read upstream headers: %w", err)
	}
	_ = upConn.SetReadDeadline(time.Time{})

	if spec.OnHeaders != nil {
		spec.OnHeaders(rawHdr)
	}

	if upCT := strings.ToLower(hdrMap["content-type"]); upCT != "" && spec.FormatByte != 'p' {
		if semi := strings.IndexByte(upCT, ';'); semi >= 0 {
			upCT = strings.TrimSpace(upCT[:semi])
		}
		if strings.HasPrefix(upCT, "audio/") {
			ct = upCT
		}
	}

	icyMetaInt := 0
	if v := hdrMap["icy-metaint"]; v != "" {
		if n, perr := strconv.Atoi(strings.TrimSpace(v)); perr == nil && n > 0 {
			icyMetaInt = n
		}
	}

	rb := newReplayBuffer()
	token := randomToken()
	sess := &activeSession{
		token:       token,
		playerKey:   spec.PlayerKey,
		contentType: ct,
		ext:         ext,
		ctx:         sessCtx,
		cancel:      sessCancel,
		buf:         rb,
	}

	p.mu.Lock()
	if sessCtx.Err() != nil {
		p.mu.Unlock()
		return "", "", nil, sessCtx.Err()
	}
	p.sessions[token] = sess
	p.byPlayer[spec.PlayerKey] = sess
	p.mu.Unlock()

	go func() {
		defer func() {
			_ = upConn.Close()
		}()

		context.AfterFunc(sessCtx, rb.Close)

		if spec.FormatByte == 'p' {
			wavHdr := BuildWAVHeader(spec.PCM)
			if err := rb.Write(wavHdr); err != nil {
				return
			}
		}

		var src io.Reader = br
		if icyMetaInt > 0 {
			src = NewICYStripper(br, icyMetaInt, spec.OnMetadata)
		}

		buf := make([]byte, 32*1024)
		var total int64
		for {
			n, rerr := src.Read(buf)
			if n > 0 {
				chunk := buf[:n]
				if spec.FormatByte == 'p' && spec.PCM.Endianness == '0' && spec.PCM.SampleSize == '1' {
					swap16(chunk)
				}
				total += int64(n)
				if spec.OnBytesRead != nil {
					spec.OnBytesRead(total)
				}
				if werr := rb.Write(chunk); werr != nil {
					return
				}
			}
			if rerr != nil {
				if sessCtx.Err() != nil {
					return // Stopped by us: not an upstream end that Lyrion should hear about.
				}
				if errors.Is(rerr, io.EOF) {
					rb.Finish(nil)
					if spec.OnUpstreamEOF != nil {
						spec.OnUpstreamEOF(nil)
					}
				} else {
					rb.Finish(rerr)
					if spec.OnUpstreamEOF != nil {
						spec.OnUpstreamEOF(rerr)
					}
				}
				return
			}
		}
	}()

	host := spec.AdvertiseIP
	if host == "" {
		host = p.bindIP
	}
	if host == "" || host == "0.0.0.0" {
		host = "127.0.0.1"
	}
	streamURL = fmt.Sprintf("http://%s:%d/stream/%s/%s.%s", host, p.port, spec.PlayerKey, token, ext)
	return streamURL, ct, sessCancel, nil
}

func (p *Proxy) handleStream(w http.ResponseWriter, r *http.Request) {
	// Path: /stream/<playerKey>/<token>.<ext>
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/stream/"), "/")
	if len(parts) != 2 {
		http.NotFound(w, r)
		return
	}
	file := parts[1]
	token := file
	if dot := strings.IndexByte(file, '.'); dot >= 0 {
		token = file[:dot]
	}

	p.mu.Lock()
	sess := p.sessions[token]
	p.mu.Unlock()
	if sess == nil {
		http.NotFound(w, r)
		return
	}

	if r.Method == http.MethodHead {
		w.Header().Set("Content-Type", sess.contentType)
		w.Header().Set("Accept-Ranges", "bytes")
		w.WriteHeader(http.StatusOK)
		return
	}

	var offset int64
	if rng := strings.TrimSpace(r.Header.Get("Range")); strings.HasPrefix(rng, "bytes=") {
		spec := strings.TrimPrefix(rng, "bytes=")
		if dash := strings.IndexByte(spec, '-'); dash > 0 {
			if n, err := strconv.ParseInt(spec[:dash], 10, 64); err == nil && n >= 0 {
				offset = n
			}
		}
	}

	reader := sess.buf.newReader(offset)
	defer reader.Close()

	// Unblock a pending Write to a frozen device when the session ends.
	rc := http.NewResponseController(w)
	stop := context.AfterFunc(sess.ctx, func() { _ = rc.SetWriteDeadline(time.Now()) })
	defer stop()

	buf := make([]byte, 32*1024)
	n, err := reader.Read(r.Context(), buf)
	if offset > 0 && n == 0 {
		// Not in the buffer any more, or past the end.
		w.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
		return
	}

	w.Header().Set("Content-Type", sess.contentType)
	w.Header().Set("Cache-Control", "no-cache, no-store")
	w.Header().Set("Accept-Ranges", "bytes")
	limit := int64(-1)
	if offset > 0 {
		// The total length is unknown until Lyrion is done, so answer with what is buffered now.
		total, complete := sess.buf.extent()
		size := "*"
		if complete {
			size = strconv.FormatInt(total, 10)
		}
		limit = total - offset
		w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%s", offset, total-1, size))
		w.Header().Set("Content-Length", strconv.FormatInt(limit, 10))
		w.WriteHeader(http.StatusPartialContent)
	} else {
		w.WriteHeader(http.StatusOK)
	}

	for {
		if n > 0 {
			if limit >= 0 && int64(n) > limit {
				n = int(limit)
			}
			if _, werr := w.Write(buf[:n]); werr != nil {
				// Client closed this HTTP GET (e.g. Chromecast probe); keep upstream session alive!
				return
			}
			_ = rc.Flush()
			if limit >= 0 {
				if limit -= int64(n); limit == 0 {
					return
				}
			}
		}
		if errors.Is(err, errFellBehind) || errors.Is(err, errSessionClosed) {
			// Break the connection. A normal end would look like the end of the track.
			panic(http.ErrAbortHandler)
		}
		if err != nil {
			return
		}
		n, err = reader.Read(r.Context(), buf)
	}
}

func dialUpstream(ctx context.Context, host string, port int, useTLS bool) (net.Conn, error) {
	addr := net.JoinHostPort(host, strconv.Itoa(port))
	conn, err := DialContext(ctx, "tcp", addr)
	if err != nil {
		return nil, fmt.Errorf("dial upstream %s: %w", addr, err)
	}
	if !useTLS {
		return conn, nil
	}
	tconn := tls.Client(conn, &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12})
	if err := tconn.HandshakeContext(ctx); err != nil {
		_ = conn.Close()
		return nil, fmt.Errorf("tls upstream %s: %w", addr, err)
	}
	return tconn, nil
}

// sanitizeUpstreamRequest makes sure that the request from Lyrion has CRLF line ends and an empty
// last line. "Icy-Metadata: 1" is passed on: that is how Lyrion gets the titles of a radio station.
func sanitizeUpstreamRequest(raw string) string {
	res := strings.ReplaceAll(strings.ReplaceAll(raw, "\r\n", "\n"), "\n", "\r\n")
	if !strings.HasSuffix(res, "\r\n\r\n") {
		res = strings.TrimRight(res, "\r\n") + "\r\n\r\n"
	}
	return res
}

func readRawHTTPHeaders(br *bufio.Reader) ([]byte, map[string]string, error) {
	var raw []byte
	hdrs := make(map[string]string)
	first := true
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			return nil, nil, err
		}
		raw = append(raw, line...)
		trimmed := strings.TrimRight(line, "\r\n")
		if trimmed == "" {
			break
		}
		if !first {
			if idx := strings.IndexByte(trimmed, ':'); idx > 0 {
				k := strings.ToLower(strings.TrimSpace(trimmed[:idx]))
				v := strings.TrimSpace(trimmed[idx+1:])
				hdrs[k] = v
			}
		}
		first = false
		if len(raw) > 32*1024 {
			return nil, nil, errors.New("upstream HTTP headers too large")
		}
	}
	return raw, hdrs, nil
}

// ICYStripper removes inline Shoutcast/ICY metadata blocks so Chromecast decoders stay clean.
// The blocks are handed to onMeta, because only the player sees the titles of a radio station.
type ICYStripper struct {
	r       io.Reader
	metaInt int
	rem     int
	onMeta  func(block []byte)
}

func NewICYStripper(r io.Reader, metaInt int, onMeta func(block []byte)) *ICYStripper {
	return &ICYStripper{r: r, metaInt: metaInt, rem: metaInt, onMeta: onMeta}
}

func (s *ICYStripper) Read(p []byte) (int, error) {
	if s.metaInt <= 0 {
		return s.r.Read(p)
	}
	if s.rem == 0 {
		var lb [1]byte
		if _, err := io.ReadFull(s.r, lb[:]); err != nil {
			return 0, err
		}
		metaLen := int(lb[0]) * 16
		if metaLen > 0 {
			block := make([]byte, metaLen)
			if _, err := io.ReadFull(s.r, block); err != nil {
				return 0, err
			}
			if block = bytes.TrimRight(block, "\x00"); len(block) > 0 && s.onMeta != nil {
				s.onMeta(block)
			}
		}
		s.rem = s.metaInt
	}
	maxRead := len(p)
	if maxRead > s.rem {
		maxRead = s.rem
	}
	n, err := s.r.Read(p[:maxRead])
	s.rem -= n
	return n, err
}

func BuildWAVHeader(pcm PCMFormat) []byte {
	rateMap := map[byte]uint32{
		'0': 11025, '1': 22050, '2': 32000, '3': 44100, '4': 48000,
		'5': 8000, '6': 12000, '7': 16000, '8': 24000, '9': 96000, ':': 88200,
	}
	sr := rateMap[pcm.SampleRate]
	if sr == 0 {
		sr = 44100
	}
	bitsMap := map[byte]uint16{'0': 8, '1': 16, '2': 24, '3': 32}
	bits := bitsMap[pcm.SampleSize]
	if bits == 0 {
		bits = 16
	}
	ch := uint16(2)
	if pcm.Channels == '1' {
		ch = 1
	}
	blockAlign := ch * (bits / 8)
	byteRate := sr * uint32(blockAlign)

	hdr := make([]byte, 44)
	copy(hdr[0:4], "RIFF")
	binary.LittleEndian.PutUint32(hdr[4:8], 0x7FFFFFFF)
	copy(hdr[8:12], "WAVE")
	copy(hdr[12:16], "fmt ")
	binary.LittleEndian.PutUint32(hdr[16:20], 16)
	binary.LittleEndian.PutUint16(hdr[20:22], 1) // PCM
	binary.LittleEndian.PutUint16(hdr[22:24], ch)
	binary.LittleEndian.PutUint32(hdr[24:28], sr)
	binary.LittleEndian.PutUint32(hdr[28:32], byteRate)
	binary.LittleEndian.PutUint16(hdr[32:34], blockAlign)
	binary.LittleEndian.PutUint16(hdr[34:36], bits)
	copy(hdr[36:40], "data")
	binary.LittleEndian.PutUint32(hdr[40:44], 0x7FFFFFD8)
	return hdr
}

func swap16(b []byte) {
	for i := 0; i+1 < len(b); i += 2 {
		b[i], b[i+1] = b[i+1], b[i]
	}
}
