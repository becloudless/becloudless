package web

import (
	"context"
	"crypto/subtle"
	"embed"
	"errors"
	"fmt"
	"html/template"
	"log/slog"
	"net/http"
	"net/url"
	"slices"
	"time"

	"github.com/becloudless/becloudless/docker/misc/app-su/internal/lease"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/oidc"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/registry"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/session"
)

const (
	sessionCookieName   = "su_session"
	loginCookieName     = "su_login"
	sessionPurpose      = "session"
	loginPurpose        = "login"
	sessionLifetime     = 10 * time.Minute
	loginStateLifetime  = 10 * time.Minute
	requestTimeout      = 30 * time.Second
	maxFormBytes        = 4 << 10
	contentSecurityRule = "default-src 'none'; img-src 'self'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'"
)

//go:embed templates/index.html
var templateFiles embed.FS

//go:embed static/logo.svg
var logoSVG []byte

var indexTemplate = template.Must(template.ParseFS(templateFiles, "templates/index.html"))

type Elevator interface {
	Active(ctx context.Context, userID string) (map[string]time.Time, error)
	Grant(ctx context.Context, userID string, appID string) (time.Time, error)
	Drop(ctx context.Context, userID string, appID string) error
	Stats() lease.Stats
}

type Authenticator interface {
	AuthorizationURL(ctx context.Context, state string, nonce string) (string, error)
	Authenticate(ctx context.Context, code string, expectedNonce string, loginStart time.Time) (oidc.Identity, error)
	VerifyToken(ctx context.Context, rawIDToken string) (oidc.Identity, error)
}

type Server struct {
	registry      *registry.Registry
	elevator      Elevator
	authenticator Authenticator
	codec         *session.Codec
	publicURL     *url.URL
	logger        *slog.Logger
	now           func() time.Time
}

func NewServer(appRegistry *registry.Registry, elevator Elevator, authenticator Authenticator, codec *session.Codec, publicURL *url.URL, logger *slog.Logger) *Server {
	return &Server{registry: appRegistry, elevator: elevator, authenticator: authenticator, codec: codec, publicURL: publicURL, logger: logger, now: time.Now}
}

func (server *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", server.handleIndex)
	mux.HandleFunc("GET /login", server.handleLogin)
	mux.HandleFunc("GET /callback", server.handleCallback)
	mux.HandleFunc("POST /elevate/{id}", server.handleElevate)
	mux.HandleFunc("POST /drop/{id}", server.handleDrop)
	mux.HandleFunc("GET /api/apps", server.handleAPIApps)
	mux.HandleFunc("PUT /api/leases/{id}", server.handleAPIElevate)
	mux.HandleFunc("DELETE /api/leases/{id}", server.handleAPIDrop)
	mux.HandleFunc("GET /healthz", func(writer http.ResponseWriter, _ *http.Request) { writer.WriteHeader(http.StatusNoContent) })
	mux.HandleFunc("GET /metrics", server.handleMetrics)
	mux.HandleFunc("GET /logo.svg", handleLogo)

	crossOriginProtection := http.NewCrossOriginProtection()
	if err := crossOriginProtection.AddTrustedOrigin(server.publicURL.Scheme + "://" + server.publicURL.Host); err != nil {
		panic(err)
	}
	return securityHeaders(crossOriginProtection.Handler(mux))
}

// handleLogo serves the logo of the page, the icon of the tab, and the one homer shows: public, it carries nothing about the users.
func handleLogo(writer http.ResponseWriter, _ *http.Request) {
	headers := writer.Header()
	headers.Set("Content-Type", "image/svg+xml")
	headers.Set("Cache-Control", "public, max-age=86400")
	_, _ = writer.Write(logoSVG)
}

func securityHeaders(next http.Handler) http.Handler {
	return http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		headers := writer.Header()
		headers.Set("Content-Security-Policy", contentSecurityRule)
		headers.Set("X-Content-Type-Options", "nosniff")
		headers.Set("Referrer-Policy", "no-referrer")
		headers.Set("Cache-Control", "no-store")
		next.ServeHTTP(writer, request)
	})
}

type userSession struct {
	UserID    string   `json:"u"`
	Groups    []string `json:"g"`
	CSRFToken string   `json:"c"`
}

type loginState struct {
	State string `json:"s"`
	Nonce string `json:"n"`
	// Started is the start of the login (unix seconds): the user must authenticate after it (`prompt=login`).
	Started int64 `json:"t"`
}

