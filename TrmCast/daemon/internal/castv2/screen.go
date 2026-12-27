package castv2

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
)

// ErrScreenBusy means that the screen shows something else, or is switched off. It is left alone.
var ErrScreenBusy = errors.New("castv2: the screen is in use or switched off")

// ErrPlayerGone means that the screen is free, but our player on it has been closed.
var ErrPlayerGone = errors.New("castv2: the player on the screen has been closed")

// PlayerShown returns nil while the media from the last ShowPlayer is on the screen, ErrPlayerGone
// when it has been closed, and ErrScreenBusy when something else has taken over.
func (c *Client) PlayerShown(ctx context.Context) error {
	free, own, err := c.screenState(ctx)
	switch {
	case err != nil:
		return err
	case own:
		return nil
	case free:
		return ErrPlayerGone
	}
	return ErrScreenBusy
}

// ShowPlayer is a Load for a screen that shows what another player plays. It does not touch the volume,
// never interrupts anything else and never wakes a television.
func (c *Client) ShowPlayer(ctx context.Context, req LoadRequest) error {
	if err := c.PlayerShown(ctx); err != nil && !errors.Is(err, ErrPlayerGone) {
		return err
	}
	return c.Load(ctx, req)
}

// ClosePlayer closes the media app if it still shows the media from the last ShowPlayer, or is left open
// without anything to show.
func (c *Client) ClosePlayer(ctx context.Context) error {
	c.mu.Lock()
	shown := c.ownTransport != ""
	c.mu.Unlock()
	if !shown {
		return nil
	}
	free, own, err := c.screenState(ctx)
	if err != nil {
		return err
	}
	c.mu.Lock()
	sid := c.sessionID
	left := free && c.transportID == c.ownTransport
	c.ownTransport, c.ownEnded = "", true
	c.mu.Unlock()
	if (!own && !left) || sid == "" {
		return nil
	}
	_, err = c.request(ctx, DefaultReceiverID, NamespaceReceiver, map[string]any{"type": "STOP", "sessionId": sid})
	c.resetIdleTimerLocked(false)
	return err
}

// CloseLeftover closes our player when an earlier process has left it on the screen.
func (c *Client) CloseLeftover(ctx context.Context) error {
	if _, own, err := c.screenState(ctx); err != nil || !own {
		return err
	}
	return c.ClosePlayer(ctx)
}

// screenState asks what the screen shows now. free: nothing, own: our player. Neither: hands off.
func (c *Client) screenState(ctx context.Context) (free, own bool, err error) {
	if err := c.EnsureConnected(ctx); err != nil {
		return false, false, err
	}
	raw, err := c.request(ctx, DefaultReceiverID, NamespaceReceiver, map[string]any{"type": "GET_STATUS"})
	if err != nil {
		return false, false, err
	}
	var receiver struct {
		Status struct {
			IsStandBy bool `json:"isStandBy"`
		} `json:"status"`
	}
	_ = json.Unmarshal(raw, &receiver)

	c.mu.Lock()
	tid, other := c.transportID, c.otherApp
	ownTransport, ownSession := c.ownTransport, c.ownSession
	c.mu.Unlock()
	if (receiver.Status.IsStandBy && !c.SmartDisplay) || other {
		return false, false, nil
	}
	if tid == "" {
		return true, false, nil
	}

	// The media app is open. It may be playing for somebody else.
	if err := c.join(tid); err != nil {
		return false, false, err
	}
	raw, err = c.request(ctx, tid, NamespaceMedia, map[string]any{"type": "GET_STATUS"})
	if err != nil {
		return false, false, err
	}
	var media struct {
		Status []struct {
			MediaStatus
			Media struct {
				ContentID string `json:"contentId"`
			} `json:"media"`
			Extended struct {
				PlayerState string `json:"playerState"`
			} `json:"extendedStatus"`
		} `json:"status"`
	}
	_ = json.Unmarshal(raw, &media)
	for _, st := range media.Status {
		if !isSessionActiveState(st.PlayerState) && st.Extended.PlayerState != "LOADING" {
			continue // Ended, or the media could not be fetched.
		}
		if c.OwnMedia != "" && strings.HasPrefix(st.Media.ContentID, c.OwnMedia) {
			// Ours, also when an earlier process has left it or the answer to the load came too late.
			c.mu.Lock()
			c.ownTransport, c.ownSession, c.ownEnded = tid, st.MediaSessionID, false
			c.mu.Unlock()
			return false, true, nil
		}
		if tid != ownTransport || st.MediaSessionID != ownSession {
			return false, false, nil
		}
		own = true
	}
	if own {
		return false, true, nil
	}
	return true, false, nil
}
