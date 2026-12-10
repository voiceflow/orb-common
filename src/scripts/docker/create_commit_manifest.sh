#!/bin/bash
# Creates and signs the manifest k8s-<commit> from the k8s-<commit>-<arch> images, then tags it k8s-<branch>-<commit>.
# It moves no latest-<branch> tag and writes no track: track_commit_images does that.

echo "IMAGE_REPO=${IMAGE_REPO?}"
echo "KMS_KEY=${KMS_KEY?}"
echo "ARCHITECTURES=${ARCHITECTURES?}"
echo "BRANCH_ARCHITECTURES=${BRANCH_ARCHITECTURES?}"

# shellcheck disable=SC1091
source /tmp/TRACK_STATUS
if [[ "$TRACK_EXISTS" != "true" ]]; then
  echo "Track does not exist! avoiding update!"
  exit 0
fi

if [[ -z "${CIRCLE_BRANCH:-}" && -n "${CIRCLE_TAG:-}" ]]; then
  BRANCH_NAME="master"
else
  BRANCH_NAME="${CIRCLE_BRANCH//[^[:alnum:]]/-}"
fi
IMAGE_NAME="$IMAGE_REPO:k8s-$CIRCLE_SHA1"

# Prints the one image digest of the expected architecture in the k8s-<commit>-<arch> index.
arch_digest() {
  docker buildx imagetools inspect --raw "$IMAGE_NAME-$1" \
    | jq -e -r --arg repo "$IMAGE_REPO" --arg arch "$1" '
      [.manifests[] | select(.platform.architecture == $arch and (.digest | test("^sha256:[0-9a-f]{64}$")))]
      | if length == 1 then $repo + "@" + .[0].digest else empty end'
}

# master and tag pipelines need every architecture in ARCHITECTURES, other branches those in BRANCH_ARCHITECTURES.
if [[ "${CIRCLE_BRANCH:-master}" == master ]]; then
  read -r -d '' -a ARCHS <<< "$ARCHITECTURES" || true
else
  read -r -d '' -a ARCHS <<< "$BRANCH_ARCHITECTURES" || true
fi
if ((${#ARCHS[@]} == 0)); then
  echo "ERROR: architectures is empty."
  exit 1
fi

# Prints the images to build k8s-<commit> from: every needed architecture, which must exist, then any valid image of
# another architecture from an earlier build of this commit. That keeps master's amd64 when a branch rebuilds later.
images() {
  local arch ref
  for arch in "${ARCHS[@]}"; do
    ref=$(arch_digest "$arch") || {
      echo "ERROR: $IMAGE_NAME-$arch is missing or holds no single valid $arch image." >&2
      return 1
    }
    echo "$ref"
  done
  for arch in arm64 amd64; do
    if [[ " ${ARCHS[*]} " != *" $arch "* ]] && ref=$(arch_digest "$arch"); then echo "$ref"; fi
  done
}

# One read and one push, with no lock: a Graphite merge queue pipeline finishes before its commit reaches master,
# so two pipelines never build the same commit at once.
IMAGES=$(images) || exit 1
mapfile -t DIGESTS <<< "$IMAGES"
echo "Creating $IMAGE_NAME from:"
printf -- '- %s\n' "${DIGESTS[@]}"
docker manifest rm "$IMAGE_NAME" > /dev/null 2>&1 || true
docker manifest create "$IMAGE_NAME" "${DIGESTS[@]}" --amend
IMAGE_DIGEST=$(docker manifest push "$IMAGE_NAME")
echo "Pushed $IMAGE_NAME with digest $IMAGE_DIGEST"
cosign sign --key "$KMS_KEY" --tlog-upload=false "$IMAGE_REPO@$IMAGE_DIGEST"
crane tag "$IMAGE_REPO@$IMAGE_DIGEST" "k8s-$BRANCH_NAME-$CIRCLE_SHA1"
