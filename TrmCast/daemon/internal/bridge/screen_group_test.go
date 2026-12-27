package bridge

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"slices"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"trmcast/internal/castv2"
	"trmcast/internal/config"
	"trmcast/internal/mdns"
	"trmcast/internal/stream"
)

const (
	testSingleMAC = "cc:cc:12:cd:91:ed"
	testGroupMAC  = "cc:cc:d9:e3:3a:58"
)

type playerCmd struct {
	mac string
	cmd string
}

type simPlayerState struct {
	mode     string
	title    string
	duration float64
	pos      float64
	posAt    time.Time
	fail     bool
}

func (s *simPlayerState) positionLocked() float64 {
	if s.mode != "play" {
		return s.pos
	}
	return s.pos + time.Since(s.posAt).Seconds()
}

type groupScreenLyrion struct {
	mu       sync.Mutex
	players  map[string]*simPlayerState
	zone     time.Duration
	commands []playerCmd
}

func newGroupScreenLyrion() *groupScreenLyrion {
	return &groupScreenLyrion{
		players: map[string]*simPlayerState{
			testSingleMAC: {mode: "stop"},
			testGroupMAC:  {mode: "stop"},
		},
	}
}

func (l *groupScreenLyrion) set(mac, mode, title string, duration, pos float64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.players[strings.ToLower(mac)] = &simPlayerState{
		mode: mode, title: title, duration: duration, pos: pos, posAt: time.Now(),
	}
}

func (l *groupScreenLyrion) setMode(mac, mode string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	p := l.players[strings.ToLower(mac)]
	if p == nil {
		p = &simPlayerState{}
		l.players[strings.ToLower(mac)] = p
	}
	p.pos = p.positionLocked()
	p.mode, p.posAt = mode, time.Now()
}

func (l *groupScreenLyrion) setFail(mac string, fail bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	p := l.players[strings.ToLower(mac)]
	if p == nil {
		p = &simPlayerState{mode: "stop"}
		l.players[strings.ToLower(mac)] = p
	}
	p.fail = fail
}

func (l *groupScreenLyrion) got() []playerCmd {
	l.mu.Lock()
	defer l.mu.Unlock()
	return slices.Clone(l.commands)
}

func (l *groupScreenLyrion) clock() float64 {
	now := time.Now().UTC().Add(l.zone)
	return now.Sub(now.Truncate(24 * time.Hour)).Seconds()
}

