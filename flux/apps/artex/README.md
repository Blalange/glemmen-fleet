# ARTEX

[ARTEX](https://github.com/BaaRai/ARTEX) is an LLM-driven autonomous
penetration-testing platform. The Go backend embeds the Next.js UI and stores
its data in PostgreSQL. It is exposed at <https://artex.glem.men> through the
`glemmen-artex` Authentik proxy outpost.

The cluster runs upstream's official Kubernetes Helm chart (tag `v0.7.2`, chart
`0.1.0`) with the Kubernetes sandbox backend: the panel, `artex-runner`, and a
per-task `artex-worker` plus `artex-egress-proxy` pod for every task. Agent
commands no longer run inside the panel container.

## Components

| Resource | Purpose |
|---|---|
| `postgres.yaml` | Existing `artex-postgres` StatefulSet, headless Service and 8 GiB `nvme-rbd` claim |
| `artex.yaml` | Existing data/keys claims, new 20 GiB sandbox claim and compatibility Service `artex` |
| `release.yaml` | Same-namespace `GitRepository` `artex-chart` and `HelmRelease` `artex` |
| `values.yaml` | Chart values (rendered to the `artex-values` ConfigMap by Kustomize) |
| `chart/` | Upstream chart vendored verbatim from `BaaRai/ARTEX` `v0.7.2` |
| `authentik-outpost.yaml` | Dedicated Authentik proxy outpost for `artex.glem.men` |
| `ingress.yaml` | Traefik Ingress -> outpost `:9000` -> compatibility Service `artex:8787` |

The HelmRelease creates the `artex-panel` and `artex-runner` Deployments and
Services, their ServiceAccounts, the runner's namespace-scoped Role/RoleBinding,
the release NetworkPolicies, and four cluster-scoped
`ValidatingAdmissionPolicy`/binding pairs named `artex-artex-*`. The worker and
egress-proxy pods are created dynamically per task by the runner and are not
tracked by Helm.

ARTEX is pinned to `glemmen80` (192 GiB RAM, 1 TB system disk). The sandbox
volume is `ReadWriteOnce`, so the panel, runner and all task pods must run on
the runner's node; the runner has `nodeSelector: glemmen80`, the panel has the
same selector and a required pod affinity to the runner, and the runner pins
each task pod to its own node with required node affinity.

The chart also creates its own `artex-panel` Service. The compatibility Service
`artex` selects the same panel pods so the Authentik provider's existing
internal host (`http://artex.artex.svc.cluster.local:8787`) keeps working.

## Database

ARTEX uses the existing dedicated PostgreSQL 18.6 instance, not the shared
YugabyteDB cluster. Its baseline schema uses GiST indexes on `inet`/`cidr`, a
GIN index on `JSONB[]`, and a `UNIQUE` constraint on a `CIDR`, which YSQL does
not implement.

`postgres.yaml` is unchanged and still reads its password from `artex-db` key
`password`. The chart is configured with `postgres.enabled=false` and reads
the same password from the hand-created `artex-secrets` Secret key
`POSTGRES_PASSWORD`. Both Secrets must hold the same password:

```sh
PG_PW="$(openssl rand -hex 24)"

kubectl -n artex create secret generic artex-db \
  --from-literal=password="$PG_PW" \
  --from-literal=dsn="postgres://artex:${PG_PW}@artex-postgres.artex.svc.cluster.local:5432/artex?sslmode=disable"

kubectl -n artex create secret generic artex-secrets \
  --from-literal=POSTGRES_PASSWORD="$PG_PW" \
  --from-literal=ARTEX_RUNNER_TOKEN="$(openssl rand -hex 32)"
```

The old `artex-db` key `dsn` is no longer read by the chart; it is kept for
reference. The official PostgreSQL image only applies `POSTGRES_PASSWORD` while
the data directory is empty. To rotate the password later, run
`ALTER ROLE artex PASSWORD ...` in PostgreSQL and update both Secrets, then
roll out the panel (`kubectl -n artex rollout restart deploy/artex-panel`).

`artex-secrets` also supports the optional keys `ANTHROPIC_API_KEY`,
`OPENAI_API_KEY` and `ARTEX_SECRET_KEY`; LLM providers configured in the UI are
stored encrypted in PostgreSQL instead. Changing `ARTEX_RUNNER_TOKEN` requires
restarting both `deploy/artex-panel` and `deploy/artex-runner` because the pods
read it at startup. Never commit any of these Secrets.

