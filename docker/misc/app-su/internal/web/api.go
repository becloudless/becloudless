package web

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"time"

	"github.com/becloudless/becloudless/docker/misc/app-su/internal/oidc"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/registry"
)

type apiApp struct {
	ID        string     `json:"id"`
	Elevated  bool       `json:"elevated"`
	ExpiresAt *time.Time `json:"expiresAt,omitempty"`
}

type apiLease struct {
	App       string    `json:"app"`
	ExpiresAt time.Time `json:"expiresAt"`
}

// The API is for the `bcl su` command: the user is the one of the id_token of the public client of the CLI, never a request parameter.
// The bearer token is not a cookie, so the cross-origin protection of the browser actions does not apply.
func (server *Server) bearerIdentity(writer http.ResponseWriter, request *http.Request) (oidc.Identity, bool) {
	scheme, token, found := strings.Cut(request.Header.Get("Authorization"), " ")
	if !found || !strings.EqualFold(scheme, "Bearer") || token == "" {
		writer.Header().Set("WWW-Authenticate", "Bearer")
		http.Error(writer, "unauthorized", http.StatusUnauthorized)
		return oidc.Identity{}, false
	}
	ctx, cancel := context.WithTimeout(request.Context(), requestTimeout)
	defer cancel()
	identity, err := server.authenticator.VerifyToken(ctx, token)
	if err != nil || identity.UserID == "" {
		server.logger.Warn("api token rejected", "error", err, "remoteAddr", request.RemoteAddr)
		writer.Header().Set("WWW-Authenticate", "Bearer error=\"invalid_token\"")
		http.Error(writer, "unauthorized", http.StatusUnauthorized)
		return oidc.Identity{}, false
	}
	return identity, true
}

func (server *Server) apiApp(writer http.ResponseWriter, request *http.Request, identity oidc.Identity) (registry.App, bool) {
	app, found := server.registry.Find(request.PathValue("id"))
	if !found {
		http.NotFound(writer, request)
		return registry.App{}, false
	}
	if !app.IsElevatableBy(identity.Groups) {
		server.logger.Warn("elevation denied", "user", identity.UserID, "app", app.ID)
		http.Error(writer, "forbidden", http.StatusForbidden)
		return registry.App{}, false
	}
	return app, true
}

func (server *Server) handleAPIApps(writer http.ResponseWriter, request *http.Request) {
	identity, ok := server.bearerIdentity(writer, request)
	if !ok {
		return
	}
	ctx, cancel := context.WithTimeout(request.Context(), requestTimeout)
	defer cancel()
	active, err := server.elevator.Active(ctx, identity.UserID)
	if err != nil {
		server.fail(writer, "api apps", err, http.StatusBadGateway)
		return
	}

	apps := []apiApp{}
	for _, app := range server.registry.Apps() {
		if !app.IsElevatableBy(identity.Groups) {
			continue
		}
		view := apiApp{ID: app.ID}
		if expiresAt, elevated := active[app.ID]; elevated {
			view.Elevated = true
			expiresAt = expiresAt.UTC()
			view.ExpiresAt = &expiresAt
		}
		apps = append(apps, view)
	}
	writeJSON(writer, http.StatusOK, apps)
}

func (server *Server) handleAPIElevate(writer http.ResponseWriter, request *http.Request) {
	identity, ok := server.bearerIdentity(writer, request)
	if !ok {
		return
	}
	app, ok := server.apiApp(writer, request, identity)
	if !ok {
		return
	}
	ctx, cancel := context.WithTimeout(request.Context(), requestTimeout)
	defer cancel()
	expiresAt, err := server.elevator.Grant(ctx, identity.UserID, app.ID)
	if err != nil {
		server.fail(writer, "api elevate", err, http.StatusBadGateway)
		return
	}
	server.logger.Info("elevate requested", "user", identity.UserID, "app", app.ID, "expiresAt", expiresAt, "via", "api",
		"remoteAddr", request.RemoteAddr, "forwardedFor", request.Header.Get("X-Forwarded-For"))
	writeJSON(writer, http.StatusOK, apiLease{App: app.ID, ExpiresAt: expiresAt.UTC()})
}

func (server *Server) handleAPIDrop(writer http.ResponseWriter, request *http.Request) {
	identity, ok := server.bearerIdentity(writer, request)
	if !ok {
		return
	}
	app, ok := server.apiApp(writer, request, identity)
	if !ok {
		return
	}
	ctx, cancel := context.WithTimeout(request.Context(), requestTimeout)
	defer cancel()
	if err := server.elevator.Drop(ctx, identity.UserID, app.ID); err != nil {
		server.fail(writer, "api drop", err, http.StatusBadGateway)
		return
	}
	writer.WriteHeader(http.StatusNoContent)
}

func writeJSON(writer http.ResponseWriter, statusCode int, value any) {
	writer.Header().Set("Content-Type", "application/json")
	writer.WriteHeader(statusCode)
	_ = json.NewEncoder(writer).Encode(value)
}
