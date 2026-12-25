package bridge

import (
	"fmt"
	"math"
	"math/rand"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"trmcast/internal/castv2"
)

func stNear(a, b float64) bool { return math.Abs(a-b) < 0.015 }

func runBothResumeModes(t *testing.T, fn func(t *testing.T, resumeOn bool)) {
	for _, resumeOn := range []bool{false, true} {
		name := "off"
		if resumeOn {
			name = "on"
		}
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				fn(t, resumeOn)
			})
		})
	}
}

// 1-3. n_speaker_restart (15s), n_speaker_quick_restart (4s), n_power_cut_long (150s)
func TestSynctest_n_speaker_restart(t *testing.T) {
	for _, gone := range []time.Duration{4 * time.Second, 15 * time.Second, 150 * time.Second} {
		t.Run(fmt.Sprintf("gone_%ds", int(gone.Seconds())), func(t *testing.T) {
			runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
				rig, done := newSyncRig(t, 5, resumeOn)
				defer done()
				rig.setupFiveRooms(t)

				for _, r := range rig.rooms {
					r.cast.powerOff()
				}
				time.Sleep(gone)
				t0 := time.Now()
				for _, r := range rig.rooms {
					r.cast.powerOn(1.0)
				}
				time.Sleep(45 * time.Second)
				rig.assertSilentRooms(t, t0, 0, 1, 2, 3, 4)

				// Play works when asked, at Lyrion's volume (not 100%).
				rig.lms.sendPlay(rig.rooms[0].mac, false, '1')
				rig.waitFor(t, "room 1 plays when asked", 10*time.Second, func() bool {
					return rig.rooms[0].cast.playerState() == "PLAYING"
				})
				time.Sleep(3 * time.Second)
				if !stNear(rig.rooms[0].cast.level(), float64(rig.rooms[0].vol)/100.0) {
					t.Fatalf("Rom1 startet på volum %.2f i stedet for %.2f", rig.rooms[0].cast.level(), float64(rig.rooms[0].vol)/100.0)
				}
			})
		})
	}
}

// 4. n_media_ended_on_pause: FINISHED, CANCELLED, INTERRUPTED, ERROR, quitapp while paused
func TestSynctest_n_media_ended_on_pause(t *testing.T) {
	runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
		rig, done := newSyncRig(t, 2, resumeOn)
		defer done()

		for _, why := range []string{"FINISHED", "CANCELLED", "INTERRUPTED", "ERROR", "app"} {
			rig.lms.sendPlay(rig.rooms[0].mac, false, '1')
			rig.waitFor(t, "play before "+why, 8*time.Second, func() bool {
				return rig.rooms[0].cast.playerState() == "PLAYING"
			})
			time.Sleep(2 * time.Second)
			rig.lms.sendPause(rig.rooms[0].mac)
			rig.waitFor(t, "paused before "+why, 5*time.Second, func() bool {
				return rig.rooms[0].cast.playerState() == "PAUSED"
			})
			time.Sleep(2 * time.Second)

			t0 := time.Now()
			if why == "app" {
				rig.rooms[0].cast.quitApp()
			} else {
				rig.rooms[0].cast.emitIdle(why)
			}
			time.Sleep(15 * time.Second)
			rig.assertSilentRooms(t, t0, 0)
			if rig.lms.roomMode(rig.rooms[0].mac) != "pause" {
				t.Fatalf("%s under pause: Lyrion-modus ble %q, ventet pause", why, rig.lms.roomMode(rig.rooms[0].mac))
			}
		}
	})
}

