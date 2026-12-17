#!/bin/bash

# Input params
echo "IMAGE_REPO=${IMAGE_REPO?}"
echo "IMAGE_TAG_OVERRIDE=${IMAGE_TAG_OVERRIDE?}"
echo "COMPONENT=${COMPONENT?}"
echo "KMS_KEY=${KMS_KEY?}"

## Env Vars
IMAGE_TAG="${IMAGE_TAG_OVERRIDE:-"k8s-$CIRCLE_SHA1"}"
IMAGE_NAME="$IMAGE_REPO:$IMAGE_TAG"
BUCKET="com.voiceflow.ci.assets"
# Set to false when the track holds a newer commit. Then neither the track nor latest-<branch> moves.
MOVE_TRACK=true

echo "IMAGE_TAG=${IMAGE_TAG}"
echo "IMAGE_NAME=${IMAGE_NAME}"

check_track_exist() {
  # Load TRACK_EXISTS variable from file previously stored in the tmp folder
  # shellcheck disable=SC1091
  source "/tmp/TRACK_STATUS"

  if [[ "$TRACK_EXISTS" != "true" ]]; then
    echo "Track does not exist! avoiding update!"
    exit 0
  fi
}

## Functions
# The shared guard (scripts/track/track_write_guard.sh) comes in TRACK_WRITE_GUARD.
# Exit 0 means write and exit 3 means skip, because the track holds a newer commit. Anything else fails the job.
track_write_allowed() {
  local RC=0
  if [[ -z "${TRACK_WRITE_GUARD:-}" ]] || ! bash -n -c "$TRACK_WRITE_GUARD"; then
    echo "ERROR: TRACK_WRITE_GUARD is empty or is not valid bash. Stopping without writing ${TRACK}." >&2
    exit 1
  fi
  BUCKET="$BUCKET" bash -c "$TRACK_WRITE_GUARD" track_write_guard || RC=$?
  case "$RC" in
    0) return 0 ;;
    3) return 1 ;;
    *)
      echo "ERROR: the track write guard failed with exit code ${RC}. Stopping without writing ${TRACK}." >&2
      exit 1
      ;;
  esac
}

getDigestRef() {
  ARCH="${1}"
  JQ=$(
    cat <<EOF
    .manifests
      | map(
        select(.annotations["vnd.docker.reference.type"] != "attestation-manifest")
        | \$image_repo + "@" + .digest
      )[] // ""
EOF
  )
  docker buildx imagetools inspect --raw "${IMAGE_NAME}${ARCH:+-${ARCH}}" \
    | jq -e -r --arg image_repo "${IMAGE_REPO}" "$JQ"
}

create_and_sign() {
  set +e
  ARM64_DIGEST_REF=$(getDigestRef arm64)
  AMD64_DIGEST_REF=$(getDigestRef amd64)
  set -e

  DIGESTS=()

  if [[ -n "$ARM64_DIGEST_REF" ]]; then
    DIGESTS+=("${ARM64_DIGEST_REF}")
  fi

  if [[ -n "$AMD64_DIGEST_REF" ]]; then
    DIGESTS+=("${AMD64_DIGEST_REF}")
  fi

  if [[ -z "${#DIGESTS}" ]]; then
    echo "ERROR: no digests found"
    exit 1
  fi

  echo "Creating ${IMAGE_NAME} using: "
  printf -- "- %s\n" "${DIGESTS[@]}"

  docker manifest create "${IMAGE_NAME}" "${DIGESTS[@]}" --amend
  IMAGE_DIGEST=$(docker manifest push "${IMAGE_NAME}")

  echo "Pushed ${IMAGE_NAME} with digest: ${IMAGE_DIGEST}"

  cosign sign --key "${KMS_KEY}" --tlog-upload=false "${IMAGE_REPO}@${IMAGE_DIGEST}"
}

add_additional_tags() {
  if [[ -z "$CIRCLE_BRANCH" && -n "$CIRCLE_TAG" ]]; then
    BRANCH_NAME="master"
  else
    BRANCH_NAME="${CIRCLE_BRANCH//[^[:alnum:]]/-}" # Change all non alphanumeric characters to -
  fi

  if [[ -z "$IMAGE_TAG_OVERRIDE" ]]; then
    if [[ "$MOVE_TRACK" == "true" ]]; then
      crane tag "${IMAGE_NAME}" "latest-${BRANCH_NAME}"
    fi
    crane tag "${IMAGE_NAME}" "k8s-${BRANCH_NAME}-${CIRCLE_SHA1}"
  fi

  if [[ "$COMPONENT" = "database-cli" && "$BRANCH_NAME" = "master" ]]; then
    if [[ "$MOVE_TRACK" == "true" ]]; then
      crane tag "${IMAGE_NAME}" "latest-${BRANCH_NAME}"
    fi
    crane tag "${IMAGE_NAME}" "k8s-${BRANCH_NAME}-${CIRCLE_SHA1}"
  fi
}

update_track() {
  ### update the track
  echo "TRACK: $TRACK"

  mkdir -p "$(dirname "/tmp/$TRACK")"

  if [[ "$COMPONENT" = "database-cli" ]]; then
    echo "New version published: ${IMAGE_TAG_OVERRIDE?}"
    echo "${IMAGE_TAG_OVERRIDE}" >"/tmp/${TRACK}"
  else
    cat <<EOF >"/tmp/${TRACK}"
${COMPONENT}:
  image:
    tag: ${IMAGE_TAG}
    sha: ${IMAGE_DIGEST#sha256:}
EOF
  fi
  aws s3 cp "/tmp/${TRACK}" "s3://$BUCKET/$TRACK"
}

## Start
check_track_exist

create_and_sign

if ! track_write_allowed; then
  MOVE_TRACK=false
  echo "Leaving latest-master and ${TRACK} unchanged."
fi

add_additional_tags

if [[ "$MOVE_TRACK" == "true" ]]; then
  update_track
fi
