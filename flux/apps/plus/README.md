# Blålange+ (`plus`)

Self-hosted Blålange+ video streaming platform deployed via the private OCI Helm
chart at `oci://ghcr.io/blalange/charts/plus`.

## Endpoints

| Service | URL | TLS |
| --- | --- | --- |
| Web & API | <https://plus.blalange.org> | cert-manager HTTP-01 (`letsencrypt-prod-http01`) |
| `imgproxy` | <https://imgproxy.glem.men> | existing `*.glem.men` wildcard certificate |
| Ceph RGW S3 | <https://s3.glem.men> (bucket `plus-media`) | existing `*.glem.men` wildcard certificate |

Internal endpoints:

- API: `http://plus-api.plus.svc.cluster.local:3000`
- Ceph RGW S3: `http://rook-ceph-rgw-fast.rook-ceph.svc.cluster.local:80`
- PostgreSQL 17: `plus-postgres.plus.svc.cluster.local:5432` (20 GiB `nvme-rbd` PVC)

## Database

Blålange+ uses a dedicated PostgreSQL 17 StatefulSet on `nvme-rbd` instead of the
shared YugabyteDB cluster. Its full-text search executes multi-term prefix
`tsquery` scans against GIN expression indexes (`channels_search_idx`,
`videos_search_idx`, `series_search_idx`), which hit YugabyteDB `ybgin`'s
single-scan-entry limitation (`ybgin index method cannot use more than one
required scan entry`) and incur high write amplification on updates.

## Encoding Workers

- `plus-worker-default`: CPU encoding pool (`hwaccel: none`) autoscaled by KEDA
  between 1 and 4 replicas based on the PostgreSQL queue depth (`pending`,
  `claimed` and `running` jobs in `jobs`; workers run separate light and heavy
  job slots concurrently).
  Each worker requests and limits 16Gi memory so 4K 10-bit AV1 CPU encodes
  have sufficient headroom.
- The GPU worker pool was removed; deployment is CPU-only.
- KEDA is installed by the `infrastructure` Kustomization from
  `flux/infrastructure/keda`.

## Required Secrets

No secrets are stored in Git. Create these in the `plus` namespace before
reconciling:

```sh
# 1. Private GHCR pull secret (for Helm OCI chart and container images)
kubectl -n artex get secret ghcr-pull -o json \
  | jq '{apiVersion,kind,type,metadata:{name:"ghcr-pull",namespace:"plus"},data}' \
  | kubectl apply -f -

# 2. Ceph RGW S3 credentials (reuse existing rook-ceph/plus object store user)
kubectl -n rook-ceph get secret rook-ceph-object-user-fast-plus -o json \
  | jq '{apiVersion:"v1",kind:"Secret",type:"Opaque",metadata:{name:"plus-ceph-s3",namespace:"plus"},data:{"access-key-id":.data.AccessKey,"secret-access-key":.data.SecretKey}}' \
  | kubectl apply -f -

# 3. PostgreSQL password
kubectl -n plus create secret generic plus-db \
  --from-literal=postgres-password="$(openssl rand -hex 24)"

# 4. API auth & Authentik OIDC credentials
kubectl -n plus create secret generic plus-auth \
  --from-literal=jwt-secret="$(openssl rand -hex 32)" \
  --from-literal=worker-token="$(openssl rand -hex 24)" \
  --from-literal=authentik-client-id='<client-id>' \
  --from-literal=authentik-client-secret='<client-secret>'
```

To update Authentik credentials later:

```sh
kubectl -n plus patch secret plus-auth --type merge -p \
  '{"stringData":{"authentik-client-id":"<client-id>","authentik-client-secret":"<client-secret>"}}'
kubectl -n plus rollout restart deploy/plus-api
```

## DNS & TLS

Point `plus.blalange.org` to `109.247.229.146` (or `CNAME` to `glem.men`). Once
DNS resolves to Traefik, cert-manager automatically fulfills the HTTP-01
challenge via `letsencrypt-prod-http01` and populates `plus-blalange-org-tls`.

## Authentik OIDC Setup

Create an OAuth2/OpenID provider & application in Authentik
(`https://auth.blalange.org`) with redirect URI:

```text
https://plus.blalange.org/auth/callback
```

Store the resulting Client ID and Client Secret in `plus/plus-auth` as shown
above and restart `deploy/plus-api`.

## Validation

```sh
kubectl -n plus get helmrepository,helmrelease,pods,pvc,svc,ingress,certificate,scaledobject,triggerauthentication
kubectl -n plus logs deploy/plus-api --tail=60
kubectl -n plus logs deploy/plus-worker-default --tail=30
curl -fsS https://imgproxy.glem.men/health
curl -fsS https://plus.blalange.org/api/v0/version
```
