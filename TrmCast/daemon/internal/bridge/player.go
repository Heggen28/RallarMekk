package bridge

import (
	"bytes"
	"context"
	"crypto/sha1"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"math"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"trmcast/internal/castv2"
	"trmcast/internal/config"
	"trmcast/internal/mdns"
	"trmcast/internal/slimproto"
	"trmcast/internal/stream"
)

const (
	volumeEchoWindow = 1500 * time.Millisecond
	volumeDeadband   = 0.02
	volumeEchoLyrion = 2 * time.Second // Lyrion confirms a volume we sent it within this time
	volumeSettle     = 500 * time.Millisecond

	volumeHeldBack = "reported by the device and not sent to Lyrion"

	pauseSettle      = time.Second // ignore the device's old state this long after a command
	streamBufNominal = 1024 * 1024
	outputBufNominal = 2 * 1024 * 1024

	loadTimeout    = 15 * time.Second
	stopTimeout    = 4 * time.Second
	stopRetryDelay = 2 * time.Second
	stopGiveUp     = 2 * time.Minute // to tell Lyrion to stop
	pausedRetry    = 3 * time.Second // to find a paused device again
	maxRetryDelay  = 5 * time.Minute
	failedStop     = 2 * time.Second // a stop this soon after a failed track is part of Lyrion's answer to it
	loadRetryDelay = 2 * time.Second

	// Music that has been silent for this long never comes back by itself, so that a device that
	// returns in the middle of the night stays quiet. Only somebody who presses play starts it again.
	defaultSilenceLimit = 15 * time.Second // in the middle of a track
	defaultOutageLimit  = 30 * time.Second // between two tracks, or when the device cannot be reached
	defaultStallLimit   = 60 * time.Second // after play was pressed: the device answers, but does not play
	endMargin           = 3 * time.Second  // Lyrion does not always know the exact length of a track

	shutdownStop  = 1500 * time.Millisecond // to stop the device when TrmCast ends
	pauseAttempts = 3                       // then the track is stopped on a device that keeps playing during a pause

	addressTimeout = 15 * time.Second // to find a device that has no address yet
)

type Player struct {
	dev     config.DeviceConfig
	proxy   *stream.Proxy
	httpCli *http.Client

	mu            sync.Mutex
	cfg           *config.Config
	host          string
	port          int
	playerName    string
	health        mdns.HealthResult
	castState     string
	tlsActive     bool
	currentTime   float64
	bytesReceived uint64
	lastError     string
	lastSeen      time.Time
	addressSet    chan struct{} // closed when the address is known
	discover      func()        // starts a search for devices, may be nil
	onHealth      func(mdns.HealthResult)

	// Start coalescer (prevents double LOAD + Immediate STOP thrashing)
	startTimer   *time.Timer
	streamCancel context.CancelFunc
	streamActive bool // Lyrion waits for this track to end
	loaded       bool // the device has accepted this track
	sentSTMs     bool
	upstreamEOF  bool
	reattaching  bool
	lastReattach time.Time
	mediaLost    bool      // Lyrion is paused and the device has no track to continue
	lastSound    time.Time // when the device was last known to play, or somebody pressed play
	pressed      bool      // the current track was started by somebody, not by Lyrion going on to it
	nextDue      bool      // Lyrion has been told that a track is over, and may go on by itself
	failedAt     time.Time // when a track last failed
	silenceLimit time.Duration
	outageLimit  time.Duration
	stallLimit   time.Duration

	// Where the device was in the track when it last said that it had come further, so that a silence
	// nobody could see while the link was gone is found afterwards.
	mediaPos      float64
	mediaPosAt    time.Time // zero before the first position
	mediaPosMoves bool      // this device counts the position while it plays
	duration      float64   // from Lyrion, in seconds, 0 when unknown

	// gen is the number of the current track. Every start, stop and flush from Lyrion takes a new
	// one, and everything that belongs to an older number is ignored.
	gen uint64
	ops *opQueue

	// Volume hysteresis & echo suppression
	lastVolSentAt time.Time
	lastVolSent   float64
	lastVolKnown  float64
	volKnownSet   bool
	volReported   float64 // last level the device itself reported, -1 before the first
	volUnsent     bool    // the device could not be reached with the last volume
	volConfirmed  bool    // the device has reported the volume we sent
	volLate       *time.Timer
	volManaged    bool    // Lyrion controls the volume (not fixed volume)
	volStale      bool    // the device may have another volume than Lyrion and gets the one from Lyrion
	volHeld       float64 // what the device reported while volStale, -1 for nothing
	volHeldMuted  bool
	volSending    bool // sendVolumes is running
	volPushing    bool
	volPushNext   int
	volPushed     [101]time.Time // when each volume was last sent to Lyrion
	volPushLast   int            // the last volume sent to Lyrion
	volPushDone   time.Time
	volLyrion     int         // the last volume from Lyrion, also when it was the answer to one from the device
	volSettle     *time.Timer // runs settleVolume
	volNote       volumeNote

	// Pause. The device and Lyrion can both pause and resume; the other one has to follow.
	paused         bool // what Lyrion believes
	pauseConfirmed bool // the device has agreed
	pauseBusy      int  // commands from Lyrion the device has not answered yet
	pauseChanged   time.Time
	pauseRepeats   int // how often the device has been paused again during this pause
	linkLost       time.Time
	resuming       bool // play after a pause, until runUnpause knows whether the device still has the track

	awaitsStart bool            // Lyrion starts the track itself when every room in the group is ready
	members     map[string]bool // normalized member UDNs reported by a Google Cast group

	cast *castv2.Client
	slim *slimproto.Client

	ctx    context.Context
	cancel context.CancelFunc
}

func NewPlayer(cfg *config.Config, dev config.DeviceConfig, proxy *stream.Proxy) (*Player, error) {
	macBytes, err := config.ParseMAC(dev.MAC)
	if err != nil {
		return nil, err
	}
	uuidSum := sha1.Sum([]byte("trmcast-uuid:" + config.NormalizeUDN(dev.UDN)))
	var uuid [16]byte
	copy(uuid[:], uuidSum[:16])

	name := dev.Name
	if name == "" {
		name = dev.FriendlyName
	}
	dev.AudioMode = config.NormalizeAudioMode(dev.AudioMode)

	p := &Player{
		cfg:        cfg,
		dev:        dev,
		proxy:      proxy,
		httpCli:    &http.Client{Timeout: 3 * time.Second},
		ops:        newOpQueue(),
		host:       dev.StaticIP,
		port:       dev.StaticPort,
		playerName: name,
		castState:  "IDLE",

		volReported:  -1,
		volHeld:      -1,
		volStale:     true,
		silenceLimit: defaultSilenceLimit,
		outageLimit:  defaultOutageLimit,
		stallLimit:   defaultStallLimit,
		addressSet:   make(chan struct{}),
		health:       mdns.HealthResult{HealthState: "offline"},
		members:      make(map[string]bool),
	}

	idle := time.Duration(cfg.IdleDisconnectSec) * time.Second
	cb := castv2.Callbacks{
		OnMediaStatus:    p.onCastMediaStatus,
		OnVolumeChanged:  p.onCastVolumeChanged,
		OnTLSStateChange: p.onCastTLSState,
		OnConnectError:   p.onCastConnectError,
	}
	if isCastGroupModel(dev.Model) {
		selfNorm := config.NormalizeUDN(dev.UDN)
		cb.OnMultizone = func(full bool, members []string, added, removed string) {
			p.onMultizone(selfNorm, full, members, added, removed)
		}
	}
	p.cast = castv2.NewClient(p.host, p.port, idle, cb)
	p.slim = slimproto.NewClient(cfg.LMSHost, cfg.LMSSlimprotoPort, macBytes, uuid, dev.AudioMode, dev.MaxSampleRate, p)
	return p, nil
}

