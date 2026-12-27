package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"trmcast/internal/bridge"
	"trmcast/internal/config"
	"trmcast/internal/mdns"
	"trmcast/internal/parentwatch"
	"trmcast/internal/stream"
)

const (
	healthInterval = 15 * time.Second
	healthRecheck  = 3 * time.Second
	staleMDNSAfter = 35 * time.Second
	offlineAfter   = 65 * time.Second
	// Devices that are off and not in the configuration leave the list after this long.
	forgetAfter = 90 * time.Second
)

type Manager struct {
	configPath   string
	statusPath   string
	proxy        *stream.Proxy
	heartbeatSeq atomic.Uint64

	mu          sync.Mutex
	cfg         *config.Config
	cfgModTime  time.Time
	discovered  map[string]mdns.DiscoveredDevice
	healthCache map[string]mdns.HealthResult
	players     map[string]*bridge.Player
	lastAddress map[string]config.DeviceStatus // from the status file of the previous run
	discover    func()
	screens     map[string]*bridge.Screen
}

func newManager(cfg *config.Config, configPath, statusPath string, proxy *stream.Proxy) *Manager {
	return &Manager{
		configPath:  configPath,
		statusPath:  statusPath,
		proxy:       proxy,
		cfg:         cfg,
		discovered:  make(map[string]mdns.DiscoveredDevice),
		healthCache: make(map[string]mdns.HealthResult),
		players:     make(map[string]*bridge.Player),
		screens:     make(map[string]*bridge.Screen),
	}
}

// loadLastAddresses reads where the devices were when the daemon last ran.
func (m *Manager) loadLastAddresses() {
	m.lastAddress = make(map[string]config.DeviceStatus)
	for _, d := range config.ReadStatus(m.statusPath).Devices {
		if d.IP != "" && d.Port > 0 {
			m.lastAddress[config.NormalizeUDN(d.UDN)] = d
		}
	}
}

// addressMissing reports whether a device in use has not been found yet.
func (m *Manager) addressMissing() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, p := range m.players {
		if !p.AddressKnown() {
			return true
		}
	}
	return false
}

// lastKnownHosts returns the old addresses of devices that have not been found yet, plus
// discovered devices whose last mDNS packet is getting stale, so they can be refreshed via
// unicast UDP mDNS (5353) without touching Cast port 8009.
func (m *Manager) lastKnownHosts() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	seen := make(map[string]bool)
	var hosts []string
	add := func(ip string) {
		if ip != "" && !seen[ip] {
			seen[ip] = true
			hosts = append(hosts, ip)
		}
	}
	for norm, p := range m.players {
		if p.AddressKnown() {
			continue
		}
		if last, ok := m.lastAddress[norm]; ok {
			add(last.IP)
		} else if d := m.cfg.DeviceByUDN(norm); d != nil && d.LastIP != "" {
			add(d.LastIP)
		}
	}
	for _, d := range m.discovered {
		if d.IP != "" && time.Since(d.LastSeen) > staleMDNSAfter {
			add(d.IP)
		}
	}
	return hosts
}

func (m *Manager) setDeviceHealth(norm string, h mdns.HealthResult) {
	m.mu.Lock()
	m.healthCache[norm] = h
	p := m.players[norm]
	m.mu.Unlock()
	if p != nil {
		p.UpdateHealth(h)
	}
}

