package mdns

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	mdnsAddr        = "224.0.0.251:5353"
	googleCastQuery = "_googlecast._tcp.local"
)

type DiscoveredDevice struct {
	UDN          string
	FriendlyName string
	Model        string
	IP           string
	Port         int
	CastCaps     string
	LastSeen     time.Time
}

// HasScreen reports whether the device can show pictures (bit 0 of its capabilities).
func (d DiscoveredDevice) HasScreen() bool {
	caps, err := strconv.Atoi(d.CastCaps)
	return err == nil && caps&1 != 0
}

type HealthResult struct {
	CastPortOK    bool
	EurekaHTTPOK  bool
	EurekaUptime  float64
	NestHubWedged bool
	HealthState   string // "ready", "port_wedged", "offline"
}

// BuildPTRQuery constructs an RFC 6762 mDNS PTR query for _googlecast._tcp.local.
func BuildPTRQuery(service string) []byte {
	out := make([]byte, 0, 64)
	// Header: ID=0, Flags=0, QDCOUNT=1, ANCOUNT=0, NSCOUNT=0, ARCOUNT=0
	out = append(out, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0)
	for _, label := range strings.Split(strings.TrimSuffix(service, "."), ".") {
		if label == "" || len(label) > 63 {
			continue
		}
		out = append(out, byte(len(label)))
		out = append(out, label...)
	}
	out = append(out, 0)
	// QTYPE=PTR (12), QCLASS=IN (1)
	out = append(out, 0, 12, 0, 1)
	return out
}

func readDNSName(pkt []byte, offset int) (string, int, error) {
	if offset < 0 || offset >= len(pkt) {
		return "", offset, fmt.Errorf("mdns: offset out of range")
	}
	var labels []string
	cur := offset
	endPos := -1
	jumped := 0
	for {
		if cur >= len(pkt) {
			return "", offset, fmt.Errorf("mdns: truncated name")
		}
		l := int(pkt[cur])
		if l == 0 {
			if endPos < 0 {
				endPos = cur + 1
			}
			break
		}
		if l&0xC0 == 0xC0 {
			if cur+1 >= len(pkt) {
				return "", offset, fmt.Errorf("mdns: truncated pointer")
			}
			ptr := int(binary.BigEndian.Uint16(pkt[cur:cur+2]) & 0x3FFF)
			if endPos < 0 {
				endPos = cur + 2
			}
			cur = ptr
			jumped++
			if jumped > 16 {
				return "", offset, fmt.Errorf("mdns: pointer loop")
			}
			continue
		}
		cur++
		if cur+l > len(pkt) {
			return "", offset, fmt.Errorf("mdns: truncated label")
		}
		labels = append(labels, string(pkt[cur:cur+l]))
		cur += l
	}
	return strings.Join(labels, "."), endPos, nil
}

