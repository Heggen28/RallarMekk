package castv2

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

var (
	ErrNoActiveMediaSession = errors.New("castv2: no active media session on receiver")
	ErrLoadFailed           = errors.New("castv2: device refused to load the media")
	ErrLoadCancelled        = errors.New("castv2: load was cancelled on the device")
)

const (
	launchAttempts   = 2
	launchRetryDelay = time.Second
	launchTimeout    = 5 * time.Second
)

// DialContext opens the connection to a device. Tests with an artificial clock replace it.
var DialContext = (&net.Dialer{Timeout: 4 * time.Second, KeepAlive: 15 * time.Second}).DialContext

type MediaMetadata struct {
	Title      string
	Artist     string
	Album      string
	CoverURL   string
	Duration   float64 // seconds; 0 if live/unknown
	StreamType string  // "BUFFERED" or "LIVE"
}

type LoadRequest struct {
	ContentID   string
	ContentType string
	Metadata    MediaMetadata
	Autoplay    bool
	StartAt     float64 // seconds into the media
	// Tag is chosen by the caller and returned in every MediaStatus of this load, so that a late
	// status from an earlier track can be told apart from the current one.
	Tag uint64
}

type MediaStatus struct {
	MediaSessionID int     `json:"mediaSessionId"`
	PlayerState    string  `json:"playerState"` // IDLE, BUFFERING, PLAYING, PAUSED
	IdleReason     string  `json:"idleReason"`  // FINISHED, CANCELLED, INTERRUPTED, ERROR
	CurrentTime    float64 `json:"currentTime"`
	Tag            uint64  `json:"-"`
}

type ReceiverStatus struct {
	VolumeLevel float64
	VolumeMuted bool
	AppID       string
	TransportID string
	SessionID   string
}

type Callbacks struct {
	OnMediaStatus    func(MediaStatus)
	OnVolumeChanged  func(level float64, muted bool)
	OnTLSStateChange func(active bool)
	OnConnectError   func(err error)
	// OnMultizone reports multizone membership messages on group connections.
	// When full is true, members is the complete deviceId list from MULTIZONE_STATUS.
	// Otherwise added or removed carries a single deviceId from DEVICE_ADDED, DEVICE_UPDATED, or DEVICE_REMOVED.
	OnMultizone func(full bool, members []string, added, removed string)
}

// Client manages an on-demand CastV2 TLS connection with clean idle teardown
// (never disconnects while PLAYING, BUFFERING, or PAUSED) and session reattachment.
type Client struct {
	// SmartDisplay is set before use for a Nest Hub. It says that it is in standby also when it shows
	// something. A television says so when it is off, and is not woken.
	SmartDisplay bool

	// OwnMedia is how the address of everything ShowPlayer shows begins. Only the user of ShowPlayer
	// sets it, between two calls.
	OwnMedia string

	mu          sync.Mutex
	host        string
	port        int
	idleTimeout time.Duration
	cb          Callbacks

	conn            *tls.Conn
	writeMu         sync.Mutex
	connected       bool
	transportID     string
	sessionID       string
	otherApp        bool   // another app than the media receiver is on the screen
	joined          string // transport this TLS connection has sent CONNECT to
	lastPlayerState string
	lastPong        time.Time
	stopCh          chan struct{}
	idleTimer       *time.Timer
	reqID           atomic.Int64

	// The media session created by the last Load. Survives Disconnect, so that a session can be
	// found again after a network drop.
	loadTag       uint64
	loadReqID     int64
	loadPending   bool
	ownSession    int
	ownTransport  string
	ownEnded      bool
	ownKnown      chan struct{} // closed when ownSession is known or the load has failed
	seenTransport string
	seenSession   int // highest mediaSessionId seen on seenTransport
	retired       int // sessions up to and including this one belong to earlier tracks

	pendingMu sync.Mutex
	pending   map[int64]chan json.RawMessage
}

func NewClient(host string, port int, idleTimeout time.Duration, cb Callbacks) *Client {
	if idleTimeout <= 0 {
		idleTimeout = 45 * time.Second
	}
	return &Client{
		host:        host,
		port:        port,
		idleTimeout: idleTimeout,
		cb:          cb,
		pending:     make(map[int64]chan json.RawMessage),
	}
}

