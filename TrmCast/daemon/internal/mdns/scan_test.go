package mdns

import (
	"context"
	"net"
	"testing"
	"time"
)

// The old address of a device is asked directly, and the ID in the answer decides who it is.
func TestLastKnownAddressIsAskedDirectly(t *testing.T) {
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 77), Port: 5353})
	if err != nil {
		t.Skip("cannot use port 5353 here: ", err)
	}
	defer conn.Close()
	go func() {
		buf := make([]byte, 1500)
		_, from, err := conn.ReadFromUDP(buf)
		if err != nil {
			return
		}
		inst := "x._googlecast._tcp.local"
		pkt := []byte{0, 0, 0x84, 0, 0, 0, 0, 1, 0, 0, 0, 0}
		pkt = appendRR(pkt, inst, 16, append([]byte{11}, "id=somebody"...))
		_, _ = conn.WriteToUDP(pkt, from)
	}()

	found := make(chan DiscoveredDevice, 1)
	s := NewScanner("", func(d DiscoveredDevice) { found <- d })
	s.LastKnown = func() []string { return []string{"127.0.0.77"} }
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go s.ScanOnce(ctx, 3*time.Second)
	for {
		select {
		case d := <-found:
			if d.UDN == "somebody" && d.IP == "127.0.0.77" {
				return
			}
		case <-time.After(3 * time.Second):
			t.Fatal("no answer from the old address")
		}
	}
}
