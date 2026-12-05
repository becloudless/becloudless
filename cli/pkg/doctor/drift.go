package doctor

import (
	"bytes"
	"compress/gzip"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"

	"gopkg.in/yaml.v3"
)

// immutableDrift lists every immutable field that differs between the live objects and the manifest of the failed
// Helm revision. Helm stops at the first object it cannot update, so without this each fix reveals the next one.
//
// It needs to read the Helm release secrets, it is skipped when the access is forbidden.
type immutableDrift struct{}

func (immutableDrift) Name() string { return "immutable-drift" }

func (c immutableDrift) Run(env *Env) ([]Finding, error) {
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
		manifest, err := attemptedManifest(env, hr)
		if err != nil {
			return findings, err
		}
		if manifest == "" {
			continue
		}
		documents, err := parseManifest(manifest)
		if err != nil {
			findings = append(findings, Finding{
				Check: c.Name(), Severity: SeverityWarning, Namespace: hr.Namespace(), Object: hr.Ref(),
				Message: "the manifest of the failed revision cannot be read: " + err.Error(),
			})
			continue
		}
		for _, document := range documents {
			found, err := c.compare(env, hr, document)
			if err != nil {
				return findings, err
			}
			findings = append(findings, found...)
		}
	}
	return findings, nil
}

func (c immutableDrift) compare(env *Env, hr Object, desired Object) ([]Finding, error) {
	kind := desired.Kind()
	if len(immutablePaths(kind)) == 0 {
		return nil, nil
	}
	namespace := desired.Namespace()
	if namespace == "" {
		namespace = targetNamespace(hr)
	}
	live, err := env.Get(resourceOf(kind), namespace, desired.Name())
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			return nil, nil // will be created
		}
		return nil, err
	}
	var findings []Finding
	for _, d := range immutableDrifts(kind, desired, live) {
		findings = append(findings, immutableFinding(c.Name(), hr, kind, namespace, desired.Name(), d.field, d.live, d.wanted))
	}
	return findings, nil
}

type drift struct{ field, live, wanted string }

func immutablePaths(kind string) [][]string {
	switch kind {
	case "Deployment", "DaemonSet", "ReplicaSet":
		return [][]string{{"spec", "selector"}}
	case "StatefulSet":
		return [][]string{{"spec", "selector"}, {"spec", "serviceName"}, {"spec", "volumeClaimTemplates"}}
	case "Service":
		return [][]string{{"spec", "clusterIP"}}
	case "PersistentVolumeClaim":
		return [][]string{{"spec", "storageClassName"}, {"spec", "accessModes"}, {"spec", "volumeName"}}
	}
	return nil
}

// immutableDrifts compares the fields that the manifest sets, a field it leaves out is defaulted by the API.
func immutableDrifts(kind string, desired, live Object) []drift {
	var drifts []drift
	for _, path := range immutablePaths(kind) {
		wanted := desired.Path(path...)
		if wanted == nil {
			continue
		}
		field := strings.Join(path, ".")
		if path[len(path)-1] == "volumeClaimTemplates" {
			drifts = append(drifts, claimTemplateDrifts(desired, live)...)
			continue
		}
		if canonical(wanted) != canonical(live.Path(path...)) {
			drifts = append(drifts, drift{field: field, live: canonical(live.Path(path...)), wanted: canonical(wanted)})
		}
	}
	return drifts
}

func claimTemplateDrifts(desired, live Object) []drift {
	liveByName := map[string]Object{}
	for _, item := range live.Slice("spec", "volumeClaimTemplates") {
		if m, ok := item.(map[string]any); ok {
			liveByName[Object(m).String("metadata", "name")] = Object(m)
		}
	}
	var drifts []drift
	for _, item := range desired.Slice("spec", "volumeClaimTemplates") {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		wanted := Object(m)
		name := wanted.String("metadata", "name")
		field := "spec.volumeClaimTemplates[" + name + "]"
		current, found := liveByName[name]
		if !found {
			drifts = append(drifts, drift{field: field, live: "absent", wanted: "present"})
			continue
		}
		for _, path := range [][]string{{"spec", "storageClassName"}, {"spec", "accessModes"}, {"spec", "resources", "requests", "storage"}} {
			value := wanted.Path(path...)
			if value != nil && canonical(value) != canonical(current.Path(path...)) {
				drifts = append(drifts, drift{field: field + "." + strings.Join(path[1:], "."), live: canonical(current.Path(path...)), wanted: canonical(value)})
			}
		}
	}
	return drifts
}

// attemptedManifest returns the manifest of the latest Helm revision when it is a failed or pending one: that is the
// manifest that Flux tried to apply. It is empty when the latest revision is a deployed one (nothing to compare).
func attemptedManifest(env *Env, hr Object) (string, error) {
	secrets, err := env.List("secrets", storageNamespace(hr), "owner=helm,name="+releaseName(hr))
	if err != nil {
		return "", err
	}
	var latest Object
	latestVersion := -1
	for _, secret := range secrets {
		version, err := strconv.Atoi(secret.Label("version"))
		if err == nil && version > latestVersion {
			latest, latestVersion = secret, version
		}
	}
	if latest == nil {
		return "", nil
	}
	if status := latest.Label("status"); status != "failed" && !strings.HasPrefix(status, "pending-") {
		return "", nil
	}
	return decodeReleaseManifest(latest)
}

// decodeReleaseManifest reads the manifest out of a Helm release secret: base64 (kubernetes) of base64 of gzip of JSON.
func decodeReleaseManifest(secret Object) (string, error) {
	outer, err := base64.StdEncoding.DecodeString(secret.String("data", "release"))
	if err != nil {
		return "", fmt.Errorf("the Helm release secret %s is not base64: %w", secret.Ref(), err)
	}
	payload, err := base64.StdEncoding.DecodeString(string(outer))
	if err != nil {
		return "", fmt.Errorf("the Helm release secret %s is not base64 twice: %w", secret.Ref(), err)
	}
	if len(payload) > 2 && payload[0] == 0x1f && payload[1] == 0x8b {
		reader, err := gzip.NewReader(bytes.NewReader(payload))
		if err != nil {
			return "", fmt.Errorf("the Helm release secret %s is not gzip: %w", secret.Ref(), err)
		}
		if payload, err = io.ReadAll(reader); err != nil {
			return "", fmt.Errorf("the Helm release secret %s cannot be unzipped: %w", secret.Ref(), err)
		}
	}
	var release struct {
		Manifest string `json:"manifest"`
	}
	if err := json.Unmarshal(payload, &release); err != nil {
		return "", fmt.Errorf("the Helm release secret %s is not a release: %w", secret.Ref(), err)
	}
	return release.Manifest, nil
}

func parseManifest(manifest string) ([]Object, error) {
	var documents []Object
	decoder := yaml.NewDecoder(strings.NewReader(manifest))
	for {
		var document map[string]any
		if err := decoder.Decode(&document); err != nil {
			if errors.Is(err, io.EOF) {
				return documents, nil
			}
			return nil, err
		}
		if len(document) > 0 {
			documents = append(documents, Object(document))
		}
	}
}
