# Monero mining

`flux/apps/mining` runs a small, opportunistic Monero mining stack:

```text
XMRig DaemonSet (every node) --stratum--> p2pool Service:3333
                                             |
                                             +-- restricted RPC :18089 --> monerod (glemmen80)
                                             +-- ZMQ :18083 ------------/
```

- **XMRig** runs on every node as a DaemonSet. It connects to the single
  in-cluster P2Pool stratum endpoint; P2Pool ignores the XMRig wallet field.
- **P2Pool** is the payout node. It merge-mines the Monero main chain and pays
  shares directly to the wallet below. There is no pool wallet and no custody.
- **monerod** is a local pruned Monero node on the `nvme-rbd` Ceph tier.
  P2Pool needs a synced daemon with ZMQ publishing; using a public node would
  make the setup depend on an unreachable third party and trust its block
  templates. The pruned database was about 105 GiB in late 2026, so the PVC
  starts at 150 GiB and can be expanded in place later. The 500 GB NVMe disks
  on `glemmen130` and `glemmen150` are configured to expose the rest of the
  disk as Ceph OSDs, which gives the pool the headroom for this claim (the
  other nodes keep 140 GiB OSD partitions).

## Wallet

P2Pool pays to:

```text
486ip4Bz8HigxM8NycTJTuE3qRAHdmWCpWgwQPc3urNdbA4NANFRU24MnHHeZ4oa1cYX8AKMAkK1Liy9oYD7NK1XHUxnUcS
```

The address is public on P2Pool. Do not put a seed or view key in this
repository.

## CPU policy

The miner deliberately has **no CPU limit**:

- `requests.cpu: 10m` is the entire throttle. Kubernetes converts the request
  into a very low CFS weight, so under contention normal workloads get the CPU
  first. When the node is idle, XMRig can still use every core.
- XMRig runs with `--cpu-priority=0`, i.e. idle nice (19), as a second layer of
  deference.
- `priorityClassName: mining-low` (`value: -100`, `preemptionPolicy: Never`)
  makes the mining pods the first to be evicted or preempted when a node comes
  under memory or scheduling pressure. This does not change the CPU share; the
  10m request does that.

The 6 GiB memory limit covers the RandomX dataset (~2 GiB per NUMA node) plus
XMRig overhead. It is a memory cap only, not a CPU cap.

## Capacity order

The `nvme-rbd` pool currently has about 180 GiB available, and a 150 GiB RF2
volume consumes roughly 300 GiB of raw space. Roll out the updated Talos config
to `glemmen130` and `glemmen150` first so their `r-nvme-osd` partitions grow into
the rest of the 500 GB NVMe disks, then let the Ceph OSDs pick up the new space,
and only then reconcile the 150 GiB claim. Creating the claim first would take
the pool close to the `nearfull` threshold.

The Talos change is in `talos/nodes/glemmen130.yaml` and
`talos/nodes/glemmen150.yaml`: the OSD `RawVolumeConfig` has `grow: true` and no
`maxSize`, so the partition expands to fill the disk after the 100 GiB
`EPHEMERAL` volume. Regenerate the configs, then use `update` for these
already-installed nodes (`apply` is only for a node booted in maintenance mode):

```sh
./scripts/talos/gen-config.py
./scripts/talos/manage.py update glemmen130 --dry-run
./scripts/talos/manage.py update glemmen130
./scripts/talos/manage.py update glemmen150
```

The dry-run diff is the full machine config and includes secrets; do not paste
it into a ticket or chat. Update the control-plane nodes one at a time so etcd
keeps quorum.

If an OSD does not report the larger size afterwards, restart that OSD once so
BlueStore re-reads the device; do one OSD at a time.

## First start

1. The `monerod-data-ceph` PVC is provisioned (150 GiB, `nvme-rbd`, RF2).
2. `monerod` syncs the pruned chain. The first sync takes hours to a day; the
   pod is Ready as soon as the restricted RPC listens, not when the chain is
   fully synced. It runs with `--sync-pruned-blocks`, 64 out/in peers and
   eight block-preparation threads to shorten the initial sync.
3. `p2pool` waits for the RPC socket. While local monerod reports
   `busy_syncing`/`not synchronized`, P2Pool switches to the next configured
   host and mines against the public nodes (`node.monerodevs.org`,
   `node2.monerodevs.org`, `node.richfowler.net`).
