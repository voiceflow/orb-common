#!/bin/bash
# Release step for `release_engine: nx` in the monorepo_release job.
#
# Versions every workspace package with Nx Release from git tags and conventional commits,
# publishes the public ones to npm, then pushes one annotated tag per released package on the
# pipeline commit, all in one atomic push. It never commits and never pushes a branch.
# The consumer repo needs no nx.json: the release configuration is in the Node part below.
#
# Requirement: the job must be in a serial group per repo. Two release jobs of one repo running
# at once can compute and publish the same versions. The checks below do not cover that case.
#
# Versions: a package and every dependent of it take the bump of each commit that touches it.
# feat gives a minor, a breaking change a major, every other commit a patch, chore included.
# A change outside all packages releases nothing.
#
# An overtaken job, whose commit a later release already covers, cancels itself and never ends
# green, so the jobs after it do not run for an older commit. A version that an interrupted
# release of an earlier master commit put on npm is tagged on that commit, then the plan is redone.
#
# Env:
#   CIRCLE_SHA1      the pipeline commit
#   CIRCLECI_API_TOKEN, CIRCLE_PROJECT_USERNAME, CIRCLE_PROJECT_REPONAME, CIRCLE_BUILD_NUM
#                    to cancel this job through the CircleCI API
#   PRERELEASE       the job's prerelease parameter; this engine makes no prereleases
#   NX_TOOL_DIR      where Nx is installed; default /tmp/nx-release-tool, installed when missing
#   RELEASE_OUT_DIR  default /tmp/release: outcome, released.txt and the plan
set -euo pipefail
exec < /dev/null # a prompt fails instead of holding the serial group

SHA="${CIRCLE_SHA1:?CIRCLE_SHA1 must be the pipeline commit}"
OUT="${RELEASE_OUT_DIR:-/tmp/release}"
NX_TOOL_DIR="${NX_TOOL_DIR:-/tmp/nx-release-tool}"
NXR="$NX_TOOL_DIR/nx-release.js"
REMOTE=origin
MAIN=master

log() { printf '%s\n' "$*"; }
fail() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}
finish() {
  echo "$1" > "$OUT/outcome"
  log "outcome: $1"
  exit 0
}
# Prints one line per planned release: project version private package current
# The project is the Nx name, used for Nx and the tags. The package is the npm name.
plan_rows() {
  node -e 'for (const p of JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))) console.log(p.project, p.version, p.private, p.package, p.current)' "$1"
}

# Prints "<version> <gitHead>" of name@version or name@latest on npm ("none" when it has no
# gitHead), or "absent". Any other npm error stops the run.
npm_info() {
  local out err="$OUT/npm-view.err"
  if out=$(npm view "$1" --json 2> "$err"); then
    [ -n "$out" ] || {
      echo absent
      return
    }
    node -e 'const m = JSON.parse(process.argv[1]); console.log(m.version, m.gitHead || "none")' "$out"
  elif grep -q E404 "$err"; then
    echo absent # npm 11 answers E404 for a missing package and for a missing version
  else
    fail "npm view $1 failed: $(cat "$err")"
  fi
}

# True when $1 is a full commit id on the main branch. Never a branch name or a guess.
on_main() {
  [[ "$1" =~ ^[0-9a-f]{40}$ ]] && git cat-file -e "$1^{commit}" 2> /dev/null && git merge-base --is-ancestor "$1" "$REMOTE/$MAIN"
}

# Cancels this job. An overtaken job must never end green: the image, track and sync jobs after it
# would run for an older commit. A cancelled job runs none of them.
cancel_self() {
  echo superseded > "$OUT/outcome"
  log "Overtaken by the release on $1, which covers this commit. Cancelling this job, so the jobs after it do not run."
  [ -n "${CIRCLECI_API_TOKEN:-}" ] || fail "CIRCLECI_API_TOKEN is not set, so this job cannot cancel itself and fails instead"
  curl --fail --silent --show-error --retry 3 --max-time 30 --request POST \
    --header "Circle-Token: $CIRCLECI_API_TOKEN" \
    "https://circleci.com/api/v2/project/github/$CIRCLE_PROJECT_USERNAME/$CIRCLE_PROJECT_REPONAME/job/$CIRCLE_BUILD_NUM/cancel" \
    || fail "the cancel call failed, so this job fails instead"
  sleep 300
  fail "this job is still running 5 minutes after it cancelled itself"
}

