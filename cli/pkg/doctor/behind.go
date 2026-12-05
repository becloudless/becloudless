package doctor

import (
	"fmt"
)

// chartBehind finds the releases that run an older chart than the one the source has, for longer than expected.
type chartBehind struct{}

func (chartBehind) Name() string { return "chart-behind" }

func (c chartBehind) Run(env *Env) ([]Finding, error) {
	releases, err := env.List(helmReleaseResource, "", "")
	if err != nil {
		return nil, err
	}
	charts, err := env.List(helmChartResource, "", "")
	if err != nil {
		return nil, err
	}
	chartsByRef := map[string]Object{}
	for _, chart := range charts {
		chartsByRef[chart.Ref()] = chart
	}

	var findings []Finding
	for _, hr := range releases {
		if isSuspended(hr) {
			continue
		}
		chart, ok := chartsByRef[hr.String("status", "helmChart")]
		if !ok {
			continue
		}
		available := chart.String("status", "artifact", "revision")
		deployed := deployedChartVersion(hr)
		if available == "" || deployed == "" || available == deployed {
			continue
		}
		since := chart.Time("status", "artifact", "lastUpdateTime")
		if since.IsZero() || env.Now().Sub(since) < env.Options.BehindAfter {
			continue
		}
		ready := readyCondition(hr)
		findings = append(findings, Finding{
			Check:     c.Name(),
			Severity:  SeverityWarning,
			Namespace: hr.Namespace(),
			Object:    hr.Ref(),
			Message:   fmt.Sprintf("runs the chart %s but the source has had %s for %s", deployed, available, formatAge(env.Now().Sub(since))),
			Cause:     "the new revision of the chart was not applied (release status: " + summary(ready) + ")",
			Fix:       []string{retryCommand(hr)},
		})
	}
	return findings, nil
}

// deployedChartVersion is the chart version of the latest Helm release that was deployed.
func deployedChartVersion(hr Object) string {
	for _, item := range hr.Slice("status", "history") {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		if entry := Object(m); entry.String("status") == "deployed" {
			return entry.String("chartVersion")
		}
	}
	return ""
}
