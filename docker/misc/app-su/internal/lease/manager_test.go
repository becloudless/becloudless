package lease

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/becloudless/becloudless/docker/misc/app-su/internal/registry"
)

var testNow = time.Date(2026, 11, 29, 12, 0, 0, 0, time.UTC)

// fakeDirectory is an in-memory directory, applying the calls like lldap does.
type fakeDirectory struct {
	groupIDs   map[string]int
	members    map[string]map[string]bool
	userLeases map[string][]string
	failOn     string
	calls      []string
	// afterSnapshot changes the directory once the snapshot is taken, like another replica does.
	afterSnapshot func()
}

func newFakeDirectory(groupNames ...string) *fakeDirectory {
	directory := &fakeDirectory{groupIDs: map[string]int{}, members: map[string]map[string]bool{}, userLeases: map[string][]string{}}
	for index, groupName := range groupNames {
		directory.groupIDs[groupName] = index + 1
		directory.members[groupName] = map[string]bool{}
	}
	return directory
}

func (directory *fakeDirectory) groupName(groupID int) string {
	for name, id := range directory.groupIDs {
		if id == groupID {
			return name
		}
	}
	return ""
}

func (directory *fakeDirectory) Snapshot(context.Context) (Snapshot, error) {
	snapshot := Snapshot{Groups: map[string]Group{}, UserLeases: map[string][]string{}}
	for name, id := range directory.groupIDs {
		memberIDs := map[string]bool{}
		for member := range directory.members[name] {
			memberIDs[member] = true
		}
		snapshot.Groups[name] = Group{ID: id, MemberIDs: memberIDs}
	}
	for userID, leaseValues := range directory.userLeases {
		snapshot.UserLeases[userID] = slices.Clone(leaseValues)
	}
	if directory.afterSnapshot != nil {
		directory.afterSnapshot()
	}
	return snapshot, nil
}

func (directory *fakeDirectory) UserLeases(_ context.Context, userID string) ([]string, error) {
	if directory.failOn == "read" {
		return nil, errors.New("read failed")
	}
	return slices.Clone(directory.userLeases[userID]), nil
}

func (directory *fakeDirectory) SetUserLeases(_ context.Context, userID string, leaseValues []string) error {
	directory.calls = append(directory.calls, "set "+userID)
	if directory.failOn == "set" {
		return errors.New("set failed")
	}
	directory.userLeases[userID] = slices.Clone(leaseValues)
	return nil
}

func (directory *fakeDirectory) AddUserToGroup(_ context.Context, userID string, groupID int) error {
	directory.calls = append(directory.calls, "add "+userID+" "+directory.groupName(groupID))
	if directory.failOn == "add" {
		return errors.New("add failed")
	}
	directory.members[directory.groupName(groupID)][userID] = true
	return nil
}

func (directory *fakeDirectory) RemoveUserFromGroup(_ context.Context, userID string, groupID int) error {
	directory.calls = append(directory.calls, "remove "+userID+" "+directory.groupName(groupID))
	if directory.failOn == "remove" {
		return errors.New("remove failed")
	}
	delete(directory.members[directory.groupName(groupID)], userID)
	return nil
}

func newTestManager(t *testing.T, directory *fakeDirectory) *Manager {
	t.Helper()
	appRegistry, err := registry.Parse([]byte(`[
		{"id": "paperless", "url": "https://paperless.example.com/"},
		{"id": "forgejo", "url": "https://forgejo.example.com/"}
	]`))
	if err != nil {
		t.Fatal(err)
	}
	manager := NewManager(directory, appRegistry, ElevationDuration, slog.New(slog.NewTextHandler(io.Discard, nil)))
	manager.now = func() time.Time { return testNow }
	return manager
}

func leaseValue(appID string, expiresAt time.Time) string {
	return appID + "=" + expiresAt.UTC().Format(time.RFC3339)
}

func TestGrantSetsLeaseThenGroup(t *testing.T) {
	directory := newFakeDirectory("adm_paperless", "adm_forgejo")
	directory.userLeases["n0rad"] = nil
	manager := newTestManager(t, directory)

	expiresAt, err := manager.Grant(context.Background(), "n0rad", "paperless")
	if err != nil {
		t.Fatal(err)
	}

	if !expiresAt.Equal(testNow.Add(time.Hour)) {
		t.Fatalf("expiry %v, expected one hour from now", expiresAt)
	}
	if !slices.Equal(directory.userLeases["n0rad"], []string{leaseValue("paperless", testNow.Add(time.Hour))}) {
		t.Fatalf("leases %v", directory.userLeases["n0rad"])
	}
	if !slices.Equal(directory.calls, []string{"set n0rad", "add n0rad adm_paperless"}) {
		t.Fatalf("the lease must be written before the group is granted: %v", directory.calls)
	}
}

