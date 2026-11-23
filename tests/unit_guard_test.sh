#!/usr/bin/env bash
#
# Tests for the guard in the CI "Test image" step that decides where the unit
# tests run. The test extracts the guard from .sync.yml, fills in the GitHub
# Actions expressions, swaps each test script for a marker and runs it. It
# checks that the ubuntu/amd64 leg runs the unit tests when matrix.latest is
# true, runs nothing when it is false, and fails for any other value, so a lost
# flag can't quietly switch the tests off; other legs run nothing.
#
# Usage: tests/unit_guard_test.sh (needs yq; no image or registry access)

set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

guard=$(yq -r '.".github/workflows/ci.yml".test_commands[]
  | select(test("case .\$\{\{ matrix.latest \}\}"))' "${root}/.sync.yml")
if [ -z "${guard}" ]; then
  echo "FAIL: no matrix.latest guard in the test_commands of .sync.yml"
  exit 1
fi

failures=0

# check NAME OS PLATFORM LATEST WANT_FAILED WANT_OUTPUT...
#   WANT_OUTPUT is each line the guard must print, in order; none means it must
#   print nothing.
check() {
  local name=$1 os=$2 platform=$3 latest=$4 want_failed=$5 script out
  shift 5
  script=$(sed -e "s/\${{ matrix.os }}/${os}/g" \
    -e "s/\${{ matrix.platform }}/${platform}/g" \
    -e "s/\${{ matrix.latest }}/${latest}/g" \
    -e 's|bash tests/\([a-z_]*\)\.sh|echo ran \1|g' <<< "${guard}")
  out=$(bash -c "failed=0; ${script}; echo \"failed=\${failed}\"" 2>&1)
  local want
  want=$(printf '%s\n' "$@" "failed=${want_failed}")
  if [ "${out}" != "${want}" ]; then
    echo "FAIL ${name}: got:"
    echo "${out}"
    echo "want:"
    echo "${want}"
    failures=$((failures + 1))
  else
    echo "ok   ${name}"
  fi
}

check "the latest release's ubuntu/amd64 leg runs the unit tests" ubuntu amd64 true 0 \
  "ran matrix_test" "ran publish_manifest_test" "ran unit_guard_test"
check "another release's ubuntu/amd64 leg runs nothing" ubuntu amd64 false 0
check "an ubuntu/amd64 leg without the flag fails" ubuntu amd64 "" 1 \
  "::error::matrix.latest is '', not true or false"
check "a string flag fails rather than counting as false" ubuntu amd64 no 1 \
  "::error::matrix.latest is 'no', not true or false"
check "other legs run nothing" alpine arm64 true 0

exit $((failures > 0))
