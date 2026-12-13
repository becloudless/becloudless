package oidc

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"

	gooidc "github.com/coreos/go-oidc/v3/oidc"
	"golang.org/x/oauth2"
)

type Config struct {
	IssuerURL    string
	ClientID     string
	ClientSecret string
	RedirectURL  string
	// CLIClientID is the public client of the `bcl su` command: its id_token (with the groups in the claims) is accepted by the API.
	CLIClientID string
}

type Identity struct {
	UserID string
	Groups []string
}

// The provider is discovered on first use: revoking leases must not depend on the availability of Authelia at startup.
type Client struct {
	config Config

	mutex    sync.Mutex
	provider *gooidc.Provider
}

func NewClient(config Config) *Client {
	return &Client{config: config}
}

func (client *Client) AuthorizationURL(ctx context.Context, state string, nonce string) (string, error) {
	provider, err := client.discoveredProvider(ctx)
	if err != nil {
		return "", err
	}
	return client.oauthConfig(provider).AuthCodeURL(state, gooidc.Nonce(nonce)), nil
}

// The groups come from the userinfo endpoint: Authelia does not put them in the ID token by default.
func (client *Client) Authenticate(ctx context.Context, code string, expectedNonce string) (Identity, error) {
	provider, err := client.discoveredProvider(ctx)
	if err != nil {
		return Identity{}, err
	}

	token, err := client.oauthConfig(provider).Exchange(ctx, code)
	if err != nil {
		return Identity{}, fmt.Errorf("exchange code: %w", err)
	}
	rawIDToken, _ := token.Extra("id_token").(string)
	if rawIDToken == "" {
		return Identity{}, errors.New("no id_token in the token response")
	}
	idToken, err := provider.Verifier(&gooidc.Config{ClientID: client.config.ClientID}).Verify(ctx, rawIDToken)
	if err != nil {
		return Identity{}, fmt.Errorf("verify id_token: %w", err)
	}
	if idToken.Nonce != expectedNonce {
		return Identity{}, errors.New("nonce mismatch")
	}

	userInfo, err := provider.UserInfo(ctx, oauth2.StaticTokenSource(token))
	if err != nil {
		return Identity{}, fmt.Errorf("userinfo: %w", err)
	}
	if userInfo.Subject != idToken.Subject {
		return Identity{}, errors.New("userinfo subject does not match the id_token")
	}
	var claims struct {
		PreferredUsername string   `json:"preferred_username"`
		Groups            []string `json:"groups"`
	}
	if err := userInfo.Claims(&claims); err != nil {
		return Identity{}, fmt.Errorf("userinfo claims: %w", err)
	}
	if claims.PreferredUsername == "" {
		return Identity{}, errors.New("no preferred_username in the userinfo")
	}
	return Identity{UserID: strings.ToLower(claims.PreferredUsername), Groups: claims.Groups}, nil
}

// VerifyToken checks the id_token of the CLI client (signature, issuer, audience, expiry) and reads the user and the groups in its claims.
func (client *Client) VerifyToken(ctx context.Context, rawIDToken string) (Identity, error) {
	if client.config.CLIClientID == "" {
		return Identity{}, errors.New("the CLI client is not configured")
	}
	provider, err := client.discoveredProvider(ctx)
	if err != nil {
		return Identity{}, err
	}
	idToken, err := provider.Verifier(&gooidc.Config{ClientID: client.config.CLIClientID}).Verify(ctx, rawIDToken)
	if err != nil {
		return Identity{}, fmt.Errorf("verify id_token: %w", err)
	}
	var claims struct {
		PreferredUsername string   `json:"preferred_username"`
		Groups            []string `json:"groups"`
	}
	if err := idToken.Claims(&claims); err != nil {
		return Identity{}, fmt.Errorf("id_token claims: %w", err)
	}
	if claims.PreferredUsername == "" {
		return Identity{}, errors.New("no preferred_username in the id_token")
	}
	return Identity{UserID: strings.ToLower(claims.PreferredUsername), Groups: claims.Groups}, nil
}

func (client *Client) discoveredProvider(ctx context.Context) (*gooidc.Provider, error) {
	client.mutex.Lock()
	defer client.mutex.Unlock()
	if client.provider != nil {
		return client.provider, nil
	}
	provider, err := gooidc.NewProvider(ctx, client.config.IssuerURL)
	if err != nil {
		return nil, fmt.Errorf("oidc discovery: %w", err)
	}
	client.provider = provider
	return provider, nil
}

func (client *Client) oauthConfig(provider *gooidc.Provider) *oauth2.Config {
	return &oauth2.Config{
		ClientID:     client.config.ClientID,
		ClientSecret: client.config.ClientSecret,
		RedirectURL:  client.config.RedirectURL,
		Endpoint:     provider.Endpoint(),
		Scopes:       []string{gooidc.ScopeOpenID, "profile", "email", "groups"},
	}
}
