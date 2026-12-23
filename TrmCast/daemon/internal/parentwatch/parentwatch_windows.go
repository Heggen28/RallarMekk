//go:build windows

package parentwatch

import (
	"context"
	"syscall"
	"time"
)

const (
	processQueryLimitedInformation = 0x1000
	stillActive                    = 259
)

// Watch monitors parentPID on Windows via OpenProcess + GetExitCodeProcess and triggers onDead
// within <= 300ms when the parent Lyrion process exits or is forcefully terminated.
func Watch(ctx context.Context, parentPID int, onDead func()) {
	if parentPID <= 0 {
		return
	}
	go func() {
		h, err := syscall.OpenProcess(processQueryLimitedInformation, false, uint32(parentPID))
		if err != nil {
			if onDead != nil {
				onDead()
			}
			return
		}
		defer syscall.CloseHandle(h)

		ticker := time.NewTicker(200 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				var code uint32
				if err := syscall.GetExitCodeProcess(h, &code); err != nil || code != stillActive {
					if onDead != nil {
						onDead()
					}
					return
				}
			}
		}
	}()
}
