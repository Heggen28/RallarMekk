package bridge

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"math/rand/v2"
	"net"
	"net/http"
	"slices"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"trmcast/internal/config"
	"trmcast/internal/mdns"
	"trmcast/internal/stream"
)

// screenLyrion is a Lyrion with one player that a screen follows.
type screenLyrion struct {
	mu          sync.Mutex
	mode        string
	title       string
	artist      string
	duration    float64
	artwork     string
	remote      int
	liveKnown   bool
	live        bool
	pending     bool
	liveArtwork string
	pos         float64
	posAt       time.Time
	stuck       bool      // the player has not got going
	deaf        bool      // commands have no effect
	hang        time.Time // no answer until then
	noClock     bool
	zone        time.Duration
	commands    []string
}

func (l *screenLyrion) positionLocked() float64 {
	if l.mode != "play" || l.stuck {
		return l.pos
	}
	return l.pos + time.Since(l.posAt).Seconds()
}

// clock is the local time where Lyrion is, in seconds since midnight.
func (l *screenLyrion) clock() float64 {
	now := time.Now().UTC().Add(l.zone)
	return now.Sub(now.Truncate(24 * time.Hour)).Seconds()
}

func (l *screenLyrion) set(mode, title string, duration, pos float64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.mode, l.title, l.duration, l.pos, l.posAt = mode, title, duration, pos, time.Now()
}

func (l *screenLyrion) setMode(mode string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.pos = l.positionLocked()
	l.mode, l.posAt = mode, time.Now()
}

func (l *screenLyrion) setStuck(on bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.pos = l.positionLocked()
	l.stuck, l.posAt = on, time.Now()
}

func (l *screenLyrion) setHang(until time.Time) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.hang = until
}

func (l *screenLyrion) got() []string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return slices.Clone(l.commands)
}