// 5. n_speaker_plays_by_itself (both with open link and while link is down — catches c2 & c3!)
func TestSynctest_n_speaker_plays_by_itself(t *testing.T) {
	runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
		rig, done := newSyncRig(t, 2, resumeOn)
		defer done()

		r := rig.rooms[0]
		rig.lms.sendPlay(r.mac, false, '1')
		rig.waitFor(t, "playing", 8*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
		time.Sleep(2 * time.Second)
		rig.lms.sendPause(r.mac)
		rig.waitFor(t, "paused", 5*time.Second, func() bool { return r.cast.playerState() == "PAUSED" })
		time.Sleep(2 * time.Second)

		// Part A: link up, speaker starts playing by itself -> paused again within 5 s
		r.cast.devPlaySelf()
		rig.waitFor(t, "re-paused with link up", 5*time.Second, func() bool { return r.cast.playerState() != "PLAYING" })
		if rig.lms.roomMode(r.mac) != "pause" {
			t.Fatalf("Lyrion ble %q i stedet for pause", rig.lms.roomMode(r.mac))
		}

		// Part B: link broken while paused, speaker starts playing by itself -> paused again after link returns
		r.cast.setRefuse(true)
		r.cast.dropLinks()
		time.Sleep(1 * time.Second)
		r.cast.devPlaySelf()
		time.Sleep(6 * time.Second)
		r.cast.setRefuse(false)
		rig.waitFor(t, "re-paused after link returns (c3 fails here)", 12*time.Second, func() bool {
			return r.cast.playerState() != "PLAYING"
		})
		time.Sleep(4 * time.Second)
		if r.cast.playerState() == "PLAYING" || rig.lms.roomMode(r.mac) != "pause" {
			t.Fatalf("høyttaler spiller videre etter lenkebrudd under pause: state=%s lyrion=%s", r.cast.playerState(), rig.lms.roomMode(r.mac))
		}
	})
}

// 6. n_link_cut: 3 control link cuts while speakers keep running
func TestSynctest_n_link_cut(t *testing.T) {
	runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
		rig, done := newSyncRig(t, 5, resumeOn)
		defer done()
		rig.setupFiveRooms(t)

		t0 := time.Now()
		for range 3 {
			for _, r := range rig.rooms {
				r.cast.dropLinks()
			}
			time.Sleep(7 * time.Second)
		}
		rig.assertSilentRooms(t, t0, 0, 1, 3, 4)
		if rig.rooms[2].cast.playerState() != "PLAYING" {
			t.Fatalf("Rom3 som spilte stoppet ved kort kontrollbrudd: %s", rig.rooms[2].cast.playerState())
		}
	})
}

// 7-9. n_wifi_27s, n_wifi_34s, n_wifi_150s (blackhole network outage)
func TestSynctest_n_wifi_outages(t *testing.T) {
	for _, tc := range []struct {
		dur    time.Duration
		strict bool
	}{
		{27 * time.Second, false},
		{34 * time.Second, true},
		{150 * time.Second, true},
	} {
		t.Run(fmt.Sprintf("%ds", int(tc.dur.Seconds())), func(t *testing.T) {
			runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
				rig, done := newSyncRig(t, 5, resumeOn)
				defer done()
				rig.setupFiveRooms(t)

				for _, r := range rig.rooms {
					r.cast.setBlackhole(true)
				}
				time.Sleep(tc.dur)
				t0 := time.Now()
				for _, r := range rig.rooms {
					r.cast.setBlackhole(false)
				}
				time.Sleep(40 * time.Second)
				rig.assertSilentRooms(t, t0, 0, 1, 3, 4)
				if tc.strict {
					if rig.lms.roomMode(rig.rooms[2].mac) == "play" {
						t.Fatalf("Rom3 står fortsatt i play etter %v uten nettverk", tc.dur)
					}
				}
			})
		})
	}
}

// 10. n_bridge_crash: bridge stopped & restarted; playing speaker stopped on shutdown (catches c2)
func TestSynctest_n_bridge_crash(t *testing.T) {
	runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
		rig, done := newSyncRig(t, 5, resumeOn)
		defer done()
		rig.setupFiveRooms(t)

		t0 := time.Now()
		for _, r := range rig.rooms {
			r.player.Stop()
		}
		if rig.rooms[2].cast.playerState() == "PLAYING" {
			t.Fatalf("Rom3 spiller videre etter at broen stoppet (c2 feiler her)")
		}
		time.Sleep(35 * time.Second)
		for _, r := range rig.rooms {
			rig.restartBridge(t, r)
		}
		time.Sleep(20 * time.Second)
		rig.assertSilentRooms(t, t0, 0, 1, 3, 4)
	})
}

