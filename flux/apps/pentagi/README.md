# PentAGI

[PentAGI](https://github.com/vxcontrol/pentagi) is an autonomous
penetration-testing platform. This directory deploys v2.3.0-ce at
<https://pentagi.glem.men> with PentAGI's built-in login (no Authentik proxy
outpost), a dedicated PostgreSQL/pgvector database, a Chromium scraper and a
privileged Docker-in-Docker (DinD) daemon for the per-flow agent workers.

## Components

| Resource | Purpose |
|---|---|
| `postgres.yaml` | `pentagi-postgres` StatefulSet, headless Service and 50 GiB `nvme-rbd` volume |
| `dind.yaml` | Privileged `pentagi-dind` daemon (TLS on 2376), internal Service and 100 GiB `nvme-rbd` volume |
| `scraper.yaml` | `pentagi-scraper` Deployment and Service on TLS 443 (Basic Auth) |
| `pentagi.yaml` | `pentagi` Deployment, Service and 20 GiB `nvme-rbd` data volume |
| `ingress.yaml` | Traefik Ingress -> `pentagi:8080` |

PentAGI serves plain HTTP on 8080 inside the cluster. Traefik terminates TLS
with the `*.glem.men` wildcard certificate, sets `X-Forwarded-Proto: https` and
redirects HTTP to HTTPS, so PentAGI issues Secure session cookies. The
`pentagi` namespace is marked Pod Security `privileged` solely for the DinD
pod; the PentAGI, scraper and PostgreSQL pods run non-root where the image
allows it, with dropped capabilities and read-only root filesystems for
PentAGI and the scraper.

## Secrets

Secrets are created by hand in the `pentagi` namespace and never committed.
The namespace is created by the `infrastructure` Kustomization; for manual
setup create it first if needed:

```sh
kubectl create namespace pentagi --dry-run=client -o yaml | kubectl apply -f -
```

Create the required credentials:

```sh
# PostgreSQL password. Keep it URL-safe (hex): PentAGI builds DATABASE_URL
# with Kubernetes $(VAR) environment expansion.
kubectl -n pentagi create secret generic pentagi-db \
  --from-literal=password="$(openssl rand -hex 24)"

# Cookie/JWT signing salt. An empty or default ("salt") value disables API
# token creation in upstream PentAGI.
kubectl -n pentagi create secret generic pentagi-auth \
  --from-literal=cookie-signing-salt="$(openssl rand -hex 32)"

# Browser scraper Basic Auth. Keep the password URL-safe (hex) because
# SCRAPER_PRIVATE_URL embeds it as userinfo.
kubectl -n pentagi create secret generic pentagi-scraper \
  --from-literal=username=pentagi \
  --from-literal=password="$(openssl rand -hex 24)"
```

### DinD TLS

PentAGI connects to the DinD daemon over TLS with mutual authentication. The
hand-created `pentagi-dind-tls` Secret holds a private CA, the server
certificate/key and the client certificate/key:

| Secret key | Mounted as | Consumer |
|---|---|---|
| `ca.pem` | `/certs/server/ca.pem`, `/opt/pentagi/docker/ssl/ca.pem` | both |
| `server-cert.pem` | `/certs/server/cert.pem` | `pentagi-dind` |
| `server-key.pem` | `/certs/server/key.pem` | `pentagi-dind` |
| `client-cert.pem` | `/opt/pentagi/docker/ssl/cert.pem` | `pentagi` |
| `client-key.pem` | `/opt/pentagi/docker/ssl/key.pem` | `pentagi` |

Generate them with a server certificate that covers the DinD Service DNS names
called by PentAGI:

