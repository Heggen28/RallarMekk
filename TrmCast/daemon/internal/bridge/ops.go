package bridge

import (
	"context"
	"sync"
)

type opKind int

const (
	opStart opKind = iota
	opStop
	opTransport // pause and unpause
)

type castOp struct {
	kind opKind
	run  func(ctx context.Context)
	done func() // called once when the command has run or has been dropped, may be nil
}

func (op castOp) finish() {
	if op.done != nil {
		op.done()
	}
}

// opQueue runs the commands for one Chromecast strictly in the order Lyrion sent them, one at a
// time. A newer command cancels the wait of an older one that no longer matters, so a slow or
// silent device cannot block the player:
//
//   - start and stop replace everything before them
//   - pause and unpause replace an earlier pause or unpause, but wait for a start
type opQueue struct {
	mu      sync.Mutex
	queue   []castOp
	wake    chan struct{}
	running opKind
	cancel  context.CancelFunc // cancels the running command, nil when idle
}

func newOpQueue() *opQueue {
	return &opQueue{wake: make(chan struct{}, 1)}
}

// add never calls done directly, so it is safe to call while holding a lock that done needs.
func (q *opQueue) add(kind opKind, run func(ctx context.Context), done func()) {
	q.mu.Lock()
	var kept, dropped []castOp
	for _, op := range q.queue {
		if kind == opTransport && op.kind != opTransport {
			kept = append(kept, op)
		} else {
			dropped = append(dropped, op)
		}
	}
	q.queue = kept
	if len(dropped) > 0 {
		go func() {
			for _, op := range dropped {
				op.finish()
			}
		}()
	}
	if q.cancel != nil && (kind != opTransport || q.running == opTransport) {
		q.cancel()
	}
	q.queue = append(q.queue, castOp{kind, run, done})
	q.mu.Unlock()
	select {
	case q.wake <- struct{}{}:
	default:
	}
}

func (q *opQueue) run(ctx context.Context) {
	for {
		q.mu.Lock()
		if len(q.queue) == 0 {
			q.mu.Unlock()
			select {
			case <-ctx.Done():
				return
			case <-q.wake:
			}
			continue
		}
		op := q.queue[0]
		q.queue = q.queue[1:]
		opCtx, cancel := context.WithCancel(ctx)
		q.running = op.kind
		q.cancel = cancel
		q.mu.Unlock()

		op.run(opCtx)
		op.finish()

		q.mu.Lock()
		q.cancel = nil
		q.mu.Unlock()
		cancel()
		if ctx.Err() != nil {
			return
		}
	}
}