func (c *Client) UpdateEndpoint(host string, port int) {
	c.mu.Lock()
	changed := (c.host != host || c.port != port)
	c.host = host
	c.port = port
	c.mu.Unlock()
	if changed {
		c.Disconnect()
	}
}

func (c *Client) IsConnected() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.connected
}

func (c *Client) nextReqID() int64 {
	return c.reqID.Add(1)
}

// SetIdleTimeout changes the idle timeout from the next time the device becomes idle.
func (c *Client) SetIdleTimeout(d time.Duration) {
	if d <= 0 {
		return
	}
	c.mu.Lock()
	c.idleTimeout = d
	c.mu.Unlock()
}

// OtherAppRunning reports whether somebody else has taken over the device.
func (c *Client) OtherAppRunning() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.otherApp
}

func isSessionActiveState(state string) bool {
	return state == "PLAYING" || state == "BUFFERING" || state == "PAUSED"
}

// EnsureConnected opens an on-demand TLS socket to the Cast device if not already open.
func (c *Client) EnsureConnected(ctx context.Context) error {
	c.mu.Lock()
	if c.connected && c.conn != nil {
		c.mu.Unlock()
		return nil
	}
	host := c.host
	port := c.port
	c.mu.Unlock()

	if host == "" || port <= 0 {
		return errors.New("castv2: device endpoint unknown")
	}

	addr := net.JoinHostPort(host, fmt.Sprintf("%d", port))
	rawConn, err := DialContext(ctx, "tcp", addr)
	if err != nil {
		if ctx.Err() == nil && c.cb.OnConnectError != nil {
			c.cb.OnConnectError(err)
		}
		return fmt.Errorf("castv2 dial %s: %w", addr, err)
	}
	tlsConn := tls.Client(rawConn, &tls.Config{
		InsecureSkipVerify: true, // Cast devices use local self-signed device certs.
		MinVersion:         tls.VersionTLS12,
	})
	if err := tlsConn.HandshakeContext(ctx); err != nil {
		_ = rawConn.Close()
		if ctx.Err() == nil && c.cb.OnConnectError != nil {
			c.cb.OnConnectError(err)
		}
		return fmt.Errorf("castv2 tls handshake %s: %w", addr, err)
	}

	c.mu.Lock()
	if c.connected && c.conn != nil {
		c.mu.Unlock()
		_ = tlsConn.Close()
		return nil
	}
	c.conn = tlsConn
	c.connected = true
	c.transportID = ""
	c.sessionID = ""
	c.joined = ""
	c.lastPong = time.Now()
	stopCh := make(chan struct{})
	c.stopCh = stopCh
	c.mu.Unlock()

	if c.cb.OnTLSStateChange != nil {
		c.cb.OnTLSStateChange(true)
	}

	if err := c.sendJSON(DefaultReceiverID, NamespaceConnection, map[string]any{"type": "CONNECT"}); err != nil {
		c.Disconnect()
		return err
	}

	go c.readLoop(tlsConn, stopCh)
	go c.heartbeatLoop(tlsConn, stopCh)
	c.resetIdleTimerLocked(false)
	if c.cb.OnMultizone != nil {
		go c.askMultizone(tlsConn)
	}
	return nil
}

// askMultizone requests the member list of a Google Cast group after CONNECT and readLoop are up.
// Any error or missing reply is ignored so playback is never delayed or interrupted.
func (c *Client) askMultizone(conn *tls.Conn) {
	c.mu.Lock()
	same := c.connected && c.conn == conn
	c.mu.Unlock()
	if !same {
		return
	}
	_ = c.sendJSON(DefaultReceiverID, NamespaceMultizone, map[string]any{
		"type":      "GET_STATUS",
		"requestId": c.nextReqID(),
	})
}

// Disconnect cleanly sends Cast CLOSE messages and TLS CloseNotify.
func (c *Client) Disconnect() {
	c.disconnect(nil, false)
}

