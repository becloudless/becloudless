package oidc

import (
	"crypto/rand"
	"crypto/rsa"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	gooidc "github.com/coreos/go-oidc/v3/oidc"
	"github.com/coreos/go-oidc/v3/oidc/oidctest"
)

type fakeProvider struct {
	server           *httptest.Server
	idTokenNonce     string
	idTokenAudience  string
	idTokenSubject   string
	userinfoSubject  string
	userinfoUsername string
	authTime         int64
	privateKey       *rsa.PrivateKey
	discoveryFailure atomic.Bool
}

func newFakeProvider(t *testing.T) *fakeProvider {
	t.Helper()
	privateKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	keys := &oidctest.Server{PublicKeys: []oidctest.PublicKey{{PublicKey: privateKey.Public(), KeyID: "test-key", Algorithm: gooidc.RS256}}}
	provider := &fakeProvider{
		idTokenNonce:     "expected-nonce",
		idTokenAudience:  "su-client",
		idTokenSubject:   "subject-1",
		userinfoSubject:  "subject-1",
		userinfoUsername: "N0Rad",
		authTime:         time.Now().Unix(),
		privateKey:       privateKey,
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /.well-known/openid-configuration", func(writer http.ResponseWriter, _ *http.Request) {
		if provider.discoveryFailure.Load() {
			http.Error(writer, "not ready", http.StatusServiceUnavailable)
			return
		}
		issuer := provider.server.URL
		_ = json.NewEncoder(writer).Encode(map[string]any{
			"issuer":                                issuer,
			"authorization_endpoint":                issuer + "/authorize",
			"token_endpoint":                        issuer + "/token",
			"userinfo_endpoint":                     issuer + "/userinfo",
			"jwks_uri":                              issuer + "/keys",
			"response_types_supported":              []string{"code"},
			"subject_types_supported":               []string{"public"},
			"id_token_signing_alg_values_supported": []string{"RS256"},
		})
	})
	mux.Handle("GET /keys", keys)
	mux.HandleFunc("POST /token", func(writer http.ResponseWriter, request *http.Request) {
		clientID, clientSecret, hasBasicAuth := request.BasicAuth()
		clientID, _ = url.QueryUnescape(clientID)
		clientSecret, _ = url.QueryUnescape(clientSecret)
		if !hasBasicAuth || clientID != "su-client" || clientSecret != "su-secret" ||
			request.FormValue("grant_type") != "authorization_code" || request.FormValue("code") != "good-code" ||
			request.FormValue("redirect_uri") != "https://su.example.com/callback" {
			http.Error(writer, `{"error": "invalid_grant"}`, http.StatusBadRequest)
			return
		}
		claims := fmt.Sprintf(`{"iss": %q, "aud": %q, "sub": %q, "nonce": %q, "iat": %d, "exp": %d, "auth_time": %d}`,
			provider.server.URL, provider.idTokenAudience, provider.idTokenSubject, provider.idTokenNonce,
			time.Now().Unix(), time.Now().Add(time.Hour).Unix(), provider.authTime)
		writer.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(writer).Encode(map[string]any{
			"access_token": "access-token",
			"token_type":   "Bearer",
			"id_token":     oidctest.SignIDToken(privateKey, "test-key", gooidc.RS256, claims),
		})
	})
	mux.HandleFunc("GET /userinfo", func(writer http.ResponseWriter, request *http.Request) {
		if request.Header.Get("Authorization") != "Bearer access-token" {
			http.Error(writer, "unauthorized", http.StatusUnauthorized)
			return
		}
		_ = json.NewEncoder(writer).Encode(map[string]any{
			"sub":                provider.userinfoSubject,
			"preferred_username": provider.userinfoUsername,
			"groups":             []string{"app_paperless", "su_all"},
		})
	})
	provider.server = httptest.NewServer(mux)
	keys.SetIssuer(provider.server.URL)
	t.Cleanup(provider.server.Close)
	return provider
}

func (provider *fakeProvider) client() *Client {
	return NewClient(Config{IssuerURL: provider.server.URL, ClientID: "su-client", ClientSecret: "su-secret", RedirectURL: "https://su.example.com/callback", CLIClientID: "su-cli"})
}

// cliToken is an id_token of the public client of `bcl su`, logged in at authTime.
func (provider *fakeProvider) cliToken(authTime time.Time) string {
	claims := fmt.Sprintf(`{"iss": %q, "aud": "su-cli", "sub": "subject-1", "iat": %d, "exp": %d, "auth_time": %d, "preferred_username": "n0rad", "groups": ["su_all"]}`,
		provider.server.URL, time.Now().Unix(), time.Now().Add(time.Hour).Unix(), authTime.Unix())
	return oidctest.SignIDToken(provider.privateKey, "test-key", gooidc.RS256, claims)
}

