// pushprox-auth stands in front of the proxy of PushProx: it authenticates the clients by the SSH host key of their machine,
// see internal/auth. It has no account and no secret.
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
	"syscall"
	"time"

	"github.com/becloudless/becloudless/docker/misc/pushprox-auth/internal/auth"
)

const refreshInterval = time.Minute

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	if err := run(logger); err != nil {
		logger.Error("pushprox-auth stopped", "error", err)
		os.Exit(1)
	}
}

func env(name, fallback string) (string, error) {
	if value := os.Getenv(name); value != "" {
		return value, nil
	}
	if fallback == "" {
		return "", fmt.Errorf("%s is required", name)
	}
	return fallback, nil
}

func run(logger *slog.Logger) error {
	// DOMAIN is the public name of the proxy, the one the clients sign
	domain, domainErr := env("DOMAIN", "")
	// REPOSITORY_URL is the folder of the artifacts of the GitRepository of the infra repository
	repositoryURL, repositoryErr := env("REPOSITORY_URL", "")
	upstreamURL, upstreamErr := env("UPSTREAM_URL", "http://pushprox:8080")
	prefix, prefixErr := env("SECRETS_PREFIX", "nixos/")
	listenAddress, listenErr := env("LISTEN_ADDRESS", ":8080")
	if err := errors.Join(domainErr, repositoryErr, upstreamErr, prefixErr, listenErr); err != nil {
		return err
	}
	upstream, err := url.Parse(upstreamURL)
	if err != nil {
		return err
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	handler := auth.NewHandler(domain, upstream, logger)
	repository := auth.Repository{URL: repositoryURL, Prefix: prefix, Client: &http.Client{Timeout: time.Minute}}
	go refresh(ctx, repository, handler, logger)

	server := &http.Server{
		Addr:              listenAddress,
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       2 * time.Minute,
		// no write timeout: the poll of a client is answered at the next scrape
	}
	serverFailure := make(chan error, 1)
	go func() { serverFailure <- server.ListenAndServe() }()
	logger.Info("pushprox-auth started", "address", listenAddress, "domain", domain, "upstream", upstreamURL)

	select {
	case err := <-serverFailure:
		return err
	case <-ctx.Done():
		return server.Close()
	}
}

// refresh keeps the allowed keys of the last successful read.
func refresh(ctx context.Context, repository auth.Repository, handler *auth.Handler, logger *slog.Logger) {
	count := -1
	for {
		recipients, err := repository.Recipients(ctx)
		wait := refreshInterval
		switch {
		case err != nil:
			logger.Error("reading the recipients", "error", err)
			wait = 10 * time.Second
		default:
			handler.Allow(recipients)
			if len(recipients) != count {
				count = len(recipients)
				logger.Info("allowed keys", "count", count)
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
	}
}