// 11-14. n_lyrion_restart, n_lyrion_crash, n_house_power_speakers_first, n_house_power_lyrion_first
func TestSynctest_n_lyrion_and_house_power(t *testing.T) {
	for _, scenario := range []string{"lyrion_restart", "speakers_first", "lyrion_first"} {
		t.Run(scenario, func(t *testing.T) {
			runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
				rig, done := newSyncRig(t, 5, resumeOn)
				defer done()
				rig.setupFiveRooms(t)

				t0 := time.Now()
				switch scenario {
				case "lyrion_restart":
					rig.lms.dropSlimLinks()
					time.Sleep(5 * time.Second)
				case "speakers_first":
					for _, r := range rig.rooms {
						r.cast.powerOff()
					}
					rig.lms.dropSlimLinks()
					time.Sleep(8 * time.Second)
					for _, r := range rig.rooms {
						r.cast.powerOn(1.0)
					}
					time.Sleep(12 * time.Second)
				case "lyrion_first":
					for _, r := range rig.rooms {
						r.cast.powerOff()
					}
					rig.lms.dropSlimLinks()
					time.Sleep(15 * time.Second)
					for _, r := range rig.rooms {
						r.cast.powerOn(1.0)
					}
				}
				time.Sleep(45 * time.Second)
				rig.assertSilentRooms(t, t0, 0, 1, 3, 4)
			})
		})
	}
}

// 15. n_play_pressed_speaker_off: play pressed while speaker has no power; power returns 60s later -> silent
func TestSynctest_n_play_pressed_speaker_off(t *testing.T) {
	runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
		rig, done := newSyncRig(t, 2, resumeOn)
		defer done()

		r := rig.rooms[0]
		r.cast.powerOff()
		time.Sleep(2 * time.Second)
		rig.lms.sendPlay(r.mac, false, '1')
		time.Sleep(60 * time.Second)
		t0 := time.Now()
		r.cast.powerOn(1.0)
		time.Sleep(45 * time.Second)
		rig.assertSilentRooms(t, t0, 0)
	})
}

// 16. n_pause_while_away: pause, power off and stop pressed while speaker is away 12s and restarts
func TestSynctest_n_pause_while_away(t *testing.T) {
	runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
		rig, done := newSyncRig(t, 3, resumeOn)
		defer done()
		for _, r := range rig.rooms {
			rig.lms.sendPlay(r.mac, false, '1')
		}
		rig.waitFor(t, "3 rooms playing", 8*time.Second, func() bool {
			return rig.rooms[0].cast.playerState() == "PLAYING" &&
				rig.rooms[1].cast.playerState() == "PLAYING" &&
				rig.rooms[2].cast.playerState() == "PLAYING"
		})
		time.Sleep(2 * time.Second)
		for _, r := range rig.rooms {
			r.cast.powerOff()
		}
		time.Sleep(3 * time.Second)
		rig.lms.sendPause(rig.rooms[0].mac)
		rig.lms.sendPowerOff(rig.rooms[1].mac)
		rig.lms.sendStop(rig.rooms[2].mac)
		time.Sleep(9 * time.Second)
		t0 := time.Now()
		for _, r := range rig.rooms {
			r.cast.powerOn(1.0)
		}
		time.Sleep(35 * time.Second)
		rig.assertSilentRooms(t, t0, 0, 1, 2)
	})
}

// 17. n_volume_after_restart: 5 restarts at 100/0/63/5/100 % while paused
func TestSynctest_n_volume_after_restart(t *testing.T) {
	runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
		rig, done := newSyncRig(t, 2, resumeOn)
		defer done()
		r := rig.rooms[0]
		rig.lms.sendPlay(r.mac, false, '1')
		rig.waitFor(t, "playing", 8*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
		time.Sleep(2 * time.Second)
		rig.lms.sendPause(r.mac)
		rig.waitFor(t, "paused", 5*time.Second, func() bool { return r.cast.playerState() == "PAUSED" })
		time.Sleep(2 * time.Second)

		t0 := time.Now()
		vc0 := r.cast.volCmdCount()
		for _, v := range []float64{1.0, 0.0, 0.63, 0.05, 1.0} {
			r.cast.powerOff()
			time.Sleep(3 * time.Second)
			r.cast.powerOn(v)
			time.Sleep(9 * time.Second)
			rig.assertSilentRooms(t, t0, 0)
			for _, sent := range r.cast.volCmdsSince(vc0) {
				if sent*100 > float64(r.vol)+2 {
					t.Fatalf("Rom1 fikk SET_VOLUME %.2f > Lyrion %d%%", sent, r.vol)
				}
			}
		}
	})
}

