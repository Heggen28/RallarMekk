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
	pauseSettle      = time.Second     // ignore the device's old state this long after a command
	streamBufNominal = 1024 * 1024
	outputBufNominal = 2 * 1024 * 1024

	loadTimeout    = 15 * time.Second
	stopTimeout    = 4 * time.Second
	stopRetryDelay = 2 * time.Second
	stopGiveUp     = 2 * time.Minute // by then the device has played out its buffer
	resumeInterval = 30 * time.Second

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
	hasDuration  bool
	sentSTMs     bool
	upstreamEOF  bool
	reattaching  bool
	lastReattach time.Time
	lastResume   time.Time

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
	volPushing    bool
	volPushNext   int
	volPushed     [101]time.Time // when each volume was last sent to Lyrion

	// Pause. The device and Lyrion can both pause and resume; the other one has to follow.
	paused         bool // what Lyrion believes
	pauseConfirmed bool // the device has agreed
	pauseBusy      int  // commands from Lyrion the device has not answered yet
	pauseChanged   time.Time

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

		volReported: -1,
		addressSet:  make(chan struct{}),
		health:      mdns.HealthResult{HealthState: "offline"},
	}

	idle := time.Duration(cfg.IdleDisconnectSec) * time.Second
	p.cast = castv2.NewClient(p.host, p.port, idle, castv2.Callbacks{
		OnMediaStatus:    p.onCastMediaStatus,
		OnVolumeChanged:  p.onCastVolumeChanged,
		OnTLSStateChange: p.onCastTLSState,
		OnConnectError:   p.onCastConnectError,
	})
	p.slim = slimproto.NewClient(cfg.LMSHost, cfg.LMSSlimprotoPort, macBytes, uuid, dev.AudioMode, dev.MaxSampleRate, p)
	return p, nil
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
	p.newGeneration()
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
	p.hasDuration = false
	p.sentSTMs = false
	p.upstreamEOF = false
	p.bytesReceived = 0
	p.currentTime = 0
	p.castState = "IDLE"
	p.paused = false
	p.pauseConfirmed = true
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

// failTrack ends the track with an error, which makes Lyrion go on to the next one.
func (p *Player) failTrack(gen uint64, reason string) {
	if !p.endTrack(gen) {
		return
	}
	p.setLastError(reason)
	p.proxy.CancelPlayer(p.playerKey())
	_ = p.slim.SendSTAT(slimproto.StatData{Event: "STMn"})
}

// interruptTrack ends the track because somebody stopped or took over the device.
func (p *Player) interruptTrack(gen uint64) {
	if !p.endTrack(gen) {
		return
	}
	p.proxy.CancelPlayer(p.playerKey())
	_ = p.slim.SendSTAT(slimproto.StatData{Event: "STMu"})
	go p.pushLMS("stop")
}

func (p *Player) finishTrack(gen uint64, elapsed float64) {
	if !p.endTrack(gen) {
		return
	}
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

func (p *Player) OnAude(spdif, dac bool) {
	// No-op for Cast devices.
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
		p.newGeneration()
		_ = p.slim.SendSTAT(slimproto.StatData{Event: "STMf"})
		if cmd.Command == 'q' {
			p.ops.add(opStop, p.runStop, nil)
		}
	case 'p': // pause
		p.mu.Lock()
		elapsed := p.currentTime
		if p.loaded {
			p.castState = "PAUSED"
		}
		p.paused = true
		p.pauseConfirmed = false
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
		gen := p.gen
		p.paused = false
		p.pauseConfirmed = true
		p.pauseBusy++
		p.mu.Unlock()
		p.ops.add(opTransport, func(ctx context.Context) { p.runUnpause(ctx, gen) }, p.pauseDone)
	case 's': // start stream (coalesced to prevent double LOAD / Immediate STOP thrashing)
		p.scheduleStart(cmd)
	}
}

