#!/bin/bash
# shellcheck disable=SC2086

# Expected env vars
echo "IMAGE_REPO: ${IMAGE_REPO?}"
echo "IMAGE_TAG_OVERRIDE: ${IMAGE_TAG_OVERRIDE?}"
echo "SEM_VER_OVERRIDE: ${SEM_VER_OVERRIDE?}"
echo "KMS_KEY: ${KMS_KEY?}"
echo "PACKAGE: ${PACKAGE?}"
echo "BUILD_CONTEXT: ${BUILD_CONTEXT?}"
echo "COMPONENT: ${COMPONENT?}"
echo "BUCKET: ${BUCKET?}"
echo "LOCAL_REGISTRY: ${LOCAL_REGISTRY?}"
echo "DOCKERFILE: ${DOCKERFILE?}"
echo "INJECT_AWS_CREDENTIALS: ${INJECT_AWS_CREDENTIALS?}"
echo "BUILDER_NAME: ${BUILDER_NAME-}"
echo "EXTRA_BUILD_ARGS: ${EXTRA_BUILD_ARGS[*]}"
echo "ENABLE_CACHE_TO: ${ENABLE_CACHE_TO:=0}"
echo "ENABLE_LOAD: ${ENABLE_LOAD:=0}"
echo "ENABLE_PUSH: ${ENABLE_PUSH:=0}"
echo "UPDATE_TRACK_FILE: ${UPDATE_TRACK_FILE:=0}"
echo "DISABLE_PROVENANCE: ${DISABLE_PROVENANCE:=0}"

# force string to array
read -r -a EXTRA_BUILD_ARGS <<<"$EXTRA_BUILD_ARGS"

# Load IMAGE_EXISTS variable from file previously stored in the tmp folder
# shellcheck disable=SC1091
source "/tmp/IMAGE_STATUS"
# shellcheck disable=SC1091
source "/tmp/TRACK_STATUS"

if [[ "$TRACK_EXISTS" != "true" ]]; then
  echo "Track does not exist! avoiding update!"
  exit 0
fi

if [[ -z "$CIRCLE_BRANCH" && -n "$CIRCLE_TAG" ]]; then
  BRANCH_NAME="master"
else
  BRANCH_NAME="${CIRCLE_BRANCH//[^[:alnum:]]/-}" # Change all non alphanumeric characters to -
fi

IMAGE_TAG="${IMAGE_TAG_OVERRIDE:-"k8s-$CIRCLE_SHA1"}"

IMAGE_NAME="$IMAGE_REPO:$IMAGE_TAG"
# Set to true when this job built and pushed the image, so it may move latest-<branch>.
MOVE_LATEST=false

set_platform_from_host() {
  # Determine architecture based on resource class
  local ARCH
  ARCH="$(uname -m)"

  case "$ARCH" in
    aarch64 | arm64)
      ARCH="arm64"
      ;;
    *)
      ARCH="amd64"
      ;;
  esac
  PLATFORM="linux/${ARCH}"
}

get_sem_ver() {
  local SEM_VER
  # Get the tag that is running right now
  if [[ "$CIRCLE_BRANCH" == "master" || "$CIRCLE_BRANCH" == "production" ]]; then
    # Update the tags
    git fetch --tags --quiet
    if [[ -n "$PACKAGE" ]]; then
      SEM_VER=$(git describe --abbrev=0 --tags --match "@voiceflow/$PACKAGE@*")
      SEM_VER="${SEM_VER##*@}"
    else
      SEM_VER=$(git describe --abbrev=0 --tags)
    fi
  # Only used by database-cli
  elif [[ "$SEM_VER_OVERRIDE" != "" ]]; then
    SEM_VER="${SEM_VER_OVERRIDE}"
  else
    SEM_VER="${CIRCLE_BRANCH}-${CIRCLE_SHA1}"
  fi
  echo "${SEM_VER}"
}

SEM_VER=$(get_sem_ver)

# In a monorepo we need to copy the yarn lock file from root
if [[ ! -f "$BUILD_CONTEXT/yarn.lock" && -f "yarn.lock" ]]; then
  echo "Copying yarn.lock file from root"
  cp yarn.lock "$BUILD_CONTEXT/yarn.lock"
fi

echo -e "Building with SEM_VER=$SEM_VER"

