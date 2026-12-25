package bridge

import (
	"slices"
	"strings"
	"testing"
	"time"

	"trmcast/internal/mdns"
	"trmcast/internal/slimproto"
)

// Music must never start by itself. It once did: a speaker restarted
// during a pause, and the next track started. Each test here is one way to sound nobody asked for.
// They use the real time limits, and run at the same time.

// restart is a device that loses power and comes back with an empty receiver at its own volume.
func (f *fakeCast) restart(volume float64) {
	f.set(func() { f.running, f.session, f.state, f.volume = false, 0, "IDLE", volume })
	f.dropLinks()
}

// untouched checks that the device has got exactly these commands since it was new. Reading the status
// is allowed. The volume at the start of the first track is left out.
func (f *fakeCast) untouched(t *testing.T, want ...string) {
	t.Helper()
	got := f.sent("LAUNCH", "LOAD", "PLAY", "PAUSE", "STOP", "SET_VOLUME")
	if len(want) > 0 {
		got = got[slices.Index(got, "LOAD"):]
	}
	if !slices.Equal(got, want) {
		t.Fatalf("the device got %v, want %v", got, want)
	}
}

func (f *fakeCast) level() float64 {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.volume
}

// turn is somebody turning the knob, or a speaker that joins its group again.
func (f *fakeCast) turn(volume float64) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.volume = volume
	for _, c := range f.conns {
		f.status(c, 0)
	}
}

// finish is a track that has been played to its end.
func (f *fakeCast) finish() { f.end("FINISHED") }

func (f *fakeCast) end(reason string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.state = "IDLE"
	for _, c := range f.conns {
		f.media(c, 0, f.session, "IDLE", reason)
	}
}

// sent returns the commands of these kinds in the order the device got them.
func (f *fakeCast) sent(kinds ...string) []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.DeleteFunc(slices.Clone(f.log), func(s string) bool { return !slices.Contains(kinds, s) })
}

func setLyrionVolume(p *Player, v int) {
	g := uint32(lyrionGain(v))
	p.OnAudg(slimproto.AudgCommand{OldGainL: lyrionOldGain[v], Adjust: 1, GainL: g, GainR: g})
}

func near(a, b float64) bool { return a-b < 0.005 && b-a < 0.005 }

// since returns what Lyrion has heard after the first n events.
func (l *fakeLyrion) since(n int) string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return strings.Join(l.events[n:], ", ")
}

func (l *fakeLyrion) heard() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return len(l.events)
}

// starts reports whether anything in events can make Lyrion start music. STMd and STMn give the next
// track.
func starts(events string) bool {
	for _, e := range []string{"STMd", "STMn", `["time"`, `["playlist"`, `["play"`, `["pause","0"]`} {
		if strings.Contains(events, e) {
			return true
		}
	}
	return false
}

func silentStart(t *testing.T) (*Player, *fakeCast, *fakeLyrion) {
	t.Helper()
	t.Parallel()
	p, cast, lms, _ := startBridge(t)
	cast.set(func() { cast.volume = 0.2 })
	setLyrionVolume(p, 20)
	return p, cast, lms
}

func playing(t *testing.T) (*Player, *fakeCast, *fakeLyrion) {
	t.Helper()
	p, cast, lms := silentStart(t)
	lms.play(t)
	eventually(t, "playback", 5*time.Second, func() bool { return lms.has("STMs") })
	time.Sleep(1700 * time.Millisecond)
	return p, cast, lms
}

func paused(t *testing.T) (*Player, *fakeCast, *fakeLyrion) {
	t.Helper()
	p, cast, lms := playing(t)
	lms.strm(t, makeStrmSimple('p'))
	eventually(t, "pause", 3*time.Second, func() bool { return cast.playerState() == "PAUSED" })
	time.Sleep(2200 * time.Millisecond)
	return p, cast, lms
}

