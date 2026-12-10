#!/usr/bin/env bash
# Build the two rootfs OCI images of the Loki lab, one per machine, as two
# tags of one package:
#   ${ROOTFS_REPO}:${ROOTFS_VERSION}-cplane   Dockerfile.cplane (the hidden k3s node)
#   ${ROOTFS_REPO}:${ROOTFS_VERSION}-dev      Dockerfile.dev (the learner's workstation)
#
#   ROOTFS_REPO     default: ghcr.io/lpmi-13/loki-lab-rootfs
#   ROOTFS_VERSION  vN, default: v1
#   PUSH_IMAGE      set to 1 to docker push both images after building both
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${repo_root}"

rootfs_repo="${ROOTFS_REPO:-ghcr.io/lpmi-13/loki-lab-rootfs}"
rootfs_version="${ROOTFS_VERSION:-v1}"
push_image="${PUSH_IMAGE:-0}"

[[ "${rootfs_version}" =~ ^v[1-9][0-9]*$ ]] || {
  echo "ROOTFS_VERSION must look like vN, got ${rootfs_version}" >&2
  exit 1
}

images=()
for machine in cplane dev; do
  image="${rootfs_repo}:${rootfs_version}-${machine}"
  echo "Building ${image} ..."
  docker build \
    --platform linux/amd64 \
    -f "playground/iximiuz/Dockerfile.${machine}" \
    -t "${image}" \
    "${repo_root}"
  images+=("${image}")
done

if [[ "${push_image}" != "0" ]]; then
  for image in "${images[@]}"; do
    echo "Pushing ${image} ..."
    docker push "${image}"
  done
fi

echo "Done: ${images[*]}"
