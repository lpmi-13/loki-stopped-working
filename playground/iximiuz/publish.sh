#!/usr/bin/env bash
# Publish / refresh the Loki lab. Three pieces:
#   1. the two rootfs OCI images     (docker build + push, see build-rootfs-image.sh)
#   2. the custom playground         (labctl playground update, or create)
#   3. the challenge content         (labctl content push of challenges/loki-stopped-working)
#
# The challenge names the playground (a kind: challenge can't carry custom
# drives inline), and the playground's manifest names one image per machine:
# <repo>:vN-cplane and <repo>:vN-dev, two tags of one package with the same N.
# This script bumps N for both and writes the new tags into manifest.yaml only
# after the images are pushed and the playground is updated.
#
#   publish.sh                  build, push, update the playground, push the content
#   publish.sh --create         the first publish: create the playground instead of
#                               updating it, and record its registered name in
#                               manifest.yaml and in the challenge's index.md
#   publish.sh --content-only   push the challenge content only
#
#   CHALLENGE_NAME  default: loki-stopped-working-73eaf26b
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
manifest="${repo_root}/playground/iximiuz/manifest.yaml"
content_dir="${repo_root}/challenges/loki-stopped-working"
index="${content_dir}/index.md"
challenge_name="${CHALLENGE_NAME:-loki-stopped-working-73eaf26b}"

die() { echo "$*" >&2; exit 1; }
usage="usage: $0 [--create | --content-only]"

mode=publish
[[ $# -le 1 ]] || die "$usage"
case "${1:-}" in
  "") ;;
  --create) mode=create ;;
  --content-only) mode=content ;;
  *) die "$usage" ;;
esac

# --- names --------------------------------------------------------------------

# The manifest's top-level name: the playground's registered name, or the plain
# name before the playground exists.
name_re='^(name:[[:space:]]*)([^[:space:]#]+)([[:space:]]*)$'
manifest_name() {
  local line names=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ $name_re ]]; then names+=("${BASH_REMATCH[2]}"); fi
  done < "$manifest"
  [[ ${#names[@]} -eq 1 ]] || die "Expected one top-level name in ${manifest}; found ${#names[@]}."
  echo "${names[0]}"
}

# set_manifest_name <file> <name>: rewrite the top-level name in a manifest.
set_manifest_name() {
  local file="$1" new="$2" tmp line done=0
  tmp="$(mktemp "${file}.XXXXXX")"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ $name_re ]]; then
      line="${BASH_REMATCH[1]}${new}${BASH_REMATCH[3]}"
      done=$((done + 1))
    fi
    printf '%s\n' "$line"
  done < "$file" > "$tmp"
  [[ $done -eq 1 ]] || { rm -f "$tmp"; die "Could not update the name in ${file}."; }
  chmod --reference="$file" "$tmp"
  mv "$tmp" "$file"
}

# playground.name in the frontmatter of the challenge's index.md.
pg_re='^playground:[[:space:]]*$'
pg_name_re='^([[:space:]]+name:[[:space:]]*)([^[:space:]#]+)([[:space:]]*)$'

# content_playground [new name]: print playground.name, or rewrite it.
content_playground() {
  local new="${1:-}" tmp line dashes=0 in_pg=0 found=""
  tmp="$(mktemp "${index}.XXXXXX")"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ -z "$found" && $dashes -lt 2 ]]; then
      if [[ "$line" == "---" ]]; then
        dashes=$((dashes + 1))
      elif [[ "$line" =~ $pg_re ]]; then
        in_pg=1
      elif [[ $in_pg -eq 1 && "$line" =~ $pg_name_re ]]; then
        found="${BASH_REMATCH[2]}"
        [[ -z "$new" ]] || line="${BASH_REMATCH[1]}${new}${BASH_REMATCH[3]}"
      elif [[ "$line" =~ ^[^[:space:]] ]]; then
        in_pg=0
      fi
    fi
    printf '%s\n' "$line"
  done < "$index" > "$tmp"
  if [[ -z "$found" ]]; then rm -f "$tmp"; die "Expected playground.name in ${index}."; fi
  if [[ -n "$new" ]]; then
    chmod --reference="$index" "$tmp"
    mv "$tmp" "$index"
  else
    rm -f "$tmp"
    echo "$found"
  fi
}

push_content() {
  local pg mn
  pg="$(content_playground)"
  mn="$(manifest_name)"
  [[ "$pg" == "$mn" ]] || die "index.md names playground ${pg}, but manifest.yaml names ${mn}."
  labctl content push challenge "${challenge_name}" --dir "${content_dir}" --force
}

