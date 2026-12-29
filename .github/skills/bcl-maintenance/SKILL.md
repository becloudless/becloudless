---
name: bcl-maintenance
description: "Use when: doing routine upkeep of becloudless: triaging failed GitHub Actions runs (Charts, Nixos, Docker, CLI, Website, Renovate), Renovate PRs and automerge branches (major bumps, lock file maintenance, github-release, docker tags, stuck or red renovate/* branches), stale ci/ci-result.yaml, nixos flake.lock age, bcl release pinned in nixos/packages/bcl/default.nix, daily release not cut, develop vs main drift, stale branches and draft PRs, pinned action SHAs. Produces a status report and local fixes, never merges or pushes."
---

# bcl maintenance

Load [bcl-agent-workflow](../bcl-agent-workflow/SKILL.md) first. This skill finds what is broken or stale and routes the fix to the
topic skill that owns it ([bcl-kube-charts](../bcl-kube-charts/SKILL.md), [bcl-nixos](../bcl-nixos/SKILL.md), ...).
Verified failure patterns: [references/ci-failures.md](references/ci-failures.md). Major bump migrations:
[references/renovate-majors.md](references/renovate-majors.md).

## 1. Scope and rules

- Allowed: read-only `gh`/`git` commands, `git fetch --all` (adds or updates remote-tracking refs, never prunes), edits in the working
  tree, and PR checkouts in a worktree `git worktree add /tmp/pr-<n> origin/<branch>` (remove it after: `git worktree remove /tmp/pr-<n>`).
- Never: merge, push, close or comment PRs, rerun workflows, delete branches, `git remote prune`, `git fetch --prune`. Propose the exact
  command in the hand-back instead.

## 2. How the repo flows (verified in `.github/workflows` and `renovate/config/global.json5`)

- `main` is the default branch. The maintainer works on `develop` and merges it into `main` with a squash PR titled `Develop (#<n>)`.
- Renovate runs from `renovate-cron.yaml` on `main` and targets `main`. Minor, patch, pin, digest and lock file maintenance are
  automerged by GitHub (`automergeType: pr`, `platformAutomerge`): Renovate opens a PR with auto-merge enabled, GitHub squashes it into
  `main` as soon as the checks required by the `main` ruleset (`build`, `changes / changes`) are green. Branches are only rebased when
  conflicted (`rebaseWhen: conflicted`), the ruleset does not require them to be up to date.
  When the ruleset is not `active` (`gh api repos/{owner}/{repo}/rulesets/<id> --jq .enforcement`), nothing is required: GitHub refuses
  to enable auto-merge (`GitHub-native automerge: fail` ... `Pull request is in unstable status` in the Renovate Cron log), the PRs stay
  open with "Automerge: Enabled" in their body, and Renovate merges them itself, one or two per run (it restarts the repository job after
  each merge). Fix: set the ruleset back to `active`; the PRs already open only get auto-merge if they are recreated, or when Renovate
  merges them.
  Majors get a PR (`feat(...)!` / `ci(...)!` titles) after `minimumReleaseAge` (30 days for majors).
- So `main` gets commits that are not on `develop`: they have to be merged back into `develop` by the maintainer.
- `daily-release.yaml` (03:42 UTC) tags `main` with `cli/gomake release` when `main` has commits since the latest tag.
- CI does not build the CLI of the branch: Charts, Docker and Renovate Cron download the bcl release pinned in
  `nixos/packages/bcl/default.nix` (`version = ...`). Renovate bumps that pin (`renovate/becloudless` branch) and
  `nixos-update-bcl-release-hash.yaml` commits the hashes on non-main branches. A fix in `cli/` only reaches CI after
  merge to `main`, daily release, and the pin bump merged.
- Charts are published from `main` only. On other branches `charts.yaml` commits the regenerated `ci/ci-result.yaml` with the bot; on
  `main` a stale ci-result fails the job.
- Versions are explicit so that Renovate follows them (no `latest`, no `main` URL, no unpinned package except `apk`, see below). The annotation forms are the
  `customManagers` of `global.json5`. To see what it extracts and would propose, from the repo root:
  `RENOVATE_CONFIG_FILE=$PWD/renovate/config/global.json5 RENOVATE_IGNORE_PRESETS='github>becloudless/becloudless//renovate/config/global.json5' LOG_LEVEL=debug renovate --platform=local --dry-run=lookup`
  (needs `GITHUB_COM_TOKEN`).
- `apk` packages are not pinned: Alpine keeps only the latest build of a package in a branch, so a pin breaks the image at the next
  package update. The version follows the pinned `alpine` image tag.
- `apt` pins: the distributions drop a version when they publish the next one, so an image can stop building until the bump is
  merged. Their repositories (Debian and Ubuntu suites) are in the root `renovate.json5`: a new distribution release needs them and
  the package versions updated by hand.
- CRD schemas of `base/resources.yaml` are pinned to release tags. A CRD can tighten or drop a version: run `bcl k chart build` in
  `base` and check that its tests and goldens do not move unexpectedly.

## 3. Health check (always first)

```bash
.github/skills/bcl-maintenance/scripts/health.sh            # ~40s, `--no-fetch` to skip the fetch
```

