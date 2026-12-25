package bridge

import (
	"fmt"
	"math/rand"
	"testing"
	"testing/synctest"
	"time"
)

// The rule behind all the others: music that has been silent for more than 30 s only starts when
// somebody has asked for it. Here rooms play, pause and stop at random while everything around them
// fails, and a listener in each room checks the rule every second.

const (
	longSilence = 31 * time.Second
	askedFor    = 62 * time.Second // after play the device has a minute to start
	reaction    = 6 * time.Second  // a device that goes on by itself out of reach is stopped this soon
)

type listener struct {
	room      *syncRoom
	pressed   time.Time
	lastSound time.Time
	since     time.Time // when the present sound started
	unasked   time.Duration
}

func (l *listener) listen(now time.Time) error {
	c := l.room.cast
	c.mu.Lock()
	sounds := c.state == "PLAYING" && !c.runs.IsZero() && c.appID != ""
	c.mu.Unlock()
	if !sounds {
		l.since = time.Time{}
		return nil
	}
	if l.since.IsZero() {
		l.since, l.unasked = now, 0
		if silent := now.Sub(l.lastSound); silent > longSilence && now.Sub(l.pressed) > askedFor {
			l.unasked = silent
		}
	}
	l.lastSound = now
	if l.unasked > 0 && now.Sub(l.since) > reaction && l.pressed.Before(l.since) {
		return fmt.Errorf("room %d started by itself at %s after %v of silence", l.room.id, l.since.Format("15:04:05"), l.unasked)
	}
	return nil
}

func TestNothingStartsByItself(t *testing.T) {
	for day := 1; day <= 60; day++ {
		t.Run(fmt.Sprint(day), func(t *testing.T) {
			inSyncRig(t, 5, func(rig *syncRig) {
				rig.setupFiveRooms(t)
				rng := rand.New(rand.NewSource(int64(day)))
				var ears []*listener
				for _, r := range rig.rooms {
					ears = append(ears, &listener{room: r, pressed: time.Now(), lastSound: time.Now()})
				}
				what := ""
				wait := func(d time.Duration) {
					for range int(d / time.Second) {
						time.Sleep(time.Second)
						synctest.Wait()
						for _, l := range ears {
							if err := l.listen(time.Now()); err != nil {
								t.Fatalf("%v, after %s (%s)", err, what, rig.lms.roomEvents(l.room.mac))
							}
						}
					}
				}
				for range 60 {
					l := ears[rng.Intn(len(ears))]
					r := l.room
					gone := []time.Duration{2, 8, 14, 22, 28, 35, 70, 400}[rng.Intn(8)] * time.Second
					// Some of these take place while another one goes on.
					part := gone / time.Duration(1+rng.Intn(3))
					event := rng.Intn(13)
					what += fmt.Sprintf("\n%s room %d event %d %v/%v", time.Now().Format("15:04:05"), r.id, event, part, gone)
					press := func() {
						l.pressed = time.Now()
						if rig.lms.roomMode(r.mac) == "pause" {
							rig.lms.sendUnpause(r.mac)
						} else {
							rig.lms.sendPlay(r.mac, false, '1')
						}
					}
					switch event {
					case 0, 1, 2:
						heard := r.player.slim.IsConnected() && !r.player.slim.JustWoke()
						press()
						wait(12 * time.Second)
						if heard && r.cast.playerState() != "PLAYING" {
							t.Fatalf("room %d does not play, after %s (%s)", r.id, what, rig.lms.roomEvents(r.mac))
						}
					case 3:
						if rig.lms.roomMode(r.mac) == "play" {
							rig.lms.sendPause(r.mac)
						}
					case 4:
						rig.lms.sendStop(r.mac)
					case 5: // the track ends
						r.cast.emitIdle("FINISHED")
					case 6: // power cut
						r.cast.powerOff()
						wait(gone)
						r.cast.powerOn(1)
					case 7: // out of reach, plays on
						r.cast.setBlackhole(true)
						wait(gone)
						r.cast.setBlackhole(false)
					case 8: // out of reach, and the buffer runs empty
						r.cast.setBlackhole(true)
						r.cast.run(false)
						wait(gone)
						r.cast.setBlackhole(false)
						// After 30 s TrmCast has closed the stream, and an empty buffer cannot be filled again.
						if gone < 30*time.Second && r.cast.playerState() == "PLAYING" {
							r.cast.run(true)
						}
					case 9: // the whole house
						for _, x := range rig.rooms {
							x.cast.powerOff()
						}
						wait(gone)
						for _, x := range rig.rooms {
							x.cast.powerOn(1)
						}
					case 10: // Lyrion hangs, the buffers run empty, somebody presses play
						rig.lms.hang()
						wait(part)
						for _, x := range rig.rooms {
							x.cast.run(false)
						}
						wait(gone - part)
						asked := time.Now()
						rig.lms.wake()
						time.Sleep(500 * time.Millisecond)
						press()
						l.pressed = asked.Add(part - gone)
					case 11:
						rig.lms.dropSlimLinks()
					case 12:
						r.cast.setDeviceVolume(rng.Float64())
					}
					wait(time.Duration(1+rng.Intn(100)) * time.Second)
				}
			})
		})
	}
}