```sh
umask 077
TLS_DIR=$(mktemp -d)
cd "$TLS_DIR"

openssl req -x509 -newkey rsa:4096 -nodes -days 3650 -sha256 \
  -keyout ca-key.pem -out ca.pem \
  -subj "/CN=pentagi-dind CA" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign,cRLSign"

openssl req -newkey rsa:4096 -nodes -sha256 \
  -keyout server-key.pem -out server.csr \
  -subj "/CN=pentagi-dind"

cat > server.ext <<'EOF'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:pentagi-dind,DNS:pentagi-dind.pentagi,DNS:pentagi-dind.pentagi.svc,DNS:pentagi-dind.pentagi.svc.cluster.local,DNS:localhost,IP:127.0.0.1
EOF

openssl x509 -req -in server.csr -CA ca.pem -CAkey ca-key.pem -CAcreateserial \
  -out server-cert.pem -days 825 -sha256 -extfile server.ext

openssl req -newkey rsa:4096 -nodes -sha256 \
  -keyout client-key.pem -out client.csr \
  -subj "/CN=pentagi"

cat > client.ext <<'EOF'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=clientAuth
EOF

openssl x509 -req -in client.csr -CA ca.pem -CAkey ca-key.pem -CAserial ca.srl \
  -out client-cert.pem -days 825 -sha256 -extfile client.ext

openssl verify -CAfile ca.pem server-cert.pem client-cert.pem
openssl x509 -in server-cert.pem -noout -ext subjectAltName

kubectl -n pentagi create secret generic pentagi-dind-tls \
  --from-file=ca.pem=ca.pem \
  --from-file=server-cert.pem=server-cert.pem \
  --from-file=server-key.pem=server-key.pem \
  --from-file=client-cert.pem=client-cert.pem \
  --from-file=client-key.pem=client-key.pem

cd /
rm -rf "$TLS_DIR"
```

The upstream DinD entrypoint sees the pre-created server files and no
`/certs/ca/key.pem`, verifies the chain with `openssl verify` and skips
generating its own certificates. `DOCKER_TLS_CERTDIR=/certs` must remain
non-empty or the daemon would start without TLS on 2375. To rotate the
certificates, replace the Secret and restart both the DinD and PentAGI
Deployments so both sides load the new material.

### Optional LLM and embedding credentials

The Deployment loads an optional `pentagi-llm` Secret with `envFrom`. Without
it, PentAGI boots normally (the database, scraper and DinD connection are
healthy) but no LLM provider type is enabled and no embedder is available.

Upstream v2.3 enables a provider type only when its credential environment
variables are present at container startup; the UI's provider settings manage
profiles and model defaults for already-enabled provider types, and cannot add
the missing API-key environment variable. Put the upstream environment
variables in the Secret, for example:

```sh
kubectl -n pentagi create secret generic pentagi-llm \
  --from-literal=OPEN_AI_KEY='<OpenAI API key>' \
  --from-literal=ANTHROPIC_API_KEY='<Anthropic API key>' \
  --from-literal=EMBEDDING_PROVIDER=openai \
  --from-literal=EMBEDDING_MODEL=text-embedding-3-small
```

Other supported provider keys include `GEMINI_API_KEY`, `DEEPSEEK_API_KEY`,
`MISTRAL_API_KEY`, `QWEN_API_KEY`, `KIMI_API_KEY`, `GLM_API_KEY`,
`MINIMAX_API_KEY`, `XAI_API_KEY`, `LLM_SERVER_KEY`, `OLLAMA_SERVER_API_KEY`,
`BEDROCK_BEARER_TOKEN`/`BEDROCK_ACCESS_KEY_ID` and `BEDROCK_SECRET_ACCESS_KEY`.
Embedding settings use `EMBEDDING_PROVIDER`, `EMBEDDING_URL`,
`EMBEDDING_KEY`, `EMBEDDING_MODEL` and `EMBEDDING_BATCH_SIZE`; when
`EMBEDDING_URL`/`EMBEDDING_KEY` are empty, the embedder falls back to the
matching LLM provider's URL and key (for example `OPEN_AI_KEY` with
`EMBEDDING_PROVIDER=openai`). See upstream `backend/docs/config.md` for the
full provider and search-tool variable list.

