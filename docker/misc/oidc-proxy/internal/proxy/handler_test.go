package proxy

import (
	"crypto/rand"
	"crypto/rsa"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"

	gooidc "github.com/coreos/go-oidc/v3/oidc"
	"github.com/coreos/go-oidc/v3/oidc/oidctest"
)

type fakeProvider struct {
	server     *httptest.Server
	privateKey *rsa.PrivateKey
}

func newFakeProvider(t *testing.T) *fakeProvider {
	t.Helper()
	privateKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	keys := &oidctest.Server{PublicKeys: []oidctest.PublicKey{{PublicKey: privateKey.Public(), KeyID: "test-key", Algorithm: gooidc.RS256}}}
	provider := &fakeProvider{privateKey: privateKey}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /.well-known/openid-configuration", func(writer http.ResponseWriter, _ *http.Request) {
		issuer := provider.server.URL
		_ = json.NewEncoder(writer).Encode(map[string]any{
			"issuer":                                issuer,
			"authorization_endpoint":                issuer + "/authorize",
			"token_endpoint":                        issuer + "/token",
			"jwks_uri":                              issuer + "/keys",
			"response_types_supported":              []string{"code"},
			"subject_types_supported":               []string{"public"},
			"id_token_signing_alg_values_supported": []string{"RS256"},
		})
	})
	mux.Handle("GET /keys", keys)
	provider.server = httptest.NewServer(mux)
	keys.SetIssuer(provider.server.URL)
	t.Cleanup(provider.server.Close)
	return provider
}

func (provider *fakeProvider) idToken(audience string, groups []string, expiry time.Time) string {
	claims := fmt.Sprintf(`{"iss": %q, "aud": %q, "sub": "subject-1", "preferred_username": "n0rad", "groups": %s, "iat": %d, "exp": %d}`,
		provider.server.URL, audience, mustJSON(groups), time.Now().Unix(), expiry.Unix())
	return oidctest.SignIDToken(provider.privateKey, "test-key", gooidc.RS256, claims)
}

func mustJSON(value any) string {
	encoded, err := json.Marshal(value)
	if err != nil {
		panic(err)
	}
	return string(encoded)
}

type receivedRequest struct {
	path          string
	query         string
	authorization string
	cookie        string
	userHeader    string
}

func newUpstream(t *testing.T, received *receivedRequest) *url.URL {
	t.Helper()
	upstream := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		*received = receivedRequest{
			path:          request.URL.Path,
			query:         request.URL.RawQuery,
			authorization: request.Header.Get("Authorization"),
			cookie:        request.Header.Get("Cookie"),
			userHeader:    request.Header.Get("Remote-User"),
		}
		_, _ = io.WriteString(writer, "upstream answer")
	}))
	t.Cleanup(upstream.Close)
	upstreamURL, err := url.Parse(upstream.URL)
	if err != nil {
		t.Fatal(err)
	}
	return upstreamURL
}

func doRequest(t *testing.T, handler http.Handler, authorization string) *httptest.ResponseRecorder {
	t.Helper()
	request := httptest.NewRequest(http.MethodGet, "/api/sources?page=2", nil)
	request.Header.Set("Cookie", "session=secret")
	request.Header.Set("Remote-User", "spoofed")
	if authorization != "" {
		request.Header.Set("Authorization", authorization)
	}
	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, request)
	return recorder
}

func TestValidTokenIsProxiedWithTheUpstreamCredentials(t *testing.T) {
	provider := newFakeProvider(t)
	var received receivedRequest
	config := Config{UpstreamURL: newUpstream(t, &received), UpstreamBasicUsername: "api", UpstreamBasicPassword: "api-secret", UserHeader: "Remote-User"}
	handler := NewHandler(config, NewVerifier(provider.server.URL, []string{"cli"}, []string{"app_pinchflat"}), slog.New(slog.DiscardHandler))

	recorder := doRequest(t, handler, "Bearer "+provider.idToken("cli", []string{"app_pinchflat"}, time.Now().Add(time.Hour)))

	if recorder.Code != http.StatusOK || recorder.Body.String() != "upstream answer" {
		t.Fatalf("answer %d %q", recorder.Code, recorder.Body.String())
	}
	request := httptest.NewRequest(http.MethodGet, "/", nil)
	request.SetBasicAuth("api", "api-secret")
	if received.path != "/api/sources" || received.query != "page=2" {
		t.Fatalf("upstream got %+v", received)
	}
	if received.authorization != request.Header.Get("Authorization") {
		t.Fatalf("upstream authorization %q", received.authorization)
	}
	if received.cookie != "" || received.userHeader != "n0rad" {
		t.Fatalf("upstream got %+v", received)
	}
}

