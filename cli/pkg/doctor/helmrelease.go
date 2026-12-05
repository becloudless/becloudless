package doctor

import (
	"fmt"
	"regexp"
	"strings"
)

const (
	helmReleaseResource = "helmreleases.helm.toolkit.fluxcd.io"
	helmChartResource   = "helmcharts.source.toolkit.fluxcd.io"
)

var (
	immutableRe = regexp.MustCompile(`(?s)server-side apply failed for object ([^/\s]*)/(\S+) \S+, Kind=(\w+): \S+ "[^"]*" is invalid: (\S+): Invalid value: (.*): field is immutable`)
	conflictRe  = regexp.MustCompile(`conflict with "([^"]+)"`)
	// Flux: unable to get 'ns/name' dependency: helmreleases.helm.toolkit.fluxcd.io "name" not found
	missingDependencyRe  = regexp.MustCompile(`unable to get '([^']+)' dependency: .*not found`)
	dependencyNotReadyRe = regexp.MustCompile(`dependency '([^']+)' is not ready`)
	operationInProgress  = "another operation (install/upgrade/rollback) is in progress"
	waitingForRe         = regexp.MustCompile(`timeout waiting for: \[(.*)\]`)
	waitedResourceRe     = regexp.MustCompile(`(\w+)/([^/\s]+)/([^\s:]+)`)
)

func isSuspended(hr Object) bool { return hr.Bool("spec", "suspend") }

// readyCondition is the Ready condition of a Flux object, Unknown when it has none yet.
func readyCondition(hr Object) Condition {
	if c, ok := hr.Condition("Ready"); ok {
		return c
	}
	return Condition{Type: "Ready", Status: "Unknown"}
}

func releaseName(hr Object) string {
	if name := hr.String("spec", "releaseName"); name != "" {
		return name
	}
	if target := hr.String("spec", "targetNamespace"); target != "" {
		return target + "-" + hr.Name()
	}
	return hr.Name()
}

func storageNamespace(hr Object) string {
	if namespace := hr.String("spec", "storageNamespace"); namespace != "" {
		return namespace
	}
	return hr.Namespace()
}

func targetNamespace(hr Object) string {
	if namespace := hr.String("spec", "targetNamespace"); namespace != "" {
		return namespace
	}
	return hr.Namespace()
}

func retryCommand(hr Object) string {
	return fmt.Sprintf(`kubectl -n %s annotate helmrelease %s reconcile.fluxcd.io/requestedAt="$(date +%%s)" --overwrite`, hr.Namespace(), hr.Name())
}

func describeCommand(kind, namespace, name string) string {
	return fmt.Sprintf("kubectl -n %s describe %s %s", namespace, strings.ToLower(kind), name)
}

// deleteCommand gives the command that lets a release recreate an object whose immutable field changed.
func deleteCommand(kind, namespace, name string) string {
	switch kind {
	case "Deployment", "DaemonSet", "ReplicaSet", "Service", "Job":
		return fmt.Sprintf("kubectl -n %s delete %s %s", namespace, strings.ToLower(kind), name)
	case "StatefulSet":
		// the pods and the volumes stay, the new StatefulSet adopts them
		return fmt.Sprintf("kubectl -n %s delete statefulset %s --cascade=orphan", namespace, name)
	}
	return ""
}

func resourceOf(kind string) string {
	switch kind {
	case "Deployment":
		return "deployments.apps"
	case "StatefulSet":
		return "statefulsets.apps"
	case "DaemonSet":
		return "daemonsets.apps"
	case "ReplicaSet":
		return "replicasets.apps"
	case "Job":
		return "jobs.batch"
	case "Service":
		return "services"
	case "PersistentVolumeClaim":
		return "persistentvolumeclaims"
	}
	return strings.ToLower(kind) + "s"
}

func immutableKey(kind, namespace, name, field string) string {
	return fmt.Sprintf("immutable:%s/%s/%s:%s", kind, namespace, name, field)
}

// immutableFinding is shared by the checks that find a field that cannot be updated in place.
func immutableFinding(check string, hr Object, kind, namespace, name, field, live, wanted string) Finding {
	finding := Finding{
		Check:     check,
		Severity:  SeverityError,
		Namespace: hr.Namespace(),
		Object:    hr.Ref(),
		Message:   fmt.Sprintf("%s %s/%s: %s is immutable and differs from the live object (live %s, chart %s)", kind, namespace, name, field, live, wanted),
		Cause:     "the live object was created by an older version of the chart and the field cannot be updated in place, so every upgrade of the release fails and the pods of the release do not roll out",
		Key:       immutableKey(kind, namespace, name, field),
	}
	if command := deleteCommand(kind, namespace, name); command != "" {
		finding.Fix = []string{command, retryCommand(hr)}
	} else {
		finding.Cause = "a field of a volume claim cannot be updated in place: the claim has to be recreated, which loses its data"
	}
	return finding
}

