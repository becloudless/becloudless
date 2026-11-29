package lldap

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type fakeLldap struct {
	server         *httptest.Server
	loginCount     atomic.Int32
	rejectNextCall atomic.Bool
	lastQuery      string
	lastVariables  map[string]any
	graphqlReply   string
}

func newFakeLldap(t *testing.T) *fakeLldap {
	t.Helper()
	fake := &fakeLldap{graphqlReply: `{"data": {}}`}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /auth/simple/login", func(writer http.ResponseWriter, request *http.Request) {
		var credentials map[string]string
		_ = json.NewDecoder(request.Body).Decode(&credentials)
		if credentials["username"] != "su" || credentials["password"] != "secret" {
			http.Error(writer, "bad credentials", http.StatusUnauthorized)
			return
		}
		token := "token-" + string(rune('0'+fake.loginCount.Add(1)))
		_ = json.NewEncoder(writer).Encode(map[string]string{"token": token})
	})
	mux.HandleFunc("POST /api/graphql", func(writer http.ResponseWriter, request *http.Request) {
		if !strings.HasPrefix(request.Header.Get("Authorization"), "Bearer token-") || fake.rejectNextCall.CompareAndSwap(true, false) {
			http.Error(writer, "Unauthorized", http.StatusUnauthorized)
			return
		}
		body, _ := io.ReadAll(request.Body)
		var parsed struct {
			Query     string         `json:"query"`
			Variables map[string]any `json:"variables"`
		}
		_ = json.Unmarshal(body, &parsed)
		fake.lastQuery, fake.lastVariables = parsed.Query, parsed.Variables
		_, _ = io.WriteString(writer, fake.graphqlReply)
	})
	fake.server = httptest.NewServer(mux)
	t.Cleanup(fake.server.Close)
	return fake
}

func TestSnapshotParsesGroupsUsersAndLeases(t *testing.T) {
	fake := newFakeLldap(t)
	fake.graphqlReply = `{"data": {
		"groups": [
			{"id": 4, "displayName": "adm_paperless", "users": [{"id": "N0rad"}]},
			{"id": 5, "displayName": "adm_forgejo", "users": []}
		],
		"users": [
			{"id": "n0rad", "attributes": [{"name": "email", "value": ["a@example.com"]}, {"name": "suleases", "value": ["paperless=2026-11-29T13:00:00Z", "forgejo=2026-11-29T13:30:00Z"]}]},
			{"id": "bob", "attributes": [{"name": "email", "value": ["b@example.com"]}]}
		]
	}}`
	client := NewClient(fake.server.URL+"/", "su", "secret")

	snapshot, err := client.Snapshot(t.Context())
	if err != nil {
		t.Fatal(err)
	}

	paperless := snapshot.Groups["adm_paperless"]
	if paperless.ID != 4 || !paperless.MemberIDs["n0rad"] || len(paperless.MemberIDs) != 1 {
		t.Fatalf("group %+v", paperless)
	}
	if !slices.Equal(snapshot.UserLeases["n0rad"], []string{"paperless=2026-11-29T13:00:00Z", "forgejo=2026-11-29T13:30:00Z"}) {
		t.Fatalf("leases %v", snapshot.UserLeases["n0rad"])
	}
	if leases, exists := snapshot.UserLeases["bob"]; !exists || len(leases) != 0 {
		t.Fatalf("a user without lease must exist with no values: %v %v", leases, exists)
	}
}

func TestSetUserLeasesInsertsTheWholeList(t *testing.T) {
	fake := newFakeLldap(t)
	client := NewClient(fake.server.URL, "su", "secret")

	if err := client.SetUserLeases(t.Context(), "n0rad", []string{"paperless=2026-11-29T13:00:00Z"}); err != nil {
		t.Fatal(err)
	}

	user := fake.lastVariables["user"].(map[string]any)
	attributes := user["insertAttributes"].([]any)[0].(map[string]any)
	if user["id"] != "n0rad" || attributes["name"] != "suleases" || attributes["value"].([]any)[0] != "paperless=2026-11-29T13:00:00Z" {
		t.Fatalf("variables %v", fake.lastVariables)
	}
	if _, hasRemoval := user["removeAttributes"]; hasRemoval {
		t.Fatalf("variables %v", fake.lastVariables)
	}
}

