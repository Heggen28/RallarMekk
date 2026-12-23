package stream

import (
	"bytes"
	"io"
	"testing"
)

func TestICYStripperAndWAVHeader(t *testing.T) {
	// Build a synthetic stream with icy-metaint=4:
	// [4 audio bytes][len=1 -> 16 meta bytes][4 audio bytes][len=0][3 audio bytes]
	var raw bytes.Buffer
	raw.WriteString("ABCD")
	raw.WriteByte(1)
	raw.WriteString("StreamTitle='';\x00") // 16 bytes
	raw.WriteString("EFGH")
	raw.WriteByte(0)
	raw.WriteString("IJK")

	var titles []string
	got, err := io.ReadAll(NewICYStripper(&raw, 4, func(b []byte) { titles = append(titles, string(b)) }))
	if err != nil {
		t.Fatalf("ReadAll: %v", err)
	}
	if string(got) != "ABCDEFGHIJK" {
		t.Fatalf("ICY strip mismatch: got %q want %q", string(got), "ABCDEFGHIJK")
	}

	if len(titles) != 1 || titles[0] != "StreamTitle='';" {
		t.Fatalf("metadata mismatch: %q", titles)
	}

	hdr := BuildWAVHeader(PCMFormat{SampleSize: '1', SampleRate: '4', Channels: '2', Endianness: '1'})
	if len(hdr) != 44 || string(hdr[0:4]) != "RIFF" || string(hdr[8:12]) != "WAVE" || string(hdr[36:40]) != "data" {
		t.Fatalf("invalid WAV header: %x", hdr)
	}

	req := sanitizeUpstreamRequest("GET /stream HTTP/1.0\nIcy-Metadata: 1\n")
	if req != "GET /stream HTTP/1.0\r\nIcy-Metadata: 1\r\n\r\n" {
		t.Fatalf("request to the radio station: %q", req)
	}
}
