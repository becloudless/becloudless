package web

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/becloudless/becloudless/docker/misc/app-su/internal/lease"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/oidc"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/registry"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/session"
)

type fakeAuthenticator struct {
	identity       oidc.Identity
	authenticateOK bool
	lastNonce      string
	lastState      string
	lastLoginStart time.Time
}

func (authenticator *fakeAuthenticator) AuthorizationURL(_ context.Context, state string, nonce string) (string, error) {
	authenticator.lastState, authenticator.lastNonce = state, nonce
	return "https://auth.example.com/authorize?state=" + state, nil
}

func (authenticator *fakeAuthenticator) Authenticate(_ context.Context, code string, expectedNonce string, loginStart time.Time) (oidc.Identity, error) {
	authenticator.lastLoginStart = loginStart
	if !authenticator.authenticateOK || code != "good-code" || expectedNonce != authenticator.lastNonce {
		return oidc.Identity{}, errors.New("rejected")
	}
	return authenticator.identity, nil
}

func (authenticator *fakeAuthenticator) VerifyToken(_ context.Context, rawIDToken string) (oidc.Identity, error) {
	if rawIDToken != "good-token" {
		return oidc.Identity{}, errors.New("rejected")
	}
	return authenticator.identity, nil
}

type fakeElevator struct {
	active     map[string]time.Time
	grants     []string
	drops      []string
	grantError error
}

func (elevator *fakeElevator) Active(context.Context, string) (map[string]time.Time, error) {
	return elevator.active, nil
}

func (elevator *fakeElevator) Grant(_ context.Context, userID string, appID string) (time.Time, error) {
	elevator.grants = append(elevator.grants, userID+" "+appID)
	return time.Now().Add(time.Hour), elevator.grantError
}

func (elevator *fakeElevator) Drop(_ context.Context, userID string, appID string) error {
	elevator.drops = append(elevator.drops, userID+" "+appID)
	return nil
}

func (elevator *fakeElevator) Stats() lease.Stats {
	return lease.Stats{ActiveLeaseCount: 2, ReconcileFailureCount: 1, LastSuccessfulReconcile: time.Unix(1000, 0)}
}

type testEnvironment struct {
	handler       http.Handler
	authenticator *fakeAuthenticator
	elevator      *fakeElevator
}

func newTestEnvironment(t *testing.T) testEnvironment {
	t.Helper()
	appRegistry, err := registry.Parse([]byte(`[
		{"id": "paperless", "url": "https://paperless.example.com/", "logoutUrl": "https://paperless.example.com/logout", "hint": "Log out and log in again."},
		{"id": "forgejo", "url": "https://forgejo.example.com/"}
	]`))
	if err != nil {
		t.Fatal(err)
	}
	codec, err := session.NewCodec(strings.Repeat("k", 32))
	if err != nil {
		t.Fatal(err)
	}
	publicURL, _ := url.Parse("https://su.example.com")
	authenticator := &fakeAuthenticator{authenticateOK: true, identity: oidc.Identity{
		UserID: "n0rad",
		Groups: []string{"app_paperless", "su_paperless", "app_forgejo", "role_user"},
	}}
	elevator := &fakeElevator{active: map[string]time.Time{}}
	server := NewServer(appRegistry, elevator, authenticator, codec, publicURL, slog.New(slog.NewTextHandler(io.Discard, nil)))
	server.now = func() time.Time { return time.Date(2026, 11, 29, 14, 48, 30, 0, time.UTC) }
	return testEnvironment{handler: server.Handler(), authenticator: authenticator, elevator: elevator}
}

func (environment testEnvironment) do(request *http.Request) *httptest.ResponseRecorder {
	recorder := httptest.NewRecorder()
	environment.handler.ServeHTTP(recorder, request)
	return recorder
}

func cookieNamed(recorder *httptest.ResponseRecorder, name string) *http.Cookie {
	for _, cookie := range recorder.Result().Cookies() {
		if cookie.Name == name && cookie.MaxAge >= 0 {
			return cookie
		}
	}
	return nil
}

