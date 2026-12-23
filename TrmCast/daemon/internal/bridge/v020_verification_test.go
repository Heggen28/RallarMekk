package bridge

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"trmcast/internal/castv2"
	"trmcast/internal/config"
	"trmcast/internal/mdns"
	"trmcast/internal/stream"
)

func makeStrmSimple(cmd byte) []byte {
	p := make([]byte, 24)
	p[0] = cmd
	return p
}

// 1) Test that Chromecast fetching the exact same stream URL twice (probe-GET + play-GET)
// receives HTTP 200 OK both times (never 410 Gone) and full byte-for-byte payload from byte 0.
func TestDoubleFetchSameStreamURL(t *testing.T) {
	fullPayload := bytes.Repeat([]byte("fLaC-PROBE-AND-PLAY-PAYLOAD-0123456789"), 2048) // ~78 KiB

	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "audio/flac")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(fullPayload)
	}))
	defer up.Close()
	upPort := up.Listener.Addr().(*net.TCPAddr).Port

	proxy, err := stream.NewProxy("", 0)
	if err != nil {
		t.Fatalf("NewProxy: %v", err)
	}
	defer proxy.Close()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	streamURL, ct, sessCancel, err := proxy.StartSession(ctx, stream.SessionSpec{
		PlayerKey:      "doublefetch01",
		AdvertiseIP:    "127.0.0.1",
		UpstreamHost:   "127.0.0.1",
		UpstreamPort:   upPort,
		RawHTTPRequest: "GET /track.flac HTTP/1.0\r\n\r\n",
		FormatByte:     'f',
	})
	if err != nil {
		t.Fatalf("StartSession: %v", err)
	}
	defer sessCancel()
	if ct != "audio/flac" {
		t.Fatalf("unexpected content-type: %q", ct)
	}

	// GET #1: Chromecast header probe (reads first 4 KiB and closes immediately).
	resp1, err := http.Get(streamURL)
	if err != nil {
		t.Fatalf("GET #1 failed: %v", err)
	}
	if resp1.StatusCode != http.StatusOK {
		t.Fatalf("GET #1 status = %d, want 200", resp1.StatusCode)
	}
	probeBuf := make([]byte, 4096)
	n1, err := io.ReadFull(resp1.Body, probeBuf)
	_ = resp1.Body.Close()
	if err != nil || n1 != 4096 {
		t.Fatalf("GET #1 probe read failed: n=%d err=%v", n1, err)
	}
	if !bytes.Equal(probeBuf, fullPayload[:4096]) {
		t.Fatalf("GET #1 probe bytes mismatch")
	}

	// GET #2: Actual Chromecast media decoder fetch on the exact same URL.
	resp2, err := http.Get(streamURL)
	if err != nil {
		t.Fatalf("GET #2 failed: %v", err)
	}
	defer resp2.Body.Close()
	if resp2.StatusCode != http.StatusOK {
		t.Fatalf("GET #2 status = %d (must be 200 OK, not 410 Gone)", resp2.StatusCode)
	}
	got2, err := io.ReadAll(resp2.Body)
	if err != nil {
		t.Fatalf("GET #2 read failed: %v", err)
	}
	if !bytes.Equal(got2, fullPayload) {
		t.Fatalf("GET #2 payload mismatch: got %d bytes, want %d bytes", len(got2), len(fullPayload))
	}

	// GET #3: Range: bytes=0- fetch also succeeds with 200 OK from byte 0.
	req3, _ := http.NewRequest(http.MethodGet, streamURL, nil)
	req3.Header.Set("Range", "bytes=0-")
	resp3, err := http.DefaultClient.Do(req3)
	if err != nil {
		t.Fatalf("GET #3 failed: %v", err)
	}
	defer resp3.Body.Close()
	if resp3.StatusCode != http.StatusOK {
		t.Fatalf("GET #3 status = %d, want 200", resp3.StatusCode)
	}
	got3, _ := io.ReadAll(resp3.Body)
	if !bytes.Equal(got3, fullPayload) {
		t.Fatalf("GET #3 payload mismatch: got %d bytes, want %d bytes", len(got3), len(fullPayload))
	}

	t.Logf("PASS DoubleFetch: GET#1=%d (probe 4096 B), GET#2=%d (%d B exact match), GET#3(Range)=%d (%d B exact match)",
		resp1.StatusCode, resp2.StatusCode, len(got2), resp3.StatusCode, len(got3))
}

