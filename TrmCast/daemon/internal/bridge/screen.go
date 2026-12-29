package bridge

import (
	"context"
	"errors"
	"fmt"
	"log"
	"math"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"trmcast/internal/castv2"
	"trmcast/internal/config"
	"trmcast/internal/mdns"
	"trmcast/internal/stream"
)

const (
	screenTimeout    = 12 * time.Second
	screenLoad       = 30 * time.Second // a load is several questions, and a slow screen needs seconds for each
	screenPoll       = 2 * time.Second
	screenCheck      = 15 * time.Second // is the player still there, or is a busy screen free again
	screenLoaded     = 5 * time.Second  // by then the player has started, or it never will
	screenSettle     = 3 * time.Second  // the time a command needs before the screen and Lyrion agree
	screenAfterStop  = 45 * time.Second
	screenAfterPause = 5 * time.Minute
	screenPauses     = 3                // times in a row a screen is paused again before it is closed
	screenLeftovers  = 3                // attempts to look for a player that an earlier TrmCast has left behind
	screenAsleep     = 45 * time.Second // TrmCast has not run for so long that a press may be old

	// The screen runs this much behind, so that the next track is there before the last one has ended.
	screenBehind = 2.0
	// Lyrion and the screen may differ this much, in seconds. More means that somebody has moved to
	// another place in the track, or that it has started again.
	screenDrift = 5.0

	screenClock = 15 * time.Minute // how often Lyrion is asked for the time of day
	fullDay     = 24 * 60 * 60.0
)

// Screen shows what a player in Lyrion plays on a Cast device that is not in use. The device plays a
// silent file with the title, the cover and the length of the track, and shows them as it does for its
// own music. It asks Lyrion only, so it can follow any player.
//
// The device then has a button for pause and play. It does the same to the player in Lyrion. Play counts
// only when the screen has been seen paused and has stayed connected since, so that somebody must have
// pressed it. A screen that plays for any other reason is paused again.
type Screen struct {
	name   string
	proxy  *stream.Proxy
	cast   *castv2.Client
	http   *http.Client
	conf   func() *config.Config
	inUse  func() bool // the device plays for its own room
	done   chan struct{}
	cancel context.CancelFunc
	status chan screenStatus
	link   atomic.Uint64 // changes when the connection is made or lost

	mu       sync.Mutex
	host     string
	port     int
	follow   string // MAC of the player
	groups   func(string) []string
	onHealth func(mdns.HealthResult)
}

// screenStatus is something the screen has told, and when.
type screenStatus struct {
	castv2.MediaStatus
	at   time.Time
	link uint64
}

func NewScreen(ctx context.Context, dev config.DeviceConfig, model string, proxy *stream.Proxy, conf func() *config.Config, inUse func() bool, onHealth func(mdns.HealthResult)) *Screen {
	s := &Screen{
		name:     dev.Name,
		proxy:    proxy,
		http:     &http.Client{Timeout: 6 * time.Second},
		conf:     conf,
		inUse:    inUse,
		onHealth: onHealth,
		done:     make(chan struct{}),
		status:   make(chan screenStatus, 64),
	}
	ctx, s.cancel = context.WithCancel(ctx)
	s.cast = castv2.NewClient("", 0, 45*time.Second, castv2.Callbacks{
		OnMediaStatus: func(st castv2.MediaStatus) {
			select {
			case s.status <- screenStatus{MediaStatus: st, at: time.Now(), link: s.link.Load()}:
			default:
				s.link.Add(1) // Something was missed, so what was known about a pause no longer counts.
			}
		},
		OnTLSStateChange: func(active bool) {
			s.link.Add(1)
			if active && s.onHealth != nil {
				s.onHealth(mdns.HealthResult{CastPortOK: true, HealthState: "ready"})
			}
		},
		OnConnectError: func(err error) {
			if ctx.Err() != nil {
				return
			}
			s.mu.Lock()
			host, port, cb := s.host, s.port, s.onHealth
			s.mu.Unlock()
			if host == "" {
				return
			}
			diagCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			h := mdns.DiagnoseCastFailure(diagCtx, host, 8008)
			if h.NestHubWedged {
				log.Printf("[screen %s] Cast port %d failed while HTTP 8008 is awake (port_wedged): %v", s.name, port, err)
			}
			if cb != nil {
				cb(h)
			}
		},
	})
	s.cast.SmartDisplay = strings.Contains(strings.ToLower(model), "hub")
	go s.run(ctx)
	return s
}

