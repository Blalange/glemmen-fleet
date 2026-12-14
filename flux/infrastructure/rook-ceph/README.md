# Rook Ceph

Rook Ceph provides the cluster's block (RBD), shared filesystem (CephFS) and
S3-compatible object storage (RGW). It is the only storage system in the
cluster.

## Current state

- Ceph is healthy. The only `HEALTH_WARN` items are the expected Tentacle
  warnings about `aes` CephX keys for the CSI clients; Rook uses `aes` because
  the Talos kernel is older than 7.0.
- The Ceph dashboard is at <https://ceph.glem.men>. The admin password is in
  `rook-ceph/rook-ceph-dashboard-password`.
- The CSI plugin image is pinned to cephcsi v3.17.1 by digest. v3.18.x is a
  Rocky Linux 10 build and crashes on the x86-64-v2 CPU in glemmen60
  (rook/rook#18607).
- All application and monitoring volumes are on Ceph: volunteer keys, media
  application config volumes, the qBittorrent downloads and the Hærry Pot
  movie, Minecraft Radar, Frigate config/recordings, WebODM database/media,
  Energisjappa data/PostgreSQL, NetBox PostgreSQL/media, and all monitoring
  volumes. Radarr/Sonarr re-import the media library from the downloads as
  hardlinks, so the downloads and the media directory share the same data.
- NetBox media was copied to CephFS and NetBox now uses `netbox-media-ceph` and
  `netbox-postgres-ceph`; the old claims have been removed.
- Prometheus and Alertmanager were copied with a single PV-rebind pass, so their
  TSDB and notification state were preserved. Thanos compactor/storegateway
  caches and Loki's local WAL/cache were recreated empty on `fast-rbd`; their
  durable data lives in the `thanos` and `loki` buckets in the fast RGW.
- YugabyteDB runs on `nvme-rbd`.
- Eighteen OSDs are up and in: six CMR on glemmen60, two CMR on glemmen130,
  one CMR each on glemmen150/160/170/180, and one raw NVMe partition each on
  glemmen130/150/160/170/180/250.
- The cluster is rebalancing after the last OSD additions. `ceph -s` shows
  `active+remapped`/`backfilling` PGs until recovery finishes.

## Storage classes

| StorageClass | Type | Backing | Protection |
|---|---|---|---|
| `fast-rbd` | RBD | CMR OSDs on glemmen60/130/150/160/170/180 | RF2, `failureDomain: host`, `min_size: 1` |
| `fast-fs` | CephFS | same CMR OSDs, data pool `cephfs-fast` | RF2, `failureDomain: osd` |
| `tempbulk` | CephFS | same CMR OSDs, data pool `cephfs-tempbulk` | EC 4+2 (`k=4`, `m=2`), `failureDomain: osd` |
| `nvme-rbd` | RBD | raw NVMe partitions on glemmen130/150/160/170/180/250 | RF2, `failureDomain: host`, `min_size: 1` |
| `nvme-fs` | CephFS | same NVMe OSDs, data pool `cephfs-nvme` | RF2, `failureDomain: host` |
| `ceph-bucket` | RGW/OBC | fast RGW buckets | RF2 on the CMR OSDs |

- CephFS metadata pool `cephfs-metadata` is on the NVMe OSDs, RF2 with
  `failureDomain: host`. Metadata pools are per-filesystem, so all data pools
  in `cephfs` share it; only file data lands on the CMR tier.
- `tempbulk` is EC 4+2 rather than RF2: it uses 1.5x raw space for file data
  instead of 2x. Rook sets `allow_ec_overwrites` automatically. EC also writes
  full stripes, so small or write-heavy files normally belong on `fast-fs`.
  The media library is the deliberate exception: its whole tree uses
  `cephfs-tempbulk`, and only existing files below the transcoder's 1 MiB
  floor remain on `fast-fs`. `tempbulk` is a temporary CMR tier; the glemmen80 24x12TB disks
  will get a separate `bulk` class later.
- With `failureDomain: osd`, EC 4+2 tolerates any two OSD failures but not
  necessarily a whole glemmen60 failure: glemmen60 holds six of the twelve
  CMR OSDs, so one host failure can take out more than two chunks of a PG.
  `failureDomain: host` would survive that, but would leave the six glemmen60
  OSDs underused because the other five CMR hosts have one OSD each.
- Rook schedules three mons and two mgrs; OSDs are explicitly selected, never
  `useAllDevices`.
- The toolbox is enabled:
  `kubectl -n rook-ceph exec -it deploy/rook-ceph-tools -- ceph status`.

## PG sizing

The `cephfs-fast` data pool and the fast RGW data pool use `pg_num_min` floors
of 64 and 128 PGs respectively. The PG autoscaler still owns the actual
`pg_num`/`pgp_num`; the floors keep the placement granular enough without
forcing thousands of PGs onto mostly empty pools. The 64-PG floor replaced 512
after the media migration emptied `cephfs-fast`: 512 PGs were appropriate at
8.3 TiB (~16 GiB/PG), but the pool now holds about 222 GiB, so 64 PGs are ample
(~3.5 GiB/PG). Ceph 20 supports PG merging. Lowering `pg_num_min` alone was not
enough here: the autoscaler computed `pg_num_final=64` but kept
`would_adjust=false` because the shared `default~cmr` shadow root was already
over its `mon_target_pg_per_osd` budget from the fixed 128-PG EC
`cephfs-tempbulk` pool. The autoscaler's own 64-PG recommendation was applied
once with `ceph osd pool set cephfs-fast pg_num 64`, which lowered `pgp_num` and
scheduled the merges; the autoscaler remains the owner afterwards. Do not adjust
`pg_num`/`pgp_num` directly for routine resizing: Rook re-applies pool
parameters on every reconcile and would fight the autoscaler.

`cephfs-tempbulk` is the exception: it is fixed at 128 PGs with
`pg_num`, `pgp_num`, `pg_num_min` and `pg_num_max` all set to 128. Each EC PG
uses six chunks, so 128 PGs adds about 64 PGs per CMR OSD and keeps the total
well under `mon_max_pg_per_osd=250`. The pool is deliberately fixed rather than
autoscaled because it is the temporary capacity tier and its size is known.
Rook creates an EC pool with one PG, which is why the fixed `pg_num`/`pgp_num`
are in the CR: `pg_num_min=128` cannot be applied until `pg_num` is at least
128. Set all four together.

## NVMe layout

Every control-plane node and glemmen250 keeps a 100 GiB `EPHEMERAL` partition
and exposes the remaining space as the `r-nvme-osd` raw partition. On
glemmen130 and glemmen150 (500 GB NVMe) the partition has no `maxSize` and
grows to fill the rest of the disk; the smaller NVMe disks on glemmen160,
glemmen170, glemmen180 and glemmen250 are capped at 140 GiB. The partition is
created by Talos `VolumeConfig`/`RawVolumeConfig`; the matching
`/dev/disk/by-partlabel/r-nvme-osd` device is added explicitly to the
CephCluster.

Growing an existing `r-nvme-osd` partition does not necessarily grow the
BlueStore block device. After the Talos apply, check `ceph osd df`; restart a
single OSD to make it re-read the device, and if it still reports the old size,
use `ceph-bluestore-tool bluefs-bdev-expand --path /var/lib/ceph/osd/ceph-<id>`
with that OSD stopped. Do one OSD at a time so the pool stays available.

## `tempbulk` and the glemmen80 tier

`tempbulk` is defined on the existing CMR OSDs as an EC 4+2 data pool in the
`cephfs` filesystem. It is the temporary target for the media library
migration; see `flux/apps/media/README.md` for the file-by-file transcoder
runbook and the capacity math. Creating it did not require glemmen80.

glemmen80 has not received the 24 × 12 TB disks or the external SAS HBA yet.
When they are installed:

- Add the 24 disks as `deviceClass: bulk`.
- Add the `bulk-rbd` erasure-coded RBD pool (8+2, `failureDomain: osd`) and
  expose `bulk-rbd` with `pool: bulk-rbd-metadata`, `dataPool: bulk-rbd`.
- Add a separate EC 8+2 data pool `bulk` on the new disks to the existing
  `cephfs` filesystem and expose it as `bulk-fs`. The CMR EC pool stays
  `tempbulk`; it is intentionally not called `bulk` so the two tiers do not
  collide. Drain `tempbulk` back to `cephfs-fast` or remove it once the media
  library has moved to the glemmen80 tier.
- Set `min_size: "9"` and `allow_ec_overwrites: "true"` on the EC 8+2 data
  pools.

Until then the media library migrates to the CMR `cephfs-tempbulk` pool and
Frigate recordings stay on `fast-rbd`.

## Ceph RGW

The fast RGW (`rook-ceph-rgw-fast`) runs on the CMR tier and is exposed over
HTTPS at <https://s3.glem.men> via Traefik (path-style S3 access). Its metadata
and data pools are replicated RF2 on `deviceClass: cmr`, with
`preservePoolsOnDelete` set. Thanos, Loki, Plus, and Browsertrix use the
`thanos`, `loki`, `plus-media`, and `btrix` buckets through this store.

Buckets are created once through the S3 API with the owning user's
credentials (`radosgw-admin bucket create` no longer exists in Tentacle), and
are not recreated by Flux.

The RGW is intended to move to the bulk EC 8+2 pools on glemmen80 later. The
bucket names and clients do not need to change for that move.

## Unused data disks

These disks are unmounted and not part of Ceph:

| Node | Disks |
|---|---|
| glemmen80 | sdb, sdc 1 TB |
| glemmen130 | sdc 1 TB SMR |
| glemmen150 | sdb 2 TB SMR |
| glemmen160 | sdb 2 TB SMR |
| glemmen170 | sdb 2 TB SMR |

They still contain old data and have not been wiped. Wipe a disk before adding
it to the CephCluster.

## Useful checks

```sh
kubectl -n rook-ceph get cephcluster
kubectl -n rook-ceph get pods
kubectl -n rook-ceph exec -it deploy/rook-ceph-tools -- ceph status
kubectl -n rook-ceph exec -it deploy/rook-ceph-tools -- ceph osd tree
kubectl -n rook-ceph exec -it deploy/rook-ceph-tools -- ceph df detail
kubectl -n rook-ceph exec -it deploy/rook-ceph-tools -- ceph fs status
kubectl -n rook-ceph get cephfilesystem cephfs
kubectl -n rook-ceph get cephobjectstore fast cephobjectstoreuser
kubectl get storageclass fast-rbd fast-fs tempbulk nvme-rbd nvme-fs ceph-bucket
```

## Next steps

1. Migrate the media library from `cephfs-fast` to `cephfs-tempbulk` with the
   transcoder runbook in `flux/apps/media/README.md`. The transcoder rewrites
   one file at a time, so it needs only per-file scratch space and frees raw
   capacity as it goes.
2. Add the glemmen80 24 × 12 TB disks and the `bulk-rbd` EC 8+2 pool; move the
   RGW to the new bulk tier.
3. Decide whether the unmounted CMR/SMR disks are reused for Ceph or retired,
   and wipe them before reuse.