// 18-19. n_sync_group & n_sync_pause (Autostart='2' -> STMl, short ReplayGain>0 sync adjust pause)
func TestSynctest_n_sync_group_and_pause(t *testing.T) {
	runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
		rig, done := newSyncRig(t, 2, resumeOn)
		defer done()
		r1, r2 := rig.rooms[0], rig.rooms[1]
		rig.lms.sendPlay(r1.mac, false, '2') // group autostart='2' requires STMl
		rig.lms.sendPlay(r2.mac, false, '2')
		rig.waitFor(t, "both playing with STMl", 8*time.Second, func() bool {
			return rig.lms.roomHasEvent(r1.mac, "STMl") && rig.lms.roomHasEvent(r2.mac, "STMl")
		})
		time.Sleep(2 * time.Second)

		// Short sync-adjustment pause (ReplayGain=40ms) must NOT pause the speaker!
		rig.lms.sendSyncAdjustPause(r1.mac, 40)
		time.Sleep(1 * time.Second)
		if r1.cast.playerState() != "PLAYING" {
			t.Fatalf("kort synk-justering pauset Rom1 (c2 feiler her): %s", r1.cast.playerState())
		}

		// Real group pause + speaker 2 restarts during pause -> both stay silent
		rig.lms.sendPause(r1.mac)
		rig.lms.sendPause(r2.mac)
		rig.waitFor(t, "both paused", 5*time.Second, func() bool {
			return r1.cast.playerState() == "PAUSED" && r2.cast.playerState() == "PAUSED"
		})
		time.Sleep(2 * time.Second)
		r2.cast.powerOff()
		time.Sleep(8 * time.Second)
		t0 := time.Now()
		r2.cast.powerOn(1.0)
		time.Sleep(30 * time.Second)
		rig.assertSilentRooms(t, t0, 0, 1)
	})
}

// 20. n_mixed_group: Cast master + ready Touch player; Cast disappears with first HTTP stop failing (catches c2 & c3!)
func TestSynctest_n_mixed_group(t *testing.T) {
	runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
		rig, done := newSyncRig(t, 1, resumeOn)
		defer done()
		r := rig.rooms[0]
		rig.lms.room(r.mac).touchReadyNext = true

		rig.lms.sendPlay(r.mac, false, '1')
		rig.waitFor(t, "playing", 8*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
		time.Sleep(2 * time.Second)

		// Cast disappears; block HTTP /jsonrpc.js briefly so first stop retries.
		r.cast.powerOff()
		time.Sleep(27 * time.Second)
		rig.lms.setBlockRPC(true)
		time.Sleep(6 * time.Second)
		rig.lms.setBlockRPC(false)
		time.Sleep(15 * time.Second)

		if rig.lms.room(r.mac).touchStartedNext {
			t.Fatalf("STMu i interruptTrack fikk Touch i synkgruppe til å starte neste spor (c2/c3 feiler her): %s", rig.lms.roomEvents(r.mac))
		}
		t0 := time.Now()
		r.cast.powerOn(1.0)
		time.Sleep(20 * time.Second)
		rig.assertSilentRooms(t, t0, 0)
	})
}

// 21. n_radio: live radio without duration across paused/stopped/playing/off rooms, all restart
func TestSynctest_n_radio(t *testing.T) {
	runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
		rig, done := newSyncRig(t, 4, resumeOn)
		defer done()
		for _, r := range rig.rooms {
			rig.lms.sendPlay(r.mac, true, '1')
		}
		rig.waitFor(t, "radio playing", 8*time.Second, func() bool {
			for _, r := range rig.rooms {
				if r.cast.playerState() != "PLAYING" {
					return false
				}
			}
			return true
		})
		time.Sleep(2 * time.Second)
		rig.lms.sendPause(rig.rooms[0].mac)
		rig.lms.sendStop(rig.rooms[1].mac)
		rig.lms.sendPowerOff(rig.rooms[3].mac)
		time.Sleep(3 * time.Second)

		for _, r := range rig.rooms {
			r.cast.powerOff()
		}
		time.Sleep(10 * time.Second)
		t0 := time.Now()
		for _, r := range rig.rooms {
			r.cast.powerOn(1.0)
		}
		time.Sleep(40 * time.Second)
		rig.assertSilentRooms(t, t0, 0, 1, 2, 3)

		// Play works when asked
		rig.lms.sendPlay(rig.rooms[0].mac, true, '1')
		rig.waitFor(t, "radio plays when asked", 10*time.Second, func() bool {
			return rig.rooms[0].cast.playerState() == "PLAYING"
		})
	})
}

