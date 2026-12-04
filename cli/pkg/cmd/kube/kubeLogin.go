package kube

import (
	"os"
	"os/exec"
	"strings"

	"github.com/becloudless/becloudless/pkg/git"
	"github.com/becloudless/becloudless/pkg/kube"
	"github.com/n0rad/go-erlog/data"
	"github.com/n0rad/go-erlog/errs"
	"github.com/n0rad/go-erlog/logs"
	"github.com/spf13/cobra"
)

func kubeLoginCmd() *cobra.Command {
	var domain string
	var kubeconfig string
	var ca string
	var caSecrets string
	var use bool
	var clean bool

	cmd := cobra.Command{
		Use:   "login",
		Short: "Log in to the cluster of the CWD with its OIDC provider (authelia), through the browser.",
		Long: `Add the user '` + kube.OIDCUser + `' (kubectl oidc-login) and a context named after the cluster to the kubeconfig of the cluster, then log in.
The current context is not changed (the admin one is still used by the other commands), unless --use is set.
Without a kubeconfig (no access to the nodes), it is created from the public endpoint of the cluster (https://kube.<domain>) and the CA of the cluster
(the secret ca_crt of the sops secrets of the nodes in the repository, decrypted with your keys, or --ca-secrets / --ca), and its current context is the one of the cluster.
Use --clean after an elevation (app-su) to get the new groups in the token.`,
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			if _, err := exec.LookPath("kubectl-oidc_login"); err != nil {
				return errs.WithE(err, "kubectl oidc-login (kubelogin) is not in the PATH")
			}

			clusterContext, contextErr := kube.GetContext(".")
			if kubeconfig == "" {
				if contextErr != nil {
					return contextErr
				}
				if clusterContext.Cluster == "" {
					return errs.With("Not in a cluster folder (kube/clusters/<cluster>), use --kubeconfig")
				}
				kubeconfig = clusterContext.KubeConfig
			}

			repoRoot, configDomain := "", ""
			if repository, err := git.OpenRepository("."); err == nil {
				repoRoot = repository.Root
				if bclConfig, err := kube.GetBclConfig(repository); err == nil {
					configDomain = bclConfig.Global.Domain
				}
			}

			var clusterName, server string
			if _, err := os.Stat(kubeconfig); err == nil {
				clusterName, err = kubectl(kubeconfig, "config", "view", "--minify",
					"-o", "jsonpath={.contexts[0].context.cluster}")
				if err != nil {
					return err
				}
				server, err = kubectl(kubeconfig, "config", "view", "--minify", "-o", "jsonpath={.clusters[0].cluster.server}")
				if err != nil {
					return err
				}
			} else if os.IsNotExist(err) {
				// no kubeconfig (no access to the nodes): build it from the public endpoint of the cluster
				clusterName = clusterContext.Cluster
				if clusterName == "" {
					return errs.WithF(data.WithField("kubeconfig", kubeconfig), "The kubeconfig does not exist, run the command from a cluster folder (kube/clusters/<cluster>) to create it")
				}
				createDomain, err := kube.OIDCDomain(domain, configDomain, "")
				if err != nil {
					return err
				}
				server = kube.KubeServerURL(createDomain)
				caFile, cleanupCA, err := clusterCAFile(ca, caSecrets, repoRoot)
				if err != nil {
					return err
				}
				defer cleanupCA()
				logs.WithField("kubeconfig", kubeconfig).WithField("server", server).Info("Creating the kubeconfig")
				if _, err := kubectl(kubeconfig, "config", "set-cluster", clusterName,
					"--server="+server, "--certificate-authority="+caFile, "--embed-certs=true"); err != nil {
					return err
				}
				use = true
			} else {
				return errs.WithEF(err, data.WithField("kubeconfig", kubeconfig), "Failed to read the kubeconfig")
			}

			resolvedDomain, err := kube.OIDCDomain(domain, configDomain, server)
			if err != nil {
				return err
			}
			issuerURL := kube.OIDCIssuerURL(resolvedDomain)

			// the context is named after the cluster (the folder of the cluster, else the cluster of the kubeconfig)
			contextName := clusterContext.Cluster
			if contextName == "" {
				contextName = clusterName
			}

			if _, err := kubectl(kubeconfig, kube.OIDCSetCredentialsArgs(issuerURL)...); err != nil {
				return err
			}
			if _, err := kubectl(kubeconfig, "config", "set-context", contextName,
				"--cluster="+clusterName, "--user="+kube.OIDCUser); err != nil {
				return err
			}
			if use {
				if _, err := kubectl(kubeconfig, "config", "use-context", contextName); err != nil {
					return err
				}
			}

			if clean {
				cleanCmd := exec.Command("kubectl", "oidc-login", "clean")
				if output, err := cleanCmd.CombinedOutput(); err != nil {
					return errs.WithEF(err, data.WithField("output", string(output)), "Failed to clean the oidc token cache")
				}
			}

			logs.WithField("issuer", issuerURL).WithField("context", contextName).Info("Logging in, the browser will open")
			whoami := exec.Command("kubectl", "--kubeconfig", kubeconfig, "--context", contextName, "auth", "whoami")
			whoami.Stdin = os.Stdin
			whoami.Stdout = os.Stdout
			whoami.Stderr = os.Stderr
			if err := whoami.Run(); err != nil {
				return errs.WithEF(err, data.WithField("issuer", issuerURL).WithField("server", server),
					"Failed to log in (is the OIDC authentication enabled on the apiserver, and the user in the group of the app 'kube'?)")
			}

			logs.WithField("kubeconfig", kubeconfig).WithField("current-context", use).Info("Logged in, the context is `" + contextName + "` (`kubectl --context " + contextName + " ...`, or --use to make it the current one)")
			return nil
		},
	}

	cmd.Flags().StringVar(&domain, "domain", "", "Domain of the cluster (default: global config of the repository, else the one of the apiserver)")
	cmd.Flags().StringVar(&kubeconfig, "kubeconfig", "", "Kubeconfig to update (default: the one of the cluster of the CWD)")
	cmd.Flags().StringVar(&ca, "ca", "", "PEM file of the CA of the cluster, used to create a missing kubeconfig (default: the secret ca_crt of the sops secrets of the repository)")
	cmd.Flags().StringVar(&caSecrets, "ca-secrets", "", "Sops secrets file holding the CA (ca_crt), when the repository has several")
	cmd.Flags().BoolVar(&use, "use", false, "Make the oidc context the current one of the kubeconfig")
	cmd.Flags().BoolVar(&clean, "clean", false, "Clean the token cache before the login (after an elevation, to get the new groups)")

	return &cmd
}

