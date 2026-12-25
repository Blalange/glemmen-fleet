# Glemmen Fleet

This repository contains the configuration for 2ITA's small Kubernetes cluster. The files in this repository define what runs on the cluster and how it runs.

Everyone is welcome to propose changes and experiment with the cluster. To add or modify something, fork this repository, make the changes in your fork and open a pull request when you are done. We will review the changes and merge them into the main repository.

## Domains and networking

All ingress services using one of these domains are automatically available on the internet over HTTPS:

- `*.glem.blatrix.eu`
- `*.thisisaveryshortdomain.asso.eu.org`
- `*.shrail.eu.org`
- `*.glem.men`

## Infrastructure

The cluster consists of eight physical Talos Linux nodes: `glemmen60`, `glemmen80`, `glemmen250` and `glemmen130`–`glemmen180`. They run Talos Linux `v1.14.5` with Kubernetes `v1.37.2`.

`glemmen130`, `glemmen150`, `glemmen160`, `glemmen170` and `glemmen180` are control-plane nodes running etcd. `glemmen60`, `glemmen80` and `glemmen250` are workers.

### Hardware

The 1xx nodes are Dell PowerEdge R250 servers:

- Intel Xeon E-2314 CPU at 2.80 GHz
- 32 GB DDR4 RAM
- Disks:
  - `glemmen130`: 2 × 2 TB + 1 TB
  - `glemmen150`, `glemmen160`, `glemmen170`: 2 × 2 TB
  - `glemmen180`: 1 × 2 TB

`glemmen80` is a Dell PowerEdge R630:

- Intel Xeon E5-1650 v3 at 3.50 GHz
- 192 GB DDR4 RAM
- 2 × 1 TB HDD in RAID1 (system disk) + 1 TB HDD

`glemmen250` is a desktop machine used as the GPU worker:

- Intel Core i9-11900K at 3.50 GHz
- 12 GB DDR4 RAM
- 250 GB Kingston SA2000M8250G NVMe (system disk)
- 2 × NVIDIA GeForce GTX 1660 SUPER (Turing TU116, 6 GB each)

`glemmen60` is a Dell PowerEdge R515:

- 2 × AMD Opteron 4386
- 110 GB RAM
- 599 GB system disk + 6 × 2 TB data disks

The Dell iDRACs are scraped over Redfish by `idrac-exporter`
(`flux/monitoring/idrac-exporter/`). The `BMC` and `BMC overview` dashboards in
Grafana show per-server health, power, temperature, fans and disks.

### GPUs

`glemmen250` is the only GPU node. Talos provides the NVIDIA open kernel modules
and userspace libraries through the
`nvidia-open-gpu-kernel-modules-production` and
`nvidia-container-toolkit-production` system extensions in
`talos/schematic-gpu.yaml`; all other nodes use the base
`talos/schematic.yaml` without NVIDIA. The node config loads `nvidia`, `nvidia_uvm`,
`nvidia_drm` and `nvidia_modeset` and gives the node the stable label
`glem.men/gpu=true`.

The NVIDIA GPU Operator (`flux/infrastructure/gpu-operator/`) runs with its
driver container disabled, reuses the cluster's Node Feature Discovery, and
installs the container toolkit under `/var/lib/nvidia`. It exposes both GPUs as
`nvidia.com/gpu` through CDI/NRI, so CUDA pods do not need a
`runtimeClassName`; request a GPU with a `nvidia.com/gpu` limit. The operator's
DCGM exporter is scraped by Prometheus. The driver and toolkit extension
versions are tied to the Talos release: rebuild the schematic and roll the
installer image whenever `TALOS_VERSION` changes.

### Networking