func (server *Server) handleLogin(writer http.ResponseWriter, request *http.Request) {
	state, stateErr := session.RandomToken()
	nonce, nonceErr := session.RandomToken()
	if err := errors.Join(stateErr, nonceErr); err != nil {
		server.fail(writer, "login", err, http.StatusInternalServerError)
		return
	}
	sealed, err := server.codec.Seal(loginPurpose, loginState{State: state, Nonce: nonce, Started: time.Now().Unix()}, loginStateLifetime)
	if err != nil {
		server.fail(writer, "login", err, http.StatusInternalServerError)
		return
	}
	authorizationURL, err := server.authenticator.AuthorizationURL(request.Context(), state, nonce)
	if err != nil {
		server.fail(writer, "login", err, http.StatusBadGateway)
		return
	}

	server.setCookie(writer, loginCookieName, sealed, loginStateLifetime)
	http.Redirect(writer, request, authorizationURL, http.StatusSeeOther)
}

func (server *Server) handleCallback(writer http.ResponseWriter, request *http.Request) {
	var expected loginState
	loginCookie, err := request.Cookie(loginCookieName)
	if err != nil || server.codec.Open(loginPurpose, loginCookie.Value, &expected) != nil {
		http.Error(writer, "login expired, try again", http.StatusBadRequest)
		return
	}
	query := request.URL.Query()
	if subtle.ConstantTimeCompare([]byte(query.Get("state")), []byte(expected.State)) != 1 {
		http.Error(writer, "invalid login response", http.StatusBadRequest)
		return
	}
	if query.Get("error") == "access_denied" {
		http.Error(writer, "access denied: your user is not allowed to elevate (needs the lldap group su_all or su_<app>)", http.StatusForbidden)
		return
	}
	if query.Get("code") == "" {
		http.Error(writer, "invalid login response", http.StatusBadRequest)
		return
	}

	identity, err := server.authenticator.Authenticate(request.Context(), query.Get("code"), expected.Nonce, time.Unix(expected.Started, 0))
	if err != nil {
		server.fail(writer, "callback", err, http.StatusBadGateway)
		return
	}
	csrfToken, err := session.RandomToken()
	if err != nil {
		server.fail(writer, "callback", err, http.StatusInternalServerError)
		return
	}
	sealed, err := server.codec.Seal(sessionPurpose, userSession{UserID: identity.UserID, Groups: identity.Groups, CSRFToken: csrfToken}, sessionLifetime)
	if err != nil {
		server.fail(writer, "callback", err, http.StatusInternalServerError)
		return
	}

	server.clearCookie(writer, loginCookieName)
	server.setCookie(writer, sessionCookieName, sealed, sessionLifetime)
	http.Redirect(writer, request, "/", http.StatusSeeOther)
}

type appView struct {
	ID        string
	Hint      string
	Elevated  bool
	TimeLeft  string
	ExpiresAt string
}

// formatTimeLeft is the time before the end of a lease, rounded up to the minute (the page is rendered once, there is no live countdown:
// the content security policy forbids scripts).
func formatTimeLeft(left time.Duration) string {
	minutes := int((left + time.Minute - 1) / time.Minute)
	switch {
	case minutes <= 0:
		return "ending"
	case minutes < 60:
		return fmt.Sprintf("%d min left", minutes)
	case minutes%60 == 0:
		return fmt.Sprintf("%d h left", minutes/60)
	}
	return fmt.Sprintf("%d h %02d min left", minutes/60, minutes%60)
}

func (server *Server) handleIndex(writer http.ResponseWriter, request *http.Request) {
	current, ok := server.currentSession(request)
	if !ok {
		http.Redirect(writer, request, "/login", http.StatusSeeOther)
		return
	}

	ctx, cancel := context.WithTimeout(request.Context(), requestTimeout)
	defer cancel()
	active, err := server.elevator.Active(ctx, current.UserID)
	if err != nil {
		server.fail(writer, "index", err, http.StatusBadGateway)
		return
	}

	views := []appView{}
	for _, app := range server.registry.Apps() {
		if !app.IsElevatableBy(current.Groups) {
			continue
		}
		view := appView{ID: app.ID, Hint: app.Hint}
		if expiresAt, elevated := active[app.ID]; elevated {
			view.Elevated = true
			view.TimeLeft = formatTimeLeft(expiresAt.Sub(server.now()))
			view.ExpiresAt = expiresAt.UTC().Format("15:04 UTC")
		}
		views = append(views, view)
	}

	writer.Header().Set("Content-Type", "text/html; charset=utf-8")
	err = indexTemplate.Execute(writer, map[string]any{
		"UserID":    current.UserID,
		"Apps":      views,
		"CSRFToken": current.CSRFToken,
		"Duration":  lease.ElevationDuration.String(),
	})
	if err != nil {
		server.logger.Error("render index", "error", err)
	}
}