// Abort closes the connection and throws away everything the device has not received. A command that
// is stuck in a dead connection can otherwise arrive minutes later, and start the music then.
func (c *Client) Abort() {
	c.disconnect(nil, true)
}

// disconnect closes the connection. With only != nil it does nothing unless that is still the
// current connection, so an old goroutine cannot close a newer one.
func (c *Client) disconnect(only *tls.Conn, abort bool) {
	c.mu.Lock()
	if (!c.connected && c.conn == nil) || (only != nil && c.conn != only) {
		c.mu.Unlock()
		return
	}
	conn := c.conn
	tid := c.transportID
	stopCh := c.stopCh
	if c.idleTimer != nil {
		c.idleTimer.Stop()
		c.idleTimer = nil
	}
	c.conn = nil
	c.connected = false
	c.transportID = ""
	c.sessionID = ""
	c.joined = ""
	c.lastPlayerState = "" // Unknown until the device tells, so that an old pause cannot keep the next connection open.
	c.stopCh = nil
	c.mu.Unlock()

	if stopCh != nil {
		select {
		case <-stopCh:
		default:
			close(stopCh)
		}
	}

	if conn != nil && abort {
		if tcp, ok := conn.NetConn().(*net.TCPConn); ok {
			_ = tcp.SetLinger(0)
		}
		_ = conn.NetConn().Close() // Without the goodbye of TLS, which could wait for a stuck write.
	} else if conn != nil {
		c.writeMu.Lock()
		_ = conn.SetWriteDeadline(time.Now().Add(500 * time.Millisecond))
		if tid != "" {
			_ = WriteFrame(conn, &CastMessage{
				ProtocolVersion: ProtocolVersionCastV2_1_0,
				SourceID:        DefaultSenderID,
				DestinationID:   tid,
				Namespace:       NamespaceConnection,
				PayloadType:     PayloadTypeString,
				PayloadUTF8:     `{"type":"CLOSE"}`,
			})
		}
		_ = WriteFrame(conn, &CastMessage{
			ProtocolVersion: ProtocolVersionCastV2_1_0,
			SourceID:        DefaultSenderID,
			DestinationID:   DefaultReceiverID,
			Namespace:       NamespaceConnection,
			PayloadType:     PayloadTypeString,
			PayloadUTF8:     `{"type":"CLOSE"}`,
		})
		c.writeMu.Unlock()
		_ = conn.Close()
	}

	c.failAllPending()
	if c.cb.OnTLSStateChange != nil {
		c.cb.OnTLSStateChange(false)
	}
}

func (c *Client) failAllPending() {
	c.pendingMu.Lock()
	for id, ch := range c.pending {
		close(ch)
		delete(c.pending, id)
	}
	c.pendingMu.Unlock()
}

func (c *Client) resetIdleTimerLocked(sessionActive bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.idleTimer != nil {
		c.idleTimer.Stop()
		c.idleTimer = nil
	}
	if !c.connected || sessionActive {
		return
	}
	timeout := c.idleTimeout
	c.idleTimer = time.AfterFunc(timeout, func() {
		c.mu.Lock()
		stillIdle := c.connected && !isSessionActiveState(c.lastPlayerState)
		c.mu.Unlock()
		if stillIdle {
			c.Disconnect()
		}
	})
}

