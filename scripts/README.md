# Scripts

All operational scripts live here. Configuration, machine patches and generated
state stay in `talos/` and `flux/`; downloaded CLI tools live in `scripts/bin/`
(gitignored).

## Tools

```sh
./scripts/download-tools.py                 # talosctl + kubectl + flux + pv-migrate
./scripts/download-tools.py talosctl        # one tool
./scripts/download-tools.py pv-migrate      # PVC migration helper
./scripts/download-tools.py flux --force    # re-download
./scripts/download-tools.py --check         # report only, exit 1 if stale
./scripts/download-tools.py --platform linux/arm64       # cross-platform fetch
./scripts/download-tools.py --os darwin --arch arm64     # same, split form
```

Versions come from `talos/settings.env` (`TALOS_VERSION`,
`KUBERNETES_VERSION`) and the built-in Flux and pv-migrate defaults. They can be
overridden with `TALOS_VERSION`, `KUBECTL_VERSION`, `FLUX_VERSION` and
`PV_MIGRATE_VERSION`. The other scripts never download tools; if one is
missing they print the command above.

By default the script targets the host operating system and CPU architecture
(`linux`, `darwin`, `windows` or `freebsd` on `amd64`, `arm64`, `arm`, etc.)
and adds a `.exe` suffix on Windows. `--platform OS/ARCH` (or `--os`/`--arch`,
or `DOWNLOAD_TOOLS_PLATFORM`/`DOWNLOAD_TOOLS_OS`/`DOWNLOAD_TOOLS_ARCH`/`GOOS`/
`GOARCH`) fetches a different platform into `scripts/bin/<os>_<arch>/` instead
of overwriting the host binaries. Existing binaries are version-compared
against the pins: host binaries are executed (`talosctl version --client`,
`kubectl version --client`, `flux version --client`, `pv-migrate
--version`) and updated when the version differs, while foreign-platform
binaries — which cannot be executed locally — are compared via
`scripts/bin/.tool-versions.json`. `--force` re-downloads unconditionally;
`--check` (alias `--dry-run`) only reports and exits `1` when a tool is
missing, outdated or its version cannot be determined. `--check --json`
emits a machine-readable status summary.

## PersistentVolumeClaims

`pv-migrate` copies the contents of one PVC into another. It is useful for
moving a volume to a different StorageClass or, as with the Prometheus volume,
for shrinking a volume: Kubernetes cannot reduce a bound PVC in place, so the
destination PVC is created at the smaller size and `--ignore-sizes` allows the
copy when the old claim is larger.

Stop the workload using the PVC first and create the destination PVC (same
namespace, smaller size). Then run:

```sh
./scripts/bin/pv-migrate \
  --source-namespace monitoring --source old-pvc \
  --dest-namespace monitoring --dest new-pvc \
  --ignore-sizes
```

For a long copy, use `--detach`; the job continues in the cluster:

```sh
./scripts/bin/pv-migrate ... --detach --id my-migration
./scripts/bin/pv-migrate status my-migration --follow
./scripts/bin/pv-migrate cleanup my-migration
```

The source and destination PVCs must not be mounted by other pods. Copying a
subdirectory is possible with `--source-path` and `--dest-path`; for example,
to copy only `/tasks` from an old claim into `/tasks` on a new claim (ARTEX's
sandbox-volume migration):

```sh
./scripts/bin/pv-migrate \
  --source-namespace artex --source artex-data-ceph --source-path /tasks \
  --dest-namespace artex --dest artex-sandbox-ceph --dest-path / \
  --no-compress --strategies mount --id artex-tasks-migrate
```

Keep the old claim until the workload has started successfully on the new one.
The Ceph StorageClasses use `reclaimPolicy: Retain`, so deleting the old PVC and
PV does not delete the backing RBD image or CephFS subvolume. Remove the
leftover PV (and, if desired, the underlying image/subvolume) when it is no
longer needed for rollback.

## CephFS

