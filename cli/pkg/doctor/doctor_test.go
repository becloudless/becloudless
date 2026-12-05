package doctor

import (
	"bytes"
	"compress/gzip"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

var testNow = time.Date(2026, 5, 1, 12, 0, 0, 0, time.UTC)

// fakeCluster serves objects from memory.
type fakeCluster struct {
	lists     map[string][]Object
	gets      map[string]Object
	forbidden map[string]bool
	raw       []time.Duration
	rawErr    error
	rawCalls  int
	// logs is served by "namespace/pod/container" (previous run) and "namespace/pod/container/current".
	logs map[string]string
}

func (f *fakeCluster) Logs(namespace, pod, container string, previous bool, tail int) (string, error) {
	key := namespace + "/" + pod + "/" + container
	if !previous {
		key += "/current"
	}
	if text, ok := f.logs[key]; ok {
		return text, nil
	}
	return "", fmt.Errorf("%w: logs %s", ErrNotFound, key)
}

func (f *fakeCluster) List(resource, namespace, selector string) ([]Object, error) {
	if f.forbidden[resource] {
		return nil, fmt.Errorf("%w: %s", ErrForbidden, resource)
	}
	var items []Object
	for _, item := range f.lists[resource] {
		if namespace != "" && item.Namespace() != namespace {
			continue
		}
		if !matchSelector(item, selector) {
			continue
		}
		items = append(items, item)
	}
	return items, nil
}

func (f *fakeCluster) Get(resource, namespace, name string) (Object, error) {
	if object, ok := f.gets[resource+"/"+namespace+"/"+name]; ok {
		return object, nil
	}
	return nil, fmt.Errorf("%w: %s %s/%s", ErrNotFound, resource, namespace, name)
}

func (f *fakeCluster) Raw(string) (time.Duration, error) {
	if f.rawErr != nil {
		return 0, f.rawErr
	}
	d := f.raw[f.rawCalls%len(f.raw)]
	f.rawCalls++
	return d, nil
}

func matchSelector(object Object, selector string) bool {
	if selector == "" {
		return true
	}
	for _, requirement := range strings.Split(selector, ",") {
		key, value, _ := strings.Cut(requirement, "=")
		if object.Label(key) != value {
			return false
		}
	}
	return true
}

func objects(t *testing.T, text string) []Object {
	t.Helper()
	var items []Object
	require.NoError(t, json.Unmarshal([]byte(text), &items))
	return items
}

func object(t *testing.T, text string) Object {
	t.Helper()
	var o Object
	require.NoError(t, json.Unmarshal([]byte(text), &o))
	return o
}

func newTestEnv(cluster *fakeCluster) *Env {
	options := DefaultOptions()
	options.Now = func() time.Time { return testNow }
	return NewEnv(cluster, options)
}

func ago(d time.Duration) string { return testNow.Add(-d).Format(time.RFC3339) }

func helmRelease(namespace, name, status, reason, message string, extra string) string {
	return fmt.Sprintf(`{"kind":"HelmRelease","metadata":{"namespace":%q,"name":%q},%s"status":{"conditions":[{"type":"Ready","status":%q,"reason":%q,"message":%q,"lastTransitionTime":%q}]}}`,
		namespace, name, extra, status, reason, message, ago(6*time.Hour))
}

const pushproxMessage = `Helm upgrade failed for release prometheus/app-prometheus with chart app-prometheus@0.0.0+4b8cb9646ea6: server-side apply failed for object prometheus/pushprox apps/v1, Kind=Deployment: Deployment.apps "pushprox" is invalid: spec.selector: Invalid value: {"matchLabels":{"app.kubernetes.io/component":"pushprox","app.kubernetes.io/instance":"app-prometheus","app.kubernetes.io/name":"app-prometheus"}}: field is immutable`

func pushproxCluster(t *testing.T) *fakeCluster {
	return &fakeCluster{
		lists: map[string][]Object{
			helmReleaseResource: {object(t, helmRelease("prometheus", "app-prometheus", "False", "UpgradeFailed", pushproxMessage, ""))},
		},
		gets: map[string]Object{
			"deployments.apps/prometheus/pushprox": object(t, `{"kind":"Deployment","metadata":{"namespace":"prometheus","name":"pushprox"},"spec":{"selector":{"matchLabels":{"app.kubernetes.io/name":"pushprox"}}}}`),
		},
	}
}

func TestHelmReleaseFailedImmutableSelector(t *testing.T) {
	findings, err := helmReleaseFailed{}.Run(newTestEnv(pushproxCluster(t)))
	require.NoError(t, err)
	require.Len(t, findings, 1)

	f := findings[0]
	assert.Equal(t, SeverityError, f.Severity)
	assert.Equal(t, "prometheus", f.Namespace)
	assert.Equal(t, "prometheus/app-prometheus", f.Object)
	assert.Contains(t, f.Message, "Deployment prometheus/pushprox: spec.selector is immutable")
	assert.Contains(t, f.Message, `live {"matchLabels":{"app.kubernetes.io/name":"pushprox"}}`)
	assert.Contains(t, f.Message, `"app.kubernetes.io/component":"pushprox"`)
	assert.Equal(t, "kubectl -n prometheus delete deployment pushprox", f.Fix[0])
	assert.Equal(t, "immutable:Deployment/prometheus/pushprox:spec.selector", f.Key)
}

func TestHelmReleaseFailedClassification(t *testing.T) {
	tests := []struct {
		name       string
		status     string
		message    string
		wantCause  string
		wantFix    string
		wantNoItem bool
	}{
		{name: "dependency not ready is left to the graph", status: "False", message: "dependency 'cilium/app-cilium' is not ready", wantNoItem: true},
		{name: "ready", status: "True", message: "ok", wantNoItem: true},
		{name: "unknown is left to the stuck check", status: "Unknown", message: "Running 'upgrade' action with timeout of 10m0s", wantNoItem: true},
		{name: "missing dependency", status: "False", message: "dependency/ unable to get 'intel-gpu-plugin/app-intel-gpu-plugin' dependency: helmreleases.helm.toolkit.fluxcd.io \"app-intel-gpu-plugin\" not found",
			wantCause: "does not exist", wantFix: `enable the app "intel-gpu-plugin"`},
		{name: "conflict", status: "False", message: `Apply failed with 1 conflict: conflict with "kubectl-client-side-apply" using v1: .spec.replicas`,
			wantCause: "kubectl-client-side-apply", wantFix: "managedFields"},
		{name: "operation in progress", status: "False", message: "Helm upgrade failed: another operation (install/upgrade/rollback) is in progress",
			wantCause: "interrupted", wantFix: "status!=deployed"},
		{name: "timeout with resources", status: "False", message: "Helm install failed: timeout waiting for: [Kustomization/flux-system/flux status: 'InProgress', Deployment/kyverno/kyverno-admission status: 'InProgress']",
			wantCause: "did not become ready", wantFix: "kubectl -n kyverno describe deployment kyverno-admission"},
		{name: "deadline", status: "False", message: "context deadline exceeded", wantCause: "timeout", wantFix: "describe helmrelease"},
		{name: "unknown failure", status: "False", message: "something new", wantCause: "not recognised", wantFix: "describe helmrelease"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			cluster := &fakeCluster{lists: map[string][]Object{helmReleaseResource: {object(t, helmRelease("ns", "app-x", tt.status, "Reason", tt.message, ""))}}}
			findings, err := helmReleaseFailed{}.Run(newTestEnv(cluster))
			require.NoError(t, err)
			if tt.wantNoItem {
				assert.Empty(t, findings)
				return
			}
			require.Len(t, findings, 1)
			assert.Contains(t, findings[0].Cause, tt.wantCause)
			assert.Contains(t, strings.Join(findings[0].Fix, "\n"), tt.wantFix)
		})
	}
}

