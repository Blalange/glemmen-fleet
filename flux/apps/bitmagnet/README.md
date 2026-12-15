# Bitmagnet

[Bitmagnet](https://bitmagnet.io) is a self-hosted BitTorrent DHT crawler and
searchable metadata index. It crawls the DHT, fetches torrent metadata from
peers and stores names, file lists and TMDB matches in PostgreSQL. It does not
download or distribute torrent content.

The web UI is at <https://bitmagnet.glem.men>, behind the
`glemmen-bitmagnet` Authentik proxy outpost. The UI and GraphQL API are on
`3333`; the DHT node listens on `3334/UDP`.

## Components

| Resource | Purpose |
|---|---|
| `postgres.yaml` | `bitmagnet-postgres` StatefulSet, 50 GiB `nvme-rbd` volume |
| `bitmagnet.yaml` | Singleton `bitmagnet` Deployment (`dht_crawler`, `http_server`), internal HTTP Service and DHT LoadBalancer Service |
| `queue.yaml` | Scalable `bitmagnet-queue` Deployment (`queue_server`, `http_server`) and metrics Service |
| `queue-index.yaml` | One-shot `bitmagnet-queue-index-v1` Job applying the v0.10.0 queue index fix |
| `authentik-outpost.yaml` | Dedicated Authentik proxy outpost for `bitmagnet.glem.men` |
| `ingress.yaml` | Traefik Ingress -> outpost `:9000` -> bitmagnet `:3333` |

The bitmagnet containers run as UID/GID 1000 with a read-only root filesystem.
Only `/tmp` is writable (an `emptyDir`), and no Kubernetes service-account
token is mounted.

## Secrets

Create both secrets by hand before reconciling the app. The namespace is
created by the `infrastructure` Kustomization; if it does not exist yet, create
it first with `kubectl create namespace bitmagnet --dry-run=client -o yaml |
kubectl apply -f -`.

Database password:

```sh
kubectl -n bitmagnet create secret generic bitmagnet-db \
  --from-literal=password="$(openssl rand -hex 24)"
```

The official PostgreSQL image only applies `POSTGRES_PASSWORD` while the data
directory is empty. Rotating the Secret later does not change the role's
password; run `ALTER ROLE bitmagnet PASSWORD '...'` as well.

Authentik outpost token (see [Authentik](#authentik)):

```sh
kubectl -n bitmagnet create secret generic bitmagnet-authentik-outpost \
  --from-literal=token='<outpost token>'
```

The outpost pod cannot start without this Secret, and bitmagnet waits for the
database password. Flux retries the Kustomization until both exist.

### Optional TMDB key

bitmagnet classifies content through TMDB. The image ships a shared demo key
that is limited to one request per second and logs a warning at startup. To use
a personal key, create this Secret and restart both Deployments:

```sh
kubectl -n bitmagnet create secret generic bitmagnet-tmdb \
  --from-literal=api-key='<TMDB v3 API key>'

kubectl -n bitmagnet rollout restart deployment/bitmagnet deployment/bitmagnet-queue
```

Both Deployments reference the Secret with `optional: true`, so leaving it out
is fine. A key that TMDB rejects makes the periodic TMDB health check fail and
the pods stay not-ready at `/status`.

## Database

bitmagnet uses a dedicated PostgreSQL 18.6 instance in this namespace. The
shared YugabyteDB cluster is not used: bitmagnet's embedded goose migrations
require PostgreSQL features that YSQL does not implement (B-tree/GiST indexes
on `tsvector`, GiST trigram indexes, JSONB B-tree indexes, multi-column GIN
indexes and the `queue_announce_job` trigger using `pg_notify`). Patching the
app or shipping a custom image for a modified schema was avoided, so it keeps
a standalone PostgreSQL database like ARTEX.

The database is internal-only and reachable at
`bitmagnet-postgres.bitmagnet.svc.cluster.local:5432`. Goose migrations run
automatically at startup; the first start logs
`goose: successfully migrated database to version: 19`. After the migrations
reach version 19, the `bitmagnet-queue-index-v1` Job applies the queue dequeue
index changes described under [Performance tuning](#performance-tuning).

The 50 GiB `bitmagnet-postgres-ceph` volume is on `nvme-rbd` and expandable.
Upstream estimates roughly 80 GiB per 10 million torrents, so watch the volume:

```sh
kubectl -n bitmagnet get pvc bitmagnet-postgres-ceph
kubectl -n bitmagnet exec bitmagnet-postgres-0 -- \
  df -h /var/lib/postgresql
```

Increase the PVC request when needed; the Ceph CSI driver expands the RBD
image and filesystem online. There is no off-cluster backup, but the index is
re-crawlable metadata and can be rebuilt if it is lost.

## Performance tuning

The workers are split across two Deployments because bitmagnet v0.10.0 caps a
single process at 3 concurrent processor calls (`processSemaphore=3`, with
persistence serialized by `persistSemaphore=1`):

- `bitmagnet.yaml` runs `--keys=dht_crawler,http_server` and must remain a
  singleton (`Recreate`): one crawler and one embedded DHT node per cluster,
  never two pods against the same index at once.
- `queue.yaml` runs `--keys=queue_server,http_server` with 2 replicas and
  `PROCESSOR_CONCURRENCY=3` per process. Queue dequeue uses
  `SELECT ... FOR UPDATE SKIP LOCKED`, so multiple queue servers consume
  distinct jobs safely and two replicas provide 6 concurrent processor calls
  instead of 3. Scale `deployment/bitmagnet-queue` replicas to add more (3
  processor calls per pod). Do not set `PROCESSOR_CONCURRENCY` above 3 in
  v0.10.0: extra handlers only block on the hard-coded semaphore while holding
  queue job row locks.
- The queue Deployment's `wait-for-schema` initContainer waits for the main
  Deployment's embedded goose migrations to reach version 19 before starting,
  avoiding concurrent lazy migrations from several pods; bump its version check
  when upgrading to an image with new migrations.
- `DHT_CRAWLER_SCALING_FACTOR` is raised from 10 to 20 on the crawler. Raising
  it further does not speed up the queue; it increases ingestion and memory
  use. Watch the Bitmagnet Grafana dashboard (crawl rate, queue backlog,
  metadata requester concurrency, process RSS and volume usage) and lower the
  scaling factor if memory approaches the 1 GiB limit.
- `DHT_CRAWLER_SAVE_FILES_THRESHOLD` is raised from the default 100 to
  `2147483647` so all files in multi-file torrents are indexed (0 means save no
  files, not unlimited). This increases database writes and file row count;
  torrents previously marked `over_threshold` are re-fetched by the crawler as
  they are rediscovered.
- A personal TMDB key (`bitmagnet-tmdb`) is important for classification
  throughput: the shared demo key is forced to 1 request/second (burst 8) and
  ignores `TMDB_RATE_LIMIT`. With a personal key the default is 20
  requests/second per process; `queue.yaml` sets `TMDB_RATE_LIMIT=100ms` per
  replica so two queue replicas stay at about 20 requests/second aggregate.
  The crawler/HTTP Deployment still reads the key for its `/status` health
  check. Restart both Deployments after changing the Secret.
- `queue-index.yaml` applies the upstream queue fetch index fix
  (bitmagnet#496) once the migrations reach version 19: it creates
  `queue_jobs_fetch_order_idx` on
  `(queue, (status = 'retry'), priority, run_after, id)` for pending/retry jobs
  and drops the unused `queue_jobs_queue_payload_idx` GIN index. Without the
  index, every dequeue sorts the whole pending/retry backlog and gets slower as
  the queue grows.

PostgreSQL runs with `shared_buffers=512MB`, `effective_cache_size=1536MB`,
`work_mem=16MB`, `maintenance_work_mem=256MB`, `max_wal_size=2GB`,
`checkpoint_completion_target=0.9` and `synchronous_commit=off`.
`synchronous_commit=off` trades loss of the most recent transactions on a
crash for faster writes, which is acceptable because the index is
re-crawlable.

## DHT port

The pod listens for DHT queries on UDP 3334. The `bitmagnet-dht` Service
publishes that port on the shared MetalLB VIP `192.168.6.99`, so peers on the
LAN can reach the node without an additional address. For public DHT
reachability, UniFi must forward **UDP 3334** to `192.168.6.99`.

The DHT protocol uses UDP only; no TCP listener is needed. Outbound crawling
works without the port forward, but inbound queries make the node a better DHT
citizen and can improve peer discovery.

## Authentik

The web UI has no built-in authentication, so Traefik only sends traffic to the
proxy outpost. Create these objects in Authentik
(<https://auth.blalange.org>):

| Object | Value |
|---|---|
| Proxy provider | `Bitmagnet` |
| Application | `Bitmagnet` (slug `bitmagnet`) |
| Group | `media-users`, bound to the application |
| Outpost | `glemmen-bitmagnet`, type Proxy, assigned to the provider |

Provider settings:

- External host: `https://bitmagnet.glem.men`
- Internal host: `http://bitmagnet.bitmagnet.svc.cluster.local:3333`
- Mode: Proxy
- Authorization flow: `default-provider-authorization-explicit-consent`
- Invalidation flow: `default-provider-invalidation-flow`

The outpost is deployed by this Kustomization, not by an Authentik service
connection. The token is available from the Authentik API as
`GET /api/v3/core/tokens/<outpost token identifier>/view_key/`. Users outside
`media-users` are rejected by the outpost.

The UI uses GraphQL over HTTP; no special WebSocket configuration is required.

## First run and validation

```sh
kubectl -n bitmagnet get pods,pvc,jobs
kubectl -n bitmagnet logs deployment/bitmagnet --tail=100
kubectl -n bitmagnet logs deployment/bitmagnet-queue --tail=100
kubectl -n bitmagnet port-forward service/bitmagnet 3333:3333
curl -fsS http://127.0.0.1:3333/status
```

Expected log lines are the goose migration, `dht_crawler` and `http_server` on
the main Deployment, `http_server` and `queue_server` on the queue pods, the
`bitmagnet-queue-index-v1` Job completing after the migrations, and the
default-TMDB warning unless a personal key is configured. `/status` on the
main pod reports `postgres`, `dht` and `tmdb`; the DHT check can be down for
the first minute or two until the crawler receives its first responses. Queue
pods report `postgres` and `tmdb` because the DHT check is inactive there.

With the Ingress and outpost in place, <https://bitmagnet.glem.men> redirects
to Authentik and returns to the UI after login.

Metrics are exposed at `/metrics` on `3333`; the `bitmagnet` ServiceMonitor
scrapes the crawler/HTTP Service and the `bitmagnet-queue` ServiceMonitor
scrapes the queue-worker Service. Both Deployments name their container
`bitmagnet`, so the dashboard's Loki log panels include both.

## Updating

bitmagnet is pinned to `v0.10.0`, the latest GitHub release. The registry also
publishes a `v0.10.1` tag built from unreleased `main` (the
`v0.10.1-beta.1` commit) with no GitHub release; do not switch to it just
because the registry has the tag. Bump the image tag in both `bitmagnet.yaml`
and `queue.yaml` when upstream publishes a release and let Flux reconcile;
bump the queue `wait-for-schema` version check if the release adds migrations.
Database migrations run at startup. Back up the database before a major upgrade
if the index matters. PostgreSQL major-version upgrades are not in-place: dump
the database and restore it into a new volume/instance instead of changing the
image tag alone.