func (s *Screen) UpdateEndpoint(host string, port int) {
	s.mu.Lock()
	s.host = host
	s.port = port
	s.mu.Unlock()
	s.cast.UpdateEndpoint(host, port)
}

func (s *Screen) CastConnected() bool {
	return s.cast.IsConnected()
}

// Follow chooses the player to show.
func (s *Screen) Follow(mac string) {
	s.mu.Lock()
	s.follow = strings.ToLower(mac)
	s.mu.Unlock()
}

// SetGroups configures the lookup that returns Cast group MACs containing a followed player MAC.
func (s *Screen) SetGroups(fn func(string) []string) {
	s.mu.Lock()
	s.groups = fn
	s.mu.Unlock()
}

// Close closes the player on the screen and stops.
func (s *Screen) Close() {
	s.cancel()
	<-s.done
}

func (s *Screen) run(ctx context.Context) {
	defer close(s.done)
	ticker := time.NewTicker(screenPoll)
	defer ticker.Stop()
	v := screenView{Screen: s, awake: time.Now()}
	for {
		select {
		case <-ctx.Done():
			end, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			_ = s.cast.ClosePlayer(end)
			cancel()
			s.cast.Disconnect()
			return
		case st := <-s.status:
			v.onStatus(ctx, st)
		case <-ticker.C:
			for more := true; more; { // what the screen has told comes before anything new
				select {
				case st := <-s.status:
					v.onStatus(ctx, st)
				default:
					more = false
				}
			}
			v.awake = time.Now()
			v.update(ctx)
		}
	}
}

// screenView is what the screen shows. Only run uses it.
type screenView struct {
	*Screen
	followed string
	active   string               // MAC currently driving the screen (followed, or a Cast group containing it)
	meta     castv2.MediaMetadata // the track on the screen, or the one waiting for it
	live     bool                 // whether meta is a live radio broadcast
	shown    bool                 // the player is on the screen as far as we know
	nextTry  time.Time            // zero: nothing to do before the next track
	quiet    time.Time            // since when the followed player has been silent
	lastErr  string
	awake    time.Time // the last update
	searches int       // for a player left behind
	loadAt   time.Time // when the latest ShowPlayer load completed, for black-screen measurement

	tag      uint64
	played   bool      // the screen has started
	held     bool      // paused
	agreed   bool      // the screen has said that it is paused,
	agreedOn uint64    // on this connection
	touched  bool      // it was paused on the screen itself
	resumed  bool      // it has been told to go on, and has not been loaded since
	pressed  time.Time // the last play on the screen
	pauses   int       // times in a row the screen has been paused again
	changed  time.Time // the last answer to a command, or the last pause on the screen
	answered time.Time // the same, but zero until the screen has answered. What it told before that is old news
	pos      float64   // where the screen was in the track at posAt
	posAt    time.Time
	at       float64 // where Lyrion was at the last update

	midnight time.Time // a midnight here
	asked    time.Time // when Lyrion told the time
}

func (v *screenView) position() float64 {
	if v.held {
		return v.pos
	}
	return v.pos + time.Since(v.posAt).Seconds()
}

// clock returns the time of day in seconds. A radio station has no place in a track to show, so the
// screen shows this instead: it plays the silent file, which lasts for a day, from there.
func (v *screenView) clock() (at float64, ok bool) {
	if v.asked.IsZero() || time.Since(v.asked) > screenClock {
		if sec, err := timeOfDay(v.http, v.conf()); err == nil {
			v.asked = time.Now()
			v.midnight = v.asked.Add(-time.Duration(sec * float64(time.Second)))
		}
	}
	return math.Mod(time.Since(v.midnight).Seconds(), fullDay), !v.asked.IsZero()
}

func (v *screenView) setPosition(pos float64) {
	v.pos, v.posAt = pos, time.Now()
}

func (v *screenView) isGroup() bool {
	return v.active != "" && v.active != v.followed
}

// sameDisplay reports whether two metadata snapshots display the exact same text and artwork.
func sameDisplay(a, b castv2.MediaMetadata) bool {
	return a.Title == b.Title && a.Artist == b.Artist && a.Album == b.Album && a.CoverURL == b.CoverURL
}

// switchActive changes the active Lyrion player driving the screen and discards any prior press or
// pause state until the screen has answered the new display.
func (v *screenView) switchActive(mac string) {
	if mac == v.active {
		return
	}
	v.active = mac
	v.tag++
	v.meta, v.live = castv2.MediaMetadata{}, false
	v.shown, v.held, v.played, v.resumed = false, false, false, false
	v.agreed, v.touched, v.pauses = false, false, 0
	v.answered, v.quiet, v.nextTry, v.loadAt = time.Time{}, time.Time{}, time.Time{}, time.Time{}
}