func TestHelmReleaseFailedSkipsSuspended(t *testing.T) {
	cluster := &fakeCluster{lists: map[string][]Object{helmReleaseResource: {
		object(t, helmRelease("ns", "app-x", "False", "UpgradeFailed", "boom", `"spec":{"suspend":true},`)),
	}}}
	findings, err := helmReleaseFailed{}.Run(newTestEnv(cluster))
	require.NoError(t, err)
	assert.Empty(t, findings)
}

func encodeRelease(t *testing.T, manifest string) string {
	t.Helper()
	payload, err := json.Marshal(map[string]string{"manifest": manifest})
	require.NoError(t, err)
	var zipped bytes.Buffer
	writer := gzip.NewWriter(&zipped)
	_, err = writer.Write(payload)
	require.NoError(t, err)
	require.NoError(t, writer.Close())
	inner := base64.StdEncoding.EncodeToString(zipped.Bytes())
	return base64.StdEncoding.EncodeToString([]byte(inner))
}

func releaseSecret(t *testing.T, namespace, release string, version int, status, manifest string) Object {
	return object(t, fmt.Sprintf(`{"kind":"Secret","metadata":{"namespace":%q,"name":"sh.helm.release.v1.%s.v%d","labels":{"owner":"helm","name":%q,"version":"%d","status":%q}},"data":{"release":%q}}`,
		namespace, release, version, release, version, status, encodeRelease(t, manifest)))
}

