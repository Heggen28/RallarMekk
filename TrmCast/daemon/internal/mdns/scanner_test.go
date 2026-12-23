package mdns

import (
	"context"
	"encoding/binary"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
)

func encodeName(name string) []byte {
	var out []byte
	for _, p := range splitLabels(name) {
		out = append(out, byte(len(p)))
		out = append(out, p...)
	}
	return append(out, 0)
}

func splitLabels(s string) []string {
	var res []string
	cur := ""
	for i := 0; i < len(s); i++ {
		if s[i] == '.' {
			if cur != "" {
				res = append(res, cur)
				cur = ""
			}
		} else {
			cur += string(s[i])
		}
	}
	if cur != "" {
		res = append(res, cur)
	}
	return res
}

func appendRR(dst []byte, name string, rrType uint16, rdata []byte) []byte {
	dst = append(dst, encodeName(name)...)
	var meta [10]byte
	binary.BigEndian.PutUint16(meta[0:2], rrType)
	binary.BigEndian.PutUint16(meta[2:4], 1) // IN
	binary.BigEndian.PutUint32(meta[4:8], 120)
	binary.BigEndian.PutUint16(meta[8:10], uint16(len(rdata)))
	dst = append(dst, meta[:]...)
	return append(dst, rdata...)
}

func TestParseSpeakerGroupAndFuchsiaFallback(t *testing.T) {
	// 1) Speaker group advertising dynamic port 32000 with explicit A record
	var pkt []byte
	pkt = append(pkt, 0, 0, 0x84, 0, 0, 0, 0, 4, 0, 0, 0, 0) // 4 answer RRs
	inst := "Google-Cast-Group-aaaabbbb._googlecast._tcp.local"
	pkt = appendRR(pkt, "_googlecast._tcp.local", 12, encodeName(inst))

	var srv []byte
	srv = append(srv, 0, 0, 0, 0, byte(32000>>8), byte(32000&0xFF))
	srv = append(srv, encodeName("group-host.local")...)
	pkt = appendRR(pkt, inst, 33, srv)

	txtEntries := []string{"id=2f712a20-0000-0000-0000-000000000001", "fn=Stereo Pair", "md=Google Cast Group"}
	var txt []byte
	for _, e := range txtEntries {
		txt = append(txt, byte(len(e)))
		txt = append(txt, e...)
	}
	pkt = appendRR(pkt, inst, 16, txt)
	pkt = appendRR(pkt, "group-host.local", 1, []byte{10, 0, 0, 55})

	devs := ParseResponse(pkt, "10.0.0.99")
	if len(devs) != 1 {
		t.Fatalf("expected 1 device, got %d", len(devs))
	}
	if devs[0].IP != "10.0.0.55" || devs[0].Port != 32000 || devs[0].FriendlyName != "Stereo Pair" {
		t.Fatalf("unexpected group device: %+v", devs[0])
	}

	// 2) Fuchsia Nest Hub packet omitting IPv4 A record -> should fall back to UDP sourceIP
	var fpkt []byte
	fpkt = append(fpkt, 0, 0, 0x84, 0, 0, 0, 0, 3, 0, 0, 0, 0)
	finst := "Google-Nest-Hub-deadbeef._googlecast._tcp.local"
	fpkt = appendRR(fpkt, "_googlecast._tcp.local", 12, encodeName(finst))
	var fsrv []byte
	fsrv = append(fsrv, 0, 0, 0, 0, byte(8009>>8), byte(8009&0xFF))
	fsrv = append(fsrv, encodeName("fuchsia-1234.local")...)
	fpkt = appendRR(fpkt, finst, 33, fsrv)
	var ftxt []byte
	for _, e := range []string{"id=deadbeef1234", "fn=Room Display", "md=Google Nest Hub"} {
		ftxt = append(ftxt, byte(len(e)))
		ftxt = append(ftxt, e...)
	}
	fpkt = appendRR(fpkt, finst, 16, ftxt)

	fdevs := ParseResponse(fpkt, "10.0.0.77")
	if len(fdevs) != 1 || fdevs[0].IP != "10.0.0.77" || fdevs[0].Port != 8009 {
		t.Fatalf("fuchsia fallback failed: %+v", fdevs)
	}
}

func TestDiagnoseCastFailureDetectsWedgedNestHubWithoutTouching8009(t *testing.T) {
	// Mock :8008 /setup/eureka_info returning HTTP 200 with uptime
	eurekaSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/setup/eureka_info" {
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"cast_build_revision":"3.80.563670","uptime":2500000.5}`))
			return
		}
		http.NotFound(w, r)
	}))
	defer eurekaSrv.Close()
	eurekaPort := eurekaSrv.Listener.Addr().(*net.TCPAddr).Port

	res := DiagnoseCastFailure(context.Background(), "127.0.0.1", eurekaPort)
	if !res.NestHubWedged || res.HealthState != "port_wedged" || res.CastPortOK || !res.EurekaHTTPOK || res.EurekaUptime < 2500000 {
		t.Fatalf("expected port_wedged with uptime, got %+v", res)
	}

	alive, ok, uptime := ProbeEureka(context.Background(), "127.0.0.1", eurekaPort)
	if !alive || !ok || uptime < 2500000 {
		t.Fatalf("expected alive eureka_info, got alive=%v ok=%v uptime=%v", alive, ok, uptime)
	}
}