func (l *screenLyrion) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Params []any `json:"params"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)
	words, _ := req.Params[1].([]any)
	l.mu.Lock()
	hang := l.hang
	l.mu.Unlock()
	time.Sleep(time.Until(hang))
	if words[0] == "trmcast" {
		if len(words) > 1 && words[1] == "live" {
			l.mu.Lock()
			known, live, pending, art := l.liveKnown, l.live, l.pending, l.liveArtwork
			l.mu.Unlock()
			if !known {
				_, _ = io.WriteString(w, `{"result":{}}`)
				return
			}
			liveInt, pendInt := 0, 0
			if live {
				liveInt = 1
			}
			if pending {
				pendInt = 1
			}
			res := map[string]any{"live": liveInt, "pending": pendInt}
			if art != "" {
				res["artwork_url"] = art
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"result": res})
			return
		}
		if l.noClock {
			_, _ = io.WriteString(w, `{"result":{}}`)
			return
		}
		_, _ = fmt.Fprintf(w, `{"result":{"seconds":%f}}`, l.clock())
		return
	}
	if words[0] != "status" {
		text := strings.TrimSpace(fmt.Sprintln(words...))
		l.mu.Lock()
		l.commands = append(l.commands, text)
		l.mu.Unlock()
		l.mu.Lock()
		deaf := l.deaf
		l.mu.Unlock()
		switch {
		case deaf:
		case text == "pause 1":
			l.setMode("pause")
		case text == "play":
			l.setMode("play")
		}
		_, _ = io.WriteString(w, `{"result":{}}`)
		return
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	art := l.artwork
	if art == "" {
		art = "/imageproxy/x/image.png"
	}
	artist := l.artist
	if artist == "" {
		artist = "Artist"
	}
	entry := map[string]any{"title": l.title, "artist": artist, "duration": l.duration, "artwork_url": art}
	if l.remote != 0 {
		entry["remote"] = l.remote
	}
	_ = json.NewEncoder(w).Encode(map[string]any{"result": map[string]any{
		"mode": l.mode, "time": l.positionLocked(), "duration": l.duration,
		"playlist_loop": []any{entry},
	}})
}

type screenRig struct {
	*syncRig
	lyrion *screenLyrion
	cast   *simCast
	proxy  *stream.Proxy
}

func inScreenRig(t *testing.T, model string, test func(t *testing.T, rig *screenRig)) {
	t.Helper()
	synctest.Test(t, func(t *testing.T) {
		vn := newVirtNet()
		restore := vn.installHooks()
		oldTransport := http.DefaultTransport
		tr := &http.Transport{DialContext: vn.DialContext, DisableKeepAlives: true}
		http.DefaultTransport = tr
		proxy, err := stream.NewProxy("127.0.0.1", 0)
		if err != nil {
			t.Fatal(err)
		}
		ln, err := vn.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		lyrion := &screenLyrion{mode: "stop"}
		srv := &http.Server{Handler: lyrion}
		go func() { _ = srv.Serve(ln) }()
		cfg := config.Default()
		cfg.BindIP, cfg.LMSHost, cfg.LMSHTTPPort = "127.0.0.1", "127.0.0.1", ln.Addr().(*net.TCPAddr).Port
		cast := newSimCast(t, vn, 0.5)
		s := NewScreen(context.Background(), config.DeviceConfig{Name: "Skjerm"}, model, proxy,
			func() *config.Config { return cfg }, func() bool { return false }, func(mdns.HealthResult) {})
		s.UpdateEndpoint("127.0.0.1", cast.port)
		s.Follow("aa:bb:cc:00:00:01")
		defer func() {
			s.Close()
			cast.close()
			time.Sleep(time.Minute) // for a slow screen or a Lyrion that hangs
			_ = srv.Close()
			_ = proxy.Close()
			http.DefaultTransport = oldTransport
			restore()
			synctest.Wait()
		}()
		test(t, &screenRig{syncRig: &syncRig{vn: vn}, lyrion: lyrion, cast: cast, proxy: proxy})
	})
}

func (r *screenRig) loads() []castLoad {
	r.cast.mu.Lock()
	defer r.cast.mu.Unlock()
	return slices.Clone(r.cast.loads)
}

func (r *screenRig) waitLoads(t *testing.T, n int, limit time.Duration) castLoad {
	t.Helper()
	r.waitFor(t, fmt.Sprintf("load number %d", n), limit, func() bool { return len(r.loads()) >= n })
	return r.loads()[n-1]
}

func (r *screenRig) waitState(t *testing.T, state string, limit time.Duration) {
	t.Helper()
	r.waitFor(t, "the screen to be "+state, limit, func() bool { return r.cast.playerState() == state })
}

// press is a finger on the button of the screen.
func (r *screenRig) press(state string) {
	r.cast.mu.Lock()
	if r.cast.appID == "" {
		r.cast.mu.Unlock()
		return // no button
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

func (r *screenRig) expect(t *testing.T, loads int, commands ...string) {
	t.Helper()
	synctest.Wait()
	if n := len(r.loads()); n != loads {
		t.Errorf("%d loads, want %d", n, loads)
	}
	if got := r.lyrion.got(); !slices.Equal(got, commands) {
		t.Errorf("commands to Lyrion: %q, want %q", got, commands)
	}
	if n := r.cast.volCmdCount(); n > 0 {
		t.Errorf("the volume of the screen was set %d times", n)
	}
}

func TestScreenShowsTrack(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.set("play", "One", 3000, 60)
		l := r.waitLoads(t, 1, 8*time.Second)
		m := l.Media
		if m.Metadata.Title != "One" || m.Metadata.Artist != "Artist" || m.StreamType != "BUFFERED" || m.Duration != 3000 ||
			len(m.Metadata.Images) != 1 || !strings.HasSuffix(m.Metadata.Images[0].URL, "/imageproxy/x/image.png") ||
			!strings.HasSuffix(m.ContentID, "/silence/3000.mp3") || math.Abs(l.CurrentTime-60) > 3 {
			t.Errorf("wrong load: %+v", l)
		}
		time.Sleep(45 * time.Minute)
		r.expect(t, 1)
		r.lyrion.set("play", "Two", 200, 0)
		if l := r.waitLoads(t, 2, 4*time.Second); l.Media.Metadata.Title != "Two" || l.CurrentTime != 0 {
			t.Errorf("wrong load: %+v", l)
		}
	})
}

func TestScreenRadio(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.set("play", "Program", 0, 500)
		if m := r.waitLoads(t, 1, 8*time.Second).Media; m.StreamType != "LIVE" || !strings.HasSuffix(m.ContentID, "/silence/86400.mp3") {
			t.Errorf("wrong load: %+v", m)
		}
		time.Sleep(30 * time.Minute)
		r.expect(t, 1)
		r.lyrion.set("play", "Next program", 0, 0)
		r.waitLoads(t, 2, 4*time.Second)
		r.cast.emitIdle("FINISHED")
		r.waitLoads(t, 3, 4*time.Second)
	})
}

func (r *screenRig) expectClock(t *testing.T, l castLoad) {
	t.Helper()
	if l.Media.StreamType != "LIVE" || math.Abs(l.CurrentTime-r.lyrion.clock()) > 2.5 {
		t.Errorf("%s starts at %.0f s, the clock is %.0f s", l.Media.StreamType, l.CurrentTime, r.lyrion.clock())
	}
}

// A radio station shows the time of day.
func TestScreenRadioClock(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.zone = 13*time.Hour + 20*time.Minute
		r.lyrion.set("play", "Program", 0, 500)
		r.expectClock(t, r.waitLoads(t, 1, 8*time.Second))
		time.Sleep(time.Hour)
		r.expect(t, 1)

		// Paused on the screen, and started there again.
		r.press("PAUSED")
		time.Sleep(3 * time.Minute)
		r.expect(t, 1, "pause 1")
		r.press("PLAYING")
		r.expectClock(t, r.waitLoads(t, 2, 6*time.Second))
		r.waitState(t, "PLAYING", 4*time.Second)
		time.Sleep(20 * time.Minute)
		r.expect(t, 2, "pause 1", "play")

		// Paused in Lyrion, and started there again.
		r.lyrion.setMode("pause")
		r.waitState(t, "PAUSED", 8*time.Second)
		time.Sleep(2 * time.Minute)
		r.lyrion.setMode("play")
		r.expectClock(t, r.waitLoads(t, 3, 6*time.Second))
		time.Sleep(20 * time.Minute)
		r.expect(t, 3, "pause 1", "play")

		// Paused for so long that the screen is given back.
		r.lyrion.setMode("pause")
		time.Sleep(10 * time.Minute)
		r.lyrion.setMode("play")
		r.expectClock(t, r.waitLoads(t, 4, 8*time.Second))

		// Midnight.
		midnight := func() time.Duration { return time.Duration((86400 - r.lyrion.clock()) * float64(time.Second)) }
		time.Sleep(midnight() - 5*time.Second)
		r.expect(t, 4, "pause 1", "play")
		r.expectClock(t, r.waitLoads(t, 5, 8*time.Second))
		time.Sleep(time.Hour)
		r.expect(t, 5, "pause 1", "play")

		// The next midnight, on a screen that comes to the end of the file a little before that.
		time.Sleep(midnight() - 3*time.Second)
		r.cast.emitIdle("FINISHED")
		time.Sleep(4 * time.Second)
		r.cast.emitIdle("FINISHED")
		time.Sleep(6 * time.Second)
		n := len(r.loads())
		if l := r.loads()[n-1]; n > 8 || l.CurrentTime > 10 {
			t.Errorf("%d loads, the last one starts at %.0f s", n, l.CurrentTime)
		}
		time.Sleep(time.Hour)
		r.expect(t, n, "pause 1", "play")

		// Summer time.
		r.lyrion.zone += time.Hour
		r.expectClock(t, r.waitLoads(t, n+1, 16*time.Minute))
		time.Sleep(time.Hour)
		r.expect(t, n+1, "pause 1", "play")

		// Winter time.
		r.lyrion.zone -= time.Hour
		r.expectClock(t, r.waitLoads(t, n+2, 16*time.Minute))

		// From radio to a track and back.
		r.lyrion.set("play", "One", 200, 0)
		if l := r.waitLoads(t, n+3, 4*time.Second); l.Media.StreamType != "BUFFERED" || l.CurrentTime > 3 {
			t.Errorf("wrong load: %+v", l)
		}
		time.Sleep(time.Minute)
		r.lyrion.set("play", "Program", 0, 3)
		r.expectClock(t, r.waitLoads(t, n+4, 4*time.Second))
	})
}

// Without an answer from Lyrion about the time, the screen shows how long it has played.
func TestScreenRadioNoClock(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.noClock = true
		r.lyrion.set("play", "Program", 0, 500)
		if l := r.waitLoads(t, 1, 8*time.Second); l.CurrentTime != 0 || l.Media.StreamType != "LIVE" {
			t.Errorf("wrong load: %+v", l)
		}
		time.Sleep(30 * time.Minute)
		r.lyrion.setMode("pause")
		time.Sleep(time.Minute)
		r.lyrion.setMode("play")
		time.Sleep(time.Minute)
		r.expect(t, 1)
		r.waitState(t, "PLAYING", time.Second)
	})
}

// The same track again, and a jump in the track.
func TestScreenFollowsPosition(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.set("play", "One", 200, 0)
		r.waitLoads(t, 1, 8*time.Second)
		time.Sleep(198 * time.Second)
		r.cast.emitIdle("FINISHED")
		time.Sleep(3 * time.Second)
		r.lyrion.set("play", "One", 200, 0)
		r.waitLoads(t, 2, 9*time.Second)
		time.Sleep(20 * time.Second)
		r.lyrion.set("play", "One", 200, 120)
		if l := r.waitLoads(t, 3, 4*time.Second); math.Abs(l.CurrentTime-120) > 4 {
			t.Errorf("starts at %.0f s", l.CurrentTime)
		}
		time.Sleep(time.Minute)
		r.expect(t, 3)
	})
}

// A player can need a while to get going, and the time stands still.
func TestScreenSlowStart(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.set("play", "One", 200, 0)
		r.lyrion.setStuck(true)
		time.Sleep(25 * time.Second)
		r.expect(t, 1)
		r.lyrion.setStuck(false)
		time.Sleep(time.Minute)
		r.expect(t, 2)
	})
}

func TestScreenPausedInLyrion(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.set("play", "One", 600, 0)
		r.waitLoads(t, 1, 8*time.Second)
		time.Sleep(10 * time.Second)
		r.lyrion.setMode("pause")
		r.waitState(t, "PAUSED", 4*time.Second)
		time.Sleep(2 * time.Minute)
		r.lyrion.setMode("play")
		r.waitState(t, "PLAYING", 4*time.Second)
		time.Sleep(time.Minute)
		r.expect(t, 1)
		r.lyrion.setMode("pause")
		time.Sleep(6 * time.Minute)
		if app := r.cast.currentApp(); app != "" {
			t.Errorf("the screen is still in use: %s", app)
		}
		r.lyrion.setMode("play")
		r.waitLoads(t, 2, 4*time.Second)
		r.lyrion.setMode("stop")
		time.Sleep(50 * time.Second)
		if app := r.cast.currentApp(); app != "" {
			t.Errorf("the screen is still in use after a stop: %s", app)
		}
		r.expect(t, 2)
	})
}

// The button on the screen does the same to the player in Lyrion, no matter where it was paused and how
// long ago.
func TestScreenButton(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.set("play", "One", 6000, 0)
		r.waitLoads(t, 1, 8*time.Second)
		time.Sleep(10 * time.Second)
		var want []string
		for _, wait := range []time.Duration{time.Second, 10 * time.Second, 4 * time.Minute} {
			r.press("PAUSED")
			want = append(want, "pause 1")
			time.Sleep(wait)
			r.expect(t, 1, want...)
			r.press("PLAYING")
			want = append(want, "play")
			time.Sleep(30 * time.Second)
			r.expect(t, 1, want...)
			if state := r.cast.playerState(); state != "PLAYING" {
				t.Fatalf("the screen is %s after play", state)
			}

			r.lyrion.setMode("pause")
			r.waitState(t, "PAUSED", 4*time.Second)
			time.Sleep(4*time.Second + wait)
			r.press("PLAYING")
			want = append(want, "play")
			time.Sleep(30 * time.Second)
			r.expect(t, 1, want...)
		}
	})
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.set("play", "One", 6000, 0)
		r.waitLoads(t, 1, 8*time.Second)
		time.Sleep(10 * time.Second)
		r.lyrion.setMode("stop")
		time.Sleep(20 * time.Second)
		r.press("PLAYING")
		time.Sleep(time.Minute)
		r.expect(t, 1, "play")
	})
}

// Lyrion cannot always play when it is asked to, and then the screen must not go on.
func TestScreenButtonInVain(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.set("play", "One", 600, 0)
		r.waitLoads(t, 1, 8*time.Second)
		time.Sleep(10 * time.Second)
		r.press("PAUSED")
		time.Sleep(10 * time.Second)
		r.lyrion.mu.Lock()
		r.lyrion.deaf = true
		r.lyrion.mu.Unlock()
		r.press("PLAYING")
		time.Sleep(10 * time.Second)
		r.expect(t, 1, "pause 1", "play")
		if state := r.cast.playerState(); state != "PAUSED" {
			t.Errorf("the screen is %s", state)
		}
	})
}

// A screen that plays without anybody having pressed play must never start the music.
func TestScreenStartsByItself(t *testing.T) {
	for name, upset := range map[string]func(*screenRig){
		"just after the pause": func(r *screenRig) {
			time.Sleep(time.Second)
			r.press("PLAYING")
		},
		"while the connection was lost": func(r *screenRig) {
			time.Sleep(20 * time.Second)
			r.cast.setRefuse(true)
			r.cast.dropLinks()
			time.Sleep(time.Second)
			r.press("PLAYING")
			time.Sleep(20 * time.Second)
			r.cast.setRefuse(false)
		},
		"as the connection is back": func(r *screenRig) {
			time.Sleep(20 * time.Second)
			r.cast.dropLinks()
			r.press("PLAYING")
		},
		"after a restart": func(r *screenRig) {
			time.Sleep(20 * time.Second)
			r.cast.powerOff()
			time.Sleep(20 * time.Second)
			r.cast.powerOn(0.5)
			r.press("PLAYING")
		},
		"stubborn": func(r *screenRig) {
			for range 40 {
				time.Sleep(time.Second)
				r.press("PLAYING")
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
				r.lyrion.set("play", "One", 6000, 0)
				r.waitLoads(t, 1, 8*time.Second)
				time.Sleep(10 * time.Second)
				r.lyrion.setMode("pause")
				r.waitState(t, "PAUSED", 4*time.Second)
				upset(r)
				time.Sleep(time.Minute)
				r.expect(t, 1)
				if r.cast.currentApp() != "" && r.cast.playerState() == "PLAYING" {
					t.Error("the screen plays while the player is paused")
				}
			})
		})
	}
}

// A slow screen tells what it did seconds ago. That must not be taken for somebody pressing its button.
func TestScreenSlowAnswers(t *testing.T) {
	type slow struct {
		how string
		lag time.Duration
	}
	var cases []slow
	for _, how := range []string{"far away", "uneven", "busy"} {
		for _, lag := range []time.Duration{0, 1, 2, 3, 4, 5, 8, 14} {
			cases = append(cases, slow{how, lag * time.Second})
		}
	}
	for _, c := range cases {
		lag := c.lag
		t.Run(fmt.Sprint(c.how, " ", lag), func(t *testing.T) {
			for seed := range uint64(8) {
				inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
					rnd := rand.New(rand.NewPCG(seed, uint64(lag)))
					r.lyrion.set("play", "One", 6000, 0)
					r.waitLoads(t, 1, 8*time.Second)
					time.Sleep(10 * time.Second)
					r.cast.mu.Lock()
					switch c.how {
					case "far away":
						r.cast.lag = lag
					case "uneven":
						mine := rand.New(rand.NewPCG(seed, 1))
						r.cast.jitter = func() time.Duration { return time.Duration(mine.Float64() * float64(lag)) }
					case "busy":
						r.cast.work = lag
					}
					r.cast.mu.Unlock()
					for i := range 60 {
						time.Sleep(time.Duration(rnd.Float64() * float64(8*time.Second)))
						if rnd.IntN(10) == 0 {
							r.lyrion.set("play", fmt.Sprintf("Track %d", i), 6000, 0)
						} else {
							r.lyrion.setMode([]string{"play", "pause"}[rnd.IntN(2)])
						}
					}
					time.Sleep(time.Minute)
					if got := r.lyrion.got(); len(got) > 0 {
						t.Errorf("seed %d: commands to Lyrion although nobody touched the screen: %q", seed, got)
					}

					// It still ends up like the room, and the button still works.
					r.lyrion.set("play", "Last", 6000, 0)
					time.Sleep(time.Minute)
					if lag > 5*time.Second {
						return // too slow to be of any use
					}
					r.waitState(t, "PLAYING", time.Second)
					r.press("PAUSED")
					time.Sleep(30 * time.Second)
					r.press("PLAYING")
					time.Sleep(30 * time.Second)
					if got := r.lyrion.got(); !slices.Equal(got, []string{"pause 1", "play"}) {
						t.Errorf("seed %d: commands to Lyrion after pause and play on the screen: %q", seed, got)
					}
					r.waitState(t, "PLAYING", time.Second)
				})
			}
		})
	}
}

// A press must not be carried out by a Lyrion that wakes up long afterwards.
func TestScreenButtonLyrionHangs(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.set("play", "One", 6000, 0)
		r.waitLoads(t, 1, 8*time.Second)
		time.Sleep(10 * time.Second)
		r.lyrion.setMode("pause")
		time.Sleep(20 * time.Second)
		r.lyrion.setHang(time.Now().Add(90 * time.Second))
		r.press("PLAYING")
		time.Sleep(4 * time.Minute)
		r.expect(t, 1)
		if state := r.cast.playerState(); state == "PLAYING" {
			t.Error("the screen plays while the player is paused")
		}
	})
}

// TrmCast can end without closing its player on the screen. The next one closes it or takes it over.
func TestScreenLeftBehind(t *testing.T) {
	for _, mode := range []string{"stop", "pause", "play"} {
		for _, own := range []bool{true, false} {
			t.Run(fmt.Sprint(mode, " ", own), func(t *testing.T) {
				inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
					r.cast.takeoverOtherSender(false)
					r.cast.mu.Lock()
					r.cast.media = "http://192.0.2.9:80/silence/600.mp3"
					if own {
						r.cast.media = fmt.Sprintf("http://127.0.0.1:%d/silence/600.mp3", r.proxy.Port())
					}
					r.cast.mu.Unlock()
					r.lyrion.set(mode, "One", 6000, 0)
					time.Sleep(time.Minute)
					want := 0
					if own && mode == "play" {
						want = 1
					}
					r.expect(t, want)
					if open := r.cast.currentApp() != ""; open != (!own || mode == "play") {
						t.Errorf("the player on the screen is open: %v", open)
					}
				})
			})
		}
	}
}

func TestScreenInUseByOthers(t *testing.T) {
	for name, take := range map[string]func(*simCast){
		"app":    func(c *simCast) { c.takeoverOtherApp(0.5) },
		"sender": func(c *simCast) { c.takeoverOtherSender(false) },
	} {
		t.Run(name, func(t *testing.T) {
			inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
				r.lyrion.set("play", "One", 600, 0)
				r.waitLoads(t, 1, 8*time.Second)
				time.Sleep(10 * time.Second)
				take(r.cast)
				time.Sleep(time.Minute)
				r.lyrion.set("play", "Two", 600, 0)
				time.Sleep(time.Minute)
				r.expect(t, 1)
				if r.cast.countCmd("PAUSE")+r.cast.countCmd("STOP") > 0 {
					t.Error("the others were disturbed")
				}
				r.cast.quitApp()
				r.waitLoads(t, 2, 20*time.Second)
			})
		})
	}
}

func TestScreenClosedByUser(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.set("play", "One", 600, 0)
		r.waitLoads(t, 1, 8*time.Second)
		time.Sleep(10 * time.Second)
		r.cast.quitApp()
		time.Sleep(2 * time.Minute)
		r.expect(t, 1)
		r.lyrion.set("play", "Two", 600, 0)
		r.waitLoads(t, 2, 4*time.Second)
	})
}

// A Nest Hub says that it is in standby even while it shows something. A television that says so is off.
func TestScreenStandby(t *testing.T) {
	for model, want := range map[string]int{"Google Nest Hub": 1, "Chromecast": 0} {
		t.Run(model, func(t *testing.T) {
			inScreenRig(t, model, func(t *testing.T, r *screenRig) {
				r.cast.mu.Lock()
				r.cast.standby = true
				r.cast.mu.Unlock()
				r.lyrion.set("play", "One", 6000, 0)
				time.Sleep(20 * time.Minute)
				r.expect(t, want)
			})
		})
	}
}

// Live radio keeps LIVE + time-of-day clock + station/programme artwork even when another plugin
// injects a song duration and song cover, and pure duration jitter causes no reload.
func TestScreenLiveOverridesDurationAndCover(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.zone = 15*time.Hour + 14*time.Minute
		r.lyrion.mu.Lock()
		r.lyrion.remote = 1
		r.lyrion.liveKnown = true
		r.lyrion.live = true
		r.lyrion.artwork = "/imageproxy/song-cover/image.png"
		r.lyrion.liveArtwork = "/imageproxy/p4-station-logo/image.png"
		r.lyrion.mu.Unlock()
		r.lyrion.set("play", "Pink Cadillac", 262, 40)

		l := r.waitLoads(t, 1, 8*time.Second)
		r.expectClock(t, l)
		if !strings.HasSuffix(l.Media.ContentID, "/silence/86400.mp3") {
			t.Errorf("want 24h live silence, got %s", l.Media.ContentID)
		}
		if len(l.Media.Metadata.Images) != 1 || !strings.HasSuffix(l.Media.Metadata.Images[0].URL, "/imageproxy/p4-station-logo/image.png") {
			t.Errorf("want station logo, got %+v", l.Media.Metadata.Images)
		}

		// Changing only the reported song duration must not reload the screen.
		r.lyrion.set("play", "Pink Cadillac", 245, 55)
		time.Sleep(30 * time.Second)
		r.expect(t, 1)

		// Switching to a remote podcast (live=0) restores BUFFERED mode and podcast artwork.
		r.lyrion.mu.Lock()
		r.lyrion.live = false
		r.lyrion.artwork = "/imageproxy/podcast-ep/image.png"
		r.lyrion.liveArtwork = ""
		r.lyrion.mu.Unlock()
		r.lyrion.set("play", "Episode 1", 1800, 120)
		l2 := r.waitLoads(t, 2, 6*time.Second)
		if l2.Media.StreamType != "BUFFERED" || l2.Media.Duration != 1800 ||
			len(l2.Media.Metadata.Images) != 1 || !strings.HasSuffix(l2.Media.Metadata.Images[0].URL, "/imageproxy/podcast-ep/image.png") {
			t.Errorf("podcast load wrong: %+v", l2)
		}
	})
}

// While a brand-new NRK live session is fetching its first programme/song (pending=1), the screen
// waits instead of flashing a placeholder load.
func TestScreenPendingDefersFirstLoad(t *testing.T) {
	inScreenRig(t, "Google Nest Hub", func(t *testing.T, r *screenRig) {
		r.lyrion.zone = 15*time.Hour + 14*time.Minute
		r.lyrion.mu.Lock()
		r.lyrion.remote = 1
		r.lyrion.liveKnown = true
		r.lyrion.live = true
		r.lyrion.pending = true
		r.lyrion.liveArtwork = "plugins/TrmNrkRadio/html/images/icon.png"
		r.lyrion.mu.Unlock()
		r.lyrion.set("play", "NRK P1 Buskerud", 0, 0)

		time.Sleep(1500 * time.Millisecond)
		r.expect(t, 0)

		r.lyrion.mu.Lock()
		r.lyrion.pending = false
		r.lyrion.artist = "Irene Cara"
		r.lyrion.liveArtwork = "/imageproxy/sondag-i-nrk-p1/image.png"
		r.lyrion.mu.Unlock()
		r.lyrion.set("play", "Fame", 0, 2)

		l := r.waitLoads(t, 1, 6*time.Second)
		if l.Media.Metadata.Title != "Fame" || l.Media.Metadata.Artist != "Irene Cara" ||
			len(l.Media.Metadata.Images) != 1 || !strings.HasSuffix(l.Media.Metadata.Images[0].URL, "/imageproxy/sondag-i-nrk-p1/image.png") {
			t.Errorf("unexpected first load: %+v", l)
		}
		time.Sleep(10 * time.Second)
		r.expect(t, 1)
	})
}
