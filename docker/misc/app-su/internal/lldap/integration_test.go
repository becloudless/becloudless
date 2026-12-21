package lldap

import (
	"io"
	"log/slog"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/becloudless/becloudless/docker/misc/app-su/internal/lease"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/registry"
)

// Runs against a real lldap: APP_SU_LLDAP_URL=http://127.0.0.1:17170 APP_SU_LLDAP_USERNAME=admin APP_SU_LLDAP_PASSWORD=... go test ./internal/lldap
func TestAgainstRealLldap(t *testing.T) {
	baseURL := os.Getenv("APP_SU_LLDAP_URL")
	if baseURL == "" {
		t.Skip("APP_SU_LLDAP_URL is not set")
	}
	client := NewClient(baseURL, os.Getenv("APP_SU_LLDAP_USERNAME"), os.Getenv("APP_SU_LLDAP_PASSWORD"))
	ctx := t.Context()

	// the same attribute as `userSchema` of the app-lldap chart
	err := client.graphql(ctx, `mutation { addUserAttribute(name: "suleases", attributeType: STRING, isList: true, isVisible: true, isEditable: false) { ok } }`, nil, nil)
	if err != nil && !strings.Contains(err.Error(), "exist") {
		t.Fatal(err)
	}
	for _, groupName := range []string{"adm_paperless", "adm_forgejo"} {
		err := client.graphql(ctx, `mutation($name: String!) { createGroup(name: $name) { id } }`, map[string]any{"name": groupName}, nil)
		if err != nil && !strings.Contains(err.Error(), "exist") && !strings.Contains(err.Error(), "UNIQUE") {
			t.Fatal(err)
		}
	}
	err = client.graphql(ctx, `mutation { createUser(user: {id: "suuser", email: "su@example.com"}) { id } }`, nil, nil)
	if err != nil && !strings.Contains(err.Error(), "exist") && !strings.Contains(err.Error(), "UNIQUE") {
		t.Fatal(err)
	}

	appRegistry, err := registry.Parse([]byte(`[{"id": "paperless", "url": "https://paperless.example.com/"}, {"id": "forgejo", "url": "https://forgejo.example.com/"}]`))
	if err != nil {
		t.Fatal(err)
	}
	manager := lease.NewManager(client, appRegistry, lease.ElevationDuration, slog.New(slog.NewTextHandler(io.Discard, nil)))

	if err := manager.Reconcile(ctx); err != nil {
		t.Fatalf("reconcile of a clean directory: %v", err)
	}
	expiresAt, err := manager.Grant(ctx, "suuser", "paperless")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := manager.Grant(ctx, "suuser", "forgejo"); err != nil {
		t.Fatal(err)
	}

	snapshot, err := client.Snapshot(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if !snapshot.Groups["adm_paperless"].MemberIDs["suuser"] || !snapshot.Groups["adm_forgejo"].MemberIDs["suuser"] {
		t.Fatalf("groups after grant: %+v", snapshot.Groups)
	}
	expectedLeases := []string{"forgejo=" + expiresAt.Format(time.RFC3339), "paperless=" + expiresAt.Format(time.RFC3339)}
	if len(snapshot.UserLeases["suuser"]) != 2 {
		t.Fatalf("leases after grant: %v, expected 2 like %v", snapshot.UserLeases["suuser"], expectedLeases)
	}
	userLeases, err := client.UserLeases(ctx, "suuser")
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(userLeases, snapshot.UserLeases["suuser"]) {
		t.Fatalf("leases of the user %v, of the snapshot %v", userLeases, snapshot.UserLeases["suuser"])
	}

	if err := manager.Reconcile(ctx); err != nil {
		t.Fatal(err)
	}
	if err := manager.Drop(ctx, "suuser", "paperless"); err != nil {
		t.Fatal(err)
	}
	snapshot, _ = client.Snapshot(ctx)
	if snapshot.Groups["adm_paperless"].MemberIDs["suuser"] || !snapshot.Groups["adm_forgejo"].MemberIDs["suuser"] {
		t.Fatalf("groups after drop: %+v", snapshot.Groups)
	}
	if len(snapshot.UserLeases["suuser"]) != 1 || !strings.HasPrefix(snapshot.UserLeases["suuser"][0], "forgejo=") {
		t.Fatalf("leases after drop: %v", snapshot.UserLeases["suuser"])
	}

	// a member without a lease is revoked, an expired lease is cleaned
	if err := client.SetUserLeases(ctx, "suuser", []string{"forgejo=" + time.Now().Add(-time.Minute).UTC().Format(time.RFC3339)}); err != nil {
		t.Fatal(err)
	}
	if err := client.AddUserToGroup(ctx, "suuser", snapshot.Groups["adm_paperless"].ID); err != nil {
		t.Fatal(err)
	}
	if err := manager.Reconcile(ctx); err != nil {
		t.Fatal(err)
	}
	snapshot, _ = client.Snapshot(ctx)
	if slices.ContainsFunc([]string{"adm_paperless", "adm_forgejo"}, func(name string) bool { return snapshot.Groups[name].MemberIDs["suuser"] }) {
		t.Fatalf("members kept after expiry: %+v", snapshot.Groups)
	}
	if len(snapshot.UserLeases["suuser"]) != 0 {
		t.Fatalf("expired lease kept: %v", snapshot.UserLeases["suuser"])
	}
}