`mount-cephfs.py` mounts the cluster's CephFS on the local machine. It reads
the monitor endpoints, FSID and `rook-csi-cephfs-node` key from the live
cluster, so the host must reach the server VLAN (`192.168.6.0/24`) and have the
Ceph client tools installed (`ceph` on Arch; `ceph-common` plus `ceph-fuse` on
Debian/Ubuntu/Fedora).

The kernel client (`mount.ceph`) requires root and has the best performance.
The userspace client (`ceph-fuse`) runs as a normal user; it needs `/dev/fuse`
and `fuse3`. The script selects `ceph-fuse` automatically when it is not run
as root, or when `--fuse` is passed.

```sh
# kernel client (root)
sudo ./scripts/mount-cephfs.py /mnt/cephfs
sudo ./scripts/mount-cephfs.py --pvc media-data-ceph -n media /mnt/media

# userspace client (normal user; --fuse is optional)
./scripts/mount-cephfs.py --pvc media-data-ceph ~/media
./scripts/mount-cephfs.py --fuse --read-only --subdir /volumes ~/ceph

./scripts/mount-cephfs.py --status /mnt/cephfs
sudo ./scripts/mount-cephfs.py --unmount /mnt/cephfs
./scripts/mount-cephfs.py --unmount ~/media
./scripts/mount-cephfs.py --print /mnt/cephfs     # show the command; no mount
```

`--pvc` resolves the claim's PV and mounts its CephFS `subvolumePath`
directly, so `/mnt/media` is the same tree Jellyfin sees at `/data`. The
default namespace is `media`. Use `--kubeconfig`/`--kubectl` to override the
defaults from `talos/generated/kubeconfig` and `scripts/bin/kubectl`, and
repeat `-o` for extra mount options. The CSI key is written to a mode-600
temporary file and deleted after the mount.

## Talos

```sh
./scripts/talos/gen-iso.py [--download]      # base + GPU Image Factory schematics and ISO URLs
./scripts/talos/setup-images.py [--print]    # per-node maintenance-mode ISOs (base/GPU by TALOS_GPU_NODES)
./scripts/talos/gen-config.py                # secrets + machine configs + talosconfig
./scripts/talos/gen-pxe.py                   # render the PXE iPXE boot script
./scripts/talos/manage.py update <node>      # apply regenerated config to a running node
./scripts/talos/manage.py debug --node <node>  # temporary privileged debug pod
./scripts/talos/manage.py <command>          # other day-2 operations
```

`manage.py debug` supports presets, custom images, `--rm`/`--it`/`--detach`,
PVC and host-path mounts, and more; see `talos/README.md` for details.

`gen-config.py`, `gen-iso.py`, `gen-pxe.py`, `setup-images.py` and
`check-network-config.py` need PyYAML (`python3 -m pip install pyyaml`).

## Flux

```sh
export GITHUB_TOKEN=github_pat_...
./scripts/flux/setup.py                      # bootstrap Flux
./scripts/flux/manage.py status              # status / sync / suspend / resume / logs ...
```

Both use `talos/generated/kubeconfig` by default; override with `KUBECONFIG`.

## Networking

```sh
./scripts/check-network-config.py            # validate pools, MTU, MetalLB, BGP, route map
./scripts/rollout-pod-mtu.py                 # dry-run: list controllers with pod-network pods
./scripts/rollout-pod-mtu.py --apply         # recreate them so Calico assigns 8980-byte veths
./scripts/rollout-pod-mtu.py --verify        # inspect host-side veth MTUs via the route agent
```

`check-network-config.py` reads the live cluster plus the repository and exits
non-zero if a node lacks a matching Calico pool, the route-agent map, MTU 9000,
a safe MetalLB pool/L2 advertisement, or if BGP/kube-proxy drift from the
intended configuration. `rollout-pod-mtu.py` is dry-run by default and skips
hostNetwork pods; use it after changing the Calico MTU, then run `--verify`.

## NetBox

