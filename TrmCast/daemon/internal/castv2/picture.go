package castv2

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
)

// ErrScreenBusy means that the screen shows something else, or is switched off. It is left alone.
var ErrScreenBusy = errors.New("castv2: the screen is in use or switched off")

// ErrPictureGone means that the screen is free, but the picture has been closed.
var ErrPictureGone = errors.New("castv2: the picture has been closed")

// PictureShown returns nil while the picture from the last ShowPicture is on the screen,
// ErrPictureGone when it has been closed, and ErrScreenBusy when something else has taken over.
func (c *Client) PictureShown(ctx context.Context) error {
	free, own, err := c.screenState(ctx)
	switch {
	case err != nil:
		return err
	case own:
		return nil
	case free:
		return ErrPictureGone
	}
	return ErrScreenBusy
}

// ShowPicture puts a picture on the screen without touching the volume. It never interrupts anything
// else, never wakes a television, and only replaces a picture that was put there by this client.
func (c *Client) ShowPicture(ctx context.Context, url, title string) error {
	free, own, err := c.screenState(ctx)
	if err != nil {
		return err
	}
	if !free && !own {
		return ErrScreenBusy
	}
	tid, err := c.EnsureMediaApp(ctx)
	if err != nil {
		return err
	}
	raw, err := c.request(ctx, tid, NamespaceMedia, map[string]any{
		"type":     "LOAD",
		"autoplay": true,
		"media": map[string]any{
			"contentId":   url,
			"contentType": "image/jpeg",
			"streamType":  "NONE",
			"metadata":    map[string]any{"metadataType": 4, "title": title}, // PhotoMediaMetadata
		},
	})
	if err != nil {
		return err
	}
	var reply struct {
		Type   string        `json:"type"`
		Status []MediaStatus `json:"status"`
	}
	_ = json.Unmarshal(raw, &reply)
	if reply.Type != "MEDIA_STATUS" {
		return fmt.Errorf("%w (%s)", ErrLoadFailed, reply.Type)
	}
	c.mu.Lock()
	c.pictureTransport = tid
	c.pictureSession = 0
	if len(reply.Status) > 0 {
		c.pictureSession = reply.Status[0].MediaSessionID
	}
	c.mu.Unlock()
	c.resetIdleTimerLocked(false)
	return nil
}

// ClearPicture closes the media app if it still shows the picture from the last ShowPicture, or is
// left open without anything to show.
func (c *Client) ClearPicture(ctx context.Context) error {
	c.mu.Lock()
	shown := c.pictureTransport != ""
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
	left := free && c.transportID == c.pictureTransport
	c.pictureTransport, c.pictureSession = "", 0
	c.mu.Unlock()
	if (!own && !left) || sid == "" {
		return nil
	}
	_, err = c.request(ctx, DefaultReceiverID, NamespaceReceiver, map[string]any{"type": "STOP", "sessionId": sid})
	return err
}

// screenState asks what the screen shows now. free: nothing, own: our picture. Neither: hands off.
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
	ownTransport, ownSession := c.pictureTransport, c.pictureSession
	c.mu.Unlock()
	if receiver.Status.IsStandBy || other {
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
			Extended struct {
				PlayerState string `json:"playerState"`
			} `json:"extendedStatus"`
		} `json:"status"`
	}
	_ = json.Unmarshal(raw, &media)
	for _, st := range media.Status {
		if !isSessionActiveState(st.PlayerState) && st.Extended.PlayerState != "LOADING" {
			continue // Ended, or the picture could not be fetched.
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