func (p *Player) runStop(ctx context.Context) {
	giveUp := time.Now().Add(stopGiveUp)
	for {
		tryCtx, cancel := context.WithTimeout(ctx, stopTimeout)
		err := p.cast.StopMedia(tryCtx, p.conf().StopReceiverOnStop)
		cancel()
		if err == nil || ctx.Err() != nil {
			return
		}
		if time.Now().After(giveUp) {
			log.Printf("[%s] Cast STOP given up: %v", p.GetPlayerName(), err)
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(stopRetryDelay):
		}
	}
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

// followDevice lets Lyrion follow when somebody pauses or resumes on the device itself or in Google
// Home. If the device never got a pause from Lyrion, for example because the link was down, the
// pause is sent again instead.
func (p *Player) followDevice(state string) {
	p.mu.Lock()
	if p.paused && state == "PAUSED" {
		p.pauseConfirmed = true
	}
	if !p.loaded || !p.streamActive || !p.sentSTMs || p.pauseBusy > 0 || time.Since(p.pauseChanged) < pauseSettle {
		p.mu.Unlock()
		return
	}
	again := p.paused && state == "PLAYING" && !p.pauseConfirmed
	pause := !p.paused && state == "PAUSED"
	resume := p.paused && state == "PLAYING" && p.pauseConfirmed
	if again {
		p.pauseBusy++
	}
	if pause || resume {
		p.paused = pause
		p.pauseConfirmed = true
		p.pauseChanged = time.Now()
	}
	p.mu.Unlock()

	switch {
	case again:
		p.ops.add(opTransport, p.runPause, p.pauseDone)
	case pause:
		go p.pushLMS("pause", "1")
	case resume:
		go p.pushLMS("pause", "0")
	}
}

func (p *Player) runUnpause(ctx context.Context, gen uint64) {
	tryCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	err := p.cast.Play(tryCtx)
	if ctx.Err() != nil {
		return // A newer command has taken over.
	}
	p.mu.Lock()
	if p.gen != gen {
		p.mu.Unlock()
		return
	}
	elapsed := p.currentTime
	if err == nil {
		p.castState = "PLAYING"
	}
	p.mu.Unlock()
	if err != nil {
		log.Printf("[%s] Cast PLAY (unpause) failed: %v", p.GetPlayerName(), err)
		p.setLastError(err.Error())
		event := "STMn"
		if errors.Is(err, castv2.ErrNoActiveMediaSession) {
			event = "STMu"
		}
		if p.endTrack(gen) {
			_ = p.slim.SendSTAT(slimproto.StatData{Event: event})
		}
		return
	}
	_ = p.slim.SendSTAT(slimproto.StatData{
		Event:      "STMr",
		ElapsedSec: uint32(elapsed),
		ElapsedMs:  uint32(elapsed * 1000),
	})
}

// scheduleStart waits a moment before the start, so that several quick track changes give one LOAD.
func (p *Player) scheduleStart(cmd slimproto.StrmCommand) {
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
			p.ops.add(opStart, func(ctx context.Context) { p.executeStart(ctx, gen, cmd) }, nil)
		}
	})
}