func TestSilenceRestartDuringPause(t *testing.T) {
	for _, c := range []struct {
		name     string
		eof      bool
		duration float64
	}{{"whole track received", true, 300}, {"part of the track received", false, 300}, {"radio", false, 0}} {
		t.Run(c.name, func(t *testing.T) {
			p, cast, lms := paused(t)
			p.mu.Lock()
			p.upstreamEOF, p.duration = c.eof, c.duration
			p.mu.Unlock()
			n := lms.heard()
			cast.restart(1)
			time.Sleep(7 * time.Second)
			if got := lms.since(n); got != "" {
				t.Fatalf("Lyrion was told %s during the pause", got)
			}
			cast.untouched(t, "LOAD", "PAUSE")

			lms.strm(t, makeStrmSimple('u'))
			eventually(t, "a request to continue", 6*time.Second, func() bool { return strings.Contains(lms.since(n), `cmd ["time","+0"]`) })
			lms.play(t)
			eventually(t, "playback", 5*time.Second, func() bool { return cast.count("LOAD") == 2 })
			if !near(cast.level(), 0.2) || strings.Contains(lms.all(), "mixer") {
				t.Fatalf("volume %.2f, Lyrion heard %s", cast.level(), lms.all())
			}
		})
	}
}

func TestSilenceRestartDuringPlayback(t *testing.T) {
	for _, eof := range []bool{true, false} {
		t.Run(map[bool]string{true: "whole track received", false: "part of the track received"}[eof], func(t *testing.T) {
			p, cast, lms := playing(t)
			p.mu.Lock()
			p.upstreamEOF = eof
			p.mu.Unlock()
			n := lms.heard()
			cast.restart(1)
			time.Sleep(6 * time.Second)
			// STMu makes Lyrion start the next track in a group that already has it ready.
			if got := lms.since(n); starts(got) || strings.Contains(got, "STMu") || !strings.Contains(got, `cmd ["stop"]`) || strings.Contains(got, "mixer") {
				t.Fatalf("Lyrion heard %s", got)
			}
			if cast.count("LOAD") != 1 {
				t.Fatal("the music started again")
			}
		})
	}
}

// The speaker loses power while it plays, and comes back long after.
func TestSilenceLongPowerCutDuringPlayback(t *testing.T) {
	_, cast, lms := playing(t)
	n := lms.heard()
	cast.set(func() { cast.refuse = true })
	cast.restart(1)
	eventually(t, "a stop in Lyrion", 40*time.Second, func() bool { return lms.has(`cmd ["stop"]`) })
	lms.strm(t, makeStrmSimple('q'))
	cast.set(func() { cast.refuse = false })
	time.Sleep(8 * time.Second)
	if got := lms.since(n); starts(got) || cast.count("LOAD") != 1 || cast.count("PLAY") != 0 {
		t.Fatalf("Lyrion heard %s, %d loads", got, cast.count("LOAD"))
	}
}

// The network is gone for a long time, but the speaker still has the track when it returns.
func TestSilenceLongNetworkCutDuringPlayback(t *testing.T) {
	_, cast, lms := playing(t)
	n := lms.heard()
	cast.set(func() { cast.refuse = true })
	cast.dropLinks()
	eventually(t, "a stop in Lyrion", 40*time.Second, func() bool { return lms.has(`cmd ["stop"]`) })
	lms.strm(t, makeStrmSimple('q'))
	cast.set(func() { cast.refuse = false })
	eventually(t, "a stop on the device", 10*time.Second, func() bool { return cast.playerState() == "IDLE" })
	if got := lms.since(n); starts(got) {
		t.Fatalf("Lyrion heard %s", got)
	}
}

func TestShortNetworkCutDuringPlayback(t *testing.T) {
	_, cast, lms := playing(t)
	n := lms.heard()
	cast.set(func() { cast.refuse = true })
	cast.dropLinks()
	time.Sleep(10 * time.Second)
	cast.set(func() { cast.refuse, cast.volume = false, 0.4 })
	eventually(t, "the volume from the device's buttons in Lyrion", 6*time.Second, func() bool { return lms.has(`cmd ["mixer","volume",40]`) })
	time.Sleep(30 * time.Second)
	if got := lms.since(n); got != `cmd ["mixer","volume",40]` || cast.playerState() != "PLAYING" || cast.count("LOAD") != 1 {
		t.Fatalf("Lyrion heard %s, the device is %s", got, cast.playerState())
	}
}

func TestSilenceDevicePlaysDuringPause(t *testing.T) {
	_, cast, lms := paused(t)
	n := lms.heard()
	cast.press("PLAYING")
	eventually(t, "a new pause on the device", 4*time.Second, func() bool { return cast.playerState() == "PAUSED" })
	time.Sleep(1500 * time.Millisecond)
	if got := lms.since(n); got != "" {
		t.Fatalf("Lyrion heard %s", got)
	}
}