// 2) Test that MP3 48 kHz is selected for the single configured device via SlimProto HELO,
// while another TrmCast device (auto) and a normal squeezelite player keep untouched local FLAC,
// custom-convert.conf is absent, and default bind_ip is empty (dynamic).
func TestAudioModeMP3AndUntouchedSqueezeliteFLAC(t *testing.T) {
	// Verify custom-convert.conf does NOT exist in the plugin directory.
	customConvert := filepath.Join("..", "..", "..", "plugin", "TrmCast", "custom-convert.conf")
	if _, err := os.Stat(customConvert); !os.IsNotExist(err) {
		t.Fatalf("custom-convert.conf must be removed, but stat returned: %v", err)
	}

	// Verify bind_ip defaults to empty string so network changes do not stick to an old IP.
	defCfg := config.Default()
	if defCfg.BindIP != "" {
		t.Fatalf("default BindIP must be empty, got %q", defCfg.BindIP)
	}
	if ip := config.DetectOutboundIPForPeer("127.0.0.1", "127.0.0.1"); ip != "127.0.0.1" {
		t.Fatalf("DetectOutboundIPForPeer loopback = %q, want 127.0.0.1", ip)
	}

	// Mock LMS SlimProto server capturing HELO capabilities per MAC.
	slimLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer slimLn.Close()
	slimPort := slimLn.Addr().(*net.TCPAddr).Port

	var mu sync.Mutex
	heloCapsByMAC := make(map[string]string)
	selectedFormatByMAC := make(map[string]string)
	var wg sync.WaitGroup
	wg.Add(2)

	go func() {
		for {
			conn, err := slimLn.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				var hdr [8]byte
				for {
					if _, err := io.ReadFull(c, hdr[:]); err != nil {
						return
					}
					op := string(hdr[0:4])
					plen := binary.BigEndian.Uint32(hdr[4:8])
					body := make([]byte, plen)
					if _, err := io.ReadFull(c, body); err != nil {
						return
					}
					if op == "HELO" && len(body) > 36 {
						mac := fmt.Sprintf("%02x:%02x:%02x:%02x:%02x:%02x", body[2], body[3], body[4], body[5], body[6], body[7])
						caps := string(body[36:])
						// Simulate Lyrion 9.1 format negotiation (no custom-convert.conf):
						// FLAC local source -> native flc if client supports flc, else mp3 transcode.
						chosen := "mp3@48000"
						if strings.Contains(caps, ",flc") {
							chosen = "flac-native-untouched"
						}
						mu.Lock()
						_, already := heloCapsByMAC[mac]
						heloCapsByMAC[mac] = caps
						selectedFormatByMAC[mac] = chosen
						mu.Unlock()
						if !already {
							wg.Done()
						}
					}
				}
			}(conn)
		}
	}()

	proxy, err := stream.NewProxy("", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()

	cfg := config.Default()
	cfg.LMSHost = "127.0.0.1"
	cfg.LMSSlimprotoPort = slimPort

	mp3MAC := "cc:cc:11:22:33:44"
	autoMAC := "cc:cc:55:66:77:88"

	devMP3 := config.DeviceConfig{
		UDN:       "udn-mp3-display",
		Name:      "Room Display",
		MAC:       mp3MAC,
		Enabled:   true,
		AudioMode: "mp3",
	}
	devAuto := config.DeviceConfig{
		UDN:       "udn-auto-speaker",
		Name:      "Living Room Cast",
		MAC:       autoMAC,
		Enabled:   true,
		AudioMode: "auto",
	}

	pMP3, err := NewPlayer(cfg, devMP3, proxy)
	if err != nil {
		t.Fatal(err)
	}
	pAuto, err := NewPlayer(cfg, devAuto, proxy)
	if err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	pMP3.Start(ctx)
	pAuto.Start(ctx)
	defer pMP3.Stop()
	defer pAuto.Stop()

	done := make(chan struct{})
	go func() {
		wg.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(4 * time.Second):
		t.Fatal("timeout waiting for both HELO frames")
	}

	mu.Lock()
	capsMP3 := heloCapsByMAC[mp3MAC]
	capsAuto := heloCapsByMAC[autoMAC]
	fmtMP3 := selectedFormatByMAC[mp3MAC]
	fmtAuto := selectedFormatByMAC[autoMAC]
	mu.Unlock()

	if !strings.Contains(capsMP3, "MaxSampleRate=48000,mp3") || strings.Contains(capsMP3, ",flc") {
		t.Fatalf("MP3 device advertised wrong HELO caps: %q", capsMP3)
	}
	if !strings.Contains(capsAuto, "MaxSampleRate=96000,flc,") {
		t.Fatalf("Auto device advertised wrong HELO caps: %q", capsAuto)
	}
	if fmtMP3 != "mp3@48000" {
		t.Fatalf("MP3 device format = %q, want mp3@48000", fmtMP3)
	}
	if fmtAuto != "flac-native-untouched" {
		t.Fatalf("Auto/squeezelite format = %q, want flac-native-untouched", fmtAuto)
	}

	t.Logf("PASS AudioMode: custom-convert.conf=ABSENT, bind_ip=%q, mp3Device=%q (%s), auto/squeezelite=%q (%s)",
		defCfg.BindIP, fmtMP3, capsMP3, fmtAuto, capsAuto)
}

