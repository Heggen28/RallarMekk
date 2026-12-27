package castv2

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"net"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type multizoneEvent struct {
	full    bool
	members []string
	added   string
	removed string
}

// TestMultizoneStatusAddUpdateRemove verifies that GET_STATUS on NamespaceMultizone is sent
// after CONNECT and that MULTIZONE_STATUS, DEVICE_ADDED, DEVICE_UPDATED and DEVICE_REMOVED
// (both top-level deviceId and nested device.deviceId) are parsed without error.
func TestMultizoneStatusAddUpdateRemove(t *testing.T) {
	ln, err := tls.Listen("tcp", "127.0.0.1:0", makeSelfSignedTLSConfig(t))
	if err != nil {
		t.Fatalf("tls listen: %v", err)
	}
	defer ln.Close()

	var (
		orderMu sync.Mutex
		order   []string
	)
	gotStatus := make(chan struct{}, 1)

	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		for {
			msg, err := ReadFrame(conn)
			if err != nil {
				return
			}
			var payload map[string]any
			_ = json.Unmarshal([]byte(msg.PayloadUTF8), &payload)
			typ, _ := payload["type"].(string)

			switch msg.Namespace {
			case NamespaceConnection:
				if typ == "CONNECT" {
					orderMu.Lock()
					order = append(order, "CONNECT")
					orderMu.Unlock()
				}
			case NamespaceHeartbeat:
				if typ == "PING" {
					_ = WriteFrame(conn, &CastMessage{
						ProtocolVersion: ProtocolVersionCastV2_1_0,
						SourceID:        DefaultReceiverID,
						DestinationID:   DefaultSenderID,
						Namespace:       NamespaceHeartbeat,
						PayloadType:     PayloadTypeString,
						PayloadUTF8:     `{"type":"PONG"}`,
					})
				}
			case NamespaceMultizone:
				if typ == "GET_STATUS" {
					orderMu.Lock()
					order = append(order, "MULTIZONE_GET_STATUS")
					orderMu.Unlock()
					reqID, _ := payload["requestId"].(float64)
					send := func(body map[string]any) {
						raw, _ := json.Marshal(body)
						_ = WriteFrame(conn, &CastMessage{
							ProtocolVersion: ProtocolVersionCastV2_1_0,
							SourceID:        DefaultReceiverID,
							DestinationID:   DefaultSenderID,
							Namespace:       NamespaceMultizone,
							PayloadType:     PayloadTypeString,
							PayloadUTF8:     string(raw),
						})
					}
					send(map[string]any{
						"type":      "MULTIZONE_STATUS",
						"requestId": int64(reqID),
						"status": map[string]any{
							"devices": []map[string]any{
								{"deviceId": "6002cda8-9085-3110-3e56-e66dfade68b2", "name": "Kitchen"},
								{"deviceId": "cd65c7d58e870552adb79d261583ff77", "name": "Basement"},
							},
						},
					})
					send(map[string]any{
						"type": "DEVICE_ADDED",
						"device": map[string]any{
							"deviceId": "e6c214a1-c226-eef7-6a79-f0cf0e50b2ec",
							"name":     "Porch",
						},
					})
					send(map[string]any{
						"type": "DEVICE_UPDATED",
						"device": map[string]any{
							"deviceId": "a28e6e84-63b2-9915-a762-2bb497ac2195",
							"name":     "Bath",
						},
					})
					send(map[string]any{
						"type":     "DEVICE_REMOVED",
						"deviceId": "cd65c7d5-8e87-0552-adb7-9d261583ff77",
					})
					send(map[string]any{
						"type": "DEVICE_REMOVED",
						"device": map[string]any{
							"deviceId": "e6c214a1-c226-eef7-6a79-f0cf0e50b2ec",
						},
					})
					select {
					case gotStatus <- struct{}{}:
					default:
					}
				}
			}
		}
	}()

	host, portStr, _ := net.SplitHostPort(ln.Addr().String())
	var port int
	_ = json.Unmarshal([]byte(portStr), &port)

	var (
		evMu   sync.Mutex
		events []multizoneEvent
	)
	allDone := make(chan struct{}, 1)
	cli := NewClient(host, port, 5*time.Second, Callbacks{
		OnMultizone: func(full bool, members []string, added, removed string) {
			evMu.Lock()
			events = append(events, multizoneEvent{full: full, members: slices.Clone(members), added: added, removed: removed})
			n := len(events)
			evMu.Unlock()
			if n == 5 {
				select {
				case allDone <- struct{}{}:
				default:
				}
			}
		},
	})
	defer cli.Disconnect()

	if err := cli.EnsureConnected(context.Background()); err != nil {
		t.Fatalf("EnsureConnected: %v", err)
	}

	select {
	case <-allDone:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for multizone events")
	}

	orderMu.Lock()
	gotOrder := slices.Clone(order)
	orderMu.Unlock()
	if !slices.Equal(gotOrder, []string{"CONNECT", "MULTIZONE_GET_STATUS"}) {
		t.Fatalf("message order = %v, want [CONNECT MULTIZONE_GET_STATUS]", gotOrder)
	}

	evMu.Lock()
	defer evMu.Unlock()
	if !events[0].full || len(events[0].members) != 2 {
		t.Fatalf("event 0 = %+v, want full status with 2 members", events[0])
	}
	if events[1].added != "e6c214a1-c226-eef7-6a79-f0cf0e50b2ec" {
		t.Fatalf("event 1 added = %q", events[1].added)
	}
	if events[2].added != "a28e6e84-63b2-9915-a762-2bb497ac2195" {
		t.Fatalf("event 2 added = %q", events[2].added)
	}
	if events[3].removed != "cd65c7d5-8e87-0552-adb7-9d261583ff77" {
		t.Fatalf("event 3 removed (top-level) = %q", events[3].removed)
	}
	if events[4].removed != "e6c214a1-c226-eef7-6a79-f0cf0e50b2ec" {
		t.Fatalf("event 4 removed (nested) = %q", events[4].removed)
	}
}