func TestSilenceDeviceWillNotStayPaused(t *testing.T) {
	_, cast, lms := paused(t)
	n := lms.heard()
	for end := time.Now().Add(20 * time.Second); time.Now().Before(end) && cast.count("STOP") == 0; time.Sleep(500 * time.Millisecond) {
		cast.press("PLAYING")
	}
	time.Sleep(time.Second)
	if got := lms.since(n); got != "" || cast.playerState() != "IDLE" {
		t.Fatalf("Lyrion heard %s, the device is %s", got, cast.playerState())
	}
	lms.strm(t, makeStrmSimple('u'))
	eventually(t, "a request to continue", 6*time.Second, func() bool { return lms.has(`cmd ["time","+0"]`) })
}

// The media app on the device ends without a word about the track, and the connection stays open. Then
// the device restarts, hours later.
func TestSilenceAppEnds(t *testing.T) {
	for _, pause := range []bool{true, false} {
		t.Run(map[bool]string{true: "paused", false: "playing"}[pause], func(t *testing.T) {
			start := playing
			if pause {
				start = paused
			}
			p, cast, lms := start(t)
			p.cast.SetIdleTimeout(2 * time.Second)
			n := lms.heard()
			cast.set(func() { cast.running, cast.session, cast.state = false, 0, "IDLE" })
			cast.turn(1)
			eventually(t, "the connection to be closed", 8*time.Second, func() bool { return !p.CastConnected() })
			cast.restart(1)
			time.Sleep(6 * time.Second)
			got := lms.since(n)
			if starts(got) || strings.Contains(got, "mixer") || cast.count("LOAD") != 1 || (got == "") != pause {
				t.Fatalf("Lyrion heard %s", got)
			}
		})
	}
}

// A speaker that joins its group again changes the volume of the group without breaking the link.
func TestSilenceVolumeDuringPause(t *testing.T) {
	_, cast, lms := paused(t)
	n := lms.heard()
	cast.turn(1)
	time.Sleep(2 * time.Second)
	if got := lms.since(n); got != "" {
		t.Fatalf("Lyrion heard %s", got)
	}
	lms.strm(t, makeStrmSimple('u'))
	eventually(t, "playback", 5*time.Second, func() bool { return cast.count("PLAY") == 1 })
	if got := cast.sent("SET_VOLUME", "PLAY"); !slices.Equal(got[len(got)-2:], []string{"SET_VOLUME", "PLAY"}) || !near(cast.level(), 0.2) {
		t.Fatalf("the device got %v and has volume %.2f", got, cast.level())
	}
}

// A room that is not in use may be playing something else, also after a restart of Lyrion, which sends
// the volume of every room.
func TestSilenceVolumeWhileIdle(t *testing.T) {
	p, cast, lms := silentStart(t)
	time.Sleep(time.Second)
	setLyrionVolume(p, 20)
	time.Sleep(time.Second)
	cast.untouched(t)
	if cast.dials != 0 {
		t.Fatalf("connected %d times", cast.dials)
	}
	lms.play(t)
	eventually(t, "playback", 5*time.Second, func() bool { return lms.has("STMs") })
	if got := cast.sent("SET_VOLUME", "LOAD"); !slices.Equal(got, []string{"SET_VOLUME", "LOAD"}) || !near(cast.level(), 0.2) || strings.Contains(lms.all(), "mixer") {
		t.Fatalf("the device got %v, volume %.2f, Lyrion heard %s", got, cast.level(), lms.all())
	}
}

// Lyrion sends the next track to a paused player when the track ended just as somebody pressed pause.
func TestSilenceNextTrackDuringPause(t *testing.T) {
	_, cast, lms := paused(t)
	n := lms.heard()
	lms.strm(t, makeStrmStart(uint16(lms.port()), 'f', "/stream"))
	time.Sleep(3 * time.Second)
	if got := lms.since(n); cast.count("LOAD") != 1 || starts(got) {
		t.Fatalf("%d loads, Lyrion heard %s", cast.count("LOAD"), got)
	}
	lms.strm(t, makeStrmSimple('u'))
	eventually(t, "a request to continue", 6*time.Second, func() bool { return lms.has(`cmd ["time","+0"]`) })
	lms.play(t)
	eventually(t, "playback", 5*time.Second, func() bool { return cast.count("LOAD") == 2 })
}