# Overtaken: a release tag on a later commit of the main branch already covers this commit.
check_overtaken() {
  local tag commit
  for tag in $(git tag --contains "$SHA" --list '*@*'); do
    commit=$(git rev-list -n 1 "refs/tags/$tag")
    if [ "$commit" != "$SHA" ] && git merge-base --is-ancestor "$commit" "$REMOTE/$MAIN"; then cancel_self "$commit"; fi
  done
}

# Tags each "<tag> <commit>" on the commit that published that version, in one atomic push.
# A tag is created, never moved.
adopt_tags() {
  local entry tag commit refs=()
  for entry in "$@"; do
    read -r tag commit <<< "$entry"
    if git rev-parse -q --verify "refs/tags/$tag" > /dev/null; then fail "tag $tag already exists; a tag is never moved"; fi
    log "Adopting $tag: npm has it from $MAIN commit $commit, whose release did not finish. Tagging that commit."
    git tag --annotate "$tag" --message "$tag" "$commit"
    refs+=("refs/tags/$tag")
  done
  git push --atomic --no-verify "$REMOTE" "${refs[@]}"
}

# Creates the missing tags on the pipeline commit and pushes them in one atomic push.
push_tags() {
  local tag refs=()
  for tag in "$@"; do
    if git rev-parse -q --verify "refs/tags/$tag" > /dev/null; then
      [ "$(git rev-list -n 1 "refs/tags/$tag")" = "$SHA" ] || fail "tag $tag exists on another commit"
      continue # already on origin, on this commit
    fi
    git tag --annotate "$tag" --message "$tag" "$SHA"
    refs+=("refs/tags/$tag")
  done
  [ "${#refs[@]}" -gt 0 ] || return 0
  [ "$(git rev-parse HEAD)" = "$SHA" ] || fail "HEAD moved away from $SHA"
  git push --atomic --no-verify "$REMOTE" "${refs[@]}"
}

case "${PRERELEASE:-}" in 1 | true) fail "release_engine nx makes no prereleases. Use lite for them." ;; esac
[ "$(git rev-parse HEAD)" = "$SHA" ] || fail "HEAD is not the pipeline commit $SHA"
mkdir -p "$OUT"
rm -f "$OUT/outcome"
: > "$OUT/released.txt"

# 1. Tags from origin, forced and pruned, so local tags equal the remote ones. A leftover local
# tag from a failed push would make Nx see that version as released and plan nothing.
git fetch --quiet --force --prune --prune-tags --tags "$REMOTE"

# 2. Overtaken: checked with tags alone, before Nx is installed.
check_overtaken

if [ ! -d "$NX_TOOL_DIR/node_modules/nx" ]; then
  # Exact versions, no install scripts, and a fixed date so every dependency is pinned too.
  npm install --prefix "$NX_TOOL_DIR" --no-save --ignore-scripts --no-audit --no-fund \
    --before 2026-12-10T00:00:00Z nx@24.1.1 @nx/js@24.1.1
fi

cat > "$NXR" << 'JS'
// Thin wrapper around Nx Release, with the configuration in code and no nx.json.
//   node nx-release.js plan <file>      dry run, writes the plan to <file>
//   node nx-release.js version <file>   writes the new versions into the manifests, the latest
//                                            tag version into every other manifest, and gitHead
//   node nx-release.js publish a b c    publishes exactly these projects, exits 1 if any fails
// The plan is a JSON array of { project, version, current, private }. Nx logs to stdout.
'use strict';
const os = require('os');
const path = require('path');
const fs = require('fs');
const { execFileSync } = require('child_process');

