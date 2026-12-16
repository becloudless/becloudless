package downloads

import (
	"testing"

	"github.com/stretchr/testify/assert"
)

func TestCleanURL(t *testing.T) {
	tests := []struct {
		name     string
		url      string
		playlist bool
		want     string
		wantErr  bool
	}{
		{name: "video in playlist", url: "https://www.youtube.com/watch?v=abc&list=PL1&index=3", want: "https://www.youtube.com/watch?v=abc"},
		{name: "video in radio", url: "https://www.youtube.com/watch?v=abc&list=RDabc&start_radio=1", want: "https://www.youtube.com/watch?v=abc"},
		{name: "short link", url: "https://youtu.be/abc?list=PL1", want: "https://youtu.be/abc"},
		{name: "keeps the other parameters", url: "https://www.youtube.com/watch?v=abc&t=30&list=PL1", want: "https://www.youtube.com/watch?t=30&v=abc"},
		{name: "plain video", url: "https://www.youtube.com/watch?v=abc", want: "https://www.youtube.com/watch?v=abc"},
		{name: "channel", url: "https://www.youtube.com/@name", want: "https://www.youtube.com/@name"},
		{name: "playlist refused", url: "https://www.youtube.com/playlist?list=PL1", wantErr: true},
		{name: "playlist kept", url: "https://www.youtube.com/playlist?list=PL1", playlist: true, want: "https://www.youtube.com/playlist?list=PL1"},
		{name: "playlist of a video kept", url: "https://www.youtube.com/watch?v=abc&list=PL1", playlist: true, want: "https://www.youtube.com/watch?v=abc&list=PL1"},
		{name: "other site", url: "https://example.com/watch?v=abc&list=PL1", want: "https://example.com/watch?v=abc&list=PL1"},
		{name: "not a url", url: "nope", wantErr: true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := CleanURL(tt.url, tt.playlist)
			if tt.wantErr {
				assert.Error(t, err)
				return
			}
			assert.NoError(t, err)
			assert.Equal(t, tt.want, got)
		})
	}
}