// 22. n_alarm: scheduled alarm at volume 22% plays when asked, silent afterwards after link cut + restart
func TestSynctest_n_alarm(t *testing.T) {
	runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
		rig, done := newSyncRig(t, 2, resumeOn)
		defer done()
		r := rig.rooms[0]
		rig.lms.sendPlay(r.mac, false, '1')
		rig.waitFor(t, "playing", 8*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
		time.Sleep(2 * time.Second)
		rig.lms.sendPause(r.mac)
		time.Sleep(2 * time.Second)

		// Speaker restarts before alarm; stays silent until alarm fires
		r.cast.powerOff()
		time.Sleep(6 * time.Second)
		t0 := time.Now()
		r.cast.powerOn(1.0)
		time.Sleep(40 * time.Second)
		rig.assertSilentRooms(t, t0, 0)

		// Scheduled alarm fires at volume 22%
		rig.lms.sendVolume(r.mac, 22)
		rig.lms.sendPlay(r.mac, false, '1')
		rig.waitFor(t, "alarm rings", 10*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
		time.Sleep(2 * time.Second)
		if !stNear(r.cast.level(), 0.22) {
			t.Fatalf("vekking ringte på volum %.2f i stedet for 0.22", r.cast.level())
		}

		// Alarm switched off -> link cut + restart -> silent
		r.vol = 22
		rig.lms.sendPause(r.mac)
		time.Sleep(3 * time.Second)
		t1 := time.Now()
		r.cast.dropLinks()
		r.cast.powerOff()
		time.Sleep(5 * time.Second)
		r.cast.powerOn(1.0)
		time.Sleep(30 * time.Second)
		rig.assertSilentRooms(t, t1, 0)
	})
}

// 23-25. n_other_app, n_other_app_volume (catches c2 & c3!), n_other_sender
func TestSynctest_n_other_app_and_sender(t *testing.T) {
	t.Run("other_app_and_volume", func(t *testing.T) {
		runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
			rig, done := newSyncRig(t, 2, resumeOn)
			defer done()
			r := rig.rooms[0]
			rig.lms.sendPlay(r.mac, false, '1')
			rig.waitFor(t, "playing", 8*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
			time.Sleep(2 * time.Second)
			rig.lms.sendPause(r.mac)
			time.Sleep(2 * time.Second)

			// Another app (Spotify 233637DE) takes over quietly at 0.13
			r.cast.takeoverOtherApp(0.13)
			c0 := r.cast.cmdCount()
			vc0 := r.cast.volCmdCount()
			time.Sleep(5 * time.Second)

			// Lyrion sends audg (e.g. on Lyrion restart / reconnect) and bridge restarts
			rig.lms.sendVolume(r.mac, 45)
			time.Sleep(2 * time.Second)
			rig.lms.dropSlimLinks()
			time.Sleep(5 * time.Second)
			rig.restartBridge(t, r)
			time.Sleep(10 * time.Second)

			if r.cast.currentApp() != "233637DE" {
				t.Fatalf("annen app ble forstyrret: app=%q", r.cast.currentApp())
			}
			if !stNear(r.cast.level(), 0.13) || len(r.cast.volCmdsSince(vc0)) > 0 {
				t.Fatalf("OnAudg rørte volumet til annen app (c2/c3 feiler her): level=%.2f cmds=%v", r.cast.level(), r.cast.volCmdsSince(vc0))
			}
			for _, cmd := range r.cast.cmdsSince(c0) {
				if cmd == "PAUSE" || cmd == "STOP" || cmd == "LOAD" || cmd == "PLAY" || cmd == "LAUNCH" {
					t.Fatalf("annen app fikk uønsket kommando %q", cmd)
				}
			}
		})
	})

	t.Run("other_sender_same_app", func(t *testing.T) {
		runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
			rig, done := newSyncRig(t, 2, resumeOn)
			defer done()
			r := rig.rooms[0]
			rig.lms.sendPlay(r.mac, false, '1')
			rig.waitFor(t, "playing", 8*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
			time.Sleep(2 * time.Second)
			rig.lms.sendPause(r.mac)
			time.Sleep(2 * time.Second)

			otherID := r.cast.takeoverOtherSender(false)
			c0 := r.cast.cmdCount()
			time.Sleep(10 * time.Second)
			r.cast.setRefuse(true)
			r.cast.dropLinks()
			time.Sleep(6 * time.Second)
			r.cast.setRefuse(false)
			time.Sleep(20 * time.Second)

			if r.cast.currentSession() != otherID || r.cast.playerState() != "PLAYING" {
				t.Fatalf("annen avsender i samme app ble stoppet: sess=%d state=%s cmds=%v", r.cast.currentSession(), r.cast.playerState(), r.cast.cmdsSince(c0))
			}
		})
	})
}

