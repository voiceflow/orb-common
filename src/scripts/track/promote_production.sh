#!/bin/bash
set -eE

# Promotes the images built from this pipeline's commit (CIRCLE_SHA1) to production.
# Every component is resolved first. Nothing is tagged or written until all of them are.
#
# Inputs: IMAGE_REGISTRY, COMPONENT_NAMES, DRY_RUN, and CIRCLE_SHA1 / CIRCLE_BRANCH / CIRCLE_TAG from CircleCI.
# Runs inside the repository checkout, which needs the commit history (a treeless clone is enough).
# PROMOTE_TEST_BUCKET and PROMOTE_TEST_LOG_DIR exist for the bats tests only.

BUCKET="${PROMOTE_TEST_BUCKET:-com.voiceflow.ci.assets}"
DATABASE_CLI="database-cli"
# Safety bound for the history search. It only runs when the master track has moved past this commit.
MAX_COMMITS=500

# The command trace goes to the "promote-production-logs" artifact. No command here carries a secret.
LOG_DIR="${PROMOTE_TEST_LOG_DIR:-/tmp/promote-production-logs}"
mkdir -p "$LOG_DIR"
exec {trace_fd}>"${LOG_DIR}/promote-production.trace.log"
export BASH_XTRACEFD="$trace_fd"
set -x

CURRENT_PHASE="startup"

on_error() {
  local exit_code=$?
  cat <<EOF

================================================================================
  TAG IMAGES FAILED (exit ${exit_code}) during: ${CURRENT_PHASE}
================================================================================
  The full command trace is in the "promote-production-logs" CircleCI artifact:
  ${LOG_DIR}/promote-production.trace.log

EOF
}
trap on_error ERR

echo "IMAGE_REGISTRY=${IMAGE_REGISTRY}"
echo "REVISION=${CIRCLE_SHA1}"
echo "DRY_RUN=${DRY_RUN:-false}"

# A delayed run or a rerun must not roll production back. Runs before any read or write, also in a dry run.
check_branch_tip() {
  local tip
  if [[ -z "${CIRCLE_BRANCH:-}" && -n "${CIRCLE_TAG:-}" ]]; then
    echo "==> Skipping the stale-run check: this is a tag run (${CIRCLE_TAG}), not a branch run."
    return
  fi
  if [[ -z "${CIRCLE_BRANCH:-}" ]] || ! tip="$(git ls-remote --exit-code origin "refs/heads/${CIRCLE_BRANCH}")"; then
    echo "ERROR: cannot read the tip of branch '${CIRCLE_BRANCH:-}' from origin, so this run cannot prove it is the newest."
    exit 1
  fi
  tip="${tip%%[[:space:]]*}"
  if [[ "$tip" != "$CIRCLE_SHA1" ]]; then
    echo "PRODUCTION PROMOTION BLOCKED - A NEWER PRODUCTION RUN EXISTS"
    echo "  This run is for ${CIRCLE_SHA1}, but ${CIRCLE_BRANCH} is now at ${tip}."
    echo "  Promoting now would roll production back. Nothing was tagged or written. Do NOT rerun this job."
    exit 1
  fi
  echo "==> ${CIRCLE_SHA1} is the tip of ${CIRCLE_BRANCH}."
}
CURRENT_PHASE="check that this commit is the tip of its branch"
check_branch_tip

< <(echo "$COMPONENT_NAMES") read -r -a COMPONENT_NAMES
echo "COMPONENT_NAMES: ${COMPONENT_NAMES[*]}"