func (l *groupScreenLyrion) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Params []any `json:"params"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)
	mac, _ := req.Params[0].(string)
	mac = strings.ToLower(mac)
	words, _ := req.Params[1].([]any)
	if len(words) == 0 {
		return
	}
	if words[0] == "trmcast" {
		_, _ = fmt.Fprintf(w, `{"result":{"seconds":%f}}`, l.clock())
		return
	}
	if words[0] != "status" {
		text := strings.TrimSpace(fmt.Sprintln(words...))
		l.mu.Lock()
		l.commands = append(l.commands, playerCmd{mac: mac, cmd: text})
		p := l.players[mac]
		if p != nil {
			switch text {
			case "pause 1":
				p.pos = p.positionLocked()
				p.mode, p.posAt = "pause", time.Now()
			case "play":
				p.pos = p.positionLocked()
				p.mode, p.posAt = "play", time.Now()
			}
		}
		l.mu.Unlock()
		_, _ = io.WriteString(w, `{"result":{}}`)
		return
	}
	l.mu.Lock()
	p := l.players[mac]
	if p == nil {
		l.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{"result": map[string]any{"mode": "stop"}})
		return
	}
	if p.fail {
		l.mu.Unlock()
		http.Error(w, "lyrion unavailable", http.StatusInternalServerError)
		return
	}
	mode, pos, dur, title := p.mode, p.positionLocked(), p.duration, p.title
	l.mu.Unlock()
	_ = json.NewEncoder(w).Encode(map[string]any{"result": map[string]any{
		"mode": mode, "time": pos, "duration": dur,
		"playlist_loop": []any{map[string]any{"title": title, "artist": "Artist", "duration": dur, "artwork_url": "/imageproxy/x/image.png"}},
	}})
}

type groupScreenRig struct {
	*syncRig
	lyrion   *groupScreenLyrion
	cast     *simCast
	proxy    *stream.Proxy
	screen   *Screen
	groupsMu sync.Mutex
	groups   []string
}

func (r *groupScreenRig) setGroups(macs ...string) {
	r.groupsMu.Lock()
	r.groups = slices.Clone(macs)
	r.groupsMu.Unlock()
}

func (r *groupScreenRig) loads() []castLoad {
	r.cast.mu.Lock()
	defer r.cast.mu.Unlock()
	return slices.Clone(r.cast.loads)
}

func (r *groupScreenRig) waitLoads(t *testing.T, n int, limit time.Duration) castLoad {
	t.Helper()
	r.waitFor(t, fmt.Sprintf("load number %d", n), limit, func() bool { return len(r.loads()) >= n })
	return r.loads()[n-1]
}

func (r *groupScreenRig) waitState(t *testing.T, state string, limit time.Duration) {
	t.Helper()
	r.waitFor(t, "the screen to be "+state, limit, func() bool { return r.cast.playerState() == state })
}

func (r *groupScreenRig) press(state string) {
	r.cast.mu.Lock()
	if r.cast.appID == "" {
		r.cast.mu.Unlock()
		return
	}
	r.cast.state = state
	r.cast.runLocked(state == "PLAYING")
	sess := r.cast.session
	conns := slices.Clone(r.cast.conns)
	r.cast.mu.Unlock()
	for _, c := range conns {
		r.cast.sendMedia(c, 0, sess, state, "")
	}
}

func inGroupScreenRig(t *testing.T, test func(t *testing.T, rig *groupScreenRig)) {
	t.Helper()
	synctest.Test(t, func(t *testing.T) {
		vn := newVirtNet()
		restore := vn.installHooks()
		oldTransport := http.DefaultTransport
		http.DefaultTransport = &http.Transport{DialContext: vn.DialContext, DisableKeepAlives: true}
		proxy, err := stream.NewProxy("127.0.0.1", 0)
		if err != nil {
			t.Fatal(err)
		}
		ln, err := vn.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		lyrion := newGroupScreenLyrion()
		srv := &http.Server{Handler: lyrion}
		go func() { _ = srv.Serve(ln) }()
		cfg := config.Default()
		cfg.BindIP, cfg.LMSHost, cfg.LMSHTTPPort = "127.0.0.1", "127.0.0.1", ln.Addr().(*net.TCPAddr).Port
		cast := newSimCast(t, vn, 0.5)
		rig := &groupScreenRig{
			syncRig: &syncRig{vn: vn},
			lyrion:  lyrion,
			cast:    cast,
			proxy:   proxy,
			groups:  []string{testGroupMAC},
		}
		s := NewScreen(context.Background(), config.DeviceConfig{Name: "Kjokken Skjerm"}, "Google Nest Hub", proxy,
			func() *config.Config { return cfg }, func() bool { return false }, func(mdns.HealthResult) {})
		s.SetGroups(func(mac string) []string {
			if strings.EqualFold(mac, testSingleMAC) {
				rig.groupsMu.Lock()
				defer rig.groupsMu.Unlock()
				return slices.Clone(rig.groups)
			}
			return nil
		})
		s.UpdateEndpoint("127.0.0.1", cast.port)
		s.Follow(testSingleMAC)
		rig.screen = s
		defer func() {
			s.Close()
			cast.close()
			time.Sleep(time.Minute)
			_ = srv.Close()
			_ = proxy.Close()
			http.DefaultTransport = oldTransport
			restore()
			synctest.Wait()
		}()
		test(t, rig)
	})
}

func TestScreenGroupShowsTrackAndRadioClock(t *testing.T) {
	inGroupScreenRig(t, func(t *testing.T, r *groupScreenRig) {
		r.lyrion.zone = time.Hour
		r.lyrion.set(testSingleMAC, "pause", "Old Kitchen Track", 300, 10)
		r.lyrion.set(testGroupMAC, "play", "Group Song", 1800, 120)

		l := r.waitLoads(t, 1, 8*time.Second)
		if l.Media.Metadata.Title != "Group Song" || l.Media.StreamType != "BUFFERED" || l.Media.Duration != 1800 {
			t.Fatalf("unexpected group track load: %+v", l.Media)
		}

		// Radio in the group should show time of day (LIVE) just like single room.
		r.lyrion.set(testGroupMAC, "play", "NRK P1", 0, 50)
		l2 := r.waitLoads(t, 2, 8*time.Second)
		if l2.Media.Metadata.Title != "NRK P1" || l2.Media.StreamType != "LIVE" || math.Abs(l2.CurrentTime-r.lyrion.clock()) > 3 {
			t.Fatalf("unexpected group radio load: %+v (clock=%v)", l2, r.lyrion.clock())
		}
	})
}

// While a group is active, the screen may pause it, but pressing play on the screen must never
// start the group and must pause the screen again.
func TestScreenGroupPauseAllowedPlayRefused(t *testing.T) {
	inGroupScreenRig(t, func(t *testing.T, r *groupScreenRig) {
		r.lyrion.set(testGroupMAC, "play", "Group Song", 6000, 0)
		r.waitLoads(t, 1, 8*time.Second)
		time.Sleep(10 * time.Second)

		// Pause on the screen -> pauses the group in Lyrion, not the single room.
		r.press("PAUSED")
		time.Sleep(5 * time.Second)
		want := []playerCmd{{mac: testGroupMAC, cmd: "pause 1"}}
		if got := r.lyrion.got(); !slices.Equal(got, want) {
			t.Fatalf("commands after screen pause: %+v, want %+v", got, want)
		}

		// Press play on the screen -> must NOT send play to Lyrion, and must re-pause screen.
		r.press("PLAYING")
		time.Sleep(10 * time.Second)
		if got := r.lyrion.got(); !slices.Equal(got, want) {
			t.Fatalf("screen play started a group! commands = %+v, want %+v", got, want)
		}
		r.waitState(t, "PAUSED", 2*time.Second)

		// Press play again after settle -> still refused and re-paused.
		r.press("PLAYING")
		time.Sleep(10 * time.Second)
		if got := r.lyrion.got(); !slices.Equal(got, want) {
			t.Fatalf("second screen play started a group! commands = %+v", got)
		}
		r.waitState(t, "PAUSED", 2*time.Second)
	})
}

// Switching between group and single room during pause discards prior press state so an old press
// never starts anything, and once back on the single room, pause/play targets the single room.
func TestScreenGroupSwitchDuringPauseDiscardsOldPress(t *testing.T) {
	inGroupScreenRig(t, func(t *testing.T, r *groupScreenRig) {
		// Start on single room, pause on screen (sets agreed=true, touched=true).
		r.lyrion.set(testSingleMAC, "play", "Shared Track", 6000, 10)
		r.waitLoads(t, 1, 8*time.Second)
		time.Sleep(10 * time.Second)
		r.press("PAUSED")
		time.Sleep(5 * time.Second)

		// Now the group starts playing the exact same track while single room is paused.
		// Slow the screen so a stale PLAYING arrives while the new load is in flight.
		r.cast.mu.Lock()
		r.cast.work = 2 * time.Second
		r.cast.mu.Unlock()
		r.lyrion.set(testGroupMAC, "play", "Shared Track", 6000, 10)
		time.Sleep(2500 * time.Millisecond)
		r.press("PLAYING") // stale press before new display has settled
		r.waitLoads(t, 2, 12*time.Second)
		time.Sleep(10 * time.Second)

		// Only the initial single-room pause should have been sent; the stale press must NOT have sent play.
		want := []playerCmd{{mac: testSingleMAC, cmd: "pause 1"}}
		if got := r.lyrion.got(); !slices.Equal(got, want) {
			t.Fatalf("stale press leaked across switch to group: %+v, want %+v", got, want)
		}

		// Pause the group from Lyrion, then start the single room during the group's pause.
		r.cast.mu.Lock()
		r.cast.work = 0
		r.cast.mu.Unlock()
		r.lyrion.setMode(testGroupMAC, "pause")
		r.waitState(t, "PAUSED", 12*time.Second)
		time.Sleep(5 * time.Second)

		r.lyrion.set(testSingleMAC, "play", "Solo Back", 6000, 20)
		l3 := r.waitLoads(t, 3, 10*time.Second)
		if l3.Media.Metadata.Title != "Solo Back" {
			t.Fatalf("expected Solo Back load, got %+v", l3.Media)
		}
		time.Sleep(10 * time.Second)

		// Now pause and play on the screen must target the single room (and play IS allowed again).
		r.press("PAUSED")
		time.Sleep(5 * time.Second)
		r.press("PLAYING")
		time.Sleep(5 * time.Second)
		want = append(want,
			playerCmd{mac: testSingleMAC, cmd: "pause 1"},
			playerCmd{mac: testSingleMAC, cmd: "play"},
		)
		if got := r.lyrion.got(); !slices.Equal(got, want) {
			t.Fatalf("commands after returning to single room: %+v, want %+v", got, want)
		}
	})
}

// A slow screen (> 3 s) must not trigger spurious commands during group playback, pause, or switch.
func TestScreenGroupSlowScreenOver3s(t *testing.T) {
	inGroupScreenRig(t, func(t *testing.T, r *groupScreenRig) {
		r.cast.mu.Lock()
		r.cast.lag = 4 * time.Second
		r.cast.mu.Unlock()

		r.lyrion.set(testGroupMAC, "play", "Slow Group", 6000, 0)
		r.waitLoads(t, 1, 20*time.Second)
		time.Sleep(15 * time.Second)

		r.lyrion.setMode(testGroupMAC, "pause")
		time.Sleep(25 * time.Second)
		r.lyrion.setMode(testGroupMAC, "play")
		time.Sleep(25 * time.Second)
		r.lyrion.setMode(testGroupMAC, "pause")
		time.Sleep(25 * time.Second)

		if got := r.lyrion.got(); len(got) != 0 {
			t.Fatalf("slow screen triggered unexpected Lyrion commands: %+v", got)
		}

		// Explicit play press on the slow paused group screen must still not start the group.
		r.press("PLAYING")
		time.Sleep(25 * time.Second)
		if got := r.lyrion.got(); len(got) != 0 {
			t.Fatalf("play press on slow group screen sent commands: %+v", got)
		}
		r.waitState(t, "PAUSED", 15*time.Second)
	})
}

// If Lyrion fails to answer a status query for a group, the screen stays as it is and does not
// treat the error as stop.
func TestScreenGroupLyrionErrorKeepsScreenAsIs(t *testing.T) {
	inGroupScreenRig(t, func(t *testing.T, r *groupScreenRig) {
		r.lyrion.set(testGroupMAC, "play", "Group Steady", 6000, 0)
		r.waitLoads(t, 1, 8*time.Second)
		time.Sleep(10 * time.Second)

		r.lyrion.setFail(testGroupMAC, true)
		time.Sleep(2 * time.Minute) // longer than 45s screenAfterStop

		if app := r.cast.currentApp(); app == "" {
			t.Fatal("screen closed when Lyrion failed to answer about the group")
		}
		if st := r.cast.playerState(); st != "PLAYING" {
			t.Fatalf("screen state = %q while Lyrion failed on group, want PLAYING", st)
		}

		r.lyrion.setFail(testGroupMAC, false)
		time.Sleep(10 * time.Second)
		if got := r.lyrion.got(); len(got) != 0 {
			t.Fatalf("unexpected Lyrion commands: %+v", got)
		}
	})
}

// When the group display expires (after 45s stop or 5m pause) and closes, v.active resets to v.follow.
func TestScreenGroupExpiresResetsActiveToFollow(t *testing.T) {
	for name, tc := range map[string]struct {
		mode string
		wait time.Duration
	}{
		"stop":  {mode: "stop", wait: time.Minute},
		"pause": {mode: "pause", wait: 6 * time.Minute},
	} {
		t.Run(name, func(t *testing.T) {
			inGroupScreenRig(t, func(t *testing.T, r *groupScreenRig) {
				r.lyrion.set(testGroupMAC, "play", "Group Expire", 6000, 0)
				r.waitLoads(t, 1, 8*time.Second)
				time.Sleep(10 * time.Second)

				r.lyrion.setMode(testGroupMAC, tc.mode)
				time.Sleep(tc.wait)
				if app := r.cast.currentApp(); app != "" {
					t.Fatalf("screen still open after group %s expired", tc.mode)
				}

				// After expiry, single-room playback and pause/play work normally.
				r.lyrion.set(testSingleMAC, "play", "After Expire", 6000, 0)
				l := r.waitLoads(t, 2, 8*time.Second)
				if l.Media.Metadata.Title != "After Expire" {
					t.Fatalf("unexpected load after expiry: %+v", l.Media)
				}
				time.Sleep(10 * time.Second)
				r.press("PAUSED")
				time.Sleep(5 * time.Second)
				r.press("PLAYING")
				time.Sleep(5 * time.Second)
				want := []playerCmd{
					{mac: testSingleMAC, cmd: "pause 1"},
					{mac: testSingleMAC, cmd: "play"},
				}
				if got := r.lyrion.got(); !slices.Equal(got, want) {
					t.Fatalf("commands after expiry: %+v, want %+v", got, want)
				}
			})
		})
	}
}

// When the followed player is removed from the active group (DEVICE_REMOVED), the screen closes
// the group display and returns to following the single player.
func TestScreenGroupDeviceRemovedClosesView(t *testing.T) {
	inGroupScreenRig(t, func(t *testing.T, r *groupScreenRig) {
		r.lyrion.set(testGroupMAC, "play", "Group Before Remove", 6000, 0)
		r.waitLoads(t, 1, 8*time.Second)
		time.Sleep(10 * time.Second)

		r.setGroups() // DEVICE_REMOVED removed the kitchen speaker from the group
		time.Sleep(10 * time.Second)
		if app := r.cast.currentApp(); app != "" {
			t.Fatal("expected screen to close when followed device was removed from the active group")
		}
		if got := r.lyrion.got(); len(got) != 0 {
			t.Fatalf("unexpected Lyrion commands: %+v", got)
		}
	})
}

// End-to-end check that a Google Cast Group Player whose device never replies to multizone
// GET_STATUS still connects and operates with zero delay and zero errors.
func TestPlayerGroupNoMultizoneReplyPlaysNormally(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		vn := newVirtNet()
		restore := vn.installHooks()
		defer restore()
		proxy, err := stream.NewProxy("127.0.0.1", 0)
		if err != nil {
			t.Fatal(err)
		}
		defer proxy.Close()
		cast := newSimCast(t, vn, 0.4)
		defer cast.close()

		cfg := config.Default()
		dev := config.DeviceConfig{
			UDN:     "9985d4b5-b608-4a87-a8e3-980ba132d465",
			Name:    "OPPE OG NEDE",
			Model:   "Google Cast Group",
			MAC:     testGroupMAC,
			Enabled: true,
		}
		gp, err := NewPlayer(cfg, dev, proxy)
		if err != nil {
			t.Fatalf("NewPlayer group: %v", err)
		}
		gp.UpdateEndpoint("127.0.0.1", cast.port, mdns.HealthResult{CastPortOK: true, HealthState: "ready"})

		if err := gp.cast.EnsureConnected(context.Background()); err != nil {
			t.Fatalf("group EnsureConnected: %v", err)
		}
		defer gp.cast.Disconnect()
		time.Sleep(500 * time.Millisecond)
		if gp.HasMember("6002cda8908531103e56e66dfade68b2") {
			t.Fatal("expected no members when multizone did not reply")
		}
		if err := gp.cast.Load(context.Background(), castv2.LoadRequest{
			ContentID:   "http://127.0.0.1:49200/stream/test.flac",
			ContentType: "audio/flac",
			Autoplay:    true,
		}); err != nil {
			t.Fatalf("group Load failed without multizone reply: %v", err)
		}
	})
}
