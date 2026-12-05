// Package doctor finds the causes of a cluster that does not reconcile or run as it should.
//
// A Check reads the state of the cluster through the Env (cached, read only) and returns Findings.
// To add a diagnosis, implement Check in a new file and add it to DefaultChecks.
package doctor

import (
	"errors"
	"fmt"
	"sort"
	"strings"
	"time"
)

var (
	// ErrForbidden is returned by a Cluster when the credentials cannot read a resource.
	ErrForbidden = errors.New("forbidden")
	// ErrNotFound is returned by Cluster.Get when the object does not exist.
	ErrNotFound = errors.New("not found")
)

type Severity int

const (
	SeverityInfo Severity = iota
	SeverityWarning
	SeverityError
)

func (s Severity) String() string {
	switch s {
	case SeverityError:
		return "error"
	case SeverityWarning:
		return "warning"
	}
	return "info"
}

func (s Severity) MarshalText() ([]byte, error) { return []byte(s.String()), nil }

func ParseSeverity(value string) (Severity, error) {
	switch strings.ToLower(value) {
	case "error":
		return SeverityError, nil
	case "warning":
		return SeverityWarning, nil
	case "info":
		return SeverityInfo, nil
	}
	return SeverityInfo, fmt.Errorf("unknown severity %q (error, warning or info)", value)
}

// Finding is a problem found by a check.
type Finding struct {
	Check     string   `json:"check"`
	Severity  Severity `json:"severity"`
	Namespace string   `json:"namespace,omitempty"`
	Object    string   `json:"object"`
	Message   string   `json:"message"`
	Cause     string   `json:"cause,omitempty"`
	// Logs are the last log lines of a container that fails.
	Logs []string `json:"logs,omitempty"`
	// Blocks lists the objects that wait for this one.
	Blocks []string `json:"blocks,omitempty"`
	// Fix lists suggested commands or actions. They are never run by the doctor.
	Fix []string `json:"fix,omitempty"`
	// Key identifies the problem across checks: only the first finding with a given key is kept.
	Key string `json:"-"`
}

// Cluster is the read only access to a cluster.
type Cluster interface {
	// List returns the objects of a resource, in all namespaces when namespace is empty.
	// A resource that does not exist (missing CRD) gives no object.
	List(resource, namespace, selector string) ([]Object, error)
	// Get returns ErrNotFound when the object does not exist.
	Get(resource, namespace, name string) (Object, error)
	// Raw requests an API path and returns how long it took.
	Raw(path string) (time.Duration, error)
	// Logs returns the last lines of the logs of a container, of its previous run when previous is set.
	Logs(namespace, pod, container string, previous bool, tail int) (string, error)
}

type Options struct {
	Now func() time.Time
	// FluxNamespace is where the Flux controllers run.
	FluxNamespace string
	// RestartThreshold is the number of restarts that makes a pod suspect.
	RestartThreshold int
	// RestartWindow is how recent the last restart must be to count.
	RestartWindow time.Duration
	// PendingAfter is how long a pod can be Pending or not ready before it is reported.
	PendingAfter time.Duration
	// FailedPodAfter is how long a Failed pod (evicted, ...) can stay before it is reported.
	FailedPodAfter time.Duration
	// LogLines is the number of log lines shown for a container that fails, 0 does not read the logs.
	LogLines int
	// MaxLogFetches caps the containers whose logs are read, each one costs a kubectl call.
	MaxLogFetches int
	// StuckGrace is added to the timeout of a Helm action before it is considered lost.
	StuckGrace time.Duration
	// BehindAfter is how long a new chart revision can wait before it is reported as not applied.
	BehindAfter time.Duration
	// LatencySamples is the number of API requests timed. Note that the time includes the start of kubectl.
	LatencySamples int
	LatencyWarn    time.Duration
	LatencyError   time.Duration
}

func DefaultOptions() Options {
	return Options{
		Now:              time.Now,
		FluxNamespace:    "flux-system",
		RestartThreshold: 10,
		RestartWindow:    24 * time.Hour,
		PendingAfter:     15 * time.Minute,
		FailedPodAfter:   time.Hour,
		LogLines:         8,
		MaxLogFetches:    30,
		StuckGrace:       2 * time.Minute,
		BehindAfter:      30 * time.Minute,
		LatencySamples:   5,
		LatencyWarn:      time.Second,
		LatencyError:     5 * time.Second,
	}
}

type Check interface {
	Name() string
	Run(env *Env) ([]Finding, error)
}

type cacheEntry struct {
	items []Object
	err   error
}

// Env gives the checks the cluster state. Lists are cached: checks can ask for the same resource freely.
type Env struct {
	Cluster Cluster
	Options Options
	cache   map[string]cacheEntry
	// logFetches counts the log reads, see Options.MaxLogFetches.
	logFetches int
}