func isCastGroupModel(model string) bool {
	return strings.Contains(strings.ToLower(model), "group")
}

func (p *Player) onMultizone(selfNorm string, full bool, members []string, added, removed string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if full {
		clear(p.members)
		for _, id := range members {
			if norm := config.NormalizeUDN(id); norm != "" && norm != selfNorm {
				p.members[norm] = true
			}
		}
	}
	if norm := config.NormalizeUDN(added); norm != "" && norm != selfNorm {
		p.members[norm] = true
	}
	if norm := config.NormalizeUDN(removed); norm != "" {
		delete(p.members, norm)
	}
}

// MAC returns the Lyrion player MAC assigned to this device.
func (p *Player) MAC() string {
	return p.dev.MAC
}

// HasMember reports whether the given normalized UDN is currently known to belong to this Cast group.
func (p *Player) HasMember(normUDN string) bool {
	if normUDN == "" {
		return false
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.members[normUDN]
}

func (p *Player) AudioMode() string {
	return p.dev.AudioMode
}

// conf returns the current configuration. It is replaced on live reload and never modified.
func (p *Player) conf() *config.Config {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.cfg
}

// ApplyConfig takes over settings that can change while the player runs.
func (p *Player) ApplyConfig(cfg *config.Config, dev config.DeviceConfig) {
	p.mu.Lock()
	p.cfg = cfg
	renamed := dev.Name != "" && dev.Name != p.dev.Name
	if renamed {
		p.dev.Name = dev.Name
		p.playerName = dev.Name
	}
	p.mu.Unlock()
	p.cast.SetIdleTimeout(time.Duration(cfg.IdleDisconnectSec) * time.Second)
	if renamed {
		_ = p.slim.SendSETD(0, dev.Name)
	}
}

func (p *Player) Start(parent context.Context) {
	p.ctx, p.cancel = context.WithCancel(parent)
	go p.ops.run(p.ctx)
	go p.slim.Run(p.ctx)
	go p.statusTicker(p.ctx)
}

func (p *Player) Stop() {
	if p.cancel != nil {
		p.cancel()
	}
	p.mu.Lock()
	playing := p.streamActive && !p.mediaLost
	p.mu.Unlock()
	p.newGeneration()
	if playing {
		// The device would otherwise play on for minutes with what it has fetched, and nobody could stop
		// it in Lyrion.
		ctx, cancel := context.WithTimeout(context.Background(), shutdownStop)
		_ = p.cast.StopMedia(ctx, false)
		cancel()
	}
	p.cast.Disconnect()
	p.slim.Close()
}

// Active reports whether the room is in use, also while it is paused or between two tracks.
func (p *Player) Active() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.streamActive || p.startTimer != nil || (p.loaded && p.castState != "IDLE")
}

// newGeneration makes everything that belongs to the current track invalid and ends its stream.
func (p *Player) newGeneration() uint64 {
	p.mu.Lock()
	p.gen++
	gen := p.gen
	if p.startTimer != nil {
		p.startTimer.Stop()
		p.startTimer = nil
	}
	sc := p.streamCancel
	p.streamCancel = nil
	p.streamActive = false
	p.loaded = false
	p.duration = 0
	p.mediaPosAt = time.Time{}
	p.mediaPosMoves = false
	p.sentSTMs = false
	p.upstreamEOF = false
	p.mediaLost = false
	p.bytesReceived = 0
	p.currentTime = 0
	p.castState = "IDLE"
	p.paused = false
	p.pauseConfirmed = true
	p.pauseRepeats = 0
	p.resuming = false
	p.mu.Unlock()
	if sc != nil {
		sc()
	}
	p.proxy.CancelPlayer(p.playerKey())
	return gen
}

// endTrack marks the track as over. It returns false when it already was, or when Lyrion has moved
// on, so that Lyrion is told exactly once.
func (p *Player) endTrack(gen uint64) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.gen != gen || !p.streamActive {
		return false
	}
	p.streamActive = false
	return true
}

// holdPaused keeps a paused room silent when the device has lost the track, for example because it
// restarted. Lyrion answers any end of track by starting the next one, also while it is paused, so it
// hears nothing until somebody presses play. It returns false when the room is not paused.
func (p *Player) holdPaused(gen uint64, reason string) bool {
	p.mu.Lock()
	hold := p.gen == gen && p.streamActive && p.paused
	first := hold && !p.mediaLost
	if hold {
		p.mediaLost = true
		p.loaded = false
		p.pauseConfirmed = true
		p.castState = "PAUSED"
	}
	p.mu.Unlock()
	if first {
		log.Printf("[%s] Track lost while paused (%s); staying silent until play is pressed", p.GetPlayerName(), reason)
	}
	return hold
}

// continueTrack asks Lyrion to send the current track again from where it was. Lyrion ignores a jump
// in time for a track with a length that it cannot seek in, so such a track starts over. This is the
// only request that can start music, and it is only made as the answer to play in Lyrion.
func (p *Player) continueTrack(gen uint64) {
	command := []any{"time", "+0"}
	if !canContinue(p.httpCli, p.conf(), p.dev.MAC) {
		command = []any{"playlist", "index", "+0"}
	}
	p.mu.Lock()
	wanted := p.gen == gen && !p.paused && p.streamActive
	elapsed := p.currentTime
	p.mu.Unlock()
	if !wanted {
		return
	}
	// Lyrion has counted on since the last report, and would skip up to 3 seconds.
	_ = p.slim.SendSTAT(slimproto.StatData{Event: "STMt", ElapsedSec: uint32(elapsed), ElapsedMs: uint32(elapsed * 1000)})
	time.Sleep(100 * time.Millisecond)
	p.mu.Lock()
	wanted = p.gen == gen && !p.paused && p.streamActive
	p.mu.Unlock()
	if wanted {
		_ = p.pushLMS(command...)
	}
}

// silentLocked reports how long nothing has been heard. Caller holds p.mu.
func (p *Player) silentLocked() time.Duration {
	return time.Since(p.lastSound)
}

func (p *Player) silentTooLong() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.silentLocked() > p.silenceAllowedLocked()
}

// silenceAllowedLocked is how long the room can be silent and still go on by itself. Caller holds p.mu.
func (p *Player) silenceAllowedLocked() time.Duration {
	switch {
	case p.sentSTMs:
		return p.silenceLimit
	case p.pressed && !p.nextDue:
		return p.stallLimit
	}
	return p.outageLimit
}