## Images and chart updates

The chart pulls the public upstream images from `ghcr.io/baarai/`:
`artex`, `artex-runner`, `artex-worker` and `artex-egress-proxy`, all pinned to
`v0.7.2` by `images.tag` in `values.yaml`. No image pull Secret is needed. Task
pods intentionally get no `imagePullSecrets` (the admission policy refuses
them), so the worker and egress-proxy images must stay anonymously pullable.
The legacy `ghcr-pull` Secret in the `artex` namespace is no longer referenced
and can be removed.

The chart is vendored unchanged in `chart/`; `release.yaml` points a
same-namespace Flux `GitRepository` at the public repository and uses
`reconcileStrategy: Revision`, so every Git revision repackages the chart even
when the chart version stays `0.1.0`.

To upgrade ARTEX:

1. Back up PostgreSQL, `artex-keys-ceph`, `artex-data-ceph` and
   `artex-sandbox-ceph`.
2. Check out the new upstream tag and replace `chart/` with its
   `deploy/helm/artex` directory verbatim.
3. Bump `images.tag` in `values.yaml` and review the upstream chart
   `values.yaml`/schema and release notes for new required values or breaking
   data changes.
4. Commit and push; Flux reconciles the HelmRelease. The panel applies embedded
   schema migrations at startup. The admission policies pin the exact worker
   and egress-proxy image references derived from the same values.

The older private panel image build (`scripts/artex/build-image.sh` and
`dockerfiles/artex/Dockerfile`) has been removed; use the upstream public
images.

## Kubernetes sandbox

Upstream v0.7.0 made the sandbox required by default
(`ARTEX_SANDBOX=required` by the chart); there is no panel-local fallback. The
chart needs Kubernetes 1.31+ and a CNI that enforces NetworkPolicy; this
cluster uses Calico.

- The panel never calls the Kubernetes API and has no service-account token.
- `artex-runner` has a namespace-scoped Role for pods, pods/exec, services and
  NetworkPolicies only. The cluster-scoped admission policies admit only the
  exact task pod/service/policy objects the runner creates and only exec into
  worker pods or its two proxy network probes.
- Task pods run as uid/gid `10001` on a read-only root filesystem, drop all
  capabilities, have no service-account token, no host namespaces and a memory
  backed `/tmp`/`/home/exec`, and are pinned to the runner's node. They mount
  only their own `tasks/<task>` or `egress-audit/<task>` subdirectory of the
  sandbox claim.
- NetworkPolicies default-deny all task pods and the release; the runner
  creates a per-task policy pair before it probes connectivity and starts the
  first command. Egress proxies log JSON lines to
  `/app/data/egress-audit/<task>/egress.jsonl`.

Relevant `values.yaml` settings:

| Value | Purpose |
|---|---|
| `sandbox.clusterCIDRs` | Pod `10.42.0.0/16`, service `10.43.0.0/16` and node `192.168.6.0/24` CIDRs that no task scope may open |
| `networkPolicy.apiServerCIDRs` | `kubernetes` Service IP `10.43.0.1/32`, API VIP `192.168.6.98/32` and control-plane endpoints `.130/.150/.160/.170/.180` that the runner may reach on 443/6443 |
| `networkPolicy.panelEgressTo` | Allows the panel to reach the pre-chart PostgreSQL pods (`app.kubernetes.io/name=artex-postgres`, `instance=artex`) |
| `panel.env.ARTEX_TRUSTED_PROXIES` | `10.42.0.0/16` so the login rate limit uses `X-Forwarded-For` from the outpost |
| `persistence.*.existingClaim` | Reuses `artex-data-ceph` and `artex-keys-ceph`; mounts `artex-sandbox-ceph` |
| `postgres.enabled` / `postgres.external` | Uses the existing external PostgreSQL service |

Update `networkPolicy.apiServerCIDRs` if the control-plane endpoints or VIP
change. `artex` namespace Pod Security is not set to `restricted`; the chart
requires `baseline` or looser because the panel and runner start as root with a
small capability set for ownership and executor setup. Task pods meet
`restricted`.

