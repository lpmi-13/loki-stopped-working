#!/bin/bash
# trim-airgap-images.sh <in.tar> <out.tar> <image name regex>
#
# Copy the k3s airgap tarball (an OCI layout that containerd exported) with
# only the images whose name matches the regex. k3s imports every tarball in
# its images directory before it starts the kubelet, and the cluster runs 3 of
# the 8 images in the base image's tarball: the rest belong to the components
# that /etc/rancher/k3s/config.yaml disables.
set -euo pipefail

in=$1 out=$2 re=$3
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
tar -xf "$in" -C "$dir"

jq --arg re "$re" '.manifests |= map(select(.annotations["io.containerd.image.name"] | test($re)))' \
  "$dir/index.json" > "$dir/index.json.new"
# manifest.json names the same images without the docker.io/ prefix.
jq --arg re "$re" 'map(select("docker.io/" + .RepoTags[0] | test($re)))' \
  "$dir/manifest.json" > "$dir/manifest.json.new"
mv "$dir/index.json.new" "$dir/index.json"
mv "$dir/manifest.json.new" "$dir/manifest.json"

# Keep every blob that the kept images reach and the tarball holds. The export
# left out the blobs of other platforms.
: > "$dir/keep"
walk() { # walk <media type> <digest>
  local f="$dir/blobs/sha256/${2#sha256:}"
  [ -f "$f" ] || return 0
  grep -qx "${2#sha256:}" "$dir/keep" && return 0
  echo "${2#sha256:}" >> "$dir/keep"
  case "$1" in
    *manifest.list*|*image.index*) jq -r '.manifests[] | .mediaType + " " + .digest' "$f" ;;
    *manifest*) jq -r '"config " + .config.digest, (.layers[] | "layer " + .digest)' "$f" ;;
    *) return 0 ;;
  esac | while read -r mt dg; do walk "$mt" "$dg"; done
}
jq -r '.manifests[] | .mediaType + " " + .digest' "$dir/index.json" \
  | while read -r mt dg; do walk "$mt" "$dg"; done

# Every file that manifest.json points at must be kept.
jq -r '.[] | .Config, .Layers[]' "$dir/manifest.json" | while read -r p; do
  grep -qx "${p#blobs/sha256/}" "$dir/keep" || { echo "manifest.json needs $p" >&2; exit 1; }
done

(cd "$dir" && sed 's#^#blobs/sha256/#' keep \
  | tar -cf "$out" oci-layout index.json manifest.json --no-recursion blobs blobs/sha256 -T -)
echo "kept $(jq '.manifests | length' "$dir/index.json") images, $(wc -l < "$dir/keep") blobs:" \
  "$(du -h "$in" | cut -f1) -> $(du -h "$out" | cut -f1)"