// notePositionLocked is called when the device says that it plays, and at which place in the track. It
// returns how long the device has been silent since it last said so. Caller holds p.mu.
func (p *Player) notePositionLocked(position float64) (silent time.Duration) {
	now := time.Now()
	if position < 0 || (!p.mediaPosAt.IsZero() && position == p.mediaPos) {
		if !p.mediaPosMoves || p.duration <= 0 {
			// Nothing but the word of the device to go by. The position in a radio station means little.
			p.mediaPosAt, p.lastSound = now, now
		}
		return 0
	}
	if played := position - p.mediaPos; !p.mediaPosAt.IsZero() && played > 0 {
		silent = now.Sub(p.mediaPosAt) - time.Duration(played*float64(time.Second))
		p.mediaPosMoves = true
	}
	p.mediaPos, p.mediaPosAt = position, now
	p.lastSound = now
	return silent
}

// noteEndLocked is called when the track is over. If nobody could see the last part of it, the device
// has at least played until the track could be finished. Caller holds p.mu.
func (p *Player) noteEndLocked() {
	if p.duration <= 0 || p.mediaPosAt.IsZero() {
		return
	}
	end := p.mediaPosAt.Add(time.Duration((p.duration - p.mediaPos) * float64(time.Second)))
	if now := time.Now(); end.After(now) {
		end = now
	}
	if end.After(p.lastSound) {
		p.lastSound = end
	}
}

// playedToEnd reports whether the track must have ended while the device could not be reached: the
// device had fetched all of it, and has had the time to play the rest.
func (p *Player) playedToEnd(gen uint64) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.gen != gen || p.paused || !p.sentSTMs || !p.upstreamEOF || p.duration <= 0 || p.mediaPosAt.IsZero() {
		return false
	}
	left := time.Duration((p.duration - p.mediaPos) * float64(time.Second))
	return time.Since(p.mediaPosAt) > left-endMargin
}

// failTrack ends the track with an error, which makes Lyrion go on to the next one. It is only for
// tracks the device cannot play. When the device is away, use interruptTrack: otherwise Lyrion tries
// one track after the other until the device is back, and then the music starts by itself.
func (p *Player) failTrack(gen uint64, reason string) {
	if p.holdPaused(gen, reason) {
		return
	}
	if p.silentTooLong() {
		p.interruptTrack(gen, reason)
		return
	}
	if !p.endTrack(gen) {
		return
	}
	p.mu.Lock()
	p.nextDue, p.failedAt = true, time.Now()
	p.mu.Unlock()
	p.setLastError(reason)
	p.proxy.CancelPlayer(p.playerKey())
	_ = p.slim.SendSTAT(slimproto.StatData{Event: "STMn"})
}

// interruptTrack stops the music in Lyrion, because somebody stopped or took over the device, or
// because the device is gone. Nothing starts again before somebody presses play.
func (p *Player) interruptTrack(gen uint64, reason string) {
	if p.holdPaused(gen, reason) || !p.endTrack(gen) {
		return
	}
	log.Printf("[%s] Stopping: %s", p.GetPlayerName(), reason)
	p.setLastError(reason)
	p.proxy.CancelPlayer(p.playerKey())
	// Only the command. An STMu makes Lyrion start the next track in a group that already has it ready.
	// Lyrion believes the room is playing until this has got through.
	go p.tellLyrion(gen, "stop")
}

// tellLyrion sends a command that cannot start music, and tries again until Lyrion has got it.
func (p *Player) tellLyrion(gen uint64, command ...any) {
	for end := time.Now().Add(stopGiveUp); time.Now().Before(end) && p.current(gen); time.Sleep(stopRetryDelay) {
		if p.pushLMS(command...) == nil {
			return
		}
	}
}

// stopSilent ends a track that has been silent for too long. The device is stopped at once, also when
// Lyrion does not answer, so that it does not go on by itself with what it has fetched.
func (p *Player) stopSilent(gen uint64, reason string) {
	if p.dropPaused(gen, reason) {
		return
	}
	p.interruptTrack(gen, reason)
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.gen == gen {
		p.ops.add(opStop, p.runStop, nil)
	}
}

// current reports whether gen is still the newest track.
func (p *Player) current(gen uint64) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.gen == gen
}

// dropPaused gives up the track on the device during a pause and makes sure the device is silent.
// Play in Lyrion fetches the track again.
func (p *Player) dropPaused(gen uint64, reason string) bool {
	held := p.holdPaused(gen, reason)
	if held {
		p.ops.add(opStop, p.runStop, nil)
	}
	return held
}

func (p *Player) finishTrack(gen uint64, elapsed float64) {
	if p.holdPaused(gen, "track ended") {
		return
	}
	p.mu.Lock()
	if p.gen == gen {
		p.noteEndLocked()
	}
	p.mu.Unlock()
	if p.silentTooLong() {
		p.interruptTrack(gen, "the track ended after a long silence")
		return
	}
	if !p.endTrack(gen) {
		return
	}
	p.mu.Lock()
	p.nextDue = true
	p.mu.Unlock()
	log.Printf("[%s] The track has ended", p.GetPlayerName())
	for _, event := range []string{"STMd", "STMu"} {
		_ = p.slim.SendSTAT(slimproto.StatData{
			Event:      event,
			ElapsedSec: uint32(elapsed),
			ElapsedMs:  uint32(elapsed * 1000),
		})
	}
}

func (p *Player) playerKey() string {
	return strings.ReplaceAll(strings.ToLower(p.dev.MAC), ":", "")
}

func (p *Player) advertiseIP() string {
	p.mu.Lock()
	peer, cfg := p.host, p.cfg
	p.mu.Unlock()
	if cfg.BindIP != "" {
		return cfg.BindIP
	}
	return config.DetectOutboundIPForPeer(peer, cfg.LMSHost)
}

func (p *Player) UpdateEndpoint(host string, port int, health mdns.HealthResult) {
	p.mu.Lock()
	if p.dev.StaticIP != "" {
		host = p.dev.StaticIP
	}
	if p.dev.StaticPort > 0 {
		port = p.dev.StaticPort
	}
	p.host = host
	p.port = port
	p.health = health
	p.lastSeen = time.Now()
	if host != "" && port > 0 && !p.addressKnownLocked() {
		close(p.addressSet)
	}
	p.mu.Unlock()
	if host != "" && port > 0 {
		p.cast.UpdateEndpoint(host, port)
	}
}

// SetDiscover sets the function that starts a search for devices. Call it before Start.
func (p *Player) SetDiscover(discover func()) {
	p.discover = discover
}

// SetHealthCallback registers a callback invoked when a real Cast TLS connection succeeds or fails.
func (p *Player) SetHealthCallback(fn func(mdns.HealthResult)) {
	p.mu.Lock()
	p.onHealth = fn
	p.mu.Unlock()
}

// AddressKnown reports whether the device has been found.
func (p *Player) AddressKnown() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.addressKnownLocked()
}

func (p *Player) addressKnownLocked() bool {
	select {
	case <-p.addressSet:
		return true
	default:
		return false
	}
}

