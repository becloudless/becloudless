package main

import (
	"context"
	"fmt"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/becloudless/becloudless/docker/misc/app-su/internal/lease"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/lldap"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/oidc"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/registry"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/session"
	"github.com/becloudless/becloudless/docker/misc/app-su/internal/web"
)

const (
	reconcileInterval       = 30 * time.Second
	shutdownTimeout         = 10 * time.Second
	defaultListenAddress    = ":8080"
	defaultRegistryFilePath = "/config/registry.json"
	defaultCLIClientID      = "su-cli"
)

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	if err := run(logger); err != nil {
		logger.Error("app-su stopped", "error", err)
		os.Exit(1)
	}
}

func run(logger *slog.Logger) error {
	environment, err := readEnvironment()
	if err != nil {
		return err
	}

	appRegistry, err := registry.Load(environment.registryFilePath)
	if err != nil {
		return err
	}
	codec, err := session.NewCodec(environment.sessionSecret)
	if err != nil {
		return err
	}
	publicURL, err := url.Parse(environment.publicURL)
	if err != nil || publicURL.Host == "" {
		return fmt.Errorf("PUBLIC_URL %q is not an absolute URL", environment.publicURL)
	}

	directory := lldap.NewClient(environment.lldapURL, environment.lldapUsername, environment.lldapPassword)
	manager := lease.NewManager(directory, appRegistry, lease.ElevationDuration, logger)
	authenticator := oidc.NewClient(oidc.Config{
		IssuerURL:    environment.oidcIssuerURL,
		ClientID:     environment.oidcClientID,
		ClientSecret: environment.oidcClientSecret,
		RedirectURL:  publicURL.JoinPath("callback").String(),
		CLIClientID:  environment.oidcCLIClientID,
	})
	server := &http.Server{
		Addr:              environment.listenAddress,
		Handler:           web.NewServer(appRegistry, manager, authenticator, codec, publicURL, logger).Handler(),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      60 * time.Second,
		IdleTimeout:       2 * time.Minute,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	go reconcileForever(ctx, manager, logger)

	serverErrors := make(chan error, 1)
	go func() { serverErrors <- server.ListenAndServe() }()
	logger.Info("app-su started", "address", environment.listenAddress, "apps", len(appRegistry.Apps()))

	select {
	case err := <-serverErrors:
		return err
	case <-ctx.Done():
	}
	shutdownContext, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
	defer cancel()
	return server.Shutdown(shutdownContext)
}

func reconcileForever(ctx context.Context, manager *lease.Manager, logger *slog.Logger) {
	ticker := time.NewTicker(reconcileInterval)
	defer ticker.Stop()
	for {
		if err := manager.Reconcile(ctx); err != nil && ctx.Err() == nil {
			logger.Error("reconcile failed", "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

type environment struct {
	listenAddress           string
	publicURL               string
	registryFilePath        string
	sessionSecret           string
	oidcIssuerURL           string
	oidcClientID            string
	oidcClientSecret        string
	oidcCLIClientID         string
	lldapURL                string
	lldapUsername           string
	lldapPassword           string
}

func readEnvironment() (environment, error) {
	var missing []string
	required := func(name string) string {
		value := os.Getenv(name)
		if value == "" {
			missing = append(missing, name)
		}
		return value
	}
	optional := func(name string, fallback string) string {
		if value := os.Getenv(name); value != "" {
			return value
		}
		return fallback
	}

	values := environment{
		listenAddress:    optional("LISTEN_ADDRESS", defaultListenAddress),
		registryFilePath: optional("REGISTRY_FILE", defaultRegistryFilePath),
		publicURL:        required("PUBLIC_URL"),
		sessionSecret:    required("SESSION_SECRET"),
		oidcIssuerURL:    required("OIDC_ISSUER_URL"),
		oidcClientID:     required("OIDC_CLIENT_ID"),
		oidcClientSecret: required("OIDC_CLIENT_SECRET"),
		oidcCLIClientID:  optional("OIDC_CLI_CLIENT_ID", defaultCLIClientID),
		lldapURL:         required("LLDAP_URL"),
		lldapUsername:    required("LLDAP_USERNAME"),
		lldapPassword:    required("LLDAP_PASSWORD"),
	}
	if len(missing) > 0 {
		return environment{}, fmt.Errorf("missing environment variables: %v", missing)
	}
	return values, nil
}
