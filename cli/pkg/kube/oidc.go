package kube

import (
	"io/fs"
	"net/url"
	"os"
	"path/filepath"
	"strings"

	"github.com/becloudless/becloudless/pkg/git"
	"github.com/becloudless/becloudless/pkg/security"
	"github.com/n0rad/go-erlog/data"
	"github.com/n0rad/go-erlog/errs"
	"gopkg.in/yaml.v3"
)

const (
	// OIDCClientID is the public client of authelia used by `kubectl oidc-login` (app-authelia, oidcClients.kubernetes).
	OIDCClientID = "kubernetes"
	// OIDCUser is the user of the kubeconfig that gets its token with `kubectl oidc-login`.
	OIDCUser = "oidc"
)

// The scope `profile` is required: without it the id token has no `preferred_username` (the username of the apiserver) and every
// request is rejected.
var oidcScopes = []string{"profile", "email", "groups", "offline_access"}

// KubeServerURL is the public endpoint of the apiserver.
func KubeServerURL(domain string) string {
	return "https://kube." + domain
}

// caSecretKey is the key of the CA certificate of the cluster in the sops secrets of the nodes (see the nixos roles kubeCerts and kubeWorker).
const caSecretKey = "ca_crt"

// FindCASecretFiles returns the sops secrets files of the repository that hold the CA of a cluster (`ca_crt`, a public certificate that
// the nodes need before the cluster exists).
func FindCASecretFiles(repoRoot string) ([]string, error) {
	var files []string
	err := filepath.WalkDir(repoRoot, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			name := d.Name()
			if path != repoRoot && (strings.HasPrefix(name, ".") || name == "OLD" || name == "result" || name == "node_modules") {
				return filepath.SkipDir
			}
			return nil
		}
		if !strings.HasSuffix(d.Name(), ".secrets.yaml") {
			return nil
		}
		content, err := os.ReadFile(path)
		if err != nil {
			return errs.WithEF(err, data.WithField("path", path), "Failed to read the secrets file")
		}
		if strings.HasPrefix(string(content), caSecretKey+":") || strings.Contains(string(content), "\n"+caSecretKey+":") {
			files = append(files, path)
		}
		return nil
	})
	if err != nil {
		return nil, errs.WithEF(err, data.WithField("path", repoRoot), "Failed to search the secrets files of the repository")
	}
	return files, nil
}

// CAFromSecrets returns the CA certificate (PEM) of the decrypted sops secrets file. The rest of the file (private keys) is dropped.
func CAFromSecrets(decrypted []byte) ([]byte, error) {
	var secrets map[string]any
	if err := yaml.Unmarshal(decrypted, &secrets); err != nil {
		return nil, errs.WithE(err, "Failed to parse the secrets file")
	}
	ca, _ := secrets[caSecretKey].(string)
	if !strings.Contains(ca, "BEGIN CERTIFICATE") || strings.Contains(ca, "PRIVATE KEY") {
		return nil, errs.WithF(data.WithField("key", caSecretKey), "The secret is not a certificate")
	}
	return []byte(ca), nil
}

// ClusterCA decrypts the CA certificate of the cluster from the sops secrets file (the keys of the user are used: age, ssh).
func ClusterCA(secretsFile string) ([]byte, error) {
	decrypted, err := security.DecryptSopsYAMLWithAgeKey(secretsFile, "")
	if err != nil {
		return nil, err
	}
	return CAFromSecrets(decrypted)
}

func OIDCIssuerURL(domain string) string {
	return "https://authelia." + domain
}

// OIDCDomainOfRepository is OIDCDomain for the commands that have no apiserver: the flag, else the global domain of the repository
// config of the current directory.
func OIDCDomainOfRepository(flag string) (string, error) {
	configDomain := ""
	if repository, err := git.OpenRepository("."); err == nil {
		if bclConfig, err := GetBclConfig(repository); err == nil {
			configDomain = bclConfig.Global.Domain
		}
	}
	return OIDCDomain(flag, configDomain, "")
}

// OIDCDomain returns the domain of the cluster: the given one, else the global config of the repository, else the one of the
// apiserver (`kube.<domain>`).
func OIDCDomain(flag string, configDomain string, server string) (string, error) {
	if flag != "" {
		return flag, nil
	}
	if configDomain != "" {
		return configDomain, nil
	}
	u, err := url.Parse(server)
	if err != nil {
		return "", errs.WithEF(err, data.WithField("server", server), "Failed to parse the apiserver url")
	}
	if domain, ok := strings.CutPrefix(u.Hostname(), "kube."); ok && domain != "" {
		return domain, nil
	}
	return "", errs.WithF(data.WithField("server", server), "Failed to find the domain of the cluster, use --domain")
}

// OIDCSetCredentialsArgs are the arguments of `kubectl config set-credentials` for the user that logs in with `kubectl oidc-login`.
func OIDCSetCredentialsArgs(issuerURL string) []string {
	args := []string{
		"config", "set-credentials", OIDCUser,
		"--exec-api-version=client.authentication.k8s.io/v1",
		"--exec-interactive-mode=IfAvailable",
		"--exec-command=kubectl",
		"--exec-arg=oidc-login",
		"--exec-arg=get-token",
		"--exec-arg=--oidc-issuer-url=" + issuerURL,
		"--exec-arg=--oidc-client-id=" + OIDCClientID,
	}
	for _, scope := range oidcScopes {
		args = append(args, "--exec-arg=--oidc-extra-scope="+scope)
	}
	return args
}