// The next track is found long after the previous one ended.
func TestSilenceNextTrackAfterLongSilence(t *testing.T) {
	_, cast, lms := playing(t)
	cast.finish()
	eventually(t, "the end of the track in Lyrion", 3*time.Second, func() bool { return lms.has("STMu") })
	time.Sleep(32 * time.Second)
	lms.strm(t, makeStrmStart(uint16(lms.port()), 'f', "/stream"))
	eventually(t, "a stop in Lyrion", 5*time.Second, func() bool { return lms.has(`cmd ["stop"]`) })
	if cast.count("LOAD") != 1 {
		t.Fatal("the music started")
	}
}

// Somebody presses play while the speaker is away. Lyrion answers every failed track with the next
// one, so the music started when the speaker came back, however long that took.
func TestSilencePlayWhileDeviceIsAway(t *testing.T) {
	_, cast, lms := silentStart(t)
	cast.set(func() { cast.refuse = true })
	cast.dropLinks()
	lms.play(t)
	for end, n := time.Now().Add(55*time.Second), 0; time.Now().Before(end) && !lms.has(`cmd ["stop"]`); time.Sleep(50 * time.Millisecond) {
		if failed := strings.Count(lms.all(), "STMn"); failed > n {
			n = failed
			lms.play(t)
		}
	}
	if lms.has(`cmd ["stop"]`) {
		lms.strm(t, makeStrmSimple('q'))
	}
	cast.set(func() { cast.refuse = false })
	for end, n := time.Now().Add(8*time.Second), strings.Count(lms.all(), "STMn"); time.Now().Before(end); time.Sleep(50 * time.Millisecond) {
		if failed := strings.Count(lms.all(), "STMn"); failed > n {
			n = failed
			lms.play(t)
		}
	}
	if cast.count("LOAD") != 0 || !lms.has(`cmd ["stop"]`) {
		t.Fatalf("%d loads, Lyrion heard %s", cast.count("LOAD"), lms.all())
	}
}

func TestSilenceUnpauseWhileDeviceIsAway(t *testing.T) {
	_, cast, lms := paused(t)
	n := lms.heard()
	cast.set(func() { cast.refuse = true })
	cast.restart(1)
	time.Sleep(time.Second)
	lms.strm(t, makeStrmSimple('u'))
	eventually(t, "a stop in Lyrion", 40*time.Second, func() bool { return lms.has(`cmd ["stop"]`) })
	cast.set(func() { cast.refuse = false })
	time.Sleep(5 * time.Second)
	if got := lms.since(n); starts(got) || cast.count("LOAD") != 1 {
		t.Fatalf("Lyrion heard %s", got)
	}
}

func TestSilenceTurnedOff(t *testing.T) {
	p, cast, lms := paused(t)
	n := lms.heard()
	p.OnAude(false, false)
	eventually(t, "a stop on the device", 5*time.Second, func() bool { return cast.playerState() == "IDLE" && cast.count("STOP") == 1 })
	cast.restart(1)
	time.Sleep(6 * time.Second)
	if got := lms.since(n); got != "" {
		t.Fatalf("Lyrion heard %s", got)
	}
	cast.untouched(t, "LOAD", "PAUSE", "STOP")
	p.OnAude(true, true)
	lms.strm(t, makeStrmSimple('u'))
	eventually(t, "a request to continue", 6*time.Second, func() bool { return lms.has(`cmd ["time","+0"]`) })
}

func TestSilenceDeviceStopsPlaying(t *testing.T) {
	_, cast, lms := playing(t)
	n := lms.heard()
	cast.press("BUFFERING")
	eventually(t, "a stop in Lyrion", 20*time.Second, func() bool { return lms.has(`cmd ["stop"]`) })
	if got := lms.since(n); starts(got) {
		t.Fatalf("Lyrion heard %s", got)
	}
}

func TestSilenceErrorDuringPause(t *testing.T) {
	p, _, lms := paused(t)
	n := lms.heard()
	p.mu.Lock()
	gen := p.gen
	p.mu.Unlock()
	p.failTrack(gen, "test")
	p.finishTrack(gen, 1)
	time.Sleep(500 * time.Millisecond)
	if got := lms.since(n); got != "" {
		t.Fatalf("Lyrion heard %s", got)
	}
}