func (server *Server) handleElevate(writer http.ResponseWriter, request *http.Request) {
	current, app, ok := server.authorizeAction(writer, request)
	if !ok {
		return
	}

	ctx, cancel := context.WithTimeout(request.Context(), requestTimeout)
	defer cancel()
	expiresAt, err := server.elevator.Grant(ctx, current.UserID, app.ID)
	if err != nil {
		server.fail(writer, "elevate", err, http.StatusBadGateway)
		return
	}
	server.logger.Info("elevate requested", "user", current.UserID, "app", app.ID, "expiresAt", expiresAt,
		"remoteAddr", request.RemoteAddr, "forwardedFor", request.Header.Get("X-Forwarded-For"))
	http.Redirect(writer, request, app.ElevationRedirectURL(), http.StatusSeeOther)
}

func (server *Server) handleDrop(writer http.ResponseWriter, request *http.Request) {
	current, app, ok := server.authorizeAction(writer, request)
	if !ok {
		return
	}

	ctx, cancel := context.WithTimeout(request.Context(), requestTimeout)
	defer cancel()
	if err := server.elevator.Drop(ctx, current.UserID, app.ID); err != nil {
		server.fail(writer, "drop", err, http.StatusBadGateway)
		return
	}
	http.Redirect(writer, request, "/", http.StatusSeeOther)
}

// The user is always the one of the session, never a request parameter.
func (server *Server) authorizeAction(writer http.ResponseWriter, request *http.Request) (userSession, registry.App, bool) {
	current, ok := server.currentSession(request)
	if !ok {
		http.Redirect(writer, request, "/login", http.StatusSeeOther)
		return userSession{}, registry.App{}, false
	}
	request.Body = http.MaxBytesReader(writer, request.Body, maxFormBytes)
	if err := request.ParseForm(); err != nil ||
		subtle.ConstantTimeCompare([]byte(request.PostForm.Get("csrf")), []byte(current.CSRFToken)) != 1 {
		http.Error(writer, "invalid form", http.StatusBadRequest)
		return userSession{}, registry.App{}, false
	}
	app, found := server.registry.Find(request.PathValue("id"))
	if !found {
		http.NotFound(writer, request)
		return userSession{}, registry.App{}, false
	}
	if !app.IsElevatableBy(current.Groups) {
		server.logger.Warn("elevation denied", "user", current.UserID, "app", app.ID)
		http.Error(writer, "forbidden", http.StatusForbidden)
		return userSession{}, registry.App{}, false
	}
	return current, app, true
}

func (server *Server) handleMetrics(writer http.ResponseWriter, _ *http.Request) {
	stats := server.elevator.Stats()
	writer.Header().Set("Content-Type", "text/plain; version=0.0.4")
	fmt.Fprintf(writer, "# TYPE app_su_active_leases gauge\napp_su_active_leases %d\n", stats.ActiveLeaseCount)
	fmt.Fprintf(writer, "# TYPE app_su_reconcile_failures_total counter\napp_su_reconcile_failures_total %d\n", stats.ReconcileFailureCount)
	lastSuccess := int64(0)
	if !stats.LastSuccessfulReconcile.IsZero() {
		lastSuccess = stats.LastSuccessfulReconcile.Unix()
	}
	fmt.Fprintf(writer, "# TYPE app_su_last_successful_reconcile_timestamp_seconds gauge\napp_su_last_successful_reconcile_timestamp_seconds %d\n", lastSuccess)
}

func (server *Server) currentSession(request *http.Request) (userSession, bool) {
	cookie, err := request.Cookie(sessionCookieName)
	if err != nil {
		return userSession{}, false
	}
	var current userSession
	if server.codec.Open(sessionPurpose, cookie.Value, &current) != nil || current.UserID == "" || current.CSRFToken == "" {
		return userSession{}, false
	}
	current.Groups = slices.Clone(current.Groups)
	return current, true
}

// Lax, not Strict: the callback is a redirect from another site, and a Strict cookie would be dropped along the redirect chain.
func (server *Server) setCookie(writer http.ResponseWriter, name string, value string, lifetime time.Duration) {
	http.SetCookie(writer, &http.Cookie{
		Name:     name,
		Value:    value,
		Path:     "/",
		MaxAge:   int(lifetime.Seconds()),
		HttpOnly: true,
		Secure:   server.publicURL.Scheme == "https",
		SameSite: http.SameSiteLaxMode,
	})
}

func (server *Server) clearCookie(writer http.ResponseWriter, name string) {
	http.SetCookie(writer, &http.Cookie{
		Name:     name,
		Path:     "/",
		MaxAge:   -1,
		HttpOnly: true,
		Secure:   server.publicURL.Scheme == "https",
		SameSite: http.SameSiteLaxMode,
	})
}

func (server *Server) fail(writer http.ResponseWriter, operation string, err error, statusCode int) {
	server.logger.Error("request failed", "operation", operation, "error", err)
	http.Error(writer, http.StatusText(statusCode), statusCode)
}
