package bridge

import (
	"log"
	"math"
	"time"

	"trmcast/internal/slimproto"
)

// lyrionOldGain is @volume_map in Lyrion's Slim::Player::Squeezebox2: the coarse gain sent for each
// volume from 0 to 100.
var lyrionOldGain = [101]uint32{
	0, 1, 1, 1, 2, 2, 2, 3, 3, 4,
	5, 5, 6, 6, 7, 8, 9, 9, 10, 11,
	12, 13, 14, 15, 16, 16, 17, 18, 19, 20,
	22, 23, 24, 25, 26, 27, 28, 29, 30, 32,
	33, 34, 35, 37, 38, 39, 40, 42, 43, 44,
	46, 47, 48, 50, 51, 53, 54, 56, 57, 59,
	60, 61, 63, 65, 66, 68, 69, 71, 72, 74,
	75, 77, 79, 80, 82, 84, 85, 87, 89, 90,
	92, 94, 96, 97, 99, 101, 103, 104, 106, 108, 110,
	112, 113, 115, 117, 119, 121, 123, 125, 127, 128,
}

// lyrionGain is the fine 16.16 gain Lyrion sends for a volume, from getVolume in
// Slim::Player::SqueezePlay and dBToFixed in Slim::Player::Squeezebox2.
func lyrionGain(volume int) float64 {
	db := -37 + 37*float64(volume-25)/75
	if volume <= 25 {
		db = -74 + 37*float64(volume)/25
	}
	mult := math.Pow(10, db/20)
	if db >= -30 {
		return math.Floor(mult*256+0.5) * 256
	}
	return math.Floor(mult*65536 + 0.5)
}

// lyrionVolume finds the volume, 0 to 100, that Lyrion turned into cmd. Neither gain is enough on
// its own: several volumes share the same coarse gain, and the fine one is rounded at low levels.
func lyrionVolume(cmd slimproto.AudgCommand) int {
	// Balance only turns one side down.
	gain := float64(max(cmd.GainL, cmd.GainR))
	coarse := max(cmd.OldGainL, cmd.OldGainR)
	if gain == 0 {
		return 0
	}
	best, bestDiff := 0, math.Inf(1)
	for _, matchCoarse := range []bool{true, false} {
		for v := 1; v <= 100; v++ {
			if matchCoarse && lyrionOldGain[v] != coarse {
				continue
			}
			if diff := math.Abs(math.Log(lyrionGain(v) / gain)); diff < bestDiff {
				best, bestDiff = v, diff
			}
		}
		if bestDiff < 0.1 {
			break
		}
	}
	return best
}

// pushVolumeLocked tells Lyrion about a volume set on the device. While one message is on its way, only
// the newest value waits, so turning a knob cannot make Lyrion end up on an old value.
// Caller holds p.mu.
func (p *Player) pushVolumeLocked(volume int) {
	p.volPushNext = volume
	if p.volPushing {
		return
	}
	p.volPushing = true
	go func() {
		for sent := -1; ; {
			p.mu.Lock()
			next := p.volPushNext
			if next == sent {
				p.volPushing = false
				p.mu.Unlock()
				return
			}
			p.volPushed[next] = time.Now()
			p.volPushLast = next
			p.mu.Unlock()
			_ = p.pushLMS("mixer", "volume", next)
			p.mu.Lock()
			p.volPushDone = time.Now()
			p.mu.Unlock()
			sent = next
		}
	}()
}

// volumeNote is a change of volume that has not been written to the log yet.
type volumeNote struct {
	source   string
	from, to float64
	timer    *time.Timer
}

// noteVolumeLocked writes a change of volume to the log, with where it came from. Lyrion and the
// buttons on a device change it in many small steps, so steps from the same source become one line.
// Caller holds p.mu.
func (p *Player) noteVolumeLocked(source string, from, to float64) {
	note := &p.volNote
	if note.timer != nil && note.source == source {
		note.to = to
		return
	}
	p.writeVolumeNoteLocked()
	*note = volumeNote{source: source, from: from, to: to}
	note.timer = time.AfterFunc(time.Second, func() {
		p.mu.Lock()
		defer p.mu.Unlock()
		p.writeVolumeNoteLocked()
	})
}

func (p *Player) writeVolumeNoteLocked() {
	note := p.volNote
	p.volNote = volumeNote{}
	if note.timer == nil {
		return
	}
	note.timer.Stop()
	if from, to := math.Round(note.from*100), math.Round(note.to*100); from != to {
		log.Printf("[%s] Volume %.0f -> %.0f, %s", p.playerName, from, to, note.source)
	}
}
