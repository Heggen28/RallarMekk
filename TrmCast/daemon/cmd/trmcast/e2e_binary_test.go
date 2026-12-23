package main

import (
	"bytes"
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
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"trmcast/internal/castv2"
	"trmcast/internal/config"
)

func TestHelperDummyParent(t *testing.T) {
	if os.Getenv("TRMCAST_E2E_DUMMY_PARENT") != "1" {
		return
	}
	time.Sleep(60 * time.Second)
}

func makeSelfSignedTLS(t *testing.T) *tls.Config {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("key: %v", err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "trmcast-e2e-test"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatalf("cert: %v", err)
	}
	return &tls.Config{
		Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}},
	}
}

func writeSlimFrame(conn net.Conn, op string, payload []byte) error {
	var hdr [6]byte
	binary.BigEndian.PutUint16(hdr[0:2], uint16(4+len(payload)))
	copy(hdr[2:6], op[:4])
	if _, err := conn.Write(hdr[:]); err != nil {
		return err
	}
	_, err := conn.Write(payload)
	return err
}

func makeStrmStartFrame(httpPort uint16, format byte, reqPath string) []byte {
	req := "GET " + reqPath + " HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n"
	buf := make([]byte, 24+len(req))
	buf[0] = 's'
	buf[1] = '1'
	buf[2] = format
	buf[3] = '?'
	buf[4] = '?'
	buf[5] = '?'
	buf[6] = '?'
	binary.BigEndian.PutUint16(buf[18:20], httpPort)
	copy(buf[20:24], []byte{127, 0, 0, 1})
	copy(buf[24:], req)
	return buf
}

func makeStrmSimpleFrame(cmd byte) []byte {
	buf := make([]byte, 24)
	buf[0] = cmd
	return buf
}

