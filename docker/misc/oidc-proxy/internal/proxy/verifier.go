package proxy

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"slices"
	"sync"
	"time"

	gooidc "github.com/coreos/go-oidc/v3/oidc"
)

var (
	ErrForbidden   = errors.New("user is not in an allowed group")
	ErrUnavailable = errors.New("identity provider is not reachable")
)

const discoveryTimeout = 10 * time.Second

type Identity struct {
	Username string
	Groups   []string
}

// Verifier checks the id tokens of one identity provider for a set of clients and allowed groups.
type Verifier struct {
	issuerURL        string
	allowedAudiences []string
	allowedGroups    []string

	mutex    sync.Mutex
	verifier *gooidc.IDTokenVerifier
}

func NewVerifier(issuerURL string, allowedAudiences []string, allowedGroups []string) *Verifier {
	return &Verifier{issuerURL: issuerURL, allowedAudiences: allowedAudiences, allowedGroups: allowedGroups}
}

// Verify checks the signature, the issuer, the expiry, the audience and the groups of the id token.
func (verifier *Verifier) Verify(ctx context.Context, rawIDToken string) (Identity, error) {
	idTokenVerifier, err := verifier.discoveredVerifier()
	if err != nil {
		return Identity{}, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	idToken, err := idTokenVerifier.Verify(ctx, rawIDToken)
	if err != nil {
		return Identity{}, fmt.Errorf("verify id_token: %w", err)
	}
	if !slices.ContainsFunc(idToken.Audience, func(audience string) bool { return slices.Contains(verifier.allowedAudiences, audience) }) {
		return Identity{}, fmt.Errorf("audience %v is not allowed", idToken.Audience)
	}

	var claims struct {
		PreferredUsername string   `json:"preferred_username"`
		Groups            []string `json:"groups"`
	}
	if err := idToken.Claims(&claims); err != nil {
		return Identity{}, fmt.Errorf("read id_token claims: %w", err)
	}
	if !slices.ContainsFunc(claims.Groups, func(group string) bool { return slices.Contains(verifier.allowedGroups, group) }) {
		return Identity{}, fmt.Errorf("%w (user %q)", ErrForbidden, claims.PreferredUsername)
	}
	username := claims.PreferredUsername
	if username == "" {
		username = idToken.Subject
	}
	return Identity{Username: username, Groups: claims.Groups}, nil
}

// discoveredVerifier retries the discovery at each call until it works: the provider may start after the proxy.
func (verifier *Verifier) discoveredVerifier() (*gooidc.IDTokenVerifier, error) {
	verifier.mutex.Lock()
	defer verifier.mutex.Unlock()
	if verifier.verifier != nil {
		return verifier.verifier, nil
	}
	// the keys are fetched later with this context: it must outlive the request
	ctx := gooidc.ClientContext(context.Background(), &http.Client{Timeout: discoveryTimeout})
	provider, err := gooidc.NewProvider(ctx, verifier.issuerURL)
	if err != nil {
		return nil, err
	}
	verifier.verifier = provider.Verifier(&gooidc.Config{SkipClientIDCheck: true})
	return verifier.verifier, nil
}
