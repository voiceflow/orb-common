#!/bin/bash
# Track write guard (IN-4785): stops an older pipeline from moving the master track back to an older commit.
#
# The track writers get this file in the TRACK_WRITE_GUARD environment variable and run it with
#   bash -c "$TRACK_WRITE_GUARD" track_write_guard
# just before they write the track. Exit code 3 means "skip the write": the track already holds a newer commit.
# Any other exit code means "write", which is what the writers did before this guard. When the guard cannot
# decide (no track, a tag that is not k8s-<commit>, diverged history, GitHub error, no token), it prints why
# and allows the write.
#
# Only the master track is guarded: master and tag pipelines both write tracks/<component>/master. Feature
# branches can be force-pushed, so commit ancestry does not order their tracks.
#
# Inputs: TRACK, BUCKET, CIRCLE_SHA1, CIRCLE_BRANCH, CIRCLE_TAG, CIRCLE_PROJECT_REPONAME, GITHUB_TOKEN.
# NOTE: this is a plain read, compare, then write. Two jobs that pass the check at the same moment can still
# race (IN-4797).

set +e

SKIP=3

allow() {
  echo "Track guard: $*. Writing the track."
  exit 0
}

if [[ "${CIRCLE_BRANCH:-}" != "master" && (-n "${CIRCLE_BRANCH:-}" || -z "${CIRCLE_TAG:-}") ]]; then
  echo "Track guard: branch '${CIRCLE_BRANCH:-}' does not write the master track, so there is no order to check."
  exit 0
fi

[[ -n "${TRACK:-}" && -n "${BUCKET:-}" ]] || allow "TRACK or BUCKET is not set"
[[ "${CIRCLE_SHA1:-}" =~ ^[0-9a-f]{40}$ ]] || allow "CIRCLE_SHA1 '${CIRCLE_SHA1:-}' is not a full commit id"

STORED_FILE=$(mktemp) || allow "cannot create a temporary file"
BODY="${STORED_FILE}.compare.json"
trap 'rm -f "$STORED_FILE" "$BODY"' EXIT
if ! ERR=$(aws s3 cp --only-show-errors "s3://${BUCKET}/${TRACK}" "$STORED_FILE" 2>&1 >/dev/null); then
  allow "cannot read s3://${BUCKET}/${TRACK}, so there is nothing to compare with (${ERR//$'\n'/ })"
fi

# A component track holds one "tag: k8s-<commit>" line. database-cli holds a bare version, such as v1.2.3.
STORED_TAGS=$(sed -n 's/^[[:space:]]*tag:[[:space:]]*//p' "$STORED_FILE" | tr -d "\"' \t\r")
if [[ ! "$STORED_TAGS" =~ ^k8s-([0-9a-f]{40})$ ]]; then
  allow "${TRACK} holds '$(head -n 3 "$STORED_FILE" | tr '\n' ' ' | sed 's/ *$//')', not one k8s-<commit> image tag"
fi
STORED_SHA="${BASH_REMATCH[1]}"

if [[ "$STORED_SHA" == "$CIRCLE_SHA1" ]]; then
  allow "${TRACK} already holds this commit ${CIRCLE_SHA1}"
fi

[[ -n "${GITHUB_TOKEN:-}" ]] || allow "GITHUB_TOKEN is not set, so the order of ${CIRCLE_SHA1} and the track's ${STORED_SHA} is unknown"
if ! command -v curl >/dev/null || ! command -v jq >/dev/null; then
  allow "curl or jq is missing, so the order is unknown"
fi

# GitHub compare BASE...HEAD. "ahead" means HEAD has commits that BASE lacks and BASE has none that HEAD lacks.
# BASE is this commit, so the usual case (the track is older) is "behind" and returns no commits or files.
REPO="voiceflow/${CIRCLE_PROJECT_REPONAME:-}"
HTTP_CODE=$(curl --silent --show-error --max-time 30 --output "$BODY" --write-out '%{http_code}' \
  --header "Accept: application/vnd.github+json" \
  --header "Authorization: Bearer ${GITHUB_TOKEN}" \
  "https://api.github.com/repos/${REPO}/compare/${CIRCLE_SHA1}...${STORED_SHA}?per_page=1")
CURL_RC=$?
if [[ "$CURL_RC" -ne 0 || "$HTTP_CODE" != "200" ]]; then
  MESSAGE=$(jq -r '.message // empty' "$BODY" 2>/dev/null)
  allow "GitHub could not compare ${CIRCLE_SHA1} with the track's ${STORED_SHA} in ${REPO} (curl exit ${CURL_RC}, HTTP ${HTTP_CODE}${MESSAGE:+, $MESSAGE})"
fi

STATUS=$(jq -r '.status // empty' "$BODY" 2>/dev/null)
case "$STATUS" in
  ahead)
    echo "Track guard: skipping the write. ${TRACK} holds k8s-${STORED_SHA}, which is newer than this pipeline's commit ${CIRCLE_SHA1}: this commit is an ancestor of it (GitHub compare status 'ahead')."
    exit "$SKIP"
    ;;
  behind)
    allow "${TRACK} holds k8s-${STORED_SHA}, an ancestor of this commit ${CIRCLE_SHA1}"
    ;;
  identical)
    allow "${TRACK} holds k8s-${STORED_SHA}, the same commit as ${CIRCLE_SHA1}"
    ;;
  diverged)
    allow "this commit ${CIRCLE_SHA1} and the track's ${STORED_SHA} have diverged, so neither is newer"
    ;;
  *)
    allow "GitHub compare returned the unknown status '${STATUS}'"
    ;;
esac