func (m *Manager) onDiscovered(ctx context.Context, d mdns.DiscoveredDevice) {
	norm := config.NormalizeUDN(d.UDN)

	m.mu.Lock()
	d.LastSeen = time.Now()
	m.discovered[norm] = d
	health := mdns.HealthResult{CastPortOK: true, HealthState: "ready"}
	if prev, ok := m.healthCache[norm]; ok && prev.HealthState == "port_wedged" {
		health = prev
	}
	m.healthCache[norm] = health
	p := m.players[norm]
	cfgDev := m.cfg.DeviceByUDN(d.UDN)
	ignored := m.cfg.IsIgnoredUDN(d.UDN)
	autoEnable := m.cfg.AutoEnableNew
	m.mu.Unlock()

	if ignored {
		if p != nil {
			m.mu.Lock()
			delete(m.players, norm)
			m.mu.Unlock()
			p.Stop()
		}
		return
	}

	if p != nil {
		p.UpdateEndpoint(d.IP, d.Port, health)
		return
	}

	if cfgDev != nil && cfgDev.Enabled {
		m.ensurePlayer(ctx, *cfgDev, d, health)
	} else if cfgDev == nil && autoEnable {
		dev := config.DeviceConfig{
			UDN:           d.UDN,
			Name:          d.FriendlyName,
			FriendlyName:  d.FriendlyName,
			Model:         d.Model,
			MAC:           config.DeterministicMAC(d.UDN),
			Enabled:       true,
			AudioMode:     "auto",
			MaxSampleRate: 96000,
		}
		m.ensurePlayer(ctx, dev, d, health)
	}
}

func (m *Manager) ensurePlayer(ctx context.Context, dev config.DeviceConfig, disc mdns.DiscoveredDevice, health mdns.HealthResult) {
	norm := config.NormalizeUDN(dev.UDN)
	m.mu.Lock()
	if _, exists := m.players[norm]; exists {
		m.mu.Unlock()
		return
	}
	cfg := m.cfg
	m.mu.Unlock()

	if dev.FriendlyName == "" {
		dev.FriendlyName = disc.FriendlyName
	}
	if dev.Model == "" {
		dev.Model = disc.Model
	}
	p, err := bridge.NewPlayer(cfg, dev, m.proxy)
	if err != nil {
		log.Printf("skip device %s: %v", dev.UDN, err)
		return
	}
	if disc.IP != "" {
		p.UpdateEndpoint(disc.IP, disc.Port, health)
	}
	p.SetDiscover(m.discover)
	p.SetHealthCallback(func(h mdns.HealthResult) { m.setDeviceHealth(norm, h) })

	m.mu.Lock()
	if _, exists := m.players[norm]; !exists {
		m.players[norm] = p
		m.mu.Unlock()
		p.Start(ctx)
		return
	}
	m.mu.Unlock()
}

// updateScreens starts and stops the screens that follow a player. The address of a screen comes from
// its own mDNS answer, so a picture never ends up in another room.
func (m *Manager) updateScreens(ctx context.Context) {
	m.mu.Lock()
	defer m.mu.Unlock()
	wanted := make(map[string]bool)
	for _, dev := range m.cfg.Devices {
		norm := config.NormalizeUDN(dev.UDN)
		if dev.Follow == "" || strings.EqualFold(dev.Follow, dev.MAC) || m.cfg.IsIgnoredUDN(norm) {
			continue
		}
		wanted[norm] = true
		d, found := m.discovered[norm]
		if !found || d.IP == "" || !d.HasScreen() {
			continue // Off, or not found yet. A running screen keeps its last address.
		}
		s := m.screens[norm]
		if s == nil {
			screenNorm := norm
			s = bridge.NewScreen(ctx, dev, d.Model, m.proxy, m.config, func() bool { return m.screenInUse(screenNorm) }, func(h mdns.HealthResult) { m.setDeviceHealth(screenNorm, h) })
			s.SetGroups(m.groupsFor)
			m.screens[norm] = s
		}
		s.UpdateEndpoint(d.IP, d.Port)
		s.Follow(dev.Follow)
	}
	for norm, s := range m.screens {
		if !wanted[norm] {
			delete(m.screens, norm)
			go s.Close()
		}
	}
}

func (m *Manager) config() *config.Config {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.cfg
}