`envFrom` is read only when the container starts, so after creating or
changing `pentagi-llm` restart the Deployment and wait for it:

```sh
kubectl -n pentagi rollout restart deployment/pentagi
kubectl -n pentagi rollout status deployment/pentagi --timeout=5m
```

Secret keys must be valid environment variable names. Both the `pentagi` and
`pentagi-llm` Secrets are deliberately referenced without values in Git.

## Database

PentAGI needs PostgreSQL with the `vector` (pgvector) and `pg_trgm`
extensions, which its migrations create with `CREATE EXTENSION IF NOT EXISTS`.
The shared YugabyteDB cluster is not used: PentAGI's goose migrations are
PostgreSQL-specific. This directory pins `vxcontrol/pgvector` (PostgreSQL
16.3 with both extensions) as `pentagi-postgres`, internal-only on
`pentagi-postgres.pentagi.svc.cluster.local:5432`.

The 50 GiB `pentagi-postgres-ceph` claim is on expandable `nvme-rbd`. It is
mounted at `/var/lib/postgresql/data`, and `PGDATA` is set to
`/var/lib/postgresql/data/pgdata` so initdb does not trip over the `lost+found`
directory at the root of the ext4 RBD volume. The official image creates the
`pentagi` role/database and applies `POSTGRES_PASSWORD` only while the data
directory is empty. Changing `pentagi-db` later does not change the password
inside PostgreSQL; rotate it in SQL as well, for example:

```sh
NEW_PW=$(openssl rand -hex 24)
kubectl -n pentagi exec pentagi-postgres-0 -- \
  psql -U pentagi -d pentagi -c "ALTER ROLE pentagi PASSWORD '$NEW_PW'"
kubectl -n pentagi create secret generic pentagi-db \
  --from-literal=password="$NEW_PW" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n pentagi rollout restart deployment/pentagi
```

(Put the new password in single quotes carefully; hex avoids SQL quoting
issues.) If the volume is lost, a fresh volume recreates the role from the
Secret and PentAGI reruns migrations.

## DinD architecture and security tradeoff

This deployment uses the single DinD **direct mode**:

- PentAGI talks over TLS to `pentagi-dind` (privileged, root) to create
  per-flow worker containers. Worker images (`debian:latest` and
  `vxcontrol/kali-linux` by default) are pulled into the DinD daemon on first
  use and stored on `pentagi-docker-ceph` (100 GiB `nvme-rbd`).
- `DOCKER_INSIDE=false`: workers receive no Docker socket, no nested Docker
  credentials and no access to the DinD daemon, so an agent can run its tools
  and network attacks but cannot start nested containers. `DOCKER_NET_ADMIN`
  is also false (the default).
- `DOCKER_WORK_DIR` is empty, so PentAGI cannot bind-mount its own data
  directory into workers; instead it creates a per-worker Docker named volume
  at `/work` inside the DinD daemon. PentAGI's own data (flow files, uploads,
  screenshots) stays on `pentagi-data-ceph` (20 GiB `nvme-rbd`).
- Worker containers publish their two OOB/reverse-connection ports starting
  at `DOCKER_PORTS_BASE=28000` on `0.0.0.0` inside the DinD pod's network
  namespace. No Service or LoadBalancer exposes those ports outside the pod;
  add one deliberately if external reverse callbacks from targets are needed.
- The DinD pod is privileged because dockerd needs overlayfs, network
  namespace setup and iptables. It has no `hostNetwork`, no `hostPath` and no
  Kubernetes service-account token. PentAGI workers are still untrusted
  code-running agents, and an escape from a worker container reaches the
  privileged DinD pod; keep this namespace dedicated to PentAGI and do not
  use it for unrelated workloads. Upstream's more hardened two-daemon OPA
  arrangement (workers get a separate constrained daemon so they can run
  nested containers) was intentionally not deployed; it is more complex and
  still requires a privileged daemon.