const driftManifest = `
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pushprox
  namespace: prometheus
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: pushprox
      app.kubernetes.io/name: app-prometheus
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: prometheus
spec:
  serviceName: prometheus
  selector:
    matchLabels:
      app: prometheus
  volumeClaimTemplates:
    - metadata:
        name: data
      spec:
        accessModes: [ReadWriteOnce]
        storageClassName: longhorn
        resources:
          requests:
            storage: 20Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: same
  namespace: prometheus
spec:
  selector:
    matchLabels:
      app: same
---
apiVersion: v1
kind: Service
metadata:
  name: brand-new
  namespace: prometheus
spec:
  clusterIP: 10.0.0.9
`

func driftCluster(t *testing.T, status string) *fakeCluster {
	cluster := pushproxCluster(t)
	cluster.lists["secrets"] = []Object{
		releaseSecret(t, "prometheus", "app-prometheus", 1, "superseded", "kind: ConfigMap"),
		releaseSecret(t, "prometheus", "app-prometheus", 2, status, driftManifest),
	}
	cluster.gets["statefulsets.apps/prometheus/prometheus"] = object(t, `{"kind":"StatefulSet","metadata":{"namespace":"prometheus","name":"prometheus"},"spec":{"serviceName":"prometheus","selector":{"matchLabels":{"app":"prometheus"}},"volumeClaimTemplates":[{"metadata":{"name":"data"},"spec":{"accessModes":["ReadWriteOnce"],"storageClassName":"longhorn","volumeMode":"Filesystem","resources":{"requests":{"storage":"10Gi"}}}}]}}`)
	cluster.gets["deployments.apps/prometheus/same"] = object(t, `{"kind":"Deployment","metadata":{"namespace":"prometheus","name":"same"},"spec":{"selector":{"matchLabels":{"app":"same"}},"replicas":1}}`)
	return cluster
}

func TestImmutableDriftListsAllObjectsOfTheFailedRevision(t *testing.T) {
	findings, err := immutableDrift{}.Run(newTestEnv(driftCluster(t, "failed")))
	require.NoError(t, err)

	var messages []string
	for _, f := range findings {
		messages = append(messages, f.Message)
	}
	require.Len(t, findings, 2, strings.Join(messages, "\n"))
	assert.Contains(t, findings[0].Message, "Deployment prometheus/pushprox: spec.selector")
	assert.Contains(t, findings[1].Message, "StatefulSet prometheus/prometheus: spec.volumeClaimTemplates[data].resources.requests.storage")
	assert.Contains(t, findings[1].Message, `live "10Gi", chart "20Gi"`)
	assert.Equal(t, "kubectl -n prometheus delete statefulset prometheus --cascade=orphan", findings[1].Fix[0])
}

func TestImmutableDriftIgnoresADeployedRevision(t *testing.T) {
	findings, err := immutableDrift{}.Run(newTestEnv(driftCluster(t, "deployed")))
	require.NoError(t, err)
	assert.Empty(t, findings)
}

func TestImmutableDriftIsDeduplicatedWithTheFailedCheck(t *testing.T) {
	report := Run(newTestEnv(driftCluster(t, "failed")), []Check{helmReleaseFailed{}, immutableDrift{}})
	var selectors int
	for _, f := range report.Findings {
		if strings.Contains(f.Message, "pushprox") {
			selectors++
		}
	}
	assert.Equal(t, 1, selectors)
	assert.Len(t, report.Findings, 2)
}