func TestCompiledBinaryStartupPlaybackStopAndParentWatch(t *testing.T) {
	tmp := t.TempDir()
	binName := "trmcast-test"
	if runtime.GOOS == "windows" {
		binName += ".exe"
	}
	binPath := filepath.Join(tmp, binName)

	buildCmd := exec.Command("go", "build", "-trimpath", "-buildvcs=false", "-o", binPath, ".")
	if out, err := buildCmd.CombinedOutput(); err != nil {
		t.Fatalf("go build failed: %v\n%s", err, string(out))
	}

	// Deterministic 512 KiB test payload simulating a FLAC audio track.
	expectedAudio := make([]byte, 512*1024)
	for i := range expectedAudio {
		expectedAudio[i] = byte((i*31 + 17) & 0xFF)
	}

	// 1. Mock Lyrion HTTP + Slimproto server.
	lmsHTTP := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/jsonrpc.js" {
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"result":{"playlist_loop":[{"title":"Test Track","artist":"Test Artist","album":"Test Album","duration":120}]}}`)
			return
		}
		w.Header().Set("Content-Type", "audio/flac")
		_, _ = w.Write(expectedAudio)
	}))
	defer lmsHTTP.Close()
	lmsHTTPPort := lmsHTTP.Listener.Addr().(*net.TCPAddr).Port

	slimLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen slimproto: %v", err)
	}
	defer slimLn.Close()
	slimPort := slimLn.Addr().(*net.TCPAddr).Port

	var slimMu sync.Mutex
	var slimConn net.Conn
	var slimEvents []string
	hasEvent := func(ev string) bool {
		slimMu.Lock()
		defer slimMu.Unlock()
		return slices.Contains(slimEvents, ev)
	}
	go func() {
		c, err := slimLn.Accept()
		if err != nil {
			return
		}
		slimMu.Lock()
		slimConn = c
		slimMu.Unlock()
		defer c.Close()
		var hdr [8]byte
		for {
			if _, err := io.ReadFull(c, hdr[:]); err != nil {
				return
			}
			body := make([]byte, binary.BigEndian.Uint32(hdr[4:]))
			if _, err := io.ReadFull(c, body); err != nil {
				return
			}
			op := string(hdr[:4])
			slimMu.Lock()
			switch op {
			case "HELO":
				slimEvents = append(slimEvents, "HELO")
			case "SETD":
				slimEvents = append(slimEvents, "SETD:"+string(body[1:]))
			case "STAT":
				if len(body) >= 4 {
					slimEvents = append(slimEvents, string(body[:4]))
				}
			}
			slimMu.Unlock()
		}
	}()

	// 2. Mock CastV2 TLS receiver that fetches the streamed HTTP audio on LOAD.
	castLn, err := tls.Listen("tcp", "127.0.0.1:0", makeSelfSignedTLS(t))
	if err != nil {
		t.Fatalf("listen cast: %v", err)
	}
	defer castLn.Close()
	castPort := castLn.Addr().(*net.TCPAddr).Port

	var castAccepts atomic.Int32
	var castMu sync.Mutex
	castState := "IDLE"
	var downloadedAudio []byte
	var downloadErr error
	var stopCount atomic.Int32

	go func() {
		for {
			c, err := castLn.Accept()
			if err != nil {
				return
			}
			castAccepts.Add(1)
			go func(conn net.Conn) {
				defer conn.Close()
				send := func(src, ns string, v any) {
					raw, _ := json.Marshal(v)
					_ = castv2.WriteFrame(conn, &castv2.CastMessage{
						ProtocolVersion: castv2.ProtocolVersionCastV2_1_0,
						SourceID:        src,
						DestinationID:   "*",
						Namespace:       ns,
						PayloadType:     castv2.PayloadTypeString,
						PayloadUTF8:     string(raw),
					})
				}
				running := false
				session := 0
				for {
					msg, err := castv2.ReadFrame(conn)
					if err != nil {
						return
					}
					var env struct {
						Type      string `json:"type"`
						RequestID int64  `json:"requestId"`
						Media     struct {
							ContentID string `json:"contentId"`
						} `json:"media"`
					}
					_ = json.Unmarshal([]byte(msg.PayloadUTF8), &env)
					switch msg.Namespace {
					case castv2.NamespaceHeartbeat:
						send(castv2.DefaultReceiverID, msg.Namespace, map[string]any{"type": "PONG"})
					case castv2.NamespaceReceiver:
						if env.Type == "LAUNCH" {
							running = true
						}
						apps := []any{}
						if running {
							apps = append(apps, map[string]any{
								"appId":       castv2.DefaultMediaReceiverAppID,
								"transportId": "web-1",
								"sessionId":   "s1",
							})
						}
						send(castv2.DefaultReceiverID, msg.Namespace, map[string]any{
							"type":      "RECEIVER_STATUS",
							"requestId": env.RequestID,
							"status":    map[string]any{"applications": apps},
						})
					case castv2.NamespaceMedia:
						switch env.Type {
						case "GET_STATUS":
							send("web-1", msg.Namespace, map[string]any{
								"type":      "MEDIA_STATUS",
								"requestId": env.RequestID,
								"status":    []any{},
							})
						case "LOAD":
							session++
							castMu.Lock()
							castState = "PLAYING"
							castMu.Unlock()
							contentURL := env.Media.ContentID
							go func(u string) {
								resp, err := http.Get(u)
								if err != nil {
									castMu.Lock()
									downloadErr = err
									castMu.Unlock()
									return
								}
								defer resp.Body.Close()
								data, err := io.ReadAll(resp.Body)
								castMu.Lock()
								downloadedAudio = data
								downloadErr = err
								castMu.Unlock()
							}(contentURL)
							send("web-1", msg.Namespace, map[string]any{
								"type":      "MEDIA_STATUS",
								"requestId": env.RequestID,
								"status": []any{map[string]any{
									"mediaSessionId": session,
									"playerState":    "PLAYING",
									"currentTime":    0.5,
								}},
							})
						case "STOP":
							stopCount.Add(1)
							castMu.Lock()
							castState = "IDLE"
							castMu.Unlock()
							send("web-1", msg.Namespace, map[string]any{
								"type":      "MEDIA_STATUS",
								"requestId": env.RequestID,
								"status": []any{map[string]any{
									"mediaSessionId": session,
									"playerState":    "IDLE",
									"idleReason":     "CANCELLED",
									"currentTime":    0.5,
								}},
							})
						}
					}
				}
			}(c)
		}
	}()

	// Pick a free TCP port for trmcast's fixed HTTP proxy.
	freeLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("pick proxy port: %v", err)
	}
	proxyPort := freeLn.Addr().(*net.TCPAddr).Port
	_ = freeLn.Close()

	cfgPath := filepath.Join(tmp, "trmcast.json")
	statusPath := filepath.Join(tmp, "trmcast-status.json")
	logPath := filepath.Join(tmp, "trmcast.log")

	cfgObj := config.Config{
		LMSHost:            "127.0.0.1",
		LMSSlimprotoPort:   slimPort,
		LMSHTTPPort:        lmsHTTPPort,
		BindIP:             "127.0.0.1",
		HTTPPort:           proxyPort,
		IdleDisconnectSec:  45,
		VolumeMode:         "bidirectional",
		StopReceiverOnStop: false,
		StartDebounceMs:    80,
		Devices: []config.DeviceConfig{{
			UDN:           "e2e-test-device",
			Name:          "E2E Room",
			FriendlyName:  "E2E Room",
			Model:         "Test Cast",
			MAC:           "cc:cc:00:00:00:42",
			Enabled:       true,
			AudioMode:     "auto",
			MaxSampleRate: 96000,
			StaticIP:      "127.0.0.1",
			StaticPort:    castPort,
		}},
	}
	rawCfg, _ := json.MarshalIndent(cfgObj, "", "  ")
	if err := os.WriteFile(cfgPath, rawCfg, 0o644); err != nil {
		t.Fatalf("write config: %v", err)
	}

	// Spawn a dummy parent process so we can verify parentwatch shutdown on kill.
	parentCmd := exec.Command(os.Args[0], "-test.run=^TestHelperDummyParent$")
	parentCmd.Env = append(os.Environ(), "TRMCAST_E2E_DUMMY_PARENT=1")
	if err := parentCmd.Start(); err != nil {
		t.Fatalf("start dummy parent: %v", err)
	}
	t.Cleanup(func() {
		if parentCmd.Process != nil {
			_ = parentCmd.Process.Kill()
			_ = parentCmd.Wait()
		}
	})

	// Launch the compiled trmcast binary.
	daemonCmd := exec.Command(
		binPath,
		"-config", cfgPath,
		"-status", statusPath,
		"-log", logPath,
		"-parent-pid", big.NewInt(int64(parentCmd.Process.Pid)).String(),
		"-no-mdns",
	)
	if err := daemonCmd.Start(); err != nil {
		t.Fatalf("start trmcast binary: %v", err)
	}
	daemonDone := make(chan error, 1)
	go func() {
		daemonDone <- daemonCmd.Wait()
	}()
	t.Cleanup(func() {
		if daemonCmd.Process != nil {
			_ = daemonCmd.Process.Kill()
		}
	})

	waitUntil := func(what string, d time.Duration, cond func() bool) {
		t.Helper()
		deadline := time.Now().Add(d)
		for time.Now().Before(deadline) {
			if cond() {
				return
			}
			time.Sleep(30 * time.Millisecond)
		}
		logBytes, _ := os.ReadFile(logPath)
		t.Fatalf("timed out waiting for %s\nlog:\n%s", what, string(logBytes))
	}

	// --- Phase 1: Startup ---
	waitUntil("Slimproto SETD and status file", 5*time.Second, func() bool {
		if !hasEvent("SETD:E2E Room") {
			return false
		}
		st := config.ReadStatus(statusPath)
		return st.Version == config.Version && st.HeartbeatSeq >= 1 && st.HTTPPort == proxyPort
	})

	// Verify 0 idle TCP connections to Cast port before playback starts.
	time.Sleep(300 * time.Millisecond)
	if got := castAccepts.Load(); got != 0 {
		t.Fatalf("expected 0 idle Cast port connections before playback, got %d", got)
	}

	// --- Phase 2: Playback ---
	slimMu.Lock()
	sc := slimConn
	slimMu.Unlock()
	if err := writeSlimFrame(sc, "strm", makeStrmStartFrame(uint16(lmsHTTPPort), 'f', "/stream.flac")); err != nil {
		t.Fatalf("send strm start: %v", err)
	}

	waitUntil("STMs and complete audio download", 8*time.Second, func() bool {
		if !hasEvent("STMc") || !hasEvent("STMs") {
			return false
		}
		castMu.Lock()
		defer castMu.Unlock()
		return len(downloadedAudio) == len(expectedAudio)
	})

	castMu.Lock()
	gotErr := downloadErr
	gotAudio := downloadedAudio
	castMu.Unlock()
	if gotErr != nil {
		t.Fatalf("receiver HTTP audio fetch error: %v", gotErr)
	}
	if !bytes.Equal(gotAudio, expectedAudio) {
		t.Fatalf("audio payload mismatch: got %d bytes, want %d bytes", len(gotAudio), len(expectedAudio))
	}

	// --- Phase 3: Stop ---
	if err := writeSlimFrame(sc, "strm", makeStrmSimpleFrame('q')); err != nil {
		t.Fatalf("send strm stop: %v", err)
	}
	waitUntil("Cast STOP and IDLE state", 5*time.Second, func() bool {
		castMu.Lock()
		st := castState
		castMu.Unlock()
		return stopCount.Load() >= 1 && st == "IDLE"
	})

	// --- Phase 4: Parent death shutdown (parentwatch) ---
	if err := parentCmd.Process.Kill(); err != nil {
		t.Fatalf("kill dummy parent: %v", err)
	}
	_ = parentCmd.Wait()

	select {
	case err := <-daemonDone:
		if err != nil && !strings.Contains(err.Error(), "exit status") {
			t.Fatalf("unexpected daemon exit error: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("trmcast binary did not exit after parent process was killed")
	}
}
