package bridge

import (
	"bytes"
	"encoding/json"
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

// playerStatus returns what a player does ("play", "pause", "stop") and what entry number index in
// its playlist is. Index "-" is the current entry. Without such an entry the metadata is empty.
func playerStatus(cli *http.Client, cfg *config.Config, mac, advIP string, index any) (mode string, meta castv2.MediaMetadata, err error) {
	var parsed struct {
		Result struct {
			Mode         string      `json:"mode"`
			Duration     lyrionValue `json:"duration"`
			CurIndex     lyrionValue `json:"playlist_cur_index"`
			PlaylistLoop []struct {
				Title      lyrionValue `json:"title"`
				Artist     lyrionValue `json:"artist"`
				Album      lyrionValue `json:"album"`
				Duration   lyrionValue `json:"duration"`
				CoverID    lyrionValue `json:"coverid"`
				ArtworkURL lyrionValue `json:"artwork_url"`
			} `json:"playlist_loop"`
		} `json:"result"`
	}
	if err := queryLyrion(cli, cfg, mac, &parsed, "status", index, 1, "tags:alKudc"); err != nil {
		return "", meta, err
	}
	if len(parsed.Result.PlaylistLoop) == 0 {
		return parsed.Result.Mode, meta, nil
	}
	tr := parsed.Result.PlaylistLoop[0]
	dur := tr.Duration.seconds()
	if dur <= 0 && (index == "-" || fmt.Sprint(index) == string(parsed.Result.CurIndex)) {
		dur = parsed.Result.Duration.seconds() // belongs to the current entry
	}
	return parsed.Result.Mode, castv2.MediaMetadata{
		Title:    string(tr.Title),
		Artist:   string(tr.Artist),
		Album:    string(tr.Album),
		CoverURL: coverURL(fmt.Sprintf("http://%s:%d", advIP, cfg.LMSHTTPPort), string(tr.ArtworkURL), string(tr.CoverID)),
		Duration: dur,
	}, nil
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