// login runs the whole flow and returns the session cookie.
func (environment testEnvironment) login(t *testing.T) *http.Cookie {
	t.Helper()
	loginResponse := environment.do(httptest.NewRequest(http.MethodGet, "/login", nil))
	loginCookie := cookieNamed(loginResponse, loginCookieName)
	if loginResponse.Code != http.StatusSeeOther || loginCookie == nil {
		t.Fatalf("login: %d %v", loginResponse.Code, loginResponse.Header())
	}

	callback := httptest.NewRequest(http.MethodGet, "/callback?code=good-code&state="+environment.authenticator.lastState, nil)
	callback.AddCookie(loginCookie)
	callbackResponse := environment.do(callback)
	sessionCookie := cookieNamed(callbackResponse, sessionCookieName)
	if callbackResponse.Code != http.StatusSeeOther || callbackResponse.Header().Get("Location") != "/" || sessionCookie == nil {
		t.Fatalf("callback: %d %v", callbackResponse.Code, callbackResponse.Header())
	}
	if since := time.Since(environment.authenticator.lastLoginStart); since < 0 || since > time.Minute {
		t.Fatalf("the login start sealed in the login cookie is not passed to the authentication: %v", environment.authenticator.lastLoginStart)
	}
	return sessionCookie
}

func (environment testEnvironment) csrfToken(t *testing.T, sessionCookie *http.Cookie) string {
	t.Helper()
	request := httptest.NewRequest(http.MethodGet, "/", nil)
	request.AddCookie(sessionCookie)
	body := environment.do(request).Body.String()
	_, afterMarker, found := strings.Cut(body, `name="csrf" value="`)
	if !found {
		t.Fatalf("no csrf token in the page: %s", body)
	}
	token, _, _ := strings.Cut(afterMarker, `"`)
	return token
}

func (environment testEnvironment) post(path string, sessionCookie *http.Cookie, csrf string, headers map[string]string) *httptest.ResponseRecorder {
	request := httptest.NewRequest(http.MethodPost, path, strings.NewReader(url.Values{"csrf": {csrf}}.Encode()))
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	for name, value := range headers {
		request.Header.Set(name, value)
	}
	if sessionCookie != nil {
		request.AddCookie(sessionCookie)
	}
	return environment.do(request)
}

func TestIndexRedirectsToLoginWithoutSession(t *testing.T) {
	environment := newTestEnvironment(t)

	response := environment.do(httptest.NewRequest(http.MethodGet, "/", nil))

	if response.Code != http.StatusSeeOther || response.Header().Get("Location") != "/login" {
		t.Fatalf("%d %v", response.Code, response.Header())
	}
}

func TestLoginRedirectsToTheProviderWithSecureCookie(t *testing.T) {
	environment := newTestEnvironment(t)

	response := environment.do(httptest.NewRequest(http.MethodGet, "/login", nil))

	if !strings.HasPrefix(response.Header().Get("Location"), "https://auth.example.com/authorize?state=") {
		t.Fatalf("location %q", response.Header().Get("Location"))
	}
	cookie := cookieNamed(response, loginCookieName)
	if !cookie.HttpOnly || !cookie.Secure || cookie.SameSite != http.SameSiteLaxMode {
		t.Fatalf("cookie flags %+v", cookie)
	}
}

func TestCallbackRejectsBadRequests(t *testing.T) {
	environment := newTestEnvironment(t)
	loginResponse := environment.do(httptest.NewRequest(http.MethodGet, "/login", nil))
	loginCookie := cookieNamed(loginResponse, loginCookieName)
	state := environment.authenticator.lastState

	testCases := map[string]struct {
		query  string
		cookie *http.Cookie
		status int
	}{
		"no login cookie": {"code=good-code&state=" + state, nil, http.StatusBadRequest},
		"wrong state":     {"code=good-code&state=other", loginCookie, http.StatusBadRequest},
		"no code":         {"state=" + state, loginCookie, http.StatusBadRequest},
		"provider error":  {"code=bad-code&state=" + state, loginCookie, http.StatusBadGateway},
		"forged cookie":   {"code=good-code&state=" + state, &http.Cookie{Name: loginCookieName, Value: "forged.value"}, http.StatusBadRequest},
	}
	for name, testCase := range testCases {
		t.Run(name, func(t *testing.T) {
			request := httptest.NewRequest(http.MethodGet, "/callback?"+testCase.query, nil)
			if testCase.cookie != nil {
				request.AddCookie(testCase.cookie)
			}
			response := environment.do(request)
			if response.Code != testCase.status || cookieNamed(response, sessionCookieName) != nil {
				t.Fatalf("%d, session cookie %v", response.Code, cookieNamed(response, sessionCookieName))
			}
		})
	}
}