// waitForAddress gives the search a chance when playback starts before the device is found, which
// is normal just after Lyrion has started.
func (p *Player) waitForAddress(ctx context.Context) {
	if p.AddressKnown() {
		return
	}
	if p.discover != nil {
		p.discover()
	}
	select {
	case <-p.addressSet:
	case <-ctx.Done():
	case <-time.After(addressTimeout):
	}
}

// Endpoint returns the last known address of the device.
func (p *Player) Endpoint() (host string, port int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.host, p.port
}

// CastConnected reports whether the control connection is up, which proves that the device is too.
func (p *Player) CastConnected() bool {
	return p.cast.IsConnected()
}

func (p *Player) UpdateHealth(health mdns.HealthResult) {
	p.mu.Lock()
	p.health = health
	p.mu.Unlock()
}

func (p *Player) Snapshot() config.DeviceStatus {
	p.mu.Lock()
	defer p.mu.Unlock()
	return config.DeviceStatus{
		UDN:                p.dev.UDN,
		Name:               p.playerName,
		FriendlyName:       p.dev.FriendlyName,
		Model:              p.dev.Model,
		IP:                 p.host,
		Port:               p.port,
		MAC:                p.dev.MAC,
		Enabled:            p.dev.Enabled,
		AudioMode:          p.dev.AudioMode,
		SlimprotoConnected: p.slim.IsConnected(),
		CastPortOK:         p.health.CastPortOK,
		EurekaHTTPOK:       p.health.EurekaHTTPOK,
		NestHubWedged:      p.health.NestHubWedged,
		HealthState:        p.health.HealthState,
		CastState:          p.castState,
		TLSActive:          p.tlsActive,
		Volume:             p.lastVolKnown,
		LastError:          p.lastError,
		LastSeenUnix:       p.lastSeen.Unix(),
	}
}

// --- slimproto.Handler ---

func (p *Player) OnConnected() {
	cfg, name := p.conf(), p.GetPlayerName()
	log.Printf("[%s] slimproto connected to %s:%d (mac=%s mode=%s)", name, cfg.LMSHost, cfg.LMSSlimprotoPort, p.dev.MAC, p.dev.AudioMode)
	_ = p.slim.SendSETD(0, name)
}

func (p *Player) OnDisconnected(err error) {
	if err != nil {
		log.Printf("[%s] slimproto disconnected: %v", p.GetPlayerName(), err)
	}
}

func (p *Player) GetPlayerName() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.playerName
}

func (p *Player) OnSetName(name string) {
	name = strings.TrimRight(name, "\x00") // Lyrion sends a C string
	if name == "" {
		return
	}
	p.mu.Lock()
	p.playerName = name
	p.mu.Unlock()
}

// OnAude tells whether the player is on. Lyrion only pauses a player that is turned off, so the track
// is taken away from the device here. Then there is nothing left that can start.
func (p *Player) OnAude(spdif, dac bool) {
	if spdif || dac {
		return
	}
	p.mu.Lock()
	gen, paused := p.gen, p.paused && p.streamActive && !p.mediaLost
	p.mu.Unlock()
	if paused {
		p.dropPaused(gen, "turned off in Lyrion")
	}
}

func (p *Player) OnStrm(cmd slimproto.StrmCommand) {
	switch cmd.Command {
	case 't': // heartbeat / status request
		p.mu.Lock()
		elapsed := p.currentTime
		br := p.bytesReceived
		p.mu.Unlock()
		_ = p.slim.SendSTAT(slimproto.StatData{
			Event:           "STMt",
			StreamBufSize:   streamBufNominal,
			StreamBufFull:   streamBufNominal / 2,
			BytesReceived:   br,
			OutputBufSize:   outputBufNominal,
			OutputBufFull:   outputBufNominal / 2,
			ElapsedSec:      uint32(elapsed),
			ElapsedMs:       uint32(elapsed * 1000),
			ServerTimestamp: cmd.ReplayGain,
		})
	case 'q', 'f': // quit / flush
		if p.Active() {
			log.Printf("[%s] Lyrion: stop", p.GetPlayerName())
		}
		p.newGeneration()
		p.mu.Lock()
		if time.Since(p.failedAt) > failedStop {
			p.nextDue = false
		}
		p.mu.Unlock()
		_ = p.slim.SendSTAT(slimproto.StatData{Event: "STMf"})
		if cmd.Command == 'q' {
			p.ops.add(opStop, p.runStop, nil)
		}
	case 'p': // pause
		if cmd.ReplayGain > 0 {
			return // Pause for some milliseconds, to adjust a synchronised room. A Cast device cannot do that.
		}
		log.Printf("[%s] Lyrion: pause", p.GetPlayerName())
		p.mu.Lock()
		p.resuming = false
		elapsed := p.currentTime
		if p.loaded {
			p.castState = "PAUSED"
		}
		p.paused = true
		p.pauseConfirmed = false
		p.pauseRepeats = 0
		p.pauseBusy++
		p.mu.Unlock()
		_ = p.slim.SendSTAT(slimproto.StatData{
			Event:      "STMp",
			ElapsedSec: uint32(elapsed),
			ElapsedMs:  uint32(elapsed * 1000),
		})
		p.ops.add(opTransport, p.runPause, p.pauseDone)
	case 'u': // unpause
		p.mu.Lock()
		kind := opTransport
		if p.mediaLost {
			kind = opStart // Do not wait for a stop that cannot get through. The track is loaded again.
		}
		gen, wasPaused := p.gen, p.paused
		if wasPaused && p.slim.JustWoke() {
			p.mu.Unlock()
			log.Printf("[%s] Staying paused: play may have been pressed long ago", p.GetPlayerName())
			go p.tellLyrion(gen, "pause", "1")
			return
		}
		p.paused = false
		p.pauseConfirmed = true
		p.pauseBusy++
		if wasPaused {
			p.lastSound = time.Now()
			p.mediaPosAt = time.Time{} // The pause is not a silence.
			p.resuming = true
			p.volUnsent = p.volManaged // whatever has happened to the volume during the pause
		}
		p.mu.Unlock()
		if wasPaused {
			log.Printf("[%s] Lyrion: play after a pause", p.GetPlayerName())
		}
		p.ops.add(kind, func(ctx context.Context) { p.runUnpause(ctx, gen, wasPaused) }, p.pauseDone)
	case 's': // start stream (coalesced to prevent double LOAD / Immediate STOP thrashing)
		p.mu.Lock()
		paused := p.paused
		// Lyrion may be carrying out something that was pressed long ago, or go on where it was.
		late := p.silentLocked() > p.silenceLimit && p.slim.JustWoke()
		tooLong := p.nextDue && p.silentLocked() > p.outageLimit
		what := "start"
		p.pressed = !p.nextDue
		if p.pressed && !late {
			p.lastSound = time.Now()
		}
		if p.nextDue {
			what = "next track"
		}
		p.nextDue = false
		p.mu.Unlock()
		log.Printf("[%s] Lyrion: %s", p.GetPlayerName(), what)
		if paused || tooLong {
			p.refuseStart(paused)
			return
		}
		p.scheduleStart(cmd, late)
	}
}