func (c *Client) sendJSON(dest, ns string, payload any) error {
	raw, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	c.mu.Lock()
	conn := c.conn
	connected := c.connected
	c.mu.Unlock()
	if !connected || conn == nil {
		return errors.New("castv2: not connected")
	}
	msg := &CastMessage{
		ProtocolVersion: ProtocolVersionCastV2_1_0,
		SourceID:        DefaultSenderID,
		DestinationID:   dest,
		Namespace:       ns,
		PayloadType:     PayloadTypeString,
		PayloadUTF8:     string(raw),
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	_ = conn.SetWriteDeadline(time.Now().Add(4 * time.Second))
	return WriteFrame(conn, msg)
}

func (c *Client) request(ctx context.Context, dest, ns string, payload map[string]any) (json.RawMessage, error) {
	return c.requestID(ctx, c.nextReqID(), dest, ns, payload)
}

func (c *Client) requestID(ctx context.Context, id int64, dest, ns string, payload map[string]any) (json.RawMessage, error) {
	payload["requestId"] = id
	ch := make(chan json.RawMessage, 1)

	c.pendingMu.Lock()
	c.pending[id] = ch
	c.pendingMu.Unlock()

	defer func() {
		c.pendingMu.Lock()
		delete(c.pending, id)
		c.pendingMu.Unlock()
	}()

	if err := c.sendJSON(dest, ns, payload); err != nil {
		return nil, err
	}

	// Without a deadline in ctx, never wait forever.
	var timeout <-chan time.Time
	if _, ok := ctx.Deadline(); !ok {
		timeout = time.After(6 * time.Second)
	}
	select {
	case resp, ok := <-ch:
		if !ok {
			return nil, errors.New("castv2: connection closed while awaiting response")
		}
		return resp, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-timeout:
		return nil, fmt.Errorf("castv2: timeout waiting for requestId %d", id)
	}
}

func (c *Client) heartbeatLoop(conn *tls.Conn, stopCh chan struct{}) {
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-stopCh:
			return
		case <-ticker.C:
			c.mu.Lock()
			same := c.conn == conn && c.connected
			stale := time.Since(c.lastPong) > 16*time.Second
			c.mu.Unlock()
			if !same {
				return
			}
			if stale {
				c.disconnect(conn, true)
				return
			}
			if err := c.sendJSON(DefaultReceiverID, NamespaceHeartbeat, map[string]any{"type": "PING"}); err != nil {
				c.disconnect(conn, true)
				return
			}
		}
	}
}

func (c *Client) readLoop(conn *tls.Conn, stopCh chan struct{}) {
	for {
		_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
		msg, err := ReadFrame(conn)
		if err != nil {
			select {
			case <-stopCh:
				return
			default:
				c.disconnect(conn, true)
				return
			}
		}
		c.handleMessage(msg)
	}
}

func (c *Client) handleMessage(msg *CastMessage) {
	if msg.PayloadType != PayloadTypeString || msg.PayloadUTF8 == "" {
		return
	}
	var env struct {
		Type      string `json:"type"`
		RequestID int64  `json:"requestId"`
	}
	if err := json.Unmarshal([]byte(msg.PayloadUTF8), &env); err != nil {
		return
	}

	switch msg.Namespace {
	case NamespaceHeartbeat:
		if env.Type == "PING" {
			_ = c.sendJSON(msg.SourceID, NamespaceHeartbeat, map[string]any{"type": "PONG"})
		} else if env.Type == "PONG" {
			c.mu.Lock()
			c.lastPong = time.Now()
			c.mu.Unlock()
		}
		return
	case NamespaceConnection:
		if env.Type == "CLOSE" {
			c.mu.Lock()
			if msg.SourceID == c.transportID {
				c.transportID = ""
				c.joined = ""
			}
			c.mu.Unlock()
		}
		return
	case NamespaceReceiver:
		if env.Type == "RECEIVER_STATUS" {
			c.handleReceiverStatus(msg.PayloadUTF8)
		}
	case NamespaceMedia:
		if env.Type == "MEDIA_STATUS" {
			c.handleMediaStatus(msg.PayloadUTF8, env.RequestID)
		}
	case NamespaceMultizone:
		c.handleMultizone(msg.PayloadUTF8, env.Type)
		return
	}

	if env.RequestID > 0 {
		// Send under the lock: failAllPending closes the channels.
		c.pendingMu.Lock()
		if ch, ok := c.pending[env.RequestID]; ok {
			select {
			case ch <- json.RawMessage(msg.PayloadUTF8):
			default:
			}
		}
		c.pendingMu.Unlock()
	}
}