// Synchronised rooms get an unpause to start together, also a room that is not paused.
func TestSilenceUnpauseWithoutPause(t *testing.T) {
	_, cast, lms := playing(t)
	n := lms.heard()
	cast.set(func() { cast.refuse = true })
	cast.restart(1)
	cast.set(func() { cast.refuse = false })
	lms.strm(t, makeStrmSimple('u'))
	time.Sleep(5 * time.Second)
	if got := lms.since(n); starts(got) || cast.count("LOAD") != 1 {
		t.Fatalf("Lyrion heard %s", got)
	}
}

// A speaker group gets a new leader, at another address and without the track.
func TestSilenceGroupMoves(t *testing.T) {
	for _, pause := range []bool{true, false} {
		t.Run(map[bool]string{true: "paused", false: "playing"}[pause], func(t *testing.T) {
			start := playing
			if pause {
				start = paused
			}
			p, cast, lms := start(t)
			n := lms.heard()
			leader := newFakeCast(t)
			leader.set(func() { leader.volume = 1 })
			p.UpdateEndpoint("127.0.0.1", leader.port, mdns.HealthResult{HealthState: "ready"})
			time.Sleep(6 * time.Second)
			got := lms.since(n)
			if starts(got) || strings.Contains(got, "mixer") || leader.count("LOAD")+leader.count("PLAY") != 0 || cast.count("LOAD") != 1 {
				t.Fatalf("Lyrion heard %s", got)
			}
			if pause && got != "" {
				t.Fatalf("Lyrion heard %s", got)
			}
			leader.untouched(t)
		})
	}
}

// Lyrion restarts. TrmCast connects again, and says nothing that starts music.
func TestSilenceLyrionRestarts(t *testing.T) {
	for _, pause := range []bool{true, false} {
		t.Run(map[bool]string{true: "paused", false: "playing"}[pause], func(t *testing.T) {
			start := playing
			if pause {
				start = paused
			}
			_, cast, lms := start(t)
			n := lms.heard()
			lms.mu.Lock()
			_ = lms.conn.Close()
			lms.mu.Unlock()
			eventually(t, "a new connection", 8*time.Second, func() bool { return strings.Contains(lms.since(n), "SETD Stue") })
			if !strings.Contains(lms.all(), "HELO 0000") || !strings.Contains(lms.since(n), "HELO 4000") {
				t.Fatalf("Lyrion was not told that this is the same process: %s", lms.all())
			}
			lms.strm(t, makeStrmSimple('q')) // Lyrion's greeting
			eventually(t, "a stop on the device", 5*time.Second, func() bool { return cast.playerState() == "IDLE" })
			cast.restart(1)
			time.Sleep(6 * time.Second)
			if got := lms.since(n); starts(got) || strings.Contains(got, "mixer") || cast.count("LOAD") != 1 {
				t.Fatalf("Lyrion heard %s", got)
			}
		})
	}
}

// Synchronised rooms. Lyrion starts the group when every room has said that it is ready, and ignores
// pause until then.
func TestGroupIsReported(t *testing.T) {
	for _, group := range []bool{true, false} {
		t.Run(map[bool]string{true: "group", false: "one room"}[group], func(t *testing.T) {
			_, _, lms := silentStart(t)
			start := makeStrmStart(uint16(lms.port()), 'f', "/stream")
			if group {
				start[1] = '0'
			}
			lms.strm(t, makeStrmSimple('q'))
			lms.strm(t, start)
			eventually(t, "playback", 5*time.Second, func() bool { return lms.has("STMs") })
			if strings.Contains(lms.all(), "STMl, STMs") != group || lms.has("STMl") != group {
				t.Fatalf("Lyrion heard %s", lms.all())
			}
		})
	}
}

// Lyrion adjusts a synchronised room with a pause of some milliseconds, and sends no unpause after it.
func TestShortAdjustmentIsNotAPause(t *testing.T) {
	_, cast, lms := playing(t)
	n := lms.heard()
	pause := makeStrmSimple('p')
	pause[17] = 40
	lms.strm(t, pause)
	time.Sleep(time.Second)
	if got := lms.since(n); got != "" || cast.playerState() != "PLAYING" {
		t.Fatalf("Lyrion heard %s, the device is %s", got, cast.playerState())
	}
}

