package bridge

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"

	"trmcast/internal/castv2"
	"trmcast/internal/config"
)

// queryLyrion sends a query for the player with this MAC to Lyrion and decodes the answer into reply.
func queryLyrion(cli *http.Client, cfg *config.Config, mac string, reply any, query ...any) error {
	url := fmt.Sprintf("http://%s:%d/jsonrpc.js", cfg.LMSHost, cfg.LMSHTTPPort)
	body, _ := json.Marshal(map[string]any{
		"id":     1,
		"method": "slim.request",
		"params": []any{mac, query},
	})
	resp, err := cli.Post(url, "application/json", bytes.NewReader(body))
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	return json.NewDecoder(resp.Body).Decode(reply)
}

// lyrionValue is a field that Lyrion sends as text for some tracks and as a number for others. The
// duration, for example, is a number for a local file and "0" for a radio station.
type lyrionValue string

func (v *lyrionValue) UnmarshalJSON(data []byte) error {
	var text string
	if json.Unmarshal(data, &text) == nil {
		*v = lyrionValue(text)
		return nil
	}
	var number json.Number
	if json.Unmarshal(data, &number) == nil {
		*v = lyrionValue(number)
	}
	return nil // Anything else counts as missing, so that the rest of the answer can be used.
}

func (v lyrionValue) seconds() float64 {
	n, _ := strconv.ParseFloat(string(v), 64)
	return n
}

// playerNow is what a player in Lyrion does.
type playerNow struct {
	mode    string  // "play", "pause" or "stop"
	at      float64 // seconds into the current track
	live    bool    // true for live radio broadcasts, even if another plugin reports a track length
	pending bool    // true while an NRK live session is waiting for its first programme/song fetch
	meta    castv2.MediaMetadata
}

type liveStatus struct {
	known      bool
	live       bool
	pending    bool
	artworkURL string
}

// liveInfo asks the TrmCast Lyrion plugin whether the current remote stream is live radio,
// and fetches a safe station/programme picture (never a song cover) when it is.
func liveInfo(cli *http.Client, cfg *config.Config, mac string) liveStatus {
	var parsed struct {
		Result struct {
			Live       lyrionValue `json:"live"`
			Pending    lyrionValue `json:"pending"`
			ArtworkURL lyrionValue `json:"artwork_url"`
		} `json:"result"`
	}
	if err := queryLyrion(cli, cfg, mac, &parsed, "trmcast", "live"); err != nil {
		return liveStatus{}
	}
	if parsed.Result.Live == "" {
		return liveStatus{}
	}
	return liveStatus{
		known:      true,
		live:       parsed.Result.Live.seconds() > 0,
		pending:    parsed.Result.Pending.seconds() > 0,
		artworkURL: string(parsed.Result.ArtworkURL),
	}
}

// playerStatus returns what a player does, and what entry number index in its playlist is. Index "-" is the current entry. Without such an entry the metadata is empty.
func playerStatus(cli *http.Client, cfg *config.Config, mac, advIP string, index any) (now playerNow, err error) {
	var parsed struct {
		Result struct {
			Mode         string      `json:"mode"`
			Time         lyrionValue `json:"time"`
			Duration     lyrionValue `json:"duration"`
			CurIndex     lyrionValue `json:"playlist_cur_index"`
			PlaylistLoop []struct {
				Title      lyrionValue `json:"title"`
				Artist     lyrionValue `json:"artist"`
				Album      lyrionValue `json:"album"`
				Duration   lyrionValue `json:"duration"`
				CoverID    lyrionValue `json:"coverid"`
				ArtworkURL lyrionValue `json:"artwork_url"`
				Remote     lyrionValue `json:"remote"`
			} `json:"playlist_loop"`
		} `json:"result"`
	}
	if err := queryLyrion(cli, cfg, mac, &parsed, "status", index, 1, "tags:alKudcx"); err != nil {
		return now, err
	}
	now.mode, now.at = parsed.Result.Mode, parsed.Result.Time.seconds()
	if len(parsed.Result.PlaylistLoop) == 0 {
		return now, nil
	}
	tr := parsed.Result.PlaylistLoop[0]
	dur := tr.Duration.seconds()
	if dur <= 0 && (index == "-" || fmt.Sprint(index) == string(parsed.Result.CurIndex)) {
		dur = parsed.Result.Duration.seconds() // belongs to the current entry
	}
	server := fmt.Sprintf("http://%s:%d", advIP, cfg.LMSHTTPPort)
	now.meta = castv2.MediaMetadata{
		Title:    string(tr.Title),
		Artist:   string(tr.Artist),
		Album:    string(tr.Album),
		CoverURL: coverURL(server, string(tr.ArtworkURL), string(tr.CoverID)),
		Duration: dur,
	}
	now.live = dur <= 0
	if index == "-" && now.mode != "stop" && advIP != "" && tr.Remote.seconds() > 0 {
		if info := liveInfo(cli, cfg, mac); info.known {
			now.live = info.live
			now.pending = info.pending
			if info.live {
				now.meta.Duration = 0
				if info.artworkURL != "" {
					now.meta.CoverURL = coverURL(server, info.artworkURL, "")
				}
			}
		}
	}
	return now, nil
}

// timeOfDay asks Lyrion for the local time, in seconds since midnight.
func timeOfDay(cli *http.Client, cfg *config.Config) (float64, error) {
	var parsed struct {
		Result struct {
			Seconds lyrionValue `json:"seconds"`
		} `json:"result"`
	}
	if err := queryLyrion(cli, cfg, "", &parsed, "trmcast", "clock"); err != nil {
		return 0, err
	}
	if parsed.Result.Seconds == "" {
		return 0, errors.New("bridge: Lyrion did not tell the time")
	}
	return parsed.Result.Seconds.seconds(), nil
}

// canContinue reports whether Lyrion can send the current track again with "time +0": it can seek in
// the track, or the track has no length, like a radio station.
func canContinue(cli *http.Client, cfg *config.Config, mac string) bool {
	var parsed struct {
		Result struct {
			CanSeek  lyrionValue `json:"can_seek"`
			Duration lyrionValue `json:"duration"`
		} `json:"result"`
	}
	if err := queryLyrion(cli, cfg, mac, &parsed, "status", "-", 1); err != nil {
		return true
	}
	return parsed.Result.CanSeek.seconds() > 0 || parsed.Result.Duration.seconds() <= 0
}

// coverURL gives the address the device can fetch the cover from. Lyrion answers with a full address,
// a path on the server ("/imageproxy/...") or, for its own library, a cover ID. Remote tracks have a
// negative cover ID without a picture behind it.
func coverURL(server, artwork, coverID string) string {
	switch {
	case strings.HasPrefix(artwork, "http://"), strings.HasPrefix(artwork, "https://"):
		return artwork
	case artwork != "":
		return server + "/" + strings.TrimPrefix(artwork, "/")
	case coverID != "" && !strings.HasPrefix(coverID, "-"):
		return server + "/music/" + coverID + "/cover.jpg"
	}
	return ""
}

// alarmRings reports whether an alarm clock in Lyrion is going off on this player.
func alarmRings(cli *http.Client, cfg *config.Config, mac string) bool {
	var parsed struct {
		Result struct {
			AlarmState string `json:"alarm_state"`
		} `json:"result"`
	}
	err := queryLyrion(cli, cfg, mac, &parsed, "status", "-", 1, "alarmData:1")
	return err == nil && parsed.Result.AlarmState == "active"
}
