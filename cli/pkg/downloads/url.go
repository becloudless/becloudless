package downloads

import (
	"net/url"
	"strings"

	"github.com/n0rad/go-erlog/data"
	"github.com/n0rad/go-erlog/errs"
)

// playlistParams are the parameters of a video URL that tie it to a playlist or a radio.
var playlistParams = []string{"list", "index", "start_radio", "pp"}

// CleanURL removes the playlist of a YouTube video URL (`watch?v=ID&list=PL...` is the video, not its playlist), so that Pinchflat does not
// index the whole playlist. keepPlaylist leaves the URL as it is. A playlist URL with no video is refused unless keepPlaylist is set.
// Channel URLs, and every URL that is not a YouTube one, are returned unchanged.
func CleanURL(raw string, keepPlaylist bool) (string, error) {
	raw = strings.TrimSpace(raw)
	parsed, err := url.Parse(raw)
	if err != nil {
		return "", errs.WithEF(err, data.WithField("url", raw), "Not a valid URL")
	}
	if parsed.Host == "" {
		return "", errs.WithF(data.WithField("url", raw), "Not a valid URL")
	}
	if keepPlaylist {
		return raw, nil
	}

	host := strings.TrimPrefix(strings.ToLower(parsed.Hostname()), "www.")
	query := parsed.Query()
	hasPlaylist := false
	for _, param := range playlistParams {
		if query.Has(param) {
			hasPlaylist = true
		}
	}
	if !hasPlaylist {
		return raw, nil
	}

	switch host {
	case "youtube.com", "m.youtube.com", "music.youtube.com":
		if parsed.Path != "/watch" || query.Get("v") == "" {
			return "", errs.WithF(data.WithField("url", raw), "The URL is a playlist, use --playlist to follow it")
		}
	case "youtu.be":
		if strings.Trim(parsed.Path, "/") == "" {
			return "", errs.WithF(data.WithField("url", raw), "The URL has no video")
		}
	default:
		return raw, nil
	}

	for _, param := range playlistParams {
		query.Del(param)
	}
	parsed.RawQuery = query.Encode()
	return parsed.String(), nil
}
