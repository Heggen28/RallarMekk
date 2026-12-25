package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLogFileStartsOver(t *testing.T) {
	path := filepath.Join(t.TempDir(), "trmcast.log")
	if err := os.WriteFile(path, []byte("old\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	l, err := openLogFile(path, 100)
	if err != nil {
		t.Fatal(err)
	}
	line := strings.Repeat("x", 39) + "\n"
	for range 6 {
		if _, err := l.Write([]byte(line)); err != nil {
			t.Fatal(err)
		}
	}
	now, _ := os.ReadFile(path)
	before, _ := os.ReadFile(path + ".1")
	if string(now) != line+line || string(before) != line+line {
		t.Fatalf("log %q, previous %q", now, before)
	}
	_ = l.file.Close()
}
