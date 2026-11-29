#!/usr/bin/env bash
#
# Tests for publish_manifest.sh, run the way the "Create build manifest" step
# in .sync.yml runs it: the test extracts that step's command, fills in the
# GitHub Actions expressions, and runs it from the repository root with git,
# skopeo and docker stubbed out. That covers the arguments the step passes as
# well as the script. It also checks that every manifest step runs on main
# only.
#
# It checks how the build number is chosen (the next after the highest in
# either registry, or the same one again for a re-run of exactly the same
# images), that each publish pushes exactly the expected tags, and that a
# release with a missing per-platform image, a tag list that can't be read, or
# a commit that is no longer the tip of main, stops the publish before anything
# is pushed. A push that fails stops the rest of the publish.
#
# Usage: tests/publish_manifest_test.sh (needs yq and jq; no registry access)

set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

sha=0123456789abcdef0123456789abcdef01234567
version=8.18.1
release=8
failures=0

steps='.".github/workflows/build_container.yml".publish_manifest_steps[]'

# Every manifest step moves published tags, so each must be limited to main.
while IFS=$'\t' read -r name guard; do
  if ! grep -qF "github.ref == 'refs/heads/main'" <<< "${guard}" || grep -qF '||' <<< "${guard}"; then
    echo "FAIL manifest step \"${name}\" is not limited to main: if: ${guard}"
    failures=$((failures + 1))
  fi
done < <(yq -r "${steps} | [.name, .if // \"\"] | @tsv" "${root}/.sync.yml")
if [ "$(yq -r '.".github/workflows/build_container.yml".publish_manifest_checkout' "${root}/.sync.yml")" != true ]; then
  echo "FAIL the manifest job doesn't check out the repository, which publish_manifest.sh needs"
  failures=$((failures + 1))
fi

yq -r "${steps} | select(.name == \"Create build manifest\") | .commands[]" \
  "${root}/.sync.yml" > "${work}/step.template"
if [ ! -s "${work}/step.template" ]; then
  echo "FAIL: no \"Create build manifest\" step in .sync.yml"
  exit 1
fi

# digest OS-PLATFORM [other]: the digest of this build's image for OS-PLATFORM,
# or with "other", of a different build's.
digest() {
  local n
  case $1 in
    ubuntu-arm64) n=1 ;;
    ubuntu-amd64) n=2 ;;
    alpine-arm64) n=3 ;;
    alpine-amd64) n=4 ;;
  esac
  [ "${2:-}" = other ] && n=$((n + 10))
  printf 'sha256:%064d' "${n}"
}

# Stubs. Each serves only the exact references a correct publish asks for, from
# the case directory, and records anything else in "unexpected", which fails
# the case. git reports the tip of main; skopeo serves each registry's tag list,
# the digest of each per-platform image and the indexes under the last number;
# docker records each call instead of pushing, and fails if "push-fails" is set.
mkdir "${work}/bin"
cat > "${work}/bin/git" <<'EOF'
#!/usr/bin/env bash
if [ "$*" != "ls-remote --exit-code origin refs/heads/main" ]; then
  echo "git $*" >> "${CASE_DIR}/unexpected"
  exit 2
fi
if [ ! -f "${CASE_DIR}/tip" ]; then
  echo "fatal: unable to access origin" >&2
  exit 128
fi
printf '%s\trefs/heads/main\n' "$(cat "${CASE_DIR}/tip")"
EOF
cat > "${work}/bin/skopeo" <<'EOF'
#!/usr/bin/env bash
ghcr=docker://ghcr.io/openvoxproject/openvoxdb
args="$*"
case "${args}" in
  "list-tags ${ghcr}") file=tags-ghcr.json ;;
  "list-tags docker://docker.io/voxpupuli/openvoxdb") file=tags-hub.json ;;
  "inspect --format {{.Digest}} ${ghcr}:8-${SHA}-"*) file=digest-${args##*-"${SHA}"-} ;;
  "inspect --raw ${ghcr}:8.18.1-"*) file=index-${args##*:} ;;
  *) file= ;;
esac
if ! [[ "${file}" =~ ^(tags-(ghcr|hub)\.json|digest-(ubuntu|alpine)-(arm64|amd64)|index-8\.18\.1-[0-9]+(-alpine)?)$ ]]; then
  echo "skopeo ${args}" >> "${CASE_DIR}/unexpected"
  exit 2
fi
if [ ! -f "${CASE_DIR}/${file}" ]; then
  case "${file}" in
    tags-*) echo "skopeo: list failed" >&2 ;;
    *) echo "skopeo: manifest unknown" >&2 ;;
  esac
  exit 1
fi
cat "${CASE_DIR}/${file}"
EOF
cat > "${work}/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "${CASE_DIR}/docker.log"
if [ -f "${CASE_DIR}/push-fails" ]; then
  echo "docker: push failed" >&2
  exit 1
fi
EOF
chmod +x "${work}/bin/git" "${work}/bin/skopeo" "${work}/bin/docker"

