package su

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/n0rad/go-erlog/data"
	"github.com/n0rad/go-erlog/errs"
)

// ClientID is the public client of authelia used by `bcl su` (app-authelia, oidcClients.su-cli).
const ClientID = "su-cli"

// URL is the public endpoint of app-su.
func URL(domain string) string {
	return "https://su." + domain
}

type App struct {
	ID        string     `json:"id"`
	Elevated  bool       `json:"elevated"`
	ExpiresAt *time.Time `json:"expiresAt,omitempty"`
}

type Lease struct {
	App       string    `json:"app"`
	ExpiresAt time.Time `json:"expiresAt"`
}

// Client is the API of app-su.
type Client struct {
	BaseURL string
	Token   string
	HTTP    *http.Client
}

func (client *Client) do(ctx context.Context, method string, path string, out any) error {
	httpClient := client.HTTP
	if httpClient == nil {
		httpClient = &http.Client{Timeout: 60 * time.Second}
	}
	request, err := http.NewRequestWithContext(ctx, method, strings.TrimSuffix(client.BaseURL, "/")+path, nil)
	if err != nil {
		return errs.WithE(err, "Failed to create the request")
	}
	request.Header.Set("Authorization", "Bearer "+client.Token)
	response, err := httpClient.Do(request)
	if err != nil {
		return errs.WithEF(err, data.WithField("url", request.URL.String()), "Request failed")
	}
	defer response.Body.Close()
	switch response.StatusCode {
	case http.StatusOK, http.StatusNoContent:
	case http.StatusUnauthorized:
		return errs.With("Unauthorized: app-su requires a recent login (the password is asked again), log in again or update bcl")
	case http.StatusForbidden:
		return errs.With("Forbidden: your user is not allowed to elevate to this app (needs the lldap group su_all or su_<app>)")
	case http.StatusNotFound:
		return errs.With("Unknown app")
	default:
		message, _ := io.ReadAll(io.LimitReader(response.Body, 512))
		return errs.WithF(data.WithField("status", response.StatusCode).WithField("body", strings.TrimSpace(string(message))), "su request failed")
	}
	if out == nil || response.StatusCode == http.StatusNoContent {
		return nil
	}
	return json.NewDecoder(io.LimitReader(response.Body, 1<<20)).Decode(out)
}

func (client *Client) Apps(ctx context.Context) ([]App, error) {
	var apps []App
	return apps, client.do(ctx, http.MethodGet, "/api/apps", &apps)
}

func (client *Client) Elevate(ctx context.Context, app string) (Lease, error) {
	var lease Lease
	return lease, client.do(ctx, http.MethodPut, "/api/leases/"+url.PathEscape(app), &lease)
}

func (client *Client) Drop(ctx context.Context, app string) error {
	return client.do(ctx, http.MethodDelete, "/api/leases/"+url.PathEscape(app), nil)
}