func (c *Client) handleReceiverStatus(raw string) {
	var parsed struct {
		Status struct {
			Applications []struct {
				AppID        string `json:"appId"`
				TransportID  string `json:"transportId"`
				SessionID    string `json:"sessionId"`
				IsIdleScreen bool   `json:"isIdleScreen"`
			} `json:"applications"`
			Volume *struct {
				Level float64 `json:"level"`
				Muted bool    `json:"muted"`
			} `json:"volume"`
		} `json:"status"`
	}
	if err := json.Unmarshal([]byte(raw), &parsed); err != nil {
		return
	}

	c.mu.Lock()
	foundDefault := false
	c.otherApp = false
	for _, app := range parsed.Status.Applications {
		if app.AppID == DefaultMediaReceiverAppID && app.TransportID != "" {
			c.transportID = app.TransportID
			c.sessionID = app.SessionID
			foundDefault = true
			if c.seenTransport != app.TransportID {
				c.seenTransport = app.TransportID
				c.seenSession = 0
				c.retired = 0
			}
			break
		}
		if app.AppID != "" && !app.IsIdleScreen {
			c.otherApp = true
		}
	}
	if !foundDefault {
		c.transportID = ""
		c.sessionID = ""
		c.joined = ""
	}
	// The app can end without a word about the track, and leave the connection open: after about 20
	// minutes of pause, or when somebody stops casting.
	ended := !c.loadPending && c.ownSession > 0 && !c.ownEnded && c.transportID != c.ownTransport
	last := MediaStatus{MediaSessionID: c.ownSession, PlayerState: "IDLE", IdleReason: "INTERRUPTED", CurrentTime: -1, Tag: c.loadTag}
	if ended {
		c.ownEnded = true
		c.lastPlayerState = "IDLE"
	}
	c.mu.Unlock()

	if ended {
		c.resetIdleTimerLocked(false)
		if c.cb.OnMediaStatus != nil {
			c.cb.OnMediaStatus(last)
		}
	}

	if parsed.Status.Volume != nil && c.cb.OnVolumeChanged != nil {
		c.cb.OnVolumeChanged(parsed.Status.Volume.Level, parsed.Status.Volume.Muted)
	}
}

func (c *Client) handleMultizone(raw, msgType string) {
	if c.cb.OnMultizone == nil {
		return
	}
	switch msgType {
	case "MULTIZONE_STATUS":
		var parsed struct {
			Status struct {
				Devices []struct {
					DeviceID string `json:"deviceId"`
				} `json:"devices"`
			} `json:"status"`
		}
		if json.Unmarshal([]byte(raw), &parsed) != nil {
			return
		}
		ids := make([]string, 0, len(parsed.Status.Devices))
		for _, d := range parsed.Status.Devices {
			if d.DeviceID != "" {
				ids = append(ids, d.DeviceID)
			}
		}
		c.cb.OnMultizone(true, ids, "", "")
	case "DEVICE_ADDED", "DEVICE_UPDATED":
		var parsed struct {
			DeviceID string `json:"deviceId"`
			Device   struct {
				DeviceID string `json:"deviceId"`
			} `json:"device"`
		}
		if json.Unmarshal([]byte(raw), &parsed) != nil {
			return
		}
		id := parsed.Device.DeviceID
		if id == "" {
			id = parsed.DeviceID
		}
		if id != "" {
			c.cb.OnMultizone(false, nil, id, "")
		}
	case "DEVICE_REMOVED":
		var parsed struct {
			DeviceID string `json:"deviceId"`
			Device   struct {
				DeviceID string `json:"deviceId"`
			} `json:"device"`
		}
		if json.Unmarshal([]byte(raw), &parsed) != nil {
			return
		}
		id := parsed.DeviceID
		if id == "" {
			id = parsed.Device.DeviceID
		}
		if id != "" {
			c.cb.OnMultizone(false, nil, "", id)
		}
	}
}

