package kube

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
)

func TestOIDCDomain(t *testing.T) {
	domain, err := OIDCDomain("flag.com", "config.com", "https://kube.server.com:6443")
	assert.NoError(t, err)
	assert.Equal(t, "flag.com", domain)

	domain, err = OIDCDomain("", "config.com", "https://kube.server.com:6443")
	assert.NoError(t, err)
	assert.Equal(t, "config.com", domain)

	domain, err = OIDCDomain("", "", "https://kube.server.com:6443")
	assert.NoError(t, err)
	assert.Equal(t, "server.com", domain)

	_, err = OIDCDomain("", "", "https://10.0.0.1:6443")
	assert.Error(t, err)
}

func TestOIDCSetCredentialsArgs(t *testing.T) {
	args := OIDCSetCredentialsArgs(OIDCIssuerURL("example.com"))

	assert.Contains(t, args, "--exec-arg=--oidc-issuer-url=https://authelia.example.com")
	assert.Contains(t, args, "--exec-arg=--oidc-client-id=kubernetes")
	assert.Contains(t, args, "--exec-arg=--oidc-extra-scope=profile")
	assert.Contains(t, args, "--exec-arg=--oidc-extra-scope=groups")
}

func TestCAFromSecrets(t *testing.T) {
	pem := "-----BEGIN CERTIFICATE-----\nabc\n-----END CERTIFICATE-----\n"

	ca, err := CAFromSecrets([]byte("ca_crt: |\n  -----BEGIN CERTIFICATE-----\n  abc\n  -----END CERTIFICATE-----\nca_key: |\n  -----BEGIN RSA PRIVATE KEY-----\n  x\n"))
	assert.NoError(t, err)
	assert.Equal(t, pem, string(ca))
	assert.NotContains(t, string(ca), "PRIVATE")

	_, err = CAFromSecrets([]byte("other: value\n"))
	assert.Error(t, err)

	_, err = CAFromSecrets([]byte("ca_crt: |\n  -----BEGIN RSA PRIVATE KEY-----\n  x\n"))
	assert.Error(t, err)
}

func TestFindCASecretFiles(t *testing.T) {
	root := t.TempDir()
	write := func(path string, content string) {
		full := filepath.Join(root, path)
		assert.NoError(t, os.MkdirAll(filepath.Dir(full), 0o755))
		assert.NoError(t, os.WriteFile(full, []byte(content), 0o644))
	}
	write("nixos/groups/kube/default.secrets.yaml", "ca_crt: ENC[x]\nca_key: ENC[y]\n")
	write("nixos/groups/other/default.secrets.yaml", "token: ENC[x]\n")
	write("OLD/flux/ca.secrets.yaml", "ca_crt: ENC[x]\n")
	write(".git/ca.secrets.yaml", "ca_crt: ENC[x]\n")
	write("nixos/groups/kube/notes.yaml", "ca_crt: ENC[x]\n")

	files, err := FindCASecretFiles(root)
	assert.NoError(t, err)
	assert.Equal(t, []string{filepath.Join(root, "nixos/groups/kube/default.secrets.yaml")}, files)
}