4. XMRig connects to P2Pool and starts submitting shares immediately.
5. Once local monerod is synced, restart P2Pool to move back to the local node
   (it starts again with the first host in the list):

   ```sh
   kubectl -n mining rollout restart deploy/p2pool
   kubectl -n mining rollout status deploy/p2pool
   ```

   P2Pool cycles through hosts on failure but does not automatically return to
   a host that was busy at startup; the restart is deliberate. The sidechain
   cache is on the PVC, so the restart is quick.

Useful checks:

```sh
kubectl -n mining get pods -o wide
kubectl -n mining logs deploy/monerod -f
kubectl -n mining logs deploy/p2pool -f
kubectl -n mining logs ds/xmrig -f
```

monerod's `--log-level=0` keeps the log quiet during sync. Read the height and
sync state through the sidecar's json-exporter probe (the monerod image has
wget but no curl/jq):

```sh
kubectl -n mining exec deploy/monerod -c monerod -- \
  wget -qO- 'http://127.0.0.1:7979/probe?module=monerod&target=http://127.0.0.1:18089/json_rpc'
```

The output includes `monerod_height`, `monerod_target_height` and
`monerod_synchronized`.

## Using an existing Monero node

If the cluster later gets a dedicated monerod, delete `monerod.yaml` from the
Kustomization (and its PVC after keeping a backup if needed) and change the
P2Pool args:

```yaml
- --host
- <existing-monerod-service>
- --rpc-port
- "18089"
- --zmq-port
- "18083"
```

The node must expose the restricted RPC and a ZMQ publisher
(`--zmq-pub=tcp://0.0.0.0:18083`).

## Expanding the chain volume

`nvme-rbd` has `allowVolumeExpansion: true`. When the pruned chain approaches
150 GiB, raise `spec.resources.requests.storage` on `monerod-data-ceph`; Rook
expands the RBD image and the ext4 filesystem online. No pod recreation is
needed.

## Monitoring

Each pod has a small `json-exporter` sidecar that converts the local service
API to Prometheus metrics:

- XMRig's HTTP API is enabled on `127.0.0.1:8080` (`/1/summary`).
- P2Pool writes its JSON data API to an `emptyDir`; a BusyBox `httpd` sidecar
  serves `pool/stats` and `local/stratum` on localhost.
- monerod's restricted RPC (`get_info`) is queried on localhost.

The metrics are scraped by the `xmrig`, `monerod` and `p2pool` PodMonitors in
`flux/monitoring/resources/servicemonitors/mining.yaml`. The **Monero Mining**
dashboard is in the Grafana **Mining** folder. It shows hashrate, shares,
P2Pool stratum/sidechain stats, monerod sync and connections, pod restarts,
CPU/memory, the chain volume and the `nvme-rbd` pool usage.

## P2Pool chain

The default main chain is used (10-second sidechain blocks). For a small
hashrate, `--mini` (37888) or `--nano` (37890) gives more frequent, smaller
payouts. They are mutually exclusive; add one to the P2Pool args if desired.

## P2P connectivity

monerod's P2P port is published on the shared MetalLB VIP by the
`monerod-p2p` LoadBalancer Service (`192.168.6.99:18080`). Forward TCP 18080 to
`192.168.6.99` on the router to accept inbound Monero peers. The RPC and ZMQ
ports remain cluster-internal.

The P2Pool P2P port `37889` is only a ClusterIP Service today. P2Pool still
finds outbound peers, so mining works, but inbound peers improve sidechain
sync and propagation. To publish it, forward TCP 37889 to `192.168.6.99` on
UniFi and expose the Service with MetalLB (sharing the VIP, like the volunteer
services).

## Upgrades

- P2Pool is pinned to `ghcr.io/sethforprivacy/p2pool:v4.18.1`.
- monerod is pinned to `ghcr.io/sethforprivacy/simple-monerod:v0.18.5.5`.
- XMRig is pinned to the official `docker.io/xmrig/xmrig:6.26.0` image (the
  6.27.0 release did not have an official tag at the time of writing).

P2Pool and Monero have network upgrades; update both together. P2Pool v4.16
and newer include an important security fix.
