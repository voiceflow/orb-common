#!/bin/bash
# Release a monorepo with Nx, git tags only (no release commit).
#
# The release rules are the same for every repo and live here, not in the repo.
# A repo may only choose which projects are released, with release.projects in
# its nx.json. The default is every project.

# A failed publish must never reach the tag push
set -eo pipefail

# Fetch all tags, because the newest tag of each package is its current version
git fetch --force --tags origin

# A release tag on a later commit means a later release job already covers this
# commit. Releasing from here would publish lower versions and move the npm
# latest tag back. This happens when the job of an older commit is rerun.
later=$(comm -23 <(git tag --contains HEAD --list '*@*' | sort) <(git tag --points-at HEAD | sort) | sed -n 1p)
if [ -n "$later" ]; then
  echo "Nothing to release: a later commit already has release tags, for example $later. Its release covers this commit."
  exit 0
fi

# Install the pinned Nx into .nx/installation. The Nx CLI prefers that folder
# over the repo's node_modules, and package.json and yarn.lock stay unchanged.
mkdir -p .nx/installation
# Ignore versions published in the last day. npm does not read the Yarn
# npmMinimalAgeGate, and this install has no lockfile. On 2026-12-15 a new
# @babel/core 7.29.20 was live before the @babel/helpers it needs, and the job failed.
npm_before=$(node -e 'console.log(new Date(Date.now() - 864e5).toISOString())')
npm install --prefix .nx/installation --no-save --ignore-scripts --no-audit --no-fund --before "$npm_before" nx@24.1.1 @nx/js@24.1.1
nx() { .nx/installation/node_modules/.bin/nx "$@"; }

# Write the release rules into nx.json in this working copy only. Every release
# setting except release.projects is replaced, so a repo cannot weaken the rules.
# As with lerna-lite, any commit that touches a package gives it at least a patch.
[ -f nx.json ] || echo '{}' > nx.json
yq -i -o=json '.release = {
  "projects": .release.projects // ["*"],
  "projectsRelationship": "independent",
  "releaseTag": {"pattern": "{projectName}@{version}"},
  "version": {
    "conventionalCommits": true,
    "fallbackCurrentVersionResolver": "disk",
    "preserveLocalDependencyProtocols": false,
    "preserveMatchingDependencyRanges": false,
    "versionActionsOptions": {"skipLockFileUpdate": true}
  },
  "conventionalCommits": {
    "useCommitScope": false,
    "types": (
      ["perf", "refactor", "docs", "build", "types", "chore", "examples", "test", "style", "ci", "revert", "__INVALID__"]
      | map({"key": ., "value": {"semverBump": "patch"}}) | from_entries
    )
  }
}' nx.json

# As with lerna-lite, a commit that changes only these root files releases nothing.
printf '\n/nx.json\n/package.json\n/yarn.lock\n' >> .nxignore

SHA=$(git rev-parse HEAD)
# The working tree before versioning, with any package.json edits from earlier
# job steps. A repair round puts package.json files back to this state.
# Refresh the index first. Without it, git stash create exits 1 with no message
git update-index -q --refresh || true
BEFORE=$(git stash create)
while :; do
  # Version: new versions and dependency ranges go into package.json on disk, and
  # HEAD gets one tag per new version. Packages that depend on a released package,
  # directly or not, are released too, with at least a patch.
  git tag --points-at HEAD | sort > /tmp/nx-tags-before
  nx release version --git-commit=false --git-tag=true --stage-changes=false --git-push=false
  git tag --points-at HEAD | sort | comm -13 /tmp/nx-tags-before - > /tmp/nx-tags-new
  if [ ! -s /tmp/nx-tags-new ]; then
    echo "No package has a new version"
    exit 0
  fi

  # Only public packages are on npm. Private packages, such as apps, are tagged
  # but not published.
  RELEASED=$(sed 's/@[^@]*$//' /tmp/nx-tags-new | paste -sd, -)
  PUBLIC=$(nx show projects --projects="$RELEASED" --with-target=nx-release-publish --json=false)

  # Look up each new public version on npm. A version that npm already has was
  # published by a release whose tag push failed. Its gitHead is the commit that
  # published it.
  publish=() publish_dirs=() repair=()
  for project in $PUBLIC; do
    dir=$(nx show project "$project" --json | jq -r .root)
    name=$(jq -r .name "$dir/package.json")
    version=$(jq -r .version "$dir/package.json")
    if ! info=$(npm view "$name@$version" --json 2> /tmp/npm-view-error); then
      # npm answers E404 for a missing package and for a missing version
      if ! grep -q E404 /tmp/npm-view-error; then
        cat /tmp/npm-view-error >&2
        exit 1
      fi
      info=""
    fi
    if [ -z "$info" ]; then
      publish+=("$project")
      publish_dirs+=("$dir")
      continue
    fi
    head=$(jq -r '.gitHead // "none"' <<< "$info")
    if [ "$head" = "$SHA" ]; then
      continue # an earlier run of this commit published it; only the tag is missing
    fi
    # Nx reads only tags on HEAD and its ancestors, so only such a commit can be repaired
    if [[ "$head" =~ ^[0-9a-f]{40}$ ]] && git cat-file -e "$head^{commit}" 2> /dev/null \
      && git merge-base --is-ancestor "$head" HEAD; then
      repair+=("$project@$version $head")
    else
      echo "$name@$version is on npm with gitHead '$head', which is not an earlier commit of this branch. Not tagging a guessed commit." >&2
      exit 1
    fi
  done
  if [ "${#repair[@]}" -eq 0 ]; then
    break
  fi

  # Clear this plan: remove its local tags and put every package.json back.
  # nx.json and .nxignore keep the release rules written above.
  xargs git tag -d < /tmp/nx-tags-new
  git checkout "${BEFORE:-HEAD}" -- ':(glob)**/package.json'

  # Tag each unfinished version on the commit that published it, then plan again.
  refs=()
  for entry in "${repair[@]}"; do
    read -r tag commit <<< "$entry"
    echo "Repair: $tag is on npm from commit $commit, which has no tag. Tagging that commit."
    git tag --annotate "$tag" --message "$tag" "$commit"
    refs+=("refs/tags/$tag")
  done
  git push --atomic --no-verify origin "${refs[@]}"
done

# Publish only the versions that npm does not have. Each one records this commit
# as gitHead, so a later run can find the publishing commit if the tag push fails.
if [ "${#publish[@]}" -gt 0 ]; then
  for dir in "${publish_dirs[@]}"; do
    jq --arg head "$SHA" '.gitHead = $head' "$dir/package.json" > /tmp/package.json
    mv /tmp/package.json "$dir/package.json"
  done
  nx release publish --projects="$(IFS=,; echo "${publish[*]}")"
fi

# Push only the new tags, after publishing. No branch is pushed.
sed 's|^|refs/tags/|' /tmp/nx-tags-new | xargs git push --atomic --no-verify origin