func TestIndexListsOnlyElevatableApps(t *testing.T) {
	environment := newTestEnvironment(t)
	environment.elevator.active["paperless"] = time.Date(2026, 11, 29, 15, 0, 0, 0, time.UTC)
	sessionCookie := environment.login(t)

	request := httptest.NewRequest(http.MethodGet, "/", nil)
	request.AddCookie(sessionCookie)
	response := environment.do(request)
	body := response.Body.String()

	if !strings.Contains(body, "n0rad") || !strings.Contains(body, "/elevate/paperless") || !strings.Contains(body, "admin, 12 min left") || !strings.Contains(body, "until 15:00 UTC") || !strings.Contains(body, "/drop/paperless") {
		t.Fatalf("page: %s", body)
	}
	if strings.Contains(body, "forgejo") {
		t.Fatalf("forgejo is not elevatable by this user: %s", body)
	}
	if !strings.Contains(body, `<span class="hint">Log out and log in again.</span>`) {
		t.Fatalf("the hint of paperless is missing: %s", body)
	}
	if !strings.Contains(response.Header().Get("Content-Security-Policy"), "default-src 'none'") || response.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("headers %v", response.Header())
	}
}

func TestLogoIsPublic(t *testing.T) {
	environment := newTestEnvironment(t)

	response := environment.do(httptest.NewRequest(http.MethodGet, "/logo.svg", nil))
	if response.Code != http.StatusOK || response.Header().Get("Content-Type") != "image/svg+xml" || !strings.HasPrefix(response.Body.String(), "<svg") {
		t.Fatalf("logo: %d %v %s", response.Code, response.Header(), response.Body.String())
	}
	if !strings.Contains(response.Header().Get("Content-Security-Policy"), "img-src 'self'") {
		t.Fatalf("headers %v", response.Header())
	}
}

func TestElevateRedirectsToTheAppLogout(t *testing.T) {
	environment := newTestEnvironment(t)
	sessionCookie := environment.login(t)

	response := environment.post("/elevate/paperless", sessionCookie, environment.csrfToken(t, sessionCookie), nil)

	if response.Code != http.StatusSeeOther || response.Header().Get("Location") != "https://paperless.example.com/logout" {
		t.Fatalf("%d %v", response.Code, response.Header())
	}
	if len(environment.elevator.grants) != 1 || environment.elevator.grants[0] != "n0rad paperless" {
		t.Fatalf("grants %v: the user must be the one of the session", environment.elevator.grants)
	}
}

func TestElevateDenials(t *testing.T) {
	environment := newTestEnvironment(t)
	sessionCookie := environment.login(t)
	csrf := environment.csrfToken(t, sessionCookie)

	testCases := map[string]struct {
		response *httptest.ResponseRecorder
		status   int
	}{
		"no session":              {environment.post("/elevate/paperless", nil, csrf, nil), http.StatusSeeOther},
		"missing csrf":            {environment.post("/elevate/paperless", sessionCookie, "", nil), http.StatusBadRequest},
		"wrong csrf":              {environment.post("/elevate/paperless", sessionCookie, "nope", nil), http.StatusBadRequest},
		"unknown app":             {environment.post("/elevate/unknown", sessionCookie, csrf, nil), http.StatusNotFound},
		"app without eligibility": {environment.post("/elevate/forgejo", sessionCookie, csrf, nil), http.StatusForbidden},
		"cross site":              {environment.post("/elevate/paperless", sessionCookie, csrf, map[string]string{"Sec-Fetch-Site": "cross-site"}), http.StatusForbidden},
		"foreign origin":          {environment.post("/elevate/paperless", sessionCookie, csrf, map[string]string{"Origin": "https://evil.example.org"}), http.StatusForbidden},
	}
	for name, testCase := range testCases {
		t.Run(name, func(t *testing.T) {
			if testCase.response.Code != testCase.status {
				t.Fatalf("%d, expected %d", testCase.response.Code, testCase.status)
			}
		})
	}
	if len(environment.elevator.grants) != 0 {
		t.Fatalf("denied requests granted: %v", environment.elevator.grants)
	}
}

