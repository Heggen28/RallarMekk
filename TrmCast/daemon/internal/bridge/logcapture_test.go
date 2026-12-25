package bridge

import (
	"bytes"
	"log"
	"sync"
	"testing"
)

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

// captureLog collects the log until the test ends. The returned function gives what is there so far.
func captureLog(t *testing.T) func() string {
	b := &syncBuffer{}
	old := log.Writer()
	log.SetOutput(b)
	t.Cleanup(func() { log.SetOutput(old) })
	return func() string {
		b.mu.Lock()
		defer b.mu.Unlock()
		return b.buf.String()
	}
}
