package bridge

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/json"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"trmcast/internal/castv2"
	"trmcast/internal/config"
	"trmcast/internal/mdns"
	"trmcast/internal/stream"
)

func testTLSConfig(t *testing.T) *tls.Config {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "mock-cast-bridge"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	return &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}}
}

func sendSlimFrame(w io.Writer, op string, payload []byte) error {
	var hdr [2]byte
	binary.BigEndian.PutUint16(hdr[:], uint16(4+len(payload)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	if _, err := io.WriteString(w, op); err != nil {
		return err
	}
	_, err := w.Write(payload)
	return err
}

func makeStrmStart(httpPort uint16, format byte, reqPath string) []byte {
	req := "GET " + reqPath + " HTTP/1.0\r\nIcy-MetaData: 1\r\n\r\n"
	p := make([]byte, 24+len(req))
	p[0] = 's'
	p[1] = '1'
	p[2] = format
	p[3] = '1' // 16-bit
	p[4] = '3' // 44100
	p[5] = '2' // stereo
	p[6] = '1' // little-endian
	binary.BigEndian.PutUint16(p[18:20], httpPort)
	// ServerIP = 0.0.0.0 -> use LMSHost
	copy(p[24:], req)
	return p
}

func makeAudg(gainL uint32) []byte {
	p := make([]byte, 18)
	binary.BigEndian.PutUint32(p[0:4], 64)
	binary.BigEndian.PutUint32(p[4:8], 64)
	p[8] = 1
	binary.BigEndian.PutUint32(p[10:14], gainL)
	binary.BigEndian.PutUint32(p[14:18], gainL)
	return p
}

func TestBridgeCoalesceStreamAndVolumeEchoSuppression(t *testing.T) {
	audioPayload := bytes.Repeat([]byte("fLaC-AUDIO-DATA-"), 128)
	var jsonrpcVolCalls atomic.Int32

	// 1) Mock LMS HTTP server (audio stream + JSON-RPC)
	lmsHTTP := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/jsonrpc.js" {
			var req struct {
				Params []any `json:"params"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			if len(req.Params) == 2 {
				if arr, ok := req.Params[1].([]any); ok && len(arr) >= 2 && arr[0] == "mixer" {
					jsonrpcVolCalls.Add(1)
				}
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"result":{"duration":120,"playlist_loop":[{"title":"Test Track","artist":"Test Artist","album":"Test Album","duration":120}]}}`))
			return
		}
		w.Header().Set("Content-Type", "audio/flac")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(audioPayload)
	}))
	defer lmsHTTP.Close()
	lmsHTTPPort := lmsHTTP.Listener.Addr().(*net.TCPAddr).Port

	// 2) Mock CastV2 TLS Chromecast that fetches stream URL and simulates speaker-pair volume echo
	castLn, err := tls.Listen("tcp", "127.0.0.1:0", testTLSConfig(t))
	if err != nil {
		t.Fatal(err)
	}
	defer castLn.Close()
	castPort := castLn.Addr().(*net.TCPAddr).Port

	var castLoads atomic.Int32
	var castVolSets atomic.Int32
	fetchedCh := make(chan []byte, 2)

	go func() {
		for {
			c, err := castLn.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				for {
					msg, err := castv2.ReadFrame(conn)
					if err != nil {
						return
					}
					var env map[string]any
					_ = json.Unmarshal([]byte(msg.PayloadUTF8), &env)
					typ, _ := env["type"].(string)
					reqID, _ := env["requestId"].(float64)

					switch msg.Namespace {
					case castv2.NamespaceReceiver:
						if typ == "GET_STATUS" {
							resp, _ := json.Marshal(map[string]any{
								"type": "RECEIVER_STATUS", "requestId": int64(reqID),
								"status": map[string]any{"applications": []any{}},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: castv2.DefaultReceiverID, DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceReceiver, PayloadUTF8: string(resp),
							})
						} else if typ == "LAUNCH" {
							resp, _ := json.Marshal(map[string]any{
								"type": "RECEIVER_STATUS", "requestId": int64(reqID),
								"status": map[string]any{"applications": []map[string]any{{
									"appId": castv2.DefaultMediaReceiverAppID, "transportId": "web-1", "sessionId": "s-1",
								}}},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: castv2.DefaultReceiverID, DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceReceiver, PayloadUTF8: string(resp),
							})
						} else if typ == "SET_VOLUME" {
							castVolSets.Add(1)
							resp, _ := json.Marshal(map[string]any{
								"type": "RECEIVER_STATUS", "requestId": int64(reqID),
								"status": map[string]any{
									"applications": []map[string]any{{
										"appId": castv2.DefaultMediaReceiverAppID, "transportId": "web-1", "sessionId": "s-1",
									}},
									"volume": map[string]any{"level": 0.44, "muted": false},
								},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: castv2.DefaultReceiverID, DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceReceiver, PayloadUTF8: string(resp),
							})
							// Simulate asynchronous speaker-pair volume jitter echo 80ms later!
							go func() {
								time.Sleep(80 * time.Millisecond)
								jitter, _ := json.Marshal(map[string]any{
									"type": "RECEIVER_STATUS",
									"status": map[string]any{
										"applications": []map[string]any{{
											"appId": castv2.DefaultMediaReceiverAppID, "transportId": "web-1", "sessionId": "s-1",
										}},
										"volume": map[string]any{"level": 0.39, "muted": false},
									},
								})
								_ = castv2.WriteFrame(conn, &castv2.CastMessage{
									SourceID: castv2.DefaultReceiverID, DestinationID: castv2.DefaultSenderID,
									Namespace: castv2.NamespaceReceiver, PayloadUTF8: string(jitter),
								})
							}()
						}
					case castv2.NamespaceMedia:
						if typ == "LOAD" {
							castLoads.Add(1)
							media, _ := env["media"].(map[string]any)
							cid, _ := media["contentId"].(string)
							resp, _ := json.Marshal(map[string]any{
								"type": "MEDIA_STATUS", "requestId": int64(reqID),
								"status": []map[string]any{{"mediaSessionId": 1, "playerState": "PLAYING", "currentTime": 0.5}},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: "web-1", DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceMedia, PayloadUTF8: string(resp),
							})
							go func(url string) {
								r, err := http.Get(url)
								if err == nil {
									b, _ := io.ReadAll(r.Body)
									_ = r.Body.Close()
									fetchedCh <- b
								}
								time.Sleep(60 * time.Millisecond)
								fin, _ := json.Marshal(map[string]any{
									"type":   "MEDIA_STATUS",
									"status": []map[string]any{{"mediaSessionId": 1, "playerState": "IDLE", "idleReason": "FINISHED", "currentTime": 2.0}},
								})
								_ = castv2.WriteFrame(conn, &castv2.CastMessage{
									SourceID: "web-1", DestinationID: castv2.DefaultSenderID,
									Namespace: castv2.NamespaceMedia, PayloadUTF8: string(fin),
								})
							}(cid)
						}
					}
				}
			}(c)
		}
	}()

	// 3) Mock SlimProto server
	slimLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer slimLn.Close()
	slimPort := slimLn.Addr().(*net.TCPAddr).Port

	var statMu sync.Mutex
	var statEvents []string
	heloCh := make(chan struct{}, 1)
	doneCh := make(chan struct{}, 1)

	go func() {
		conn, err := slimLn.Accept()
		if err != nil {
			return
		}
		defer conn.Close()

		var hdr [8]byte
		for {
			if _, err := io.ReadFull(conn, hdr[:]); err != nil {
				return
			}
			op := string(hdr[0:4])
			plen := binary.BigEndian.Uint32(hdr[4:8])
			body := make([]byte, plen)
			if _, err := io.ReadFull(conn, body); err != nil {
				return
			}
			if op == "HELO" {
				select {
				case heloCh <- struct{}{}:
				default:
				}
				// Send TWO rapid strm s bursts 60ms apart -> should coalesce into ONE Cast LOAD!
				_ = sendSlimFrame(conn, "audg", makeAudg(8000))
				_ = sendSlimFrame(conn, "strm", makeStrmStart(uint16(lmsHTTPPort), 'f', "/stream1.flac"))
				go func() {
					time.Sleep(60 * time.Millisecond)
					_ = sendSlimFrame(conn, "strm", makeStrmStart(uint16(lmsHTTPPort), 'f', "/stream2.flac"))
				}()
			} else if op == "STAT" && len(body) >= 4 {
				ev := string(body[0:4])
				statMu.Lock()
				statEvents = append(statEvents, ev)
				statMu.Unlock()
				if ev == "STMu" {
					select {
					case doneCh <- struct{}{}:
					default:
					}
				}
			}
		}
	}()

	// 4) Start TrmCast proxy + player
	proxy, err := stream.NewProxy("127.0.0.1", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()

	cfg := config.Default()
	cfg.LMSHost = "127.0.0.1"
	cfg.LMSSlimprotoPort = slimPort
	cfg.LMSHTTPPort = lmsHTTPPort
	cfg.BindIP = "127.0.0.1"
	cfg.StartDebounceMs = 150
	cfg.IdleDisconnectSec = 10

	dev := config.DeviceConfig{
		UDN:          "test-udn-0001",
		Name:         "Test Cast",
		FriendlyName: "Test Cast",
		MAC:          config.DeterministicMAC("test-udn-0001"),
		Enabled:      true,
	}
	player, err := NewPlayer(cfg, dev, proxy)
	if err != nil {
		t.Fatal(err)
	}
	player.UpdateEndpoint("127.0.0.1", castPort, mdns.HealthResult{CastPortOK: true, HealthState: "ready"})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	player.Start(ctx)
	defer player.Stop()

	select {
	case <-heloCh:
	case <-time.After(3 * time.Second):
		t.Fatal("timeout waiting for HELO")
	}

	select {
	case gotAudio := <-fetchedCh:
		if !bytes.Equal(gotAudio, audioPayload) {
			t.Fatalf("audio payload mismatch: got %d bytes want %d", len(gotAudio), len(audioPayload))
		}
	case <-time.After(4 * time.Second):
		t.Fatal("timeout waiting for Chromecast to fetch audio from fixed HTTP proxy")
	}

	select {
	case <-doneCh:
	case <-time.After(4 * time.Second):
		t.Fatal("timeout waiting for STMu track end")
	}

	// Wait past speaker-pair jitter echo
	time.Sleep(400 * time.Millisecond)

	if castLoads.Load() != 1 {
		t.Fatalf("expected double strm s to coalesce into exactly 1 Cast LOAD, got %d", castLoads.Load())
	}
	// The jitter comes before the first sound, so the volume is sent once more when the track starts.
	if n := castVolSets.Load(); n < 1 || n > 2 {
		t.Fatalf("expected 1 or 2 Cast SET_VOLUME, got %d", n)
	}
	if jsonrpcVolCalls.Load() != 0 {
		t.Fatalf("expected 0 reverse LMS volume calls during echo-suppression window, got %d", jsonrpcVolCalls.Load())
	}

	statMu.Lock()
	defer statMu.Unlock()
	hasSTMs, hasSTMd, hasSTMu := false, false, false
	for _, ev := range statEvents {
		switch ev {
		case "STMs":
			hasSTMs = true
		case "STMd":
			hasSTMd = true
		case "STMu":
			hasSTMu = true
		}
	}
	if !hasSTMs || !hasSTMd || !hasSTMu {
		t.Fatalf("missing SlimProto lifecycle events: got %v", statEvents)
	}
}
