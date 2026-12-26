#!/usr/bin/env bash
# Maintenance health report of becloudless. Only mutation: `git fetch --all` (adds/updates remote-tracking refs, never prunes).
# Usage: health.sh [--no-fetch]
set -uo pipefail

cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)" || exit 1

if [ "${1:-}" != "--no-fetch" ]; then
  git fetch --all --quiet || echo "WARN: git fetch failed, refs may be outdated"
fi

echo "--- drift"
latest_tag="$(git describe --tags --abbrev=0 origin/main 2>/dev/null || echo none)"
echo "develop ahead of main: $(git rev-list --count origin/main..origin/develop) commit(s)"
echo "main ahead of develop: $(git rev-list --count origin/develop..origin/main) commit(s) (renovate automerges, to merge back into develop)"
echo "latest tag on main: $latest_tag"
if [ "$latest_tag" != none ]; then
  echo "main commits since $latest_tag: $(git rev-list --count "$latest_tag..origin/main")"
fi

echo "--- releases"
gh release list -L 3

echo "--- bcl package version (nixos/packages/bcl/default.nix)"
pkg_version="$(git show origin/develop:nixos/packages/bcl/default.nix | grep -E '^\s+version = ' | sed 's/.*"\(.*\)".*/\1/')"
echo "develop pins v$pkg_version"
if gh release view "v$pkg_version" --json tagName >/dev/null 2>&1; then
  echo "release v$pkg_version exists"
else
  echo "ERROR: release v$pkg_version does not exist, the Charts/Docker/Renovate workflows cannot download bcl"
fi

echo "--- latest run per workflow and branch (main, develop)"
gh run list -L 200 --json workflowName,headBranch,conclusion,status,createdAt,databaseId \
  --jq 'map(select(.headBranch == "main" or .headBranch == "develop"))
        | group_by(.workflowName + " " + .headBranch) | map(max_by(.createdAt))
        | sort_by(.conclusion != "failure") | .[]
        | "\(.conclusion // .status)\t\(.workflowName)\t\(.headBranch)\t\(.createdAt)\t\(.databaseId)"'

echo "--- open PRs (number, age in days, draft, checks, branch, title)"
now="$(date +%s)"
gh pr list -L 100 --json number,title,headRefName,isDraft,createdAt,statusCheckRollup \
  --jq '.[] | [.number, .createdAt, .isDraft,
               ([.statusCheckRollup[]? | (.conclusion // .state)] | if length == 0 then "none"
                 elif any(. == "FAILURE" or . == "ERROR" or . == "TIMED_OUT") then "failing"
                 elif all(. == "SUCCESS" or . == "SKIPPED" or . == "NEUTRAL") then "green" else "pending" end),
               .headRefName, .title] | @tsv' |
  while IFS=$'\t' read -r num created draft checks branch title; do
    age=$(( (now - $(date -d "$created" +%s)) / 86400 ))
    printf '#%s\t%sd\tdraft=%s\t%s\t%s\t%s\n' "$num" "$age" "$draft" "$checks" "$branch" "$title"
  done

echo "--- remote-tracking refs gone upstream (git remote prune origin --dry-run), excluded below"
gone="$(git remote prune origin --dry-run | sed -n 's/^ \* \[would prune\] //p')"
echo "count: $(echo -n "$gone" | grep -c '^' || true)"
not_gone() { grep -vxF -f <(echo "${gone:-__none__}") || true; }

echo "--- remote branches merged into main (deletable)"
git branch -r --merged origin/main --format='%(refname:short)' | grep -vE '^origin(/HEAD|/main|/develop)?$' | not_gone

open_prs="$(gh pr list -L 100 --json headRefName --jq '.[].headRefName' | sed 's|^|origin/|')"
unmerged="$(git for-each-ref --sort=committerdate refs/remotes/origin --no-merged origin/main --format='%(refname:short)' \
  | grep -vE '^origin(/HEAD|/develop)?$' | not_gone | grep -vxF -f <(echo "${open_prs:-__none__}") || true)"

echo "--- renovate branches without PR (branch automerge pending): days since last commit (reset by each rebase), checks"
for b in $(echo "$unmerged" | grep '^origin/renovate/'); do
  sha="$(git rev-parse "$b")"
  age=$(( (now - $(git log -1 --format=%ct "$sha")) / 86400 ))
  checks="$(gh api "repos/{owner}/{repo}/commits/$sha/check-runs" --jq '[.check_runs[] | .conclusion // .status]
    | if length == 0 then "none" elif any(. == "failure" or . == "timed_out" or . == "cancelled") then "failing"
      elif all(. == "success" or . == "skipped" or . == "neutral") then "green" else "pending" end')"
  printf '%sd\t%s\t%s\n' "$age" "$checks" "${b#origin/}"
done | sort -k2,2 -k1,1rn

echo "--- other branches without PR (last commit date)"
for b in $(echo "$unmerged" | grep -v '^origin/renovate/'); do
  echo "$(git log -1 --format=%cs "$b") ${b#origin/}"
done

echo "--- nixos/flake.lock input age (days)"
jq -r --argjson now "$now" '.nodes | to_entries[] | select(.value.locked.lastModified != null)
  | "\(($now - .value.locked.lastModified) / 86400 | floor)\t\(.key)"' nixos/flake.lock | sort -rn

echo "--- local working tree"
git status --short | head -20