func TestForbiddenSecretsSkipTheDriftCheckOnly(t *testing.T) {
	cluster := driftCluster(t, "failed")
	cluster.forbidden = map[string]bool{"secrets": true}
	report := Run(newTestEnv(cluster), []Check{helmReleaseFailed{}, immutableDrift{}})
	require.Len(t, report.Findings, 2)
	assert.Equal(t, SeverityError, report.Findings[0].Severity)
	assert.Equal(t, "helmrelease-failed", report.Findings[0].Check)
	assert.Equal(t, SeverityInfo, report.Findings[1].Severity)
	assert.Contains(t, report.Findings[1].Message, "forbidden")
}

func TestHelmReleaseStuck(t *testing.T) {
	stuck := fmt.Sprintf(`{"metadata":{"namespace":"ns","name":"app-stuck"},"status":{"conditions":[{"type":"Ready","status":"Unknown","message":"Running 'upgrade' action with timeout of 10m0s","lastTransitionTime":%q}]}}`, ago(6*time.Hour))
	recent := fmt.Sprintf(`{"metadata":{"namespace":"ns","name":"app-recent"},"status":{"conditions":[{"type":"Ready","status":"Unknown","message":"Running 'upgrade' action with timeout of 10m0s","lastTransitionTime":%q}]}}`, ago(5*time.Minute))
	cluster := &fakeCluster{lists: map[string][]Object{helmReleaseResource: {object(t, stuck), object(t, recent)}}}

	findings, err := helmReleaseStuck{}.Run(newTestEnv(cluster))
	require.NoError(t, err)
	require.Len(t, findings, 1)
	assert.Equal(t, "ns/app-stuck", findings[0].Object)
	assert.Contains(t, findings[0].Message, "'upgrade' action has been running for 6h with a timeout of 10m0s")
}

func graphRelease(t *testing.T, name, status string, dependsOn ...string) Object {
	var deps []string
	for _, d := range dependsOn {
		deps = append(deps, fmt.Sprintf(`{"name":%q}`, d))
	}
	return object(t, fmt.Sprintf(`{"metadata":{"namespace":"ns","name":%q},"spec":{"dependsOn":[%s]},"status":{"conditions":[{"type":"Ready","status":%q,"reason":"Reason","message":"msg","lastTransitionTime":%q}]}}`,
		name, strings.Join(deps, ","), status, ago(6*time.Hour)))
}

func TestDependencyGraphReportsOnlyRootCauses(t *testing.T) {
	cluster := &fakeCluster{lists: map[string][]Object{helmReleaseResource: {
		graphRelease(t, "cilium", "False"),
		graphRelease(t, "longhorn", "False", "cilium"),
		graphRelease(t, "app-a", "False", "longhorn"),
		graphRelease(t, "app-b", "False", "cilium"),
		graphRelease(t, "app-ok", "True", "cilium"),
		graphRelease(t, "other-root", "False"),
	}}}
	findings, err := dependencyGraph{}.Run(newTestEnv(cluster))
	require.NoError(t, err)
	require.Len(t, findings, 1, "other-root blocks nothing and the waiting releases are not reported")
	assert.Equal(t, "ns/cilium", findings[0].Object)
	assert.Equal(t, []string{"ns/app-a", "ns/app-b", "ns/longhorn"}, findings[0].Blocks)
	assert.Equal(t, SeverityWarning, findings[0].Severity)
}

func TestDependencyGraphCycle(t *testing.T) {
	cluster := &fakeCluster{lists: map[string][]Object{helmReleaseResource: {
		graphRelease(t, "a", "False", "b"),
		graphRelease(t, "b", "False", "a"),
	}}}
	findings, err := dependencyGraph{}.Run(newTestEnv(cluster))
	require.NoError(t, err)
	require.Len(t, findings, 1)
	assert.Equal(t, SeverityError, findings[0].Severity)
	assert.Contains(t, findings[0].Message, "ns/a, ns/b")
}

