package config

import (
	"crypto/sha1"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

const Version = "0.2.2.c12"

// Config is owned by Lyrion / administrator and read (never overwritten) by trmcast.
type Config struct {
	LMSHost            string         `json:"lms_host"`
	LMSSlimprotoPort   int            `json:"lms_slimproto_port"`
	LMSHTTPPort        int            `json:"lms_http_port"`
	BindIP             string         `json:"bind_ip"` // empty = dynamic per-peer outbound IP detection
	HTTPPort           int            `json:"http_port"`
	IdleDisconnectSec  int            `json:"idle_disconnect_sec"`
	VolumeMode         string         `json:"volume_mode"` // "bidirectional" or "lms_only"
	StopReceiverOnStop bool           `json:"stop_receiver_on_stop"`
	AutoEnableNew      bool           `json:"auto_enable_new"`
	StartDebounceMs    int            `json:"start_debounce_ms"`
	IgnoredUDNs        []string       `json:"ignored_udns,omitempty"`
	Devices            []DeviceConfig `json:"devices"`
}

type DeviceConfig struct {
	UDN           string `json:"udn"`
	Name          string `json:"name"`
	FriendlyName  string `json:"friendly_name"`
	Model         string `json:"model,omitempty"`
	MAC           string `json:"mac"`
	Enabled       bool   `json:"enabled"`
	AudioMode     string `json:"audio_mode,omitempty"` // "auto", "flac48", "mp3"
	MaxSampleRate int    `json:"max_sample_rate,omitempty"`
	StaticIP      string `json:"static_ip,omitempty"`
	StaticPort    int    `json:"static_port,omitempty"`
	LastIP        string `json:"last_ip,omitempty"`
	LastPort      int    `json:"last_port,omitempty"`
	Follow        string `json:"follow,omitempty"` // MAC of the player whose tracks this screen shows when it is free
}

// StatusSnapshot is written atomically by trmcast for Lyrion WebUI & NTP-safe watchdog checks.
type StatusSnapshot struct {
	UpdatedUnix  int64          `json:"updated_unix"`
	HeartbeatSeq uint64         `json:"heartbeat_seq"`
	PID          int            `json:"pid"`
	Version      string         `json:"version"`
	BindIP       string         `json:"bind_ip"`
	HTTPPort     int            `json:"http_port"`
	Devices      []DeviceStatus `json:"devices"`
}

type DeviceStatus struct {
	UDN                string  `json:"udn"`
	Name               string  `json:"name"`
	FriendlyName       string  `json:"friendly_name"`
	Model              string  `json:"model"`
	IP                 string  `json:"ip"`
	Port               int     `json:"port"`
	MAC                string  `json:"mac"`
	Enabled            bool    `json:"enabled"`
	Ignored            bool    `json:"ignored,omitempty"`
	HasScreen          bool    `json:"has_screen,omitempty"`
	AudioMode          string  `json:"audio_mode,omitempty"`
	SlimprotoConnected bool    `json:"slimproto_connected"`
	CastPortOK         bool    `json:"cast_port_ok"`
	EurekaHTTPOK       bool    `json:"eureka_http_ok"`
	NestHubWedged      bool    `json:"nest_hub_wedged"`
	HealthState        string  `json:"health_state"` // "ready", "port_wedged", "offline"
	CastState          string  `json:"cast_state"`   // "IDLE", "PLAYING", "PAUSED", "BUFFERING"
	TLSActive          bool    `json:"tls_active"`
	Volume             float64 `json:"volume"`
	LastError          string  `json:"last_error,omitempty"`
	LastSeenUnix       int64   `json:"last_seen_unix"`
}

func Default() *Config {
	return &Config{
		LMSHost:            "127.0.0.1",
		LMSSlimprotoPort:   3483,
		LMSHTTPPort:        9000,
		BindIP:             "",
		HTTPPort:           49200,
		IdleDisconnectSec:  45,
		VolumeMode:         "bidirectional",
		StopReceiverOnStop: false,
		AutoEnableNew:      false,
		StartDebounceMs:    250,
		Devices:            []DeviceConfig{},
	}
}

func NormalizeUDN(udn string) string {
	s := strings.ToLower(strings.TrimSpace(udn))
	s = strings.ReplaceAll(s, "-", "")
	return s
}

func NormalizeAudioMode(m string) string {
	switch strings.ToLower(strings.TrimSpace(m)) {
	case "mp3":
		return "mp3"
	case "flac48":
		return "flac48"
	default:
		return "auto"
	}
}

// DeterministicMAC builds a stable cc:cc:xx:xx:xx:xx MAC from a device UDN.
func DeterministicMAC(udn string) string {
	norm := NormalizeUDN(udn)
	sum := sha1.Sum([]byte("trmcast:" + norm))
	return fmt.Sprintf("cc:cc:%02x:%02x:%02x:%02x", sum[0], sum[1], sum[2], sum[3])
}

func ParseMAC(mac string) ([6]byte, error) {
	var out [6]byte
	hw, err := net.ParseMAC(strings.TrimSpace(mac))
	if err != nil || len(hw) != 6 {
		return out, fmt.Errorf("invalid MAC %q", mac)
	}
	copy(out[:], hw[:6])
	return out, nil
}

func Load(path string) (*Config, error) {
	cfg := Default()
	if path == "" {
		return cfg, nil
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return cfg, nil
		}
		return nil, err
	}
	if err := json.Unmarshal(raw, cfg); err != nil {
		return nil, fmt.Errorf("parse config %s: %w", path, err)
	}
	cfg.ApplyDefaults()
	return cfg, nil
}

