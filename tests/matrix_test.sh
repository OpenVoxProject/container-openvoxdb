#!/usr/bin/env bash
#
# Check that matrix.sh accepts build_versions.yaml with exactly one
# `latest: true` release, whether the others leave the flag out or set it to
# false, and rejects zero, two or a non-boolean flag, in both modes; that the
# matrices it prints have the expected values; that it rejects a missing or
# unknown mode; and that it aborts and cleans up when build_versions.yaml
# can't be parsed.
#
# Usage: tests/matrix_test.sh (needs yq and jq, like matrix.sh)

set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

platforms=$(yq '.platforms | length' "${root}/build_platforms.yaml")
# What matrix.sh reads, so the checks below can compare values, not just shape.
# The release count and versions come from each variant's own
# build_versions.yaml (see run).
platforms_json=$(yq -o=json -I=0 '.platforms' "${root}/build_platforms.yaml")

# The $releases, $platforms, $versions and $plats below are jq variables, passed
# with --argjson.
# One entry per release and platform, no two alike, each carrying the fields
# the CI and publish workflows read: every platform row from
# build_platforms.yaml, each release's versions from build_versions.yaml, and
# one latest entry per platform for the CI guard that picks where the unit
# tests run.
# shellcheck disable=SC2016
build_shape='.include | length == ($releases * $platforms)
  and ([.[] | [.release, .os, .platform]] | unique | length) == ($releases * $platforms)
  and ([.[] | {platform, runner, os}] | unique)
    == ($plats | map({platform, runner, os}) | unique)
  and (($versions | map({key: .release, value: .}) | from_entries) as $by_release
    | all(.[]; $by_release[.release] as $v
      | .db_version == $v.db_version and .jdk_version == $v.jdk_version
        and .pql_version == $v.pql_version and .latest == ($v.latest // false)))
  and all(.[]; [.release, .db_version, .jdk_version, .pql_version, .platform,
    .runner, .os] | all(type == "string" and length > 0))
  and all(.[]; (.latest | type) == "boolean")
  and ([.[] | select(.latest == true)] | length == $platforms)'
# One entry per release, no two alike, with the release and OpenVoxDB version
# from build_versions.yaml, and exactly one of them latest.
# shellcheck disable=SC2016
tag_shape='.include | length == $releases
  and ([.[] | .release] | unique | length) == $releases
  and [.[] | {release, db_version, latest}]
    == ($versions | map({release, db_version, latest: (.latest // false)}))
  and all(.[]; ([.release, .db_version] | all(type == "string" and length > 0))
    and (.latest | type) == "boolean")
  and ([.[] | select(.latest == true)] | length == 1)'

failures=0

# run <variant> <mode> <expected exit, or "nonzero"> [expected stderr text]
#     [jq check on stdout] [stderr text that must not appear]
run() {
  local variant=$1 mode=$2 want_rc=$3 want_msg=${4:-} shape=${5:-} reject_msg=${6:-}
  local dir="${work}/${variant}-${mode}" rc=0 out err
  mkdir -p "${dir}"
  cp "${root}/matrix.sh" "${root}/build_platforms.yaml" "${dir}/"
  case "${variant}" in
    current) cp "${root}/build_versions.yaml" "${dir}/" ;;
    none) yq 'del(.include[].latest)' "${root}/build_versions.yaml" > "${dir}/build_versions.yaml" ;;
    # A copy of the first release, so two entries are latest however many
    # releases there are.
    two) yq 'del(.include[].latest) | .include[0].latest = true | .include += [.include[0]]' \
      "${root}/build_versions.yaml" > "${dir}/build_versions.yaml" ;;
    # A second release that takes the flag, with the first leaving it out
    # (multi) or setting it to false (explicit); and one that sets it to a
    # string.
    multi) yq 'del(.include[].latest)
        | .include += [.include[0] | .release = "99" | .db_version = "99.0.0" | .latest = true]' \
      "${root}/build_versions.yaml" > "${dir}/build_versions.yaml" ;;
    explicit) yq '.include[].latest = false
        | .include += [.include[0] | .release = "99" | .db_version = "99.0.0" | .latest = true]' \
      "${root}/build_versions.yaml" > "${dir}/build_versions.yaml" ;;
    string) yq '.include += [.include[0] | .release = "99" | .db_version = "99.0.0" | .latest = "false"]' \
      "${root}/build_versions.yaml" > "${dir}/build_versions.yaml" ;;
    broken) printf 'include: [\n' > "${dir}/build_versions.yaml" ;;
  esac
  out=$(cd "${dir}" && bash matrix.sh "${mode}" 2> "${dir}/stderr") || rc=$?
  err=$(cat "${dir}/stderr")
  if { [ "${want_rc}" = nonzero ] && [ "${rc}" -eq 0 ]; } \
      || { [ "${want_rc}" != nonzero ] && [ "${rc}" -ne "${want_rc}" ]; }; then
    echo "FAIL ${variant}/${mode}: exit ${rc}, want ${want_rc}: ${err}"
    failures=$((failures + 1))
  elif [ -n "${want_msg}" ] && ! grep -qF "${want_msg}" <<< "${err}"; then
    echo "FAIL ${variant}/${mode}: stderr lacks '${want_msg}': ${err}"
    failures=$((failures + 1))
  elif [ -n "${reject_msg}" ] && grep -qF "${reject_msg}" <<< "${err}"; then
    echo "FAIL ${variant}/${mode}: stderr has '${reject_msg}': ${err}"
    failures=$((failures + 1))
  elif [ -n "${shape}" ] && ! jq -e \
      --argjson releases "$(yq '.include | length' "${dir}/build_versions.yaml")" \
      --argjson versions "$(yq -o=json -I=0 '.include' "${dir}/build_versions.yaml")" \
      --argjson platforms "${platforms}" --argjson plats "${platforms_json}" \
      "${shape}" <<< "${out}" > /dev/null 2>&1; then
    echo "FAIL ${variant}/${mode}: unexpected output: ${out}"
    failures=$((failures + 1))
  elif compgen -G "${dir}/*.json" > /dev/null; then
    echo "FAIL ${variant}/${mode}: left JSON files behind"
    failures=$((failures + 1))
  else
    echo "ok   ${variant}/${mode}"
  fi
}

run current build 0 "" "${build_shape}"
run current tag 0 "" "${tag_shape}"
run multi build 0 "" "${build_shape}"
run multi tag 0 "" "${tag_shape}"
run explicit build 0 "" "${build_shape}"
run explicit tag 0 "" "${tag_shape}"
run current "" 2 "usage:"
run current bogus 2 "usage:"
for mode in build tag; do
  run none "${mode}" 1 "exactly one release must set latest: true (found 0)"
  run two "${mode}" 1 "exactly one release must set latest: true (found 2)"
  run string "${mode}" 1 "latest must be true or false"
  # Unparseable YAML must abort the script at yq (set -e), before the latest
  # check runs, and still clean up. Only the file name is matched, not yq's
  # wording, which varies by version.
  run broken "${mode}" nonzero "build_versions.yaml" "" \
    "exactly one release must set latest"
done

exit $((failures > 0))