func kubectl(kubeconfig string, args ...string) (string, error) {
	cmd := exec.Command("kubectl", append([]string{"--kubeconfig", kubeconfig}, args...)...)
	output, err := cmd.Output()
	if err != nil {
		stderr := ""
		if exitErr, ok := err.(*exec.ExitError); ok {
			stderr = string(exitErr.Stderr)
		}
		return "", errs.WithEF(err, data.WithField("args", strings.Join(args, " ")).WithField("stderr", stderr), "Failed to run kubectl")
	}
	return strings.TrimSpace(string(output)), nil
}

// clusterCAFile returns a PEM file with the CA of the cluster, and the function that removes it: the --ca file, else the CA decrypted from the
// sops secrets of the nodes (--ca-secrets, else the only secrets file of the repository that holds it).
func clusterCAFile(ca string, caSecrets string, repoRoot string) (string, func(), error) {
	noop := func() {}
	if ca != "" {
		return ca, noop, nil
	}

	if caSecrets == "" {
		if repoRoot == "" {
			return "", noop, errs.With("Failed to find the CA of the cluster: not in a repository, use --ca")
		}
		files, err := kube.FindCASecretFiles(repoRoot)
		if err != nil {
			return "", noop, err
		}
		switch len(files) {
		case 0:
			return "", noop, errs.WithF(data.WithField("repository", repoRoot), "No sops secrets file with the CA of the cluster (ca_crt), use --ca")
		case 1:
			caSecrets = files[0]
		default:
			return "", noop, errs.WithF(data.WithField("files", strings.Join(files, ", ")), "Several sops secrets files with a CA (ca_crt), use --ca-secrets")
		}
	}

	pem, err := kube.ClusterCA(caSecrets)
	if err != nil {
		return "", noop, errs.WithEF(err, data.WithField("file", caSecrets), "Failed to get the CA of the cluster from the sops secrets (do you have a key to decrypt it?)")
	}
	file, err := os.CreateTemp("", "bcl-kube-ca-*.crt")
	if err != nil {
		return "", noop, errs.WithE(err, "Failed to create the CA temp file")
	}
	cleanup := func() { _ = os.Remove(file.Name()) }
	if _, err := file.Write(pem); err != nil {
		_ = file.Close()
		cleanup()
		return "", noop, errs.WithE(err, "Failed to write the CA temp file")
	}
	if err := file.Close(); err != nil {
		cleanup()
		return "", noop, errs.WithE(err, "Failed to close the CA temp file")
	}
	logs.WithField("file", caSecrets).Debug("CA of the cluster read from the sops secrets")
	return file.Name(), cleanup, nil
}