func TestWithoutUpstreamCredentialsTheAuthorizationIsRemoved(t *testing.T) {
	provider := newFakeProvider(t)
	var received receivedRequest
	handler := NewHandler(Config{UpstreamURL: newUpstream(t, &received)},
		NewVerifier(provider.server.URL, []string{"cli"}, []string{"app_pinchflat"}), slog.New(slog.DiscardHandler))

	recorder := doRequest(t, handler, "bearer "+provider.idToken("cli", []string{"app_pinchflat"}, time.Now().Add(time.Hour)))

	if recorder.Code != http.StatusOK || received.authorization != "" {
		t.Fatalf("answer %d, upstream got %+v", recorder.Code, received)
	}
}

func TestRejections(t *testing.T) {
	provider := newFakeProvider(t)
	otherProvider := newFakeProvider(t)
	testCases := map[string]struct {
		authorization string
		expectedCode  int
	}{
		"no token":          {"", http.StatusUnauthorized},
		"basic credentials": {"Basic YXBpOmFwaS1zZWNyZXQ=", http.StatusUnauthorized},
		"garbage":           {"Bearer not-a-jwt", http.StatusUnauthorized},
		"expired":           {"Bearer " + provider.idToken("cli", []string{"app_pinchflat"}, time.Now().Add(-time.Hour)), http.StatusUnauthorized},
		"other audience":    {"Bearer " + provider.idToken("other", []string{"app_pinchflat"}, time.Now().Add(time.Hour)), http.StatusUnauthorized},
		"other signer":      {"Bearer " + otherProvider.idToken("cli", []string{"app_pinchflat"}, time.Now().Add(time.Hour)), http.StatusUnauthorized},
		"other group":       {"Bearer " + provider.idToken("cli", []string{"app_other"}, time.Now().Add(time.Hour)), http.StatusForbidden},
		"no group":          {"Bearer " + provider.idToken("cli", nil, time.Now().Add(time.Hour)), http.StatusForbidden},
	}
	for name, testCase := range testCases {
		t.Run(name, func(t *testing.T) {
			var received receivedRequest
			handler := NewHandler(Config{UpstreamURL: newUpstream(t, &received)},
				NewVerifier(provider.server.URL, []string{"cli"}, []string{"app_pinchflat"}), slog.New(slog.DiscardHandler))

			recorder := doRequest(t, handler, testCase.authorization)

			if recorder.Code != testCase.expectedCode || received.path != "" {
				t.Fatalf("answer %d, upstream got %+v", recorder.Code, received)
			}
		})
	}
}

func TestUnreachableProviderIsUnavailableAndRetried(t *testing.T) {
	provider := newFakeProvider(t)
	token := provider.idToken("cli", []string{"app_pinchflat"}, time.Now().Add(time.Hour))
	issuerURL := provider.server.URL
	provider.server.Close()
	var received receivedRequest
	handler := NewHandler(Config{UpstreamURL: newUpstream(t, &received)},
		NewVerifier(issuerURL, []string{"cli"}, []string{"app_pinchflat"}), slog.New(slog.DiscardHandler))

	recorder := doRequest(t, handler, "Bearer "+token)

	if recorder.Code != http.StatusServiceUnavailable {
		t.Fatalf("answer %d", recorder.Code)
	}
}

func TestHealthzNeedsNoToken(t *testing.T) {
	handler := NewHandler(Config{UpstreamURL: &url.URL{Scheme: "http", Host: "127.0.0.1:1"}},
		NewVerifier("http://127.0.0.1:1", []string{"cli"}, []string{"app_pinchflat"}), slog.New(slog.DiscardHandler))

	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, "/healthz", nil))

	if recorder.Code != http.StatusOK {
		t.Fatalf("answer %d", recorder.Code)
	}
}