// helmReleaseFailed explains each Flux HelmRelease that is Ready=False, by reading the failure message.
// The releases that only wait for a dependency are left to the dependency-graph check.
type helmReleaseFailed struct{}

func (helmReleaseFailed) Name() string { return "helmrelease-failed" }

func (c helmReleaseFailed) Run(env *Env) ([]Finding, error) {
	releases, err := env.List(helmReleaseResource, "", "")
	if err != nil {
		return nil, err
	}
	var findings []Finding
	for _, hr := range releases {
		ready := readyCondition(hr)
		if isSuspended(hr) || ready.Status != "False" || dependencyNotReadyRe.MatchString(ready.Message) {
			continue
		}
		findings = append(findings, c.classify(env, hr, ready))
	}
	return findings, nil
}

func (c helmReleaseFailed) classify(env *Env, hr Object, ready Condition) Finding {
	message := ready.Message
	finding := Finding{
		Check:     c.Name(),
		Severity:  SeverityError,
		Namespace: hr.Namespace(),
		Object:    hr.Ref(),
		Message:   message,
	}

	if m := immutableRe.FindStringSubmatch(message); m != nil {
		namespace, name, kind, field, wanted := m[1], m[2], m[3], m[4], m[5]
		live := "unknown"
		if object, err := env.Get(resourceOf(kind), namespace, name); err == nil {
			live = canonical(object.Path(strings.Split(field, ".")...))
		}
		return immutableFinding(c.Name(), hr, kind, namespace, name, field, live, wanted)
	}

	if m := conflictRe.FindStringSubmatch(message); m != nil {
		finding.Cause = fmt.Sprintf("a field of the release is owned by another manager (%s): a manual edit or another controller changed it", m[1])
		finding.Fix = []string{
			"find the field in the managedFields of the object named in the message (kubectl get <kind> <name> -n <namespace> -o yaml --show-managed-fields) and stop the other manager from setting it",
			retryCommand(hr),
		}
		return finding
	}

	if m := missingDependencyRe.FindStringSubmatch(message); m != nil {
		dependency := m[1]
		app := strings.TrimPrefix(dependency[strings.LastIndex(dependency, "/")+1:], "app-")
		finding.Cause = fmt.Sprintf("the HelmRelease %s it depends on does not exist: the app is not enabled on this cluster", dependency)
		finding.Fix = []string{
			fmt.Sprintf("enable the app %q on the cluster, or remove the dependency (apps.<app>.dependsOn.%s: false in the bcl config)", app, app),
		}
		return finding
	}

	if strings.Contains(message, operationInProgress) {
		finding.Cause = "a previous Helm action was interrupted (helm-controller restarted or lost the API): the release stays in a pending state that blocks every new action"
		finding.Fix = []string{
			fmt.Sprintf("kubectl -n %s get secrets -l owner=helm,name=%s,status!=deployed,status!=superseded", storageNamespace(hr), releaseName(hr)),
			"remove the pending revision (secret sh.helm.release.v1.<release>.v<revision>) listed above, then retry",
			retryCommand(hr),
		}
		return finding
	}

	if strings.Contains(message, "timeout waiting for") || strings.Contains(message, "context deadline exceeded") || strings.Contains(message, "timed out waiting") {
		finding.Cause = "an action hit its timeout: the resources of the release did not become ready in time, or the API is too slow"
		if m := waitingForRe.FindStringSubmatch(message); m != nil {
			finding.Cause = "the resources of the release did not become ready in time: " + m[1]
			for _, waited := range waitedResourceRe.FindAllStringSubmatch(m[1], -1) {
				finding.Fix = append(finding.Fix, describeCommand(waited[1], waited[2], waited[3]))
			}
		}
		finding.Fix = append(finding.Fix, describeCommand("helmrelease", hr.Namespace(), hr.Name()), retryCommand(hr))
		return finding
	}

	finding.Cause = "the failure is not recognised by the doctor, read the message"
	finding.Fix = []string{describeCommand("helmrelease", hr.Namespace(), hr.Name()), retryCommand(hr)}
	return finding
}
