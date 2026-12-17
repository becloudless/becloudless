package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/becloudless/becloudless/docker/misc/oidc-proxy/internal/proxy"
)

const (
	defaultListenAddress = ":8080"
	shutdownTimeout      = 10 * time.Second
)

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	if err := run(logger); err != nil {
		logger.Error("oidc-proxy stopped", "error", err)
		os.Exit(1)
	}
}

func run(logger *slog.Logger) error {
	listenAddress := os.Getenv("LISTEN_ADDRESS")
	if listenAddress == "" {
		listenAddress = defaultListenAddress
	}
	config, verifier, err := readConfiguration()
	if err != nil {
		return err
	}

	server := &http.Server{
		Addr:              listenAddress,
		Handler:           proxy.NewHandler(config, verifier, logger),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       2 * time.Minute,
		// no write timeout: the upstream may take minutes to answer
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	serverFailure := make(chan error, 1)
	go func() { serverFailure <- server.ListenAndServe() }()
	logger.Info("oidc-proxy started", "address", listenAddress, "upstream", config.UpstreamURL.String())

	select {
	case err := <-serverFailure:
		return err
	case <-ctx.Done():
	}
	shutdownContext, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
	defer cancel()
	if err := server.Shutdown(shutdownContext); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

func readConfiguration() (proxy.Config, *proxy.Verifier, error) {
	upstreamURL, err := url.Parse(os.Getenv("UPSTREAM_URL"))
	if err != nil || upstreamURL.Host == "" {
		return proxy.Config{}, nil, fmt.Errorf("UPSTREAM_URL %q is not an absolute URL", os.Getenv("UPSTREAM_URL"))
	}
	issuerURL := os.Getenv("OIDC_ISSUER_URL")
	clientIDs := splitList(os.Getenv("OIDC_CLIENT_IDS"))
	allowedGroups := splitList(os.Getenv("ALLOWED_GROUPS"))
	if issuerURL == "" || len(clientIDs) == 0 || len(allowedGroups) == 0 {
		return proxy.Config{}, nil, errors.New("OIDC_ISSUER_URL, OIDC_CLIENT_IDS and ALLOWED_GROUPS are required")
	}
	basicUsername := os.Getenv("UPSTREAM_BASIC_USERNAME")
	basicPassword := os.Getenv("UPSTREAM_BASIC_PASSWORD")
	if (basicUsername == "") != (basicPassword == "") {
		return proxy.Config{}, nil, errors.New("UPSTREAM_BASIC_USERNAME and UPSTREAM_BASIC_PASSWORD go together")
	}

	config := proxy.Config{
		UpstreamURL:           upstreamURL,
		UpstreamBasicUsername: basicUsername,
		UpstreamBasicPassword: basicPassword,
		UserHeader:            os.Getenv("USER_HEADER"),
	}
	return config, proxy.NewVerifier(issuerURL, clientIDs, allowedGroups), nil
}

func splitList(value string) []string {
	var items []string
	for _, item := range strings.Split(value, ",") {
		if item = strings.TrimSpace(item); item != "" {
			items = append(items, item)
		}
	}
	return items
}
