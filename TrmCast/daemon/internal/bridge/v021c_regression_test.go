package bridge

import (
	"context"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"trmcast/internal/castv2"
	"trmcast/internal/config"
	"trmcast/internal/mdns"
	"trmcast/internal/slimproto"
	"trmcast/internal/stream"
)

// fakeCast behaves like a Chromecast in the ways the bridge depends on: a new mediaSessionId for
// every LOAD, and no answer to media messages before CONNECT to the app.
type fakeCast struct {
	t    *testing.T
	ln   net.Listener
	port int

	mu           sync.Mutex
	conns        []net.Conn
	running      bool
	session      int
	state        string
	log          []string
	launchErrors int
	stopDelay    time.Duration
	volumeDelay  time.Duration // how long the device needs for each SET_VOLUME
	jumpTo       float64       // the device goes to this volume at the next LOAD or PLAY, before the sound
	refuse       bool
	dials        int     // attempts to connect, also refused ones
	volume       float64 // reported in RECEIVER_STATUS when > 0
}

func newFakeCast(t *testing.T) *fakeCast {
	ln, err := tls.Listen("tcp", "127.0.0.1:0", testTLSConfig(t))
	if err != nil {
		t.Fatal(err)
	}
	f := &fakeCast{t: t, ln: ln, port: ln.Addr().(*net.TCPAddr).Port, state: "IDLE"}
	t.Cleanup(func() { _ = ln.Close(); f.dropLinks() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			f.mu.Lock()
			refuse := f.refuse
			f.dials++
			if !refuse {
				f.conns = append(f.conns, c)
			}
			f.mu.Unlock()
			if refuse {
				_ = c.Close()
				continue
			}
			go f.serve(c)
		}
	}()
	return f
}

func (f *fakeCast) dropLinks() {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, c := range f.conns {
		_ = c.Close()
	}
	f.conns = nil
}

func (f *fakeCast) set(change func()) {
	f.mu.Lock()
	defer f.mu.Unlock()
	change()
}

func (f *fakeCast) count(command string) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	n := 0
	for _, c := range f.log {
		if c == command {
			n++
		}
	}
	return n
}

func (f *fakeCast) playerState() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.state
}

// press is somebody using the buttons on the device.
func (f *fakeCast) press(state string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.state = state
	for _, c := range f.conns {
		f.media(c, 0, f.session, state, "")
	}
}

func (f *fakeCast) media(c net.Conn, reqID int64, session int, state, reason string) {
	st := map[string]any{"mediaSessionId": session, "playerState": state, "currentTime": 1.0}
	if reason != "" {
		st["idleReason"] = reason
	}
	f.send(c, "web-1", castv2.NamespaceMedia, map[string]any{"type": "MEDIA_STATUS", "requestId": reqID, "status": []any{st}})
}

// status is the receiver status: the app and the volume.
func (f *fakeCast) status(c net.Conn, reqID int64) {
	apps := []any{}
	if f.running {
		apps = append(apps, map[string]any{"appId": castv2.DefaultMediaReceiverAppID, "transportId": "web-1", "sessionId": "s1"})
	}
	status := map[string]any{"applications": apps}
	if f.volume > 0 {
		status["volume"] = map[string]any{"level": f.volume}
	}
	f.send(c, castv2.DefaultReceiverID, castv2.NamespaceReceiver, map[string]any{"type": "RECEIVER_STATUS", "requestId": reqID, "status": status})
}

func (f *fakeCast) send(c net.Conn, src, ns string, v any) {
	raw, _ := json.Marshal(v)
	_ = castv2.WriteFrame(c, &castv2.CastMessage{SourceID: src, DestinationID: "*", Namespace: ns, PayloadUTF8: string(raw)})
}

