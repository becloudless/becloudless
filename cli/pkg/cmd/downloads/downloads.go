package downloads

import (
	"context"
	"fmt"
	"os"
	"os/signal"

	"github.com/n0rad/go-erlog/data"
	"github.com/n0rad/go-erlog/errs"
	"github.com/n0rad/go-erlog/logs"
	"github.com/spf13/cobra"

	"github.com/becloudless/becloudless/pkg/downloads"
	"github.com/becloudless/becloudless/pkg/kube"
	"github.com/becloudless/becloudless/pkg/utils"
)

const (
	pinchflatService = "pinchflat"
	pinchflatPort    = 8945
	pinchflatSecret  = "pinchflat-api"
)

func DownloadsCmd() *cobra.Command {
	var profile string
	var playlist bool
	var dryRun bool
	var namespace string
	var kubeconfig string
	var kubeContext string
	var baseURL string

	cmd := cobra.Command{
		Use:     "downloads [url]",
		Aliases: []string{"dl"},
		Short:   "Add a YouTube channel or video to Pinchflat",
		Long: "Add the URL as a Pinchflat source with the given media profile.\n" +
			"Pinchflat is reached through a kubectl port-forward and the credentials are read from the cluster.\n" +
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

			kubectl := downloads.Kubectl{Kubeconfig: kubeconfig, Context: kubeContext}
			if kubectl.Kubeconfig == "" {
				if kubeCtx, err := kube.GetContext("."); err == nil {
					kubectl.Kubeconfig = kubeCtx.KubeConfig
				}
			}

			client, closeForward, err := connect(ctx, kubectl, baseURL, namespace)
			if err != nil {
				return err
			}
			defer closeForward()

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
	cmd.Flags().StringVarP(&namespace, "namespace", "n", "pinchflat", "Namespace of Pinchflat")
	cmd.Flags().StringVar(&kubeconfig, "kubeconfig", "", "Kubeconfig file, default is the one of the cluster folder")
	cmd.Flags().StringVar(&kubeContext, "context", "", "Kubeconfig context")
	cmd.Flags().StringVar(&baseURL, "url", "", "Base URL of Pinchflat, skips the port-forward")
	return &cmd
}

func connect(ctx context.Context, kubectl downloads.Kubectl, baseURL, namespace string) (*downloads.Pinchflat, func(), error) {
	fields, err := kubectl.SecretFields(ctx, namespace, pinchflatSecret)
	if err != nil {
		return nil, nil, err
	}
	username, password := fields["username"], fields["password"]
	if username == "" || password == "" {
		return nil, nil, errs.WithF(data.WithField("secret", pinchflatSecret), "The secret has no username or password")
	}

	closeForward := func() {}
	if baseURL == "" {
		port, stop, err := kubectl.PortForward(ctx, namespace, "svc/"+pinchflatService, pinchflatPort)
		if err != nil {
			return nil, nil, err
		}
		closeForward = stop
		baseURL = fmt.Sprintf("http://127.0.0.1:%d", port)
	}

	client, err := downloads.NewPinchflat(baseURL, username, password)
	if err != nil {
		closeForward()
		return nil, nil, err
	}
	return client, closeForward, nil
}
