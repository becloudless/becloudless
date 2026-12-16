package su

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
)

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
