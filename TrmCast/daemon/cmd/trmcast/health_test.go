package main

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"trmcast/internal/config"
	"trmcast/internal/mdns"
	"trmcast/internal/stream"
)

func TestIdleHealthChecksNeverTouchPort8009(t *testing.T) {
	// Mock Cast port 8009 listener that counts any TCP connection attempt.
	castLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen cast: %v", err)
	}
	defer castLn.Close()
	castPort := castLn.Addr().(*net.TCPAddr).Port

	var castConns atomic.Int32
	go func() {
		for {
			c, err := castLn.Accept()
			if err != nil {
				return
			}
			castConns.Add(1)
			_ = c.Close()
		}
	}()

	var eurekaHits atomic.Int32
	eurekaSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		eurekaHits.Add(1)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"uptime": 4200}`))
	}))
	defer eurekaSrv.Close()
	eurekaPort := eurekaSrv.Listener.Addr().(*net.TCPAddr).Port

	proxy, err := stream.NewProxy("127.0.0.1", 0)
	if err != nil {
		t.Fatalf("proxy: %v", err)
	}
	defer proxy.Close()

	cfg := config.Default()
	cfg.Devices = []config.DeviceConfig{
		{UDN: "enabled-dev", Name: "Enabled", MAC: "cc:cc:00:00:00:01", Enabled: true},
		{UDN: "disabled-dev", Name: "Disabled", MAC: "cc:cc:00:00:00:02", Enabled: false},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	mgr := newManager(cfg, "", "", proxy)
	defer mgr.StopAll()

	// Discover both enabled and disabled devices.
	mgr.onDiscovered(ctx, mdns.DiscoveredDevice{
		UDN: "enabled-dev", FriendlyName: "Enabled", IP: "127.0.0.1", Port: castPort,
	})
	mgr.onDiscovered(ctx, mdns.DiscoveredDevice{
		UDN: "disabled-dev", FriendlyName: "Disabled", IP: "127.0.0.1", Port: castPort,
	})

	// Run multiple health check cycles (fresh and stale mDNS).
	mgr.checkHealthWithEurekaPort(ctx, eurekaPort)

	mgr.mu.Lock()
	dEn := mgr.discovered["enableddev"]
	dEn.LastSeen = time.Now().Add(-45 * time.Second)
	mgr.discovered["enableddev"] = dEn
	dDis := mgr.discovered["disableddev"]
	dDis.LastSeen = time.Now().Add(-45 * time.Second)
	mgr.discovered["disableddev"] = dDis
	mgr.mu.Unlock()

	mgr.checkHealthWithEurekaPort(ctx, eurekaPort)

	if got := castConns.Load(); got != 0 {
		t.Fatalf("expected 0 idle TCP connections to Cast port 8009, got %d", got)
	}
	if got := eurekaHits.Load(); got == 0 {
		t.Fatalf("expected enabled stale device to verify liveness via HTTP 8008")
	}

	// Expire disabled device past offlineAfter -> must transition to offline without touching 8008 or 8009.
	hitsBefore := eurekaHits.Load()
	mgr.mu.Lock()
	dDis = mgr.discovered["disableddev"]
	dDis.LastSeen = time.Now().Add(-(offlineAfter + 5*time.Second))
	mgr.discovered["disableddev"] = dDis
	dEn = mgr.discovered["enableddev"]
	dEn.LastSeen = time.Now()
	mgr.discovered["enableddev"] = dEn
	mgr.mu.Unlock()

	mgr.checkHealthWithEurekaPort(ctx, eurekaPort)

	if got := castConns.Load(); got != 0 {
		t.Fatalf("expected 0 Cast 8009 connections after offline transition, got %d", got)
	}
	if got := eurekaHits.Load(); got != hitsBefore {
		t.Fatalf("expected disabled device not to hit HTTP 8008 (before=%d after=%d)", hitsBefore, got)
	}
	mgr.mu.Lock()
	disState := mgr.healthCache["disableddev"].HealthState
	enState := mgr.healthCache["enableddev"].HealthState
	mgr.mu.Unlock()
	if disState != "offline" {
		t.Fatalf("expected disabled device offline, got %q", disState)
	}
	if enState != "ready" {
		t.Fatalf("expected enabled device ready, got %q", enState)
	}
}

func TestPortWedgedPreservedUntilRebootOnEureka(t *testing.T) {
	var uptime atomic.Int64
	uptime.Store(5000)

	eurekaSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = fmt.Fprintf(w, `{"uptime": %d}`, uptime.Load())
	}))
	defer eurekaSrv.Close()
	eurekaPort := eurekaSrv.Listener.Addr().(*net.TCPAddr).Port

	proxy, err := stream.NewProxy("127.0.0.1", 0)
	if err != nil {
		t.Fatalf("proxy: %v", err)
	}
	defer proxy.Close()

	cfg := config.Default()
	cfg.Devices = []config.DeviceConfig{
		{UDN: "hub-1", Name: "Hub", MAC: "cc:cc:00:00:00:09", Enabled: true},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	mgr := newManager(cfg, "", "", proxy)
	defer mgr.StopAll()

	mgr.onDiscovered(ctx, mdns.DiscoveredDevice{
		UDN: "hub-1", FriendlyName: "Hub", IP: "127.0.0.1", Port: 8009,
	})

	// Simulate real Cast 8009 connect failure -> DiagnoseCastFailure sets port_wedged.
	wedged := mdns.DiagnoseCastFailure(ctx, "127.0.0.1", eurekaPort)
	if wedged.HealthState != "port_wedged" {
		t.Fatalf("expected port_wedged, got %+v", wedged)
	}
	mgr.setDeviceHealth("hub1", wedged)

	// Subsequent mDNS packet and checkHealth must preserve port_wedged while uptime keeps increasing.
	uptime.Store(5030)
	mgr.onDiscovered(ctx, mdns.DiscoveredDevice{
		UDN: "hub-1", FriendlyName: "Hub", IP: "127.0.0.1", Port: 8009,
	})
	mgr.checkHealthWithEurekaPort(ctx, eurekaPort)

	mgr.mu.Lock()
	st := mgr.healthCache["hub1"].HealthState
	mgr.mu.Unlock()
	if st != "port_wedged" {
		t.Fatalf("expected port_wedged to remain sticky before reboot, got %q", st)
	}

	// Simulate Nest Hub reboot (uptime drops to 12s) -> checkHealth clears port_wedged to ready.
	uptime.Store(12)
	mgr.checkHealthWithEurekaPort(ctx, eurekaPort)

	mgr.mu.Lock()
	st = mgr.healthCache["hub1"].HealthState
	mgr.mu.Unlock()
	if st != "ready" {
		t.Fatalf("expected port_wedged to clear after reboot, got %q", st)
	}
}