func TestChartBehind(t *testing.T) {
	release := func(name, deployed string) Object {
		return object(t, fmt.Sprintf(`{"metadata":{"namespace":"ns","name":%q},"status":{"helmChart":"ns/ns-%s","history":[{"status":"failed","chartVersion":"9.9.9"},{"status":"deployed","chartVersion":%q}],"conditions":[{"type":"Ready","status":"False","reason":"UpgradeFailed","message":"boom"}]}}`, name, name, deployed))
	}
	chart := func(name, revision string, age time.Duration) Object {
		return object(t, fmt.Sprintf(`{"metadata":{"namespace":"ns","name":"ns-%s"},"status":{"artifact":{"revision":%q,"lastUpdateTime":%q}}}`, name, revision, ago(age)))
	}
	cluster := &fakeCluster{lists: map[string][]Object{
		helmReleaseResource: {release("old", "1.0.0"), release("current", "2.0.0"), release("fresh", "1.0.0")},
		helmChartResource:   {chart("old", "2.0.0", 3*time.Hour), chart("current", "2.0.0", 3*time.Hour), chart("fresh", "2.0.0", time.Minute)},
	}}
	findings, err := chartBehind{}.Run(newTestEnv(cluster))
	require.NoError(t, err)
	require.Len(t, findings, 1)
	assert.Equal(t, "ns/old", findings[0].Object)
	assert.Contains(t, findings[0].Message, "runs the chart 1.0.0 but the source has had 2.0.0 for 3h")
	assert.Contains(t, findings[0].Cause, "boom")
}

func pod(t *testing.T, namespace, name, phase, extra string) Object {
	return object(t, fmt.Sprintf(`{"metadata":{"namespace":%q,"name":%q,"creationTimestamp":%q},"status":{"phase":%q%s}}`, namespace, name, ago(48*time.Hour), phase, extra))
}

func TestFluxControllersAndStalePodsShareTheKey(t *testing.T) {
	crashing := pod(t, "flux-system", "kustomize-controller-1", "Running",
		fmt.Sprintf(`,"containerStatuses":[{"name":"manager","restartCount":214,"state":{"waiting":{"reason":"CrashLoopBackOff"}},"lastState":{"terminated":{"reason":"OOMKilled","exitCode":137,"finishedAt":%q}}}]`, ago(time.Minute)))
	cluster := &fakeCluster{lists: map[string][]Object{"pods": {crashing}}}

	report := Run(newTestEnv(cluster), []Check{fluxControllers{}, stalePods{}})
	require.Len(t, report.Findings, 1)
	assert.Equal(t, "flux-controllers", report.Findings[0].Check)
	assert.Contains(t, report.Findings[0].Message, "CrashLoopBackOff after 214 restarts (last exit: OOMKilled, exit code 137)")
}

func TestCrashLoopExplainsTheContainer(t *testing.T) {
	crashing := object(t, fmt.Sprintf(`{"metadata":{"namespace":"app","name":"web-1","creationTimestamp":%q},
		"spec":{"containers":[{"name":"sidecar"},{"name":"web","resources":{"limits":{"memory":"256Mi"}}}]},
		"status":{"phase":"Running","containerStatuses":[
			{"name":"sidecar","restartCount":0,"state":{"running":{}}},
			{"name":"web","restartCount":7,"state":{"waiting":{"reason":"CrashLoopBackOff"}},
			 "lastState":{"terminated":{"reason":"OOMKilled","exitCode":137,"startedAt":%q,"finishedAt":%q}}}]}}`,
		ago(time.Hour), ago(2*time.Minute+20*time.Second), ago(2*time.Minute)))
	events := objects(t, fmt.Sprintf(`[
		{"metadata":{"namespace":"app","name":"e1"},"involvedObject":{"name":"web-1"},"reason":"Unhealthy","message":"Readiness probe failed: old","lastTimestamp":%q},
		{"metadata":{"namespace":"app","name":"e2"},"involvedObject":{"name":"web-1"},"reason":"Unhealthy","message":"Liveness probe failed: HTTP probe failed with statuscode: 500","lastTimestamp":%q},
		{"metadata":{"namespace":"app","name":"e3"},"involvedObject":{"name":"other"},"reason":"Unhealthy","message":"Liveness probe failed: other pod","lastTimestamp":%q}]`,
		ago(time.Minute), ago(3*time.Minute), ago(time.Second)))
	cluster := &fakeCluster{
		lists: map[string][]Object{"pods": {crashing}, "events": events},
		logs:  map[string]string{"app/web-1/web": "starting\n\npanic: cannot connect to the database\n"},
	}

	findings, err := stalePods{}.Run(newTestEnv(cluster))
	require.NoError(t, err)
	require.Len(t, findings, 1)
	f := findings[0]
	assert.Equal(t, SeverityError, f.Severity)
	assert.Equal(t, "container web is in CrashLoopBackOff after 7 restarts (last exit: OOMKilled, exit code 137)", f.Message)
	assert.Contains(t, f.Cause, "memory limit (256Mi)")
	assert.Contains(t, f.Cause, "lives only 20s")
	assert.Contains(t, f.Cause, "Liveness probe failed: HTTP probe failed with statuscode: 500")
	assert.NotContains(t, f.Cause, "other pod")
	assert.Equal(t, []string{"starting", "panic: cannot connect to the database"}, f.Logs)
	assert.Equal(t, "kubectl -n app logs web-1 -c web --previous", f.Fix[0])
	assert.Contains(t, f.Fix, "raise resources.limits.memory of container web in the chart values")
}