if ((${#COMPONENT_NAMES[@]} == 0)); then
  echo "==> No components to promote."
  exit 0
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/promote-production.XXXXXX")"

# Prints the digest of an image reference.
# Returns 0 when found, 3 when the registry says it does not exist, 1 on any other error.
registry_digest() {
  local out
  if out="$(crane digest "$1" 2>"${WORK_DIR}/crane.err")"; then
    printf '%s\n' "$out"
    return 0
  fi
  if grep -q MANIFEST_UNKNOWN "${WORK_DIR}/crane.err"; then
    return 3
  fi
  echo "    crane digest $1 failed: $(cat "${WORK_DIR}/crane.err")" >&2
  return 1
}

# The resolve functions set RESOLVED_TAG, RESOLVED_DIGEST and the production track file,
# or set RESOLVE_ERROR. They always return 0, so errexit still stops on unexpected errors.
fail_component() {
  RESOLVE_ERROR="$1"
}

# A normal component: the newest master build at or before this commit.
resolve_service() {
  local name="$1"
  local repo="${IMAGE_REGISTRY}/${name}"
  local master_file="${WORK_DIR}/${name}.master"
  local master_tag=""
  local commit=""
  local candidate history alias_digest tag_digest rc

  CURRENT_PHASE="read the master track of ${name}"
  if aws s3 cp --no-progress "s3://${BUCKET}/tracks/${name}/master" "$master_file" >/dev/null; then
    master_tag="$(yq -r ".[\"${name}\"].image.tag" "$master_file")" || master_tag=""
  fi

  # Normal case: the master track names this commit or one of its ancestors.
  if [[ "$master_tag" =~ ^k8s-([0-9a-f]{40})$ ]] && git merge-base --is-ancestor "${BASH_REMATCH[1]}" "$CIRCLE_SHA1" 2>/dev/null; then
    commit="${BASH_REMATCH[1]}"
    echo "    the master track names ${master_tag}, which is in this commit's history"
  else
    # The master track moved past this commit: find the newest master build in its history.
    echo "    the master track names ${master_tag:-no usable tag}, which is not in this commit's history; searching..."
    CURRENT_PHASE="search the history of ${CIRCLE_SHA1} for ${name}"
    if ! history="$(git rev-list --first-parent --max-count="$MAX_COMMITS" "$CIRCLE_SHA1")"; then
      fail_component "cannot read the git history of ${CIRCLE_SHA1}"
      return
    fi
    while read -r candidate; do
      rc=0
      registry_digest "${repo}:k8s-master-${candidate}" >/dev/null || rc=$?
      if ((rc == 0)); then
        commit="$candidate"
        break
      elif ((rc != 3)); then
        fail_component "registry lookup failed for ${repo}:k8s-master-${candidate}"
        return
      fi
    done <<<"$history"
    if [[ -z "$commit" ]]; then
      fail_component "no image tagged k8s-master-<commit> in the ${MAX_COMMITS} commits up to ${CIRCLE_SHA1}"
      return
    fi
  fi

  # k8s-<commit> is the build's own tag and k8s-master-<commit> is the alias master adds. They must agree.
  CURRENT_PHASE="check the digests of ${name} at ${commit}"
  rc=0
  alias_digest="$(registry_digest "${repo}:k8s-master-${commit}")" || rc=$?
  if ((rc != 0)); then
    fail_component "cannot find ${repo}:k8s-master-${commit}"
    return
  fi
  rc=0
  tag_digest="$(registry_digest "${repo}:k8s-${commit}")" || rc=$?
  if ((rc != 0)); then
    fail_component "cannot find ${repo}:k8s-${commit}"
    return
  fi
  if [[ "$tag_digest" != "$alias_digest" ]]; then
    fail_component "${repo}:k8s-${commit} is ${tag_digest}, but k8s-master-${commit} is ${alias_digest}"
    return
  fi

  RESOLVED_TAG="k8s-${commit}"
  RESOLVED_DIGEST="$tag_digest"
  # Same format as the track create_manifest.sh writes.
  cat <<EOF >"${WORK_DIR}/${name}.production"
${name}:
  image:
    tag: ${RESOLVED_TAG}
    sha: ${RESOLVED_DIGEST#sha256:}
EOF
}

# database-cli is promoted from a v* tag pipeline. The release tag must be the master build of this commit.
resolve_database_cli() {
  local name="$1"
  local repo="${IMAGE_REGISTRY}/${name}"
  local version="${CIRCLE_TAG:-}"
  local version_digest built_digest rc

  if [[ -z "$version" ]]; then
    fail_component "${name} is promoted from a v* tag pipeline, but CIRCLE_TAG is empty"
    return
  fi

  CURRENT_PHASE="check the digests of ${name}:${version}"
  rc=0
  version_digest="$(registry_digest "${repo}:${version}")" || rc=$?
  if ((rc != 0)); then
    fail_component "cannot find ${repo}:${version}"
    return
  fi
  rc=0
  built_digest="$(registry_digest "${repo}:k8s-master-${CIRCLE_SHA1}")" || rc=$?
  if ((rc != 0)); then
    fail_component "cannot find ${repo}:k8s-master-${CIRCLE_SHA1}, so ${version} cannot be checked against this commit"
    return
  fi
  if [[ "$version_digest" != "$built_digest" ]]; then
    fail_component "${repo}:${version} is ${version_digest}, but the master build of ${CIRCLE_SHA1} is ${built_digest}"
    return
  fi

  RESOLVED_TAG="$version"
  RESOLVED_DIGEST="$version_digest"
  # Same contents create_manifest.sh writes for database-cli.
  echo "$version" >"${WORK_DIR}/${name}.production"
}

# Resolve every component. Read-only.
echo "==> Resolving the images built from ${CIRCLE_SHA1} for ${#COMPONENT_NAMES[@]} component(s)..."
PLAN_TAGS=()
PLAN_DIGESTS=()
FAILED=()

for name in "${COMPONENT_NAMES[@]}"; do
  echo "  - ${name}"
  RESOLVE_ERROR=""
  RESOLVED_TAG=""
  RESOLVED_DIGEST=""
  if [[ "$name" == "$DATABASE_CLI" ]]; then
    resolve_database_cli "$name"
  else
    resolve_service "$name"
  fi

  if [[ -n "$RESOLVE_ERROR" ]]; then
    echo "    ERROR: ${RESOLVE_ERROR}"
    FAILED+=("$name")
  fi
  PLAN_TAGS+=("$RESOLVED_TAG")
  PLAN_DIGESTS+=("$RESOLVED_DIGEST")
done

if ((${#FAILED[@]} > 0)); then
  cat <<EOF

================================================================================
  PRODUCTION PROMOTION BLOCKED - COULD NOT RESOLVE: ${FAILED[*]}
================================================================================
  The job could not prove which image was built from ${CIRCLE_SHA1}
  for every component (see the errors above). Nothing was tagged and no
  production track was written, so production still runs its previous images.

EOF
  exit 1
fi

echo "==> Plan for ${CIRCLE_SHA1}:"
for index in "${!COMPONENT_NAMES[@]}"; do
  echo "  - ${COMPONENT_NAMES[$index]}: ${PLAN_TAGS[$index]} (${PLAN_DIGESTS[$index]})"
done

if [[ "${DRY_RUN:-false}" == "true" ]]; then
  echo "==> Dry run: nothing was tagged and no track was written."
  exit 0
fi

# Promote by digest.
echo "==> Tagging images and writing production tracks..."
for index in "${!COMPONENT_NAMES[@]}"; do
  name="${COMPONENT_NAMES[$index]}"
  image="${IMAGE_REGISTRY}/${name}@${PLAN_DIGESTS[$index]}"
  echo "  - ${name}: ${PLAN_TAGS[$index]}"

  CURRENT_PHASE="tag image ${image}"
  crane tag "$image" "latest-production"
  if [[ "$name" == "$DATABASE_CLI" ]]; then
    crane tag "$image" "latest"
  fi

  CURRENT_PHASE="write the production track for ${name}"
  aws s3 cp --no-progress "${WORK_DIR}/${name}.production" "s3://${BUCKET}/tracks/${name}/production"
done

echo "==> Done. Promoted ${#COMPONENT_NAMES[@]} component(s) to production."
