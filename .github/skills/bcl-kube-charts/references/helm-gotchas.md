# Helm and chart gotchas

## Stale packaged dependency

`helm dependency update` packs local `file://` dependencies into `charts/<dep>-<ver>.tgz`. `helm template/install` then reads only the tgz. Editing `charts/<dep>/` afterwards has no deterministic effect (sometimes the folder, sometimes the stale tgz). When iterating on a local library chart used as a dependency: `rm -rf charts/<dep> charts/<dep>-*.tgz`, copy the fresh chart, `helm dependency update .`.

## nil key through dot access

`$root.Values.foo.bar` fails with `nil pointer evaluating interface {}.bar` when `foo:` exists in `values.yaml` with no value (literal nil, not `{}`). Default the intermediate first: `$foo := $root.Values.foo | default dict`.

## sprig `merge` and zero values

`merge $dst $src` treats zero values already in `$dst` (`false`, `""`, `0`, `{}`) as unset and overwrites them with `$src`. So `merge . (dict "contentIsSpec" true)` turns an explicit `false` into `true`. To default a key only when absent: `{{- if not (hasKey $ctx "key") }}{{- $ctx = set $ctx "key" default }}{{- end }}`. `merge` also mutates its first argument in place (Go maps are references): copy first with `merge dict .` (empty `dict` as destination, so nothing is zero-valued there).

## sprig `dig` on `.Values`

`dig` needs a literal `map[string]interface{}`. The root `.Values` is a `chartutil.Values` and fails with `interface conversion`. Access one level first (`.Values.defaults | default dict`), or convert: `.Values | toYaml | fromYaml`.

## Duplicate `define`

Go templates allow redefining the same `{{ define "name" }}` in two files without error; the last parsed wins. A stray untracked file redefining a tracked helper (often a leftover of a rename) shows up as `no template "..." associated with template gotpl`. `git status --short templates/` and grep for the define name before assuming the file you were pointed at is the real implementation.

## Library charts cannot be rendered or unit-tested directly

`type: library` charts are not installable (`helm template .` fails) and `helm unittest .` fails every suite with `template ".../loader.yaml" not exists or not selected`. `ci/run.sh` and `tests/run.sh` build a throwaway wrapper chart. Recipe to run unit tests by hand, in ONE terminal call (shell variables are lost if the command moves to the background):

```bash
tmp=$(mktemp -d); mkdir -p "$tmp/charts" "$tmp/templates" "$tmp/tests"
# wrapper Chart.yaml with a file:// dependency on the library chart, templates/loader.yaml: {{ include "<lib>.loader.all" . }}
cp -r "$chart_dir" "$tmp/charts/<lib>"
rm -rf "$tmp/charts/<lib>/ci" "$tmp/charts/<lib>/generate" "$tmp/charts/<lib>/tests"   # the subchart's own tests/ must go too
cp "$chart_dir"/tests/*.yaml "$tmp/tests/"
(cd "$tmp" && helm dependency update . && helm unittest .)
```

The wrapper chart name hardcoded in `ci/run.sh` and `tests/run.sh` must match the one used by the goldens (`# Source:` line); a mismatch after a chart rename fails every case.

## Text with `{{` in the values of a sub-release

The strings of `resources.fluxHelmReleases.<id>.values` are rendered as templates twice: by the app chart, then by the release itself (`base-loader`, defaults mutation `tpl`). A file with Go template syntax of another tool (a webhook receiver, `block.super` of Django) needs both escapes: put `{{ "{{ \"{{\" }}" }}` (raw string in sprig `replace "{{"`) where it must end as `{{`. One level only leaves a bare `{{` and the release fails with `function "X" not defined`. Check by rendering the extracted `.spec.values` of the HelmRelease with `helm template x kube/charts/base-loader -f values.yaml`. Files read with `.Files.Get` in a feature template (`app-alertmanager-matrix/templates/_config.tpl`) keep the script and the config highlighted and testable.

## Refactors that leave stale files

After renaming a chart or generator directory, an old copy (`build/`, `generate/`, `_computeMetadata.tpl`) can reappear untracked. Check `git status --short` for siblings with the old name before and after, diff against the new one, then delete.

## Flux / Helm adoption

- Helm 3-way merge never removes fields that are in neither the old nor the new manifest: a HelmRelease adopted from an old Kustomization can keep legacy `spec.values` keys (a `secret.additionalSecrets.<x>: {}` kept a pod in `Init` waiting for a secret). Compare `kubectl get hr -o yaml` with the golden and JSON-patch the leftovers.
- Moving a StringSecret/CNP between Helm releases gives an ownership error until the old release drops it; it self-heals on retry. An unowned pre-existing Secret is skipped by the secret generator (it keeps its values and stays orphan).
- The secret generator (StringSecret) only fills an empty key: changing `length` or `encoding` keeps the old value. Use a new key name (and update its readers) to get a new value.
- A Job named after a hash must hash its own `template` too (`index .Values.resources.fluxHelmReleases "<release>" "values" "resources" "jobs" "<id>" "template"`): otherwise a Renovate image bump keeps the name and the upgrade fails with `spec.template: field is immutable`.
- A RWO PVC + RollingUpdate strategy deadlocks when the new pod lands on another node: scale the Deployment to 0 then 1.
- Bash used in chart scripts: `set -o pipefail` with `cmd | grep -q` fails on SIGPIPE; capture to a variable.

## YAML 1.1 booleans in values

An unquoted `Off`/`On`/`Yes`/`No` in a list or map of `values.yaml` is rendered as a boolean (`false`/`true`) in the golden. A list of enum names (a kube-state-metrics `stateSet.list` with `Off`) needs `"Off"`. Read the golden after adding such a value.

## Kyverno policies with variables in an app chart

Put the policy in `files/policies/<name>.yaml` and call `app.kyvernoPolicies` (library `app`) from `templates/loader.yaml` with the id of the release that creates it (see `app-kyverno` and `app-vpa`): it escapes the `{{ }}` of the Kyverno variables twice (chart, then `base-loader`). Do not write Kyverno variables in `values.yaml`. Check the final text with `helm template base-loader -f <values of the sub-release>`.

## Kyverno generate rules: `generateExisting` and immutable rules

- `operations` in the `match` of a generate rule make `generateExisting` skip every existing resource (only the ones created or updated afterwards get their target). Checked on Kyverno 1.19 with two throwaway policies, one with and one without `operations`. Leave `operations` out.
- The rules of a generate rule are immutable ("changes of immutable fields of a rule spec in a generate rule is disallowed"). `app.kyvernoPolicies` names every policy that has a generate rule `<file>-<checksum of its rules>`: a change is a new policy, the upgrade deletes the old one, and the generated objects are kept with `orphanDownstreamOnPolicyDelete: true` (a rename that was not made by the helper needs `kubectl delete clusterpolicy <name>` first). Both policies exist for a few seconds: they generate the same objects.
