package bridge

import (
	"fmt"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"trmcast/internal/config"
)

// Tests with an artificial clock for 0.2.2.c7: Lyrion that hangs, a silence nobody could see, a track
// that ends while the link is gone, and volumes that Lyrion and the device do not agree on.

func inSyncRig(t *testing.T, rooms int, test func(rig *syncRig)) {
	t.Helper()
	synctest.Test(t, func(t *testing.T) {
		rig, done := newSyncRig(t, rooms, false)
		defer done()
		defer rig.lms.wake()
		rig.lms.goesOn = true
		test(rig)
	})
}

func (rig *syncRig) playOne(t *testing.T) *syncRoom {
	t.Helper()
	r := rig.rooms[0]
	rig.lms.sendPlay(r.mac, false, '1')
	rig.waitFor(t, "playback", 8*time.Second, func() bool { return rig.lms.roomHasEvent(r.mac, "STMs") })
	time.Sleep(5 * time.Second)
	return r
}

// Lyrion once hung for seven minutes. Nothing may start when it wakes up, whatever the rooms
// were doing, and however the wake falls between two attempts to connect.
func TestHungLyrion(t *testing.T) {
	for _, pressed := range []bool{false, true} {
		for extra := range 12 {
			t.Run(fmt.Sprintf("pressed=%v/%ds", pressed, 420+5*extra), func(t *testing.T) {
				inSyncRig(t, 5, func(rig *syncRig) {
					rig.setupFiveRooms(t)
					rig.lms.hang()
					time.Sleep(20 * time.Second)
					rig.rooms[2].cast.run(false) // The buffer is empty.
					time.Sleep(time.Duration(400+5*extra) * time.Second)
					if s := rig.rooms[2].cast.playerState(); s == "PLAYING" {
						t.Error("room 3 still has the track")
					}
					woke := time.Now()
					rig.lms.wake()
					if pressed { // while it was hanging
						time.Sleep(300 * time.Millisecond)
						rig.lms.sendUnpause(rig.rooms[0].mac)
						rig.lms.sendPlay(rig.rooms[4].mac, false, '1')
						rig.lms.sendPlay(rig.rooms[2].mac, false, '1')
					}
					time.Sleep(20 * time.Second)
					for _, i := range []int{0, 2, 4} {
						r := rig.rooms[i]
						if rig.lms.roomMode(r.mac) == "play" && r.player.slim.IsConnected() && pressed {
							t.Errorf("Lyrion believes that room %d plays: %s", r.id, rig.lms.roomEvents(r.mac))
						}
					}
					time.Sleep(3 * time.Minute)
					rig.assertSilentRooms(t, woke, 0, 1, 2, 3, 4)

					// Play works again.
					rig.lms.sendPlay(rig.rooms[4].mac, false, '1')
					rig.lms.sendUnpause(rig.rooms[1].mac)
					rig.waitFor(t, "playback after the hang", 10*time.Second, func() bool {
						return rig.rooms[4].cast.playerState() == "PLAYING" && rig.rooms[1].cast.playerState() == "PLAYING"
					})
				})
			})
		}
	}
}