The 1xx nodes have two onboard 1 Gbit/s NICs. glemmen130/150/160 add a four-port card and use a six-member `bond0`; glemmen170/180 use a two-member `bond0`. The bond carries the server VLAN (`192.168.6.0/24`) and `bond0.1` carries the legacy VLAN 1 PXE/Default interface used by PXE. `glemmen80` uses its 10G `enp4s0f0`; `glemmen250` has a single 1 Gbit/s `enp6s0` link at `192.168.6.250`. The switch ports carry the server VLAN untagged and VLAN 1 tagged. The server VLAN uses MTU 9000; Calico is configured for 8980-byte pod veths (20 bytes reserved for IPIP), while the legacy `bond0.1` PXE/Default-VLAN interface stays at 1500. `glemmen60` has a single 1 Gbit/s link. All nodes have static addresses in `192.168.6.0/24`. See `network/cisco-nexus-3048tp/` for the switch and cabling.

- **Kubernetes API**: `192.168.6.98` (Talos Layer2 VIP, advertised by the control-plane nodes).
- **Ingress**: `192.168.6.99` (MetalLB L2 pool `.96`–`.97` plus `.99`; `.98` is reserved for the Talos API VIP). The UniFi router forwards ports 80 and 443 to this address. Traefik runs as a DaemonSet on every 1xx node and `glemmen80`, and MetalLB speakers are restricted to the same nodes and server-VLAN interfaces. The Service uses `externalTrafficPolicy: Local`, so the VIP only lands on a node with a Traefik pod. Traefik terminates TLS with cert-manager wildcard certificates. `192.168.6.96` is the Windows VM VIP and `192.168.6.97` is the qBittorrent torrent VIP (TCP/UDP 61775). Services that need additional ports on the same IP can use MetalLB with `metallb.io/loadBalancerIPs: 192.168.6.99`.
- **PXE/network boot**: a proxyDHCP/TFTP chainloader on the control-plane nodes and a Talos asset server at `http://192.168.6.99:8080` boot BIOS/UEFI machines from the current Talos kernel/initramfs on both the server VLAN (`192.168.6.0/24`) and the UDM Default VLAN (`192.168.50.0/24`). Known nodes boot their installed Talos system (including NVMe disks that the firmware cannot boot directly) or maintenance mode; unknown machines get a fallback menu offering netboot.xyz or a generic Talos maintenance-mode boot. See `flux/infrastructure/pxe/`.
- **Netbird** runs on every node as a Talos system extension, so the nodes remain reachable over the mesh network (`*.blalange.intra`). Kubernetes traffic uses the LAN addresses.
- **Network mesh tests**: `network-mesh-probe` runs a pod-network DaemonSet on every node, so the tests traverse the Calico pod-CIDR routes. Every 60 seconds each probe sends 10 ICMP echo requests to every other probe pod; every 30 minutes it runs a 3-second iperf3 TCP test with sixteen parallel streams in each direction. Tests are phase-shifted so only one node runs a throughput cycle at a time. Prometheus scrapes the results and the **Network Mesh** Grafana dashboard shows ping RTT, packet loss, upload/download throughput and capacity-relative utilization as source/destination tables. There are alerts for mesh loss/RTT, Calico/MetalLB scrape failures, NIC and switch-port drops, and blackbox API/ingress/DNS probes. See `flux/monitoring/network-mesh/` for configuration and metrics.
- **Traffic analysis**: ntopng runs on `glemmen80` and serves <https://ntopng.glem.men>. It captures the UDM Pro WAN mirror (port 9 to port 7, wired to `eno1`) and the USW Pro 24 PoE uplink mirror (port 1 to port 3, wired to `eno2`). The UDM does not officially expose port mirroring for gateway consoles; the override is applied through the controller API and verified after firmware upgrades. See `flux/apps/ntopng/` and `network/unifi/`.
- **Server network and accessories**: the Cisco Nexus 3048TP-1GE is installed at `192.168.4.2` and is replacing the Zyxel GS1920-24; the USW Pro 24 PoE remains uplinked to UDM Pro port 1 and is not connected to the Nexus. Ports 1–20 are iDRAC/IMM access ports on VLAN 4 (`192.168.4.0/24`); ports 21–45 are server trunks on VLAN 3 (`192.168.6.0/24`, native) with VLAN 1 (PXE) tagged. glemmen130/150/160 use 6 × 1G LACP bundles, glemmen170/180 use 2 × 1G LACP bundles, and glemmen250/60 use single links. SFP1 goes to glemmen80, SFP2 is reserved for glemmen70, SFP3 uplinks to UDM Pro port 10, and SFP4 is unused and shut down. The UDM provides the gateway and DHCP at `192.168.4.1` and `192.168.6.1`, and the APC has a DHCP reservation at `192.168.4.3`. The target configuration, port map and migration order are documented in `network/cisco-nexus-3048tp/`; the old Zyxel configuration remains in `network/zyxel-gs1920-24/` for rollback.
- Nodes are managed with `talosctl` (see `talos/`), not over SSH.