func NewEnv(cluster Cluster, options Options) *Env {
	if options.Now == nil {
		options.Now = time.Now
	}
	return &Env{Cluster: cluster, Options: options, cache: map[string]cacheEntry{}}
}

func (e *Env) Now() time.Time { return e.Options.Now() }

func (e *Env) List(resource, namespace, selector string) ([]Object, error) {
	key := resource + "|" + namespace + "|" + selector
	if entry, ok := e.cache[key]; ok {
		return entry.items, entry.err
	}
	items, err := e.Cluster.List(resource, namespace, selector)
	e.cache[key] = cacheEntry{items: items, err: err}
	return items, err
}

func (e *Env) Get(resource, namespace, name string) (Object, error) {
	return e.Cluster.Get(resource, namespace, name)
}

type Report struct {
	Findings []Finding `json:"findings"`
}

// Run runs the checks in order. A check that cannot run is reported as a finding, the other checks still run.
func Run(env *Env, checks []Check) Report {
	var findings []Finding
	seen := map[string]bool{}
	for _, check := range checks {
		result, err := check.Run(env)
		if err != nil {
			finding := Finding{Check: check.Name(), Object: "cluster", Severity: SeverityError, Message: "the check could not run: " + err.Error()}
			if errors.Is(err, ErrForbidden) {
				finding.Severity = SeverityInfo
				finding.Message = "the check is incomplete, the access is forbidden: " + err.Error()
			}
			result = append(result, finding)
		}
		for _, finding := range result {
			if finding.Check == "" {
				finding.Check = check.Name()
			}
			if finding.Key != "" {
				if seen[finding.Key] {
					continue
				}
				seen[finding.Key] = true
			}
			findings = append(findings, finding)
		}
	}
	sort.SliceStable(findings, func(i, j int) bool {
		a, b := findings[i], findings[j]
		if a.Severity != b.Severity {
			return a.Severity > b.Severity
		}
		if a.Namespace != b.Namespace {
			return a.Namespace < b.Namespace
		}
		if a.Check != b.Check {
			return a.Check < b.Check
		}
		return a.Object < b.Object
	})
	return Report{Findings: findings}
}

// ForNamespaces keeps the findings of the given namespaces (the app of a bcl chart lives in the namespace of its name)
// and the ones that are not about a namespace. All findings are kept when no namespace is given.
func (r Report) ForNamespaces(namespaces []string) Report {
	if len(namespaces) == 0 {
		return r
	}
	wanted := map[string]bool{}
	for _, namespace := range namespaces {
		wanted[namespace] = true
	}
	var kept []Finding
	for _, finding := range r.Findings {
		if finding.Namespace == "" || wanted[finding.Namespace] {
			kept = append(kept, finding)
		}
	}
	return Report{Findings: kept}
}

// MinSeverity keeps the findings of the severity or worse.
func (r Report) MinSeverity(severity Severity) Report {
	var kept []Finding
	for _, finding := range r.Findings {
		if finding.Severity >= severity {
			kept = append(kept, finding)
		}
	}
	return Report{Findings: kept}
}

func (r Report) Count(severity Severity) int {
	count := 0
	for _, finding := range r.Findings {
		if finding.Severity == severity {
			count++
		}
	}
	return count
}

// AtLeast counts the findings of the severity or worse.
func (r Report) AtLeast(severity Severity) int {
	count := 0
	for _, finding := range r.Findings {
		if finding.Severity >= severity {
			count++
		}
	}
	return count
}

// DefaultChecks lists the checks in the order they run. The first finding of a Key wins, so put the
// checks that explain the most before the ones that give more detail.
func DefaultChecks() []Check {
	return []Check{
		apiLatency{},
		helmReleaseFailed{},
		immutableDrift{},
		helmReleaseStuck{},
		dependencyGraph{},
		chartBehind{},
		fluxControllers{},
		stalePods{},
		staleJobs{},
	}
}

// SelectChecks keeps the checks in `only` (all when empty) without the ones in `skip`.
func SelectChecks(checks []Check, only, skip []string) ([]Check, error) {
	known := map[string]bool{}
	for _, check := range checks {
		known[check.Name()] = true
	}
	for _, name := range append(append([]string{}, only...), skip...) {
		if !known[name] {
			return nil, fmt.Errorf("unknown check %q, available: %s", name, strings.Join(CheckNames(checks), ", "))
		}
	}
	var selected []Check
	for _, check := range checks {
		if len(only) > 0 && !contains(only, check.Name()) {
			continue
		}
		if contains(skip, check.Name()) {
			continue
		}
		selected = append(selected, check)
	}
	return selected, nil
}

func CheckNames(checks []Check) []string {
	names := make([]string, 0, len(checks))
	for _, check := range checks {
		names = append(names, check.Name())
	}
	return names
}

func contains(values []string, value string) bool {
	for _, v := range values {
		if v == value {
			return true
		}
	}
	return false
}