// 3) Test real 60-second pause (past the 45-second idle TLS timer) and clean resume (PLAY + STMr).
func TestPause60SecondsPast45sIdleTimerAndResume(t *testing.T) {
	audioPayload := bytes.Repeat([]byte("fLaC-PAUSE60-"), 512)

	lmsHTTP := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/jsonrpc.js" {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"result":{"duration":240,"playlist_loop":[{"title":"Pause Test","artist":"Artist","album":"Album","duration":240}]}}`))
			return
		}
		w.Header().Set("Content-Type", "audio/flac")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(audioPayload)
	}))
	defer lmsHTTP.Close()
	lmsHTTPPort := lmsHTTP.Listener.Addr().(*net.TCPAddr).Port

	castLn, err := tls.Listen("tcp", "127.0.0.1:0", testTLSConfig(t))
	if err != nil {
		t.Fatal(err)
	}
	defer castLn.Close()
	castPort := castLn.Addr().(*net.TCPAddr).Port

	var pauseCount atomic.Int32
	var playCount atomic.Int32
	var pingCount atomic.Int32
	var connCount atomic.Int32
	pausedCh := make(chan struct{}, 2)
	resumedCh := make(chan struct{}, 2)

	go func() {
		for {
			c, err := castLn.Accept()
			if err != nil {
				return
			}
			connCount.Add(1)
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
					case castv2.NamespaceHeartbeat:
						if typ == "PING" {
							pingCount.Add(1)
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: castv2.DefaultReceiverID, DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceHeartbeat, PayloadUTF8: `{"type":"PONG"}`,
							})
						}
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
									"appId": castv2.DefaultMediaReceiverAppID, "transportId": "web-pause", "sessionId": "s-pause",
								}}},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: castv2.DefaultReceiverID, DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceReceiver, PayloadUTF8: string(resp),
							})
						}
					case castv2.NamespaceMedia:
						switch typ {
						case "LOAD":
							resp, _ := json.Marshal(map[string]any{
								"type": "MEDIA_STATUS", "requestId": int64(reqID),
								"status": []map[string]any{{"mediaSessionId": 42, "playerState": "PLAYING", "currentTime": 1.0}},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: "web-pause", DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceMedia, PayloadUTF8: string(resp),
							})
						case "PAUSE":
							pauseCount.Add(1)
							resp, _ := json.Marshal(map[string]any{
								"type": "MEDIA_STATUS", "requestId": int64(reqID),
								"status": []map[string]any{{"mediaSessionId": 42, "playerState": "PAUSED", "currentTime": 12.5}},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: "web-pause", DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceMedia, PayloadUTF8: string(resp),
							})
							select {
							case pausedCh <- struct{}{}:
							default:
							}
						case "PLAY":
							playCount.Add(1)
							resp, _ := json.Marshal(map[string]any{
								"type": "MEDIA_STATUS", "requestId": int64(reqID),
								"status": []map[string]any{{"mediaSessionId": 42, "playerState": "PLAYING", "currentTime": 12.5}},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: "web-pause", DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceMedia, PayloadUTF8: string(resp),
							})
							select {
							case resumedCh <- struct{}{}:
							default:
							}
						}
					}
				}
			}(c)
		}
	}()

	slimLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer slimLn.Close()
	slimPort := slimLn.Addr().(*net.TCPAddr).Port

	stmsCh := make(chan struct{}, 2)
	stmpCh := make(chan struct{}, 2)
	stmrCh := make(chan struct{}, 2)
	connReady := make(chan net.Conn, 1)

	go func() {
		conn, err := slimLn.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		connReady <- conn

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
			if op == "STAT" && len(body) >= 4 {
				switch string(body[0:4]) {
				case "STMs":
					select {
					case stmsCh <- struct{}{}:
					default:
					}
				case "STMp":
					select {
					case stmpCh <- struct{}{}:
					default:
					}
				case "STMr":
					select {
					case stmrCh <- struct{}{}:
					default:
					}
				}
			}
		}
	}()

	proxy, err := stream.NewProxy("", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()

	cfg := config.Default()
	cfg.LMSHost = "127.0.0.1"
	cfg.LMSSlimprotoPort = slimPort
	cfg.LMSHTTPPort = lmsHTTPPort
	cfg.IdleDisconnectSec = 45 // Production 45s idle timer!
	cfg.StartDebounceMs = 50

	dev := config.DeviceConfig{
		UDN:     "udn-pause-60s",
		Name:    "Pause60 Cast",
		MAC:     config.DeterministicMAC("udn-pause-60s"),
		Enabled: true,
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

	var slimConn net.Conn
	select {
	case slimConn = <-connReady:
	case <-time.After(3 * time.Second):
		t.Fatal("timeout waiting for SlimProto connect")
	}

	// Start track
	_ = sendSlimFrame(slimConn, "strm", makeStrmStart(uint16(lmsHTTPPort), 'f', "/pause60.flac"))
	select {
	case <-stmsCh:
	case <-time.After(4 * time.Second):
		t.Fatal("timeout waiting for STMs")
	}

	// Pause track
	_ = sendSlimFrame(slimConn, "strm", makeStrmSimple('p'))
	select {
	case <-stmpCh:
	case <-time.After(3 * time.Second):
		t.Fatal("timeout waiting for STMp")
	}
	select {
	case <-pausedCh:
	case <-time.After(3 * time.Second):
		t.Fatal("timeout waiting for Cast PAUSE")
	}

	// Real 60.5-second pause (exceeds 45s IdleDisconnectSec by 15.5s!)
	// Send periodic SlimProto strm 't' heartbeats every 5s just like real Lyrion does while paused.
	pauseStart := time.Now()
	hbTicker := time.NewTicker(5 * time.Second)
	pauseDone := time.After(60500 * time.Millisecond)
pauseLoop:
	for {
		select {
		case <-hbTicker.C:
			_ = sendSlimFrame(slimConn, "strm", makeStrmSimple('t'))
		case <-pauseDone:
			break pauseLoop
		}
	}
	hbTicker.Stop()
	pauseElapsed := time.Since(pauseStart)

	if !player.Snapshot().TLSActive {
		t.Fatalf("TLS disconnected during 60s pause (idle_disconnect_sec=45)!")
	}

	// Unpause track
	_ = sendSlimFrame(slimConn, "strm", makeStrmSimple('u'))
	select {
	case <-resumedCh:
	case <-time.After(4 * time.Second):
		t.Fatal("timeout waiting for Cast PLAY after 60s pause")
	}
	select {
	case <-stmrCh:
	case <-time.After(4 * time.Second):
		t.Fatal("timeout waiting for STMr after 60s pause")
	}

	if pauseCount.Load() != 1 || playCount.Load() != 1 {
		t.Fatalf("expected 1 PAUSE and 1 PLAY, got pause=%d play=%d", pauseCount.Load(), playCount.Load())
	}
	if connCount.Load() != 1 {
		t.Fatalf("expected single persistent TLS session during 60s pause, got %d connections", connCount.Load())
	}

	t.Logf("PASS Pause60s: paused=%.1fs (idle_timeout=45s), heartbeats=%d, tls_kept_alive=true, PLAY=1, STMr=received",
		pauseElapsed.Seconds(), pingCount.Load())
}

// 4) Test real 10-second port 8009 drop mid-track -> automatic TLS reconnect + ReattachMediaSession
// -> track 1 finishes (IDLE/FINISHED) -> STMd + STMu -> automatic track advance to track 2!
func TestMidTrack8009Drop10SecondsReattachAndAutoTrackAdvance(t *testing.T) {
	track1Payload := bytes.Repeat([]byte("TRACK1-FLAC-DATA-"), 256)
	track2Payload := bytes.Repeat([]byte("TRACK2-FLAC-DATA-"), 256)

	lmsHTTP := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/jsonrpc.js" {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"result":{"duration":180,"playlist_loop":[{"title":"Track","artist":"Artist","album":"Album","duration":180}]}}`))
			return
		}
		w.Header().Set("Content-Type", "audio/flac")
		w.WriteHeader(http.StatusOK)
		if strings.Contains(r.URL.Path, "track2") {
			_, _ = w.Write(track2Payload)
		} else {
			_, _ = w.Write(track1Payload)
		}
	}))
	defer lmsHTTP.Close()
	lmsHTTPPort := lmsHTTP.Listener.Addr().(*net.TCPAddr).Port

	tlsCfg := testTLSConfig(t)
	castLn1, err := tls.Listen("tcp", "127.0.0.1:0", tlsCfg)
	if err != nil {
		t.Fatal(err)
	}
	castAddr := castLn1.Addr().String()
	castPort := castLn1.Addr().(*net.TCPAddr).Port

	var activeConnsMu sync.Mutex
	var activeConns []net.Conn
	var loads atomic.Int32
	var reattachMediaGetStatus atomic.Int32
	track1Loaded := make(chan struct{}, 1)
	reattachedCh := make(chan net.Conn, 2)
	track2Fetched := make(chan []byte, 1)

	serveCast := func(ln net.Listener, isAfterOutage bool) {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			activeConnsMu.Lock()
			activeConns = append(activeConns, c)
			activeConnsMu.Unlock()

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
					case castv2.NamespaceHeartbeat:
						if typ == "PING" {
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: castv2.DefaultReceiverID, DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceHeartbeat, PayloadUTF8: `{"type":"PONG"}`,
							})
						}
					case castv2.NamespaceReceiver:
						if typ == "GET_STATUS" {
							apps := []map[string]any{}
							if isAfterOutage {
								apps = []map[string]any{{
									"appId":       castv2.DefaultMediaReceiverAppID,
									"transportId": "web-reattach",
									"sessionId":   "sess-reattach",
								}}
							}
							resp, _ := json.Marshal(map[string]any{
								"type": "RECEIVER_STATUS", "requestId": int64(reqID),
								"status": map[string]any{"applications": apps},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: castv2.DefaultReceiverID, DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceReceiver, PayloadUTF8: string(resp),
							})
						} else if typ == "LAUNCH" {
							resp, _ := json.Marshal(map[string]any{
								"type": "RECEIVER_STATUS", "requestId": int64(reqID),
								"status": map[string]any{"applications": []map[string]any{{
									"appId": castv2.DefaultMediaReceiverAppID, "transportId": "web-reattach", "sessionId": "sess-reattach",
								}}},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: castv2.DefaultReceiverID, DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceReceiver, PayloadUTF8: string(resp),
							})
						}
					case castv2.NamespaceMedia:
						if typ == "LOAD" {
							n := loads.Add(1)
							media, _ := env["media"].(map[string]any)
							cid, _ := media["contentId"].(string)
							msid := 100 + int(n)
							resp, _ := json.Marshal(map[string]any{
								"type": "MEDIA_STATUS", "requestId": int64(reqID),
								"status": []map[string]any{{"mediaSessionId": msid, "playerState": "PLAYING", "currentTime": 0.2}},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: "web-reattach", DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceMedia, PayloadUTF8: string(resp),
							})
							go func(url string, loadNum int32) {
								r, err := http.Get(url)
								if err == nil {
									b, _ := io.ReadAll(r.Body)
									_ = r.Body.Close()
									if loadNum == 1 {
										select {
										case track1Loaded <- struct{}{}:
										default:
										}
									} else if loadNum == 2 {
										track2Fetched <- b
									}
								}
							}(cid, n)
						} else if typ == "GET_STATUS" && isAfterOutage {
							reattachMediaGetStatus.Add(1)
							resp, _ := json.Marshal(map[string]any{
								"type": "MEDIA_STATUS", "requestId": int64(reqID),
								"status": []map[string]any{{"mediaSessionId": 101, "playerState": "PLAYING", "currentTime": 14.2}},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: "web-reattach", DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceMedia, PayloadUTF8: string(resp),
							})
							select {
							case reattachedCh <- conn:
							default:
							}
						}
					}
				}
			}(c)
		}
	}
	go serveCast(castLn1, false)

	slimLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer slimLn.Close()
	slimPort := slimLn.Addr().(*net.TCPAddr).Port

	var track1Ended atomic.Bool
	var sentTrack2 atomic.Bool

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
				_ = sendSlimFrame(conn, "strm", makeStrmStart(uint16(lmsHTTPPort), 'f', "/track1.flac"))
			} else if op == "STAT" && len(body) >= 4 {
				ev := string(body[0:4])
				if ev == "STMd" {
					track1Ended.Store(true)
				} else if ev == "STMu" && track1Ended.Load() && !sentTrack2.Swap(true) {
					// Automatic track advance in Lyrion when STMd + STMu arrive!
					_ = sendSlimFrame(conn, "strm", makeStrmStart(uint16(lmsHTTPPort), 'f', "/track2.flac"))
				}
			}
		}
	}()

	proxy, err := stream.NewProxy("", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()

	cfg := config.Default()
	cfg.LMSHost = "127.0.0.1"
	cfg.LMSSlimprotoPort = slimPort
	cfg.LMSHTTPPort = lmsHTTPPort
	cfg.StartDebounceMs = 50

	dev := config.DeviceConfig{
		UDN:     "udn-8009-drop",
		Name:    "Drop8009 Cast",
		MAC:     config.DeterministicMAC("udn-8009-drop"),
		Enabled: true,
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
	case <-track1Loaded:
	case <-time.After(4 * time.Second):
		t.Fatal("timeout waiting for Track 1 LOAD")
	}

	// Simulate real 10-second port 8009 outage mid-track!
	outageStart := time.Now()
	_ = castLn1.Close()
	activeConnsMu.Lock()
	for _, c := range activeConns {
		_ = c.Close()
	}
	activeConns = nil
	activeConnsMu.Unlock()

	time.Sleep(10 * time.Second)
	outageDur := time.Since(outageStart)

	// Bring port 8009 back online with the running mediaSessionId=101 still active.
	castLn2, err := tls.Listen("tcp", castAddr, tlsCfg)
	if err != nil {
		t.Fatalf("failed to reopen mock 8009 on %s: %v", castAddr, err)
	}
	defer castLn2.Close()
	go serveCast(castLn2, true)

	// Wait for automatic ReattachMediaSession!
	var reattachedConn net.Conn
	select {
	case reattachedConn = <-reattachedCh:
	case <-time.After(8 * time.Second):
		t.Fatal("timeout waiting for automatic ReattachMediaSession after 10s 8009 drop")
	}

	// Now finish Track 1 on the reattached Cast session -> must trigger STMd + STMu -> Track 2!
	fin, _ := json.Marshal(map[string]any{
		"type":   "MEDIA_STATUS",
		"status": []map[string]any{{"mediaSessionId": 101, "playerState": "IDLE", "idleReason": "FINISHED", "currentTime": 180.0}},
	})
	_ = castv2.WriteFrame(reattachedConn, &castv2.CastMessage{
		SourceID: "web-reattach", DestinationID: castv2.DefaultSenderID,
		Namespace: castv2.NamespaceMedia, PayloadUTF8: string(fin),
	})

	select {
	case gotT2 := <-track2Fetched:
		if !bytes.Equal(gotT2, track2Payload) {
			t.Fatalf("Track 2 payload mismatch: got %d want %d", len(gotT2), len(track2Payload))
		}
	case <-time.After(6 * time.Second):
		t.Fatal("timeout waiting for automatic Track 2 LOAD after Track 1 FINISHED")
	}

	if loads.Load() != 2 {
		t.Fatalf("expected 2 LOADs (Track 1 + auto Track 2), got %d", loads.Load())
	}
	t.Logf("PASS Drop8009+AutoNext: outage=%.1fs, reattach_get_status=%d, track1_STMd=true, track2_LOAD=2 (%d B exact match)",
		outageDur.Seconds(), reattachMediaGetStatus.Load(), len(track2Payload))
}