// Lyrion is turned off.
func TestDeviceStopsWithTrmCast(t *testing.T) {
	p, cast, lms := playing(t)
	n := lms.heard()
	p.Stop()
	if cast.playerState() != "IDLE" || starts(lms.since(n)) || strings.Contains(lms.since(n), "cmd") {
		t.Fatalf("the device is %s, Lyrion heard %s", cast.playerState(), lms.since(n))
	}
}

// The connection breaks during a pause, and then the device plays, because somebody uses it or by itself.
func TestSilenceDevicePlaysWithoutLinkDuringPause(t *testing.T) {
	_, cast, lms := paused(t)
	n := lms.heard()
	cast.set(func() { cast.refuse = true })
	cast.dropLinks()
	cast.set(func() { cast.state = "PLAYING" })
	time.Sleep(8 * time.Second)
	cast.set(func() { cast.refuse = false })
	eventually(t, "a new pause on the device", 8*time.Second, func() bool { return cast.playerState() == "PAUSED" })
	time.Sleep(1500 * time.Millisecond)
	cast.untouched(t, "LOAD", "PAUSE", "PAUSE")
	if got := lms.since(n); got != "" {
		t.Fatalf("Lyrion heard %s", got)
	}
	// And the pause can still be ended in Lyrion.
	lms.strm(t, makeStrmSimple('u'))
	eventually(t, "playback", 5*time.Second, func() bool { return cast.playerState() == "PLAYING" })
	if !near(cast.level(), 0.2) {
		t.Fatalf("volume %.2f", cast.level())
	}
}

// Somebody plays something else on the device while the room is paused in Lyrion.
func TestOtherMusicIsLeftAlone(t *testing.T) {
	for _, c := range []struct {
		name    string
		running bool
		link    bool
	}{{"same app, link broken", true, false}, {"other app, link broken", false, false}, {"same app", true, true}, {"other app", false, true}} {
		t.Run(c.name, func(t *testing.T) {
			_, cast, lms := paused(t)
			n := lms.heard()
			if !c.link {
				cast.dropLinks()
			}
			cast.set(func() { cast.running, cast.session, cast.volume = c.running, 70, 0.6 })
			cast.press("PLAYING")
			cast.turn(0.6)
			time.Sleep(12 * time.Second)
			cast.untouched(t, "LOAD", "PAUSE")
			if got := lms.since(n); got != "" || cast.playerState() != "PLAYING" || !near(cast.level(), 0.6) {
				t.Fatalf("Lyrion heard %s, the device is %s at %.2f", got, cast.playerState(), cast.level())
			}
		})
	}
}

// Screens have locked up before, so a device that does not answer is only asked now and then.
func TestFewAttemptsDuringPause(t *testing.T) {
	_, cast, _ := paused(t)
	cast.set(func() { cast.refuse, cast.dials = true, 0 })
	cast.dropLinks()
	time.Sleep(30 * time.Second)
	cast.mu.Lock()
	defer cast.mu.Unlock()
	if cast.dials < 2 || cast.dials > 9 {
		t.Fatalf("%d attempts in 30 s", cast.dials)
	}
}

// Somebody presses stop while TrmCast is asking Lyrion to continue a track.
func TestSilenceStopWhileContinuing(t *testing.T) {
	p, _, lms := playing(t)
	n := lms.heard()
	p.mu.Lock()
	gen := p.gen
	p.mu.Unlock()
	go p.continueTrack(gen)
	time.Sleep(50 * time.Millisecond)
	p.newGeneration()
	time.Sleep(500 * time.Millisecond)
	if got := lms.since(n); strings.Contains(got, "cmd") {
		t.Fatalf("Lyrion heard %s", got)
	}
}

