//go:build darwin || freebsd

package parentwatch

import (
	"context"
	"errors"
	"os"
	"sync"
	"syscall"
	"time"
)

// Watch monitors parentPID on macOS and FreeBSD using both kqueue (EVFILT_PROC / NOTE_EXIT)
// for instant kernel notification and a fallback polling ticker that detects reparenting or ESRCH.
func Watch(ctx context.Context, parentPID int, onDead func()) {
	initialPPID := os.Getppid()
	if parentPID <= 0 {
		parentPID = initialPPID
	}
	if parentPID <= 1 {
		return
	}

	var once sync.Once
	trigger := func() {
		once.Do(func() {
			if onDead != nil {
				onDead()
			}
		})
	}

	if errors.Is(syscall.Kill(parentPID, 0), syscall.ESRCH) {
		trigger()
		return
	}

	if kq, err := syscall.Kqueue(); err == nil {
		stopClose := context.AfterFunc(ctx, func() {
			_ = syscall.Close(kq)
		})
		go func() {
			defer stopClose()
			defer syscall.Close(kq)

			changes := []syscall.Kevent_t{{
				Ident:  uint64(parentPID),
				Filter: syscall.EVFILT_PROC,
				Flags:  syscall.EV_ADD | syscall.EV_ENABLE | syscall.EV_ONESHOT,
				Fflags: syscall.NOTE_EXIT,
			}}
			events := make([]syscall.Kevent_t, 1)
			for {
				n, err := syscall.Kevent(kq, changes, events, nil)
				changes = nil
				if err != nil {
					if errors.Is(err, syscall.EINTR) {
						continue
					}
					if errors.Is(err, syscall.ESRCH) {
						trigger()
					}
					return
				}
				if n > 0 {
					ev := events[0]
					if ev.Flags&syscall.EV_ERROR != 0 {
						if syscall.Errno(ev.Data) == syscall.ESRCH {
							trigger()
						}
						return
					}
					if ev.Fflags&syscall.NOTE_EXIT != 0 {
						trigger()
						return
					}
				}
			}
		}()
	}

	go func() {
		ticker := time.NewTicker(250 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				ppid := os.Getppid()
				if (initialPPID > 1 && ppid != initialPPID) || ppid == 1 || errors.Is(syscall.Kill(parentPID, 0), syscall.ESRCH) {
					trigger()
					return
				}
			}
		}
	}()
}
