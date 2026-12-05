package kube

import (
	"os"

	"github.com/n0rad/go-erlog/data"
	"github.com/n0rad/go-erlog/errs"
	"github.com/spf13/cobra"

	"github.com/becloudless/becloudless/pkg/doctor"
	"github.com/becloudless/becloudless/pkg/kube"
)

func kubeDoctorCmd() *cobra.Command {
	var (
		output     string
		failOn     string
		minLevel   string
		fix        bool
		kubeconfig string
		apps       []string
		only       []string
		skip       []string
	)
	options := doctor.DefaultOptions()

	cmd := cobra.Command{
		Use:   "doctor",
		Short: "Find why the cluster does not reconcile or run as it should",
		Long: `Read the state of the cluster (nothing is changed) and explain what is wrong, root causes first.

Checks: api-latency, helmrelease-failed (immutable field, field manager conflict, missing dependency, timeout, interrupted
action), immutable-drift (all the immutable fields that differ from the failed revision), helmrelease-stuck,
dependency-graph (the releases that block the others), chart-behind, flux-controllers, stale-pods and stale-jobs.

For a container in CrashLoopBackOff (or that restarts often), the exit, how long it lived, the failing probe and the
last log lines are shown (see --log-lines).

The suggested commands are shown with --fix and are never run.`,
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			failSeverity, err := doctor.ParseSeverity(failOn)
			if err != nil && failOn != "none" {
				return errs.WithE(err, "Invalid --fail-on")
			}
			minSeverity, err := doctor.ParseSeverity(minLevel)
			if err != nil {
				return errs.WithE(err, "Invalid --min-severity")
			}
			if output != "text" && output != "json" {
				return errs.WithF(data.WithField("output", output), "Invalid --output, use text or json")
			}

			if kubeconfig == "" {
				ctx, err := kube.GetContext(".")
				if err != nil {
					return errs.WithE(err, "Cannot find kube cluster context. Are you in a cluster folder? (or use --kubeconfig)")
				}
				kubeconfig = ctx.KubeConfig
			}
			if kubeconfig == "" {
				return errs.With("Not in a cluster folder (kube/clusters/<cluster>), use --kubeconfig")
			}
			if _, err := os.Stat(kubeconfig); err != nil {
				return errs.WithEF(err, data.WithField("kubeconfig", kubeconfig), "The kubeconfig of the cluster does not exist")
			}

			checks, err := doctor.SelectChecks(doctor.DefaultChecks(), only, skip)
			if err != nil {
				return errs.WithE(err, "Invalid --only or --skip")
			}

			env := doctor.NewEnv(doctor.Kubectl{KubeConfig: kubeconfig}, options)
			fullReport := doctor.Run(env, checks).ForNamespaces(apps)
			report := fullReport.MinSeverity(minSeverity)

			if output == "json" {
				if err := report.WriteJSON(cmd.OutOrStdout()); err != nil {
					return errs.WithE(err, "Failed to write the report")
				}
			} else {
				report.WriteText(cmd.OutOrStdout(), fix)
			}

			if failOn != "none" {
				if blocking := fullReport.AtLeast(failSeverity); blocking > 0 {
					return errs.WithF(data.WithField("findings", blocking).WithField("fail-on", failOn), "The cluster has problems")
				}
			}
			return nil
		},
	}

	flags := cmd.Flags()
	flags.StringVarP(&output, "output", "o", "text", "Output format: text or json")
	flags.BoolVar(&fix, "fix", false, "Show the suggested commands (they are never run)")
	flags.StringVar(&minLevel, "min-severity", "info", "Only show the findings with this severity or worse: error, warning or info")
	flags.StringVar(&failOn, "fail-on", "error", "Exit with an error when a finding has this severity or worse: error, warning, info or none")
	flags.StringVar(&kubeconfig, "kubeconfig", "", "Kubeconfig of the cluster (the one of the current cluster folder by default)")
	flags.StringSliceVar(&apps, "app", nil, "Only show the findings of these apps (their namespace) and the cluster ones")
	flags.StringSliceVar(&only, "only", nil, "Only run these checks")
	flags.StringSliceVar(&skip, "skip", nil, "Do not run these checks")
	flags.IntVar(&options.RestartThreshold, "restart-threshold", options.RestartThreshold, "Restarts of a pod from which it is reported")
	flags.DurationVar(&options.PendingAfter, "pending-after", options.PendingAfter, "How long a pod can be pending or not ready")
	flags.IntVar(&options.LogLines, "log-lines", options.LogLines, "Log lines shown for a container that fails (0 does not read the logs)")
	flags.DurationVar(&options.LatencyWarn, "latency-warn", options.LatencyWarn, "API latency from which a warning is reported")
	flags.DurationVar(&options.LatencyError, "latency-error", options.LatencyError, "API latency from which an error is reported")

	return &cmd
}
