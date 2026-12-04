#!/bin/sh
# Prepares a release commit: bumps the version, moves the `Unreleased` changelog entries
# under the new version, commits, then offers to push. Pushing is what publishes, see CONTRIBUTING.md.
# Usage: bump-version.sh <major|minor|patch|X.Y.Z>
set -eu

repo=Avasam/python-xlib
branch=avasam-python-xlib

fail() {
  echo "error: $*" >&2
  exit 1
}

[ $# -eq 1 ] || fail "usage: $0 <major|minor|patch|X.Y.Z>"
case $1 in
  major | minor | patch) bump="--bump $1" ;;
  *) bump=$1 ;;
esac

cd "$(git rev-parse --show-toplevel)"

# Sanity checks, before touching anything
[ "$(git branch --show-current)" = "$branch" ] || fail "not on $branch"
[ -z "$(git status --porcelain)" ] || fail "uncommitted changes"
git fetch --quiet origin "$branch"
[ "$(git rev-parse HEAD)" = "$(git rev-parse "origin/$branch")" ] \
  || fail "HEAD differs from origin/$branch, push or pull first so CI runs on what gets released"

# macOS runners are often short on capacity, and GitHub cancels a job that no runner picked up in time.
# That says nothing about the code, so such a job does not block a release. Any other unsuccessful job does.
# https://github.com/actions/runner-images/issues/15291
allow_only_macos_runner_timeouts() {
  run_url="https://github.com/$repo/actions/runs/$1"
  jobs=$(gh api "repos/$repo/actions/runs/$1/jobs" --paginate --jq '
    .jobs[]
    | select(.conclusion != "success" and .conclusion != "skipped")
    | if .conclusion == "cancelled" and (.runner_name // "") == "" and any(.labels[]; startswith("macos"))
      then "timeout \(.id) \(.name)"
      else "other \(.id) \(.name)"
      end')
  [ -n "$jobs" ] || fail "CI on $sha failed without a failed job, see $run_url"
  while read -r kind id name; do
    [ "$kind" = timeout ] || fail "CI job '$name' did not succeed, see $run_url"
    gh api "repos/$repo/check-runs/$id/annotations" --jq '.[].message' \
      | grep -qF 'The job was not acquired by Runner of type hosted' \
      || fail "CI job '$name' was cancelled, but not for lack of a macOS runner, see $run_url"
    echo "warning: ignoring CI job '$name', no macOS runner picked it up in time" >&2
  done <<EOF
$jobs
EOF
}

sha=$(git rev-parse HEAD)
ci=$(gh run list --repo "$repo" --workflow ci.yml --commit "$sha" --json databaseId,status,conclusion \
  --jq '.[0] | if . == null then "missing" elif .status != "completed" then .status else "\(.conclusion) \(.databaseId)" end')
case $ci in
  success\ *) ;;
  failure\ *) allow_only_macos_runner_timeouts "${ci#* }" ;;
  *) fail "CI on $sha is '${ci%% *}', not 'success'" ;;
esac

sh .github/scripts/changelog-section.sh Unreleased >/dev/null || fail "nothing to release"

# shellcheck disable=SC2086 # $bump is either one argument or `--bump <part>`
version=$(uv version $bump --dry-run --short)
if git ls-remote --exit-code --tags origin "refs/tags/$version" >/dev/null; then
  fail "tag $version already exists"
fi

# The tree was clean, so undoing every edit on failure or Ctrl+C loses nothing.
restore() {
  git checkout --quiet -- pyproject.toml uv.lock CHANGELOG.md
  rm -f CHANGELOG.md.tmp
}
trap restore EXIT
trap 'exit 1' INT TERM

# shellcheck disable=SC2086
uv version $bump --no-sync >/dev/null

# Keep an empty `Unreleased` section on top, and put its entries under the new version heading.
awk -v heading="Version $version" '
  !done && $0 == "Unreleased" {
    getline underline
    print "Unreleased"; print underline; print ""; print "---"; print ""
    line = heading; gsub(/./, "=", line)
    print heading; print line
    done = 1
    next
  }
  { print }
' CHANGELOG.md > CHANGELOG.md.tmp
mv CHANGELOG.md.tmp CHANGELOG.md

# Same checks as release.yml, so a broken changelog never gets pushed.
sh .github/scripts/changelog-section.sh "Version $version" >/dev/null
if sh .github/scripts/changelog-section.sh Unreleased >/dev/null 2>&1; then
  fail "'Unreleased' still has entries after the swap"
fi

git commit --quiet -m "Release $version" -- pyproject.toml uv.lock CHANGELOG.md
trap - EXIT INT TERM
git show --stat HEAD

printf 'Push and publish %s to PyPI? This cannot be undone. [y/N] ' "$version"
read -r answer
if [ "$answer" = y ] || [ "$answer" = Y ]; then
  git push origin "HEAD:$branch"
else
  echo "Not pushed. Publish with 'git push origin HEAD:$branch', or drop the commit with 'git reset --hard HEAD~1'."
fi
