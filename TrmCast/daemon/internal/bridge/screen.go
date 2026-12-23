package bridge

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"image"
	"io"
	"log"
	"net/http"
	"strings"
	"sync"
	"time"

	"trmcast/internal/castv2"
	"trmcast/internal/config"
	"trmcast/internal/display"
	"trmcast/internal/mdns"
	"trmcast/internal/stream"
)

const (
	screenTimeout    = 12 * time.Second
	screenPoll       = 2 * time.Second
	screenCheck      = 15 * time.Second // is the picture still there, or is a busy screen free again
	screenLoaded     = 5 * time.Second  // by then the picture has been fetched, or it never will be
	screenRefresh    = 8 * time.Minute  // smart displays go back to their clock after about ten
	screenAfterStop  = 45 * time.Second
	screenAfterPause = 5 * time.Minute
	maxCoverBytes    = 12 << 20
	maxCoverPixels   = 40_000_000
)

// Screen shows what a player in Lyrion plays, as a picture on a Cast device that is not in use. It
// asks Lyrion only, so it can follow any player, and it has nothing to do with the audio.
type Screen struct {
	name   string
	key    string
	w, h   int
	proxy  *stream.Proxy
	cast   *castv2.Client
	http   *http.Client
	conf   func() *config.Config
	inUse  func() bool // the device plays for its own room
	done   chan struct{}
	cancel context.CancelFunc

	mu       sync.Mutex
	host     string
	port     int
	follow   string // MAC of the player
	onHealth func(mdns.HealthResult)
}

func NewScreen(ctx context.Context, dev config.DeviceConfig, model string, proxy *stream.Proxy, conf func() *config.Config, inUse func() bool, onHealth func(mdns.HealthResult)) *Screen {
	s := &Screen{
		name:     dev.Name,
		key:      config.NormalizeUDN(dev.UDN),
		proxy:    proxy,
		http:     &http.Client{Timeout: 6 * time.Second},
		conf:     conf,
		inUse:    inUse,
		onHealth: onHealth,
		done:     make(chan struct{}),
	}
	s.w, s.h = screenSize(model)
	ctx, s.cancel = context.WithCancel(ctx)
	s.cast = castv2.NewClient("", 0, 45*time.Second, castv2.Callbacks{
		OnTLSStateChange: func(active bool) {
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
	go s.run(ctx)
	return s
}

func screenSize(model string) (w, h int) {
	switch m := strings.ToLower(model); {
	case strings.Contains(m, "hub max"):
		return 1280, 800
	case strings.Contains(m, "hub"):
		return 1024, 600
	}
	return 1920, 1080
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

// Close removes the picture and stops.
func (s *Screen) Close() {
	s.cancel()
	<-s.done
}

func (s *Screen) run(ctx context.Context) {
	defer close(s.done)
	ticker := time.NewTicker(screenPoll)
	defer ticker.Stop()
	var (
		followed string
		meta     castv2.MediaMetadata // the track on the screen, or the one waiting for it
		shown    bool                 // the picture is on the screen as far as we know
		loadedAt time.Time
		nextTry  time.Time // zero: nothing to do before the next track
		quiet    time.Time // since when the player has been silent
		lastErr  string
	)
	clear := func(ctx context.Context) {
		ctx, cancel := context.WithTimeout(ctx, screenTimeout)
		defer cancel()
		if err := s.cast.ClearPicture(ctx); err != nil && ctx.Err() == nil {
			log.Printf("[screen %s] clear: %v", s.name, err)
		}
		meta, shown, nextTry = castv2.MediaMetadata{}, false, time.Time{}
	}
	for {
		select {
		case <-ctx.Done():
			end, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			_ = s.cast.ClearPicture(end)
			cancel()
			s.cast.Disconnect()
			return
		case <-ticker.C:
		}
		s.mu.Lock()
		mac, host := s.follow, s.host
		s.mu.Unlock()
		if mac != followed {
			clear(ctx)
			followed, quiet = mac, time.Time{}
		}
		if mac == "" || host == "" {
			continue
		}
		cfg := s.conf()
		advIP := cfg.BindIP
		if advIP == "" {
			advIP = config.DetectOutboundIPForPeer(host, cfg.LMSHost)
		}
		mode, now, err := playerStatus(s.http, cfg, mac, advIP, "-")
		if err != nil {
			continue // Lyrion is restarting. Leave the picture as it is.
		}
		if mode != "play" {
			if quiet.IsZero() {
				quiet = time.Now()
			}
			limit := screenAfterStop
			if mode == "pause" {
				limit = screenAfterPause
			}
			if time.Since(quiet) > limit && meta != (castv2.MediaMetadata{}) {
				clear(ctx)
			}
			continue
		}
		quiet = time.Time{}
		now.Duration = 0
		if now.Title == "" {
			continue
		}
		if now != meta {
			meta, shown, nextTry = now, false, time.Now()
		}
		if nextTry.IsZero() || time.Now().Before(nextTry) {
			continue
		}

		stepCtx, cancel := context.WithTimeout(ctx, screenTimeout)
		if shown {
			err = s.cast.PictureShown(stepCtx)
		}
		switch {
		case s.inUse():
			err = castv2.ErrScreenBusy
		case !shown || (err == nil && time.Since(loadedAt) > screenRefresh):
			if err = s.show(stepCtx, advIP, meta); err == nil {
				loadedAt = time.Now()
			}
		}
		shown = err == nil
		nextTry = time.Now().Add(screenCheck)
		if shown && time.Since(loadedAt) < time.Second {
			nextTry = time.Now().Add(screenLoaded)
		}
		if errors.Is(err, castv2.ErrPictureGone) {
			// Somebody closed it on the screen, or the screen could not fetch it and is black. Leave
			// the screen alone and come back with the next track.
			_ = s.cast.ClearPicture(stepCtx)
			nextTry = time.Time{}
		}
		cancel()
		text := ""
		if err != nil && ctx.Err() == nil {
			text = err.Error()
		}
		if text != "" && text != lastErr {
			log.Printf("[screen %s] %v", s.name, err)
		}
		lastErr = text
	}
}

func (s *Screen) show(ctx context.Context, advIP string, meta castv2.MediaMetadata) error {
	cover, err := s.fetchCover(ctx, meta.CoverURL)
	if err != nil {
		log.Printf("[screen %s] cover: %v", s.name, err) // the text is shown without it
	}
	jpeg, err := display.Render(display.Track{Title: meta.Title, Artist: meta.Artist, Album: meta.Album, Cover: cover}, s.w, s.h)
	if err != nil {
		return err
	}
	path := s.proxy.SetPicture(s.key, jpeg)
	return s.cast.ShowPicture(ctx, fmt.Sprintf("http://%s:%d%s", advIP, s.proxy.Port(), path), meta.Title)
}

func (s *Screen) fetchCover(ctx context.Context, url string) (image.Image, error) {
	if url == "" {
		return nil, nil
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	resp, err := s.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxCoverBytes))
	if err != nil {
		return nil, err
	}
	size, _, err := image.DecodeConfig(bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	if size.Width <= 0 || size.Height <= 0 || size.Width*size.Height > maxCoverPixels {
		return nil, fmt.Errorf("unusable size %dx%d", size.Width, size.Height)
	}
	img, _, err := image.Decode(bytes.NewReader(raw))
	return img, err
}
