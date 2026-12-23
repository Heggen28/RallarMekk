package parentwatch

import (
	"context"
	"os"
	"os/exec"
	"testing"
	"time"
)

func TestHelperSleepProcess(t *testing.T) {
	if os.Getenv("TRMCAST_PARENTWATCH_HELPER") != "1" {
		return
	}
	time.Sleep(30 * time.Second)
}

func TestWatchDetectsKilledParentAndDeadPID(t *testing.T) {
	// 1. Spawn a helper subprocess, watch its PID, kill it forcefully, and verify onDead fires quickly.
	cmd := exec.Command(os.Args[0], "-test.run=^TestHelperSleepProcess$")
	cmd.Env = append(os.Environ(), "TRMCAST_PARENTWATCH_HELPER=1")
	if err := cmd.Start(); err != nil {
		t.Fatalf("start helper: %v", err)
	}
	pid := cmd.Process.Pid

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	deadCh := make(chan struct{}, 1)
	Watch(ctx, pid, func() {
		select {
		case deadCh <- struct{}{}:
		default:
		}
	})

	// Ensure onDead does not fire prematurely while the helper is still alive.
	select {
	case <-deadCh:
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		t.Fatal("onDead fired while parent process was still alive")
	case <-time.After(350 * time.Millisecond):
	}

	if err := cmd.Process.Kill(); err != nil {
		t.Fatalf("kill helper: %v", err)
	}
	_ = cmd.Wait()

	select {
	case <-deadCh:
	case <-time.After(1500 * time.Millisecond):
		t.Fatal("timed out waiting for onDead after killing parent process")
	}

	// 2. Watching an already-exited PID should trigger onDead promptly.
	deadNow := make(chan struct{}, 1)
	Watch(ctx, pid, func() {
		select {
		case deadNow <- struct{}{}:
		default:
		}
	})
	select {
	case <-deadNow:
	case <-time.After(1500 * time.Millisecond):
		t.Fatal("timed out waiting for onDead for already-exited PID")
	}
}