// 5) Test unplayable track: Chromecast emits IDLE with idleReason=ERROR -> TrmCast cancels stream
// and reports STMn to Lyrion immediately so the player does not get stuck.
func TestUnplayableTrackIdleErrorReportsSTMn(t *testing.T) {
	lmsHTTP := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/jsonrpc.js" {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"result":{"duration":60,"playlist_loop":[{"title":"Broken Track","duration":60}]}}`))
			return
		}
		w.Header().Set("Content-Type", "audio/flac")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("NOT-A-VALID-FLAC-STREAM"))
	}))
	defer lmsHTTP.Close()
	lmsHTTPPort := lmsHTTP.Listener.Addr().(*net.TCPAddr).Port

	castLn, err := tls.Listen("tcp", "127.0.0.1:0", testTLSConfig(t))
	if err != nil {
		t.Fatal(err)
	}
	defer castLn.Close()
	castPort := castLn.Addr().(*net.TCPAddr).Port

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
									"appId": castv2.DefaultMediaReceiverAppID, "transportId": "web-err", "sessionId": "s-err",
								}}},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: castv2.DefaultReceiverID, DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceReceiver, PayloadUTF8: string(resp),
							})
						}
					case castv2.NamespaceMedia:
						if typ == "LOAD" {
							resp, _ := json.Marshal(map[string]any{
								"type": "MEDIA_STATUS", "requestId": int64(reqID),
								"status": []map[string]any{{"mediaSessionId": 77, "playerState": "BUFFERING", "currentTime": 0}},
							})
							_ = castv2.WriteFrame(conn, &castv2.CastMessage{
								SourceID: "web-err", DestinationID: castv2.DefaultSenderID,
								Namespace: castv2.NamespaceMedia, PayloadUTF8: string(resp),
							})
							go func() {
								time.Sleep(80 * time.Millisecond)
								errSt, _ := json.Marshal(map[string]any{
									"type":   "MEDIA_STATUS",
									"status": []map[string]any{{"mediaSessionId": 77, "playerState": "IDLE", "idleReason": "ERROR", "currentTime": 0}},
								})
								_ = castv2.WriteFrame(conn, &castv2.CastMessage{
									SourceID: "web-err", DestinationID: castv2.DefaultSenderID,
									Namespace: castv2.NamespaceMedia, PayloadUTF8: string(errSt),
								})
							}()
						}
					}
				}
			}(c)
		}
	}()

	slimLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer slimLn.Close()
	slimPort := slimLn.Addr().(*net.TCPAddr).Port

	stmnCh := make(chan struct{}, 1)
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
				_ = sendSlimFrame(conn, "strm", makeStrmStart(uint16(lmsHTTPPort), 'f', "/corrupt.flac"))
			} else if op == "STAT" && len(body) >= 4 && string(body[0:4]) == "STMn" {
				select {
				case stmnCh <- struct{}{}:
				default:
				}
			}
		}
	}()

	proxy, err := stream.NewProxy("", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()

	cfg := config.Default()
	cfg.LMSHost = "127.0.0.1"
	cfg.LMSSlimprotoPort = slimPort
	cfg.LMSHTTPPort = lmsHTTPPort
	cfg.StartDebounceMs = 50

	dev := config.DeviceConfig{
		UDN:     "udn-err-track",
		Name:    "ErrorTrack Cast",
		MAC:     config.DeterministicMAC("udn-err-track"),
		Enabled: true,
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
	case <-stmnCh:
	case <-time.After(4 * time.Second):
		t.Fatal("timeout waiting for STMn on Chromecast IDLE/ERROR")
	}

	t.Logf("PASS UnplayableTrack: Chromecast IDLE/ERROR -> STMn delivered immediately, last_error=%q", player.Snapshot().LastError)
}

