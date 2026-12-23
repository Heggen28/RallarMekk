//go:build linux

package parentwatch

import (
	"context"
	"errors"
	"os"
	"sync"
	"syscall"
	"time"
)

const prSetPdeathsig = 1

// Watch binds Linux PR_SET_PDEATHSIG and also polls parentPID / ppid changes,
// calling onDead immediately when the parent Lyrion process is killed (including SIGKILL).
func Watch(ctx context.Context, parentPID int, onDead func()) {
	initialPPID := os.Getppid()
	_, _, _ = syscall.RawSyscall(syscall.SYS_PRCTL, prSetPdeathsig, uintptr(syscall.SIGTERM), 0)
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

	dead := func() bool {
		ppid := os.Getppid()
		return (initialPPID > 1 && ppid != initialPPID) || ppid == 1 || errors.Is(syscall.Kill(parentPID, 0), syscall.ESRCH)
	}

	// Close the race window if parent exited before prctl ran.
	if dead() {
		trigger()
		return
	}

	go func() {
		ticker := time.NewTicker(250 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				if dead() {
					trigger()
					return
				}
			}
		}
	}()
}
