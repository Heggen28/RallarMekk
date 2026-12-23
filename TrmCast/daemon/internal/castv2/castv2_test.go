package castv2

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"math/big"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestCastMessageRoundTrip(t *testing.T) {
	orig := &CastMessage{
		ProtocolVersion: ProtocolVersionCastV2_1_0,
		SourceID:        DefaultSenderID,
		DestinationID:   "web-1234",
		Namespace:       NamespaceMedia,
		PayloadType:     PayloadTypeString,
		PayloadUTF8:     `{"type":"LOAD","requestId":42,"media":{"contentId":"http://127.0.0.1:49200/stream/test.flac"}}`,
	}
	var buf bytes.Buffer
	if err := WriteFrame(&buf, orig); err != nil {
		t.Fatalf("WriteFrame: %v", err)
	}
	got, err := ReadFrame(&buf)
	if err != nil {
		t.Fatalf("ReadFrame: %v", err)
	}
	if got.SourceID != orig.SourceID || got.DestinationID != orig.DestinationID ||
		got.Namespace != orig.Namespace || got.PayloadUTF8 != orig.PayloadUTF8 {
		t.Fatalf("mismatch: got %+v want %+v", got, orig)
	}
}

func makeSelfSignedTLSConfig(t *testing.T) *tls.Config {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("gen key: %v", err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "mock-cast"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatalf("create cert: %v", err)
	}
	cert := tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
	return &tls.Config{Certificates: []tls.Certificate{cert}}
}

func TestOnDemandTLSAndIdleDisconnect(t *testing.T) {
	ln, err := tls.Listen("tcp", "127.0.0.1:0", makeSelfSignedTLSConfig(t))
	if err != nil {
		t.Fatalf("tls listen: %v", err)
	}
	defer ln.Close()

	var connCount atomic.Int32
	var closeRecv atomic.Int32
	var loadCount atomic.Int32

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			connCount.Add(1)
			go func(c net.Conn) {
				defer c.Close()
				for {
					msg, err := ReadFrame(c)
					if err != nil {
						return
					}
					var env map[string]any
					_ = json.Unmarshal([]byte(msg.PayloadUTF8), &env)
					typ, _ := env["type"].(string)
					reqID, _ := env["requestId"].(float64)

					switch msg.Namespace {
					case NamespaceConnection:
						if typ == "CLOSE" {
							closeRecv.Add(1)
						}
					case NamespaceHeartbeat:
						if typ == "PING" {
							_ = WriteFrame(c, &CastMessage{
								SourceID:      DefaultReceiverID,
								DestinationID: DefaultSenderID,
								Namespace:     NamespaceHeartbeat,
								PayloadUTF8:   `{"type":"PONG"}`,
							})
						}
					case NamespaceReceiver:
						if typ == "GET_STATUS" {
							resp, _ := json.Marshal(map[string]any{
								"type":      "RECEIVER_STATUS",
								"requestId": int64(reqID),
								"status":    map[string]any{"applications": []any{}},
							})
							_ = WriteFrame(c, &CastMessage{
								SourceID:      DefaultReceiverID,
								DestinationID: DefaultSenderID,
								Namespace:     NamespaceReceiver,
								PayloadUTF8:   string(resp),
							})
						} else if typ == "LAUNCH" {
							resp, _ := json.Marshal(map[string]any{
								"type":      "RECEIVER_STATUS",
								"requestId": int64(reqID),
								"status": map[string]any{
									"applications": []map[string]any{{
										"appId":       DefaultMediaReceiverAppID,
										"transportId": "web-99",
										"sessionId":   "sess-99",
									}},
								},
							})
							_ = WriteFrame(c, &CastMessage{
								SourceID:      DefaultReceiverID,
								DestinationID: DefaultSenderID,
								Namespace:     NamespaceReceiver,
								PayloadUTF8:   string(resp),
							})
						}
					case NamespaceMedia:
						if typ == "LOAD" {
							loadCount.Add(1)
							resp, _ := json.Marshal(map[string]any{
								"type":      "MEDIA_STATUS",
								"requestId": int64(reqID),
								"status": []map[string]any{{
									"mediaSessionId": 7,
									"playerState":    "PLAYING",
									"currentTime":    0.0,
								}},
							})
							_ = WriteFrame(c, &CastMessage{
								SourceID:      "web-99",
								DestinationID: DefaultSenderID,
								Namespace:     NamespaceMedia,
								PayloadUTF8:   string(resp),
							})
						} else if typ == "STOP" {
							resp, _ := json.Marshal(map[string]any{
								"type":      "MEDIA_STATUS",
								"requestId": int64(reqID),
								"status": []map[string]any{{
									"mediaSessionId": 7,
									"playerState":    "IDLE",
									"idleReason":     "CANCELLED",
								}},
							})
							_ = WriteFrame(c, &CastMessage{
								SourceID:      "web-99",
								DestinationID: DefaultSenderID,
								Namespace:     NamespaceMedia,
								PayloadUTF8:   string(resp),
							})
						}
					}
				}
			}(conn)
		}
	}()

	addr := ln.Addr().(*net.TCPAddr)
	var mu sync.Mutex
	var tlsEvents []bool
	cli := NewClient("127.0.0.1", addr.Port, 250*time.Millisecond, Callbacks{
		OnTLSStateChange: func(active bool) {
			mu.Lock()
			tlsEvents = append(tlsEvents, active)
			mu.Unlock()
		},
	})
	defer cli.Disconnect()

	if cli.IsConnected() {
		t.Fatal("client should start disconnected (on-demand TLS)")
	}

	ctx := context.Background()
	if err := cli.Load(ctx, LoadRequest{
		ContentID:   "http://127.0.0.1:49200/stream/test.flac",
		ContentType: "audio/flac",
		Autoplay:    true,
	}); err != nil {
		t.Fatalf("Load #1 failed: %v", err)
	}
	if !cli.IsConnected() {
		t.Fatal("expected connected after Load")
	}

	// Stop playback -> idle timer (250ms) should cleanly disconnect TLS!
	if err := cli.StopMedia(ctx, false); err != nil {
		t.Fatalf("StopMedia: %v", err)
	}
	time.Sleep(550 * time.Millisecond)

	if cli.IsConnected() {
		t.Fatal("expected TLS connection to close cleanly after idle timeout")
	}
	if closeRecv.Load() == 0 {
		t.Fatal("expected clean Cast CLOSE frame before TLS disconnect")
	}

	// Reconnect on-demand for second Load
	if err := cli.Load(ctx, LoadRequest{
		ContentID:   "http://127.0.0.1:49200/stream/test2.flac",
		ContentType: "audio/flac",
		Autoplay:    true,
	}); err != nil {
		t.Fatalf("Load #2 failed: %v", err)
	}
	if connCount.Load() != 2 || loadCount.Load() != 2 {
		t.Fatalf("expected 2 on-demand TLS connections and 2 loads, got conns=%d loads=%d", connCount.Load(), loadCount.Load())
	}
}
