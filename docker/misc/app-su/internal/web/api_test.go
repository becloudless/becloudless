package web

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func apiRequest(method string, path string, token string) *http.Request {
	request := httptest.NewRequest(method, path, nil)
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	return request
}

func TestAPIRejectsMissingOrInvalidToken(t *testing.T) {
	environment := newTestEnvironment(t)
	for _, token := range []string{"", "bad-token"} {
		response := environment.do(apiRequest(http.MethodPut, "/api/leases/paperless", token))
		if response.Code != http.StatusUnauthorized {
			t.Fatalf("token %q: %d", token, response.Code)
		}
	}
	if len(environment.elevator.grants) != 0 {
		t.Fatalf("granted without a valid token: %v", environment.elevator.grants)
	}
}

func TestAPIElevateUsesTheUserOfTheToken(t *testing.T) {
	environment := newTestEnvironment(t)
	response := environment.do(apiRequest(http.MethodPut, "/api/leases/paperless", "good-token"))
	if response.Code != http.StatusOK || !strings.Contains(response.Body.String(), `"app":"paperless"`) {
		t.Fatalf("%d %s", response.Code, response.Body.String())
	}
	if len(environment.elevator.grants) != 1 || environment.elevator.grants[0] != "n0rad paperless" {
		t.Fatalf("grants: %v", environment.elevator.grants)
	}
}

func TestAPIElevateForbiddenAndUnknown(t *testing.T) {
	environment := newTestEnvironment(t)
	environment.authenticator.identity.Groups = []string{"app_forgejo"}
	if code := environment.do(apiRequest(http.MethodPut, "/api/leases/paperless", "good-token")).Code; code != http.StatusForbidden {
		t.Fatalf("forbidden: %d", code)
	}
	if code := environment.do(apiRequest(http.MethodPut, "/api/leases/unknown", "good-token")).Code; code != http.StatusNotFound {
		t.Fatalf("unknown: %d", code)
	}
	if len(environment.elevator.grants) != 0 {
		t.Fatalf("grants: %v", environment.elevator.grants)
	}
}

func TestAPIListAndDrop(t *testing.T) {
	environment := newTestEnvironment(t)
	environment.elevator.active = map[string]time.Time{"paperless": time.Date(2026, 11, 29, 15, 0, 0, 0, time.UTC)}

	list := environment.do(apiRequest(http.MethodGet, "/api/apps", "good-token"))
	if list.Code != http.StatusOK || !strings.Contains(list.Body.String(), `"id":"paperless","elevated":true`) ||
		strings.Contains(list.Body.String(), "forgejo") {
		t.Fatalf("%d %s", list.Code, list.Body.String())
	}

	drop := environment.do(apiRequest(http.MethodDelete, "/api/leases/paperless", "good-token"))
	if drop.Code != http.StatusNoContent || len(environment.elevator.drops) != 1 || environment.elevator.drops[0] != "n0rad paperless" {
		t.Fatalf("%d %v", drop.Code, environment.elevator.drops)
	}
}
