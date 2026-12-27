package stream

import (
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const (
	// SilenceRoot is how the path of every silent file begins.
	SilenceRoot     = "/silence/"
	silencePerSec   = 1000 // bytes, at 8 kbps
	maxSilenceSec   = 24 * 60 * 60
	silentFrameSize = 24
)

// silentFrame is one MP3 frame without any sound: MPEG-2 layer III, 8 kbps, 24 kHz, mono. With no side
// information there is nothing to decode. The frames are alike, so the file is made while it is sent.
var silentFrame = [silentFrameSize]byte{0xFF, 0xF3, 0x14, 0xC4}

// SilencePath is where the proxy has a silent MP3 file of this length. A length of zero or less gives
// the longest one. A screen plays it to show what another player plays.
func SilencePath(seconds float64) string {
	n := int(seconds + 0.999)
	if seconds <= 0 || seconds > maxSilenceSec {
		n = maxSilenceSec
	}
	return fmt.Sprintf("%s%d.mp3", SilenceRoot, n)
}

func handleSilence(w http.ResponseWriter, r *http.Request) {
	name := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, SilenceRoot), ".mp3")
	seconds, err := strconv.Atoi(name)
	if err != nil || seconds <= 0 || seconds > maxSilenceSec {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Header().Set("Content-Type", "audio/mpeg")
	size := int64(seconds) * silencePerSec
	size += (silentFrameSize - size%silentFrameSize) % silentFrameSize
	http.ServeContent(w, r, "", time.Time{}, &silence{size: size})
}

type silence struct{ pos, size int64 }

func (s *silence) Read(b []byte) (int, error) {
	if s.pos >= s.size {
		return 0, io.EOF
	}
	b = b[:min(int64(len(b)), s.size-s.pos)]
	for i := range b {
		b[i] = silentFrame[(s.pos+int64(i))%silentFrameSize]
	}
	s.pos += int64(len(b))
	return len(b), nil
}

func (s *silence) Seek(offset int64, whence int) (int64, error) {
	switch whence {
	case io.SeekCurrent:
		offset += s.pos
	case io.SeekEnd:
		offset += s.size
	}
	if offset < 0 {
		return 0, errors.New("stream: seek before the start")
	}
	s.pos = offset
	return offset, nil
}