The NetBox inventory data and usage notes live in
[`inventory/`](../inventory/README.md). The collector, sync, language server
and VS Code extension live in the separate
[netbox-inventory-toolkit](https://github.com/Blalange/netbox-inventory-toolkit)
repository and are pinned to `0.3.2` here.

```sh
# validate collector settings and inventory/profile coverage
uvx --python 3.13 --from "netbox-inventory-toolkit[all]==0.3.2" \
  netbox-inventory-toolkit config check --inventory inventory

# collect live sources into inventory/generated
uvx --python 3.13 --from "netbox-inventory-toolkit[all]==0.3.2" \
  netbox-inventory-toolkit collect --inventory inventory

# suggest manual entries from the inventory and live endpoints
uvx --python 3.13 --from "netbox-inventory-toolkit[all]==0.3.2" \
  netbox-inventory-toolkit discover --inventory inventory --scan-inventory

# validate the merged inventory
uvx --python 3.13 --from "netbox-inventory-toolkit[all]==0.3.2" \
  netbox-inventory-toolkit sync --inventory inventory --check --no-dtl
```

Source credentials, SNMP communities, Redfish/IPMI accounts, UniFi controllers
and Talos clusters live in `inventory/settings.yml`. The collector polls SNMP
v2c network devices for interfaces, VLANs and LLDP/FDB diagnostics, and BMCs
without Redfish (iDRAC 6, IBM IMM) with `ipmitool`; install it locally if needed.

The sync enriches device and module types from the Apache-2.0 NetBox Device
Type Library (`--dtl`, enabled by default). Definitions and elevation images
are fetched at runtime and cached outside Git; manual inventory values and
components always win. The CronJob enables this with `DTL_ENABLED=true` and
caches under the NetBox media volume.

## Redfish

`scripts/redfish.py` sends one command to many server BMCs in parallel. It
works with Dell iDRACs and other Redfish implementations.

```sh
# one server, several servers, or everything in inventory/manual/devices
./scripts/redfish.py --host 192.168.4.130 --username root --password '...' status
./scripts/redfish.py --hosts 192.168.4.130,192.168.4.150 \
  --username root --password '...' power restart
./scripts/redfish.py --all --username root --password '...' fan min-speed 30

# names are only for output; the address may also include a scheme/port
./scripts/redfish.py --host glemmen130=192.168.4.130 --username root \
  --password '...' fan show
```

Commands:

```text
status                              power state, health, model and fan floor
power on|off|force-off|restart|reset|cycle
fan show
fan min-speed <0-100|default>       "Minimum Fan Speed in PWM (% of Max)"
fan profile <profile>               default, maximum-performance, minimum-power, sound-cap
identify [on|off|blink|status]
```

`fan min-speed` writes the iDRAC attribute
`ThermalSettings.1.MinimumFanSpeed`; `default` writes Dell's `255` sentinel and
removes the PWM floor. The script reads the value back and reports a failure if
the iDRAC does not accept it. `off` is a graceful shutdown, `force-off` is
immediate, and `reset` is a hard reset; `restart` is a graceful restart.

Credentials can also come from `REDFISH_USER` / `REDFISH_PASS` (or
`IDRAC_USER` / `IDRAC_PASS`). TLS verification is off by default because iDRACs
use self-signed certificates; use `--verify` or `--ca-cert PATH` to enable it.
Use `--jobs N` to limit parallelism (`8` by default) and `--timeout SECONDS`
for slow BMCs.

The script needs `requests`, and `--all` additionally needs PyYAML:

```sh
uv run --with requests --with pyyaml python scripts/redfish.py --help
```

## Updates

```sh
./scripts/check-updates.py                  # Talos, Kubernetes, Flux, Helm, images
./scripts/check-updates.py --no-images      # skip registry lookups
./scripts/check-updates.py --json           # machine-readable output
./scripts/check-updates.py --fail-on-updates
```

The checker compares `TALOS_VERSION` and `KUBERNETES_VERSION` from
`talos/settings.env`, reads HelmRelease/OCIRepository versions from the Flux
manifests, and scans YAML for container image tags. `GITHUB_TOKEN` is optional
but avoids GitHub API rate limits. Tuppr's `TalosUpgrade` and
`KubernetesUpgrade` versions are generated from the same settings file via
Kustomize replacements.