// ParseResponse extracts DiscoveredDevice entries from a raw mDNS UDP packet.
// sourceIP is used as fallback when Fuchsia Nest Hubs omit an IPv4 A record.
func ParseResponse(pkt []byte, sourceIP string) []DiscoveredDevice {
	if len(pkt) < 12 {
		return nil
	}
	qdCount := int(binary.BigEndian.Uint16(pkt[4:6]))
	anCount := int(binary.BigEndian.Uint16(pkt[6:8]))
	nsCount := int(binary.BigEndian.Uint16(pkt[8:10]))
	arCount := int(binary.BigEndian.Uint16(pkt[10:12]))

	pos := 12
	for i := 0; i < qdCount; i++ {
		_, next, err := readDNSName(pkt, pos)
		if err != nil || next+4 > len(pkt) {
			return nil
		}
		pos = next + 4
	}

	type srvInfo struct {
		port   int
		target string
	}
	srvs := make(map[string]srvInfo)
	txts := make(map[string]map[string]string)
	ips := make(map[string]string)
	instances := make(map[string]struct{})

	totalRR := anCount + nsCount + arCount
	for i := 0; i < totalRR; i++ {
		name, next, err := readDNSName(pkt, pos)
		if err != nil || next+10 > len(pkt) {
			break
		}
		rrType := binary.BigEndian.Uint16(pkt[next : next+2])
		rdLen := int(binary.BigEndian.Uint16(pkt[next+8 : next+10]))
		rdataStart := next + 10
		rdataEnd := rdataStart + rdLen
		if rdataEnd > len(pkt) {
			break
		}
		pos = rdataEnd

		lname := strings.ToLower(name)
		switch rrType {
		case 12: // PTR
			if strings.HasSuffix(lname, googleCastQuery) {
				target, _, err := readDNSName(pkt, rdataStart)
				if err == nil && target != "" {
					instances[strings.ToLower(target)] = struct{}{}
				}
			}
		case 33: // SRV
			if rdLen >= 6 {
				port := int(binary.BigEndian.Uint16(pkt[rdataStart+4 : rdataStart+6]))
				target, _, err := readDNSName(pkt, rdataStart+6)
				if err == nil {
					srvs[lname] = srvInfo{port: port, target: strings.ToLower(target)}
					if strings.HasSuffix(lname, googleCastQuery) {
						instances[lname] = struct{}{}
					}
				}
			}
		case 16: // TXT
			kv := make(map[string]string)
			p := rdataStart
			for p < rdataEnd {
				tl := int(pkt[p])
				p++
				if p+tl > rdataEnd {
					break
				}
				entry := string(pkt[p : p+tl])
				p += tl
				if eq := strings.IndexByte(entry, '='); eq > 0 {
					kv[entry[:eq]] = entry[eq+1:]
				}
			}
			txts[lname] = kv
			if strings.HasSuffix(lname, googleCastQuery) {
				instances[lname] = struct{}{}
			}
		case 1: // A
			if rdLen == 4 {
				ip := net.IPv4(pkt[rdataStart], pkt[rdataStart+1], pkt[rdataStart+2], pkt[rdataStart+3]).String()
				ips[lname] = ip
			}
		}
	}

	now := time.Now()
	var out []DiscoveredDevice
	for inst := range instances {
		txt := txts[inst]
		srv, hasSRV := srvs[inst]
		if len(txt) == 0 && !hasSRV {
			continue
		}
		udn := strings.TrimSpace(txt["id"])
		if udn == "" {
			continue
		}
		ip := ""
		port := 8009
		if hasSRV {
			if srv.port > 0 {
				port = srv.port
			}
			if aip, ok := ips[srv.target]; ok {
				ip = aip
			}
		}
		if ip == "" {
			ip = sourceIP
		}
		if ip == "" {
			continue
		}
		fn := strings.TrimSpace(txt["fn"])
		if fn == "" {
			fn = udn
		}
		out = append(out, DiscoveredDevice{
			UDN:          udn,
			FriendlyName: fn,
			Model:        strings.TrimSpace(txt["md"]),
			IP:           ip,
			Port:         port,
			CastCaps:     strings.TrimSpace(txt["ca"]),
			LastSeen:     now,
		})
	}
	return out
}

// HTTPTransport is what ProbeEureka uses, nil for the usual one. Tests with an artificial clock replace it.
var HTTPTransport http.RoundTripper

// ProbeEureka checks HTTP :8008/setup/eureka_info (never touches Cast port 8009).
// httpAlive is true on any HTTP response from the port; eurekaOK is true on HTTP 200 OK.
func ProbeEureka(ctx context.Context, ip string, eurekaPort int) (httpAlive bool, eurekaOK bool, uptime float64) {
	if ip == "" {
		return false, false, 0
	}
	if eurekaPort <= 0 {
		eurekaPort = 8008
	}

	httpClient := &http.Client{Timeout: 1500 * time.Millisecond, Transport: HTTPTransport}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, fmt.Sprintf("http://%s:%d/setup/eureka_info", ip, eurekaPort), nil)
	if err != nil {
		return false, false, 0
	}
	resp, err := httpClient.Do(req)
	if err != nil {
		return false, false, 0
	}
	defer resp.Body.Close()

	httpAlive = true
	if resp.StatusCode == http.StatusOK {
		eurekaOK = true
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 16*1024))
		var info struct {
			Uptime float64 `json:"uptime"`
		}
		if json.Unmarshal(body, &info) == nil && info.Uptime > 0 {
			uptime = info.Uptime
		}
	}
	return httpAlive, eurekaOK, uptime
}

// DiagnoseCastFailure is called only after an actual CastV2 TLS connection attempt to port 8009
// failed. It checks HTTP :8008/setup/eureka_info to distinguish a wedged Nest Hub from an offline
// device without touching port 8009 again.
func DiagnoseCastFailure(ctx context.Context, ip string, eurekaPort int) HealthResult {
	if ip == "" {
		return HealthResult{HealthState: "offline"}
	}
	_, eurekaOK, uptime := ProbeEureka(ctx, ip, eurekaPort)
	if eurekaOK {
		return HealthResult{
			CastPortOK:    false,
			EurekaHTTPOK:  true,
			EurekaUptime:  uptime,
			NestHubWedged: true,
			HealthState:   "port_wedged",
		}
	}
	return HealthResult{
		CastPortOK:  false,
		HealthState: "offline",
	}
}