process.env.NX_DAEMON = 'false';
process.env.NX_NO_CLOUD = 'true';
// Keep Nx state out of the checkout.
process.env.NX_WORKSPACE_DATA_DIRECTORY ||= path.join(os.tmpdir(), 'nx-release-workspace-data');
process.env.NX_CACHE_DIRECTORY ||= path.join(os.tmpdir(), 'nx-release-cache');

const nxDir = path.join(__dirname, 'node_modules', 'nx');
const { ReleaseClient } = require(path.join(nxDir, 'dist/release/index.js'));
const { createProjectGraphAsync } = require(path.join(nxDir, 'dist/src/project-graph/project-graph.js'));

// Like lerna-lite: every commit that touches a package gives at least a patch, chore included.
// Nx gives no bump for chore, revert, or a type it has no entry for, such as hotfix or Feat, so
// every type in the history gets a patch. feat stays a minor and a breaking change is a major.
// Nx types a git revert commit as revert from its body, not its subject, so revert is listed too.
// The regex is the one Nx parses commit subjects with.
const subjectRegex = /^(?<type>[^\s():!]+)(?:\s*\((?<scope>.+)\))?(?<breaking>!)?: (?<description>.+)$/u;
const subjects = execFileSync('git', ['log', '--format=%s'], { encoding: 'utf8', maxBuffer: 1 << 28 }).split('\n');
const types = {};
for (const type of ['__INVALID__', 'revert', ...subjects.map((s) => s.match(subjectRegex)?.groups.type)]) {
  if (type && type !== 'feat') types[type] = { semverBump: 'patch' };
}
const gitOff = { commit: false, tag: false, push: false, stageChanges: false };

const client = new ReleaseClient(
  {
    projects: ['*'],
    projectsRelationship: 'independent',
    // Only tags merged into HEAD count. false also turns off the fallback to unmerged tags.
    releaseTag: { pattern: '{projectName}@{version}', checkAllBranchesWhen: false },
    version: {
      conventionalCommits: true,
      fallbackCurrentVersionResolver: 'disk', // only for a package with no tag yet
      preserveLocalDependencyProtocols: false,
      versionActionsOptions: { skipLockFileUpdate: true },
      git: gitOff,
    },
    // false: a dependent takes the commit's own bump even when the commit names another scope.
    conventionalCommits: { useCommitScope: false, types },
    changelog: { projectChangelogs: false, workspaceChangelog: false, git: gitOff },
  },
  true, // ignore any nx.json in the repo
);

const readJson = (file) => JSON.parse(fs.readFileSync(file, 'utf8'));
const writeJson = (file, data) => fs.writeFileSync(file, `${JSON.stringify(data, null, 2)}\n`);

async function plan(dryRun) {
  const { projectsVersionData } = await client.releaseVersion({
    dryRun,
    verbose: false,
    gitCommit: false,
    gitTag: false,
    gitPush: false,
    stageChanges: false,
  });
  const graph = await createProjectGraphAsync({ exitOnError: true });
  const manifestOf = (project) => path.join(graph.nodes[project].data.root, 'package.json');
  const bumped = [];
  for (const [project, d] of Object.entries(projectsVersionData)) {
    const manifest = readJson(manifestOf(project));
    if (d.newVersion) {
      const pkg = { package: manifest.name, private: manifest.private === true };
      bumped.push({ project, version: d.newVersion, current: d.currentVersion, ...pkg });
      if (!dryRun && manifest.private !== true) {
        // Record the pipeline commit in the published manifest. npm keeps an explicit gitHead.
        manifest.gitHead = process.env.CIRCLE_SHA1;
        writeJson(manifestOf(project), manifest);
      }
    } else if (!dryRun && d.currentVersion && manifest.version !== d.currentVersion) {
      // Not released: show its latest tag version, so post steps see current versions.
      manifest.version = d.currentVersion;
      writeJson(manifestOf(project), manifest);
    }
  }
  return bumped.sort((a, b) => a.project.localeCompare(b.project));
}