func (v *screenView) clear(ctx context.Context) {
	ctx, cancel := context.WithTimeout(ctx, screenTimeout)
	defer cancel()
	if err := v.cast.ClosePlayer(ctx); err != nil && ctx.Err() == nil {
		log.Printf("[screen %s] clear: %v", v.name, err)
	}
	v.active = v.followed
	v.meta, v.live, v.shown, v.held, v.agreed, v.touched = castv2.MediaMetadata{}, false, false, false, false, false
	v.answered, v.nextTry, v.loadAt = time.Time{}, time.Time{}, time.Time{}
}

// onStatus handles what happens on the screen itself. A status that came before the screen had answered
// the last command tells how the screen is, but not that somebody has touched it. A slow screen can be
// many seconds behind.
func (v *screenView) onStatus(ctx context.Context, st screenStatus) {
	if !v.shown || st.Tag != v.tag {
		return
	}
	fresh := !v.answered.IsZero() && st.at.After(v.answered) && time.Since(v.awake) < screenAsleep
	settled := fresh && st.at.Sub(v.changed) > screenSettle
	switch st.PlayerState {
	case "PLAYING":
		switch {
		case !v.held:
			if !v.played && !v.loadAt.IsZero() {
				log.Printf("[screen %s] Playing %q (%dms after load)", v.name, v.meta.Title, time.Since(v.loadAt).Milliseconds())
				v.loadAt = time.Time{}
			}
			v.played = true
		case v.agreed && v.agreedOn == st.link && fresh && (v.touched || settled):
			if v.isGroup() {
				v.pauseAgain(ctx)
			} else {
				v.playPressed()
			}
		default:
			v.agreed = false // Late news from before the pause, or a pause that got lost. update finds out.
		}
	case "PAUSED":
		switch {
		case v.held:
			v.agreed, v.agreedOn = true, st.link
		case fresh && !settled:
			v.nextTry = v.changed.Add(screenSettle + time.Second) // Look again.
		case !settled:
		case v.played:
			log.Printf("[screen %s] Paused on the screen", v.name)
			v.setPosition(v.position())
			v.held, v.changed, v.answered = true, st.at, st.at
			v.agreed, v.touched, v.agreedOn = true, true, st.link
			v.tellLyrion("pause", "1")
		case v.resumed:
			v.shown, v.nextTry = false, time.Now() // It did not go on.
		}
	case "IDLE":
		if st.IdleReason == "FINISHED" {
			v.shown, v.nextTry = false, time.Time{} // The next track is on its way.
			if v.live || v.meta.Duration <= 0 {
				v.nextTry = time.Now()
			}
			return
		}
		v.nextTry = time.Now() // Closed, taken over, or the file could not be fetched. Find out.
	}
}

// answer notes how a command to the screen ended. Without an answer the screen may still carry it out.
func (v *screenView) answer(err error) {
	v.changed = time.Now()
	v.answered = time.Time{}
	if err == nil {
		v.answered = v.changed
	}
}

// playPressed starts the active player again. Whoever presses play on the screen has asked for it.
// A Cast group is never started from a screen.
func (v *screenView) playPressed() {
	if v.isGroup() || v.active == "" {
		return
	}
	log.Printf("[screen %s] Play pressed on the screen", v.name)
	// A Lyrion that hangs would carry out the command when it wakes up, long after it was pressed.
	now, err := playerStatus(v.http, v.conf(), v.active, "", "-")
	if err != nil {
		log.Printf("[screen %s] play: %v", v.name, err)
		v.agreed = false
		return
	}
	v.setPosition(v.pos)
	v.held, v.agreed, v.touched, v.pauses = false, false, false, 0
	v.changed, v.pressed = time.Now(), time.Now()
	if now.mode != "play" {
		v.tellLyrion("play")
	}
}

func (v *screenView) tellLyrion(command ...any) {
	if v.active == "" {
		return
	}
	var reply struct{}
	if err := queryLyrion(v.http, v.conf(), v.active, &reply, command...); err != nil {
		log.Printf("[screen %s] %v: %v", v.name, command[0], err)
	}
}

// pauseAgain keeps the screen paused while the followed player is.
func (v *screenView) pauseAgain(ctx context.Context) {
	if v.pauses++; v.pauses > screenPauses {
		v.clear(ctx)
		return
	}
	v.hold(ctx)
}

