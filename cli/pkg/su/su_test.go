package su

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
)

func TestCodeChallengeRFC7636(t *testing.T) {
	if got := codeChallenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"); got != "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM" {
		t.Fatal(got)
	}
}

func TestLoginExchangesTheCodeWithPKCE(t *testing.T) {
	var verifierChallenge, tokenVerifier string
	var provider *httptest.Server
	provider = httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case "/.well-known/openid-configuration":
			_ = json.NewEncoder(writer).Encode(discovery{AuthorizationEndpoint: provider.URL + "/authorize", TokenEndpoint: provider.URL + "/token"})
		case "/token":
			_ = request.ParseForm()
			tokenVerifier = request.PostForm.Get("code_verifier")
			if request.PostForm.Get("code") != "the-code" || request.PostForm.Get("client_id") != ClientID {
				http.Error(writer, "bad", http.StatusBadRequest)
				return
			}
			_ = json.NewEncoder(writer).Encode(map[string]string{"id_token": "the-id-token"})
		}
	}))
	defer provider.Close()

	token, err := Login(context.Background(), provider.URL, func(authorizationURL string) {
		parsed, _ := url.Parse(authorizationURL)
		query := parsed.Query()
		verifierChallenge = query.Get("code_challenge")
		callback := query.Get("redirect_uri") + "?code=the-code&state=" + url.QueryEscape(query.Get("state"))
		go func() {
			response, err := http.Get(callback)
			if err == nil {
				_ = response.Body.Close()
			}
		}()
	})
	if err != nil {
		t.Fatal(err)
	}
	if token != "the-id-token" || verifierChallenge != codeChallenge(tokenVerifier) {
		t.Fatalf("token=%q challenge=%q verifier=%q", token, verifierChallenge, tokenVerifier)
	}
}

func TestClientSendsTheBearerAndMapsErrors(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if request.Header.Get("Authorization") != "Bearer t" {
			http.Error(writer, "no", http.StatusUnauthorized)
			return
		}
		switch request.URL.Path {
		case "/api/leases/kube":
			_, _ = writer.Write([]byte(`{"app":"kube","expiresAt":"2026-12-13T20:00:00Z"}`))
		default:
			http.Error(writer, "no", http.StatusForbidden)
		}
	}))
	defer server.Close()

	client := &Client{BaseURL: server.URL, Token: "t"}
	lease, err := client.Elevate(context.Background(), "kube")
	if err != nil || lease.App != "kube" {
		t.Fatalf("%v %v", lease, err)
	}
	if _, err := client.Elevate(context.Background(), "other"); err == nil {
		t.Fatal("expected forbidden")
	}
}