func (f *fakeCast) serve(c net.Conn) {
	joined := false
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
		f.mu.Lock()
		if env.Type == "SET_VOLUME" && f.volumeDelay > 0 {
			f.mu.Unlock()
			time.Sleep(f.volumeDelay)
			f.mu.Lock()
		}
		if env.Type != "GET_STATUS" {
			f.log = append(f.log, env.Type)
		}
		switch msg.Namespace {
		case castv2.NamespaceConnection:
			joined = joined || (env.Type == "CONNECT" && msg.DestinationID == "web-1")
		case castv2.NamespaceHeartbeat:
			f.send(c, castv2.DefaultReceiverID, msg.Namespace, map[string]any{"type": "PONG"})
		case castv2.NamespaceReceiver:
			if env.Type == "LAUNCH" && f.launchErrors > 0 {
				f.launchErrors--
				f.send(c, castv2.DefaultReceiverID, msg.Namespace, map[string]any{"type": "LAUNCH_ERROR", "requestId": env.RequestID, "reason": "TIMEOUT"})
				break
			}
			f.running = f.running || env.Type == "LAUNCH"
			if f.volume > 0 && env.Type == "SET_VOLUME" {
				f.volume = env.Volume.Level
			}
			f.status(c, env.RequestID)
		case castv2.NamespaceMedia:
			if !joined {
				break
			}
			if f.jumpTo > 0 && (env.Type == "LOAD" || env.Type == "PLAY") {
				f.volume, f.jumpTo = f.jumpTo, 0
				f.status(c, 0)
			}
			switch env.Type {
			case "GET_STATUS":
				if f.session == 0 || f.state == "IDLE" {
					f.send(c, "web-1", msg.Namespace, map[string]any{"type": "MEDIA_STATUS", "requestId": env.RequestID, "status": []any{}})
				} else {
					f.media(c, env.RequestID, f.session, f.state, "")
				}
			case "LOAD":
				f.session++
				f.state = "PLAYING"
				f.media(c, env.RequestID, f.session, f.state, "")
			case "PAUSE", "PLAY":
				f.state = map[string]string{"PAUSE": "PAUSED", "PLAY": "PLAYING"}[env.Type]
				f.media(c, env.RequestID, f.session, f.state, "")
			case "STOP":
				session := env.Session
				reply := func() {
					if f.session == session {
						f.state = "IDLE"
					}
					f.media(c, env.RequestID, session, "IDLE", "CANCELLED")
				}
				if f.stopDelay > 0 {
					time.AfterFunc(f.stopDelay, func() { f.set(reply) })
				} else {
					reply()
				}
			}
		}
		f.mu.Unlock()
	}
}

// fakeLyrion records what the bridge tells Lyrion.
type fakeLyrion struct {
	http *httptest.Server
	slim net.Listener

	mu     sync.Mutex
	conn   net.Conn
	events []string // STAT events, "SETD <name>" and "cmd <json-rpc command>"
}