func TestAuthenticateReturnsTheUserAndItsGroups(t *testing.T) {
	provider := newFakeProvider(t)

	identity, err := provider.client().Authenticate(t.Context(), "good-code", "expected-nonce", time.Now().Add(-time.Minute))
	if err != nil {
		t.Fatal(err)
	}

	if identity.UserID != "n0rad" || strings.Join(identity.Groups, ",") != "app_paperless,su_all" {
		t.Fatalf("identity %+v", identity)
	}
}

func TestAuthenticateRejections(t *testing.T) {
	testCases := map[string]struct {
		code     string
		nonce    string
		mutate   func(*fakeProvider)
		expected string
	}{
		"bad code":                {"bad-code", "expected-nonce", func(*fakeProvider) {}, "exchange code"},
		"nonce mismatch":          {"good-code", "other-nonce", func(*fakeProvider) {}, "nonce"},
		"audience of another app": {"good-code", "expected-nonce", func(provider *fakeProvider) { provider.idTokenAudience = "other" }, "verify id_token"},
		"userinfo of another sub": {"good-code", "expected-nonce", func(provider *fakeProvider) { provider.userinfoSubject = "someone-else" }, "subject"},
		"no username":             {"good-code", "expected-nonce", func(provider *fakeProvider) { provider.userinfoUsername = "" }, "preferred_username"},
		"login before su login": {"good-code", "expected-nonce", func(provider *fakeProvider) {
			provider.authTime = time.Now().Add(-time.Minute - AuthTimeSkew).Unix()
		}, "too old"},
		"no auth_time": {"good-code", "expected-nonce", func(provider *fakeProvider) { provider.authTime = 0 }, "auth_time"},
	}
	for name, testCase := range testCases {
		t.Run(name, func(t *testing.T) {
			provider := newFakeProvider(t)
			testCase.mutate(provider)

			_, err := provider.client().Authenticate(t.Context(), testCase.code, testCase.nonce, time.Now().Add(-time.Minute))

			if err == nil || !strings.Contains(err.Error(), testCase.expected) {
				t.Fatalf("error %v, expected one with %q", err, testCase.expected)
			}
		})
	}
}

func TestAuthorizationURL(t *testing.T) {
	provider := newFakeProvider(t)

	authorizationURL, err := provider.client().AuthorizationURL(t.Context(), "the-state", "the-nonce")
	if err != nil {
		t.Fatal(err)
	}

	parsed, _ := url.Parse(authorizationURL)
	query := parsed.Query()
	if !strings.HasPrefix(authorizationURL, provider.server.URL+"/authorize?") ||
		query.Get("client_id") != "su-client" || query.Get("state") != "the-state" || query.Get("nonce") != "the-nonce" ||
		query.Get("response_type") != "code" || query.Get("redirect_uri") != "https://su.example.com/callback" ||
		!strings.Contains(" "+query.Get("scope")+" ", " groups ") || !strings.Contains(" "+query.Get("scope")+" ", " openid ") ||
		query.Get("prompt") != "login" {
		t.Fatalf("authorization url %s", authorizationURL)
	}
}

func TestDiscoveryIsRetriedLazily(t *testing.T) {
	provider := newFakeProvider(t)
	provider.discoveryFailure.Store(true)
	client := provider.client()

	if _, err := client.AuthorizationURL(t.Context(), "s", "n"); err == nil {
		t.Fatal("discovery failure ignored")
	}
	provider.discoveryFailure.Store(false)
	if _, err := client.AuthorizationURL(t.Context(), "s", "n"); err != nil {
		t.Fatalf("discovery must be retried once the provider is back: %v", err)
	}
}

func TestVerifyTokenRequiresARecentLogin(t *testing.T) {
	provider := newFakeProvider(t)
	client := provider.client()

	identity, err := client.VerifyToken(t.Context(), provider.cliToken(time.Now().Add(-time.Minute)))
	if err != nil || identity.UserID != "n0rad" {
		t.Fatalf("recent login rejected: %v %+v", err, identity)
	}
	if _, err := client.VerifyToken(t.Context(), provider.cliToken(time.Now().Add(-MaxAuthAge-AuthTimeSkew-time.Second))); err == nil || !strings.Contains(err.Error(), "too old") {
		t.Fatalf("old login accepted: %v", err)
	}
}