func TestElevateFailureDoesNotRedirect(t *testing.T) {
	environment := newTestEnvironment(t)
	environment.elevator.grantError = errors.New("lldap down")
	sessionCookie := environment.login(t)

	response := environment.post("/elevate/paperless", sessionCookie, environment.csrfToken(t, sessionCookie), nil)

	if response.Code != http.StatusBadGateway || response.Header().Get("Location") != "" {
		t.Fatalf("%d %v", response.Code, response.Header())
	}
}

func TestDrop(t *testing.T) {
	environment := newTestEnvironment(t)
	sessionCookie := environment.login(t)

	response := environment.post("/drop/paperless", sessionCookie, environment.csrfToken(t, sessionCookie), nil)

	if response.Code != http.StatusSeeOther || response.Header().Get("Location") != "/" || len(environment.elevator.drops) != 1 || environment.elevator.drops[0] != "n0rad paperless" {
		t.Fatalf("%d %v %v", response.Code, response.Header(), environment.elevator.drops)
	}
}

func TestSessionCookieIsNotAcceptedAsLoginState(t *testing.T) {
	environment := newTestEnvironment(t)
	sessionCookie := environment.login(t)

	request := httptest.NewRequest(http.MethodGet, "/callback?code=good-code&state=x", nil)
	request.AddCookie(&http.Cookie{Name: loginCookieName, Value: sessionCookie.Value})
	if response := environment.do(request); response.Code != http.StatusBadRequest {
		t.Fatalf("a session token was accepted as a login state: %d", response.Code)
	}

	request = httptest.NewRequest(http.MethodGet, "/", nil)
	request.AddCookie(&http.Cookie{Name: sessionCookieName, Value: cookieNamed(environment.do(httptest.NewRequest(http.MethodGet, "/login", nil)), loginCookieName).Value})
	if response := environment.do(request); response.Header().Get("Location") != "/login" {
		t.Fatalf("a login state token was accepted as a session: %d", response.Code)
	}
}

func TestMetricsAndHealth(t *testing.T) {
	environment := newTestEnvironment(t)

	health := environment.do(httptest.NewRequest(http.MethodGet, "/healthz", nil))
	metrics := environment.do(httptest.NewRequest(http.MethodGet, "/metrics", nil)).Body.String()

	if health.Code != http.StatusNoContent {
		t.Fatalf("health %d", health.Code)
	}
	for _, expected := range []string{"app_su_active_leases 2", "app_su_reconcile_failures_total 1", "app_su_last_successful_reconcile_timestamp_seconds 1000"} {
		if !strings.Contains(metrics, expected) {
			t.Fatalf("metrics miss %q: %s", expected, metrics)
		}
	}
}

func TestFormatTimeLeft(t *testing.T) {
	for left, want := range map[time.Duration]string{
		-time.Second:                    "ending",
		0:                               "ending",
		time.Second:                     "1 min left",
		11*time.Minute + 30*time.Second: "12 min left",
		59 * time.Minute:                "59 min left",
		time.Hour - time.Second:         "1 h left",
		time.Hour:                       "1 h left",
		time.Hour + 5*time.Minute:       "1 h 05 min left",
		90*time.Minute - 10*time.Second: "1 h 30 min left",
	} {
		if got := formatTimeLeft(left); got != want {
			t.Errorf("formatTimeLeft(%s) = %q, want %q", left, got, want)
		}
	}
}