func TestSetUserLeasesRemovesTheAttributeWhenEmpty(t *testing.T) {
	fake := newFakeLldap(t)
	client := NewClient(fake.server.URL, "su", "secret")

	if err := client.SetUserLeases(t.Context(), "n0rad", nil); err != nil {
		t.Fatal(err)
	}

	user := fake.lastVariables["user"].(map[string]any)
	if user["removeAttributes"].([]any)[0] != "suleases" {
		t.Fatalf("variables %v", fake.lastVariables)
	}
	if _, hasInsertion := user["insertAttributes"]; hasInsertion {
		t.Fatalf("variables %v", fake.lastVariables)
	}
}

func TestGroupMutationsSendIdentifiers(t *testing.T) {
	fake := newFakeLldap(t)
	client := NewClient(fake.server.URL, "su", "secret")

	if err := client.AddUserToGroup(t.Context(), "n0rad", 4); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(fake.lastQuery, "addUserToGroup") || fake.lastVariables["user"] != "n0rad" || fake.lastVariables["group"] != float64(4) {
		t.Fatalf("%s %v", fake.lastQuery, fake.lastVariables)
	}
	if err := client.RemoveUserFromGroup(t.Context(), "n0rad", 4); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(fake.lastQuery, "removeUserFromGroup") {
		t.Fatalf("%s", fake.lastQuery)
	}
}

func TestTokenIsReusedThenRenewedOnUnauthorized(t *testing.T) {
	fake := newFakeLldap(t)
	client := NewClient(fake.server.URL, "su", "secret")

	for range 3 {
		if err := client.AddUserToGroup(t.Context(), "n0rad", 4); err != nil {
			t.Fatal(err)
		}
	}
	if fake.loginCount.Load() != 1 {
		t.Fatalf("logged in %d times, the token must be reused", fake.loginCount.Load())
	}

	fake.rejectNextCall.Store(true)
	if err := client.AddUserToGroup(t.Context(), "n0rad", 4); err != nil {
		t.Fatalf("an unauthorized call must be retried after a new login: %v", err)
	}
	if fake.loginCount.Load() != 2 {
		t.Fatalf("logged in %d times, expected a new login", fake.loginCount.Load())
	}
}

func TestTokenIsRenewedWhenOld(t *testing.T) {
	fake := newFakeLldap(t)
	client := NewClient(fake.server.URL, "su", "secret")
	now := time.Now()
	client.now = func() time.Time { return now }

	_ = client.AddUserToGroup(t.Context(), "n0rad", 4)
	now = now.Add(tokenMaxAge + time.Second)
	_ = client.AddUserToGroup(t.Context(), "n0rad", 4)

	if fake.loginCount.Load() != 2 {
		t.Fatalf("logged in %d times", fake.loginCount.Load())
	}
}

func TestFailures(t *testing.T) {
	fake := newFakeLldap(t)

	if err := NewClient(fake.server.URL, "su", "wrong").AddUserToGroup(t.Context(), "n0rad", 4); err == nil || !strings.Contains(err.Error(), "login") {
		t.Fatalf("bad credentials: %v", err)
	}

	fake.graphqlReply = `{"errors": [{"message": "Not authorized"}, {"message": "second"}], "data": null}`
	if err := NewClient(fake.server.URL, "su", "secret").AddUserToGroup(t.Context(), "n0rad", 4); err == nil || !strings.Contains(err.Error(), "Not authorized; second") {
		t.Fatalf("graphql errors: %v", err)
	}
}