// handleMediaStatus passes on statuses that belong to the media session of the last Load and drops
// the rest: late messages from earlier tracks, and sessions started by other senders.
func (c *Client) handleMediaStatus(raw string, reqID int64) {
	var parsed struct {
		Status []MediaStatus `json:"status"`
	}
	if err := json.Unmarshal([]byte(raw), &parsed); err != nil || len(parsed.Status) == 0 {
		return
	}
	st := parsed.Status[0]
	id := st.MediaSessionID

	c.mu.Lock()
	if id > c.seenSession {
		c.seenSession = id
	}
	if c.loadPending && id > 0 && (id > c.retired || reqID == c.loadReqID) {
		c.ownSession = id
		c.finishLoadLocked()
	}
	if id == 0 || id != c.ownSession || c.loadPending || c.ownEnded {
		c.mu.Unlock()
		return
	}
	if st.PlayerState == "IDLE" && st.IdleReason != "" {
		c.ownEnded = true
	}
	st.Tag = c.loadTag
	c.lastPlayerState = st.PlayerState
	c.mu.Unlock()

	c.resetIdleTimerLocked(isSessionActiveState(st.PlayerState))

	if c.cb.OnMediaStatus != nil {
		c.cb.OnMediaStatus(st)
	}
}

func (c *Client) finishLoadLocked() {
	if c.loadPending {
		c.loadPending = false
		close(c.ownKnown)
	}
}

// ReattachMediaSession reconnects TLS after a mid-track 8009 drop or unexpected disconnect and
// reports whether the media session of the last Load is still alive on the device.
func (c *Client) ReattachMediaSession(ctx context.Context) (bool, error) {
	if err := c.EnsureConnected(ctx); err != nil {
		return false, err
	}
	if _, err := c.request(ctx, DefaultReceiverID, NamespaceReceiver, map[string]any{"type": "GET_STATUS"}); err != nil {
		return false, err
	}
	c.mu.Lock()
	tid := c.transportID
	c.mu.Unlock()
	if tid == "" {
		return false, nil
	}
	if err := c.join(tid); err != nil {
		return false, err
	}
	raw, err := c.request(ctx, tid, NamespaceMedia, map[string]any{"type": "GET_STATUS"})
	if err != nil {
		return false, err
	}
	var parsed struct {
		Status []MediaStatus `json:"status"`
	}
	_ = json.Unmarshal(raw, &parsed)
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, st := range parsed.Status {
		if st.MediaSessionID == c.ownSession && tid == c.ownTransport && !c.ownEnded && isSessionActiveState(st.PlayerState) {
			return true, nil
		}
	}
	return false, nil
}

// OwnAppIdle reports whether the media app that got the last Load still runs and has got nothing else to
// play since. A device that has restarted has no app, or another one.
func (c *Client) OwnAppIdle() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.transportID != "" && c.transportID == c.ownTransport && c.ownSession > 0 && c.seenSession <= c.ownSession
}

// join opens the virtual connection to the media app. Media messages are ignored without it.
func (c *Client) join(tid string) error {
	c.mu.Lock()
	joined := c.joined == tid
	c.mu.Unlock()
	if joined {
		return nil
	}
	if err := c.sendJSON(tid, NamespaceConnection, map[string]any{"type": "CONNECT"}); err != nil {
		return err
	}
	c.mu.Lock()
	c.joined = tid
	c.mu.Unlock()
	return nil
}

func (c *Client) EnsureMediaApp(ctx context.Context) (string, error) {
	if err := c.EnsureConnected(ctx); err != nil {
		return "", err
	}
	c.mu.Lock()
	tid, joined := c.transportID, c.joined
	c.mu.Unlock()
	if tid != "" && tid == joined {
		return tid, nil
	}

	if tid == "" {
		_, _ = c.request(ctx, DefaultReceiverID, NamespaceReceiver, map[string]any{"type": "GET_STATUS"})
		c.mu.Lock()
		tid = c.transportID
		c.mu.Unlock()
	}
	if tid != "" {
		// The app is already running. Learn which media session it has, so that its last words are
		// not mistaken for the status of the track we are about to load.
		if err := c.join(tid); err != nil {
			return "", err
		}
		stCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
		_, _ = c.request(stCtx, tid, NamespaceMedia, map[string]any{"type": "GET_STATUS"})
		cancel()
		return tid, nil
	}

	tid, err := c.launch(ctx)
	if err != nil {
		return "", err
	}
	return tid, c.join(tid)
}

