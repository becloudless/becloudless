package oidclogin

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/n0rad/go-erlog/data"
	"github.com/n0rad/go-erlog/errs"
	"github.com/n0rad/go-erlog/logs"
)

const expiryMargin = time.Minute

// CachedLogin returns the id token of a previous login while it is valid, else it logs in and keeps the token in the cache directory of
// the user (mode 0600). The token is only a bearer for the API of an app: the server checks it, the cache is never trusted for more.
func CachedLogin(ctx context.Context, options Options) (string, error) {
	file, err := cacheFile(options)
	if err != nil {
		logs.WithE(err).Warn("No cache for the login")
		return Login(ctx, options)
	}
	if content, err := os.ReadFile(file); err == nil {
		if token := strings.TrimSpace(string(content)); tokenIsValid(token, time.Now()) {
			return token, nil
		}
	}

	token, err := Login(ctx, options)
	if err != nil {
		return "", err
	}
	if err := writeCache(file, token); err != nil {
		logs.WithE(err).Warn("Failed to keep the login in the cache")
	}
	return token, nil
}

func cacheFile(options Options) (string, error) {
	directory, err := os.UserCacheDir()
	if err != nil {
		return "", errs.WithE(err, "Failed to find the cache directory")
	}
	sum := sha256.Sum256([]byte(options.IssuerURL + " " + options.ClientID))
	return filepath.Join(directory, "bcl", "oidc", hex.EncodeToString(sum[:8])+".token"), nil
}

func writeCache(file string, token string) error {
	if err := os.MkdirAll(filepath.Dir(file), 0o700); err != nil {
		return errs.WithEF(err, data.WithField("file", file), "Failed to create the cache directory")
	}
	if err := os.WriteFile(file, []byte(token), 0o600); err != nil {
		return errs.WithEF(err, data.WithField("file", file), "Failed to write the cache")
	}
	return nil
}

// tokenIsValid reads the expiry of the JWT without checking its signature: only to know when to log in again.
func tokenIsValid(token string, now time.Time) bool {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return false
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return false
	}
	var claims struct {
		Expiry int64 `json:"exp"`
	}
	if err := json.Unmarshal(payload, &claims); err != nil || claims.Expiry == 0 {
		return false
	}
	return time.Unix(claims.Expiry, 0).After(now.Add(expiryMargin))
}