The DinD TLS directory also needs the Docker daemon's unix socket for local
health probes (`docker info` inside the pod); only TLS port 2376 is exposed
through the `pentagi-dind` Service to PentAGI. The scraper runs read-only as
UID/GID 999 with a memory-backed `/dev/shm` (2 GiB) and ephemeral
`/usr/src/app/{ssl,workspace}`, `/tmp`; it is reachable only at
`pentagi-scraper.pentagi.svc.cluster.local:443` with the Basic Auth credentials
from `pentagi-scraper`.

## First run

Log in at <https://pentagi.glem.men>. The first database migration seeds the
local administrator `admin@pentagi.com` with password `admin` and requires a
password change on first login; change it immediately. There is no Authentik
outpost in front of PentAGI.

Store the changed administrator password in the hand-created `pentagi-admin`
Secret (`username` and `password` keys) so it is not lost; on the existing
cluster this Secret was created after the password change:

```sh
kubectl -n pentagi create secret generic pentagi-admin \
  --from-literal=username=admin@pentagi.com \
  --from-literal=password='<new admin password>' \
  --dry-run=client -o yaml | kubectl apply -f -
```

Configure providers in the UI once the corresponding keys from `pentagi-llm`
are loaded. Without the Secret, the UI renders but cannot run flows because no
LLM provider type is enabled.

## Validation

```sh
kubectl -n pentagi get pods,svc,pvc,ingress
kubectl -n pentagi logs deployment/pentagi-dind --tail=100
kubectl -n pentagi logs deployment/pentagi --tail=100

# DinD daemon and its containers (local unix socket inside the pod)
kubectl -n pentagi exec deployment/pentagi-dind -- docker info --format '{{.ServerVersion}}'
kubectl -n pentagi exec deployment/pentagi-dind -- docker ps

# PentAGI -> DinD TLS handshake with the mounted client certificate. The
# PentAGI image ships BusyBox wget (no TLS client options), so query the
# Docker Engine API with openssl instead.
kubectl -n pentagi exec deployment/pentagi -- sh -c '
  printf "GET /version HTTP/1.0\r\nHost: pentagi-dind.pentagi.svc.cluster.local\r\n\r\n" |
  openssl s_client -quiet -connect pentagi-dind.pentagi.svc.cluster.local:2376 \
    -servername pentagi-dind.pentagi.svc.cluster.local \
    -CAfile /opt/pentagi/docker/ssl/ca.pem \
    -cert /opt/pentagi/docker/ssl/cert.pem \
    -key /opt/pentagi/docker/ssl/key.pem \
    -verify_return_error 2>/dev/null | head -20'

# Scraper health (wrapper, browserless, converter and session manager)
kubectl -n pentagi exec deployment/pentagi-scraper -- /usr/local/bin/healthcheck.sh

# Scraper markdown and screenshot endpoints (self-signed TLS, Basic Auth)
kubectl -n pentagi exec deployment/pentagi-scraper -- bash -c \
  'curl -k -sS -u "$USERNAME:$PASSWORD" "https://127.0.0.1:443/markdown?url=https://example.com" | head -c 400'
kubectl -n pentagi exec deployment/pentagi-scraper -- bash -c \
  'curl -k -sS -u "$USERNAME:$PASSWORD" -o /tmp/screenshot.png "https://127.0.0.1:443/screenshot?url=https://example.com" &&
   stat -c "%s bytes" /tmp/screenshot.png && head -c 8 /tmp/screenshot.png | od -An -tx1'

# PostgreSQL migrations and required extensions
kubectl -n pentagi exec pentagi-postgres-0 -- psql -U pentagi -d pentagi -c '\dx'
```

The 100 GiB DinD volume holds pulled worker images, containers and their
named volumes; the 20 GiB data volume holds flow files, uploads and
screenshots; both are expandable on `nvme-rbd`. Watch them with
`kubectl -n pentagi get pvc` and raise the PVC requests as needed. There is no
off-cluster backup; back up the claims if the flow history should survive
volume loss.
