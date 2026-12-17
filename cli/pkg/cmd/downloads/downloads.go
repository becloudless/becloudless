package downloads

import (
	"context"
	"os"
	"os/signal"

	"github.com/n0rad/go-erlog/errs"
	"github.com/n0rad/go-erlog/logs"
	"github.com/spf13/cobra"

	"github.com/becloudless/becloudless/pkg/downloads"
	"github.com/becloudless/becloudless/pkg/kube"
	"github.com/becloudless/becloudless/pkg/oidclogin"
	"github.com/becloudless/becloudless/pkg/utils"
)

func DownloadsCmd() *cobra.Command {
	var profile string
	var playlist bool
	var dryRun bool
	var domain string

	cmd := cobra.Command{
		Use:     "downloads [url]",
		Aliases: []string{"dl"},
		Short:   "Add a YouTube channel or video to Pinchflat",
		Long: "Add the URL as a Pinchflat source with the given media profile.\n" +
			"The user logs in to authelia in the browser (lldap group app_pinchflat, kept for the life of the token) and Pinchflat is\n" +
			"reached at https://pinchflat.<domain>, the domain is the one of the repository config, or --domain.\n" +
			"The URL and the profile are asked when they are not given.",
		Args: cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx, stop := signal.NotifyContext(cmd.Context(), os.Interrupt)
			defer stop()

			var rawURL string
			if len(args) == 1 {
				rawURL = args[0]
			} else {
				var err error
				if rawURL, err = utils.AskLine("URL"); err != nil {
					return err
				}
			}

			cleaned, err := downloads.CleanURL(rawURL, playlist)
			if err != nil {
				return err
			}
			if cleaned != rawURL {
				logs.WithField("url", cleaned).Info("Playlist removed from the URL")
			}

			client, err := connect(ctx, domain)
			if err != nil {
				return err
			}

			profiles, err := client.Profiles(ctx)
			if err != nil {
				return err
			}
			profileRef := profile
			if profileRef == "" {
				names := make([]string, len(profiles))
				for i, p := range profiles {
					names[i] = p.Name
				}
				if profileRef, err = utils.AskChoice("Media profile", names); err != nil {
					return err
				}
			}
			selected, err := downloads.FindProfile(profiles, profileRef)
			if err != nil {
				return err
			}

			sources, err := client.Sources(ctx)
			if err != nil {
				return err
			}
			if existing, found := downloads.FindSource(sources, cleaned); found {
				logs.WithField("id", existing.ID).WithField("name", existing.DisplayName()).Info("Source already exists")
				return nil
			}

			if dryRun {
				logs.WithField("url", cleaned).WithField("profile", selected.Name).Info("Dry run, source not created")
				return nil
			}
			created, err := client.CreateSource(ctx, cleaned, selected.ID)
			if err != nil {
				return err
			}
			fields := logs.WithField("id", created.ID).WithField("url", created.OriginalURL)
			if name := created.DisplayName(); name != "" {
				fields = fields.WithField("name", name)
			}
			fields.Info("Source created")
			return nil
		},
	}

	cmd.Flags().StringVarP(&profile, "profile", "p", "", "Media profile of the source, name or id, asked when not given")
	cmd.Flags().BoolVar(&playlist, "playlist", false, "Keep the playlist of the URL")
	cmd.Flags().BoolVar(&dryRun, "dry-run", false, "Do not create the source")
	cmd.Flags().StringVar(&domain, "domain", "", "Domain of the apps (default: the global domain of the repository config)")
	return &cmd
}

func connect(ctx context.Context, domain string) (*downloads.Pinchflat, error) {
	resolved, err := kube.OIDCDomainOfRepository(domain)
	if err != nil {
		return nil, err
	}
	token, err := oidclogin.CachedLogin(ctx, oidclogin.Options{
		IssuerURL: kube.OIDCIssuerURL(resolved),
		ClientID:  oidclogin.APIClientID,
		Show:      oidclogin.ShowInBrowser,
	})
	if err != nil {
		return nil, errs.WithE(err, "Failed to log in")
	}
	return downloads.NewPinchflat(downloads.URL(resolved), token)
}
