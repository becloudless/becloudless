package doctor

import (
	"fmt"
	"regexp"
	"time"
)

var runningActionRe = regexp.MustCompile(`Running '(\w+)' action with timeout of (\S+)`)

// helmReleaseStuck finds the releases whose Helm action runs for longer than its timeout: the controller that ran it
// was killed or lost the API, nobody updated the status since.
type helmReleaseStuck struct{}

func (helmReleaseStuck) Name() string { return "helmrelease-stuck" }

func (c helmReleaseStuck) Run(env *Env) ([]Finding, error) {
	releases, err := env.List(helmReleaseResource, "", "")
	if err != nil {
		return nil, err
	}
	var findings []Finding
	for _, hr := range releases {
		ready := readyCondition(hr)
		if isSuspended(hr) || ready.Status != "Unknown" {
			continue
		}
		m := runningActionRe.FindStringSubmatch(ready.Message)
		if m == nil || ready.LastTransition.IsZero() {
			continue
		}
		timeout, err := time.ParseDuration(m[2])
		if err != nil {
			continue
		}
		running := env.Now().Sub(ready.LastTransition)
		if running <= timeout+env.Options.StuckGrace {
			continue
		}
		findings = append(findings, Finding{
			Check:     c.Name(),
			Severity:  SeverityError,
			Namespace: hr.Namespace(),
			Object:    hr.Ref(),
			Message:   fmt.Sprintf("the '%s' action has been running for %s with a timeout of %s", m[1], formatAge(running), m[2]),
			Cause:     "the action was lost: helm-controller restarted or lost the API while running it, and nothing updated the status since",
			Fix: []string{
				retryCommand(hr),
				describeCommand("helmrelease", hr.Namespace(), hr.Name()),
			},
		})
	}
	return findings, nil
}