// Somebody takes over the device while the room plays. After that, the volume in Lyrion is for the
// next track in this room, not for the music of the others.
func TestVolumeIsNotSentToOtherMusic(t *testing.T) {
	for _, c := range []struct {
		name    string
		running bool
	}{{"same app", true}, {"other app", false}} {
		t.Run(c.name, func(t *testing.T) {
			p, cast, lms := playing(t)
			n := lms.heard()
			if c.running {
				cast.end("INTERRUPTED")
			}
			cast.set(func() { cast.running, cast.session, cast.volume = c.running, 70, 0.13 })
			cast.press("PLAYING")
			cast.turn(0.13)
			eventually(t, "a stop in Lyrion", 10*time.Second, func() bool { return strings.Contains(lms.since(n), `cmd ["stop"]`) })
			sets := cast.count("SET_VOLUME")
			for v := 21; v <= 40; v++ {
				setLyrionVolume(p, v)
				time.Sleep(20 * time.Millisecond)
			}
			time.Sleep(time.Second)
			if got := lms.since(n); cast.count("SET_VOLUME") != sets || !near(cast.level(), 0.13) || strings.Contains(got, "mixer") {
				t.Fatalf("the device is at %.2f, Lyrion heard %s", cast.level(), got)
			}
			lms.play(t)
			eventually(t, "a new track", 5*time.Second, func() bool { return cast.count("LOAD") == 2 })
			if !near(cast.level(), 0.4) {
				t.Fatalf("the track started at %.2f", cast.level())
			}
		})
	}
}

// Muting makes Lyrion send the volume in many steps. The answers of a slow device come long after.
func TestVolumeStepsOnSlowDevice(t *testing.T) {
	p, cast, lms := playing(t)
	cast.set(func() { cast.volumeDelay = 500 * time.Millisecond })
	n := lms.heard()
	for v := 19; v >= 1; v-- {
		setLyrionVolume(p, v)
		time.Sleep(20 * time.Millisecond)
	}
	eventually(t, "silence", 3*time.Second, func() bool { return near(cast.level(), 0.01) })
	for v := 2; v <= 40; v++ {
		setLyrionVolume(p, v)
		time.Sleep(20 * time.Millisecond)
	}
	eventually(t, "the volume from Lyrion", 3*time.Second, func() bool { return near(cast.level(), 0.4) })
	time.Sleep(2500 * time.Millisecond)
	if got := lms.since(n); strings.Contains(got, "mixer") || !near(cast.level(), 0.4) {
		t.Fatalf("Lyrion heard %s, the device is at %.2f", got, cast.level())
	}
	// The buttons of the device still work.
	cast.turn(0.3)
	eventually(t, "the volume from the device", 3*time.Second, func() bool { return strings.Contains(lms.since(n), "mixer") })
}

// The volume is changed in Lyrion while the link is broken and the music goes on.
func TestVolumeAfterLinkCutWhilePlaying(t *testing.T) {
	p, cast, lms := playing(t)
	cast.set(func() { cast.refuse = true })
	cast.dropLinks()
	eventually(t, "the link to go down", 3*time.Second, func() bool { return !p.CastConnected() })
	n := lms.heard()
	setLyrionVolume(p, 35)
	time.Sleep(3 * time.Second)
	cast.set(func() { cast.refuse = false })
	eventually(t, "the volume from Lyrion", 8*time.Second, func() bool { return near(cast.level(), 0.35) })
	time.Sleep(2 * time.Second)
	if got := lms.since(n); strings.Contains(got, "cmd") {
		t.Fatalf("Lyrion heard %s", got)
	}
}