// TestMultizoneNoReplyDoesNotBlockOrFail verifies that a Cast group that never answers
// NamespaceMultizone GET_STATUS does not delay or fail EnsureConnected or Load.
func TestMultizoneNoReplyDoesNotBlockOrFail(t *testing.T) {
	ln, err := tls.Listen("tcp", "127.0.0.1:0", makeSelfSignedTLSConfig(t))
	if err != nil {
		t.Fatalf("tls listen: %v", err)
	}
	defer ln.Close()

	var multizoneAsked atomic.Int32
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		for {
			msg, err := ReadFrame(conn)
			if err != nil {
				return
			}
			var payload map[string]any
			_ = json.Unmarshal([]byte(msg.PayloadUTF8), &payload)
			typ, _ := payload["type"].(string)
			reqID, _ := payload["requestId"].(float64)

			switch msg.Namespace {
			case NamespaceMultizone:
				if typ == "GET_STATUS" {
					multizoneAsked.Add(1)
					// Intentionally do not reply.
				}
			case NamespaceReceiver:
				if typ == "GET_STATUS" || typ == "LAUNCH" {
					resp, _ := json.Marshal(map[string]any{
						"type":      "RECEIVER_STATUS",
						"requestId": int64(reqID),
						"status": map[string]any{
							"applications": []map[string]any{
								{"appId": DefaultMediaReceiverAppID, "transportId": "t1", "sessionId": "s1"},
							},
						},
					})
					_ = WriteFrame(conn, &CastMessage{
						ProtocolVersion: ProtocolVersionCastV2_1_0,
						SourceID:        DefaultReceiverID,
						DestinationID:   DefaultSenderID,
						Namespace:       NamespaceReceiver,
						PayloadType:     PayloadTypeString,
						PayloadUTF8:     string(resp),
					})
				}
			case NamespaceMedia:
				if typ == "LOAD" {
					resp, _ := json.Marshal(map[string]any{
						"type":      "MEDIA_STATUS",
						"requestId": int64(reqID),
						"status": []map[string]any{
							{"mediaSessionId": 1, "playerState": "PLAYING"},
						},
					})
					_ = WriteFrame(conn, &CastMessage{
						ProtocolVersion: ProtocolVersionCastV2_1_0,
						SourceID:        "t1",
						DestinationID:   DefaultSenderID,
						Namespace:       NamespaceMedia,
						PayloadType:     PayloadTypeString,
						PayloadUTF8:     string(resp),
					})
				}
			}
		}
	}()

	host, portStr, _ := net.SplitHostPort(ln.Addr().String())
	var port int
	_ = json.Unmarshal([]byte(portStr), &port)

	cli := NewClient(host, port, 5*time.Second, Callbacks{
		OnMultizone: func(bool, []string, string, string) {},
	})
	defer cli.Disconnect()

	start := time.Now()
	if err := cli.Load(context.Background(), LoadRequest{
		ContentID:   "http://127.0.0.1:49200/stream/test.flac",
		ContentType: "audio/flac",
		Autoplay:    true,
	}); err != nil {
		t.Fatalf("Load failed when multizone did not reply: %v", err)
	}
	if time.Since(start) > 2*time.Second {
		t.Fatalf("Load was delayed (%v) when multizone did not reply", time.Since(start))
	}
	deadline := time.Now().Add(time.Second)
	for multizoneAsked.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if multizoneAsked.Load() == 0 {
		t.Fatal("expected multizone GET_STATUS to be sent")
	}
}