func TestCrashLoopOfSeveralContainersAndInitContainer(t *testing.T) {
	crashing := pod(t, "app", "multi", "Pending", `,"initContainerStatuses":[{"name":"migrate","restartCount":4,"state":{"waiting":{"reason":"CrashLoopBackOff"}},"lastState":{"terminated":{"reason":"Error","exitCode":127,"finishedAt":"`+ago(time.Minute)+`"}}}]`)
	cluster := &fakeCluster{
		lists: map[string][]Object{"pods": {crashing}},
		// no previous run: the current logs are used
		logs: map[string]string{"app/multi/migrate/current": "sh: migrate: not found"},
	}

	findings, err := stalePods{}.Run(newTestEnv(cluster))
	require.NoError(t, err)
	require.Len(t, findings, 1)
	assert.Contains(t, findings[0].Message, "init container migrate is in CrashLoopBackOff after 4 restarts (last exit: Error, exit code 127)")
	assert.Contains(t, findings[0].Cause, "command is not found in the image")
	assert.Equal(t, []string{"sh: migrate: not found"}, findings[0].Logs)
}

func TestCrashLoopLogsCanBeDisabledAndAreCapped(t *testing.T) {
	crash := func(name string) Object {
		return pod(t, "a", name, "Running", `,"containerStatuses":[{"name":"c","restartCount":5,"state":{"waiting":{"reason":"CrashLoopBackOff"}},"lastState":{"terminated":{"reason":"Error","exitCode":1}}}]`)
	}
	logs := map[string]string{"a/one/c": "boom", "a/two/c": "boom"}
	cluster := &fakeCluster{lists: map[string][]Object{"pods": {crash("one"), crash("two")}}, logs: logs}

	env := newTestEnv(cluster)
	env.Options.MaxLogFetches = 1
	findings, err := stalePods{}.Run(env)
	require.NoError(t, err)
	require.Len(t, findings, 2)
	assert.Equal(t, []string{"boom"}, findings[0].Logs)
	assert.Empty(t, findings[1].Logs, "only one log read is allowed")

	env = newTestEnv(cluster)
	env.Options.LogLines = 0
	findings, err = stalePods{}.Run(env)
	require.NoError(t, err)
	require.Len(t, findings, 2)
	assert.Empty(t, findings[0].Logs)
	assert.Contains(t, findings[0].Cause, "exits with code 1")
}

func TestWriteTextShowsLogs(t *testing.T) {
	report := Report{Findings: []Finding{{Check: "stale-pods", Severity: SeverityError, Namespace: "a", Object: "a/p", Message: "m", Logs: []string{"line one", "line two"}}}}
	var out bytes.Buffer
	report.WriteText(&out, false)
	assert.Contains(t, out.String(), "      last logs:\n        | line one\n        | line two\n")
}

