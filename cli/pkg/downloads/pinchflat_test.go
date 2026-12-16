package downloads

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestNewPinchflatRefusesClearText(t *testing.T) {
	_, err := NewPinchflat("http://pinchflat.example.com", "u", "p")
	assert.Error(t, err)

	for _, ok := range []string{"https://pinchflat.example.com", "http://127.0.0.1:8945", "http://localhost:8945"} {
		_, err := NewPinchflat(ok, "u", "p")
		assert.NoError(t, err, ok)
	}
}

func TestPinchflatClient(t *testing.T) {
	var created map[string]map[string]any
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		user, pass, _ := r.BasicAuth()
		if user != "u" || pass != "p" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/media_profiles":
			_, _ = w.Write([]byte(`{"data":[{"id":1,"name":"Music"},{"id":2,"name":"Videos"}]}`))
		case r.Method == http.MethodGet && r.URL.Path == "/api/sources":
			_, _ = w.Write([]byte(`{"data":[{"id":7,"custom_name":"x","original_url":"https://www.youtube.com/@x/"}]}`))
		case r.Method == http.MethodPost && r.URL.Path == "/api/sources":
			_ = json.NewDecoder(r.Body).Decode(&created)
			w.WriteHeader(http.StatusCreated)
			_, _ = w.Write([]byte(`{"data":{"id":8,"original_url":"https://www.youtube.com/@y"}}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer server.Close()
	ctx := context.Background()

	bad := &Pinchflat{BaseURL: server.URL, Username: "u", Password: "bad", HTTP: server.Client()}
	_, err := bad.Profiles(ctx)
	assert.Error(t, err)

	client := &Pinchflat{BaseURL: server.URL, Username: "u", Password: "p", HTTP: server.Client()}
	profiles, err := client.Profiles(ctx)
	require.NoError(t, err)
	profile, err := FindProfile(profiles, "Videos")
	require.NoError(t, err)
	assert.Equal(t, 2, profile.ID)
	profile, err = FindProfile(profiles, "1")
	require.NoError(t, err)
	assert.Equal(t, "Music", profile.Name)
	_, err = FindProfile(profiles, "nope")
	assert.Error(t, err)

	sources, err := client.Sources(ctx)
	require.NoError(t, err)
	_, found := FindSource(sources, "https://www.youtube.com/@x")
	assert.True(t, found)
	_, found = FindSource(sources, "https://www.youtube.com/@y")
	assert.False(t, found)

	source, err := client.CreateSource(ctx, "https://www.youtube.com/@y", 2)
	require.NoError(t, err)
	assert.Equal(t, 8, source.ID)
	assert.Equal(t, "https://www.youtube.com/@y", created["source"]["original_url"])
	assert.EqualValues(t, 2, created["source"]["media_profile_id"])
}
