package proxy

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strings"
	"time"
)

const (
	maxRequestBodyBytes    = 8 << 20
	upstreamResponseWindow = 5 * time.Minute
)

type Config struct {
	UpstreamURL           *url.URL
	UpstreamBasicUsername string
	UpstreamBasicPassword string
	// UserHeader is the header that carries the verified username to the upstream (none when empty).
	UserHeader string
}

type identityContextKey struct{}

// NewHandler proxies the requests that carry a valid id token as `Authorization: Bearer`. The credentials of the client never
// reach the upstream: it only gets the ones of the configuration.
func NewHandler(config Config, verifier *Verifier, logger *slog.Logger) http.Handler {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.ResponseHeaderTimeout = upstreamResponseWindow

	reverseProxy := &httputil.ReverseProxy{
		Transport: transport,
		Rewrite: func(proxyRequest *httputil.ProxyRequest) {
			proxyRequest.SetURL(config.UpstreamURL)
			proxyRequest.Out.Header.Del("Authorization")
			proxyRequest.Out.Header.Del("Cookie")
			if config.UpstreamBasicUsername != "" {
				proxyRequest.Out.SetBasicAuth(config.UpstreamBasicUsername, config.UpstreamBasicPassword)
			}
			if config.UserHeader != "" {
				identity, _ := proxyRequest.In.Context().Value(identityContextKey{}).(Identity)
				proxyRequest.Out.Header.Set(config.UserHeader, identity.Username)
			}
		},
		ErrorHandler: func(writer http.ResponseWriter, request *http.Request, err error) {
			logger.Error("upstream request failed", "method", request.Method, "path", request.URL.Path, "error", err)
			http.Error(writer, "bad gateway", http.StatusBadGateway)
		},
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(writer http.ResponseWriter, _ *http.Request) {
		_, _ = writer.Write([]byte("ok"))
	})
	mux.HandleFunc("/", func(writer http.ResponseWriter, request *http.Request) {
		rawIDToken, found := bearerToken(request)
		if !found {
			writer.Header().Set("WWW-Authenticate", "Bearer")
			http.Error(writer, "missing bearer token", http.StatusUnauthorized)
			return
		}
		identity, err := verifier.Verify(request.Context(), rawIDToken)
		switch {
		case errors.Is(err, ErrUnavailable):
			logger.Error("token not verified", "error", err)
			http.Error(writer, "identity provider unavailable", http.StatusServiceUnavailable)
			return
		case errors.Is(err, ErrForbidden):
			logger.Warn("request denied", "error", err, "method", request.Method, "path", request.URL.Path)
			http.Error(writer, "forbidden", http.StatusForbidden)
			return
		case err != nil:
			logger.Warn("request unauthorized", "error", err, "method", request.Method, "path", request.URL.Path)
			writer.Header().Set("WWW-Authenticate", `Bearer error="invalid_token"`)
			http.Error(writer, "invalid token", http.StatusUnauthorized)
			return
		}

		logger.Info("request proxied", "user", identity.Username, "method", request.Method, "path", request.URL.Path)
		request.Body = http.MaxBytesReader(writer, request.Body, maxRequestBodyBytes)
		reverseProxy.ServeHTTP(writer, request.WithContext(context.WithValue(request.Context(), identityContextKey{}, identity)))
	})
	return mux
}

func bearerToken(request *http.Request) (string, bool) {
	scheme, token, found := strings.Cut(request.Header.Get("Authorization"), " ")
	token = strings.TrimSpace(token)
	return token, found && strings.EqualFold(scheme, "Bearer") && token != ""
}