// refuseStart answers a start that nobody has asked for. When somebody chooses other music, Lyrion
// sends a stop first, and that ends the pause. Without it Lyrion goes on to the next track by itself:
// during a pause because the track ended just as somebody pressed pause, or after a long silence
// because the next track took that long to find.
func (p *Player) refuseStart(paused bool) {
	gen := p.newGeneration()
	p.mu.Lock()
	if p.gen != gen {
		p.mu.Unlock()
		return
	}
	p.paused = paused
	p.streamActive = true
	p.mu.Unlock()
	if !p.dropPaused(gen, "the next track came during the pause") {
		p.interruptTrack(gen, "nobody has asked for this track recently")
	}
}

func (p *Player) runStop(ctx context.Context) {
	start := time.Now()
	for {
		tryCtx, cancel := context.WithTimeout(ctx, stopTimeout)
		err := p.cast.StopMedia(tryCtx, p.conf().StopReceiverOnStop)
		cancel()
		if err == nil || ctx.Err() != nil {
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(retryDelay(stopRetryDelay, time.Since(start))):
		}
	}
}

// retryDelay is how long to wait before the next attempt to reach a device that has been gone for
// this long. Screens have locked up when they were asked too often.
func retryDelay(shortest, gone time.Duration) time.Duration {
	return min(max(gone/4, shortest), maxRetryDelay)
}

func (p *Player) pauseDone() {
	p.mu.Lock()
	p.pauseBusy--
	p.pauseChanged = time.Now()
	p.mu.Unlock()
}

func (p *Player) runPause(ctx context.Context) {
	ctx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	if err := p.cast.Pause(ctx); err != nil && !errors.Is(err, context.Canceled) {
		log.Printf("[%s] Cast PAUSE failed: %v", p.GetPlayerName(), err)
	}
}

// followDevice lets Lyrion follow when somebody pauses on the device itself or in Google Home. It
// never works the other way: a device that plays during a pause is paused again, since it cannot be
// told whether somebody pressed play there or the device started by itself.
func (p *Player) followDevice(gen uint64, state string) {
	p.mu.Lock()
	if p.paused && state == "PAUSED" {
		p.pauseConfirmed = true
	}
	if !p.loaded || !p.streamActive || !p.sentSTMs || p.pauseBusy > 0 || time.Since(p.pauseChanged) < pauseSettle {
		p.mu.Unlock()
		return
	}
	again := p.paused && state == "PLAYING"
	pause := !p.paused && state == "PAUSED"
	stubborn := again && p.pauseRepeats >= pauseAttempts
	if again && !stubborn {
		p.pauseRepeats++
		p.pauseBusy++
	}
	if pause {
		p.paused = true
		p.pauseConfirmed = true
		p.pauseChanged = time.Now()
	}
	p.mu.Unlock()

	switch {
	case stubborn:
		p.dropPaused(gen, "the device does not stay paused")
	case again:
		log.Printf("[%s] The device plays during a pause; pausing it again", p.GetPlayerName())
		p.ops.add(opTransport, p.runPause, p.pauseDone)
	case pause:
		log.Printf("[%s] Paused on the device", p.GetPlayerName())
		go func() { _ = p.pushLMS("pause", "1") }()
	}
}

// runUnpause continues the track. wasPaused is false when Lyrion sends the command to a room that is
// not paused, for example at the start of a short track. That must never fetch a track.
func (p *Player) runUnpause(ctx context.Context, gen uint64, wasPaused bool) {
	tryCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	p.mu.Lock()
	lost := p.mediaLost
	p.mu.Unlock()
	err := castv2.ErrNoActiveMediaSession
	if !lost {
		if err = p.resendVolume(tryCtx); err == nil {
			err = p.cast.Play(tryCtx)
		}
	}
	if ctx.Err() != nil {
		return // A newer command has taken over.
	}
	p.mu.Lock()
	if p.gen != gen || p.paused {
		p.mu.Unlock()
		return
	}
	p.resuming = false
	elapsed := p.currentTime
	if err == nil {
		p.castState = "PLAYING"
	}
	active := p.streamActive
	p.mu.Unlock()
	switch {
	case err == nil:
		go p.startVolume()
		_ = p.slim.SendSTAT(slimproto.StatData{
			Event:      "STMr",
			ElapsedSec: uint32(elapsed),
			ElapsedMs:  uint32(elapsed * 1000),
		})
	case !wasPaused || !active:
		log.Printf("[%s] Cast PLAY failed: %v", p.GetPlayerName(), err)
	case errors.Is(err, castv2.ErrNoActiveMediaSession):
		log.Printf("[%s] Track was lost during the pause; asking Lyrion to continue from %.0f s", p.GetPlayerName(), elapsed)
		p.continueTrack(gen)
	default:
		p.cast.Abort()
		p.interruptTrack(gen, "play: "+err.Error())
	}
}

// scheduleStart waits a moment before the start, so that several quick track changes give one LOAD.
func (p *Player) scheduleStart(cmd slimproto.StrmCommand, late bool) {
	gen := p.newGeneration()
	debounce := time.Duration(p.conf().StartDebounceMs) * time.Millisecond

	p.mu.Lock()
	defer p.mu.Unlock()
	if p.gen != gen {
		return
	}
	p.startTimer = time.AfterFunc(debounce, func() {
		p.mu.Lock()
		defer p.mu.Unlock()
		if p.gen == gen {
			p.startTimer = nil
			p.ops.add(opStart, func(ctx context.Context) { p.executeStart(ctx, gen, cmd, late) }, nil)
		}
	})
}

