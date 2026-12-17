package downloads

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/n0rad/go-erlog/data"
	"github.com/n0rad/go-erlog/errs"
)

// ClientID is the public client of authelia used by `bcl dl` (app-authelia, oidcClients.pinchflat-cli).
const ClientID = "pinchflat-cli"

// URL is the public endpoint of Pinchflat.
func URL(domain string) string {
	return "https://pinchflat." + domain
}

// Pinchflat is a client of the management API of Pinchflat-NGX (`/api`) behind the oidc-proxy, which wants the id token of authelia.
type Pinchflat struct {
	BaseURL string
	Token   string
	HTTP    *http.Client
}

type Profile struct {
	ID   int    `json:"id"`
	Name string `json:"name"`
}

type Source struct {
	ID             int    `json:"id"`
	CustomName     string `json:"custom_name"`
	CollectionName string `json:"collection_name"`
	CollectionType string `json:"collection_type"`
	OriginalURL    string `json:"original_url"`
}

// DisplayName is empty when Pinchflat did not fetch the metadata of the source yet.
func (s Source) DisplayName() string {
	if s.CustomName != "" {
		return s.CustomName
	}
	return s.CollectionName
}

// NewPinchflat refuses a plain http URL that is not the loopback: the token would travel in clear.
func NewPinchflat(baseURL, token string) (*Pinchflat, error) {
	parsed, err := url.Parse(baseURL)
	if err != nil {
		return nil, errs.WithEF(err, data.WithField("url", baseURL), "Invalid Pinchflat URL")
	}
	if parsed.Host == "" {
		return nil, errs.WithF(data.WithField("url", baseURL), "Invalid Pinchflat URL")
	}
	if parsed.Scheme != "https" {
		ip := net.ParseIP(parsed.Hostname())
		if parsed.Scheme != "http" || (parsed.Hostname() != "localhost" && (ip == nil || !ip.IsLoopback())) {
			return nil, errs.WithF(data.WithField("url", baseURL), "The token is sent only over https or to the loopback")
		}
	}
	return &Pinchflat{
		BaseURL: strings.TrimRight(baseURL, "/"),
		Token:   token,
		HTTP:    &http.Client{Timeout: 5 * time.Minute},
	}, nil
}

func (p *Pinchflat) do(ctx context.Context, method, path string, body any, out any) error {
	var reader io.Reader
	if body != nil {
		payload, err := json.Marshal(body)
		if err != nil {
			return errs.WithE(err, "Failed to encode the request")
		}
		reader = bytes.NewReader(payload)
	}
	request, err := http.NewRequestWithContext(ctx, method, p.BaseURL+path, reader)
	if err != nil {
		return errs.WithE(err, "Failed to build the request")
	}
	request.Header.Set("Authorization", "Bearer "+p.Token)
	request.Header.Set("Accept", "application/json")
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}

	response, err := p.HTTP.Do(request)
	if err != nil {
		return errs.WithEF(err, data.WithField("path", path), "Pinchflat request failed")
	}
	defer response.Body.Close()
	content, err := io.ReadAll(io.LimitReader(response.Body, 8<<20))
	if err != nil {
		return errs.WithEF(err, data.WithField("path", path), "Failed to read the Pinchflat response")
	}
	if response.StatusCode == http.StatusUnauthorized {
		return errs.WithF(data.WithField("path", path), "Pinchflat rejected the login (expired or not for this client)")
	}
	if response.StatusCode == http.StatusForbidden {
		return errs.WithF(data.WithField("path", path), "Your user is not allowed to use the Pinchflat API (lldap group app_pinchflat)")
	}
	if response.StatusCode < 200 || response.StatusCode > 299 {
		return errs.WithF(data.WithField("path", path).WithField("status", response.StatusCode).WithField("body", string(content)), "Pinchflat answered with an error")
	}
	if out == nil {
		return nil
	}
	if err := json.Unmarshal(content, out); err != nil {
		return errs.WithEF(err, data.WithField("path", path).WithField("body", string(content)), "Failed to decode the Pinchflat response")
	}
	return nil
}

func (p *Pinchflat) Profiles(ctx context.Context) ([]Profile, error) {
	var response struct {
		Data []Profile `json:"data"`
	}
	if err := p.do(ctx, http.MethodGet, "/api/media_profiles", nil, &response); err != nil {
		return nil, err
	}
	return response.Data, nil
}

func (p *Pinchflat) Sources(ctx context.Context) ([]Source, error) {
	var response struct {
		Data []Source `json:"data"`
	}
	if err := p.do(ctx, http.MethodGet, "/api/sources", nil, &response); err != nil {
		return nil, err
	}
	return response.Data, nil
}

func (p *Pinchflat) CreateSource(ctx context.Context, originalURL string, profileID int) (Source, error) {
	request := map[string]any{"source": map[string]any{"original_url": originalURL, "media_profile_id": profileID}}
	var raw json.RawMessage
	if err := p.do(ctx, http.MethodPost, "/api/sources", request, &raw); err != nil {
		return Source{}, err
	}
	// the source is under `data` in the other responses of the API
	var wrapped struct {
		Data Source `json:"data"`
	}
	if err := json.Unmarshal(raw, &wrapped); err == nil && wrapped.Data.ID != 0 {
		return wrapped.Data, nil
	}
	var source Source
	if err := json.Unmarshal(raw, &source); err != nil {
		return Source{}, errs.WithEF(err, data.WithField("body", string(raw)), "Failed to decode the created source")
	}
	return source, nil
}

// FindProfile resolves a profile by id or by exact name.
func FindProfile(profiles []Profile, ref string) (Profile, error) {
	if id, err := strconv.Atoi(ref); err == nil {
		for _, profile := range profiles {
			if profile.ID == id {
				return profile, nil
			}
		}
	}
	var found []Profile
	for _, profile := range profiles {
		if profile.Name == ref {
			found = append(found, profile)
		}
	}
	switch len(found) {
	case 1:
		return found[0], nil
	case 0:
		names := make([]string, 0, len(profiles))
		for _, profile := range profiles {
			names = append(names, profile.Name)
		}
		return Profile{}, errs.WithF(data.WithField("profile", ref).WithField("available", strings.Join(names, ", ")), "Media profile not found")
	default:
		return Profile{}, errs.WithF(data.WithField("profile", ref), "Several media profiles have this name, use its id")
	}
}

// FindSource returns the source that already has this URL.
func FindSource(sources []Source, originalURL string) (Source, bool) {
	for _, source := range sources {
		if strings.TrimRight(source.OriginalURL, "/") == strings.TrimRight(originalURL, "/") {
			return source, true
		}
	}
	return Source{}, false
}