async function main() {
  const [step, ...rest] = process.argv.slice(2);
  if (step === 'plan' || step === 'version') {
    fs.writeFileSync(rest[0], `${JSON.stringify(await plan(step === 'plan'), null, 1)}\n`);
    return 0;
  }
  if (step === 'publish') {
    if (rest.length === 0) return 0;
    // releasePublish does not throw on a failed publish; it returns one code per project.
    const results = await client.releasePublish({ projects: rest, verbose: true });
    const failed = Object.entries(results).filter(([, r]) => r.code !== 0);
    for (const [p, r] of failed) console.error(`publish failed: ${p} code ${r.code}`);
    return failed.length ? 1 : 0;
  }
  console.error(`unknown step: ${step}`);
  return 2;
}

main().then(
  (code) => process.exit(code),
  (err) => {
    console.error(err && (err.stack || err.message));
    process.exit(1);
  },
);
JS

# Nx must not see root files or changelogs as package changes. The rules go after any .nxignore of
# the repo, and the file is put back on exit. Never committed.
if [ -f .nxignore ]; then
  cp .nxignore "$OUT/nxignore.orig"
  trap 'cp "$OUT/nxignore.orig" .nxignore' EXIT
else
  trap 'rm -f .nxignore' EXIT
fi
printf '\n/package.json\n/yarn.lock\n**/CHANGELOG.md\n' >> .nxignore

# 3 and 4. Plan with a dry run, then look up each public version on npm by its package name.
# Private packages are never looked up. The same commit and tags give the same plan on every rerun.
# A version on npm from another main commit is an interrupted release: tag that commit and plan
# again. So is a higher npm latest from an untagged main commit, which publishing would move back.
round=0
while :; do
  node "$NXR" plan "$OUT/plan.json"
  log "plan:"
  plan_rows "$OUT/plan.json"
  [ "$(plan_rows "$OUT/plan.json" | wc -l)" -gt 0 ] || finish nothing
  publish=() adopt=() stops=()
  while read -r project version private package current; do
    [ "$private" = false ] || continue
    info=$(npm_info "$package@$version")
    read -r found head <<< "$info"
    if [ "$found" = absent ]; then
      info=$(npm_info "$package@latest")
      read -r found head <<< "$info"
      if [ "$found" = absent ] || ! node -e 'const s = require(process.argv[1]); process.exit(s.valid(process.argv[3]) && s.gt(process.argv[2], process.argv[3]) ? 0 : 1)' \
        "$NX_TOOL_DIR/node_modules/semver" "$found" "$current"; then
        publish+=("$project")
        continue
      fi
    elif [ "$head" = "$SHA" ]; then
      continue # published by an earlier run of this commit; only the tag is missing
    fi
    if on_main "$head"; then
      adopt+=("$project@$found $head")
    else
      stops+=("$package@$found is on npm with gitHead '$head', not a $MAIN commit. Orphan version: never tag a guessed commit.")
    fi
  done < <(plan_rows "$OUT/plan.json")
  if [ "${#stops[@]}" -gt 0 ]; then
    printf '%s\n' "${stops[@]}" >&2
    fail "publish guard stopped the release"
  fi
  [ "${#adopt[@]}" -gt 0 ] || break
  round=$((round + 1))
  [ "$round" -le 5 ] || fail "still finding interrupted releases after 5 rounds of adoption. Rerun to continue from the new tags."
  adopt_tags "${adopt[@]}"
  check_overtaken # an adopted commit can be later than this one
done

# 5. Write the versions into the manifests. The result must equal the plan.
node "$NXR" version "$OUT/version.json"
cmp -s "$OUT/plan.json" "$OUT/version.json" || fail "the real version run differs from the dry run"

# 6. Publish only the versions the guard found absent. Nx is never handed a version that is
# already on npm, because Nx would move the "latest" dist-tag back to it.
node "$NXR" publish "${publish[@]+"${publish[@]}"}" || fail "publish failed. Rerun this pipeline; it skips what is already on npm."

# 7. Tag every released package, private ones too, in one atomic push. Tags use the Nx project name,
# because Nx reads versions back from {projectName}@{version} tags.
tags=()
while read -r name version _; do tags+=("$name@$version"); done < <(plan_rows "$OUT/plan.json")
push_tags "${tags[@]}"
printf '%s\n' "${tags[@]}" > "$OUT/released.txt"
finish released
