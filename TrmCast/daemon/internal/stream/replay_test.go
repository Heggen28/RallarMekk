package stream

import (
	"bytes"
	"context"
	"errors"
	"io"
	"math/rand"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"sync/atomic"
	"testing"
	"time"
)

// startTestStream serves data from a fake Lyrion through the proxy. sent counts what Lyrion has
// managed to deliver so far.
func startTestStream(t *testing.T, data []byte) (p *Proxy, url string, sent *atomic.Int64) {
	t.Helper()
	sent = new(atomic.Int64)
	lms := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "audio/flac")
		for rest := data; len(rest) > 0; {
			n := min(len(rest), 64*1024)
			if _, err := w.Write(rest[:n]); err != nil {
				return
			}
			sent.Add(int64(n))
			rest = rest[n:]
		}
	}))
	t.Cleanup(lms.Close)
	p, err := NewProxy("127.0.0.1", 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = p.Close() })
	addr := lms.Listener.Addr().(*net.TCPAddr)
	url, _, _, err = p.StartSession(context.Background(), SessionSpec{
		PlayerKey: "p1", UpstreamHost: "127.0.0.1", UpstreamPort: addr.Port, FormatByte: 'f',
		RawHTTPRequest: "GET /stream HTTP/1.0\r\n\r\n",
	})
	if err != nil {
		t.Fatal(err)
	}
	return p, url, sent
}

func testData(n int) []byte {
	data := make([]byte, n)
	rand.New(rand.NewSource(1)).Read(data)
	return data
}

func get(t *testing.T, url, rng string) *http.Response {
	t.Helper()
	req, _ := http.NewRequest(http.MethodGet, url, nil)
	if rng != "" {
		req.Header.Set("Range", rng)
	}
	// The receive queue of a Cast device is small. On loopback Linux lets it grow to many MB.
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		c, err := (&net.Dialer{}).DialContext(ctx, network, addr)
		if err == nil {
			err = c.(*net.TCPConn).SetReadBuffer(128 * 1024)
		}
		return c, err
	}
	resp, err := (&http.Client{Transport: &http.Transport{DialContext: dial}}).Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = resp.Body.Close() })
	return resp
}

func TestLongTrackReachesSlowReaderUnchanged(t *testing.T) {
	data := testData(32 * 1024 * 1024)
	_, url, sent := startTestStream(t, data)
	resp := get(t, url, "bytes=0-")

	var got bytes.Buffer
	for got.Len() < 6*1024*1024 { // a slow reader to begin with
		if _, err := io.CopyN(&got, resp.Body, 256*1024); err != nil {
			t.Fatalf("after %d bytes: %v", got.Len(), err)
		}
		time.Sleep(20 * time.Millisecond)
	}
	// Socket buffers add some megabytes, but Lyrion must not be far ahead of the reader.
	if ahead := sent.Load() - int64(got.Len()); ahead > 16*1024*1024 {
		t.Errorf("no backpressure: Lyrion is %d bytes ahead", ahead)
	}
	if _, err := io.Copy(&got, resp.Body); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got.Bytes(), data) {
		t.Fatalf("got %d bytes, want %d identical bytes", got.Len(), len(data))
	}
}

func TestProbeThenPlayOfLongTrack(t *testing.T) {
	data := testData(12 * 1024 * 1024)
	_, url, _ := startTestStream(t, data)

	probe := get(t, url, "")
	if _, err := io.CopyN(io.Discard, probe.Body, 3*1024*1024/2); err != nil {
		t.Fatal(err)
	}
	_ = probe.Body.Close()
	time.Sleep(200 * time.Millisecond)

	got, err := io.ReadAll(get(t, url, "bytes=0-").Body)
	if err != nil || !bytes.Equal(got, data) {
		t.Fatalf("got %d of %d bytes, err %v", len(got), len(data), err)
	}
}

func TestSilentSecondReaderDoesNotStopTheMusic(t *testing.T) {
	if testing.Short() {
		t.Skip("waits for the reader to turn stale")
	}
	data := testData(24 * 1024 * 1024)
	_, url, _ := startTestStream(t, data)
	silent := get(t, url, "")
	if _, err := io.CopyN(io.Discard, silent.Body, 1024); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		got, err := io.ReadAll(get(t, url, "").Body)
		if err == nil && !bytes.Equal(got, data) {
			err = errors.New("different data")
		}
		done <- err
	}()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * staleReaderAfter):
		t.Fatal("blocked by a reader that never reads")
	}
}

func TestReconnectWithRangeContinues(t *testing.T) {
	data := testData(10 * 1024 * 1024)
	_, url, _ := startTestStream(t, data)
	first := get(t, url, "")
	got := make([]byte, 5*1024*1024)
	if _, err := io.ReadFull(first.Body, got); err != nil {
		t.Fatal(err)
	}
	_ = first.Body.Close()

	for len(got) < len(data) {
		resp := get(t, url, "bytes="+strconv.Itoa(len(got))+"-")
		if resp.StatusCode != http.StatusPartialContent {
			t.Fatalf("status %d at %d", resp.StatusCode, len(got))
		}
		more, err := io.ReadAll(resp.Body)
		if err != nil || len(more) == 0 {
			t.Fatalf("range at %d: %d bytes, err %v", len(got), len(more), err)
		}
		got = append(got, more...)
	}
	if !bytes.Equal(got, data) {
		t.Fatal("different data after reconnect")
	}
}

func TestStoppedSessionIsNotReportedAsEndOfTrack(t *testing.T) {
	p, url, _ := startTestStream(t, testData(12*1024*1024))
	resp := get(t, url, "")
	if _, err := io.CopyN(io.Discard, resp.Body, 1024*1024); err != nil {
		t.Fatal(err)
	}
	p.CancelPlayer("p1")
	if _, err := io.Copy(io.Discard, resp.Body); err == nil {
		t.Fatal("the cut stream ended like a finished track")
	}
}