### Storage

> **Ceph storage is live.** Rook Ceph provides `fast-rbd`/`fast-fs` on the
> CMR disks of glemmen60/130/150/160/170/180, `tempbulk` (EC 4+2) on the same
> CMR OSDs, and `nvme-rbd`/`nvme-fs` on the raw NVMe partitions of
> glemmen130/150/160/170/180/250, plus the `fast` RGW object store. The media
> library, Thanos blocks, Loki logs and YugabyteDB data live on Ceph;
> SeaweedFS has been removed. `tempbulk` is temporary: `bulk-rbd`/`bulk-fs`
> and the bulk RGW pools are deferred until `glemmen80` receives its
> 24 × 12 TB disks and external SAS HBA. The Ceph dashboard is at
> <https://ceph.glem.men>. See `flux/infrastructure/rook-ceph/README.md`.

The CMR disks are dedicated whole-disk Ceph OSDs. The remaining data disks are
unmounted:

| Node | System disk | Data storage                                                                  |
| ---- | ----------- | ----------------------------------------------------------------------------- |
| 130  | NVMe        | sda+sdb: CMR Ceph OSDs (`cmr`); NVMe: raw Ceph OSD (`nvme`); sdc: SMR, unused |
| 150  | NVMe        | sda: CMR Ceph OSD; NVMe: raw Ceph OSD (`nvme`); sdb: SMR, unused              |
| 160  | nvme0n1     | sda: CMR Ceph OSD; NVMe: raw Ceph OSD (`nvme`); sdb: SMR, unused              |
| 170  | nvme0n1     | sda: CMR Ceph OSD; NVMe: raw Ceph OSD (`nvme`); sdb: SMR, unused              |
| 180  | nvme0n1     | sda: CMR Ceph OSD; NVMe: raw Ceph OSD (`nvme`)                                |
| 250  | 250 GB NVMe | 100 GiB EPHEMERAL + 140 GiB raw Ceph OSD (`nvme`)                             |
| 80   | sda         | sdb/sdc: unmounted                                                            |
| 60   | sda         | sdb–sdg: 6 × 2 TB CMR Ceph OSDs (`cmr`)                                       |

On `glemmen130` and `glemmen150` the 500 GB NVMe OSD partition has no `maxSize`
and fills the space left after the 100 GiB `EPHEMERAL` volume; the other nodes
keep 140 GiB NVMe OSD partitions.

Ceph volume snapshots and off-cluster backups are not configured. The media
library is re-downloadable, but the Calibre catalogue and Calibre-Web
configuration are not. Thanos and Loki protect their data with RF2 in the same
cluster, but there is no off-site copy yet.

Prometheus only retains the most recent metrics locally (15 GiB, see `retentionSize`). The Thanos side in `flux/monitoring/thanos/` uploads blocks to the `thanos` bucket in the Ceph RGW object store (`rook-ceph`), compacts and downsamples them, and exposes the history through a dedicated Grafana data source.

