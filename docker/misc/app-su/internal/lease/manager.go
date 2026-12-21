package lease

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/becloudless/becloudless/docker/misc/app-su/internal/registry"
)

// The elevation lasts the same time for every app: apps do not choose it.
const ElevationDuration = time.Hour

var (
	ErrUnknownApp  = errors.New("unknown app")
	ErrUnknownUser = errors.New("unknown user")
)

type Group struct {
	ID        int
	MemberIDs map[string]bool
}

// The lease of an app is the value `<app id>=<RFC3339 expiry>` of a list attribute of the user.
type Snapshot struct {
	Groups     map[string]Group
	UserLeases map[string][]string
}

type Directory interface {
	Snapshot(ctx context.Context) (Snapshot, error)
	UserLeases(ctx context.Context, userID string) ([]string, error)
	SetUserLeases(ctx context.Context, userID string, leaseValues []string) error
	AddUserToGroup(ctx context.Context, userID string, groupID int) error
	RemoveUserFromGroup(ctx context.Context, userID string, groupID int) error
}

type Stats struct {
	ActiveLeaseCount        int
	ReconcileFailureCount   uint64
	LastSuccessfulReconcile time.Time
}

// The attribute of the user is the only authority: the adm_ group follows it.
// A group is granted last and revoked first, so every state left by a failure is safe.
type Manager struct {
	directory Directory
	registry  *registry.Registry
	duration  time.Duration
	now       func() time.Time
	logger    *slog.Logger

	mutex sync.Mutex
	stats Stats
}

func NewManager(directory Directory, appRegistry *registry.Registry, duration time.Duration, logger *slog.Logger) *Manager {
	return &Manager{directory: directory, registry: appRegistry, duration: duration, now: time.Now, logger: logger}
}

func (manager *Manager) Stats() Stats {
	manager.mutex.Lock()
	defer manager.mutex.Unlock()
	return manager.stats
}

// Active returns the expiry of the active leases of the user, by app id.
func (manager *Manager) Active(ctx context.Context, userID string) (map[string]time.Time, error) {
	snapshot, err := manager.directory.Snapshot(ctx)
	if err != nil {
		return nil, err
	}
	active, _ := manager.classifyLeases(snapshot.UserLeases[userID])
	return active, nil
}

func (manager *Manager) Grant(ctx context.Context, userID string, appID string) (time.Time, error) {
	app, found := manager.registry.Find(appID)
	if !found {
		return time.Time{}, ErrUnknownApp
	}

	manager.mutex.Lock()
	defer manager.mutex.Unlock()

	snapshot, err := manager.directory.Snapshot(ctx)
	if err != nil {
		return time.Time{}, err
	}
	currentLeases, userExists := snapshot.UserLeases[userID]
	if !userExists {
		return time.Time{}, ErrUnknownUser
	}
	adminGroup, groupExists := snapshot.Groups[app.AdminGroup()]
	if !groupExists {
		return time.Time{}, fmt.Errorf("group %q does not exist", app.AdminGroup())
	}

	expiresAt := manager.now().Add(manager.duration).UTC().Truncate(time.Second)
	active, _ := manager.classifyLeases(currentLeases)
	active[appID] = expiresAt
	if err := manager.directory.SetUserLeases(ctx, userID, formatLeases(active)); err != nil {
		return time.Time{}, err
	}
	if !adminGroup.MemberIDs[userID] {
		if err := manager.directory.AddUserToGroup(ctx, userID, adminGroup.ID); err != nil {
			return time.Time{}, err
		}
	}

	manager.logger.Info("elevation granted", "user", userID, "app", appID, "expiresAt", expiresAt)
	return expiresAt, nil
}

func (manager *Manager) Drop(ctx context.Context, userID string, appID string) error {
	app, found := manager.registry.Find(appID)
	if !found {
		return ErrUnknownApp
	}

	manager.mutex.Lock()
	defer manager.mutex.Unlock()

	snapshot, err := manager.directory.Snapshot(ctx)
	if err != nil {
		return err
	}
	currentLeases, userExists := snapshot.UserLeases[userID]
	if !userExists {
		return ErrUnknownUser
	}

	if adminGroup, groupExists := snapshot.Groups[app.AdminGroup()]; groupExists && adminGroup.MemberIDs[userID] {
		if err := manager.directory.RemoveUserFromGroup(ctx, userID, adminGroup.ID); err != nil {
			return err
		}
	}
	active, _ := manager.classifyLeases(currentLeases)
	delete(active, appID)
	if err := manager.directory.SetUserLeases(ctx, userID, formatLeases(active)); err != nil {
		return err
	}

	manager.logger.Info("elevation dropped", "user", userID, "app", appID)
	return nil
}

