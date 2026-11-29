#!/bin/bash
#
# Publish one build of an OpenVoxDB release under a build number. For the
# Ubuntu and the Alpine images, push the <db_version>-<n> tag and move the
# <db_version> and <release> tags, in ghcr.io and on Docker Hub. The manifest
# job of the Build and Publish workflow runs this on main only, in a checkout
# of this repository.
#
# Usage: publish_manifest.sh RELEASE DB_VERSION REVISION
#
#   RELEASE     OpenVoxDB major release, e.g. 8, which is also the major tag
#   DB_VERSION  OpenVoxDB version, e.g. 8.18.1
#   REVISION    the commit the images were built from
#
# The build number is one more than the highest <db_version>-<n> tag in either
# registry, starting at 0. If the indexes under that highest number already
# hold exactly this build's images, this run is repeating a publish of the same
# images, perhaps one that stopped part-way, so it reuses the number instead.
# A rebuild of any of the images, or a manual dispatch, produces new images,
# and so a new number: a tag is never moved to different content.
#
# Only the newest commit on main publishes. A re-run of an older commit's
# workflow refuses, rather than give its images a newer number than the
# images already published from later commits.
#
# The per-platform images, <release>-<revision>-<os>-<platform>, must already
# be in ghcr.io: the script reads all four before it pushes anything, so a
# release publishes in full or not at all.

set -euo pipefail

usage="usage: $0 RELEASE DB_VERSION REVISION"
release=${1:?$usage}
version=${2:?$usage}
revision=${3:?$usage}

ghcr=ghcr.io/openvoxproject/openvoxdb
hub=docker.io/voxpupuli/openvoxdb

tip=$(git ls-remote --exit-code origin refs/heads/main | cut -f1)
if [ "$tip" != "$revision" ]; then
  echo "::error::$revision is no longer the tip of main ($tip); refusing to publish its images over newer ones. Run the workflow on main to publish the tip instead."
  exit 1
fi

# The digest of each per-platform image, in digest_<os>_<platform>. The
# workflow runs this even when another release's build failed, so an image that
# can't be read stops this release's publish here.
for os in ubuntu alpine; do
  for platform in arm64 amd64; do
    source="$ghcr:$release-$revision-$os-$platform"
    if ! digest=$(skopeo inspect --format '{{.Digest}}' "docker://$source"); then
      echo "::error::$source is missing; refusing to publish $version. Fix the failed build, then use Re-run failed jobs to publish it."
      exit 1
    fi
    printf -v "digest_${os}_${platform}" %s "$digest"
  done
done

# Take the highest number in either registry, so a push that reached only one
# of them is not numbered again. A tag list that can't be read, or has no .Tags,
# fails here rather than restarting the numbering at 0.
ghcr_tags=$(skopeo list-tags "docker://$ghcr")
hub_tags=$(skopeo list-tags "docker://$hub")
# Read both lists as one input (-s): jq's exit status reflects only its last
# input, so a bad first list would otherwise go unnoticed.
last=$(jq -rs --arg prefix "$version-" \
  '.[].Tags[] | select(startswith($prefix)) | ltrimstr($prefix) | select(test("^[0-9]+$"))' \
  <<< "$ghcr_tags $hub_tags" | sort -n | tail -1)

# listed TAG: whether either registry has TAG.
listed() {
  jq -es --arg tag "$1" 'any(.[].Tags[]; . == $tag)' <<< "$ghcr_tags $hub_tags" > /dev/null
}

# holds_build OS SUFFIX: whether the ghcr.io index <db_version>-<last>SUFFIX
# holds exactly this build's two OS images. An index that can't be read
# doesn't.
holds_build() {
  local arm64="digest_$1_arm64" amd64="digest_$1_amd64" index
  index=$(skopeo inspect --raw "docker://$ghcr:$version-$last$2") || return 1
  jq -e --arg arm64 "${!arm64}" --arg amd64 "${!amd64}" \
    '[.manifests[]?.digest] | sort == ([$arm64, $amd64] | sort)' <<< "$index" > /dev/null
}

# Reuse the last number only if publishing under it again moves neither of its
# tags to different content: the Ubuntu index already holds this build's
# Ubuntu images, and the Alpine index holds its Alpine images or was never
# pushed (a publish that stopped between the two).
if [ -z "$last" ]; then
  sequence=0
elif holds_build ubuntu "" && { ! listed "$version-$last-alpine" || holds_build alpine -alpine; }; then
  sequence=$last
else
  sequence=$((last + 1))
fi
build_tag="$version-$sequence"

# publish OS SUFFIX: tag one multi-architecture index for OS in both registries,
# recording the commit it was built from.
publish() {
  local os=$1 suffix=$2
  docker buildx imagetools create \
    --annotation "index:org.opencontainers.image.revision=$revision" \
    -t "$ghcr:$build_tag$suffix" -t "$ghcr:$version$suffix" -t "$ghcr:$release$suffix" \
    -t "$hub:$build_tag$suffix" -t "$hub:$version$suffix" -t "$hub:$release$suffix" \
    "$ghcr:$release-$revision-$os-arm64" "$ghcr:$release-$revision-$os-amd64"
}

publish ubuntu ""
publish alpine -alpine

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  echo "Published $build_tag and $build_tag-alpine from $revision" >> "$GITHUB_STEP_SUMMARY"
fi