// groupsFor returns the Lyrion MACs of Cast groups whose known members include the device
// identified by followMAC. m.mu is released before querying any Player.
func (m *Manager) groupsFor(followMAC string) []string {
	if followMAC == "" {
		return nil
	}
	type candidate struct {
		mac    string
		player *bridge.Player
	}
	m.mu.Lock()
	var targetNorm string
	for _, dev := range m.cfg.Devices {
		if strings.EqualFold(dev.MAC, followMAC) {
			targetNorm = config.NormalizeUDN(dev.UDN)
			break
		}
	}
	if targetNorm == "" {
		for norm, d := range m.discovered {
			if strings.EqualFold(config.DeterministicMAC(d.UDN), followMAC) {
				targetNorm = norm
				break
			}
		}
	}
	var cands []candidate
	if targetNorm != "" {
		for norm, p := range m.players {
			if norm != targetNorm {
				cands = append(cands, candidate{mac: p.MAC(), player: p})
			}
		}
	}
	m.mu.Unlock()

	var out []string
	for _, c := range cands {
		if c.player.HasMember(targetNorm) {
			out = append(out, strings.ToLower(c.mac))
		}
	}
	sort.Strings(out)
	return out
}

// screenInUse reports whether the screen device is currently playing for its own room or as part
// of an active Cast group. m.mu is released before querying any Player.
func (m *Manager) screenInUse(norm string) bool {
	m.mu.Lock()
	own := m.players[norm]
	others := make([]*bridge.Player, 0, len(m.players))
	for pNorm, p := range m.players {
		if pNorm != norm {
			others = append(others, p)
		}
	}
	m.mu.Unlock()
	if own != nil && own.Active() {
		return true
	}
	for _, p := range others {
		if p.Active() && p.HasMember(norm) {
			return true
		}
	}
	return false
}

// checkHealth updates device liveness without ever opening idle TCP connections to Cast port 8009.
// Disabled/unconfigured devices rely solely on mDNS LastSeen; enabled players and active screens
// use their active TLS connection, fresh mDNS, or harmless HTTP :8008 eureka_info checks.
func (m *Manager) checkHealth(ctx context.Context) {
	m.checkHealthWithEurekaPort(ctx, 8008)
}

func (m *Manager) checkHealthWithEurekaPort(ctx context.Context, eurekaPort int) {
	type target struct {
		norm, ip string
		port     int
		lastSeen time.Time
		prev     mdns.HealthResult
		player   *bridge.Player
		screen   *bridge.Screen
	}
	m.mu.Lock()
	targets := make(map[string]target)
	for norm, d := range m.discovered {
		targets[norm] = target{
			norm:     norm,
			ip:       d.IP,
			port:     d.Port,
			lastSeen: d.LastSeen,
			prev:     m.healthCache[norm],
			screen:   m.screens[norm],
		}
	}
	for norm, p := range m.players {
		ip, port := p.Endpoint()
		t := targets[norm]
		t.norm = norm
		if ip != "" {
			t.ip = ip
		}
		if port > 0 {
			t.port = port
		}
		t.prev = m.healthCache[norm]
		t.player = p
		t.screen = m.screens[norm]
		targets[norm] = t
	}
	m.mu.Unlock()

	var wg sync.WaitGroup
	for _, t := range targets {
		if t.ip == "" || t.port <= 0 {
			continue
		}
		wg.Add(1)
		go func(t target) {
			defer wg.Done()
			var health mdns.HealthResult

			if t.player == nil && t.screen == nil {
				// Disabled or unconfigured device: zero TCP/HTTP connections.
				if t.lastSeen.IsZero() || time.Since(t.lastSeen) > offlineAfter {
					health = mdns.HealthResult{CastPortOK: false, HealthState: "offline"}
				} else if t.prev.HealthState == "port_wedged" {
					health = t.prev
				} else {
					health = mdns.HealthResult{CastPortOK: true, HealthState: "ready"}
				}
			} else if (t.player != nil && t.player.CastConnected()) || (t.screen != nil && t.screen.CastConnected()) {
				health = mdns.HealthResult{CastPortOK: true, HealthState: "ready"}
			} else if t.prev.HealthState == "port_wedged" {
				httpAlive, eurekaOK, uptime := mdns.ProbeEureka(ctx, t.ip, eurekaPort)
				switch {
				case eurekaOK && t.prev.EurekaUptime > 0 && uptime > 0 && uptime+30 < t.prev.EurekaUptime:
					health = mdns.HealthResult{CastPortOK: true, EurekaHTTPOK: true, EurekaUptime: uptime, HealthState: "ready"}
				case eurekaOK:
					health = t.prev
					if health.EurekaUptime == 0 && uptime > 0 {
						health.EurekaUptime = uptime
					}
				case !httpAlive && (t.lastSeen.IsZero() || time.Since(t.lastSeen) > offlineAfter):
					health = mdns.HealthResult{CastPortOK: false, HealthState: "offline"}
				default:
					health = t.prev
				}
			} else if !t.lastSeen.IsZero() && time.Since(t.lastSeen) <= staleMDNSAfter {
				health = mdns.HealthResult{CastPortOK: true, HealthState: "ready"}
			} else {
				httpAlive, eurekaOK, uptime := mdns.ProbeEureka(ctx, t.ip, eurekaPort)
				if !httpAlive && (t.lastSeen.IsZero() || time.Since(t.lastSeen) > offlineAfter) {
					select {
					case <-ctx.Done():
						return
					case <-time.After(healthRecheck):
					}
					httpAlive, eurekaOK, uptime = mdns.ProbeEureka(ctx, t.ip, eurekaPort)
				}
				switch {
				case httpAlive:
					health = mdns.HealthResult{CastPortOK: true, EurekaHTTPOK: eurekaOK, EurekaUptime: uptime, HealthState: "ready"}
				case !t.lastSeen.IsZero() && time.Since(t.lastSeen) <= offlineAfter:
					health = mdns.HealthResult{CastPortOK: true, HealthState: "ready"}
				default:
					health = mdns.HealthResult{CastPortOK: false, HealthState: "offline"}
				}
			}

			m.mu.Lock()
			defer m.mu.Unlock()
			if d, ok := m.discovered[t.norm]; ok && (d.IP != t.ip || d.Port != t.port) {
				return // It moved while we were looking.
			}
			// Do not overwrite a fresh port_wedged transition that occurred while we were checking.
			if cur, ok := m.healthCache[t.norm]; ok && cur.HealthState == "port_wedged" && t.prev.HealthState != "port_wedged" {
				return
			}
			if t.player != nil {
				t.player.UpdateHealth(health)
			}
			m.healthCache[t.norm] = health
			if d, ok := m.discovered[t.norm]; ok && health.HealthState == "offline" &&
				time.Since(d.LastSeen) > forgetAfter && m.cfg.DeviceByUDN(t.norm) == nil && !m.cfg.IsIgnoredUDN(t.norm) {
				delete(m.discovered, t.norm)
				delete(m.healthCache, t.norm)
			}
		}(t)
	}
	wg.Wait()
}