// TestMultizoneDoesNotExtendIdleTimeout verifies that repeated multizone broadcasts do not keep
// an otherwise idle TLS connection alive past idleTimeout.
func TestMultizoneDoesNotExtendIdleTimeout(t *testing.T) {
	ln, err := tls.Listen("tcp", "127.0.0.1:0", makeSelfSignedTLSConfig(t))
	if err != nil {
		t.Fatalf("tls listen: %v", err)
	}
	defer ln.Close()

	stopSend := make(chan struct{})
	defer close(stopSend)
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		go func() {
			ticker := time.NewTicker(60 * time.Millisecond)
			defer ticker.Stop()
			for {
				select {
				case <-stopSend:
					return
				case <-ticker.C:
					_ = WriteFrame(conn, &CastMessage{
						ProtocolVersion: ProtocolVersionCastV2_1_0,
						SourceID:        DefaultReceiverID,
						DestinationID:   DefaultSenderID,
						Namespace:       NamespaceMultizone,
						PayloadType:     PayloadTypeString,
						PayloadUTF8:     `{"type":"DEVICE_ADDED","device":{"deviceId":"6002cda8-9085-3110-3e56-e66dfade68b2"}}`,
					})
				}
			}
		}()
		for {
			if _, err := ReadFrame(conn); err != nil {
				return
			}
		}
	}()

	host, portStr, _ := net.SplitHostPort(ln.Addr().String())
	var port int
	_ = json.Unmarshal([]byte(portStr), &port)

	var recv atomic.Int32
	cli := NewClient(host, port, 250*time.Millisecond, Callbacks{
		OnMultizone: func(bool, []string, string, string) {
			recv.Add(1)
		},
	})
	defer cli.Disconnect()

	if err := cli.EnsureConnected(context.Background()); err != nil {
		t.Fatalf("EnsureConnected: %v", err)
	}
	time.Sleep(600 * time.Millisecond)
	if recv.Load() == 0 {
		t.Fatal("expected at least one multizone message before idle timeout")
	}
	if cli.IsConnected() {
		t.Fatal("multizone messages extended the idle timeout; expected TLS to disconnect")
	}
}
