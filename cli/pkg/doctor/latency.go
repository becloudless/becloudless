package doctor

import (
	"fmt"
	"sort"
	"strings"
	"time"
)

const readyzPath = "/readyz"

// apiLatency times a few cheap API requests: a slow or failing API makes the controllers lose their leases, restart
// and time out, which looks like many unrelated problems.
type apiLatency struct{}

func (apiLatency) Name() string { return "api-latency" }

func (c apiLatency) Run(env *Env) ([]Finding, error) {
	samples := env.Options.LatencySamples
	if samples < 1 {
		samples = 1
	}
	var durations []time.Duration
	var failures []string
	for i := 0; i < samples; i++ {
		duration, err := env.Cluster.Raw(readyzPath)
		if err != nil {
			failures = append(failures, err.Error())
			continue
		}
		durations = append(durations, duration)
	}

	finding := Finding{
		Check:    c.Name(),
		Object:   "apiserver",
		Severity: SeverityInfo,
		Cause:    "a slow API makes the controllers lose their leader election and their actions: releases time out, controllers restart and alerts fire for symptoms; look at the load and at the disk of the control plane nodes (etcd)",
	}
	switch {
	case len(failures) > 0:
		finding.Severity = SeverityError
		finding.Message = fmt.Sprintf("%d of %d requests to %s failed: %s", len(failures), samples, readyzPath, strings.Join(unique(failures), "; "))
	default:
		sort.Slice(durations, func(i, j int) bool { return durations[i] < durations[j] })
		median, maximum := durations[len(durations)/2], durations[len(durations)-1]
		finding.Message = fmt.Sprintf("%s takes %s (median) and %s (max) over %d requests, including the start of kubectl", readyzPath, median.Round(time.Millisecond), maximum.Round(time.Millisecond), samples)
		switch {
		case median >= env.Options.LatencyError:
			finding.Severity = SeverityError
		case maximum >= env.Options.LatencyWarn:
			finding.Severity = SeverityWarning
		default:
			return nil, nil
		}
	}
	return []Finding{finding}, nil
}

func unique(values []string) []string {
	seen := map[string]bool{}
	var result []string
	for _, v := range values {
		if !seen[v] {
			seen[v] = true
			result = append(result, v)
		}
	}
	return result
}