// An alarm clock that goes off just as Lyrion wakes up is not old: Lyrion drops it itself after a minute.
func TestAlarmAfterHang(t *testing.T) {
	for _, secs := range []int{34, 40, 44} {
		t.Run(fmt.Sprint(secs), func(t *testing.T) {
			inSyncRig(t, 1, func(rig *syncRig) {
				r := rig.rooms[0]
				rig.lms.hang()
				time.Sleep(time.Duration(secs) * time.Second)
				rig.lms.alarmState = "active"
				rig.lms.wake()
				time.Sleep(100 * time.Millisecond)
				if n := strings.Count(rig.lms.roomEvents(r.mac), "HELO"); n != 1 {
					t.Fatalf("%d connections to Lyrion, and the alarm is lost on a new one", n)
				}
				rig.lms.sendPlay(r.mac, false, '1')
				rig.waitFor(t, "the alarm", 10*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
			})
		})
	}
}

// A short hang must not take away what was pressed, and neither must a normal restart of Lyrion.
func TestPlayAfterShortHang(t *testing.T) {
	inSyncRig(t, 1, func(rig *syncRig) {
		r := rig.rooms[0]
		rig.lms.hang()
		time.Sleep(15 * time.Second)
		rig.lms.wake()
		rig.lms.sendPlay(r.mac, false, '1')
		rig.waitFor(t, "playback", 5*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
	})
}

// A silence in the middle of a track that nobody could see, because the link was gone.
func TestSilenceWhileLinkIsGone(t *testing.T) {
	for _, c := range []struct {
		silent, gone time.Duration
		goesOn       bool
	}{
		{0, 25 * time.Second, true},
		{8 * time.Second, 25 * time.Second, true},
		{20 * time.Second, 26 * time.Second, false},
	} {
		t.Run(c.silent.String(), func(t *testing.T) {
			inSyncRig(t, 1, func(rig *syncRig) {
				r := rig.playOne(t)
				r.cast.setRefuse(true)
				r.cast.dropLinks()
				time.Sleep(2 * time.Second)
				if c.silent > 0 {
					r.cast.run(false)
					time.Sleep(c.silent)
					r.cast.run(true)
				}
				time.Sleep(c.gone - c.silent - 2*time.Second)
				r.cast.setRefuse(false)
				time.Sleep(6 * time.Second)
				if got := r.cast.playerState() == "PLAYING" && rig.lms.roomMode(r.mac) == "play"; got != c.goesOn {
					t.Fatalf("silent for %v: goes on = %v (%s)", c.silent, got, rig.lms.roomEvents(r.mac))
				}
			})
		})
	}
}

// The same with the link up: the device says that it plays, but the track stands still.
func TestTrackStandsStill(t *testing.T) {
	inSyncRig(t, 1, func(rig *syncRig) {
		r := rig.playOne(t)
		r.cast.run(false)
		time.Sleep(10 * time.Second)
		r.cast.run(true)
		time.Sleep(20 * time.Second)
		if r.cast.playerState() != "PLAYING" {
			t.Fatal("a short stop in the music ended it")
		}
		r.cast.run(false)
		time.Sleep(20 * time.Second)
		if r.cast.playerState() == "PLAYING" || rig.lms.roomMode(r.mac) != "stop" {
			t.Fatalf("still playing after 20 s of silence: %s", rig.lms.roomEvents(r.mac))
		}
	})
}

// The link is gone for some seconds just as a track ends. The next one follows if the silence was short.
func TestTrackEndsWhileLinkIsGone(t *testing.T) {
	for _, c := range []struct {
		name    string
		left    time.Duration // of the track when the link goes
		restart bool
		next    bool
	}{
		{"just ended", 4 * time.Second, false, true},
		{"ended long ago", 4*time.Second - 20*time.Second, false, false},
		{"in the middle", 60 * time.Second, false, false},
		{"the device restarted at the end", 4 * time.Second, true, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			inSyncRig(t, 1, func(rig *syncRig) {
				r := rig.playOne(t)
				rig.waitFor(t, "the whole track", 10*time.Second, func() bool {
					r.player.mu.Lock()
					defer r.player.mu.Unlock()
					return r.player.upstreamEOF
				})
				gone := 9 * time.Second
				if c.left < 0 {
					gone = 25 * time.Second
					time.Sleep(292*time.Second - 5*time.Second)
				} else {
					time.Sleep(300*time.Second - 5*time.Second - c.left)
				}
				loads := r.cast.countCmd("LOAD")
				r.cast.setRefuse(true)
				r.cast.dropLinks()
				time.Sleep(gone / 2)
				r.cast.mu.Lock()
				r.cast.state = "IDLE"
				r.cast.mu.Unlock()
				time.Sleep(gone / 2)
				if c.restart {
					r.cast.powerOff()
					r.cast.powerOn(1)
				}
				r.cast.setRefuse(false)
				time.Sleep(8 * time.Second)
				if got := r.cast.countCmd("LOAD") > loads; got != c.next {
					t.Fatalf("next track = %v (%s)", got, rig.lms.roomEvents(r.mac))
				}
				if !c.next && rig.lms.roomMode(r.mac) != "stop" {
					t.Fatalf("Lyrion was not stopped: %s", rig.lms.roomEvents(r.mac))
				}
			})
		})
	}
}

// With lms_only the volume on the device never reaches Lyrion, and every track starts at the one in Lyrion.
func TestVolumeOnlyFromLyrion(t *testing.T) {
	inSyncRig(t, 1, func(rig *syncRig) {
		r := rig.rooms[0]
		cfg := *rig.cfg
		cfg.VolumeMode = "lms_only"
		r.player.ApplyConfig(&cfg, config.DeviceConfig{})
		rig.playOne(t)
		r.cast.setDeviceVolume(0.8)
		time.Sleep(3 * time.Second)
		r.cast.emitIdle("FINISHED")
		rig.waitFor(t, "the next track", 5*time.Second, func() bool { return r.cast.countCmd("LOAD") == 2 })
		time.Sleep(3 * time.Second)
		if !stNear(r.cast.level(), 0.2) || rig.lms.roomVolume(r.mac) != 20 {
			t.Fatalf("the device is at %.2f and Lyrion at %d", r.cast.level(), rig.lms.roomVolume(r.mac))
		}
	})
}

// The volume is changed twice on the device, and then set back in Lyrion right away.
func TestVolumeSetBackInLyrion(t *testing.T) {
	for _, wait := range []time.Duration{100 * time.Millisecond, 700 * time.Millisecond, 1500 * time.Millisecond} {
		t.Run(wait.String(), func(t *testing.T) {
			inSyncRig(t, 1, func(rig *syncRig) {
				r := rig.playOne(t)
				echo := func(v int) {
					rig.waitFor(t, "the volume in Lyrion", time.Second, func() bool { return rig.lms.roomVolume(r.mac) == v })
					rig.lms.sendVolume(r.mac, v)
				}
				r.cast.setDeviceVolume(0.3)
				echo(30)
				r.cast.setDeviceVolume(0.5)
				echo(50)
				time.Sleep(wait)
				rig.lms.sendVolume(r.mac, 30)
				time.Sleep(3 * time.Second)
				if !stNear(r.cast.level(), 0.3) || rig.lms.roomVolume(r.mac) != 30 {
					t.Fatalf("the device is at %.2f and Lyrion at %d", r.cast.level(), rig.lms.roomVolume(r.mac))
				}
			})
		})
	}
}

// The log has to tell who changed the volume, and what started and stopped the music.
func TestLogTellsWhy(t *testing.T) {
	inSyncRig(t, 1, func(rig *syncRig) {
		out := captureLog(t)
		r := rig.playOne(t)
		rig.lms.sendVolume(r.mac, 25)
		rig.lms.sendVolume(r.mac, 30)
		time.Sleep(3 * time.Second)
		r.cast.setDeviceVolume(0.89)
		time.Sleep(3 * time.Second)
		rig.lms.sendPause(r.mac)
		time.Sleep(3 * time.Second)
		r.cast.setDeviceVolume(1)
		time.Sleep(3 * time.Second)
		rig.lms.sendUnpause(r.mac)
		time.Sleep(3 * time.Second)
		rig.lms.sendStop(r.mac)
		time.Sleep(3 * time.Second)
		text := out()
		for _, want := range []string{
			"Lyrion: start",
			"The music has started",
			"Volume 20 -> 30, set in Lyrion",
			"Volume 30 -> 89, set on the device and sent to Lyrion",
			"Lyrion: pause",
			"Volume 89 -> 100, reported by the device and not sent to Lyrion",
			"Lyrion: play after a pause",
			"Volume 100 -> 89, the device got the volume from Lyrion",
			"Lyrion: stop",
		} {
			if !slices.ContainsFunc(strings.Split(text, "\n"), func(line string) bool { return strings.HasSuffix(line, "] "+want) }) {
				t.Errorf("the log does not say %q", want)
			}
		}
		if t.Failed() {
			t.Log(text)
		}
	})
}

// A device that does not count the position in a radio station plays all the same.
func TestRadioWithoutPosition(t *testing.T) {
	inSyncRig(t, 1, func(rig *syncRig) {
		r := rig.rooms[0]
		rig.lms.sendPlay(r.mac, true, '1')
		rig.waitFor(t, "playback", 8*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
		time.Sleep(5 * time.Second)
		r.cast.run(false)
		time.Sleep(2 * time.Minute)
		r.cast.run(true)
		time.Sleep(20 * time.Second)
		if r.cast.playerState() != "PLAYING" {
			t.Fatalf("the radio was stopped: %s", rig.lms.roomEvents(r.mac))
		}
	})
}