func (v *screenView) hold(ctx context.Context) {
	ctx, cancel := context.WithTimeout(ctx, screenTimeout)
	defer cancel()
	v.setPosition(v.position())
	v.held, v.agreed, v.touched = true, false, false
	err := v.cast.Pause(ctx)
	v.answer(err)
	v.nextTry = time.Now()
	if err == nil {
		v.nextTry = v.nextTry.Add(screenCheck)
	}
}

// closeLeftover closes a player that is on the screen because an earlier TrmCast ended without closing
// it. That can only be seen by asking the screen, so it is done once after the start.
func (v *screenView) closeLeftover(ctx context.Context) {
	ctx, cancel := context.WithTimeout(ctx, screenTimeout)
	defer cancel()
	v.searches++
	v.nextTry = time.Now().Add(screenCheck)
	if err := v.cast.CloseLeftover(ctx); err == nil {
		v.searches, v.nextTry = screenLeftovers, time.Time{}
	}
}

// look keeps the connection to a paused screen, so that a press on the button is noticed.
func (v *screenView) look(ctx context.Context) {
	ctx, cancel := context.WithTimeout(ctx, screenTimeout)
	defer cancel()
	v.nextTry = time.Now().Add(screenCheck)
	err := v.cast.PlayerShown(ctx)
	switch {
	case errors.Is(err, castv2.ErrPlayerGone), errors.Is(err, castv2.ErrScreenBusy):
		v.shown, v.nextTry = false, time.Now()
	case err == nil && v.answered.IsZero():
		v.answer(nil) // The screen answers in order, so the last command is over too.
	}
}

func (v *screenView) resume(ctx context.Context) {
	ctx, cancel := context.WithTimeout(ctx, screenTimeout)
	defer cancel()
	v.setPosition(v.pos)
	v.held, v.agreed, v.touched, v.pauses = false, false, false, 0
	v.played, v.resumed = false, true
	err := v.cast.Play(ctx)
	v.answer(err)
	if err != nil {
		v.shown, v.nextTry = false, time.Now() // A device closes its player after a long pause.
	}
}