func TestGrantAgainResetsTheLeaseWithoutTouchingTheGroup(t *testing.T) {
	directory := newFakeDirectory("adm_paperless", "adm_forgejo")
	directory.userLeases["n0rad"] = []string{leaseValue("paperless", testNow.Add(5*time.Minute)), leaseValue("forgejo", testNow.Add(30*time.Minute))}
	directory.members["adm_paperless"]["n0rad"] = true
	manager := newTestManager(t, directory)

	if _, err := manager.Grant(context.Background(), "n0rad", "paperless"); err != nil {
		t.Fatal(err)
	}

	expected := []string{leaseValue("forgejo", testNow.Add(30*time.Minute)), leaseValue("paperless", testNow.Add(time.Hour))}
	if !slices.Equal(directory.userLeases["n0rad"], expected) {
		t.Fatalf("leases %v, expected %v", directory.userLeases["n0rad"], expected)
	}
	if slices.Contains(directory.calls, "add n0rad adm_paperless") {
		t.Fatalf("already a member: %v", directory.calls)
	}
}

func TestGrantFailures(t *testing.T) {
	directory := newFakeDirectory("adm_paperless")
	directory.userLeases["n0rad"] = nil
	manager := newTestManager(t, directory)

	if _, err := manager.Grant(context.Background(), "n0rad", "unknown"); !errors.Is(err, ErrUnknownApp) {
		t.Fatalf("unknown app: %v", err)
	}
	if _, err := manager.Grant(context.Background(), "ghost", "paperless"); !errors.Is(err, ErrUnknownUser) {
		t.Fatalf("unknown user: %v", err)
	}
	if _, err := manager.Grant(context.Background(), "n0rad", "forgejo"); err == nil || !strings.Contains(err.Error(), "adm_forgejo") {
		t.Fatalf("missing group: %v", err)
	}

	directory.failOn = "add"
	if _, err := manager.Grant(context.Background(), "n0rad", "paperless"); err == nil {
		t.Fatal("group failure ignored")
	}
}

func TestDropRevokesGroupThenLease(t *testing.T) {
	directory := newFakeDirectory("adm_paperless", "adm_forgejo")
	directory.userLeases["n0rad"] = []string{leaseValue("paperless", testNow.Add(time.Hour)), leaseValue("forgejo", testNow.Add(time.Hour))}
	directory.members["adm_paperless"]["n0rad"] = true
	directory.members["adm_forgejo"]["n0rad"] = true
	manager := newTestManager(t, directory)

	if err := manager.Drop(context.Background(), "n0rad", "paperless"); err != nil {
		t.Fatal(err)
	}

	if directory.members["adm_paperless"]["n0rad"] || !directory.members["adm_forgejo"]["n0rad"] {
		t.Fatalf("members %v", directory.members)
	}
	if !slices.Equal(directory.userLeases["n0rad"], []string{leaseValue("forgejo", testNow.Add(time.Hour))}) {
		t.Fatalf("leases %v", directory.userLeases["n0rad"])
	}
	if !slices.Equal(directory.calls, []string{"remove n0rad adm_paperless", "set n0rad"}) {
		t.Fatalf("the group must be revoked before the lease is removed: %v", directory.calls)
	}
}

func TestReconcile(t *testing.T) {
	directory := newFakeDirectory("adm_paperless", "adm_forgejo")
	directory.userLeases = map[string][]string{
		"expired":  {leaseValue("paperless", testNow.Add(-time.Second))},
		"active":   {leaseValue("paperless", testNow.Add(time.Minute))},
		"restored": {leaseValue("forgejo", testNow.Add(time.Minute))},
		"orphan":   nil,
		"messy":    {"nonsense", "unregistered=" + testNow.Add(time.Hour).Format(time.RFC3339), "paperless=not-a-date", leaseValue("forgejo", testNow.Add(time.Minute))},
	}
	directory.members["adm_paperless"] = map[string]bool{"expired": true, "active": true, "orphan": true}
	directory.members["adm_forgejo"] = map[string]bool{"messy": true}
	manager := newTestManager(t, directory)

	if err := manager.Reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}

	expectedMembers := map[string][]string{
		"adm_paperless": {"active"},
		"adm_forgejo":   {"messy", "restored"},
	}
	for groupName, expected := range expectedMembers {
		actual := []string{}
		for member := range directory.members[groupName] {
			actual = append(actual, member)
		}
		slices.Sort(actual)
		if !slices.Equal(actual, expected) {
			t.Fatalf("%s members %v, expected %v", groupName, actual, expected)
		}
	}
	if len(directory.userLeases["expired"]) != 0 {
		t.Fatalf("expired lease kept: %v", directory.userLeases["expired"])
	}
	if !slices.Equal(directory.userLeases["messy"], []string{leaseValue("forgejo", testNow.Add(time.Minute))}) {
		t.Fatalf("stale values kept: %v", directory.userLeases["messy"])
	}
	if !slices.Equal(directory.userLeases["active"], []string{leaseValue("paperless", testNow.Add(time.Minute))}) {
		t.Fatalf("active lease touched: %v", directory.userLeases["active"])
	}

	stats := manager.Stats()
	if stats.ActiveLeaseCount != 3 || stats.LastSuccessfulReconcile.IsZero() || stats.ReconcileFailureCount != 0 {
		t.Fatalf("stats %+v", stats)
	}
}