The media stack uses a 12 TiB CephFS `ReadWriteMany` volume, `media-data-ceph`, mounted at `/data` by Jellyfin, Sonarr, Radarr, qBittorrent, Calibre-Web and Shelfmark, and at `/media` by ytdl-sub. The claim is still provisioned on the `fast-fs` class (`cephfs-fast`, RF2 on the CMR OSDs), but the CephFS directory layout points at the temporary EC 4+2 `tempbulk` pool (`cephfs-tempbulk`), so new files (including books) land on EC; existing files keep their pool until the transcoder moves them. Existing files below the 1 MiB transcoder floor stay on the replicated pool; new files follow the directory layout even when they are small. The migration copied the qBittorrent downloads and the existing Hærry Pot movie; the rest of the media library was re-imported from `/data/downloads` by Radarr and Sonarr as hardlinks, so it is present under `/data/media` without duplicating Ceph data. The claim was grown from 2.3 TiB for the ytdl-sub NRK archive and later media growth; the original library is still about 2.0 TiB. The book pipeline uses `/data/books/calibre` (Calibre-Web library) and `/data/books/ingest` (Shelfmark downloads) on the same claim. The 12 TiB request is a logical quota that counts files in either pool, so the pool holding the data needs the physical space; see the staging runbook in `flux/apps/media/README.md`.

Ceph RGW is exposed in-cluster at `rook-ceph-rgw-fast.rook-ceph.svc.cluster.local:80`. The `thanos` and `loki` buckets and their users are managed by Rook; the access keys are copied into the hand-created `thanos-objstore-config` and `loki-s3` Secrets in `monitoring`, not stored in Git.

SFTPGo provides a Web UI at <https://sftpgo.glem.men>, WebDAV at <https://dav.glem.men> and SFTP on `192.168.6.99:22022` (`sftp.glem.men:22022`). Per-user homes live on a 100 GiB `ReadWriteMany` CephFS volume, `sftpgo-homes-ceph`, on the CMR `fast-fs` tier; the SQLite database and SSH host keys live on a small `nvme-rbd` volume. Authentication uses an in-cluster Authentik LDAP outpost: users are auto-created on first login with a private home directory under `/data/homes/<username>`. The `ldapservice` bind password and outpost token live in the hand-created `sftpgo-authentik` Secret in `sftpgo`; the local WebAdmin break-glass password and HTTPD signing passphrase live in `sftpgo-admin`. See [`flux/apps/sftpgo/README.md`](flux/apps/sftpgo/README.md).

### Virtualization

KubeVirt v1.10.0 and the Containerized Data Importer v1.66.1 run in the
`kubevirt` and `cdi` namespaces (`flux/infrastructure/kubevirt/`). CDI imports
install media into Ceph RBD volumes, using the `nvme-rbd` tier for both the
images and its scratch space. Live migration is enabled on the KubeVirt CR and
VM disks are on shared Ceph storage.

KubeVirt marks the nodes as schedulable
(`kubectl get nodes -l kubevirt.io/schedulable=true`). `winsrv01` currently
runs on `glemmen60` with KVM acceleration; it is not pinned to a node. Its
Service uses `externalTrafficPolicy: Cluster`, so the VM can run on any
KubeVirt-schedulable node while MetalLB announces the VIP on the server-VLAN nodes.
A node with virtualization disabled in the BIOS is marked unschedulable unless
emulation is enabled. `winsrv01` uses Hyper-V reenlightenment, so KubeVirt
currently reports it as not live-migratable without a TSC frequency; it
restarts on another schedulable node if evicted.

