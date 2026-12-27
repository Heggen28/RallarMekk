package main

import (
	"slices"
	"sync"
	"testing"

	"trmcast/internal/bridge"
	"trmcast/internal/config"
	"trmcast/internal/mdns"
	"trmcast/internal/stream"
)

func TestManagerGroupsForAndScreenInUseConcurrent(t *testing.T) {
	proxy, err := stream.NewProxy("127.0.0.1", 0)
	if err != nil {
		t.Fatalf("NewProxy: %v", err)
	}
	defer proxy.Close()

	kitchenUDN := "6002cda8908531103e56e66dfade68b2"
	kitchenMAC := "cc:cc:12:cd:91:ed"
	groupUDN := "9985d4b5-b608-4a87-a8e3-980ba132d465"
	groupMAC := "cc:cc:d9:e3:3a:58"
	screenUDN := "8573dd5ffded4b0776acefb57b998e3d"
	screenMAC := "cc:cc:81:29:32:15"

	cfg := config.Default()
	cfg.Devices = []config.DeviceConfig{
		{UDN: kitchenUDN, Name: "Kjokken test", Model: "Chromecast Audio", MAC: kitchenMAC, Enabled: true},
		{UDN: groupUDN, Name: "OPPE OG NEDE", Model: "Google Cast Group", MAC: groupMAC, Enabled: true},
		{UDN: screenUDN, Name: "Kjokken Skjerm", Model: "Google Nest Hub", MAC: screenMAC, Enabled: false, Follow: kitchenMAC},
	}

	mgr := newManager(cfg, "", "", proxy)
	gp, err := bridge.NewPlayer(cfg, cfg.Devices[1], proxy)
	if err != nil {
		t.Fatalf("NewPlayer group: %v", err)
	}
	kp, err := bridge.NewPlayer(cfg, cfg.Devices[0], proxy)
	if err != nil {
		t.Fatalf("NewPlayer kitchen: %v", err)
	}

	mgr.mu.Lock()
	mgr.players[config.NormalizeUDN(groupUDN)] = gp
	mgr.players[config.NormalizeUDN(kitchenUDN)] = kp
	mgr.discovered[config.NormalizeUDN(screenUDN)] = mdns.DiscoveredDevice{
		UDN: screenUDN, FriendlyName: "Kjokken Skjerm", Model: "Google Nest Hub", IP: "127.0.0.1", Port: 8009, CastCaps: "1",
	}
	mgr.mu.Unlock()

	if got := mgr.groupsFor(kitchenMAC); len(got) != 0 {
		t.Fatalf("expected no groups before multizone, got %v", got)
	}
	if mgr.screenInUse(config.NormalizeUDN(screenUDN)) {
		t.Fatal("expected screen not in use when players are idle")
	}

	// Hammer groupsFor and screenInUse concurrently with Manager mutations under -race.
	var wg sync.WaitGroup
	for range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for range 100 {
				_ = mgr.groupsFor(kitchenMAC)
				_ = mgr.screenInUse(config.NormalizeUDN(screenUDN))
			}
		}()
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		for range 100 {
			mgr.mu.Lock()
			mgr.discovered[config.NormalizeUDN(kitchenUDN)] = mdns.DiscoveredDevice{
				UDN: kitchenUDN, FriendlyName: "Kjokken test", Model: "Chromecast Audio", IP: "127.0.0.1", Port: 8009,
			}
			mgr.mu.Unlock()
		}
	}()
	wg.Wait()

	if got := mgr.groupsFor("00:00:00:00:00:00"); !slices.Equal(got, nil) {
		t.Fatalf("unknown MAC groups = %v, want nil", got)
	}
}