func TestReconcileRevokesBeforeItGrants(t *testing.T) {
	directory := newFakeDirectory("adm_paperless", "adm_forgejo")
	directory.userLeases = map[string][]string{
		"expired":  {leaseValue("paperless", testNow.Add(-time.Second))},
		"restored": {leaseValue("forgejo", testNow.Add(time.Minute))},
	}
	directory.members["adm_paperless"]["expired"] = true
	manager := newTestManager(t, directory)

	if err := manager.Reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}

	expected := []string{"remove expired adm_paperless", "set expired", "add restored adm_forgejo"}
	if !slices.Equal(directory.calls, expected) {
		t.Fatalf("calls %v, expected %v", directory.calls, expected)
	}
}

func TestReconcileKeepsAGrantMadeAfterItsSnapshot(t *testing.T) {
	directory := newFakeDirectory("adm_paperless", "adm_forgejo")
	directory.userLeases["n0rad"] = []string{leaseValue("paperless", testNow.Add(-time.Second))}
	grantedLease := leaseValue("forgejo", testNow.Add(time.Hour))
	directory.afterSnapshot = func() {
		directory.userLeases["n0rad"] = append(directory.userLeases["n0rad"], grantedLease)
		directory.members["adm_forgejo"]["n0rad"] = true
	}
	manager := newTestManager(t, directory)

	if err := manager.Reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}

	if !slices.Equal(directory.userLeases["n0rad"], []string{grantedLease}) {
		t.Fatalf("leases %v, the grant of the other replica is lost", directory.userLeases["n0rad"])
	}
	if !directory.members["adm_forgejo"]["n0rad"] {
		t.Fatal("the group of the grant is revoked")
	}
}

func TestReconcileDoesNotRestoreADropMadeAfterItsSnapshot(t *testing.T) {
	directory := newFakeDirectory("adm_paperless", "adm_forgejo")
	directory.userLeases["n0rad"] = []string{leaseValue("paperless", testNow.Add(time.Hour))}
	directory.afterSnapshot = func() { directory.userLeases["n0rad"] = nil }
	manager := newTestManager(t, directory)

	if err := manager.Reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}

	if directory.members["adm_paperless"]["n0rad"] {
		t.Fatalf("the dropped group is given back: %v", directory.calls)
	}
}

func TestReconcileKeepsRevokingWhenAGroupIsMissing(t *testing.T) {
	directory := newFakeDirectory("adm_forgejo")
	directory.userLeases = map[string][]string{"intruder": nil}
	directory.members["adm_forgejo"]["intruder"] = true
	manager := newTestManager(t, directory)

	if err := manager.Reconcile(context.Background()); err == nil || !strings.Contains(err.Error(), "adm_paperless") {
		t.Fatalf("missing group not reported: %v", err)
	}
	if directory.members["adm_forgejo"]["intruder"] {
		t.Fatal("a member without lease was kept because another group is missing")
	}
	if manager.Stats().ReconcileFailureCount != 1 {
		t.Fatalf("stats %+v", manager.Stats())
	}
}

func TestReconcileReportsDirectoryFailures(t *testing.T) {
	directory := newFakeDirectory("adm_paperless", "adm_forgejo")
	directory.userLeases = map[string][]string{"orphan": nil}
	directory.members["adm_paperless"]["orphan"] = true
	directory.failOn = "remove"
	manager := newTestManager(t, directory)

	if err := manager.Reconcile(context.Background()); err == nil {
		t.Fatal("failure ignored")
	}
	if !manager.Stats().LastSuccessfulReconcile.IsZero() {
		t.Fatal("a failed reconcile is recorded as successful")
	}
}

func TestActive(t *testing.T) {
	directory := newFakeDirectory("adm_paperless", "adm_forgejo")
	directory.userLeases["n0rad"] = []string{leaseValue("paperless", testNow.Add(time.Minute)), leaseValue("forgejo", testNow.Add(-time.Minute))}
	manager := newTestManager(t, directory)

	active, err := manager.Active(context.Background(), "n0rad")
	if err != nil {
		t.Fatal(err)
	}
	if len(active) != 1 || !active["paperless"].Equal(testNow.Add(time.Minute)) {
		t.Fatalf("active %v", active)
	}
}