`winsrv01` in the `virtualization` namespace is a Windows Server 2025 Standard
Evaluation (Desktop Experience) VM: 2 vCPU, 8 GiB RAM, a 64 GiB `nvme-rbd`
virtio disk, UEFI, and a virtio network interface. It runs AD DS (forest
`ad.glemmen.internal`, NetBIOS `GLEMMEN`), DNS, IIS FTP, OpenSSH Server and
SQL Server 2025 Enterprise Developer (development/testing only). All services
are on the MetalLB VIP `192.168.6.96`: RDP `3389`, SSH `22`, SQL `1433`, DNS
`53` UDP/TCP, and FTP `21` plus passive `50000-50009`. The DNS server is
authoritative for the internal zone `simon.no`, whose apex points to
`192.168.6.96`; it does not change public DNS. The AD users are
`GLEMMEN\simon` (Domain Admin, RDP, SSH) and `GLEMMEN\ftpuser` (FTP only). The
VM is behind masquerade NAT, so LAN clients can use the exposed ports and the
`simon.no` zone but cannot join the AD domain without a direct LAN interface.

The evaluation is valid for 180 days and can be activated with a
retail/volume key later. The unattended answer file and the AD/SQL bootstrap
passwords live only in the hand-created `winsrv01-sysprep` Secret, not in Git.
See [`flux/apps/windows-vm/README.md`](flux/apps/windows-vm/README.md) for
credentials, provisioning phases, console/reinstall and rotation procedures,
and
[`flux/infrastructure/kubevirt/README.md`](flux/infrastructure/kubevirt/README.md)
for the KubeVirt/CDI configuration.

### Databases

NetBox uses its own PostgreSQL instance in the `netbox` namespace (see `flux/apps/netbox/`). Grafana uses a three-node YugabyteDB (YSQL) cluster in the `yugabyte` namespace (`flux/infrastructure/yugabyte/`) with replication factor 3. The cluster is managed by the official `yugabytedb/yugabyte` Helm chart (three YB-Master and three YB-TServer pods), not the earlier hand-written StatefulSet. Clients connect to `yb-tservers.yugabyte.svc.cluster.local:5433`; the database is not exposed outside the cluster. The media apps use SQLite on Ceph `nvme-rbd` volumes: the Servarr apps cannot parse YB's `server_version` string, Jellyfin has no supported PostgreSQL backend, and Seerr's TypeORM migrations do not complete reliably on YSQL. Calibre-Web keeps its users and settings on `nvme-rbd` too, but the Calibre catalogue (`metadata.db`) lives with the books on the CephFS media volume and runs with WAL disabled. ARTEX uses a dedicated PostgreSQL 18.6 instance in the `artex` namespace on `nvme-rbd`; its schema needs GiST/inet and JSONB[] indexes that YSQL does not implement. LLM provider keys are configured in the ARTEX UI and stored encrypted in that database, not in Git. Bitmagnet also uses a dedicated PostgreSQL 18.6 instance in the `bitmagnet` namespace on `nvme-rbd` for its re-crawlable DHT metadata index; its migrations need PostgreSQL index features and the queue trigger that YSQL does not support. PentAGI uses its own PostgreSQL 16.3 + pgvector database in the `pentagi` namespace on `nvme-rbd` because its migrations need the `vector` and `pg_trgm` extensions; LLM and embedding provider keys are loaded from the optional `pentagi-llm` Secret rather than stored in Git or the UI database.

Passwords are stored in Kubernetes Secrets, not in Git: `netbox-secrets` in `netbox` for NetBox, `yugabyte-auth` in `yugabyte` (superuser and `grafana` role passwords) plus `grafana-db` in `monitoring` for Grafana, `artex-db` (PostgreSQL password) plus `artex-secrets` (matching password and runner token for the ARTEX Helm chart) in `artex` for ARTEX. Bitmagnet keeps its database password in `bitmagnet-db`, the Authentik outpost token in `bitmagnet-authentik-outpost`, and an optional personal TMDB API key in `bitmagnet-tmdb` in the `bitmagnet` namespace. PentAGI keeps its database password in `pentagi-db`, cookie/JWT signing salt in `pentagi-auth`, scraper Basic Auth in `pentagi-scraper`, DinD TLS material in `pentagi-dind-tls`, local admin credentials after the first-login password change in `pentagi-admin`, and optional LLM/embedding keys in `pentagi-llm` in the `pentagi` namespace. See `flux/infrastructure/yugabyte/README.md` for setup and administration, `flux/apps/artex/README.md` for ARTEX, `flux/apps/bitmagnet/README.md` for Bitmagnet and `flux/apps/pentagi/README.md` for PentAGI.