// 26-27. n_volume_link (catches c4!) & n_quiet_start with jump before first sound (catches c5!)
func TestSynctest_n_volume_link_and_quiet_start(t *testing.T) {
	t.Run("pause_reattach_volume_c4_bug", func(t *testing.T) {
		runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
			rig, done := newSyncRig(t, 1, resumeOn)
			defer done()
			r := rig.rooms[0]
			rig.lms.sendPlay(r.mac, false, '1')
			rig.waitFor(t, "playing", 8*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
			time.Sleep(2 * time.Second)
			rig.lms.sendPause(r.mac)
			rig.waitFor(t, "paused", 5*time.Second, func() bool { return r.cast.playerState() == "PAUSED" })
			time.Sleep(2 * time.Second)

			// Speaker turned up to 0.80 while paused, then link drops and reattaches twice before Play
			r.cast.setDeviceVolume(0.80)
			time.Sleep(1 * time.Second)
			for range 2 {
				r.cast.dropLinks()
				time.Sleep(6 * time.Second)
			}
			t0 := time.Now()
			rig.lms.sendUnpause(r.mac)
			rig.waitFor(t, "resumed", 8*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
			time.Sleep(3 * time.Second)

			for _, ev := range r.cast.soundsSince(t0) {
				if ev.Volume > 0.22 {
					t.Fatalf("sporet startet på for høyt volum %.2f etter pause-reattach (c4 feiler her)", ev.Volume)
				}
			}
			if !stNear(r.cast.level(), 0.20) || rig.lms.roomVolume(r.mac) != 20 {
				t.Fatalf("volum etter pause-reattach: cast=%.2f lyrion=%d (c4 feiler her)", r.cast.level(), rig.lms.roomVolume(r.mac))
			}
		})
	})

	t.Run("volume_jump_before_first_sound_c5_bug", func(t *testing.T) {
		runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
			rig, done := newSyncRig(t, 1, resumeOn)
			defer done()
			r := rig.rooms[0]
			rig.lms.sendVolume(r.mac, 20)
			r.cast.setJumpBeforeSound(0.80)
			rig.lms.sendPlay(r.mac, false, '1')
			rig.waitFor(t, "playing", 8*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
			time.Sleep(3 * time.Second)

			if !stNear(r.cast.level(), 0.20) || rig.lms.roomVolume(r.mac) != 20 {
				t.Fatalf("volumhopp rett før første lyd ble ikke korrigert (c5 feiler her): cast=%.2f lyrion=%d", r.cast.level(), rig.lms.roomVolume(r.mac))
			}
		})
	})
}

// 28. n_stop_in_the_middle (50ms window in continueTrack catches c3!)
func TestSynctest_n_stop_in_the_middle(t *testing.T) {
	runBothResumeModes(t, func(t *testing.T, resumeOn bool) {
		rig, done := newSyncRig(t, 1, resumeOn)
		defer done()
		r := rig.rooms[0]
		rig.lms.sendPlay(r.mac, false, '1')
		rig.waitFor(t, "playing", 8*time.Second, func() bool { return r.cast.playerState() == "PLAYING" })
		time.Sleep(2 * time.Second)
		rig.lms.sendPause(r.mac)
		rig.waitFor(t, "paused", 5*time.Second, func() bool { return r.cast.playerState() == "PAUSED" })
		time.Sleep(2 * time.Second)

		// Speaker loses track during pause
		r.cast.powerOff()
		time.Sleep(3 * time.Second)
		r.cast.powerOn(0.20)
		time.Sleep(3 * time.Second)

		// User presses Play, then immediately Stop 50ms later (inside continueTrack's 100ms sleep!)
		rig.lms.sendUnpause(r.mac)
		time.Sleep(50 * time.Millisecond)
		t0 := time.Now()
		rig.lms.sendStop(r.mac)
		time.Sleep(15 * time.Second)

		if strings.Contains(rig.lms.roomEvents(r.mac), `cmd ["time","+0"]`) || r.cast.playerState() == "PLAYING" {
			t.Fatalf("continueTrack sendte time +0 etter stopp i 50 ms-vinduet (c3 feiler her): state=%s events=%s", r.cast.playerState(), rig.lms.roomEvents(r.mac))
		}
		rig.assertSilentRooms(t, t0, 0)
	})
}