func (m *Manager) runHealthChecks(ctx context.Context) {
	ticker := time.NewTicker(healthInterval)
	defer ticker.Stop()
	for {
		m.checkHealth(ctx)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (m *Manager) reloadIfChanged(ctx context.Context) {
	if m.configPath == "" {
		return
	}
	fi, err := os.Stat(m.configPath)
	if err != nil {
		return
	}
	m.mu.Lock()
	same := !m.cfgModTime.IsZero() && fi.ModTime().Equal(m.cfgModTime)
	m.mu.Unlock()
	if same {
		return
	}

	newCfg, err := config.Load(m.configPath)
	if err != nil {
		log.Printf("config reload error: %v", err)
		return
	}

	m.mu.Lock()
	m.cfg = newCfg
	m.cfgModTime = fi.ModTime()

	// Stop players that were disabled, removed, ignored, or changed audio_mode (without touching unchanged players).
	var toStop []*bridge.Player
	for norm, p := range m.players {
		d := newCfg.DeviceByUDN(norm)
		if d == nil || !d.Enabled || newCfg.IsIgnoredUDN(norm) || config.NormalizeAudioMode(d.AudioMode) != p.AudioMode() {
			toStop = append(toStop, p)
			delete(m.players, norm)
			continue
		}
		p.ApplyConfig(newCfg, *d)
	}

	// Entries the user has just cleaned up must not come back from the discovery cache.
	for norm := range m.discovered {
		if m.healthCache[norm].HealthState == "offline" && newCfg.DeviceByUDN(norm) == nil && !newCfg.IsIgnoredUDN(norm) {
			delete(m.discovered, norm)
			delete(m.healthCache, norm)
		}
	}

	// Start every enabled device immediately (even before first mDNS reply) so it always appears in Lyrion 24/7.
	type startItem struct {
		dev    config.DeviceConfig
		disc   mdns.DiscoveredDevice
		health mdns.HealthResult
	}
	var toStart []startItem
	for _, dev := range newCfg.Devices {
		if !dev.Enabled || newCfg.IsIgnoredUDN(dev.UDN) {
			continue
		}
		norm := config.NormalizeUDN(dev.UDN)
		if _, running := m.players[norm]; running {
			continue
		}
		disc := m.discovered[norm]
		if disc.IP == "" {
			disc.UDN = dev.UDN
			disc.FriendlyName = dev.FriendlyName
			if dev.StaticIP != "" {
				disc.IP = dev.StaticIP
				disc.Port = dev.StaticPort
			}
			if disc.IP != "" && disc.Port <= 0 {
				disc.Port = 8009
			}
		}
		toStart = append(toStart, startItem{dev: dev, disc: disc, health: m.healthCache[norm]})
	}
	m.mu.Unlock()

	for _, p := range toStop {
		p.Stop()
	}
	for _, item := range toStart {
		m.ensurePlayer(ctx, item.dev, item.disc, item.health)
	}
}

func (m *Manager) writeStatus() {
	m.mu.Lock()
	cfg := m.cfg
	devs := make([]config.DeviceStatus, 0, len(m.discovered)+len(m.players))
	seen := make(map[string]bool)

	for norm, p := range m.players {
		st := p.Snapshot()
		if last, ok := m.lastAddress[norm]; ok && st.IP == "" {
			st.IP, st.Port = last.IP, last.Port // Remember it for the next run too.
		}
		st.HasScreen = m.discovered[norm].HasScreen()
		devs = append(devs, st)
		seen[norm] = true
	}
	for norm, d := range m.discovered {
		if seen[norm] {
			continue
		}
		h := m.healthCache[norm]
		mac := config.DeterministicMAC(d.UDN)
		name := d.FriendlyName
		audioMode := "auto"
		enabled := false
		if cd := cfg.DeviceByUDN(d.UDN); cd != nil {
			mac = cd.MAC
			if cd.Name != "" {
				name = cd.Name
			}
			audioMode = cd.AudioMode
			enabled = cd.Enabled
		}
		devs = append(devs, config.DeviceStatus{
			UDN:           d.UDN,
			Name:          name,
			FriendlyName:  d.FriendlyName,
			Model:         d.Model,
			IP:            d.IP,
			Port:          d.Port,
			MAC:           mac,
			Enabled:       enabled,
			Ignored:       cfg.IsIgnoredUDN(d.UDN),
			HasScreen:     d.HasScreen(),
			AudioMode:     audioMode,
			CastPortOK:    h.CastPortOK,
			EurekaHTTPOK:  h.EurekaHTTPOK,
			NestHubWedged: h.NestHubWedged,
			HealthState:   h.HealthState,
			CastState:     "IDLE",
			LastSeenUnix:  d.LastSeen.Unix(),
		})
		seen[norm] = true
	}
	m.mu.Unlock()

	advIP := cfg.BindIP
	if advIP == "" {
		advIP = config.DetectOutboundIP(cfg.LMSHost)
	}

	snap := &config.StatusSnapshot{
		UpdatedUnix:  time.Now().Unix(),
		HeartbeatSeq: m.heartbeatSeq.Add(1),
		PID:          os.Getpid(),
		Version:      config.Version,
		BindIP:       advIP,
		HTTPPort:     m.proxy.Port(),
		Devices:      devs,
	}
	if err := config.WriteStatusAtomic(m.statusPath, snap); err != nil {
		log.Printf("write status failed: %v", err)
	}
}

func (m *Manager) StopAll() {
	m.mu.Lock()
	ps := make([]*bridge.Player, 0, len(m.players))
	for _, p := range m.players {
		ps = append(ps, p)
	}
	m.players = make(map[string]*bridge.Player)
	screens := m.screens
	m.screens = make(map[string]*bridge.Screen)
	m.mu.Unlock()
	var wg sync.WaitGroup
	for _, p := range ps {
		wg.Add(1)
		go func(p *bridge.Player) {
			defer wg.Done()
			p.Stop()
		}(p)
	}
	for _, s := range screens {
		wg.Add(1)
		go func(s *bridge.Screen) {
			defer wg.Done()
			s.Close()
		}(s)
	}
	wg.Wait()
}

func main() {
	var (
		showVersion = flag.Bool("version", false, "print version and exit")
		configPath  = flag.String("config", "", "path to trmcast.json")
		statusPath  = flag.String("status", "", "path to trmcast-status.json")
		logPath     = flag.String("log", "", "path to log file")
		lmsHost     = flag.String("lms", "", "override LMS host")
		bindIP      = flag.String("bind", "", "override bind LAN IP (empty = dynamic)")
		httpPort    = flag.Int("http-port", 0, "override fixed HTTP stream port")
		parentPID   = flag.Int("parent-pid", 0, "exit immediately when parent PID dies")
		discoverSec = flag.Int("discover-only", 0, "run one-shot mDNS discovery for N seconds and write status")
		noMDNS      = flag.Bool("no-mdns", false, "disable multicast mDNS (for local tests)")
	)
	flag.Parse()

	if *showVersion {
		fmt.Printf("trmcast v%s\n", config.Version)
		return
	}

	if *logPath != "" {
		if f, err := openLogFile(*logPath, maxLogSize); err == nil {
			log.SetOutput(f)
		}
	}
	log.SetFlags(log.LstdFlags | log.Lmicroseconds)

	cfg, err := config.Load(*configPath)
	if err != nil {
		log.Fatalf("load config: %v", err)
	}
	if *lmsHost != "" {
		cfg.LMSHost = strings.TrimSpace(*lmsHost)
	}
	if *bindIP != "" {
		cfg.BindIP = strings.TrimSpace(*bindIP)
	}
	if *httpPort > 0 {
		cfg.HTTPPort = *httpPort
	}

	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()

	// Exit immediately if Lyrion (parent process) is killed with SIGKILL / TerminateProcess.
	parentwatch.Watch(ctx, *parentPID, func() {
		log.Printf("Parent process (pid=%d) exited — stopping trmcast", *parentPID)
		cancel()
	})

	proxy, err := stream.NewProxy(cfg.BindIP, cfg.HTTPPort)
	if err != nil {
		log.Fatalf("start stream proxy: %v", err)
	}
	defer proxy.Close()

	mgr := newManager(cfg, *configPath, *statusPath, proxy)

	if *discoverSec > 0 {
		sc := mdns.NewScanner(cfg.BindIP, func(d mdns.DiscoveredDevice) {
			mgr.onDiscovered(ctx, d)
		})
		sc.ScanOnce(ctx, time.Duration(*discoverSec)*time.Second)
		mgr.writeStatus()
		return
	}

	log.Printf("Starting trmcast v%s (lms=%s:%d bind=%q http_port=%d idle_tls=%ds parent_pid=%d)",
		config.Version, cfg.LMSHost, cfg.LMSSlimprotoPort, cfg.BindIP, proxy.Port(), cfg.IdleDisconnectSec, *parentPID)

	// In the background: the health probe of one dead device must not make the scanner deaf.
	scanner := mdns.NewScanner(cfg.BindIP, func(d mdns.DiscoveredDevice) {
		go mgr.onDiscovered(ctx, d)
	})
	scanner.Missing = mgr.addressMissing
	scanner.LastKnown = mgr.lastKnownHosts
	mgr.discover = scanner.Trigger

	mgr.loadLastAddresses()
	mgr.reloadIfChanged(ctx)
	mgr.writeStatus()

	if !*noMDNS {
		go scanner.Run(ctx, 30*time.Second)
		go mgr.runHealthChecks(ctx)
	}

	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			log.Printf("Stopping trmcast...")
			mgr.StopAll()
			return
		case <-ticker.C:
			mgr.reloadIfChanged(ctx)
			mgr.updateScreens(ctx)
			mgr.writeStatus()
		}
	}
}