const (
	listenWindow = 3 * time.Second
	// How long to search without a break after start and after Trigger, as long as a device that
	// should be in use has no address. Multicast is easily lost on Wi-Fi.
	eagerAfterStart   = time.Minute
	eagerAfterTrigger = 15 * time.Second
)

// Scanner periodically queries _googlecast._tcp.local over UDP multicast.
type Scanner struct {
	bindIP   string
	onUpdate func(DiscoveredDevice)
	mu       sync.Mutex
	seen     map[string]DiscoveredDevice

	// Missing reports whether a device in use still has no confirmed address. Set before Run.
	Missing func() bool
	// LastKnown returns where the missing devices were in the last run. They are asked directly as
	// well, because unicast is far more reliable on Wi-Fi. The answer tells who really lives there
	// now, so an old address is never trusted by itself. Set before Run.
	LastKnown func() []string
	trigger   chan struct{}
}

func NewScanner(bindIP string, onUpdate func(DiscoveredDevice)) *Scanner {
	return &Scanner{
		bindIP:   bindIP,
		onUpdate: onUpdate,
		seen:     make(map[string]DiscoveredDevice),
		trigger:  make(chan struct{}, 1),
	}
}

// Trigger starts a search now, for a device that is needed but has no address.
func (s *Scanner) Trigger() {
	select {
	case s.trigger <- struct{}{}:
	default:
	}
}

func (s *Scanner) Run(ctx context.Context, interval time.Duration) {
	if interval <= 0 {
		interval = 30 * time.Second
	}
	eagerUntil := time.Now().Add(eagerAfterStart)
	for {
		s.ScanOnce(ctx, listenWindow)
		pause := interval
		if s.Missing != nil && s.Missing() && time.Now().Before(eagerUntil) {
			pause = 0
		}
		select {
		case <-ctx.Done():
			return
		case <-s.trigger:
			if until := time.Now().Add(eagerAfterTrigger); until.After(eagerUntil) {
				eagerUntil = until
			}
		case <-time.After(pause):
		}
	}
}

// ScanOnce asks for Cast devices and listens for answers. The question is repeated every second,
// because a single multicast packet may get lost.
func (s *Scanner) ScanOnce(ctx context.Context, listenWindow time.Duration) {
	laddr := &net.UDPAddr{IP: net.IPv4zero, Port: 0}
	if s.bindIP != "" {
		if ip := net.ParseIP(s.bindIP); ip != nil {
			laddr.IP = ip
		}
	}
	conn, err := net.ListenUDP("udp4", laddr)
	if err != nil {
		return
	}
	defer conn.Close()

	dst, err := net.ResolveUDPAddr("udp4", mdnsAddr)
	if err != nil {
		return
	}
	q := BuildPTRQuery(googleCastQuery)
	var nextQuery time.Time

	deadline := time.Now().Add(listenWindow)
	buf := make([]byte, 8192)
	for {
		select {
		case <-ctx.Done():
			return
		default:
		}
		now := time.Now()
		if now.After(deadline) {
			return
		}
		if now.After(nextQuery) {
			_, _ = conn.WriteToUDP(q, dst)
			if s.LastKnown != nil {
				for _, host := range s.LastKnown() {
					if ip := net.ParseIP(host); ip != nil {
						_, _ = conn.WriteToUDP(q, &net.UDPAddr{IP: ip, Port: dst.Port})
					}
				}
			}
			nextQuery = now.Add(time.Second)
		}
		_ = conn.SetReadDeadline(time.Now().Add(400 * time.Millisecond))
		n, addr, err := conn.ReadFromUDP(buf)
		if err != nil {
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				continue
			}
			return
		}
		srcIP := ""
		if addr != nil && addr.IP != nil {
			srcIP = addr.IP.String()
		}
		devs := ParseResponse(buf[:n], srcIP)
		for _, d := range devs {
			s.mu.Lock()
			s.seen[strings.ToLower(strings.ReplaceAll(d.UDN, "-", ""))] = d
			s.mu.Unlock()
			if s.onUpdate != nil {
				s.onUpdate(d)
			}
		}
	}
}
