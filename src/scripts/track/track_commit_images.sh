#!/bin/bash
# Moves latest-<branch> and the track file of every image this pipeline built. Services are coupled, so one job
# checks all components first and writes nothing when any check fails.
# NOTE: this job has no serial group yet (IN-4797). Between the read and the write of a track, another pipeline can
# write a newer commit, and this job then overwrites it with an older one.

echo "COMPONENTS: ${COMPONENTS?}"
echo "BUCKET: ${BUCKET?}"

if [[ -z "${CIRCLE_BRANCH:-}" && -n "${CIRCLE_TAG:-}" ]]; then
  BRANCH="master"
else
  BRANCH="$CIRCLE_BRANCH"
fi
IMAGE_TAG="k8s-$CIRCLE_SHA1"
TAG_BRANCH="${BRANCH//[^[:alnum:]]/-}"

fail() {
  echo "ERROR: $*. Nothing was written."
  exit 1
}

# Returns 0 when this commit is the deployed one or newer, 1 when it is older, and stops the job otherwise.
not_older_than() {
  [[ "$1" != "$CIRCLE_SHA1" ]] || return 0
  git fetch --quiet origin "$1" || fail "cannot fetch the deployed commit $1"
  if git merge-base --is-ancestor "$1" "$CIRCLE_SHA1"; then return 0; fi
  if git merge-base --is-ancestor "$CIRCLE_SHA1" "$1"; then return 1; fi
  fail "this commit and the deployed commit $1 have diverged, or one is missing from the clone"
}

read -r -d '' -a ENTRIES <<< "$COMPONENTS" || true
((${#ENTRIES[@]})) || fail "components is empty"
WRITES=()
for ENTRY in "${ENTRIES[@]}"; do
  COMPONENT="${ENTRY%%=*}" REPO="${ENTRY#*=}"
  [[ "$ENTRY" == *=* && -n "$COMPONENT" && -n "$REPO" ]] || fail "'$ENTRY' is not component=image_repo"
  [[ "$COMPONENT" != database-cli ]] || fail "database-cli is not supported"
  TRACK="tracks/$COMPONENT/$BRANCH"
  # Only a missing key means "not tracked"; any other read error (denied, network, wrong bucket) stops the job.
  if ! ERR=$(aws s3api get-object --bucket "$BUCKET" --key "$TRACK" /tmp/track_commit_images.yml 2>&1 > /dev/null); then
    [[ "$ERR" == *NoSuchKey* ]] || fail "cannot read $TRACK: $ERR"
    if [[ "$BRANCH" != gtmq_* ]]; then
      echo "$COMPONENT: skipped, $TRACK does not exist."
      continue
    fi
  elif [[ "$BRANCH" == master ]]; then
    DEPLOYED=$(sed -n 's/^ *tag: *k8s-\([0-9a-f]\{40\}\) *$/\1/p' /tmp/track_commit_images.yml)
    [[ "$DEPLOYED" =~ ^[0-9a-f]{40}$ ]] || fail "$TRACK does not name one k8s-<commit> image"
    if ! not_older_than "$DEPLOYED"; then
      echo "$COMPONENT: skipped, $TRACK deploys the newer commit $DEPLOYED."
      continue
    fi
  fi
  # Only this branch's create_commit_manifest writes k8s-<branch>-<commit>; any branch can rewrite k8s-<commit>.
  DIGEST=$(crane digest "$REPO:k8s-$TAG_BRANCH-$CIRCLE_SHA1") || fail "$COMPONENT has no image $REPO:k8s-$TAG_BRANCH-$CIRCLE_SHA1"
  WRITES+=("$COMPONENT $REPO $TRACK $DIGEST")
done

for WRITE in "${WRITES[@]}"; do
  read -r COMPONENT REPO TRACK DIGEST <<< "$WRITE"
  crane tag "$REPO@$DIGEST" "latest-$TAG_BRANCH"
  printf '%s:\n  image:\n    tag: %s\n    sha: %s\n' "$COMPONENT" "$IMAGE_TAG" "${DIGEST#sha256:}" \
    | aws s3 cp - "s3://$BUCKET/$TRACK"
  echo "$COMPONENT: moved latest-$TAG_BRANCH and $TRACK to $IMAGE_TAG."
done
