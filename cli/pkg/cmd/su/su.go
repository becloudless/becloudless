package su

import (
	"context"
	"os"
	"os/exec"
	"time"

	"github.com/becloudless/becloudless/pkg/git"
	"github.com/becloudless/becloudless/pkg/kube"
	pkgsu "github.com/becloudless/becloudless/pkg/su"
	"github.com/n0rad/go-erlog/errs"
	"github.com/spf13/cobra"
)

func SuCmd() *cobra.Command {
	var domain string

	cmd := &cobra.Command{
		Use:   "su <app>",
		Short: "Gain the admin of an app for one hour (app-su), with a login in the browser.",
		Long: `Ask app-su (https://su.<domain>) for the admin of an app. The user has to be allowed by the lldap group su_all or su_<app>.
The domain is the one of the repository config, or --domain. The groups of the new admin are read at the next login of the app
(for kube: bcl kube login --clean).`,
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			client, err := login(cmd.Context(), domain)
			if err != nil {
				return err
			}
			lease, err := client.Elevate(cmd.Context(), args[0])
			if err != nil {
				return err
			}
			cmd.Printf("%s: admin until %s\n", lease.App, lease.ExpiresAt.Local().Format(time.TimeOnly))
			if lease.App == "kube" {
				cmd.Println("The groups are added in 30 seconds at most, then run: bcl kube login --clean")
			}
			return nil
		},
	}
	cmd.PersistentFlags().StringVar(&domain, "domain", "", "Domain of the apps (default: the global domain of the repository config)")

	cmd.AddCommand(
		&cobra.Command{
			Use:   "list",
			Short: "List the apps the user can elevate to, and the active leases.",
			Args:  cobra.NoArgs,
			RunE: func(cmd *cobra.Command, args []string) error {
				client, err := login(cmd.Context(), domain)
				if err != nil {
					return err
				}
				apps, err := client.Apps(cmd.Context())
				if err != nil {
					return err
				}
				for _, app := range apps {
					if app.Elevated && app.ExpiresAt != nil {
						cmd.Printf("%s\tadmin until %s\n", app.ID, app.ExpiresAt.Local().Format(time.TimeOnly))
					} else {
						cmd.Printf("%s\n", app.ID)
					}
				}
				return nil
			},
		},
		&cobra.Command{
			Use:   "drop <app>",
			Short: "End the admin of an app before the end of its lease.",
			Args:  cobra.ExactArgs(1),
			RunE: func(cmd *cobra.Command, args []string) error {
				client, err := login(cmd.Context(), domain)
				if err != nil {
					return err
				}
				return client.Drop(cmd.Context(), args[0])
			},
		},
	)
	return cmd
}

// login logs in with the browser (authelia) and returns the client of app-su.
func login(ctx context.Context, domain string) (*pkgsu.Client, error) {
	configDomain := ""
	if repository, err := git.OpenRepository("."); err == nil {
		if bclConfig, err := kube.GetBclConfig(repository); err == nil {
			configDomain = bclConfig.Global.Domain
		}
	}
	resolved, err := kube.OIDCDomain(domain, configDomain, "")
	if err != nil {
		return nil, err
	}

	token, err := pkgsu.Login(ctx, kube.OIDCIssuerURL(resolved), func(authorizationURL string) {
		_, _ = os.Stderr.WriteString("Open in the browser if it does not open: " + authorizationURL + "\n")
		if opener, err := exec.LookPath("xdg-open"); err == nil {
			_ = exec.Command(opener, authorizationURL).Start()
		}
	})
	if err != nil {
		return nil, errs.WithE(err, "Failed to log in")
	}
	return &pkgsu.Client{BaseURL: pkgsu.URL(resolved), Token: token}, nil
}