func (p *Player) executeStart(ctx context.Context, gen uint64, cmd slimproto.StrmCommand, late bool) {
	if late {
		if !alarmRings(p.httpCli, p.conf(), p.dev.MAC) {
			if p.current(gen) {
				p.refuseStart(false)
			}
			return
		}
		p.mu.Lock()
		p.lastSound = time.Now()
		p.mu.Unlock()
	}
	cfg := p.conf()
	upHost := cfg.LMSHost
	if cmd.ServerIP != nil && !cmd.ServerIP.Equal(net.IPv4zero) {
		upHost = cmd.ServerIP.String()
	}
	upPort := int(cmd.ServerPort)
	if upPort <= 0 {
		upPort = cfg.LMSHTTPPort
	}
	useTLS := (cmd.Flags & 0x20) != 0

	p.mu.Lock()
	if p.gen != gen {
		p.mu.Unlock()
		return
	}
	p.streamActive = true
	p.awaitsStart = cmd.Autostart == '0' || cmd.Autostart == '2'
	p.mu.Unlock()

	_ = p.slim.SendSTAT(slimproto.StatData{Event: "STMc"})

	p.waitForAddress(ctx)
	if ctx.Err() != nil {
		return
	}
	advIP := p.advertiseIP()
	meta := p.fetchLMSMetadata(advIP)

	// The stream outlives this function; it ends when newGeneration calls streamCancel. Until then
	// a newer command must be able to interrupt the connection phase through ctx.
	streamCtx, sc := context.WithCancel(p.ctx)
	stop := context.AfterFunc(ctx, sc)
	streamURL, ct, _, err := p.proxy.StartSession(streamCtx, stream.SessionSpec{
		PlayerKey:      p.playerKey(),
		AdvertiseIP:    advIP,
		UpstreamHost:   upHost,
		UpstreamPort:   upPort,
		UseTLS:         useTLS,
		RawHTTPRequest: cmd.RequestString,
		FormatByte:     cmd.Format,
		PCM: stream.PCMFormat{
			SampleSize: cmd.PCMSampleSize,
			SampleRate: cmd.PCMSampleRate,
			Channels:   cmd.PCMChannels,
			Endianness: cmd.PCMEndianness,
		},
		OnHeaders: func(raw []byte) {
			_ = p.slim.SendRESP(raw)
		},
		OnMetadata: func(block []byte) {
			_ = p.slim.SendMETA(block)
		},
		OnBytesRead: func(n int64) {
			p.mu.Lock()
			if p.gen == gen {
				p.bytesReceived = uint64(n)
			}
			p.mu.Unlock()
		},
		OnUpstreamEOF: func(uerr error) {
			p.mu.Lock()
			current := p.gen == gen
			if current {
				p.upstreamEOF = true
			}
			p.mu.Unlock()
			if !current {
				return
			}
			if uerr == nil {
				_ = p.slim.SendDSCO(0)
			} else {
				_ = p.slim.SendDSCO(2)
			}
		},
	})
	stop()
	if err != nil {
		sc()
		if ctx.Err() == nil {
			log.Printf("[%s] upstream start failed: %v", p.GetPlayerName(), err)
			p.failTrack(gen, err.Error())
		}
		return
	}

	p.mu.Lock()
	if p.gen != gen {
		p.mu.Unlock()
		sc()
		return
	}
	p.streamCancel = sc
	p.duration = meta.Duration
	p.mu.Unlock()

	err = p.load(ctx, castv2.LoadRequest{
		ContentID:   streamURL,
		ContentType: ct,
		Metadata:    meta,
		Autoplay:    true,
		Tag:         gen,
	})
	switch {
	case ctx.Err() != nil:
		return
	case errors.Is(err, castv2.ErrLoadFailed):
		log.Printf("[%s] Cast LOAD failed: %v", p.GetPlayerName(), err)
		p.failTrack(gen, err.Error())
		return
	case err != nil:
		p.interruptTrack(gen, "load: "+err.Error())
		return
	}

	p.mu.Lock()
	if p.gen == gen {
		p.loaded = true
		if p.streamActive {
			p.lastError = ""
		}
	}
	p.mu.Unlock()
}

// load puts the track on the device. A device that cannot be reached is tried again for a short while.
// A LOAD without an answer may still be on its way, and is cancelled by closing the connection.
func (p *Player) load(ctx context.Context, req castv2.LoadRequest) error {
	for {
		loadCtx, cancel := context.WithTimeout(ctx, loadTimeout)
		err := p.resendVolume(loadCtx)
		if err == nil {
			err = p.cast.Load(loadCtx, req)
		}
		cancel()
		if err == nil || ctx.Err() != nil || errors.Is(err, castv2.ErrLoadFailed) || errors.Is(err, castv2.ErrLoadCancelled) {
			return err
		}
		p.cast.Abort()
		p.mu.Lock()
		giveUp := p.silentLocked()+loadRetryDelay > p.outageLimit
		p.mu.Unlock()
		if giveUp {
			return err
		}
		log.Printf("[%s] Cast LOAD failed, trying again: %v", p.GetPlayerName(), err)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(loadRetryDelay):
		}
	}
}

// OnAudg sets the volume chosen in Lyrion on the device, 1:1.
func (p *Player) OnAudg(cmd slimproto.AudgCommand) {
	if cmd.Adjust == 0 {
		p.mu.Lock()
		p.volManaged = false
		p.volUnsent = false
		p.mu.Unlock()
		return // Fixed volume in Lyrion: the device keeps its own.
	}
	volume := lyrionVolume(cmd)

	p.mu.Lock()
	p.volLyrion = volume
	if time.Since(p.volPushed[volume]) < volumeEchoLyrion {
		// Lyrion's answer to a volume set on the device. The device may already be further on.
		if p.volSettle == nil {
			p.volSettle = time.AfterFunc(volumeSettle, p.settleVolume)
		}
		p.mu.Unlock()
		return
	}
	p.setVolumeLocked(volume)
}

// settleVolume runs when the answers to volumes set on the device should have arrived. If the last one
// is not the answer to the last volume, somebody has set it back in Lyrion in the meantime.
func (p *Player) settleVolume() {
	p.mu.Lock()
	p.volSettle = nil
	switch {
	case p.volPushing || time.Since(p.volPushDone) < volumeSettle:
		p.volSettle = time.AfterFunc(volumeSettle, p.settleVolume)
	case p.volManaged && p.volLyrion != p.volPushLast && math.Abs(float64(p.volLyrion)/100-p.lastVolSent) >= 0.005:
		p.setVolumeLocked(p.volLyrion)
		return
	}
	p.mu.Unlock()
}

// setVolumeLocked takes over a volume that was set in Lyrion. The caller holds p.mu, which is released here.
func (p *Player) setVolumeLocked(volume int) {
	level := float64(volume) / 100
	if p.volKnownSet && math.Abs(level-p.lastVolSent) < 0.005 && time.Since(p.lastVolSentAt) < 250*time.Millisecond {
		p.mu.Unlock()
		return
	}
	p.volManaged = true
	if p.volKnownSet {
		p.noteVolumeLocked("set in Lyrion", p.lastVolSent, level)
	}
	p.lastVolSent = level
	p.lastVolSentAt = time.Now()
	p.lastVolKnown = level
	p.volKnownSet = true
	p.volConfirmed = false
	// Sent only while the room plays. Otherwise somebody may be using the device for something else,
	// and Lyrion sends the volume of every room when it starts. It is sent before the next track
	// instead, and before a pause ends.
	start := p.volumeWantedLocked() && !p.volSending
	p.volUnsent = true
	p.volSending = p.volSending || start
	p.mu.Unlock()

	if start {
		go p.sendVolumes()
	}
}

// volumeWantedLocked tells if a new volume in Lyrion goes to the device at once. Without the link we do
// not know what the device plays, so then it waits for tryReattach. Caller holds p.mu.
func (p *Player) volumeWantedLocked() bool {
	return p.streamActive && !p.paused && p.cast.IsConnected()
}

// sendVolumes sends the volume from Lyrion, one command at a time, until the device has the last one.
// Lyrion changes the volume in many small steps, and a slow device would otherwise report the first
// ones so late that they look like somebody using its buttons.
func (p *Player) sendVolumes() {
	for {
		p.mu.Lock()
		if !p.volUnsent || !p.volumeWantedLocked() {
			p.volSending = false
			p.mu.Unlock()
			return
		}
		level := p.lastVolSent
		p.mu.Unlock()
		err := p.sendVolume(p.ctx, level)
		p.mu.Lock()
		if err != nil {
			p.volSending = false
			p.mu.Unlock()
			return
		}
		p.lastVolSentAt = time.Now()
		p.mu.Unlock()
	}
}

