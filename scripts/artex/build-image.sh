#!/usr/bin/env bash
# Build and push the ARTEX image from the pinned upstream release.
#
# The upstream Dockerfile builds the Go binary with the embedded Next.js UI
# and installs the scanner toolchain. The cluster pulls an image built here
# from unmodified upstream source; no local patches are applied. Upstream also
# publishes prebuilt GHCR images since v0.7.1, but this repository keeps its
# own pinned build.
#
# The Dockerfile is vendored in dockerfiles/artex/Dockerfile; the build context
# remains the cloned upstream checkout because the Dockerfile copies web/,
# go.mod, start.sh and skills/ from it.
#
# Usage:
#   ./scripts/artex/build-image.sh
#   ARTEX_VERSION=v0.7.2 IMAGE=ghcr.io/blalange/artex:v0.7.2 \
#     ./scripts/artex/build-image.sh
#
# Requires Docker with buildx and a logged-in push account:
#   docker login ghcr.io
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/../.." && pwd)"

ARTEX_VERSION="${ARTEX_VERSION:-v0.7.2}"
IMAGE="${IMAGE:-ghcr.io/blalange/artex:${ARTEX_VERSION}}"
ARTEX_REPO="${ARTEX_REPO:-https://github.com/BaaRai/ARTEX.git}"
DOCKERFILE="${DOCKERFILE:-${repo_root}/dockerfiles/artex/Dockerfile}"
PLATFORM="${PLATFORM:-linux/amd64}"

if [[ ! -f "${DOCKERFILE}" ]]; then
  echo "Dockerfile not found: ${DOCKERFILE}" >&2
  exit 1
fi

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

git clone --quiet --depth 1 --branch "${ARTEX_VERSION}" "${ARTEX_REPO}" "${tmp}"
commit="$(git -C "${tmp}" rev-parse --short HEAD)"
revision="$(git -C "${tmp}" rev-parse HEAD)"

echo "Building ARTEX ${ARTEX_VERSION} (${commit}) -> ${IMAGE} (${PLATFORM})"
echo "Dockerfile: ${DOCKERFILE}"

docker buildx build \
  --platform "${PLATFORM}" \
  --file "${DOCKERFILE}" \
  --build-arg "ARTEX_VERSION=${ARTEX_VERSION}" \
  --build-arg "ARTEX_REVISION=${revision}" \
  --tag "${IMAGE}" \
  --push \
  "${tmp}"

echo "Pushed ${IMAGE}"
