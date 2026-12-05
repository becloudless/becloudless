package doctor

import (
	"fmt"
	"sort"
	"strings"
)

// dependencyGraph reports the releases that block the others: the not ready releases that depend on nothing that is
// not ready. The releases that only wait are not reported on their own, so a single root cause shows once.
type dependencyGraph struct{}

func (dependencyGraph) Name() string { return "dependency-graph" }

func (c dependencyGraph) Run(env *Env) ([]Finding, error) {
	releases, err := env.List(helmReleaseResource, "", "")
	if err != nil {
		return nil, err
	}

	byRef := map[string]Object{}
	for _, hr := range releases {
		byRef[hr.Ref()] = hr
	}
	notReady := map[string][]string{} // not ready release -> its not ready dependencies
	for ref, hr := range byRef {
		if readyCondition(hr).Status == "True" {
			continue
		}
		notReady[ref] = nil
		for _, dependency := range hr.Slice("spec", "dependsOn") {
			m, ok := dependency.(map[string]any)
			if !ok {
				continue
			}
			d := Object(m)
			namespace := d.String("namespace")
			if namespace == "" {
				namespace = hr.Namespace()
			}
			dependencyRef := namespace + "/" + d.String("name")
			if dep, exists := byRef[dependencyRef]; exists && readyCondition(dep).Status != "True" {
				notReady[ref] = append(notReady[ref], dependencyRef)
			}
		}
	}

	blocks := map[string]map[string]bool{}
	inCycle := map[string]bool{}
	for ref, dependencies := range notReady {
		if len(dependencies) == 0 {
			continue
		}
		roots := map[string]bool{}
		collectRoots(ref, notReady, map[string]bool{}, roots)
		if len(roots) == 0 {
			inCycle[ref] = true
			continue
		}
		for root := range roots {
			if blocks[root] == nil {
				blocks[root] = map[string]bool{}
			}
			blocks[root][ref] = true
		}
	}

	var findings []Finding
	for root, blocked := range blocks {
		hr := byRef[root]
		ready := readyCondition(hr)
		finding := Finding{
			Check:     c.Name(),
			Severity:  SeverityWarning,
			Namespace: hr.Namespace(),
			Object:    root,
			Message:   fmt.Sprintf("is not ready (%s) and %d releases wait for it", summary(ready), len(blocked)),
			Cause:     "a release only starts when all its dependencies are ready: fix this one first, the ones that wait for it follow",
			Blocks:    sortedKeys(blocked),
		}
		if ready.Status == "Unknown" && ready.Reason != "" && !ready.LastTransition.IsZero() && env.Now().Sub(ready.LastTransition) < env.Options.PendingAfter {
			finding.Severity = SeverityInfo
			finding.Cause = "it is being reconciled, the releases that wait for it follow"
		}
		findings = append(findings, finding)
	}
	if len(inCycle) > 0 {
		cycle := sortedKeys(inCycle)
		findings = append(findings, Finding{
			Check:    c.Name(),
			Severity: SeverityError,
			Object:   cycle[0],
			Message:  "the dependsOn of these releases form a cycle, none of them can start: " + strings.Join(cycle, ", "),
			Cause:    "a release waits for another one that waits for it, directly or not",
			Fix:      []string{"remove one of the dependsOn of the cycle"},
		})
	}
	return findings, nil
}

// collectRoots follows the not ready dependencies down to the not ready releases that wait for nothing.
func collectRoots(ref string, notReady map[string][]string, visited, roots map[string]bool) {
	if visited[ref] {
		return
	}
	visited[ref] = true
	dependencies := notReady[ref]
	if len(dependencies) == 0 {
		roots[ref] = true
		return
	}
	for _, dependency := range dependencies {
		collectRoots(dependency, notReady, visited, roots)
	}
}

func summary(ready Condition) string {
	text := ready.Reason
	if ready.Message != "" {
		if text != "" {
			text += ": "
		}
		text += ready.Message
	}
	if text == "" {
		text = "no status yet"
	}
	if len(text) > 200 {
		text = text[:200] + "..."
	}
	return text
}

func sortedKeys(set map[string]bool) []string {
	keys := make([]string, 0, len(set))
	for key := range set {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return keys
}
