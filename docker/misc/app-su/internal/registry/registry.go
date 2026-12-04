package registry

import (
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"regexp"
	"slices"
)

const (
	AllAppsEligibilityGroup = "su_all"
	appEligibilityPrefix    = "su_"
	appLoginPrefix          = "app_"
	appAdminPrefix          = "adm_"
)

var appIdentifierPattern = regexp.MustCompile(`^[a-z0-9]+(-[a-z0-9]+)*$`)

type App struct {
	ID        string `json:"id"`
	URL       string `json:"url"`
	LogoutURL string `json:"logoutUrl,omitempty"`
	// What the user must do to make the elevation effective, shown next to the app.
	Hint string `json:"hint,omitempty"`
}

func (app App) EligibilityGroup() string { return appEligibilityPrefix + app.ID }
func (app App) LoginGroup() string       { return appLoginPrefix + app.ID }
func (app App) AdminGroup() string       { return appAdminPrefix + app.ID }

// The browser goes through the logout of the app first, so that its next login reads the new groups.
// An app without web UI (the Kubernetes API) has no URL: the browser stays on the page of app-su.
func (app App) ElevationRedirectURL() string {
	if app.LogoutURL != "" {
		return app.LogoutURL
	}
	if app.URL == "" {
		return "/"
	}
	return app.URL
}

func (app App) IsElevatableBy(userGroups []string) bool {
	isEligible := slices.Contains(userGroups, AllAppsEligibilityGroup) || slices.Contains(userGroups, app.EligibilityGroup())
	return isEligible && slices.Contains(userGroups, app.LoginGroup())
}

type Registry struct {
	apps []App
}

func Load(filePath string) (*Registry, error) {
	content, err := os.ReadFile(filePath)
	if err != nil {
		return nil, fmt.Errorf("read registry: %w", err)
	}
	return Parse(content)
}

func Parse(content []byte) (*Registry, error) {
	var apps []App
	if err := json.Unmarshal(content, &apps); err != nil {
		return nil, fmt.Errorf("parse registry: %w", err)
	}

	seenIdentifiers := map[string]bool{}
	for _, app := range apps {
		if !appIdentifierPattern.MatchString(app.ID) {
			return nil, fmt.Errorf("registry: invalid app id %q", app.ID)
		}
		if seenIdentifiers[app.ID] {
			return nil, fmt.Errorf("registry: duplicate app id %q", app.ID)
		}
		seenIdentifiers[app.ID] = true

		if app.URL != "" {
			if err := validateWebURL(app.URL); err != nil {
				return nil, fmt.Errorf("registry: app %q url: %w", app.ID, err)
			}
		}
		if app.LogoutURL != "" {
			if err := validateWebURL(app.LogoutURL); err != nil {
				return nil, fmt.Errorf("registry: app %q logoutUrl: %w", app.ID, err)
			}
		}
	}

	slices.SortFunc(apps, func(left, right App) int {
		if left.ID < right.ID {
			return -1
		}
		if left.ID > right.ID {
			return 1
		}
		return 0
	})
	return &Registry{apps: apps}, nil
}

func (registry *Registry) Apps() []App {
	return slices.Clone(registry.apps)
}

func (registry *Registry) Find(appID string) (App, bool) {
	for _, app := range registry.apps {
		if app.ID == appID {
			return app, true
		}
	}
	return App{}, false
}

func validateWebURL(rawURL string) error {
	parsed, err := url.Parse(rawURL)
	if err != nil {
		return err
	}
	if (parsed.Scheme != "https" && parsed.Scheme != "http") || parsed.Host == "" {
		return fmt.Errorf("%q is not an absolute http(s) URL", rawURL)
	}
	return nil
}