command -v labctl >/dev/null || die "labctl is required"
labctl auth whoami >/dev/null 2>&1 || die "run: labctl auth login"

if [[ "$mode" == content ]]; then
  echo "== push challenge content =="
  push_content
  echo "Done: https://labs.iximiuz.com/challenges/${challenge_name}"
  exit 0
fi

# --- the two images ---------------------------------------------------------------

# Match the OCI drive sources, preserving their indentation when writing the
# next manifest. Require exactly two, one per machine, of one repo and one
# version, so a new drive can't silently select the wrong image.
source_re='^([[:space:]]*-[[:space:]]*source:[[:space:]]*oci://)([^[:space:]]+)([[:space:]]*)$'
image_re='^(ghcr\.io/[^:[:space:]]+):v(0|[1-9][0-9]*)-(cplane|dev)$'
repo="" version="" machines=""
count=0
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ "$line" =~ $source_re ]] || continue
  count=$((count + 1))
  image="${BASH_REMATCH[2]}"
  [[ "$image" =~ $image_re ]] || die "Expected a ghcr.io image tagged vN-cplane or vN-dev in ${manifest}; found ${image}."
  [[ -z "$repo" || "$repo" == "${BASH_REMATCH[1]}" ]] || die "The two images in ${manifest} are in different repositories."
  [[ -z "$version" || "$version" == "${BASH_REMATCH[2]}" ]] || die "The two images in ${manifest} have different versions."
  [[ " $machines " != *" ${BASH_REMATCH[3]} "* ]] || die "${manifest} has two ${BASH_REMATCH[3]} images."
  repo="${BASH_REMATCH[1]}"
  version="${BASH_REMATCH[2]}"
  machines="$machines ${BASH_REMATCH[3]}"
done < "$manifest"
[[ $count -eq 2 ]] || die "Expected two OCI drive sources (cplane and dev) in ${manifest}; found ${count}."

next_version=$((10#${version} + 1))
echo "Rootfs images: ${repo}:v${version}-{cplane,dev} -> ${repo}:v${next_version}-{cplane,dev}"

# Prepare the next manifest before publishing, but keep the current version
# on disk if the build, the push or the playground update fails.
next_manifest="$(mktemp --suffix=.yaml "${manifest}.next.XXXXXX")"
trap 'rm -f "$next_manifest"' EXIT
while IFS= read -r line || [[ -n "$line" ]]; do
  if [[ "$line" =~ $source_re ]]; then
    prefix="${BASH_REMATCH[1]}"
    suffix="${BASH_REMATCH[3]}"
    [[ "${BASH_REMATCH[2]}" =~ $image_re ]] || die "Manifest changed during publish."
    line="${prefix}${repo}:v${next_version}-${BASH_REMATCH[3]}${suffix}"
  fi
  printf '%s\n' "$line"
done < "$manifest" > "$next_manifest"
chmod --reference="$manifest" "$next_manifest"

playground_name="$(manifest_name)"

echo "== 1/3 build + push rootfs images =="
# Needs a ghcr token with write:packages scope:
#   docker login ghcr.io -u <user>   # paste a PAT with write:packages
ROOTFS_REPO="${repo}" ROOTFS_VERSION="v${next_version}" PUSH_IMAGE=1 \
  bash "${repo_root}/playground/iximiuz/build-rootfs-image.sh"

if [[ "$mode" == create ]]; then
  echo "== 2/3 create custom playground =="
  registered="$(labctl playground create "${playground_name}" --base flexbox -f "$next_manifest" -q | tail -n 1 | tr -d '[:space:]')"
  [[ "$registered" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "labctl playground create printed an unexpected name: '${registered}'."
  set_manifest_name "$next_manifest" "$registered"
  mv "$next_manifest" "$manifest"
  content_playground "$registered"
  playground_name="$registered"
else
  echo "== 2/3 update custom playground =="
  labctl playground update "${playground_name}" -f "$next_manifest"
  mv "$next_manifest" "$manifest"
fi

echo "== 3/3 push challenge content =="
push_content

echo "Done:"
echo "  images:     ${repo}:v${next_version}-cplane, ${repo}:v${next_version}-dev"
echo "  playground: https://labs.iximiuz.com/playgrounds/${playground_name}"
echo "  challenge:  https://labs.iximiuz.com/challenges/${challenge_name}"
