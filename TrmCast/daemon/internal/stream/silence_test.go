package stream

import (
	"bytes"
	"fmt"
	"io"
	"net/http"
	"testing"
)

func TestSilence(t *testing.T) {
	p, err := NewProxy("127.0.0.1", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	get := func(path, rng string) (*http.Response, []byte) {
		req, _ := http.NewRequest(http.MethodGet, fmt.Sprintf("http://127.0.0.1:%d%s", p.Port(), path), nil)
		if rng != "" {
			req.Header.Set("Range", rng)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp, b
	}
	resp, whole := get(SilencePath(12.2), "")
	if resp.Header.Get("Content-Type") != "audio/mpeg" || len(whole) != 13008 { // 13 s, in whole frames
		t.Fatalf("%s, %d bytes", resp.Header.Get("Content-Type"), len(whole))
	}
	for i := 0; i < len(whole); i += silentFrameSize {
		if !bytes.Equal(whole[i:i+silentFrameSize], silentFrame[:]) {
			t.Fatalf("no frame at %d", i)
		}
	}
	if resp, part := get(SilencePath(12.2), "bytes=5000-5999"); resp.StatusCode != 206 || !bytes.Equal(part, whole[5000:6000]) {
		t.Errorf("wrong part: %d, %d bytes", resp.StatusCode, len(part))
	}
	for path, want := range map[string]string{SilencePath(0): "/silence/86400.mp3", SilencePath(1e9): "/silence/86400.mp3", SilencePath(200): "/silence/200.mp3"} {
		if path != want {
			t.Errorf("%s, want %s", path, want)
		}
	}
	for _, path := range []string{"/silence/", "/silence/-1.mp3", "/silence/86401.mp3", "/silence/x.mp3"} {
		if resp, _ := get(path, ""); resp.StatusCode != 404 {
			t.Errorf("%s: %d", path, resp.StatusCode)
		}
	}
}