// Reconcile makes the adm_ groups follow the leases. It fails closed: a member without an active lease is removed.
func (manager *Manager) Reconcile(ctx context.Context) error {
	manager.mutex.Lock()
	defer manager.mutex.Unlock()

	err := manager.reconcile(ctx)
	if err != nil {
		manager.stats.ReconcileFailureCount++
	} else {
		manager.stats.LastSuccessfulReconcile = manager.now()
	}
	return err
}

func (manager *Manager) reconcile(ctx context.Context) error {
	snapshot, err := manager.directory.Snapshot(ctx)
	if err != nil {
		return err
	}

	var failures []error
	activeByUser := map[string]map[string]time.Time{}
	staleUsers := []string{}
	activeLeaseCount := 0
	for userID, leaseValues := range snapshot.UserLeases {
		active, hasStaleValues := manager.classifyLeases(leaseValues)
		activeByUser[userID] = active
		activeLeaseCount += len(active)
		if hasStaleValues {
			staleUsers = append(staleUsers, userID)
		}
	}
	manager.stats.ActiveLeaseCount = activeLeaseCount

	for _, app := range manager.registry.Apps() {
		adminGroup, groupExists := snapshot.Groups[app.AdminGroup()]
		if !groupExists {
			failures = append(failures, fmt.Errorf("group %q does not exist", app.AdminGroup()))
			continue
		}
		for memberID := range adminGroup.MemberIDs {
			if _, isActive := activeByUser[memberID][app.ID]; isActive {
				continue
			}
			currentLeases, err := manager.directory.UserLeases(ctx, memberID)
			if err != nil {
				failures = append(failures, err)
				continue
			}
			currentActive, _ := manager.classifyLeases(currentLeases)
			if _, isActive := currentActive[app.ID]; isActive {
				continue
			}
			if err := manager.directory.RemoveUserFromGroup(ctx, memberID, adminGroup.ID); err != nil {
				failures = append(failures, err)
				continue
			}
			manager.logger.Info("elevation revoked by reconcile", "user", memberID, "app", app.ID)
		}
	}

	// The snapshot can be older than a Grant or a Drop of another replica: re-read leases before writing them or changing group membership.
	slices.Sort(staleUsers)
	for _, userID := range staleUsers {
		currentLeases, err := manager.directory.UserLeases(ctx, userID)
		if err != nil {
			failures = append(failures, err)
			continue
		}
		currentActive, hasStaleValues := manager.classifyLeases(currentLeases)
		activeByUser[userID] = currentActive
		if !hasStaleValues {
			continue
		}
		if err := manager.directory.SetUserLeases(ctx, userID, formatLeases(currentActive)); err != nil {
			failures = append(failures, err)
		}
	}

	for _, app := range manager.registry.Apps() {
		adminGroup, groupExists := snapshot.Groups[app.AdminGroup()]
		if !groupExists {
			continue
		}
		for userID, active := range activeByUser {
			if _, isActive := active[app.ID]; !isActive || adminGroup.MemberIDs[userID] {
				continue
			}
			currentLeases, err := manager.directory.UserLeases(ctx, userID)
			if err != nil {
				failures = append(failures, err)
				continue
			}
			currentActive, _ := manager.classifyLeases(currentLeases)
			if _, isStillActive := currentActive[app.ID]; !isStillActive {
				continue
			}
			if err := manager.directory.AddUserToGroup(ctx, userID, adminGroup.ID); err != nil {
				failures = append(failures, err)
				continue
			}
			manager.logger.Info("elevation restored by reconcile", "user", userID, "app", app.ID)
		}
	}

	return errors.Join(failures...)
}

// A value is stale when it is malformed, expired, or for an app that is not registered.
func (manager *Manager) classifyLeases(leaseValues []string) (active map[string]time.Time, hasStaleValues bool) {
	active = map[string]time.Time{}
	for _, leaseValue := range leaseValues {
		appID, expiresAt, err := parseLease(leaseValue)
		if _, registered := manager.registry.Find(appID); err != nil || !registered || !expiresAt.After(manager.now()) {
			hasStaleValues = true
			continue
		}
		if previous, duplicated := active[appID]; duplicated {
			hasStaleValues = true
			if previous.After(expiresAt) {
				expiresAt = previous
			}
		}
		active[appID] = expiresAt
	}
	return active, hasStaleValues
}

func parseLease(leaseValue string) (string, time.Time, error) {
	appID, expiry, found := strings.Cut(leaseValue, "=")
	if !found {
		return "", time.Time{}, fmt.Errorf("lease %q has no expiry", leaseValue)
	}
	expiresAt, err := time.Parse(time.RFC3339, expiry)
	if err != nil {
		return "", time.Time{}, fmt.Errorf("lease %q: %w", leaseValue, err)
	}
	return appID, expiresAt, nil
}

func formatLeases(active map[string]time.Time) []string {
	leaseValues := make([]string, 0, len(active))
	for appID, expiresAt := range active {
		leaseValues = append(leaseValues, appID+"="+expiresAt.UTC().Format(time.RFC3339))
	}
	slices.Sort(leaseValues)
	return leaseValues
}