The chart warns that the Kubernetes pod API has no PID limit. The common Talos
patch in `talos/patches/common.yaml` now sets kubelet
`config.podPidsLimit: 512` (matching upstream's local sandbox worker limit).
It is staged in the generated configs; existing nodes only pick it up after a
Talos config update and reboot (see `talos/README.md`).

Task pods are not tracked by Helm. Before removing the release, delete them and
their per-task objects:

```sh
kubectl -n artex delete pods,services,networkpolicies -l artex.managed_by=artex-runner
```

## Migration from the pre-chart Deployment

The pre-chart single-container Deployment mounted `artex-data-ceph` at
`/app/data` with `tasks/`, `traffic/`, `transcripts/`, `sessions/` and
`.exec-permissions-v1/` at the volume root. The chart mounts `artex-data-ceph`
at `/app/data` and overlays a separate sandbox claim at `/app/data/tasks`
(`subPath: tasks`) and `/app/data/egress-audit` (`subPath: egress-audit`), so
the old `tasks/` directory on the data claim becomes hidden and must be copied
to the sandbox claim.

1. The existing `artex-data-ceph` (20 GiB), `artex-keys-ceph` (1 GiB) and
   PostgreSQL were left untouched. A new 20 GiB `nvme-rbd` `ReadWriteOnce`
   claim `artex-sandbox-ceph` was created.
2. With Flux suspended and the old Deployment scaled to zero (no pod mounting
   either claim), `/tasks` was copied from `artex-data-ceph` to `/tasks` on
   `artex-sandbox-ceph` using `pv-migrate`'s mount strategy, preserving
   ownership and modes, and an empty root-owned `0755` `egress-audit/`
   directory was created:

   ```sh
   ./scripts/bin/pv-migrate \
     --source-namespace artex --source artex-data-ceph --source-path /tasks \
     --dest-namespace artex --dest artex-sandbox-ceph --dest-path / \
     --no-compress --strategies mount --id artex-tasks-migrate
   ```

   The copy was verified with a checksum dry-run (`rsync -a -n -i -c
   --delete`) and matching file counts/sizes. The original `tasks/` tree was
   kept on `artex-data-ceph` as a rollback copy during migration and then
   removed after the chart rollout was validated (see below).
3. The panel's first start re-runs the executor permission migration for the
   copied task trees. The cache in `/app/data/.exec-permissions-v1` records the
   filesystem device and inode with each signature, so the new sandbox volume
   does not falsely reuse the old records.
4. `artex-secrets` was created from the existing `artex-db` password plus a
   fresh `ARTEX_RUNNER_TOKEN`. No PostgreSQL data or keys changed owner or
   location.

After the chart rollout was validated, the old `tasks/` copy was deleted from
`artex-data-ceph` with a temporary helper pod, freeing about 9.3 GiB; the
remaining data (`traffic/`, `transcripts/`, `sessions/`, caches and
`lost+found/`) stays on the data volume. The original `tasks/` tree is no
longer available for an in-place rollback; see Rollback.

### Rollback

Suspend the `artex` Flux Kustomization, delete task pods/services/networkpolicies
with label `artex.managed_by=artex-runner`, then revert to the previous commit.
Removing the HelmRelease makes Helm uninstall the chart-managed resources,
including the cluster-scoped admission policies.

The pre-chart Deployment expects `tasks/` at `/app/data/tasks` on
`artex-data-ceph`, but the current tasks live on `artex-sandbox-ceph`. Before
starting the old Deployment, copy `tasks/` from `artex-sandbox-ceph` back to
`artex-data-ceph` with `pv-migrate` (with neither claim mounted by a pod):

```sh
./scripts/bin/pv-migrate \
  --source-namespace artex --source artex-sandbox-ceph --source-path /tasks \
  --dest-namespace artex --dest artex-data-ceph --dest-path / \
  --no-compress --strategies mount --id artex-tasks-rollback
```

`artex-keys-ceph` and PostgreSQL are unchanged. `artex-secrets` can be removed
once rollback is complete; remove `artex-sandbox-ceph` only after its tasks are
no longer needed.

## Authentik

The following objects exist in Authentik (`https://auth.blalange.org`):

| Object | Value |
|---|---|
| Proxy provider | `ARTEX` |
| Application | `ARTEX` (slug `artex`) |
| Group | `artex-admins`, bound to the application |
| Outpost | `glemmen-artex`, type Proxy, assigned to the provider |

Provider settings:

- External host: `https://artex.glem.men`
- Internal host: `http://artex.artex.svc.cluster.local:8787`
- Mode: Proxy
- Authorization flow: `default-provider-authorization-explicit-consent`
- Invalidation flow: `default-provider-invalidation-flow`
- Intercept header authentication: **off**. ARTEX sends its own
  `Authorization: Bearer <JWT>` on API calls; with interception enabled the
  outpost would treat that JWT as an Authentik token and return 401. Disabling
  it lets the outpost use the Authentik session cookie and pass the ARTEX
  header through unchanged.

The outpost is deployed by this Kustomization, not by an Authentik service
connection. Store its token in the hand-created Secret:

```sh
kubectl -n artex create secret generic artex-authentik-outpost \
  --from-literal=token='<outpost token>'
```

The token is available from the Authentik API as
`GET /api/v3/core/tokens/<outpost token identifier>/view_key/`. Add users to
`artex-admins` to grant access; users outside the group are rejected by the
outpost.

The outpost proxies SSE connections from ARTEX's activity stream. If a future
proxy change breaks streaming, the alternative is Traefik forward-auth, with
Traefik proxying directly to the panel Service and only authentication checks
going to the outpost.

## First run

The existing installation is already initialised, so `/setup` is not needed.
On a fresh install, complete `/setup` with the one-time token printed at
startup:

```sh
kubectl -n artex logs deploy/artex-panel | grep "Setup token"
```

Sign in through Authentik, enter the setup token, and set the local ARTEX
administrator password. Then configure LLM providers under **System -> LLM** in
the UI. No LLM keys are configured in Git; until a provider is added the backend
logs:

```text
[engine] no LLM provider configured - engine idle until set via /api/llm or env
```

LLM keys entered in the UI are encrypted in PostgreSQL with
`/app/keys/secret.key`. Back up the keys volume with the database; losing the
key makes the stored provider credentials unreadable.

## Persistence and backup

| Volume | Contents |
|---|---|
| `artex-postgres-ceph` (8 GiB) | PostgreSQL data |
| `artex-keys-ceph` (1 GiB) | `jwt.key` and `secret.key` |
| `artex-data-ceph` (20 GiB) | Traffic index, transcripts, sessions, reports and permission-migration cache |
| `artex-sandbox-ceph` (20 GiB) | Sandbox `tasks/` workspaces and `egress-audit/` logs |

There is no off-cluster backup for any of these volumes. The keys and database
must be backed up together; the data and sandbox volumes are needed to restore
captured traffic and task archives. All four volumes use Ceph RF2 on the NVMe
OSDs (`nvme-rbd`). The PVC manifests carry the Flux `IfNotPresent` annotation so
Flux never overwrites existing claims; do not remove them from the manifests,
or `prune: true` could delete the claim objects (the PVs are `Retain`, but
rollback would need manual re-binding).

## Security notes

ARTEX is an offensive-security tool. Use it only against systems you own or
are explicitly authorised to test. The public endpoint is protected by
Authentik and the application also has its own JWT login; keep the
`artex-admins` group small.

The panel runs as root with only the capabilities the executor drop and run
directories need (`CHOWN`, `DAC_OVERRIDE`, `FOWNER`, `SETUID`, `SETGID`,
`KILL`) and a read-only root filesystem; the runner runs as root with only
`CHOWN`. Agent commands run in isolated, restricted task pods as uid/gid
`10001`, behind per-task NetworkPolicies and egress proxies. No RuntimeClass
(gVisor/Kata) is configured; the task pods use the default runtime.

## Validation

```sh
kubectl -n artex get gitrepository artex-chart,helmrelease artex
kubectl -n artex get deploy,rs,pods,svc,pvc,networkpolicy
kubectl get validatingadmissionpolicy,validatingadmissionpolicybinding | grep '^artex-artex-'
kubectl -n artex exec artex-postgres-0 -c postgres -- \
  psql -U artex -d artex -c 'select count(*) from tasks;'
kubectl -n artex port-forward svc/artex-panel 8787:8787
curl -fsS http://127.0.0.1:8787/api/health
curl -fsS http://127.0.0.1:8787/api/ready
curl -sI https://artex.glem.men   # redirects to Authentik

kubectl -n artex logs deploy/artex-panel --tail=100
kubectl -n artex logs deploy/artex-runner --tail=100
kubectl -n artex get pods -l artex.managed_by=artex-runner -o wide
```

The compatibility Service `artex` and the chart Service `artex-panel` both
forward to the panel's port `http`. A sandbox smoke test should show one
`artex-w-*` worker pod and one `artex-p-*` egress-proxy pod with the task's
service and NetworkPolicies while it runs, plus the corresponding
`egress-audit/<task>/egress.jsonl` on `artex-sandbox-ceph`; both pods are
cleaned up by the runner when the task ends.