## Repository layout

- `inventory/` — the NetBox inventory data and device-type images. The collector, sync job and language server live in the separate [netbox-inventory-toolkit](https://github.com/Blalange/netbox-inventory-toolkit) repository. See [`inventory/README.md`](inventory/README.md) for the inventory model, source mapping, collector usage and sync instructions. The inventory ConfigMaps are generated by the separate Flux Kustomization `flux/clusters/glemmen/apps/netbox-inventory.yaml`.
- `flux/` — Flux v2 configuration. `scripts/flux/setup.py` bootstraps Flux against this repository, and `scripts/flux/manage.py` shows status and suspends/resumes reconciliation. Application manifests live under `flux/apps/`, infrastructure under `flux/infrastructure/`, monitoring under `flux/monitoring/` and ingress under `flux/ingress/`.
- `talos/` — Talos machine configuration: `schematic.yaml` (base Image Factory extensions), `schematic-gpu.yaml` (GPU extensions for `TALOS_GPU_NODES`), `nodes/` (per-node documents), `patches/` and a runbook in `talos/README.md`. Generated configurations and secrets live in `talos/generated/` (not committed).
- `scripts/` — operational and generation scripts: `scripts/talos/` (gen-iso, setup-images, gen-config, gen-pxe, manage), `scripts/flux/` (setup, manage), `scripts/download-tools.py` (pinned `talosctl`/`kubectl`/`flux`/`pv-migrate` into `scripts/bin/`), `scripts/check-updates.py` (Talos/Kubernetes/Flux/Helm/image updates), `scripts/redfish.py` (parallel multi-server Redfish power/fan control), plus `network-test.py` and `update-grafana-dashboards.py`.
- `dockerfiles/` — custom Dockerfiles for images the cluster builds itself. Each image has its own subdirectory; the build context and builder are documented in `dockerfiles/README.md`.
- `network/` — network hardware documentation and switch backups.

## GitOps and configuration

Flux is the source of truth for the cluster. Changes are made in Git and reconciled by Flux. The inventory has two layers:

- `inventory/generated/` is written by `netbox-inventory-toolkit collect` from UniFi, Talos, Redfish, IPMI and SNMP. Do not edit it by hand.
- `inventory/manual/` is maintained by hand and owns models, rack layout, physical servers, accessories, manual cables, VIPs, ownership and contacts.

The `netbox-sync` CronJob merges both layers, with manual values winning, enriches device and module types from the public NetBox Device Type Library at runtime, and reconciles the result into NetBox. Every taggable object created by the job carries the `gitops` tag and its provenance source tags (`manual`, `unifi`, `talos`, `redfish`, `ipmi`, `snmp`, `dtl`); pruning only removes tagged objects and never touches objects created manually in NetBox. Owner groups and owners are not taggable and are never pruned; contacts and contact assignments are tagged and pruned like other inventory objects.

The collector and sync are separate processes:

- The collector runs locally (from the pinned toolkit revision) with access to whichever sources are configured, and commits the generated inventory.
- The sync runs in Kubernetes with the committed inventory, device images, a NetBox API token and an optional DTL definition/image cache on the media volume.

## History

The cluster was migrated from K3s (Ubuntu 24.04, Rancher + Fleet) to Talos Linux + Flux in October 2026. The migration plan and background are documented in the pull request and commit history; the old configuration (`fleet.yaml` files) has been removed.