// 6) Test kill -9 / forced termination of parent Lyrion process -> trmcast exits within < 1.5s.
func TestKill9ParentProcessExitsDaemonImmediately(t *testing.T) {
	tmpDir := t.TempDir()
	binName := "trmcast-test"
	if runtime.GOOS == "windows" {
		binName += ".exe"
	}
	binPath := filepath.Join(tmpDir, binName)

	daemonRoot, err := filepath.Abs(filepath.Join("..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	goExe := filepath.Join(daemonRoot, "..", ".toolchain", "go", "bin", "go.exe")
	if _, err := os.Stat(goExe); err != nil {
		goExe = "go"
	}

	buildCmd := exec.Command(goExe, "build", "-o", binPath, "./cmd/trmcast")
	buildCmd.Dir = daemonRoot
	if out, err := buildCmd.CombinedOutput(); err != nil {
		t.Fatalf("build trmcast failed: %v\n%s", err, string(out))
	}

	// Start a dummy parent process (representing Lyrion) on its own test port, then kill it with Process.Kill() (kill -9).
	parentCfg := filepath.Join(tmpDir, "parent-trmcast.json")
	_ = os.WriteFile(parentCfg, []byte(`{"http_port":49251,"devices":[]}`), 0o644)
	parentCmd := exec.Command(binPath, "-config", parentCfg, "-no-mdns", "-http-port", "49251")
	if err := parentCmd.Start(); err != nil {
		t.Fatalf("start dummy parent: %v", err)
	}
	defer func() {
		if parentCmd.Process != nil {
			_ = parentCmd.Process.Kill()
			_ = parentCmd.Wait()
		}
	}()
	parentPID := parentCmd.Process.Pid

	// Start child trmcast watching parentPID on a separate test port.
	childCfg := filepath.Join(tmpDir, "child-trmcast.json")
	childStatus := filepath.Join(tmpDir, "child-status.json")
	_ = os.WriteFile(childCfg, []byte(`{"http_port":49252,"devices":[]}`), 0o644)
	var childStderr bytes.Buffer
	childCmd := exec.Command(binPath,
		"-config", childCfg,
		"-status", childStatus,
		"-no-mdns",
		"-http-port", "49252",
		"-parent-pid", fmt.Sprintf("%d", parentPID),
	)
	childCmd.Stderr = &childStderr
	if err := childCmd.Start(); err != nil {
		t.Fatalf("start child trmcast: %v", err)
	}
	childDone := make(chan error, 1)
	go func() {
		childDone <- childCmd.Wait()
	}()

	// Wait until child has written its status file (confirming it is up and running).
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(childStatus); err == nil {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if _, err := os.Stat(childStatus); err != nil {
		_ = childCmd.Process.Kill()
		t.Fatalf("child trmcast did not write status file before parent kill; stderr=%s", childStderr.String())
	}

	// Force-kill parent process (SIGKILL on Linux / TerminateProcess on Windows).
	killAt := time.Now()
	if err := parentCmd.Process.Kill(); err != nil {
		t.Fatalf("kill parent: %v", err)
	}
	_ = parentCmd.Wait()

	select {
	case err := <-childDone:
		elapsed := time.Since(killAt)
		if elapsed > 1500*time.Millisecond {
			t.Fatalf("child trmcast took too long to exit after parent kill -9: %v (want < 1.5s)", elapsed)
		}
		t.Logf("PASS Kill9Parent: parent pid=%d killed, child trmcast exited in %v (err=%v)", parentPID, elapsed.Round(time.Millisecond), err)
	case <-time.After(3 * time.Second):
		_ = childCmd.Process.Kill()
		t.Fatal("child trmcast survived >3s after parent kill -9")
	}
}
