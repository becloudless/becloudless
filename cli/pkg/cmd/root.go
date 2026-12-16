package cmd

import (
	"os"
	"path/filepath"

	"github.com/becloudless/becloudless/pkg/bcl"
	"github.com/becloudless/becloudless/pkg/cmd/ci"
	"github.com/becloudless/becloudless/pkg/cmd/docker"
	"github.com/becloudless/becloudless/pkg/cmd/downloads"
	"github.com/becloudless/becloudless/pkg/cmd/kube"
	"github.com/becloudless/becloudless/pkg/cmd/nixos"
	"github.com/becloudless/becloudless/pkg/cmd/repository"
	"github.com/becloudless/becloudless/pkg/cmd/su"
	"github.com/becloudless/becloudless/pkg/cmd/terraform"
	"github.com/becloudless/becloudless/pkg/cmd/version"
	"github.com/n0rad/go-erlog/logs"
	"github.com/spf13/cobra"
)

func RootCmd() *cobra.Command {
	var logLevel string
	completion := completionCmd()

	cmd := &cobra.Command{
		SilenceErrors: true,
		SilenceUsage:  true,
		Use:           filepath.Base(os.Args[0]),
		PersistentPreRunE: func(cmd *cobra.Command, args []string) error {
			if cmd == completion {
				// Do not init or process anything if just generating completion
				return nil
			}
			if level, err := logs.ParseLevel(logLevel); err != nil {
				logs.WithField("value", logLevel).Fatal("Unknown log level") // TODO fatal
			} else {
				logs.SetLevel(level)
			}

			return bcl.BCL.Init()
		},
	}

	cmd.AddCommand(
		completion,
		ci.CiCmd(),
		kube.KubeCmd(),
		docker.DockerCmd(),
		downloads.DownloadsCmd(),
		version.VersionCmd(),
		terraform.TerraformCmd(),
		nixos.NixosCmd(),
		repository.RepositoryCmd(),
		su.SuCmd(),
		WebCmd(),
	)

	// Unset the -h help, useful for 'host' arguments
	cmd.PersistentFlags().BoolP("help", "", false, "help for this command")

	cmd.PersistentFlags().StringVarP(&logLevel, "log-level", "L", "info", "Set log level")
	cmd.PersistentFlags().StringVarP(&bcl.BCL.ConfigFolder, "config", "C", bcl.BCL.App.DefaultConfigFolder(), "bcl config directory")
	return cmd
}