func (p *Player) sendVolume(ctx context.Context, level float64) error {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	p.mu.Lock()
	held := p.volHeld
	p.mu.Unlock()
	err := p.cast.SetVolume(ctx, level, level == 0)
	p.mu.Lock()
	if p.lastVolSent == level {
		p.volUnsent = err != nil
	}
	if err == nil && p.volStale {
		if held >= 0 {
			p.noteVolumeLocked("the device got the volume from Lyrion", held, level)
		}
		p.volStale = false
		if p.volHeld >= 0 {
			p.volReported = p.volHeld
		}
		p.volHeld = -1
	}
	p.mu.Unlock()
	if err != nil {
		log.Printf("[%s] Cast SET_VOLUME(%.2f) failed: %v", p.GetPlayerName(), level, err)
	}
	return err
}

// acceptVolume is called when the link is back and the track has been playing all the time. The device
// has not restarted, so somebody may have used its buttons in the meantime, and Lyrion follows.
func (p *Player) acceptVolume() {
	p.mu.Lock()
	if p.roomSilentLocked() {
		p.mu.Unlock()
		return // Still volStale, so the next sound comes at the volume in Lyrion.
	}
	held, muted := p.volHeld, p.volHeldMuted
	p.volStale = p.volUnsent
	p.volHeld = -1
	start := p.volUnsent && p.volumeWantedLocked() && !p.volSending
	p.volSending = p.volSending || start
	p.mu.Unlock()
	if start {
		p.sendVolumes()
	} else if held >= 0 {
		p.onCastVolumeChanged(held, muted)
	}
}

// startVolume settles the volume when a track has started or continues after a pause, if the device
// reported another one since we last sent it. From now on Lyrion follows the device.
func (p *Player) startVolume() {
	if err := p.resendVolume(p.ctx); err != nil {
		return
	}
	p.mu.Lock()
	p.volStale = !p.tlsActive // false also when the volume is fixed in Lyrion
	p.volHeld = -1
	p.mu.Unlock()
}

// resendVolume makes sure that music never starts at another volume than the one in Lyrion, because
// the device could not be reached when the volume was set, or because it has restarted since. An
// error means that the device has not got it.
func (p *Player) resendVolume(ctx context.Context) error {
	p.mu.Lock()
	unsent, level := p.volUnsent || (p.volStale && p.volManaged), p.lastVolSent
	if unsent {
		p.lastVolSentAt = time.Now()
	}
	p.mu.Unlock()
	if !unsent {
		return nil
	}
	return p.sendVolume(ctx, level)
}

// --- CastV2 Callbacks ---

func (p *Player) onCastTLSState(active bool) {
	var cb func(mdns.HealthResult)
	var ready mdns.HealthResult
	p.mu.Lock()
	p.tlsActive = active
	if active {
		ready = mdns.HealthResult{CastPortOK: true, HealthState: "ready"}
		p.health = ready
		cb = p.onHealth
	} else {
		p.volStale = true
		p.volHeld = -1
		p.linkLost = time.Now()
	}
	p.mu.Unlock()
	if active && cb != nil {
		cb(ready)
	}
}

func (p *Player) onCastConnectError(err error) {
	p.mu.Lock()
	host, port, name, cb := p.host, p.port, p.playerName, p.onHealth
	ctx := p.ctx
	p.mu.Unlock()
	if host == "" || (ctx != nil && ctx.Err() != nil) {
		return
	}
	diagCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	h := mdns.DiagnoseCastFailure(diagCtx, host, 8008)
	if h.NestHubWedged {
		log.Printf("[%s] Cast port %d failed while HTTP 8008 is awake (port_wedged): %v", name, port, err)
	}
	p.UpdateHealth(h)
	if cb != nil {
		cb(h)
	}
}

func (p *Player) onCastMediaStatus(st castv2.MediaStatus) {
	p.mu.Lock()
	gen := p.gen
	if st.Tag != gen {
		p.mu.Unlock()
		return // Late news about an earlier track.
	}
	p.castState = st.PlayerState
	if st.CurrentTime >= 0 {
		p.currentTime = st.CurrentTime
	}
	var silent time.Duration
	if st.PlayerState == "PLAYING" && !p.paused {
		silent = p.notePositionLocked(st.CurrentTime)
	}
	tooLong := p.sentSTMs && silent > p.silenceLimit
	started := st.PlayerState == "PLAYING" && !p.sentSTMs
	if started {
		p.sentSTMs = true
	}
	awaitsStart, resuming := p.awaitsStart, p.resuming
	p.mu.Unlock()

	if tooLong {
		p.stopSilent(gen, fmt.Sprintf("the device was silent for %.0f s", silent.Seconds()))
		return
	}

	if started {
		log.Printf("[%s] The music has started", p.GetPlayerName())
		go p.startVolume()
		if awaitsStart {
			// Without this Lyrion never regards a group as playing. Pause does nothing then, and other
			// kinds of players in the group stay silent.
			_ = p.slim.SendSTAT(slimproto.StatData{Event: "STMl", StreamBufSize: streamBufNominal, StreamBufFull: streamBufNominal})
		}
		_ = p.slim.SendSTAT(slimproto.StatData{
			Event:         "STMs",
			StreamBufSize: streamBufNominal,
			StreamBufFull: streamBufNominal,
			OutputBufSize: outputBufNominal,
			OutputBufFull: outputBufNominal,
			ElapsedSec:    uint32(st.CurrentTime),
			ElapsedMs:     uint32(st.CurrentTime * 1000),
		})
	}
	if st.PlayerState != "IDLE" {
		p.followDevice(gen, st.PlayerState)
		return
	}
	switch st.IdleReason {
	case "FINISHED":
		p.finishTrack(gen, st.CurrentTime)
	case "ERROR":
		log.Printf("[%s] Chromecast IDLE reason=ERROR", p.GetPlayerName())
		p.failTrack(gen, "Chromecast reported playback ERROR")
	case "CANCELLED", "INTERRUPTED":
		if resuming {
			return // The track was lost during the pause. runUnpause asks Lyrion to continue it.
		}
		p.interruptTrack(gen, "the device ended the track ("+st.IdleReason+")")
	}
}

func (p *Player) onCastVolumeChanged(level float64, muted bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.volStale {
		if p.volManaged && level != p.volHeld {
			p.noteVolumeLocked(volumeHeldBack, p.lastVolSent, level)
		}
		p.volHeld, p.volHeldMuted = level, muted // acceptVolume or resendVolume decides
		return
	}
	if muted {
		level = 0
	}
	sameAsSent := p.volKnownSet && math.Abs(level-p.lastVolSent) <= volumeDeadband
	changed := math.Abs(level-p.volReported) >= 0.005
	p.volReported = level
	p.lastVolKnown = level
	p.volKnownSet = true
	if sameAsSent {
		p.volConfirmed = true
		return
	}
	if p.roomSilentLocked() {
		p.reportVolumeLocked() // Also in the echo window. Nothing is lost by sending it once more.
		return
	}
	if rest := p.volumeEchoLocked(); rest > 0 {
		// Speaker pairs report odd values just after a change, so wait for the final one. A TV with
		// locked volume never confirms what we sent; its volume must not reach Lyrion.
		if p.volConfirmed && p.volLate == nil {
			p.volLate = time.AfterFunc(rest, p.lateVolume)
		}
		return
	}
	if changed {
		p.reportVolumeLocked()
	}
}