func TestStalePods(t *testing.T) {
	cluster := &fakeCluster{lists: map[string][]Object{"pods": {
		pod(t, "a", "pending", "Pending", `,"conditions":[{"type":"PodScheduled","status":"False","reason":"Unschedulable","message":"0/3 nodes available"}]`),
		pod(t, "a", "pulling", "Pending", `,"containerStatuses":[{"name":"c","state":{"waiting":{"reason":"ImagePullBackOff","message":"not found"}}}]`),
		pod(t, "a", "evicted", "Failed", `,"reason":"Evicted","message":"node pressure"`),
		pod(t, "a", "flapping", "Running", fmt.Sprintf(`,"containerStatuses":[{"name":"c","restartCount":12,"lastState":{"terminated":{"reason":"Error","exitCode":1,"finishedAt":%q}}}]`, ago(time.Hour))),
		pod(t, "a", "old-restarts", "Running", fmt.Sprintf(`,"containerStatuses":[{"name":"c","restartCount":95,"lastState":{"terminated":{"reason":"Error","exitCode":1,"finishedAt":%q}}}]`, ago(30*24*time.Hour))),
		pod(t, "a", "done", "Succeeded", ""),
		pod(t, "a", "healthy", "Running", `,"containerStatuses":[{"name":"c","restartCount":1}]`),
	}}}
	findings, err := stalePods{}.Run(newTestEnv(cluster))
	require.NoError(t, err)

	got := map[string]string{}
	for _, f := range findings {
		got[f.Object] = f.Message
	}
	require.Len(t, got, 4, "%v", got)
	assert.Contains(t, got["a/pending"], "Unschedulable: 0/3 nodes available")
	assert.Contains(t, got["a/pulling"], "ImagePullBackOff not found")
	assert.Contains(t, got["a/evicted"], "Evicted: node pressure")
	assert.Contains(t, got["a/flapping"], "restarted 12 times")
}

func TestStaleJobs(t *testing.T) {
	job := func(name, failed, extra string) Object {
		return object(t, fmt.Sprintf(`{"metadata":{"namespace":"ns","name":%q},"spec":{%s},"status":{"conditions":[{"type":"Failed","status":%q,"reason":"BackoffLimitExceeded","lastTransitionTime":%q}]}}`, name, extra, failed, ago(72*time.Hour)))
	}
	cluster := &fakeCluster{lists: map[string][]Object{"jobs.batch": {
		job("failed-no-ttl", "True", `"completions":1`),
		job("also-failed", "True", `"completions":1`),
		job("failed-ttl", "True", `"ttlSecondsAfterFinished":3600`),
		job("running", "False", `"completions":1`),
	}}}
	findings, err := staleJobs{}.Run(newTestEnv(cluster))
	require.NoError(t, err)
	require.Len(t, findings, 1)
	assert.Equal(t, "ns", findings[0].Namespace)
	assert.Contains(t, findings[0].Message, "2 failed Job(s) have no ttlSecondsAfterFinished (the oldest failed 3d ago): also-failed, failed-no-ttl")
	assert.Equal(t, "kubectl -n ns delete job also-failed failed-no-ttl", findings[0].Fix[0])
}

func TestAPILatency(t *testing.T) {
	tests := []struct {
		name     string
		raw      []time.Duration
		err      error
		severity Severity
		none     bool
		contains string
	}{
		{name: "fast", raw: []time.Duration{100 * time.Millisecond}, none: true},
		{name: "one slow call", raw: []time.Duration{100 * time.Millisecond, 100 * time.Millisecond, 2 * time.Second}, severity: SeverityWarning, contains: "2s (max)"},
		{name: "slow", raw: []time.Duration{6 * time.Second}, severity: SeverityError, contains: "6s (median)"},
		{name: "failing", err: fmt.Errorf("net/http: TLS handshake timeout"), severity: SeverityError, contains: "5 of 5 requests"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			findings, err := apiLatency{}.Run(newTestEnv(&fakeCluster{raw: tt.raw, rawErr: tt.err}))
			require.NoError(t, err)
			if tt.none {
				assert.Empty(t, findings)
				return
			}
			require.Len(t, findings, 1)
			assert.Equal(t, tt.severity, findings[0].Severity)
			assert.Contains(t, findings[0].Message, tt.contains)
		})
	}
}

type failingCheck struct{}