// launch starts the Default Media Receiver, with one retry: devices that are just waking up answer
// the first LAUNCH with LAUNCH_ERROR.
func (c *Client) launch(ctx context.Context) (string, error) {
	var lastErr error
	for attempt := 1; attempt <= launchAttempts; attempt++ {
		if attempt > 1 {
			if err := sleep(ctx, launchRetryDelay); err != nil {
				return "", err
			}
		}
		raw, err := c.request(ctx, DefaultReceiverID, NamespaceReceiver, map[string]any{
			"type":  "LAUNCH",
			"appId": DefaultMediaReceiverAppID,
		})
		if err != nil {
			return "", fmt.Errorf("castv2 launch receiver: %w", err)
		}
		var reply struct {
			Type   string `json:"type"`
			Reason string `json:"reason"`
		}
		_ = json.Unmarshal(raw, &reply)
		if reply.Type == "LAUNCH_ERROR" {
			lastErr = fmt.Errorf("castv2: LAUNCH_ERROR %s", reply.Reason)
			continue
		}
		// The first status after LAUNCH does not always contain the app yet.
		for deadline := time.Now().Add(launchTimeout); time.Now().Before(deadline); {
			c.mu.Lock()
			tid := c.transportID
			c.mu.Unlock()
			if tid != "" {
				return tid, nil
			}
			if err := sleep(ctx, 100*time.Millisecond); err != nil {
				return "", err
			}
		}
		lastErr = errors.New("castv2: receiver launched without transportId")
	}
	return "", lastErr
}

func sleep(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}