// volumeEchoLocked is how long a volume from the device may still be an answer to ours. Caller holds p.mu.
func (p *Player) volumeEchoLocked() time.Duration {
	if p.volSending {
		return volumeEchoWindow
	}
	return volumeEchoWindow - time.Since(p.lastVolSentAt)
}

// lateVolume tells Lyrion about a volume that is still there when it can no longer be an answer to ours.
func (p *Player) lateVolume() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.volLate = nil
	if !p.volConfirmed || math.Abs(p.lastVolKnown-p.lastVolSent) <= volumeDeadband {
		return
	}
	if rest := p.volumeEchoLocked(); rest > 0 {
		p.volLate = time.AfterFunc(rest, p.lateVolume)
		return
	}
	p.reportVolumeLocked()
}

// reportVolumeLocked sends the volume of the device to Lyrion while it plays. In a silent room it is
// kept back, since a speaker that joins its group again changes the volume of the group. The device
// then gets the volume from Lyrion before the next sound. Caller holds p.mu.
func (p *Player) reportVolumeLocked() {
	if p.roomSilentLocked() || p.cfg.VolumeMode != "bidirectional" {
		p.noteVolumeLocked(volumeHeldBack, p.lastVolSent, p.lastVolKnown)
		p.volHeld, p.volHeldMuted = p.lastVolKnown, false
		p.lastVolKnown = p.lastVolSent
		p.volStale = true
		return
	}
	p.noteVolumeLocked("set on the device and sent to Lyrion", p.lastVolSent, p.lastVolKnown)
	p.lastVolSent = p.lastVolKnown
	p.pushVolumeLocked(min(max(int(math.Round(p.lastVolKnown*100)), 0), 100))
}

// roomSilentLocked tells if the room is stopped, paused or still waiting for the first sound of a track
// or after a pause.
// Caller holds p.mu.
func (p *Player) roomSilentLocked() bool {
	return !p.streamActive || p.paused || p.resuming || !p.sentSTMs
}

func (p *Player) statusTicker(ctx context.Context) {
	ticker := time.NewTicker(1 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			p.mu.Lock()
			playing := p.castState == "PLAYING"
			active := p.streamActive
			if playing {
				p.currentTime += 1.0
			}
			elapsed := p.currentTime
			br := p.bytesReceived
			gen, paused := p.gen, p.paused
			connected := p.cast.IsConnected()
			held := p.paused && p.pauseConfirmed
			wanted := active && !p.mediaLost && !held
			gone := wanted && p.loaded && !connected && p.silentLocked() > p.outageLimit
			stalled := wanted && !p.paused && (connected || !p.loaded) && p.silentLocked() > p.silenceAllowedLocked()
			needReattach := wanted && !gone && p.loaded && !connected && !p.reattaching && time.Since(p.lastReattach) >= 2*time.Second
			if held && active && !p.mediaLost && p.loaded && !connected && !p.reattaching {
				// The device could start to play without us seeing it. Find it again, but only to read what
				// it does, and with fewer attempts as time goes by.
				needReattach = time.Since(p.lastReattach) >= retryDelay(pausedRetry, time.Since(p.linkLost))
			}
			// The device and Lyrion disagree, or we do not know yet whether a pause got through.
			unsettled := p.loaded && active && (!p.pauseConfirmed || p.paused != (p.castState == "PAUSED"))
			if needReattach {
				p.reattaching = true
				p.lastReattach = time.Now()
			}
			p.mu.Unlock()

			switch {
			case gone:
				p.stopSilent(gen, "the device cannot be reached")
			case stalled:
				p.stopSilent(gen, "the device does not play")
			case needReattach:
				go p.tryReattach(ctx, gen)
			}

			if playing {
				_ = p.slim.SendSTAT(slimproto.StatData{
					Event:         "STMt",
					StreamBufSize: streamBufNominal,
					StreamBufFull: streamBufNominal / 2,
					BytesReceived: br,
					OutputBufSize: outputBufNominal,
					OutputBufFull: outputBufNominal / 2,
					ElapsedSec:    uint32(elapsed),
					ElapsedMs:     uint32(elapsed * 1000),
				})
			}
			if (playing || unsettled || (active && !paused)) && connected {
				_ = p.cast.GetMediaStatus(ctx)
			}
		}
	}
}

func (p *Player) tryReattach(parent context.Context, gen uint64) {
	defer func() {
		p.mu.Lock()
		p.reattaching = false
		p.mu.Unlock()
	}()

	reCtx, cancel := context.WithTimeout(parent, 5*time.Second)
	defer cancel()
	hasMedia, err := p.cast.ReattachMediaSession(reCtx)
	if err != nil {
		return
	}
	if hasMedia {
		log.Printf("[%s] Reattached to active Cast media session after 8009 drop", p.GetPlayerName())
		p.acceptVolume()
		return
	}

	// Connected back to the device, but the track is gone.
	if p.cast.OwnAppIdle() && p.playedToEnd(gen) {
		log.Printf("[%s] The track ended while the device could not be reached", p.GetPlayerName())
		p.mu.Lock()
		elapsed := p.duration
		p.mu.Unlock()
		p.finishTrack(gen, elapsed)
		return
	}
	// The device has restarted, or something else has happened that nobody asked for.
	reason := "the device has restarted"
	if p.cast.OtherAppRunning() {
		reason = "the device was taken over"
	}
	p.interruptTrack(gen, reason)
}

func (p *Player) setLastError(msg string) {
	p.mu.Lock()
	p.lastError = msg
	p.mu.Unlock()
}

// --- Optional LMS JSON-RPC helpers ---

// streamingIndex asks the plugin which playlist entry Lyrion is sending. Between two tracks "status"
// still answers with the one that just ended. Without an answer, "-" (the current entry) is used.
func (p *Player) streamingIndex() any {
	var reply struct {
		Result struct {
			Index lyrionValue `json:"index"`
		} `json:"result"`
	}
	if err := queryLyrion(p.httpCli, p.conf(), p.dev.MAC, &reply, "trmcast", "streaming"); err != nil || reply.Result.Index == "" {
		return "-"
	}
	return reply.Result.Index
}

func (p *Player) fetchLMSMetadata(advIP string) castv2.MediaMetadata {
	now, err := playerStatus(p.httpCli, p.conf(), p.dev.MAC, advIP, p.streamingIndex())
	if err != nil || now.meta == (castv2.MediaMetadata{}) {
		return castv2.MediaMetadata{Title: p.GetPlayerName()}
	}
	return now.meta
}

// pushLMS sends a command for this player to Lyrion. Except in continueTrack it must be one that
// cannot start music.
func (p *Player) pushLMS(command ...any) error {
	cfg := p.conf()
	url := fmt.Sprintf("http://%s:%d/jsonrpc.js", cfg.LMSHost, cfg.LMSHTTPPort)
	body, _ := json.Marshal(map[string]any{
		"id":     1,
		"method": "slim.request",
		"params": []any{p.dev.MAC, command},
	})
	resp, err := p.httpCli.Post(url, "application/json", bytes.NewReader(body))
	if err != nil {
		return err
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return nil
}
