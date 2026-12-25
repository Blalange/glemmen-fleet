# Custom Dockerfiles

This directory holds Dockerfiles for images that the cluster builds itself
instead of pulling from an upstream registry.

| Path | Upstream source | Build context | Builder |
|---|---|---|---|
| `raidian/Dockerfile` | Debian 12 + pinned Broadcom/Dell/hwraid packages | `dockerfiles/raidian` | `scripts/raidian/build-image.sh` |

Rules:

- Keep the Dockerfile identical to the upstream file for the pinned tag. If a
  local change is unavoidable, document it here and in the image README.
- The build context is documented per image. Most of these Dockerfiles expect
  a source checkout, not this repository root.
- Do not put secrets, registry credentials or generated artifacts here.
- Record the upstream tag/commit and the builder so the image can be rebuilt.

## RAIDian

`raidian/Dockerfile` builds a Debian 12 RAID-management toolbox with MegaCLI,
PERCCLI, StorCLI, `mdadm`, `smartctl`, `nvme-cli` and related disk utilities.
It is published to GHCR as `ghcr.io/blalange/raidian`.
`scripts/raidian/build-image.sh` builds `linux/amd64` from this directory and
pushes the image.

The vendor packages are downloaded during the build and checked against pinned
SHA-256 sums in the Dockerfile. When upgrading a tool, update the URL, version
and checksum together. See [`raidian/README.md`](raidian/README.md) for the tool
versions, usage examples and the rebuild procedure.
