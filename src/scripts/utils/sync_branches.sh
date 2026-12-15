#!/bin/bash
# Move DESTINATION_BRANCH forward to this pipeline's commit, CIRCLE_SHA1.
# It does not push the SOURCE_BRANCH tip: a newer merge can land on SOURCE_BRANCH
# while this pipeline runs, and that merge's release may not be finished yet.
# The push never forces, so DESTINATION_BRANCH never moves back.

SOURCE_REF="origin/${SOURCE_BRANCH:?}"
DESTINATION_REF="origin/${DESTINATION_BRANCH:?}"

contains_pipeline_commit() {
  if git merge-base --is-ancestor "${CIRCLE_SHA1:?}" "$1"; then
    echo "${DESTINATION_BRANCH} already contains ${CIRCLE_SHA1}. A newer sync moved it first, so there is nothing to push."
    return 0
  fi
  return 1
}

if ! git merge-base --is-ancestor "${CIRCLE_SHA1:?}" "$SOURCE_REF"; then
  echo "${CIRCLE_SHA1} is not on ${SOURCE_BRANCH}, so ${DESTINATION_BRANCH} is not synced." >&2
  exit 1
fi

if contains_pipeline_commit "$DESTINATION_REF"; then
  exit 0
fi

echo "Pushing ${CIRCLE_SHA1} to ${DESTINATION_BRANCH}"
if git push origin "${CIRCLE_SHA1}:refs/heads/${DESTINATION_BRANCH}"; then
  exit 0
fi

# The push was rejected. Pass only if a newer sync moved the branch past this commit after the clone.
if git fetch origin "$DESTINATION_BRANCH" && contains_pipeline_commit FETCH_HEAD; then
  exit 0
fi

echo "The push to ${DESTINATION_BRANCH} was rejected, and ${DESTINATION_BRANCH} does not contain ${CIRCLE_SHA1}." >&2
exit 1