# The two docker calls a publish must make: each pushes the build-numbered,
# version and major tags of one OS to both registries, annotated with the
# commit, from that OS's two per-platform images.
expected_calls() {
  local sequence=$1 os suffix ghcr=ghcr.io/openvoxproject/openvoxdb hub=docker.io/voxpupuli/openvoxdb
  for os in ubuntu alpine; do
    suffix=
    [ "${os}" = alpine ] && suffix=-alpine
    echo "buildx imagetools create --annotation index:org.opencontainers.image.revision=${sha}" \
      "-t ${ghcr}:${version}-${sequence}${suffix} -t ${ghcr}:${version}${suffix} -t ${ghcr}:${release}${suffix}" \
      "-t ${hub}:${version}-${sequence}${suffix} -t ${hub}:${version}${suffix} -t ${hub}:${release}${suffix}" \
      "${ghcr}:${release}-${sha}-${os}-arm64 ${ghcr}:${release}-${sha}-${os}-amd64"
  done
}

# write_index FILE OS KIND: write an index for OS's two platforms. KIND "same"
# holds this build's images, "other" a different build's, and "partial" this
# build's amd64 image with a different arm64 one, as after rebuilding one
# platform. "absent" writes nothing.
write_index() {
  local file=$1 os=$2 arm64 amd64
  case $3 in
    same) arm64=$(digest "${os}-arm64") amd64=$(digest "${os}-amd64") ;;
    other) arm64=$(digest "${os}-arm64" other) amd64=$(digest "${os}-amd64" other) ;;
    partial) arm64=$(digest "${os}-arm64" other) amd64=$(digest "${os}-amd64") ;;
    absent) return ;;
  esac
  jq -cn --arg a "${arm64}" --arg b "${amd64}" '{manifests: [{digest: $a}, {digest: $b}]}' > "${file}"
}

