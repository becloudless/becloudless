# Verified CI failure patterns

One entry per pattern: symptom, cause, fix, how it was confirmed. Replace an entry when it turns out wrong.

## Docker: `Failed to read path ... stat docker/<x>: no such file or directory`

- Symptom: Docker job fails after a commit that removed or moved an image folder under `docker/`.
- Cause: `bcl ci docker` builds every folder with a changed file, including deleted ones. The fix (skip a folder without
  `Dockerfile`, `cli/pkg/cmd/ci/ciDocker.go`) only reaches CI once released and pinned: CI runs the bcl of
  `nixos/packages/bcl/default.nix`, not the branch CLI.
- Fix: none in code once the CLI fix exists. Wait for merge to `main`, daily release, `renovate/becloudless` merged. Images listed after
  the failing one in the same run were not built: on `main`, rerun Docker after the pin bump so they get pushed.
- Confirmed: `git merge-base --is-ancestor <fix sha> v<pinned version>` returned false.

## Charts: helm-unittest fails on a `renovate/*` branch that only changed a `*_test.yaml`

- Symptom: `1 failed` in the base chart unit tests, the branch diff is an `image:` line in a `_*_test.yaml` file.
- Cause: the custom regex manager for plain `image: name:tag` lines matches every yaml file, so it bumped the input of a test fixture
  but not the expected `value:` of the assertion.
- Fix: `**/*_test.yaml` in `ignorePaths` of `renovate/config/global.json5`. Renovate closes the branch on its next run.
- Confirmed: diff of `renovate/nginx-1.x` against `main`, failing test in the Charts job log.

## CLI: `in call to validate.IfOption, type func[T any]...` in `k8s.io/api/.../zz_generated.validations.go`

- Symptom: CLI build fails on a branch that bumps one `k8s.io/*` go module.
- Cause: `k8s.io/apimachinery` bumped alone, `k8s.io/api` (indirect) stays on the previous minor; they only build at the same version.
- Fix: group rule `k8s.io go modules` in `renovate/config/global.json5`. The grouped bump can still fail while helm does not support the
  new k8s minor (`helm.sh/helm/v4/pkg/action/lazyclient.go: cannot use (*secretClient)(nil)`): wait for a helm release, nothing to fix
  in bcl.
- Confirmed: `cli/go.mod` of `renovate/k8s.io-apimachinery-0.x` (apimachinery v0.38.0, api v0.37.4) and of
  `renovate/k8s.io-cli-runtime-0.x` (all v0.38.0, fails in helm).

## Charts / renovate artifacts: `execution error at (<chart>/templates/...): <value> was replaced by ...`

- Symptom: Charts job and `renovate/artifacts` check fail on a major chart bump PR.
- Cause: the upstream chart `fail`s on removed values; our `values.yaml` and `ci/*-values.yaml` still use them.
- Fix: migrate the values in the PR worktree as the message says (see [renovate-majors.md](renovate-majors.md)), rebuild the chart.
- Confirmed: valkey 0.12 to 1.x, PR log.

## Transient: `The requested URL returned error: 503` while downloading in a Docker build

- Fix: `gh run rerun <id> --failed`.

## Renovate: many green `renovate/*` branches not merged

- Cause, before `automergeType: pr`: with branch automerge, Renovate merged one branch per run and rebased the others, restarting their
  CI. The first branches in alphabetical order (`renovate/becloudless`, the bcl pin) were rebased before each merge and never merged.
- Confirmed: Renovate Cron log `Branch automerged` once per run, then `Branch is behind base branch and needs rebasing` for the others.
- Now GitHub merges each PR when its required checks are green. A green PR that stays open: check that auto-merge is enabled on it
  and that the `build` and `changes / changes` checks of the `main` ruleset ran on its head commit.