// update asks Lyrion what the followed player (or a Cast group containing it) does, and brings the screen in line.
func (v *screenView) update(ctx context.Context) {
	v.mu.Lock()
	mac, host, groupsFn := v.follow, v.host, v.groups
	v.mu.Unlock()
	if mac != v.followed {
		v.followed = mac
		v.clear(ctx)
		v.quiet = time.Time{}
	}
	if mac == "" || host == "" {
		return
	}
	if v.active == "" {
		v.active = mac
	}
	cfg := v.conf()
	advIP := cfg.BindIP
	if advIP == "" {
		advIP = config.DetectOutboundIPForPeer(host, cfg.LMSHost)
	}
	ownNow, err := playerStatus(v.http, cfg, mac, advIP, "-")
	if err != nil {
		return // Lyrion is restarting. Leave the screen as it is.
	}
	chosenMAC := mac
	now := ownNow
	if ownNow.mode != "play" {
		var groupMACs []string
		if groupsFn != nil {
			groupMACs = groupsFn(mac)
		}
		var playingMAC string
		var playingNow playerNow
		var activeGroupNow playerNow
		hasActiveGroup := false
		for _, gMAC := range groupMACs {
			gNow, gErr := playerStatus(v.http, cfg, gMAC, advIP, "-")
			if gErr != nil {
				return // Lyrion did not answer about a group. Leave the screen as it is.
			}
			if gNow.mode == "play" && playingMAC == "" {
				playingMAC = gMAC
				playingNow = gNow
			}
			if gMAC == v.active {
				activeGroupNow = gNow
				hasActiveGroup = true
			}
		}
		switch {
		case playingMAC != "":
			chosenMAC = playingMAC
			now = playingNow
		case v.active != mac && hasActiveGroup:
			chosenMAC = v.active
			now = activeGroupNow
		case v.active != mac && !hasActiveGroup:
			v.clear(ctx)
			v.quiet = time.Time{}
			chosenMAC = mac
			now = ownNow
		default:
			chosenMAC = mac
			now = ownNow
		}
	}
	if chosenMAC != v.active {
		v.switchActive(chosenMAC)
	}
	v.cast.OwnMedia = fmt.Sprintf("http://%s:%d%s", advIP, v.proxy.Port(), stream.SilenceRoot)
	if v.shown {
		v.searches = screenLeftovers
	}
	if now.mode != "play" {
		if v.meta == (castv2.MediaMetadata{}) && !v.shown {
			v.active = v.followed
		}
		if v.searches < screenLeftovers && time.Now().After(v.nextTry) && !v.inUse() {
			v.closeLeftover(ctx)
			return
		}
		if v.quiet.IsZero() {
			v.quiet = time.Now()
		}
		limit := screenAfterStop
		if now.mode == "pause" {
			limit = screenAfterPause
		}
		switch {
		case v.meta == (castv2.MediaMetadata{}):
		case time.Since(v.quiet) > limit:
			v.clear(ctx)
		case !v.shown:
		case !v.held:
			if time.Since(v.pressed) > screenSettle { // Lyrion has had the time to start
				v.hold(ctx)
			}
		case !v.agreed && time.Since(v.changed) > screenSettle:
			v.pauseAgain(ctx)
		case time.Now().After(v.nextTry):
			v.look(ctx)
		}
		return
	}
	v.quiet = time.Time{}
	if now.meta.Title == "" {
		return
	}
	// Wait briefly while an NRK live channel fetches its first programme/song so the screen
	// loads directly with the real title and programme picture instead of flashing a placeholder.
	if now.pending && !v.shown {
		return
	}
	at := math.Max(0, now.at-screenBehind)
	moving := now.at != v.at // it stands still until the followed player has got going
	v.at = now.at
	settled := time.Since(v.changed) > screenSettle
	stay := v.held // a paused screen goes on from where it is,
	isLive := now.live || now.meta.Duration <= 0
	if isLive {
		now.meta.Duration = 0
		stay = v.held && !settled // but the clock has not stood still
		if at, moving = v.clock(); !moving {
			at = 0
		}
	}
	metaChanged := !sameDisplay(now.meta, v.meta) || isLive != v.live || (!isLive && math.Abs(now.meta.Duration-v.meta.Duration) > 2)
	switch {
	case metaChanged, moving && !stay && math.Abs(at-v.position()) > screenDrift:
		v.meta, v.live, v.shown, v.nextTry = now.meta, isLive, false, time.Now()
		v.setPosition(at) // also when the screen is busy, so that this is done once
	case v.held && settled:
		if v.shown {
			v.resume(ctx)
		}
		v.held = false
	}
	if v.nextTry.IsZero() || time.Now().Before(v.nextTry) {
		return
	}

	limit := screenTimeout
	if !v.shown {
		limit = screenLoad
	}
	stepCtx, cancel := context.WithTimeout(ctx, limit)
	defer cancel()
	loaded := false
	switch {
	case v.inUse():
		err = castv2.ErrScreenBusy
	case v.shown:
		err = v.cast.PlayerShown(stepCtx)
	default:
		err = v.show(stepCtx, advIP, at)
		loaded = err == nil
	}
	v.shown = err == nil
	v.nextTry = time.Now().Add(screenCheck)
	if loaded {
		v.nextTry = time.Now().Add(screenLoaded)
	}
	if errors.Is(err, castv2.ErrPlayerGone) {
		// Somebody closed it on the screen, or the screen could not fetch the file. Leave the screen
		// alone and come back with the next track.
		_ = v.cast.ClosePlayer(stepCtx)
		v.nextTry = time.Time{}
	}
	text := ""
	if err != nil && ctx.Err() == nil {
		text = err.Error()
	}
	if text != "" && text != v.lastErr {
		log.Printf("[screen %s] %v", v.name, err)
	}
	v.lastErr = text
}

func (v *screenView) show(ctx context.Context, advIP string, at float64) error {
	v.tag++
	v.played, v.resumed, v.held, v.agreed, v.touched, v.pauses = false, false, false, false, false, 0
	v.setPosition(at)
	started := time.Now()
	err := v.cast.ShowPlayer(ctx, castv2.LoadRequest{
		ContentID:   fmt.Sprintf("http://%s:%d%s", advIP, v.proxy.Port(), stream.SilencePath(v.meta.Duration)),
		ContentType: "audio/mpeg",
		Metadata:    v.meta,
		Autoplay:    true,
		StartAt:     at,
		Tag:         v.tag,
	})
	if err == nil {
		v.loadAt = time.Now()
		streamType := "BUFFERED"
		if v.live || v.meta.Duration <= 0 {
			streamType = "LIVE"
		}
		log.Printf("[screen %s] Show %q (%s, %s, load %dms)", v.name, v.meta.Title, v.meta.Artist, streamType, time.Since(started).Milliseconds())
	}
	v.answer(err)
	return err
}