// Somebody turns up the device while the room is silent. Whatever happens to the link after that, the
// next sound comes at the volume in Lyrion.
func TestSilenceVolumeSetOnSilentDevice(t *testing.T) {
	drop := func(t *testing.T, p *Player, cast *fakeCast) {
		cast.dropLinks()
		eventually(t, "the link to go down", 3*time.Second, func() bool { return !p.CastConnected() })
		eventually(t, "the link to come back", 8*time.Second, p.CastConnected)
		time.Sleep(500 * time.Millisecond)
	}
	for _, c := range []struct {
		name string
		loud func(t *testing.T, p *Player, cast *fakeCast)
	}{
		{"link kept", func(t *testing.T, p *Player, cast *fakeCast) { cast.turn(0.8) }},
		{"one cut after", func(t *testing.T, p *Player, cast *fakeCast) { cast.turn(0.8); drop(t, p, cast) }},
		{"two cuts after", func(t *testing.T, p *Player, cast *fakeCast) { cast.turn(0.8); drop(t, p, cast); drop(t, p, cast) }},
		{"during the first of two cuts", func(t *testing.T, p *Player, cast *fakeCast) {
			cast.set(func() { cast.refuse = true })
			cast.dropLinks()
			cast.set(func() { cast.volume, cast.refuse = 0.8, false })
			eventually(t, "the link to come back", 8*time.Second, p.CastConnected)
			time.Sleep(500 * time.Millisecond)
			drop(t, p, cast)
		}},
		{"link still broken at play", func(t *testing.T, p *Player, cast *fakeCast) {
			cast.turn(0.8)
			drop(t, p, cast)
			cast.dropLinks()
			eventually(t, "the link to go down", 3*time.Second, func() bool { return !p.CastConnected() })
		}},
		{"right after a new volume in Lyrion", func(t *testing.T, p *Player, cast *fakeCast) {
			setLyrionVolume(p, 20)
			cast.turn(0.8)
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			p, cast, lms := paused(t)
			c.loud(t, p, cast)
			lms.strm(t, makeStrmSimple('u'))
			eventually(t, "playback", 5*time.Second, func() bool { return cast.playerState() == "PLAYING" })
			time.Sleep(1700 * time.Millisecond)
			got := cast.sent("SET_VOLUME", "PLAY")
			if !slices.Equal(got[len(got)-2:], []string{"SET_VOLUME", "PLAY"}) || !near(cast.level(), 0.2) || strings.Contains(lms.all(), "mixer") {
				t.Fatalf("the device got %v and is at %.2f, Lyrion heard %s", got, cast.level(), lms.all())
			}
		})
	}
	for _, how := range []string{"stopped", "stopped, link cut", "taken over"} {
		t.Run(how, func(t *testing.T) {
			_, cast, lms := playing(t)
			if how == "taken over" {
				cast.end("INTERRUPTED")
				eventually(t, "a stop in Lyrion", 5*time.Second, func() bool { return strings.Contains(lms.all(), `cmd ["stop"]`) })
			} else {
				lms.strm(t, makeStrmSimple('q'))
			}
			time.Sleep(500 * time.Millisecond)
			cast.turn(0.8)
			if how == "stopped, link cut" {
				cast.dropLinks()
				time.Sleep(4 * time.Second)
			}
			lms.play(t)
			eventually(t, "a new track", 5*time.Second, func() bool { return cast.count("LOAD") == 2 })
			if got := cast.sent("SET_VOLUME", "LOAD"); !slices.Equal(got[len(got)-2:], []string{"SET_VOLUME", "LOAD"}) || !near(cast.level(), 0.2) {
				t.Fatalf("the device got %v and is at %.2f", got, cast.level())
			}
		})
	}
}

// The link comes back in the moment somebody presses play after a pause.
func TestSilenceVolumeWhenLinkReturnsAtPlay(t *testing.T) {
	p, _, lms := paused(t)
	p.mu.Lock()
	p.paused, p.resuming = false, true // As in OnStrm, before runUnpause has sent anything.
	p.volStale, p.volHeld, p.volReported = true, 0.8, 0.2
	p.mu.Unlock()
	p.acceptVolume()
	time.Sleep(300 * time.Millisecond)
	p.mu.Lock()
	stale := p.volStale
	p.mu.Unlock()
	if !stale || strings.Contains(lms.all(), "mixer") {
		t.Fatalf("the volume of the device was accepted, Lyrion heard %s", lms.all())
	}
}

// The device changes its volume right before the first sound, just after it got the one from Lyrion.
func TestSilenceVolumeJumpsBeforeFirstSound(t *testing.T) {
	check := func(t *testing.T, cast *fakeCast, lms *fakeLyrion) {
		time.Sleep(3 * time.Second)
		if !near(cast.level(), 0.2) || cast.playerState() != "PLAYING" || strings.Contains(lms.all(), "mixer") {
			t.Fatalf("the device got %v, is %s at %.2f, Lyrion heard %s", cast.sent("SET_VOLUME", "LOAD", "PLAY"), cast.playerState(), cast.level(), lms.all())
		}
	}
	t.Run("new track", func(t *testing.T) {
		_, cast, lms := silentStart(t)
		cast.set(func() { cast.jumpTo = 0.8 })
		lms.play(t)
		check(t, cast, lms)
	})
	t.Run("after a pause", func(t *testing.T) {
		_, cast, lms := paused(t)
		cast.set(func() { cast.jumpTo = 0.8 })
		lms.strm(t, makeStrmSimple('u'))
		check(t, cast, lms)
	})
}