if [[ $IMAGE_EXISTS == "false" || "$CIRCLE_BRANCH" == "master" || "$CIRCLE_BRANCH" == "production" ]]; then
  # Build Docker Image
  echo "Image not found, building..."

  if ((LOCAL_REGISTRY)); then
    REGISTRY_ARG=(--network host --build-arg build_REGISTRY_URL=http://localhost:4873)
  else
    REGISTRY_ARG=(--build-arg NPM_TOKEN=//registry.npmjs.org/:_authToken="${NPM_TOKEN}")
  fi

  if [[ -n "$PACKAGE" ]]; then
    PACKAGE_ARG=(--build-arg APP_NAME="$PACKAGE")
  fi

  if ((INJECT_AWS_CREDENTIALS)); then
    AWS_CREDENTIALS_ARG=(--build-arg AWS_REGION="${AWS_REGION}" --build-arg AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID}" --build-arg AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY}")
  fi

  for arg in "${EXTRA_BUILD_ARGS[@]}"; do
    BUILD_ARGS+=(--build-arg "${arg}")
  done

  # NOTE: think of this as the CircleCI DLC key
  echo "BUILDER_NAME: ${BUILDER_NAME:=buildy-${BRANCH_NAME-}}"

  BUILDER_ARGS=(--name "${BUILDER_NAME-}")
  docker buildx create --use --bootstrap \
    "${BUILDER_ARGS[@]}"

  OUTPUT_ARGS=()
  if ((ENABLE_PUSH)); then
    OUTPUT_ARGS+=(--push)
  fi

  if ((ENABLE_LOAD)); then
    OUTPUT_ARGS+=(--load)
  fi

  if ((DISABLE_PROVENANCE)); then
    OUTPUT_ARGS+=(--provenance=false)
  fi

  NPM_TOKEN_SECRET=(--secret id=NPM_TOKEN)

  CACHE_FROM_ARG=(--cache-from "${IMAGE_REPO-}:cache-master")
  if [ "${BRANCH_NAME}" != "master" ]; then
    CACHE_FROM_ARG+=(--cache-from "${IMAGE_REPO-}:cache-${BRANCH_NAME-}")
  fi

  if [[ "${ENABLE_CACHE_TO-}" -eq 1 ]]; then
    CACHE_TO_ARG=(--cache-to "mode=max,image-manifest=true,oci-mediatypes=true,type=registry,ref=${IMAGE_REPO-}:cache-${BRANCH_NAME-}")
  fi

  BUILD_ARGS+=("${CACHE_FROM_ARG[@]}")
  BUILD_ARGS+=("${CACHE_TO_ARG[@]}")
  BUILD_ARGS+=(--builder "${BUILDER_NAME-}")

  DD_TAGS_ARG+=(--build-arg DD_GIT_REPOSITORY_URL="${CIRCLE_REPOSITORY_URL}")

  TAGS=(-t "$IMAGE_NAME")

  if [[ -z "$IMAGE_TAG_OVERRIDE" ]]; then
    TAGS+=(-t "$IMAGE_REPO:k8s-$BRANCH_NAME-$CIRCLE_SHA1")
    # latest-<branch> is not pushed by the build. It moves at the end, only when the track guard allows it.
    if ((ENABLE_PUSH)); then
      MOVE_LATEST=true
    fi
  fi

  LEGACY_BUILD_ARGS=(
    --build-arg build_BUILD_NUM="${CIRCLE_BUILD_NUM}"
    --build-arg build_GITHUB_TOKEN="${GITHUB_TOKEN}"
    --build-arg build_BUILD_URL="${CIRCLE_BUILD_URL}"
    --build-arg build_GIT_SHA="${CIRCLE_SHA1}"
    --build-arg build_SEM_VER="${SEM_VER}"
  )

  DATADOG_LABELS=(
    --label "com.datadoghq.tags.version=${CIRCLE_SHA1}"
    --label "com.datadoghq.tags.git.commit.sha=${CIRCLE_SHA1}"
    --label "com.datadoghq.tags.git.repository_url=${CIRCLE_REPOSITORY_URL}"
  )

  BUILD_SECRETS=(
    --secret "type=env,id=GITHUB_TOKEN"
  )

  set_platform_from_host

  PLATFORM_ARG=(--platform "${PLATFORM}")

  echo "BUILD_ARGS: ${BUILD_ARGS[*]}"
  docker buildx build \
    "${LEGACY_BUILD_ARGS[@]}" \
    "${DD_TAGS_ARG[@]}" \
    "${REGISTRY_ARG[@]}" \
    "${PACKAGE_ARG[@]}" \
    "${AWS_CREDENTIALS_ARG[@]}" \
    "${NPM_TOKEN_SECRET[@]}" \
    "${PLATFORM_ARG[@]}" \
    "${BUILD_ARGS[@]}" \
    "${BUILD_SECRETS[@]}" \
    "${OUTPUT_ARGS[@]}" \
    "${DATADOG_LABELS[@]}" \
    -f "$BUILD_CONTEXT/$DOCKERFILE" \
    --progress=plain \
    "${TAGS[@]}" \
    "$BUILD_CONTEXT"

  IMAGE_DIGEST=$(crane digest "$IMAGE_NAME")

  # Signing Docker Image
  cosign sign --key "$KMS_KEY" "$IMAGE_REPO@$IMAGE_DIGEST"
fi

IMAGE_SHA=$(crane digest "$IMAGE_NAME")
# Remove the sha256: string
IMAGE_SHA="${IMAGE_SHA//sha256:/}"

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

update_track() {
  ### update the track
  echo "TRACK: $TRACK"

  mkdir -p "$(dirname "/tmp/$TRACK")"

  if [[ "$COMPONENT" = "database-cli" ]]; then
    echo "New version published: ${SEM_VER?}"
    echo "${SEM_VER}" >"/tmp/${TRACK}"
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

# One guard check, just before the writes, decides both the track and latest-<branch>, as in create_manifest.sh.
BUCKET="com.voiceflow.ci.assets"
MOVE_TRACK=true
if ((UPDATE_TRACK_FILE)) || [[ "$MOVE_LATEST" == "true" ]]; then
  if ! track_write_allowed; then
    MOVE_TRACK=false
    echo "Leaving latest-${BRANCH_NAME} and ${TRACK} unchanged."
  fi
fi

if ! ((UPDATE_TRACK_FILE)); then
  echo "Skipping track update"
elif [[ "$MOVE_TRACK" == "true" ]]; then
  echo "Creating track for ${CIRCLE_BRANCH}"
  update_track
fi

if [[ "$MOVE_LATEST" == "true" && "$MOVE_TRACK" == "true" ]]; then
  crane tag "$IMAGE_NAME" "latest-$BRANCH_NAME"
fi