# run_case NAME EXPECT GHCR_TAGS HUB_TAGS SEQUENCE [MESSAGE] [OPTION...]
#   EXPECT is "publish" or "refuse". GHCR_TAGS and HUB_TAGS are each registry's
#   tag list, or FAIL for one that can't be listed. SEQUENCE is the build number
#   a publish must use. MESSAGE is text the output must contain. OPTIONs:
#     index=UBUNTU/ALPINE  the indexes under 8.18.1-<last> and
#                          8.18.1-<last>-alpine, each same, other, partial or
#                          absent (see write_index); both absent by default
#     missing=OS-PLATFORM  that per-platform image can't be read
#     tip=other            main has moved on to another commit
#     tip=unreachable      the tip of main can't be read
#     push-fails           the first push fails, so only the Ubuntu call is made
run_case() {
  local name=$1 expect=$2 ghcr_tags=$3 hub_tags=$4 sequence=$5 message=${6:-}
  shift $(($# < 6 ? $# : 6))
  local dir rc=0 out last option platform want_calls
  dir=$(mktemp -d "${work}/case.XXXXXX")
  [ "${ghcr_tags}" = FAIL ] || printf '%s' "${ghcr_tags}" > "${dir}/tags-ghcr.json"
  [ "${hub_tags}" = FAIL ] || printf '%s' "${hub_tags}" > "${dir}/tags-hub.json"
  echo "${sha}" > "${dir}/tip"
  for platform in ubuntu-arm64 ubuntu-amd64 alpine-arm64 alpine-amd64; do
    digest "${platform}" > "${dir}/digest-${platform}"
  done
  last=$(jq -rn --argjson g "${ghcr_tags/#FAIL/null}" --argjson h "${hub_tags/#FAIL/null}" \
    '[($g, $h) | .Tags? // [] | .[] | select(test("^8\\.18\\.1-[0-9]+$")) | ltrimstr("8.18.1-") | tonumber] | max // empty')
  for option in "$@"; do
    case "${option}" in
      index=*/*)
        write_index "${dir}/index-${version}-${last}" ubuntu "$(cut -d/ -f1 <<< "${option#index=}")"
        write_index "${dir}/index-${version}-${last}-alpine" alpine "$(cut -d/ -f2 <<< "${option#index=}")"
        ;;
      missing=*) rm "${dir}/digest-${option#missing=}" ;;
      tip=other) echo 89abcdef0123456789abcdef0123456789abcdef > "${dir}/tip" ;;
      tip=unreachable) rm "${dir}/tip" ;;
      push-fails) touch "${dir}/push-fails" ;;
      *) echo "run_case: unknown option ${option}" >&2; exit 2 ;;
    esac
  done
  sed -e "s|\${{ matrix.db_version }}|${version}|g" \
    -e "s|\${{ matrix.release }}|${release}|g" \
    -e "s|\${{ github.sha }}|${sha}|g" \
    "${work}/step.template" > "${dir}/step.sh"
  # shellcheck disable=SC2016 # a literal GitHub Actions expression
  if grep -q '\${{' "${dir}/step.sh"; then
    # shellcheck disable=SC2016 # a literal GitHub Actions expression
    echo "FAIL ${name}: unsubstituted expression: $(grep -o '\${{[^}]*}}' "${dir}/step.sh" | head -1)"
    failures=$((failures + 1))
    return
  fi
  : > "${dir}/summary"
  out=$(cd "${root}" && CASE_DIR="${dir}" SHA="${sha}" GITHUB_STEP_SUMMARY="${dir}/summary" \
    PATH="${work}/bin:${PATH}" bash -e "${dir}/step.sh" 2>&1) || rc=$?

  if [ -f "${dir}/unexpected" ]; then
    echo "FAIL ${name}: unexpected calls: $(cat "${dir}/unexpected")"
  elif [ "${expect}" = publish ]; then
    if [ "${rc}" -ne 0 ]; then
      echo "FAIL ${name}: exit ${rc}, want 0: ${out}"
    elif [ "$(cat "${dir}/docker.log" 2> /dev/null)" != "$(expected_calls "${sequence}")" ]; then
      echo "FAIL ${name}: docker calls differ from the expected tag set:"
      diff <(expected_calls "${sequence}") "${dir}/docker.log" || true
    elif ! grep -qF "Published ${version}-${sequence} and ${version}-${sequence}-alpine from ${sha}" "${dir}/summary"; then
      echo "FAIL ${name}: job summary lacks the published tags: $(cat "${dir}/summary")"
    else
      echo "ok   ${name}"
      return
    fi
  else
    # A refusal pushes nothing, except a push that fails, which must be the
    # only one.
    want_calls=
    [ -f "${dir}/push-fails" ] && want_calls=$(expected_calls "${sequence}" | head -1)
    if [ "${rc}" -eq 0 ]; then
      echo "FAIL ${name}: exit 0, want a refusal: ${out}"
    elif [ "$(cat "${dir}/docker.log" 2> /dev/null)" != "${want_calls}" ]; then
      echo "FAIL ${name}: docker calls differ from the expected ones:"
      diff <(echo "${want_calls}") <(cat "${dir}/docker.log" 2> /dev/null) || true
    elif [ -s "${dir}/summary" ]; then
      echo "FAIL ${name}: job summary written despite refusing: $(cat "${dir}/summary")"
    elif [ -n "${message}" ] && ! grep -qF -- "${message}" <<< "${out}"; then
      echo "FAIL ${name}: output lacks '${message}': ${out}"
    else
      echo "ok   ${name}"
      return
    fi
  fi
  failures=$((failures + 1))
}

empty='{"Tags":[]}'
both='{"Tags":["8.18.1-2","8.18.1-2-alpine"]}'

run_case "empty registries start at 0" publish "${empty}" "${empty}" 0
run_case "a new build takes the next number" publish \
  '{"Tags":["8.18.1","8.18.1-main","8.18.1-1","8.18.1-1-alpine"]}' '{"Tags":["8.18.1-1"]}' 2 "" index=other/other
run_case "the highest number in either registry counts" publish \
  '{"Tags":["8.18.1-1"]}' '{"Tags":["8.18.1-3"]}' 4 "" index=other/other
run_case "numbers compare numerically, and other versions and tags are ignored" publish \
  '{"Tags":["8.18.1-9","8.18.1-10","8.18.1-v1.2.3","8.18.10-20","8x18y1-30","18.18.1-40","8.18.1-11-alpine"]}' \
  "${empty}" 11 "" index=other/other
run_case "a re-run of the same images reuses their number" publish "${both}" "${empty}" 2 "" index=same/same
run_case "a re-run completes a number only half published" publish \
  '{"Tags":["8.18.1-2"]}' "${empty}" 2 "" index=same/absent
run_case "a last index that can't be read takes the next number" publish \
  '{"Tags":["8.18.1-2"]}' "${empty}" 3
run_case "a rebuilt Ubuntu platform takes the next number" publish "${both}" "${empty}" 3 "" index=partial/same
run_case "a rebuilt Alpine platform takes the next number" publish "${both}" "${empty}" 3 "" index=same/partial
run_case "a listed Alpine index that can't be read takes the next number" publish \
  '{"Tags":["8.18.1-2"]}' '{"Tags":["8.18.1-2-alpine"]}' 3 "" index=same/absent
run_case "a ghcr.io listing that fails stops the publish" refuse FAIL "${empty}" 0 "skopeo: list failed"
run_case "a Docker Hub listing that fails stops the publish" refuse "${empty}" FAIL 0 "skopeo: list failed"
run_case "a listing without .Tags stops the publish, not read as empty" refuse \
  '{"Repository":"ghcr.io/openvoxproject/openvoxdb"}' "${empty}" 0 "Cannot iterate over null"
run_case "a release with a missing per-platform image is not published" refuse "${empty}" "${empty}" 0 \
  "ghcr.io/openvoxproject/openvoxdb:${release}-${sha}-alpine-arm64 is missing" missing=alpine-arm64
run_case "a commit that is no longer the tip of main stops the publish" refuse "${both}" "${empty}" 0 \
  "${sha} is no longer the tip of main" index=same/same tip=other
run_case "a tip of main that can't be read stops the publish" refuse "${empty}" "${empty}" 0 \
  "unable to access origin" tip=unreachable
run_case "a failed push stops the rest of the publish" refuse "${empty}" "${empty}" 0 "docker: push failed" push-fails

exit $((failures > 0))
