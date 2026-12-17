#!/bin/bash
# For master pipelines. A service is modified when a file in its folder, or a file that matches a build-all pattern,
# differs between the commit in its master track file and the pipeline's commit. Only a successful track job writes
# that file, so this selects every change since the service's last successful build, including the changes of red,
# cancelled and skipped pipelines.
# When the track file, its commit or the diff is unclear, the service is modified, so an unclear case costs a build
# and never drops one. Writes the services array of set-service-data-json, and the build-all field as false.

echo "SERVICE_DIRECTORIES: ${SERVICE_DIRECTORIES:?}"
echo "BUILD_ALL_PATTERNS: ${BUILD_ALL_PATTERNS?}"
HEAD_SHA="${CIRCLE_SHA1:?}"
JSON_FILE="${JSON_FILE:?}"
FIELD="${FIELD:?}"
BUILD_ALL_FIELD="${BUILD_ALL_FIELD:?}"
BUCKET="${BUCKET:?}"

# -d '' reads every line of a multi-line value. read then ends on end of input, which is not an error here.
read -r -d '' -a PATTERNS <<< "$BUILD_ALL_PATTERNS" || true
WORK_DIR=$(mktemp -d)

# Sets MODIFIED and WHY for one service: <directory> <service> <component>
check_service() {
  local DIRECTORY=$1 SERVICE=$2 TRACK="tracks/$3/master" ERR BASE CHANGES PATTERN
  MODIFIED=true
  # A missing key and any other read error (denied, network, no aws CLI) both build; only the log differs.
  if ! ERR=$(aws s3api get-object --bucket "$BUCKET" --key "$TRACK" "$WORK_DIR/track" 2>&1 > /dev/null); then
    if [[ "$ERR" == *NoSuchKey* ]]; then
      WHY="no base, $TRACK does not exist"
    else
      WHY="no base, cannot read $TRACK: $(printf '%s' "$ERR" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
    fi
    return
  fi
  BASE=$(sed -n 's/^ *tag: *k8s-\([0-9a-f]\{40\}\) *$/\1/p' "$WORK_DIR/track")
  if ! [[ "$BASE" =~ ^[0-9a-f]{40}$ ]]; then
    WHY="no base, $TRACK does not name one k8s-<commit> image"
    return
  fi
  if ! git merge-base --is-ancestor "$BASE" "$HEAD_SHA" 2> /dev/null; then
    WHY="no base, $TRACK names $BASE, which is not an ancestor of $HEAD_SHA"
    return
  fi
  # Services that share a track commit share one diff. --no-renames lists a renamed file as its old path deleted and
  # its new path added, so both folders and the patterns below see it.
  CHANGES="$WORK_DIR/$BASE"
  if [ ! -f "$CHANGES" ] && ! git -c core.quotePath=false diff --no-renames --name-status -r "$BASE" "$HEAD_SHA" > "$CHANGES"; then
    rm -f "$CHANGES"
    WHY="no base, git diff from $BASE in $TRACK failed"
    return
  fi
  WHY="base $BASE from $TRACK, $(git rev-list --count "$BASE..$HEAD_SHA" 2> /dev/null || echo '?') commits"
  # The same matches as set-service-data-json and set-if-file-changed
  if grep -q -e "$DIRECTORY/$SERVICE" "$CHANGES"; then
    WHY="$WHY, a file in $DIRECTORY/$SERVICE changed"
    return
  fi
  for PATTERN in "${PATTERNS[@]}"; do
    if grep -E -q "^.\s+$PATTERN\$" "$CHANGES"; then
      WHY="$WHY, a file matching $PATTERN changed"
      return
    fi
  done
  MODIFIED=false
  WHY="$WHY, nothing changed"
}

if [ ! -f "$JSON_FILE" ]; then
  echo "{}" > "$JSON_FILE"
fi

for DIRECTORY in ${SERVICE_DIRECTORIES}; do
  # The order of ls, as in set-service-data-json: a trailing slash would put runtime-x before runtime
  for SERVICE_PATH in "$DIRECTORY"/*; do
    SERVICE=$(basename "$SERVICE_PATH")
    if [ ! -f "$DIRECTORY/$SERVICE/package.json" ]; then
      continue
    fi
    COMPONENT_NAME=$(jq --raw-output ".serviceName" "$DIRECTORY/$SERVICE/package.json")
    DOCKERFILE=$(jq --raw-output ".dockerfile" "$DIRECTORY/$SERVICE/package.json")
    ENABLED=$(jq --raw-output ".cienabled" "$DIRECTORY/$SERVICE/package.json")
    if [[ $ENABLED == "false" ]]; then
      echo "$SERVICE: skipped, cienabled is false in its package.json"
      continue
    fi

    check_service "$DIRECTORY" "$SERVICE" "$COMPONENT_NAME"
    echo "$SERVICE: modified=$MODIFIED, $WHY."
    jq --arg field "$FIELD" --argjson modified "$MODIFIED" --arg dockerfile "$DOCKERFILE" --arg name "$SERVICE" \
      --arg component_name "$COMPONENT_NAME" --arg directory "$DIRECTORY" \
      '.[$field] += [{name: $name, modified: $modified, component_name: $component_name, directory: $directory, dockerfile: $dockerfile}]' \
      "$JSON_FILE" > "$JSON_FILE.tmp"
    mv "$JSON_FILE.tmp" "$JSON_FILE"
  done
done

# Each service's modified flag already includes the build-all patterns
jq --arg field "$BUILD_ALL_FIELD" '.[$field] = false' "$JSON_FILE" > "$JSON_FILE.tmp"
mv "$JSON_FILE.tmp" "$JSON_FILE"
rm -rf "$WORK_DIR"