func newFakeLyrion(t *testing.T) *fakeLyrion {
	l := &fakeLyrion{}
	l.http = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/jsonrpc.js" {
			w.Header().Set("Content-Type", "audio/flac")
			_, _ = w.Write(make([]byte, 6*1024*1024))
			return
		}
		var req struct {
			Params []any `json:"params"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		if words, ok := req.Params[1].([]any); ok && words[0] != "status" {
			raw, _ := json.Marshal(words)
			l.add("cmd " + string(raw))
		}
		_, _ = io.WriteString(w, `{"result":{"playlist_loop":[{"title":"T","duration":300}]}}`)
	}))
	t.Cleanup(l.http.Close)
	var err error
	if l.slim, err = net.Listen("tcp", "127.0.0.1:0"); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = l.slim.Close() })
	go func() {
		for {
			c, err := l.slim.Accept()
			if err != nil {
				return
			}
			l.mu.Lock()
			l.conn = c
			l.mu.Unlock()
			l.serve(c)
		}
	}()
	return l
}

func (l *fakeLyrion) serve(c net.Conn) {
	var hdr [8]byte
	for {
		if _, err := io.ReadFull(c, hdr[:]); err != nil {
			return
		}
		body := make([]byte, binary.BigEndian.Uint32(hdr[4:]))
		if _, err := io.ReadFull(c, body); err != nil {
			return
		}
		switch string(hdr[:4]) {
		case "STAT":
			if e := string(body[:4]); e != "STMt" {
				l.add(e)
			}
		case "HELO":
			l.add(fmt.Sprintf("HELO %04x", binary.BigEndian.Uint16(body[24:26])))
		case "SETD":
			l.add("SETD " + string(body[1:]))
		}
	}
}

func (l *fakeLyrion) port() int {
	return l.http.Listener.Addr().(*net.TCPAddr).Port
}

func (l *fakeLyrion) add(e string) {
	l.mu.Lock()
	l.events = append(l.events, e)
	l.mu.Unlock()
}

func (l *fakeLyrion) has(e string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return slices.Contains(l.events, e)
}

func (l *fakeLyrion) all() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return strings.Join(l.events, ", ")
}

func (l *fakeLyrion) strm(t *testing.T, payload []byte) {
	t.Helper()
	if err := sendSlimFrame(l.conn, "strm", payload); err != nil {
		t.Fatal(err)
	}
}

func (l *fakeLyrion) play(t *testing.T) {
	t.Helper()
	l.strm(t, makeStrmSimple('q'))
	l.strm(t, makeStrmStart(uint16(l.port()), 'f', "/stream"))
}

func eventually(t *testing.T, what string, within time.Duration, ok func() bool) {
	t.Helper()
	for end := time.Now().Add(within); time.Now().Before(end); time.Sleep(20 * time.Millisecond) {
		if ok() {
			return
		}
	}
	t.Fatalf("timed out waiting for: %s", what)
}

func startBridge(t *testing.T) (*Player, *fakeCast, *fakeLyrion, *config.Config) {
	t.Helper()
	return startBridgeAt(t, func(p *Player, port int) {
		p.UpdateEndpoint("127.0.0.1", port, mdns.HealthResult{HealthState: "ready"})
	})
}

func startBridgeAt(t *testing.T, setAddress func(p *Player, port int)) (*Player, *fakeCast, *fakeLyrion, *config.Config) {
	t.Helper()
	cast, lms := newFakeCast(t), newFakeLyrion(t)
	proxy, err := stream.NewProxy("127.0.0.1", 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = proxy.Close() })
	cfg := config.Default()
	cfg.LMSSlimprotoPort = lms.slim.Addr().(*net.TCPAddr).Port
	cfg.LMSHTTPPort = lms.http.Listener.Addr().(*net.TCPAddr).Port
	cfg.StartDebounceMs = 100
	cfg.Devices = []config.DeviceConfig{{UDN: "u1", Name: "Stue", MAC: "cc:cc:00:00:00:01", Enabled: true}}
	p, err := NewPlayer(cfg, cfg.Devices[0], proxy)
	if err != nil {
		t.Fatal(err)
	}
	setAddress(p, cast.port)
	p.Start(context.Background())
	t.Cleanup(p.Stop)
	eventually(t, "slimproto connection", 3*time.Second, func() bool { return lms.has("SETD Stue") })
	return p, cast, lms, cfg
}

func TestLateStatusFromPreviousTrackIsIgnored(t *testing.T) {
	_, cast, lms, _ := startBridge(t)
	cast.set(func() { cast.stopDelay = 400 * time.Millisecond })
	for i := 1; i <= 3; i++ {
		lms.play(t)
		eventually(t, "LOAD", 3*time.Second, func() bool { return cast.count("LOAD") == i })
		time.Sleep(700 * time.Millisecond)
	}
	if cast.playerState() != "PLAYING" || lms.has(`cmd ["stop"]`) || lms.has("STMu") {
		t.Fatalf("a late CANCELLED stopped the new track: %s", lms.all())
	}
}

func TestFastTrackChangesEndInPlayback(t *testing.T) {
	for _, gap := range []time.Duration{50 * time.Millisecond, 120 * time.Millisecond, 250 * time.Millisecond} {
		_, cast, lms, _ := startBridge(t)
		cast.set(func() { cast.stopDelay = 150 * time.Millisecond })
		for range 8 {
			lms.play(t)
			time.Sleep(gap)
		}
		time.Sleep(time.Second)
		if cast.playerState() != "PLAYING" || lms.has(`cmd ["stop"]`) || lms.has("STMn") {
			t.Errorf("gap %v: device %s, Lyrion heard %s", gap, cast.playerState(), lms.all())
		}
	}
}

func TestStopIsDeliveredWhenLinkReturns(t *testing.T) {
	_, cast, lms, _ := startBridge(t)
	lms.play(t)
	eventually(t, "playback", 3*time.Second, func() bool { return lms.has("STMs") })
	cast.set(func() { cast.refuse = true })
	cast.dropLinks()
	lms.strm(t, makeStrmSimple('q'))
	time.Sleep(1500 * time.Millisecond)
	cast.set(func() { cast.refuse = false })
	eventually(t, "STOP on the device", 6*time.Second, func() bool { return cast.playerState() == "IDLE" })
}

func TestStopWhileLoadIsUnanswered(t *testing.T) {
	_, cast, lms, _ := startBridge(t)
	lms.play(t)
	eventually(t, "LOAD", 3*time.Second, func() bool { return cast.count("LOAD") == 1 })
	lms.strm(t, makeStrmSimple('q'))
	eventually(t, "STOP on the device", 3*time.Second, func() bool { return cast.playerState() == "IDLE" })
}

func TestLaunchErrorIsRetried(t *testing.T) {
	_, cast, lms, _ := startBridge(t)
	cast.set(func() { cast.launchErrors = 1 })
	lms.play(t)
	eventually(t, "playback", 5*time.Second, func() bool { return lms.has("STMs") })
	if lms.has("STMn") {
		t.Fatal("Lyrion was told about an error that a retry solved")
	}
}

func TestVolumeChangeBeforePlayOnRunningApp(t *testing.T) {
	_, cast, lms, _ := startBridge(t)
	cast.set(func() { cast.running = true })
	if err := sendSlimFrame(lms.conn, "audg", makeAudg(30000)); err != nil {
		t.Fatal(err)
	}
	time.Sleep(100 * time.Millisecond)
	lms.play(t)
	eventually(t, "playback", 3*time.Second, func() bool { return lms.has("STMs") })
	if got := cast.sent("SET_VOLUME", "LOAD"); !slices.Equal(got, []string{"SET_VOLUME", "LOAD"}) {
		t.Fatalf("the device got %v", got)
	}
}

func TestVolumeIsTheSameBothWays(t *testing.T) {
	for v := 0; v <= 100; v++ {
		gain := uint32(0)
		if v > 0 {
			gain = uint32(lyrionGain(v))
		}
		got := lyrionVolume(slimproto.AudgCommand{OldGainL: lyrionOldGain[v], OldGainR: lyrionOldGain[v], GainL: gain, GainR: gain / 2})
		if got != v {
			t.Errorf("volume %d reaches the device as %d", v, got)
		}
	}
}

// playUntilSettled plays until the volume at the start of the track is in place. Before that the volume
// of the device is not news.
func playUntilSettled(t *testing.T, lms *fakeLyrion) {
	t.Helper()
	lms.play(t)
	eventually(t, "playback", 5*time.Second, func() bool { return lms.has("STMs") })
	time.Sleep(1700 * time.Millisecond)
}

func TestVolumeSetOnDeviceIsNotSentBack(t *testing.T) {
	p, cast, lms, _ := startBridge(t)
	playUntilSettled(t, lms)
	p.onCastVolumeChanged(0.65, false)
	eventually(t, "volume in Lyrion", 2*time.Second, func() bool { return lms.has(`cmd ["mixer","volume",65]`) })
	g := uint32(lyrionGain(65))
	p.OnAudg(slimproto.AudgCommand{OldGainL: lyrionOldGain[65], Adjust: 1, GainL: g, GainR: g})
	time.Sleep(300 * time.Millisecond)
	if n := cast.count("SET_VOLUME"); n != 0 {
		t.Fatalf("the device was changed %d times by its own volume", n)
	}
}

func TestDeviceVolumeRightAfterLyrionVolume(t *testing.T) {
	set := func(p *Player, v int) {
		g := uint32(lyrionGain(v))
		p.OnAudg(slimproto.AudgCommand{OldGainL: lyrionOldGain[v], Adjust: 1, GainL: g, GainR: g})
	}
	p, _, lms, _ := startBridge(t)
	playUntilSettled(t, lms)
	set(p, 30)
	p.onCastVolumeChanged(0.30, false) // the device confirms
	p.onCastVolumeChanged(0.45, false) // and then somebody turns the knob
	p.onCastVolumeChanged(0.60, false)
	eventually(t, "the final volume in Lyrion", 3*time.Second, func() bool { return lms.has(`cmd ["mixer","volume",60]`) })

	tv, _, lmsTV, _ := startBridge(t)
	playUntilSettled(t, lmsTV)
	set(tv, 30)
	tv.onCastVolumeChanged(1, false) // locked by HDMI
	time.Sleep(volumeEchoWindow + 300*time.Millisecond)
	tv.onCastVolumeChanged(1, false) // e.g. the status that comes with the next track
	time.Sleep(200 * time.Millisecond)
	if strings.Contains(lmsTV.all(), "mixer") {
		t.Fatalf("locked TV volume reached Lyrion: %s", lmsTV.all())
	}
}

func TestPauseOnDeviceReachesLyrion(t *testing.T) {
	_, cast, lms, _ := startBridge(t)
	lms.play(t)
	eventually(t, "playback", 3*time.Second, func() bool { return lms.has("STMs") })
	time.Sleep(200 * time.Millisecond)
	cast.press("PAUSED")
	eventually(t, "pause in Lyrion", 3*time.Second, func() bool { return lms.has(`cmd ["pause","1"]`) })
	lms.strm(t, makeStrmSimple('p')) // Lyrion's answer
	time.Sleep(1500 * time.Millisecond)
	cast.press("PLAYING") // only Lyrion may end a pause
	eventually(t, "a new pause on the device", 3*time.Second, func() bool { return cast.playerState() == "PAUSED" })
	if lms.has(`cmd ["pause","0"]`) {
		t.Fatal("the device started the music in Lyrion")
	}
}

func TestPauseFromLyrionIsNotReversed(t *testing.T) {
	_, cast, lms, _ := startBridge(t)
	lms.play(t)
	eventually(t, "playback", 3*time.Second, func() bool { return lms.has("STMs") })
	cast.set(func() { cast.refuse = true })
	cast.dropLinks()
	lms.strm(t, makeStrmSimple('p'))
	time.Sleep(1500 * time.Millisecond)
	cast.set(func() { cast.refuse = false })
	eventually(t, "pause on the device", 12*time.Second, func() bool { return cast.playerState() == "PAUSED" })
	time.Sleep(2 * time.Second)
	if lms.has(`cmd ["pause","0"]`) || cast.playerState() != "PAUSED" {
		t.Fatalf("the pause was undone: %s", lms.all())
	}
}

func TestRenameWhileRunning(t *testing.T) {
	p, _, lms, cfg := startBridge(t)
	dev := cfg.Devices[0]
	dev.Name = "Kjøkken på loftet"
	p.ApplyConfig(cfg, dev)
	eventually(t, "the new name", 2*time.Second, func() bool { return lms.has("SETD Kjøkken på loftet") })

	p.OnSetName("Bad\x00")
	if got := p.GetPlayerName(); got != "Bad" {
		t.Fatalf("name %q", got)
	}
}

func TestPlayBeforeDeviceIsFound(t *testing.T) {
	searches := make(chan struct{}, 9)
	p, cast, lms, _ := startBridgeAt(t, func(p *Player, _ int) {
		p.SetDiscover(func() { searches <- struct{}{} })
	})
	g := uint32(lyrionGain(25))
	p.OnAudg(slimproto.AudgCommand{OldGainL: lyrionOldGain[25], Adjust: 1, GainL: g, GainR: g})
	lms.play(t)
	select {
	case <-searches:
	case <-time.After(3 * time.Second):
		t.Fatal("no search for the device")
	}
	time.Sleep(1500 * time.Millisecond)
	p.UpdateEndpoint("127.0.0.1", cast.port, mdns.HealthResult{HealthState: "ready"})
	eventually(t, "playback", 3*time.Second, func() bool { return lms.has("STMs") })
	if lms.has("STMn") || cast.count("SET_VOLUME") == 0 {
		t.Fatalf("Lyrion heard %s, volume set %d times", lms.all(), cast.count("SET_VOLUME"))
	}
}

// The answers are from Lyrion 9.1: numbers for a local file, text for a radio station.
func TestPlayerStatusReadsTextAndNumbers(t *testing.T) {
	for _, c := range []struct {
		name, answer string
		want         castv2.MediaMetadata
	}{
		{"local file", `{"mode":"play","duration":215.4,"playlist_cur_index":"1","playlist_loop":[{"title":1999,"artist":"Prince","album":"1999","duration":215.4,"coverid":"a1b2c3d4"}]}`,
			castv2.MediaMetadata{Title: "1999", Artist: "Prince", Album: "1999", CoverURL: "/music/a1b2c3d4/cover.jpg", Duration: 215.4}},
		{"radio", `{"mode":"play","playlist_cur_index":0,"playlist_loop":[{"title":"Sang 3","artist":"Artist 3","album":null,"duration":"0","coverid":"-94646588693480","artwork_url":"html/images/radio.png"}]}`,
			castv2.MediaMetadata{Title: "Sang 3", Artist: "Artist 3", CoverURL: "/html/images/radio.png"}},
	} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = io.WriteString(w, `{"result":`+c.answer+`}`)
		}))
		addr := srv.Listener.Addr().(*net.TCPAddr)
		cfg := &config.Config{LMSHost: "127.0.0.1", LMSHTTPPort: addr.Port}
		mode, got, err := playerStatus(srv.Client(), cfg, "cc:cc:00:00:00:01", "127.0.0.1", "-")
		srv.Close()
		c.want.CoverURL = srv.URL + c.want.CoverURL
		if err != nil || mode != "play" || got != c.want {
			t.Errorf("%s: %q %+v, %v\nwant %+v", c.name, mode, got, err, c.want)
		}
	}
}

func TestCoverURL(t *testing.T) {
	const srv = "http://10.0.0.2:9000"
	for _, c := range []struct{ name, artwork, id, want string }{
		{"own library", "", "a1b2c3d4", srv + "/music/a1b2c3d4/cover.jpg"},
		{"own library, numeric ID", "", "93826089", srv + "/music/93826089/cover.jpg"},
		{"TIDAL through the image proxy", "/imageproxy/https%3A%2F%2Fr.example%2Fx.jpg/image.jpg", "-93826089341904", srv + "/imageproxy/https%3A%2F%2Fr.example%2Fx.jpg/image.jpg"},
		{"relative without slash", "html/images/radio.png", "", srv + "/html/images/radio.png"},
		{"full address", "https://r.example/x.jpg", "a1b2c3d4", "https://r.example/x.jpg"},
		{"remote track without a picture", "", "-93826089341904", ""},
		{"nothing", "", "", ""},
	} {
		if got := coverURL(srv, c.artwork, c.id); got != c.want {
			t.Errorf("%s: got %q, want %q", c.name, got, c.want)
		}
	}
}
