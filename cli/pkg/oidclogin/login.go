package oidclogin

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/n0rad/go-erlog/data"
	"github.com/n0rad/go-erlog/errs"
)

const (
	scopes       = "openid profile email groups"
	loginTimeout = 5 * time.Minute
)

// APIClientID is the public client of authelia for the APIs of the apps behind an oidc-proxy (app-authelia, oidcClients.bcl-cli).
const APIClientID = "bcl-cli"

// The redirect URIs of the public clients `*-cli` of authelia: it compares them exactly.
var callbackPorts = []int{8200, 18200}

type Options struct {
	IssuerURL string
	// ClientID is a public client of authelia (app-authelia, `oidcClients`).
	ClientID string
	// Show receives the URL to open in the browser.
	Show func(authorizationURL string)
	// Prompt is the OIDC `prompt` (`login`: authelia asks the password again even with a session), none by default.
	Prompt string
}

type discovery struct {
	AuthorizationEndpoint string `json:"authorization_endpoint"`
	TokenEndpoint         string `json:"token_endpoint"`
}

// ShowInBrowser prints the URL and opens it when xdg-open exists.
func ShowInBrowser(authorizationURL string) {
	_, _ = os.Stderr.WriteString("Open in the browser if it does not open: " + authorizationURL + "\n")
	if opener, err := exec.LookPath("xdg-open"); err == nil {
		_ = exec.Command(opener, authorizationURL).Start()
	}
}

func randomToken() (string, error) {
	buffer := make([]byte, 32)
	if _, err := rand.Read(buffer); err != nil {
		return "", errs.WithE(err, "Failed to generate a random token")
	}
	return base64.RawURLEncoding.EncodeToString(buffer), nil
}

func codeChallenge(verifier string) string {
	sum := sha256.Sum256([]byte(verifier))
	return base64.RawURLEncoding.EncodeToString(sum[:])
}

func getJSON(ctx context.Context, httpClient *http.Client, target string, out any) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
	if err != nil {
		return errs.WithE(err, "Failed to create the request")
	}
	response, err := httpClient.Do(request)
	if err != nil {
		return errs.WithEF(err, data.WithField("url", target), "Request failed")
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return errs.WithF(data.WithField("url", target).WithField("status", response.StatusCode), "Unexpected response")
	}
	return json.NewDecoder(io.LimitReader(response.Body, 1<<20)).Decode(out)
}

// Login runs the authorization code flow with PKCE on the loopback and returns the id token (it carries the groups of the user).
func Login(ctx context.Context, options Options) (string, error) {
	httpClient := &http.Client{Timeout: 30 * time.Second}
	var endpoints discovery
	if err := getJSON(ctx, httpClient, strings.TrimSuffix(options.IssuerURL, "/")+"/.well-known/openid-configuration", &endpoints); err != nil {
		return "", errs.WithE(err, "Failed to discover the OIDC provider")
	}

	var listener net.Listener
	var port int
	for _, candidate := range callbackPorts {
		l, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", candidate))
		if err == nil {
			listener, port = l, candidate
			break
		}
	}
	if listener == nil {
		return "", errs.WithF(data.WithField("ports", callbackPorts), "Failed to listen on the loopback, the ports are in use")
	}
	redirectURI := fmt.Sprintf("http://127.0.0.1:%d/callback", port)

	verifier, verifierErr := randomToken()
	state, stateErr := randomToken()
	if err := firstError(verifierErr, stateErr); err != nil {
		_ = listener.Close()
		return "", err
	}

	codes := make(chan string, 1)
	failures := make(chan error, 1)
	mux := http.NewServeMux()
	mux.HandleFunc("GET /callback", func(writer http.ResponseWriter, request *http.Request) {
		query := request.URL.Query()
		switch {
		case query.Get("state") != state:
			http.Error(writer, "invalid state", http.StatusBadRequest)
		case query.Get("error") != "":
			http.Error(writer, "login failed: "+query.Get("error"), http.StatusForbidden)
			failures <- errs.WithF(data.WithField("error", query.Get("error")), "The login was refused")
		case query.Get("code") == "":
			http.Error(writer, "no code", http.StatusBadRequest)
		default:
			_, _ = writer.Write([]byte("Logged in, you can close this tab."))
			select {
			case codes <- query.Get("code"):
			default:
			}
		}
	})
	server := &http.Server{Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	go func() { _ = server.Serve(listener) }()
	defer func() { _ = server.Close() }()

	parameters := url.Values{
		"response_type":         {"code"},
		"client_id":             {options.ClientID},
		"redirect_uri":          {redirectURI},
		"scope":                 {scopes},
		"state":                 {state},
		"code_challenge":        {codeChallenge(verifier)},
		"code_challenge_method": {"S256"},
	}
	if options.Prompt != "" {
		parameters.Set("prompt", options.Prompt)
	}
	authorizationURL := endpoints.AuthorizationEndpoint + "?" + parameters.Encode()
	options.Show(authorizationURL)

	var code string
	select {
	case code = <-codes:
	case err := <-failures:
		return "", err
	case <-time.After(loginTimeout):
		return "", errs.With("Timeout waiting for the login")
	case <-ctx.Done():
		return "", errs.WithE(ctx.Err(), "Login canceled")
	}

	request, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoints.TokenEndpoint, strings.NewReader(url.Values{
		"grant_type":    {"authorization_code"},
		"code":          {code},
		"redirect_uri":  {redirectURI},
		"client_id":     {options.ClientID},
		"code_verifier": {verifier},
	}.Encode()))
	if err != nil {
		return "", errs.WithE(err, "Failed to create the token request")
	}
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	response, err := httpClient.Do(request)
	if err != nil {
		return "", errs.WithE(err, "Failed to exchange the code")
	}
	defer response.Body.Close()
	var token struct {
		IDToken string `json:"id_token"`
	}
	if err := json.NewDecoder(io.LimitReader(response.Body, 1<<20)).Decode(&token); err != nil || response.StatusCode != http.StatusOK || token.IDToken == "" {
		return "", errs.WithF(data.WithField("status", response.StatusCode), "Failed to get the id token")
	}
	return token.IDToken, nil
}

func firstError(list ...error) error {
	for _, err := range list {
		if err != nil {
			return err
		}
	}
	return nil
}
