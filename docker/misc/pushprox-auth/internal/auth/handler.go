package auth

import (
	"log/slog"
	"net/http"
	"net/http/httputil"
	"net/url"
	"sync/atomic"
	"time"
)

// Handler forwards the requests of the clients of pushprox whose token is signed by an allowed key. Only their two paths
// are forwarded: the proxy also serves the scrapes of Prometheus and the list of the clients.
type Handler struct {
	domain  string
	proxy   *httputil.ReverseProxy
	logger  *slog.Logger
	allowed atomic.Pointer[map[string]bool]
	now     func() time.Time
}

// NewHandler returns a handler that refuses everything until Allow is called.
func NewHandler(domain string, upstream *url.URL, logger *slog.Logger) *Handler {
	return &Handler{
		domain: domain,
		logger: logger,
		now:    time.Now,
		proxy: &httputil.ReverseProxy{Rewrite: func(request *httputil.ProxyRequest) {
			request.SetURL(upstream)
			request.Out.Header.Del("Authorization")
		}},
	}
}

// Allow replaces the age recipients that are accepted.
func (h *Handler) Allow(recipients map[string]bool) {
	h.allowed.Store(&recipients)
}

func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost || r.URL.Host != "" || (r.URL.Path != "/poll" && r.URL.Path != "/push") {
		http.NotFound(w, r)
		return
	}
	allowed := h.allowed.Load()
	if allowed == nil {
		http.Error(w, "the allowed keys are not loaded yet", http.StatusServiceUnavailable)
		return
	}
	expiry, token, ok := r.BasicAuth()
	if !ok {
		w.Header().Set("WWW-Authenticate", `Basic realm="pushprox"`)
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	recipient, err := Verify(h.domain, expiry, token, h.now())
	if err != nil {
		h.logger.Warn("refused", "reason", err.Error())
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if !(*allowed)[recipient] {
		h.logger.Warn("refused", "reason", "the key is not a recipient of the repository", "recipient", recipient)
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	h.proxy.ServeHTTP(w, r)
}
