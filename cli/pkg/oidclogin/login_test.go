package oidclogin

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"sync/atomic"
	"testing"
	"time"
)

func TestCodeChallengeRFC7636(t *testing.T) {
	if got := codeChallenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"); got != "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM" {
		t.Fatal(got)
	}
}

func fakeIDToken(expiry time.Time) string {
	payload, _ := json.Marshal(map[string]any{"exp": expiry.Unix()})
	return "header." + base64.RawURLEncoding.EncodeToString(payload) + ".signature"
}

// newProvider answers the code of the test with idToken and counts the exchanges.
func newProvider(t *testing.T, idToken string, tokenRequests *atomic.Int32, tokenVerifier *string) *httptest.Server {
	t.Helper()
	var provider *httptest.Server
	provider = httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case "/.well-known/openid-configuration":
			_ = json.NewEncoder(writer).Encode(discovery{AuthorizationEndpoint: provider.URL + "/authorize", TokenEndpoint: provider.URL + "/token"})
		case "/token":
			tokenRequests.Add(1)
			_ = request.ParseForm()
			*tokenVerifier = request.PostForm.Get("code_verifier")
			if request.PostForm.Get("code") != "the-code" || request.PostForm.Get("client_id") != "the-client" {
				http.Error(writer, "bad", http.StatusBadRequest)
				return
			}
			_ = json.NewEncoder(writer).Encode(map[string]string{"id_token": idToken})
		}
	}))
	t.Cleanup(provider.Close)
	return provider
}

func approveInTheBrowser(challenge *string) func(string) {
	return func(authorizationURL string) {
		parsed, _ := url.Parse(authorizationURL)
		query := parsed.Query()
		*challenge = query.Get("code_challenge")
		callback := query.Get("redirect_uri") + "?code=the-code&state=" + url.QueryEscape(query.Get("state"))
		go func() {
			response, err := http.Get(callback)
			if err == nil {
				_ = response.Body.Close()
			}
		}()
	}
}

func TestLoginExchangesTheCodeWithPKCE(t *testing.T) {
	var tokenRequests atomic.Int32
	var verifier, challenge string
	provider := newProvider(t, "the-id-token", &tokenRequests, &verifier)

	token, err := Login(context.Background(), Options{IssuerURL: provider.URL, ClientID: "the-client", Show: approveInTheBrowser(&challenge)})
	if err != nil {
		t.Fatal(err)
	}
	if token != "the-id-token" || challenge != codeChallenge(verifier) {
		t.Fatalf("token=%q challenge=%q verifier=%q", token, challenge, verifier)
	}
}

func TestLoginSendsThePrompt(t *testing.T) {
	for _, prompt := range []string{"", "login"} {
		var tokenRequests atomic.Int32
		var verifier, challenge, sent string
		provider := newProvider(t, "the-id-token", &tokenRequests, &verifier)
		approve := approveInTheBrowser(&challenge)
		show := func(authorizationURL string) {
			parsed, _ := url.Parse(authorizationURL)
			sent = parsed.Query().Get("prompt")
			approve(authorizationURL)
		}

		if _, err := Login(context.Background(), Options{IssuerURL: provider.URL, ClientID: "the-client", Show: show, Prompt: prompt}); err != nil {
			t.Fatal(err)
		}
		if sent != prompt {
			t.Fatalf("prompt %q sent, expected %q", sent, prompt)
		}
	}
}

func TestCachedLoginReusesTheTokenUntilItExpires(t *testing.T) {
	t.Setenv("XDG_CACHE_HOME", t.TempDir())
	var tokenRequests atomic.Int32
	var verifier, challenge string
	idToken := fakeIDToken(time.Now().Add(time.Hour))
	provider := newProvider(t, idToken, &tokenRequests, &verifier)
	options := Options{IssuerURL: provider.URL, ClientID: "the-client", Show: approveInTheBrowser(&challenge)}

	for range 2 {
		token, err := CachedLogin(context.Background(), options)
		if err != nil || token != idToken {
			t.Fatalf("token=%q err=%v", token, err)
		}
	}
	if tokenRequests.Load() != 1 {
		t.Fatalf("%d logins, expected 1", tokenRequests.Load())
	}

	file, err := cacheFile(options)
	if err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(file); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("cache file %v %v", info, err)
	}
	if err := os.WriteFile(file, []byte(fakeIDToken(time.Now().Add(-time.Hour))), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := CachedLogin(context.Background(), options); err != nil {
		t.Fatal(err)
	}
	if tokenRequests.Load() != 2 {
		t.Fatalf("%d logins, expected 2 after the expiry", tokenRequests.Load())
	}
}

func TestTokenIsValid(t *testing.T) {
	now := time.Now()
	testCases := map[string]struct {
		token    string
		expected bool
	}{
		"future":       {fakeIDToken(now.Add(time.Hour)), true},
		"about to end": {fakeIDToken(now.Add(10 * time.Second)), false},
		"past":         {fakeIDToken(now.Add(-time.Hour)), false},
		"no expiry":    {"a." + base64.RawURLEncoding.EncodeToString([]byte(`{}`)) + ".c", false},
		"not a jwt":    {"garbage", false},
		"bad payload":  {"a.%%%.c", false},
		"not json":     {fmt.Sprintf("a.%s.c", base64.RawURLEncoding.EncodeToString([]byte("x"))), false},
		"empty":        {"", false},
	}
	for name, testCase := range testCases {
		if got := tokenIsValid(testCase.token, now); got != testCase.expected {
			t.Errorf("%s: %v", name, got)
		}
	}
}
