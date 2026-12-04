# Shared setup for the promote_production tests.
# crane, aws and curl are fakes backed by files under $FAKE_ROOT. The checkout is a real git repository.
# Variables set here are used by promote_production.bats.
# shellcheck disable=SC2034

PROMOTE_SCRIPT="${BATS_TEST_DIRNAME}/../src/scripts/track/promote_production.sh"
CHECK_SCRIPT="${BATS_TEST_DIRNAME}/../src/scripts/utils/check_wait_master.sh"
REGISTRY="registry.test"
SECRET_TOKEN="circle_test_secret_token_123"

setup_fakes() {
  export FAKE_ROOT="${BATS_TEST_TMPDIR}/fake"
  mkdir -p "${FAKE_ROOT}/bin"
  : >"${FAKE_ROOT}/calls.log"
  : >"${FAKE_ROOT}/registry-errors"

  # crane: $FAKE_ROOT/registry/<repository>/<tag> holds the digest of that tag.
  cat >"${FAKE_ROOT}/bin/crane" <<'EOF'
#!/usr/bin/env bash
echo "crane $*" >>"${FAKE_ROOT}/calls.log"
if [[ "$1" == "tag" ]]; then
  exit 0
fi
if grep -qxF "$2" "${FAKE_ROOT}/registry-errors"; then
  echo "GET https://${2%%/*}/v2/: UNAUTHORIZED: authentication required" >&2
  exit 1
fi
file="${FAKE_ROOT}/registry/${2%:*}/${2##*:}"
if [[ -f "$file" ]]; then
  cat "$file"
else
  echo "GET https://${2%%/*}/v2/manifests/${2##*:}: MANIFEST_UNKNOWN: Requested image not found" >&2
  exit 1
fi
EOF

  # aws s3 cp: s3://<bucket>/<key> is the file $FAKE_ROOT/s3/<bucket>/<key>.
  cat >"${FAKE_ROOT}/bin/aws" <<'EOF'
#!/usr/bin/env bash
from="${*: -2:1}"
to="${*: -1}"
if [[ "$from" == s3://* ]]; then
  echo "aws read ${from}" >>"${FAKE_ROOT}/calls.log"
  [[ -f "${FAKE_ROOT}/s3/${from#s3://}" ]] || { echo "fatal error: An error occurred (404) when calling the HeadObject operation" >&2; exit 1; }
  cp "${FAKE_ROOT}/s3/${from#s3://}" "$to"
else
  echo "aws write ${to}" >>"${FAKE_ROOT}/calls.log"
  mkdir -p "$(dirname "${FAKE_ROOT}/s3/${to#s3://}")"
  cp "$from" "${FAKE_ROOT}/s3/${to#s3://}"
fi
EOF

  # curl: the CircleCI API, with one green master workflow for CIRCLE_SHA1.
  cat >"${FAKE_ROOT}/bin/curl" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 && "$1" != "--url" ]]; do shift; done
echo "curl $2" >>"${FAKE_ROOT}/calls.log"
case "$2" in
  */pipeline\?branch=master*) echo "{\"items\":[{\"id\":\"p1\",\"state\":\"created\",\"vcs\":{\"revision\":\"${CIRCLE_SHA1}\"}}]}" ;;
  */pipeline/p1/workflow) echo '{"items":[{"id":"w1","name":"test-and-release","status":"success","pipeline_number":7}]}' ;;
  *) exit 22 ;;
esac
EOF

  chmod +x "${FAKE_ROOT}/bin/"*
  export PATH="${FAKE_ROOT}/bin:${PATH}"
}

# The checkout: master history C1..C6. Tests promote C5, so C6 is a newer master commit.
# The checkout is also its own origin, with production at C5.
setup_checkout() {
  export GIT_CONFIG_NOSYSTEM=1
  export GIT_CONFIG_GLOBAL="${BATS_TEST_TMPDIR}/gitconfig"
  : >"$GIT_CONFIG_GLOBAL"
  git init --quiet --initial-branch=master "${BATS_TEST_TMPDIR}/checkout"
  cd "${BATS_TEST_TMPDIR}/checkout" || return 1
  git config user.name test
  git config user.email test@example.com
  local i
  for i in 1 2 3 4 5 6; do
    git commit --quiet --allow-empty -m "commit ${i}"
    printf -v "C${i}" '%s' "$(git rev-parse HEAD)"
  done
  git branch production "$C5"
  git remote add origin "$PWD"
}

setup_environment() {
  export IMAGE_REGISTRY="$REGISTRY"
  export COMPONENT_NAMES="general-runtime"
  export DRY_RUN="false"
  export CIRCLE_SHA1="$C5"
  export CIRCLE_BRANCH="production"
  export CIRCLE_TAG=""
  export CIRCLE_PROJECT_REPONAME="platform"
  export CIRCLECI_API_TOKEN="$SECRET_TOKEN"
  export PROMOTE_TEST_BUCKET="test-bucket"
  export PROMOTE_TEST_LOG_DIR="${BATS_TEST_TMPDIR}/logs"
  export TMPDIR="$BATS_TEST_TMPDIR"
}

digest_of() {
  printf 'sha256:abcdef%058d' "$1"
}

# Image tag $2 of component $1 with digest $3.
image() {
  mkdir -p "${FAKE_ROOT}/registry/${REGISTRY}/$1"
  echo "$3" >"${FAKE_ROOT}/registry/${REGISTRY}/$1/$2"
}

# A master build of component $1 at commit $2, tagged the way create_manifest.sh tags it.
master_build() {
  image "$1" "k8s-$2" "$3"
  image "$1" "k8s-master-$2" "$3"
}

track_file() {
  echo "${FAKE_ROOT}/s3/test-bucket/tracks/$1/$2"
}

# The track create_manifest.sh writes for component $1, commit $2 and digest $3.
expected_track() {
  local COMPONENT="$1" IMAGE_TAG="k8s-$2" IMAGE_DIGEST="$3"
  cat <<EOF
${COMPONENT}:
  image:
    tag: ${IMAGE_TAG}
    sha: ${IMAGE_DIGEST#sha256:}
EOF
}

# The master track of component $1 naming commit $2 with digest $3.
master_track() {
  mkdir -p "$(dirname "$(track_file "$1" master)")"
  expected_track "$1" "$2" "$3" >"$(track_file "$1" master)"
}

# Fails unless the production track of $1 is what create_manifest.sh writes for commit $2 and digest $3.
assert_production_track() {
  expected_track "$1" "$2" "$3" >"${BATS_TEST_TMPDIR}/expected"
  cmp "${BATS_TEST_TMPDIR}/expected" "$(track_file "$1" production)"
}

# Every write the job made: image tags and S3 uploads.
writes() {
  grep -e '^crane tag' -e '^aws write' "${FAKE_ROOT}/calls.log" || true
}

promote() {
  run bash "$PROMOTE_SCRIPT"
}