func (c *Config) ApplyDefaults() {
	if c.LMSHost == "" {
		c.LMSHost = "127.0.0.1"
	}
	if c.LMSSlimprotoPort <= 0 {
		c.LMSSlimprotoPort = 3483
	}
	if c.LMSHTTPPort <= 0 {
		c.LMSHTTPPort = 9000
	}
	if c.HTTPPort <= 0 {
		c.HTTPPort = 49200
	}
	if c.IdleDisconnectSec <= 0 {
		c.IdleDisconnectSec = 45
	}
	if c.VolumeMode != "lms_only" {
		c.VolumeMode = "bidirectional"
	}
	if c.StartDebounceMs <= 0 {
		c.StartDebounceMs = 250
	}
	for i := range c.Devices {
		d := &c.Devices[i]
		if d.MAC == "" {
			d.MAC = DeterministicMAC(d.UDN)
		} else {
			d.MAC = strings.ToLower(strings.TrimSpace(d.MAC))
		}
		if d.Name == "" {
			d.Name = d.FriendlyName
		}
		d.AudioMode = NormalizeAudioMode(d.AudioMode)
		if d.MaxSampleRate <= 0 {
			d.MaxSampleRate = 96000
		}
	}
}

func (c *Config) DeviceByUDN(udn string) *DeviceConfig {
	want := NormalizeUDN(udn)
	for i := range c.Devices {
		if NormalizeUDN(c.Devices[i].UDN) == want {
			return &c.Devices[i]
		}
	}
	return nil
}

func (c *Config) IsIgnoredUDN(udn string) bool {
	want := NormalizeUDN(udn)
	if want == "" {
		return false
	}
	for _, u := range c.IgnoredUDNs {
		if NormalizeUDN(u) == want {
			return true
		}
	}
	return false
}

// WriteStatusAtomic writes trmcast-status.json atomically via temp file + rename.
func WriteStatusAtomic(path string, snap *StatusSnapshot) error {
	if path == "" {
		return nil
	}
	sort.Slice(snap.Devices, func(i, j int) bool {
		if snap.Devices[i].Enabled != snap.Devices[j].Enabled {
			return snap.Devices[i].Enabled
		}
		return strings.ToLower(snap.Devices[i].FriendlyName) < strings.ToLower(snap.Devices[j].FriendlyName)
	})
	raw, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// ReadStatus reads a status file written by WriteStatusAtomic. It is empty if there is none.
func ReadStatus(path string) *StatusSnapshot {
	snap := &StatusSnapshot{}
	if raw, err := os.ReadFile(path); err == nil && json.Unmarshal(raw, snap) != nil {
		return &StatusSnapshot{}
	}
	return snap
}

// DetectOutboundIP finds the preferred local IPv4 address for reaching targetHost.
func DetectOutboundIP(targetHost string) string {
	return DetectOutboundIPForPeer(targetHost, "")
}

// DetectOutboundIPForPeer selects the current local IPv4 route toward peerIP (e.g. a Cast device).
// Keeps dynamic network changes working without hardcoding bind_ip in trmcast.json.
func DetectOutboundIPForPeer(peerIP, fallbackHost string) string {
	peer := strings.TrimSpace(peerIP)
	if peer == "127.0.0.1" || strings.EqualFold(peer, "localhost") {
		return "127.0.0.1"
	}
	for _, target := range []string{peer, strings.TrimSpace(fallbackHost)} {
		if target == "" || target == "127.0.0.1" || strings.EqualFold(target, "localhost") {
			continue
		}
		conn, err := net.Dial("udp4", net.JoinHostPort(target, "8009"))
		if err == nil {
			addr, ok := conn.LocalAddr().(*net.UDPAddr)
			_ = conn.Close()
			if ok && addr.IP != nil && addr.IP.To4() != nil && !addr.IP.IsLoopback() {
				return addr.IP.String()
			}
		}
	}
	if ip := firstNonLoopbackIPv4(); ip != "" {
		return ip
	}
	return "127.0.0.1"
}

func firstNonLoopbackIPv4() string {
	ifaces, err := net.Interfaces()
	if err != nil {
		return ""
	}
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			if ipnet, ok := a.(*net.IPNet); ok {
				if v4 := ipnet.IP.To4(); v4 != nil && !v4.IsLoopback() && !v4.IsLinkLocalUnicast() {
					return v4.String()
				}
			}
		}
	}
	return ""
}