It prints: develop/main drift, latest releases and whether the pinned bcl release exists, the latest run of each workflow on `main` and
`develop` (failures first, with the run id), open PRs (age, draft, checks), refs gone upstream (excluded from the branch lists), merged
branches, `renovate/*` branches without PR with their checks, other branches without PR, `nixos/flake.lock` input age. Turn it into a
table: area, status, proposed action.

Read it with these facts:
- An open Renovate PR with auto-merge enabled is an automerge in progress. A green one that stays open means a required check is missing
  or auto-merge was disabled; red ones need a fix (section 4).
- A `renovate/*` branch without PR is a leftover of the former branch automerge (`automergeType: branch`, one merge per run, the first
  branches in alphabetical order starved): the next Renovate Cron run opens its PR.
- A branch older than months, green, not in the `Processing N branches:` line of the Renovate Cron log is orphaned: propose deletion.

## 4. CI failure triage

Get the error, not the tail (the end of a log is checkout cleanup and cache warnings):

```bash
gh run view <id> --log-failed > /tmp/run.log
grep -n -iE 'FATAL|error|Caused by|no such file|FAIL' /tmp/run.log | grep -v 'Failed to save' | cut -c60-400 | head -20
```

For a `renovate/*` branch: `gh api "repos/{owner}/{repo}/commits/$(git rev-parse origin/<branch>)/check-runs" --jq '.check_runs[] | select(.conclusion=="failure") | .details_url'`.

| Workflow | Reproduce locally | Owner |
|---|---|---|
| Charts | `cd kube/charts/<chart> && bcl k chart build` (regenerates goldens, runs helm-unittest) | [bcl-kube-charts](../bcl-kube-charts/SKILL.md), [bcl-base-chart-internals](../bcl-base-chart-internals/SKILL.md) |
| Nixos | `cd nixos && nix flake check --show-trace` (CI runs `nixos/test.sh`) | [bcl-nixos](../bcl-nixos/SKILL.md) |
| Docker | `bcl ci docker` from the repo root on the branch (builds the changed `docker/**` folders) | `docker/`, `cli/pkg/cmd/ci/ciDocker.go` |
| CLI | `cli/gomake build` | `cli/` |
| Renovate | `nix shell nixpkgs#renovate -c renovate-config-validator renovate/config/global.json5` | `renovate/config/global.json5` |

Then classify:
- Transient (HTTP 5xx, registry timeout, cache reservation): propose `gh run rerun <id> --failed`.
- Pinned bcl too old for the change (a CLI fix not released yet): no code fix, see section 6.
- Renovate config produced a broken update (bumps a fixture, splits modules that must move together): fix the config, and say the
  branch will be closed or recreated by the next run.
- Real regression: fix it in the working tree with the owning topic skill, run its check.

Add every new verified pattern to [references/ci-failures.md](references/ci-failures.md).

## 5. Renovate PRs (majors)

For each open PR from `health.sh`:
- Green, patch/minor: should not exist as a PR (automerge is by branch); check why (`gh pr view <n> --json body`).
- Major: `git worktree add /tmp/pr-<n> origin/<branch>`, read the upstream changelog or `UPGRADE.md` between both versions, find the
  users (`grep -rn '<image or chart>' kube/charts --include=values.yaml`), run the chart build in the worktree. Report the breaking
  changes and make the values/templates edits there. Green does not mean safe: a major can pass the goldens and still need a data
  migration (database majors), say so.
- `renovate/artifacts` failed: the postUpgradeTasks (`bcl kube chart build`) failed in Renovate, same cause as the Charts job.
- Open for more than 30 days: give the cause (red checks, conflict, waiting for review) and propose fix, rebase (tick the box in the
  PR body or Dependency Dashboard issue), or close.

Record each migration in [references/renovate-majors.md](references/renovate-majors.md).

## 6. Releases and the bcl pin

- `health.sh` shows the latest tag and the version pinned on `develop`. A pin many releases behind is expected only while
  `renovate/becloudless` waits for automerge; if that branch is red, it is the priority (Charts, Docker and Renovate use the pin).
- A release missing for the latest `main` commit after 03:42 UTC: `gh run list -w "Daily release" -L 3`.
- Is a commit released? `git tag --contains <sha> | head -1`. Is it in the pinned CLI? `git merge-base --is-ancestor <sha> v<pinned>`.

## 7. Housekeeping

- Branches merged into `main` (not gone upstream): propose `git push origin --delete <branch>`.
- Refs gone upstream: propose `git remote prune origin`.
- Stale PRs and drafts: one line each (what, why stuck), propose close, rebase or keep.
- Action pins: the comment `# vX.Y.Z` must match the SHA:
  `gh api repos/<owner>/<repo>/commits/<tag> --jq .sha` (works for lightweight and annotated tags).
- `nixos/flake.lock` age: `nixpkgs*` inputs older than a month are worth a lock file maintenance check; very old utility inputs
  (`flake-compat`, `systems`, `flake-utils`) are normal.

## 8. Hand-back

1. Status table (area, status, action).
2. Local changes: files, worktrees, and the checks run on them.
3. Commands for the maintainer: merges, `gh run rerun <id> --failed`, branch deletions, `git remote prune origin`, merging `main` back
   into `develop`.
4. Skill updates made (new patterns in `references/`).