// 29. n_night_many: 50 randomized 8-hour nights (400 simulated hours in seconds of wall-clock time!)
func TestSynctest_n_night_many_random_nights(t *testing.T) {
	const numNights = 50
	const nightHours = 8
	for night := 1; night <= numNights; night++ {
		synctest.Test(t, func(t *testing.T) {
			resumeOn := night%2 == 0
			rig, done := newSyncRig(t, 5, resumeOn)
			defer done()
			rig.setupFiveRooms(t)
			// Pause room 3 too so the whole house is asleep (paused, off, stopped)
			rig.lms.sendPause(rig.rooms[2].mac)
			rig.waitFor(t, "room 3 paused", 5*time.Second, func() bool {
				return rig.rooms[2].cast.playerState() == "PAUSED"
			})
			time.Sleep(3 * time.Second)

			rng := rand.New(rand.NewSource(int64(night*7919 + 42)))
			nightStart := time.Now()
			nightEnd := nightStart.Add(nightHours * time.Hour)
			vols := []float64{0.0, 0.2, 0.5, 0.8, 1.0}
			reasons := []string{"FINISHED", "CANCELLED", "INTERRUPTED", "ERROR"}

			events := 0
			for time.Now().Before(nightEnd) {
				r := rig.rooms[rng.Intn(len(rig.rooms))]
				action := rng.Intn(10)
				events++
				switch action {
				case 0, 1, 2: // speaker power cycle at random volume
					r.cast.powerOff()
					time.Sleep(time.Duration(1+rng.Intn(40)) * time.Second)
					r.cast.powerOn(vols[rng.Intn(len(vols))])
				case 3: // whole-house speaker power cycle
					for _, x := range rig.rooms {
						x.cast.powerOff()
					}
					time.Sleep(time.Duration(5+rng.Intn(60)) * time.Second)
					for _, x := range rig.rooms {
						x.cast.powerOn(vols[rng.Intn(len(vols))])
					}
				case 4: // control link drop
					r.cast.dropLinks()
				case 5: // Wi-Fi blackhole (2..150s)
					r.cast.setBlackhole(true)
					durs := []time.Duration{2 * time.Second, 12 * time.Second, 35 * time.Second, 150 * time.Second}
					time.Sleep(durs[rng.Intn(len(durs))])
					r.cast.setBlackhole(false)
				case 6: // rogue IDLE reason
					r.cast.emitIdle(reasons[rng.Intn(len(reasons))])
				case 7: // app closed / idle screen
					r.cast.quitApp()
				case 8: // speaker volume knob turned up while silent
					r.cast.setDeviceVolume(vols[rng.Intn(len(vols))])
				case 9: // Lyrion SlimProto reconnect
					rig.lms.dropSlimLinks()
				}
				// Advance 5..25 simulated minutes between nighttime glitches
				time.Sleep(time.Duration(300+rng.Intn(1200)) * time.Second)
				rig.assertSilentRooms(t, nightStart, 0, 1, 2, 3, 4)
			}

			// Morning check: Play works when requested, at Lyrion's exact volume!
			rig.waitFor(t, fmt.Sprintf("night %d morning slimproto", night), 15*time.Second, func() bool {
				return rig.rooms[0].player.slim.IsConnected()
			})
			rig.lms.sendPlay(rig.rooms[0].mac, false, '1')
			rig.waitFor(t, fmt.Sprintf("night %d morning play", night), 10*time.Second, func() bool {
				return rig.rooms[0].cast.playerState() == "PLAYING"
			})
			time.Sleep(2 * time.Second)
			if !stNear(rig.rooms[0].cast.level(), float64(rig.rooms[0].vol)/100.0) {
				t.Fatalf("Natt %d morgen-spill: volum %.2f, ventet %.2f", night, rig.rooms[0].cast.level(), float64(rig.rooms[0].vol)/100.0)
			}
			_ = events
		})
	}
	_ = castv2.DefaultMediaReceiverAppID
}