func (failingCheck) Name() string                { return "failing" }
func (failingCheck) Run(*Env) ([]Finding, error) { return nil, fmt.Errorf("boom") }

func TestRunKeepsGoingWhenACheckFails(t *testing.T) {
	report := Run(newTestEnv(pushproxCluster(t)), []Check{failingCheck{}, helmReleaseFailed{}})
	require.Len(t, report.Findings, 2)
	assert.Equal(t, "failing", report.Findings[0].Check)
	assert.Contains(t, report.Findings[0].Message, "the check could not run: boom")
	assert.Equal(t, "helmrelease-failed", report.Findings[1].Check)
}

func TestReportFilterAndCounts(t *testing.T) {
	report := Report{Findings: []Finding{
		{Namespace: "a", Severity: SeverityError},
		{Namespace: "b", Severity: SeverityWarning},
		{Severity: SeverityInfo},
	}}
	filtered := report.ForNamespaces([]string{"a"})
	assert.Len(t, filtered.Findings, 2)
	assert.Equal(t, 1, report.AtLeast(SeverityError))
	assert.Equal(t, 2, report.AtLeast(SeverityWarning))
	assert.Equal(t, 3, report.AtLeast(SeverityInfo))
	assert.Len(t, report.ForNamespaces(nil).Findings, 3)
	assert.Len(t, report.MinSeverity(SeverityError).Findings, 1)
	assert.Len(t, report.MinSeverity(SeverityWarning).Findings, 2)
}

func TestSelectChecks(t *testing.T) {
	checks := DefaultChecks()
	selected, err := SelectChecks(checks, []string{"stale-jobs", "api-latency"}, nil)
	require.NoError(t, err)
	assert.Equal(t, []string{"api-latency", "stale-jobs"}, CheckNames(selected))

	selected, err = SelectChecks(checks, nil, []string{"stale-jobs"})
	require.NoError(t, err)
	assert.Len(t, selected, len(checks)-1)

	_, err = SelectChecks(checks, []string{"nope"}, nil)
	assert.ErrorContains(t, err, `unknown check "nope"`)
}

func TestDefaultChecksHaveUniqueNames(t *testing.T) {
	seen := map[string]bool{}
	for _, name := range CheckNames(DefaultChecks()) {
		assert.False(t, seen[name], name)
		seen[name] = true
	}
}

func TestWriteText(t *testing.T) {
	report := Run(newTestEnv(pushproxCluster(t)), []Check{helmReleaseFailed{}})

	var withoutFix bytes.Buffer
	report.WriteText(&withoutFix, false)
	assert.Contains(t, withoutFix.String(), "prometheus\n  [ERROR] helmrelease-failed: prometheus/app-prometheus")
	assert.Contains(t, withoutFix.String(), "cause: ")
	assert.Contains(t, withoutFix.String(), "1 errors, 0 warnings, 0 info")
	assert.Contains(t, withoutFix.String(), "Run with --fix")
	assert.NotContains(t, withoutFix.String(), "kubectl -n prometheus delete")

	var withFix bytes.Buffer
	report.WriteText(&withFix, true)
	assert.Contains(t, withFix.String(), "kubectl -n prometheus delete deployment pushprox")

	var empty bytes.Buffer
	Report{}.WriteText(&empty, false)
	assert.Equal(t, "No problem found.\n", empty.String())
}

func TestWriteJSON(t *testing.T) {
	report := Run(newTestEnv(pushproxCluster(t)), []Check{helmReleaseFailed{}})
	var out bytes.Buffer
	require.NoError(t, report.WriteJSON(&out))

	var decoded struct {
		Summary  map[string]int `json:"summary"`
		Findings []struct {
			Check    string `json:"check"`
			Severity string `json:"severity"`
		} `json:"findings"`
	}
	require.NoError(t, json.Unmarshal(out.Bytes(), &decoded))
	assert.Equal(t, 1, decoded.Summary["error"])
	require.Len(t, decoded.Findings, 1)
	assert.Equal(t, "error", decoded.Findings[0].Severity)

	var empty bytes.Buffer
	require.NoError(t, Report{}.WriteJSON(&empty))
	assert.Contains(t, empty.String(), `"findings": []`)
}
