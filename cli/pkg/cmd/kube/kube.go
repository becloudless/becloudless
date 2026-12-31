package kube

import (
	"github.com/becloudless/becloudless/pkg/cmd/kube/chart"
	"github.com/spf13/cobra"
)

func KubeCmd() *cobra.Command {
	cmd := cobra.Command{
		Use:     "kube",
		Aliases: []string{"k"},
	}
	cmd.AddCommand(
		chart.ChartsCmd(),
		kubeBootstrapCmd(),
		kubeContextCmd(),
		kubeDoctorCmd(),
		kubeLoginCmd(),
		kubeNodesCmd(),
		kubeSecretCmd(),
		kubeSopsSyncCmd(),
	)
	return &cmd
}
