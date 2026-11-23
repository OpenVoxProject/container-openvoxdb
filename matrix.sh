#!/bin/bash

set -euo pipefail

mode=${1:-}
case "${mode}" in
  build | tag) ;;
  *)
    echo "usage: $0 build|tag" >&2
    exit 2
    ;;
esac

cleanup() {
  rm -f build_platforms.json build_versions.json
}
trap cleanup EXIT

yq -o=json build_platforms.yaml > build_platforms.json
yq -o=json build_versions.yaml > build_versions.json

# The floating latest tags follow exactly one release. Check in both modes so
# CI catches a mistake on the pull request, before anything is published. A
# latest that isn't true or false, such as a quoted "false" or YAML's no, would
# read as true in the workflows, so it is an error too.
if ! jq -e 'all(.include[]; .latest == null or (.latest | type) == "boolean")' build_versions.json > /dev/null; then
  echo "build_versions.yaml: latest must be true or false" >&2
  exit 1
fi
latest_count=$(jq '[.include[] | select(.latest == true)] | length' build_versions.json)
if [ "$latest_count" -ne 1 ]; then
  echo "build_versions.yaml: exactly one release must set latest: true (found $latest_count)" >&2
  exit 1
fi

case "${mode}" in
  build)
    jq -rc --slurp '{ include: [ .[1].include[] as $i | .[0].platforms[] as $p | $i + {"latest": ($i.latest // false), "platform": $p.platform, "runner": $p.runner, "os": $p.os} ] }' build_platforms.json build_versions.json
    ;;
  tag)
    jq -cr '.include |= map({ release: .release, db_version: .db_version, latest: (.latest // false) })' build_versions.json
    ;;
esac