// Load starts a new media session. Statuses from it carry req.Tag; statuses from earlier sessions
// are dropped from the moment LOAD is sent.
func (c *Client) Load(ctx context.Context, req LoadRequest) error {
	tid, err := c.EnsureMediaApp(ctx)
	if err != nil {
		c.resetIdleTimerLocked(false)
		return err
	}

	streamType := req.Metadata.StreamType
	if streamType == "" {
		if req.Metadata.Duration > 0 {
			streamType = "BUFFERED"
		} else {
			streamType = "LIVE"
		}
	}

	meta := map[string]any{
		"metadataType": 3, // MusicTrackMediaMetadata
		"title":        req.Metadata.Title,
		"artist":       req.Metadata.Artist,
		"albumName":    req.Metadata.Album,
	}
	if req.Metadata.CoverURL != "" {
		meta["images"] = []map[string]any{{"url": req.Metadata.CoverURL}}
	}

	media := map[string]any{
		"contentId":   req.ContentID,
		"contentType": req.ContentType,
		"streamType":  streamType,
		"metadata":    meta,
	}
	if req.Metadata.Duration > 0 {
		media["duration"] = req.Metadata.Duration
	}

	payload := map[string]any{
		"type":     "LOAD",
		"autoplay": req.Autoplay,
		"media":    media,
	}
	if req.StartAt > 0 {
		payload["currentTime"] = req.StartAt
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	c.resetIdleTimerLocked(true)

	id := c.nextReqID()
	c.mu.Lock()
	c.finishLoadLocked()
	c.retired = c.seenSession
	c.loadTag = req.Tag
	c.loadReqID = id
	c.loadPending = true
	c.ownSession = 0
	c.ownTransport = tid
	c.ownEnded = false
	c.ownKnown = make(chan struct{})
	c.mu.Unlock()

	raw, err := c.requestID(ctx, id, tid, NamespaceMedia, payload)
	if err != nil {
		if errors.Is(ctx.Err(), context.Canceled) {
			return err // StopMedia may still need the session that is on its way.
		}
		c.mu.Lock()
		started := c.ownSession > 0 && !c.ownEnded
		c.finishLoadLocked()
		c.mu.Unlock()
		if started {
			return nil // Only the reply got lost.
		}
		c.resetIdleTimerLocked(false)
		return err
	}
	var reply struct {
		Type string `json:"type"`
	}
	_ = json.Unmarshal(raw, &reply)
	if reply.Type == "MEDIA_STATUS" {
		return nil
	}
	c.mu.Lock()
	c.finishLoadLocked()
	c.mu.Unlock()
	c.resetIdleTimerLocked(false)
	if reply.Type == "LOAD_CANCELLED" {
		return ErrLoadCancelled
	}
	return fmt.Errorf("%w (%s)", ErrLoadFailed, reply.Type)
}

func (c *Client) Play(ctx context.Context) error {
	return c.transport(ctx, "PLAY")
}

func (c *Client) Pause(ctx context.Context) error {
	return c.transport(ctx, "PAUSE")
}

func (c *Client) transport(ctx context.Context, command string) error {
	c.mu.Lock()
	ready := c.connected && c.transportID != "" && c.joined == c.transportID && c.ownSession > 0 && !c.ownEnded
	c.mu.Unlock()
	if !ready {
		ok, err := c.ReattachMediaSession(ctx)
		if err != nil {
			return err
		}
		if !ok {
			return ErrNoActiveMediaSession
		}
	}
	c.mu.Lock()
	tid, msid := c.transportID, c.ownSession
	if command == "PAUSE" {
		// Keep TLS + media session alive while PAUSED!
		c.lastPlayerState = "PAUSED"
	}
	c.mu.Unlock()
	c.resetIdleTimerLocked(true)
	_, err := c.request(ctx, tid, NamespaceMedia, map[string]any{
		"type":           command,
		"mediaSessionId": msid,
	})
	return err
}

// StopMedia stops the media session of the last Load. It reconnects when necessary, and returns nil
// only when the device has answered or there is nothing left to stop. The caller retries on error.
func (c *Client) StopMedia(ctx context.Context, stopReceiver bool) error {
	c.mu.Lock()
	pending, known := c.loadPending, c.ownKnown
	c.mu.Unlock()
	if pending {
		// LOAD is sent, but the device has not told us the session id yet.
		select {
		case <-known:
		case <-ctx.Done():
			return ctx.Err()
		}
	}

	c.mu.Lock()
	msid, own, ended := c.ownSession, c.ownTransport, c.ownEnded
	ready := c.connected && c.transportID == own && c.joined == own
	c.mu.Unlock()
	if msid == 0 || (ended && !stopReceiver) {
		return nil
	}
	if !ready {
		if ended {
			return nil
		}
		alive, err := c.ReattachMediaSession(ctx)
		if err != nil {
			return err
		}
		if !alive {
			c.resetIdleTimerLocked(false)
			return nil
		}
	}

	if !ended {
		if _, err := c.request(ctx, own, NamespaceMedia, map[string]any{
			"type":           "STOP",
			"mediaSessionId": msid,
		}); err != nil {
			return err
		}
	}
	c.mu.Lock()
	sid := c.sessionID
	c.ownEnded = true
	c.lastPlayerState = "IDLE"
	c.mu.Unlock()
	if stopReceiver && sid != "" {
		_, _ = c.request(ctx, DefaultReceiverID, NamespaceReceiver, map[string]any{
			"type":      "STOP",
			"sessionId": sid,
		})
	}
	c.resetIdleTimerLocked(false)
	return nil
}

func (c *Client) GetMediaStatus(ctx context.Context) error {
	c.mu.Lock()
	tid := c.transportID
	conn := c.connected
	lost := c.ownSession > 0 && !c.ownEnded
	c.mu.Unlock()
	if conn && tid == "" && lost {
		// The app has closed its side. Ask the device if it still runs.
		return c.sendJSON(DefaultReceiverID, NamespaceReceiver, map[string]any{"type": "GET_STATUS", "requestId": c.nextReqID()})
	}
	if !conn || tid == "" {
		return nil
	}
	return c.sendJSON(tid, NamespaceMedia, map[string]any{
		"type":      "GET_STATUS",
		"requestId": c.nextReqID(),
	})
}

func (c *Client) SetVolume(ctx context.Context, level float64, muted bool) error {
	if level < 0 {
		level = 0
	}
	if level > 1 {
		level = 1
	}
	if err := c.EnsureConnected(ctx); err != nil {
		return err
	}
	_, err := c.request(ctx, DefaultReceiverID, NamespaceReceiver, map[string]any{
		"type": "SET_VOLUME",
		"volume": map[string]any{
			"level": level,
			"muted": muted,
		},
	})
	c.mu.Lock()
	active := isSessionActiveState(c.lastPlayerState)
	c.mu.Unlock()
	c.resetIdleTimerLocked(active)
	return err
}
