#!/usr/bin/env bats
# Tests for the promote_production scripts. Run with: bats test
# Each bats test runs in its own subshell, so exports in a test stay local to it.
# shellcheck disable=SC2030,SC2031

setup() {
  load test_helper
  setup_fakes
  setup_checkout
  setup_environment
}

@test "promotes the build of the production commit by digest" {
  master_build general-runtime "$C5" "$(digest_of 5)"
  master_track general-runtime "$C5" "$(digest_of 5)"

  promote

  [ "$status" -eq 0 ]
  [[ "$output" == *"${C5} is the tip of production"* ]]
  [ "$(writes)" = "crane tag ${REGISTRY}/general-runtime@$(digest_of 5) latest-production
aws write s3://test-bucket/tracks/general-runtime/production" ]
  assert_production_track general-runtime "$C5" "$(digest_of 5)"
}

@test "fails as stale when production has moved past the commit" {
  git branch --force production "$C6"
  master_build general-runtime "$C5" "$(digest_of 5)"
  master_track general-runtime "$C5" "$(digest_of 5)"

  promote

  [ "$status" -eq 1 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"This run is for ${C5}, but production is now at ${C6}"* ]]
  [ ! -s "${FAKE_ROOT}/calls.log" ]
}

@test "fails when neither a branch nor a tag is set" {
  export CIRCLE_BRANCH=""

  promote

  [ "$status" -eq 1 ]
  [ ! -s "${FAKE_ROOT}/calls.log" ]
}

@test "fails when the branch tip cannot be read" {
  git remote set-url origin "${BATS_TEST_TMPDIR}/missing"
  master_build general-runtime "$C5" "$(digest_of 5)"
  master_track general-runtime "$C5" "$(digest_of 5)"

  promote

  [ "$status" -eq 1 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"cannot read the tip of branch 'production' from origin"* ]]
}

@test "uses an older master build named by the master track without searching" {
  master_build general-runtime "$C3" "$(digest_of 3)"
  master_track general-runtime "$C3" "$(digest_of 3)"

  promote

  [ "$status" -eq 0 ]
  assert_production_track general-runtime "$C3" "$(digest_of 3)"
  [ "$(grep -c '^crane digest' "${FAKE_ROOT}/calls.log")" -eq 2 ]
}

@test "searches history when the master track has moved past the production commit" {
  master_build general-runtime "$C4" "$(digest_of 4)"
  master_build general-runtime "$C6" "$(digest_of 6)"
  master_track general-runtime "$C6" "$(digest_of 6)"

  promote

  [ "$status" -eq 0 ]
  [ "$(writes)" = "crane tag ${REGISTRY}/general-runtime@$(digest_of 4) latest-production
aws write s3://test-bucket/tracks/general-runtime/production" ]
  assert_production_track general-runtime "$C4" "$(digest_of 4)"
}

@test "fails when k8s-<commit> and k8s-master-<commit> differ" {
  image general-runtime "k8s-${C5}" "$(digest_of 5)"
  image general-runtime "k8s-master-${C5}" "$(digest_of 9)"
  master_track general-runtime "$C5" "$(digest_of 5)"

  promote

  [ "$status" -eq 1 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"k8s-${C5} is $(digest_of 5), but k8s-master-${C5} is $(digest_of 9)"* ]]
}

@test "fails without writing anything when one component has no build" {
  export COMPONENT_NAMES="identity general-runtime"
  master_build identity "$C5" "$(digest_of 5)"
  master_track identity "$C5" "$(digest_of 5)"
  master_build general-runtime "$C6" "$(digest_of 6)"
  master_track general-runtime "$C6" "$(digest_of 6)"

  promote

  [ "$status" -eq 1 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"no image tagged k8s-master-<commit>"* ]]
  [[ "$output" == *"COULD NOT RESOLVE: general-runtime"* ]]
}

@test "a registry error fails instead of counting as a missing image" {
  master_build general-runtime "$C4" "$(digest_of 4)"
  master_track general-runtime "$C6" "$(digest_of 6)"
  echo "${REGISTRY}/general-runtime:k8s-master-${C5}" >"${FAKE_ROOT}/registry-errors"

  promote

  [ "$status" -eq 1 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"registry lookup failed for ${REGISTRY}/general-runtime:k8s-master-${C5}"* ]]
}

@test "database-cli: promotes the release tag when it is the master build of the commit" {
  export COMPONENT_NAMES="database-cli" CIRCLE_TAG="v1.2.0" CIRCLE_BRANCH=""
  git branch --force production "$C6"
  image database-cli v1.2.0 "$(digest_of 12)"
  image database-cli "k8s-master-${C5}" "$(digest_of 12)"

  promote

  [ "$status" -eq 0 ]
  [[ "$output" == *"Skipping the stale-run check: this is a tag run (v1.2.0), not a branch run."* ]]
  [ "$(writes)" = "crane tag ${REGISTRY}/database-cli@$(digest_of 12) latest-production
crane tag ${REGISTRY}/database-cli@$(digest_of 12) latest
aws write s3://test-bucket/tracks/database-cli/production" ]
  [ "$(cat "$(track_file database-cli production)")" = "v1.2.0" ]
}

@test "database-cli: fails when the release tag is another build" {
  export COMPONENT_NAMES="database-cli" CIRCLE_TAG="v1.2.0" CIRCLE_BRANCH=""
  image database-cli v1.2.0 "$(digest_of 12)"
  image database-cli "k8s-master-${C5}" "$(digest_of 99)"

  promote

  [ "$status" -eq 1 ]
  [ -z "$(writes)" ]
}

@test "database-cli: fails when the commit has no master build to check against" {
  export COMPONENT_NAMES="database-cli" CIRCLE_TAG="v1.2.0" CIRCLE_BRANCH=""
  image database-cli v1.2.0 "$(digest_of 12)"

  promote

  [ "$status" -eq 1 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"cannot find ${REGISTRY}/database-cli:k8s-master-${C5}"* ]]
}

@test "database-cli: fails on a branch run, which has no release tag" {
  export COMPONENT_NAMES="database-cli"

  promote

  [ "$status" -eq 1 ]
  [ -z "$(writes)" ]
  [[ "$output" == *"CIRCLE_TAG is empty"* ]]
}

@test "dry run checks the tip of its own branch, prints the plan and writes nothing" {
  export DRY_RUN="true" CIRCLE_BRANCH="greg/test"
  git branch --force production "$C6"
  git branch greg/test "$C5"
  master_build general-runtime "$C5" "$(digest_of 5)"
  master_track general-runtime "$C5" "$(digest_of 5)"

  promote

  [ "$status" -eq 0 ]
  [[ "$output" == *"${C5} is the tip of greg/test"* ]]
  [[ "$output" == *"general-runtime: k8s-${C5} ($(digest_of 5))"* ]]
  [ -z "$(writes)" ]
}

@test "check_wait_master writes no trace file and never prints the API token" {
  run bash "$CHECK_SCRIPT"

  [ "$status" -eq 0 ]
  [[ "$output" == *"Master workflow succeeded"* ]]
  [[ "$output" != *"$SECRET_TOKEN"* ]]
  [ ! -e "${PROMOTE_TEST_LOG_DIR}/check-wait-master.trace.log" ]
  [ -z "$(grep -rlF "$SECRET_TOKEN" "$PROMOTE_TEST_LOG_DIR" || true)" ]
}