func (p *Player) executeStart(ctx context.Context, gen uint64, cmd slimproto.StrmCommand) {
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
	p.hasDuration = meta.Duration > 0
	p.mu.Unlock()

	loadCtx, cancel := context.WithTimeout(ctx, loadTimeout)
	defer cancel()
	p.resendVolume(loadCtx)
	err = p.cast.Load(loadCtx, castv2.LoadRequest{
		ContentID:   streamURL,
		ContentType: ct,
		Metadata:    meta,
		Autoplay:    true,
		Tag:         gen,
	})
	switch {
	case ctx.Err() != nil:
		return
	case errors.Is(err, castv2.ErrLoadCancelled):
		log.Printf("[%s] Cast LOAD cancelled on the device", p.GetPlayerName())
		p.interruptTrack(gen)
		return
	case err != nil:
		log.Printf("[%s] Cast LOAD failed: %v", p.GetPlayerName(), err)
		p.failTrack(gen, err.Error())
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

// OnAudg sets the volume chosen in Lyrion on the device, 1:1.
func (p *Player) OnAudg(cmd slimproto.AudgCommand) {
	if cmd.Adjust == 0 {
		return // Fixed volume in Lyrion: the device keeps its own.
	}
	volume := lyrionVolume(cmd)
	level := float64(volume) / 100

	p.mu.Lock()
	if time.Since(p.volPushed[volume]) < volumeEchoLyrion {
		// Lyrion's answer to a volume set on the device. The device may already be further on.
		p.mu.Unlock()
		return
	}
	if p.volKnownSet && math.Abs(level-p.lastVolSent) < 0.005 && time.Since(p.lastVolSentAt) < 250*time.Millisecond {
		p.mu.Unlock()
		return
	}
	p.lastVolSent = level
	p.lastVolSentAt = time.Now()
	p.lastVolKnown = level
	p.volKnownSet = true
	p.volConfirmed = false
	reachable := p.addressKnownLocked()
	if !reachable {
		p.volUnsent = true // Sent before the first track.
	}
	p.mu.Unlock()

	if reachable {
		go p.sendVolume(p.ctx, level)
	}
}

func (p *Player) sendVolume(ctx context.Context, level float64) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	err := p.cast.SetVolume(ctx, level, level == 0)
	p.mu.Lock()
	if p.lastVolSent == level {
		p.volUnsent = err != nil
	}
	p.mu.Unlock()
	if err != nil {
		log.Printf("[%s] Cast SET_VOLUME(%.2f) failed: %v", p.GetPlayerName(), level, err)
	}
}

// resendVolume makes sure a track does not start at an old volume because the device could not be
// reached when the volume was set.
func (p *Player) resendVolume(ctx context.Context) {
	p.mu.Lock()
	unsent, level := p.volUnsent, p.lastVolSent
	if unsent {
		p.lastVolSentAt = time.Now()
	}
	p.mu.Unlock()
	if unsent {
		p.sendVolume(ctx, level)
	}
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
	started := st.PlayerState == "PLAYING" && !p.sentSTMs
	if started {
		p.sentSTMs = true
	}
	p.mu.Unlock()

	if started {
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
		p.followDevice(st.PlayerState)
		return
	}
	switch st.IdleReason {
	case "FINISHED":
		p.finishTrack(gen, st.CurrentTime)
	case "ERROR":
		log.Printf("[%s] Chromecast IDLE reason=ERROR", p.GetPlayerName())
		p.failTrack(gen, "Chromecast reported playback ERROR")
	case "CANCELLED", "INTERRUPTED":
		log.Printf("[%s] Chromecast IDLE reason=%s", p.GetPlayerName(), st.IdleReason)
		p.interruptTrack(gen)
	}
}

func (p *Player) onCastVolumeChanged(level float64, muted bool) {
	if muted {
		level = 0
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	sameAsSent := p.volKnownSet && math.Abs(level-p.lastVolSent) <= volumeDeadband
	changed := math.Abs(level-p.volReported) >= 0.005
	p.volReported = level
	p.lastVolKnown = level
	p.volKnownSet = true
	if sameAsSent {
		p.volConfirmed = true
		return
	}
	if rest := volumeEchoWindow - time.Since(p.lastVolSentAt); rest > 0 {
		// Speaker pairs report odd values just after a change, so wait for the final one. A TV with
		// locked volume never confirms what we sent; its volume must not reach Lyrion.
		if p.volConfirmed && p.volLate == nil {
			p.volLate = time.AfterFunc(rest, func() {
				p.mu.Lock()
				defer p.mu.Unlock()
				p.volLate = nil
				if math.Abs(p.lastVolKnown-p.lastVolSent) > volumeDeadband && time.Since(p.lastVolSentAt) >= volumeEchoWindow {
					p.reportVolumeLocked()
				}
			})
		}
		return
	}
	if changed {
		p.reportVolumeLocked()
	}
}

// reportVolumeLocked sends the volume of the device to Lyrion. Caller holds p.mu.
func (p *Player) reportVolumeLocked() {
	if p.cfg.VolumeMode != "bidirectional" {
		return
	}
	p.lastVolSent = p.lastVolKnown
	p.pushVolumeLocked(min(max(int(math.Round(p.lastVolKnown*100)), 0), 100))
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
			needReattach := active && p.loaded && !p.cast.IsConnected() && !p.reattaching && time.Since(p.lastReattach) >= 2*time.Second
			gen := p.gen
			// The device and Lyrion disagree, or we do not know yet whether a pause got through.
			unsettled := p.loaded && active && (!p.pauseConfirmed || p.paused != (p.castState == "PAUSED"))
			if needReattach {
				p.reattaching = true
				p.lastReattach = time.Now()
			}
			p.mu.Unlock()

			if needReattach {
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
			if (playing || unsettled) && p.cast.IsConnected() {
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
		return
	}

	// Connected back to receiver, but the media session is gone.
	p.mu.Lock()
	if p.gen != gen || !p.streamActive {
		p.mu.Unlock()
		return
	}
	elapsed := p.currentTime
	finished := p.upstreamEOF
	canResume := p.hasDuration && elapsed > 0 && time.Since(p.lastResume) > resumeInterval
	p.castState = "IDLE"
	p.mu.Unlock()

	switch {
	case p.cast.OtherAppRunning():
		log.Printf("[%s] Device was taken over during 8009 outage", p.GetPlayerName())
		p.interruptTrack(gen)
	case finished:
		log.Printf("[%s] Track finished during 8009 outage; sending STMd+STMu to advance", p.GetPlayerName())
		p.finishTrack(gen, elapsed)
	case canResume:
		log.Printf("[%s] Device restarted at %.0f s; asking Lyrion to continue from there", p.GetPlayerName(), elapsed)
		p.mu.Lock()
		p.lastResume = time.Now()
		p.mu.Unlock()
		p.pushLMS("time", "+0")
	default:
		p.failTrack(gen, "Playback ended while the device was unreachable")
	}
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
	_, meta, err := playerStatus(p.httpCli, p.conf(), p.dev.MAC, advIP, p.streamingIndex())
	if err != nil || meta == (castv2.MediaMetadata{}) {
		return castv2.MediaMetadata{Title: p.GetPlayerName()}
	}
	return meta
}

// pushLMS sends a command for this player to Lyrion.
func (p *Player) pushLMS(command ...any) {
	cfg := p.conf()
	url := fmt.Sprintf("http://%s:%d/jsonrpc.js", cfg.LMSHost, cfg.LMSHTTPPort)
	body, _ := json.Marshal(map[string]any{
		"id":     1,
		"method": "slim.request",
		"params": []any{p.dev.MAC, command},
	})
	resp, err := p.httpCli.Post(url, "application/json", bytes.NewReader(body))
	if err == nil {
		_ = resp.Body.Close()
	}
}
