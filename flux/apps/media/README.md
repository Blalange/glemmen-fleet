# Media stack

Jellyfin, Sonarr, Radarr, Prowlarr, Profilarr, ytdl-sub, Seerr,
Calibre-Web Automated, Shelfmark and qBittorrent run in the `media` namespace.
They share one CephFS-backed `ReadWriteMany` volume at `/data`:

```
/data/downloads              qBittorrent downloads (incomplete/ below it)
/data/media/movies           Radarr root folder
/data/media/tv               Sonarr root folder
/data/ytdl-sub               ytdl-sub NRK library (Season NN + sidecars)
/data/books/calibre          Calibre-Web library (metadata.db + Author/Title)
/data/books/ingest           Calibre-Web ingest; Shelfmark writes here
```

ytdl-sub mounts the same claim at `/media`, so its paths are
`/media/ytdl-sub` and `/media/.ytdl-sub-working`; Jellyfin sees the finished
library as `/data/ytdl-sub`.

Sonarr/Radarr import from `/data/downloads` into `/data/media` on the same
filesystem, so the normal move/rename path works and hardlinks are supported by
CephFS. The *arr apps can keep "Use Hardlinks instead of Copy" enabled.

| App | URL | Auth |
|---|---|---|
| Jellyfin | https://jellyfin.glem.men | Native OIDC (SSO-Auth plugin) |
| Calibre-Web | https://calibre.glem.men | Native OIDC (Authentik) |
| Shelfmark | https://shelfmark.glem.men | Native OIDC (Authentik) |
| Sonarr | https://sonarr.glem.men | Authentik proxy, app auth `External` |
| Radarr | https://radarr.glem.men | Authentik proxy, app auth `External` |
| Prowlarr | https://prowlarr.glem.men | Authentik proxy, app auth `External` |
| Profilarr | https://profilarr.glem.men | Authentik proxy, app auth off |
| ytdl-sub | — (cron worker) | None; no web UI |
| Seerr | https://seerr.glem.men | Seerr login (built-in auth) |
| qBittorrent | https://torrent.glem.men | Authentik proxy; qBittorrent auth bypassed for the pod network |

## Secrets

Everything secret is created by hand and never committed:

| Secret | Purpose |
|---|---|
| `qbittorrent-wireguard` | Windscribe `wg0.conf` with an IPv4 endpoint (VPN variant only) |
| `qbittorrent-webui` | qBittorrent break-glass username/password (keys `username`, `password`) |
| `jellyfin-admin` | Jellyfin local administrator (keys `username`, `password`) |
| `shelfmark-oidc` | Authentik OIDC client for Shelfmark (keys `client-id`, `client-secret`) |
| `calibre-web-oidc` | Authentik OIDC client for Calibre-Web (keys `client-id`, `client-secret`) |
| `authentik-outpost` | Authentik outpost token (key `token`) |

The local admin passwords are only for break-glass access; normal Jellyfin and
qBittorrent access goes through Authentik. Read them with `kubectl -n media get
secret <name> -o jsonpath=...` when needed. Calibre-Web does not read a
Kubernetes Secret for OIDC: the `calibre-web-oidc` Secret is a hand-created copy
of the Authentik client credentials for the UI setup and recovery, and CWA
stores the values in `/config/app.db`.

ytdl-sub needs no Secret: the NRK subscriptions are public and live in the
`ytdl-sub-config` ConfigMap.

## Databases

The database-backed media applications use SQLite on their Ceph `nvme-rbd`
config volumes:

- Sonarr/Radarr/Prowlarr: `<app>.db` under `/config`
- Jellyfin: `/config/data/jellyfin.db`
- Seerr: `/config/db.sqlite3`
- Profilarr: `/config/data/profilarr.db`, with cloned profile repositories
  under `/config/data/databases`
- qBittorrent: its own settings database under `/config`
- Calibre-Web: `/config/app.db` for settings and users; the Calibre catalogue
  itself is `/data/books/calibre/metadata.db` on CephFS
- Shelfmark: its own SQLite database and cover cache under `/config`

Calibre-Web runs with `NETWORK_SHARE_MODE=true` because the Calibre library is
on CephFS: SQLite WAL is disabled for `metadata.db` and `app.db`, and the ingest
watcher polls instead of relying on inotify events from another pod. Only
Calibre-Web writes the library; Shelfmark opens `metadata.db` read-only for its
library check, and Jellyfin only reads the book files.

ytdl-sub has no database. It keeps a yt-dlp download archive named
`.ytdl-sub-<series>-download-archive.json` in each series folder under
`/data/ytdl-sub`; deleting it makes the next run treat every episode as new.

YugabyteDB was evaluated for Sonarr/Radarr/Prowlarr, but their
`DatabaseVersionParser` calls `.NET Version.Parse()` on YSQL's
`server_version` string (`15.12-YB-2026.1.3.0-b100`), which fails. They therefore
fall back to the supported SQLite backend. `yugabyte-init-v6` no longer creates
media roles or databases, and there is no `media-db` Secret.

## FlareSolverr

FlareSolverr runs as an internal-only service at
`http://flaresolverr.media.svc.cluster.local:8191`. It is used by Prowlarr as an
indexer proxy for Cloudflare-protected trackers. It has no Ingress and no SSO;
only cluster workloads can reach it.

Prowlarr's indexer proxy is configuration, not a Kubernetes resource, so it is
created through Prowlarr (Settings > Indexers > Indexer Proxies) or its API:

```sh
api=$(kubectl -n media exec deploy/prowlarr -- sh -c \
  'grep -o "<ApiKey>[^<]*" /config/config.xml | cut -d">" -f2')

kubectl -n media exec deploy/prowlarr -- sh -c "curl -sS -X POST \
  -H 'X-Api-Key: $api' -H 'Content-Type: application/json' \
  http://127.0.0.1:9696/api/v1/indexerproxy \
  --data '{"name":"FlareSolverr","implementation":"FlareSolverr","configContract":"FlareSolverrSettings","fields":[{"name":"host","value":"http://flaresolverr.media.svc.cluster.local:8191/"},{"name":"requestTimeout","value":60}],"tags":[]}'"
```

The image is pinned to FlareSolverr `v3.5.2`; update it with the other media
images when a newer release is available.

## Profilarr

Profilarr syncs quality profiles, custom formats, delay profiles and media
management settings from a profile database (TRaSH Guides, Dictionarry, ...)
into Sonarr and Radarr. It is an admin-only app and its own login is disabled
(`AUTH=off`); access is only through the Authentik proxy outpost. Do not create
an Ingress that points at the Profilarr Service directly, or the UI will be
reachable without authentication.

`ORIGIN` is set to `https://profilarr.glem.men` because SvelteKit validates the
request origin behind the reverse proxy. If the public hostname changes, update
it in `profilarr.yaml` as well as the Authentik provider.

The parser (`profilarr-parser`) backs the custom-format and quality-profile
testing features. It is internal-only at
`http://profilarr-parser.media.svc.cluster.local:5000`; syncing works without
it, but the testers return errors if the Deployment is down. Both images are
pinned to `2.3.1`; keep them on the same tag when updating.

Profilarr stores its SQLite database, cloned profile repositories, logs and
backups on the `profilarr-config` volume. The Arr API keys are stored in that
database, so the volume must be retained (the `media-config` StorageClass uses
`reclaimPolicy: Retain`).

To connect the Arr apps, add them under Settings > Instances:

| App | Internal URL |
|---|---|
| Sonarr | `http://sonarr.media.svc.cluster.local:8989` |
| Radarr | `http://radarr.media.svc.cluster.local:7878` |

Use the API key from each app's `config.xml`, for example:

```sh
kubectl -n media exec deploy/sonarr -- sh -c \
  'grep -o "<ApiKey>[^<]*" /config/config.xml | cut -d">" -f2'
```

Then link a database and sync the entities you want. The first sync can create
a lot of custom formats; review the changes in Profilarr before pushing them.

## Books

Shelfmark is the search and download front end; Calibre-Web Automated (CWA) is
the library manager. Downloads flow through one directory on the shared media
volume:

```
Shelfmark  ->  /data/books/ingest  ->  CWA ingest  ->  /data/books/calibre
                                                         |-> Jellyfin (Books library)
                                                         |-> Calibre-Web UI / OPDS
                                                         `-> Calibre desktop (stop CWA first)
```

CWA is the maintained Calibre-Web fork, not stock Calibre-Web. It is used
because it creates the Calibre library automatically, imports files dropped in
`/cwa-book-ingest`, and supports generic OIDC. Stock Calibre-Web needs a
pre-existing `metadata.db`, does not auto-import, and cannot log in through
Authentik without the reverse-proxy workaround.

The book data lives on the existing `media-data-ceph` claim, so it shares the
12TiB quota with the movie/TV library. Books are small compared with video, but
they now follow the same `cephfs-tempbulk` layout as the rest of the media
volume; the chapter below covers the volume and the small-file exception.

### Shelfmark

Shelfmark is pinned to `ghcr.io/calibrain/shelfmark:v1.8.0` and listens on
8084. It mounts the media claim at `/data`, so qBittorrent's download path is
exactly `/data/downloads`; it writes finished files to `/data/books/ingest`.
The config volume is `shelfmark-config-ceph`.

Shelfmark writes finished books to the ingest directory; it does not import
them itself. It opens `/data/books/calibre/metadata.db` read-only only to mark
books you already own in search results, controlled by
`LIBRARY_CHECK_CALIBRE_ENABLED=true`.

Do not enable hardlinks (`HARDLINK_TORRENTS`) or the "Rename and Organize"
destination mode: CWA modifies imported files and deletes them from the ingest
folder, and hardlinks would either be broken by that or keep the torrent data
alive unexpectedly. The default "Rename Only" mode is used.

### Calibre-Web

CWA is pinned to `crocodilestick/calibre-web-automated:v4.0.8`. It runs as
PUID/PGID 1000 and mounts:

| Container path | Media volume path | Purpose |
|---|---|---|
| `/config` | `calibre-web-config-ceph` | app.db, users, logs, processed-book backups |
| `/calibre-library` | `/data/books/calibre` | Calibre library and `metadata.db` |
| `/cwa-book-ingest` | `/data/books/ingest` | automatic ingest folder |

On a completely empty library CWA creates `metadata.db` itself. On CephFS that
would leave the new file owned by root, and `NETWORK_SHARE_MODE=true` makes CWA
skip its recursive chown. The `books-dirs` init container therefore creates the
two directories and copies CWA's empty `metadata.db` into place as uid 1000.
It also creates `user_profiles.json` as uid 1000, because the CWA init script
would otherwise create it as root. If `metadata.db` is ever created by hand as
root, `chown 1000:1000` it before CWA can write.

CWA keeps the originals of ingested files under `/config/processed_books` by
default. That is why `calibre-web-config-ceph` is 20Gi rather than the usual
2Gi. Disable that backup in the CWA settings if the volume fills up, or grow the
claim (`nvme-rbd` allows expansion).

The Calibre library is a normal Calibre library. To use Calibre desktop,
mount the media claim with `./scripts/mount-cephfs.py --pvc media-data-ceph -n
media` and open its `books/calibre` directory. Stop CWA first: two Calibre
writers on the same `metadata.db` will corrupt it, and CephFS is not a good
place for concurrent writers even though CWA runs with WAL disabled.

### Jellyfin

Jellyfin already mounts `media-data-ceph` read-only at `/data`. Add a **Books**
library for `/data/books/calibre` in the Jellyfin UI. Jellyfin reads the EPUB,
PDF and comic files from the Calibre folder layout; it does not use Calibre's
`metadata.db` for metadata. Calibre-Web remains the place to edit metadata and
covers. Jellyfin's periodic library scan picks up new CWA imports.

Jellyfin's config is split across two RBD claims:

| Mount | Claim | Size | Class | Contents |
|---|---|---|---|---|
| `/config` | `jellyfin-config-ceph-30gi` | 30Gi | `nvme-rbd` | SQLite database, metadata, trickplay, plugins, logs |
| `/config/data/subtitles` | `jellyfin-subtitles-ceph` | 100Gi | `fast-rbd` | extracted external subtitles |

The subtitles had grown to 57GiB and forced the old config claim to 70Gi. They
are sequential reads and tolerate the CMR pool, so they no longer consume NVMe
space. The split was copied and checksum-verified before the old 70Gi claim was
removed. The new config volume uses about 8.5GiB, and RBD volumes are
thin-provisioned, so 30Gi leaves room for database and trickplay growth. Keep
Jellyfin at one replica because both claims are `ReadWriteOnce` and the SQLite
database has a single writer.

### Bokami

Bokami is intentionally unchanged. It still runs in the `bokami` namespace and
reads its own `bokami-books-ceph` volume at `/app/books`; it does not see
`/data/books/calibre` yet. That is a namespace boundary: a pod can only mount a
PVC from its own namespace, and Jellyfin can only mount a PVC in `media`.

The follow-up, when Bokami should read the shared Calibre library, is to move
its Deployment into `media`, recreate its small data PVC there (or copy
`bokami-data-ceph`), mount `media-data-ceph` at `/data`, and set
`BOOKS_DIR=/data/books`. Bokami scans only one level, so it also needs a flat
view of the `Author/Title (id)` folders. A small init container or CronJob can
create one symlink per Calibre book folder:

```sh
for dir in /data/books/calibre/*/*/; do
  rel=${dir#/data/books/calibre/}
  name=$(printf '%s' "${rel%/}" | sed 's#/# - #g')
  ln -sfn "${dir%/}" "/data/books/$name"
done
```

Keep `BOOKS_DIR=/data/books`, not `/data/books/calibre`: Bokami resolves each
symlink and rejects book paths that end up outside `BOOKS_DIR`. Creating the
links inside `/data/books` keeps the target under the books root. Restart
Bokami (or run the job periodically) after new books are imported.

## ytdl-sub

ytdl-sub archives NRK series that are not available through Sonarr's
indexers. It is a yt-dlp wrapper: it downloads each season page, renames the
episodes into a Jellyfin layout and writes the metadata and artwork as sidecar
files. It has no web UI, Service, Ingress or Authentik provider.

| Series | NRK page | Seasons |
|---|---|---|
| Førstegangstjenesten | https://tv.nrk.no/serie/foerstegangstjenesten | 1-2 + Ekstramateriale |
| Monsen og nasjonalparkene | https://tv.nrk.no/serie/monsen-og-nasjonalparkene | 1-2 + Ekstramateriale |
| Med Monsen på villspor | https://tv.nrk.no/serie/monsen-paa-villspor | 1-4 + Ekstramateriale |
| Nytt på nytt | https://tv.nrk.no/serie/nytt-paa-nytt | 1999, 2011-2026 |
| Rådebank | https://tv.nrk.no/serie/raadebank | 1-3 + Ekstramateriale |
| Uti vår hage | https://tv.nrk.no/serie/uti-vaar-hage | 1-2 |
| Sámi Grand Prix | https://tv.nrk.no/serie/sami-grand-prix-tv | 2019, 2021-2026 + Ekstramateriale |
| Norske grønnsaker – sommersnutter | https://tv.nrk.no/serie/norske-groennsaker-sommersnutter | 1-4 |
| Canada på tvers | https://tv.nrk.no/serie/canada-paa-tvers | 1 |
| Distriktspolitiet | https://tv.nrk.no/serie/distriktspolitiet | 1 |
| Manndag | https://tv.nrk.no/serie/mann-dag | 1-2 |
| Flex | https://tv.nrk.no/serie/flex | 1 + Ekstramateriale |
| Verdens minste kommentatorboks | https://tv.nrk.no/serie/verdens-minste-kommentatorboks | 1-4 |

Everything is in the `ytdl-sub-config` ConfigMap (`ytdl-sub-config.yaml`),
mounted read-only at `/configs`:

- `config.yaml` - the custom Jellyfin TV collection preset. It is the upstream
  preset with `_episode_video_tags` removed and chapter embedding disabled, so
  ffmpeg never rewrites the finished file. It also sets the episode filename,
  subtitle naming and the NFO tags.
- `subscriptions.yaml` - the series, their seasons and the per-series genre,
  plot and rating.
- `cron` - the command the LinuxServer cron wrapper runs:
  `ytdl-sub --config /configs/config.yaml sub /configs/subscriptions.yaml`.

The container runs the cron schedule `15 4 * * *` (Europe/Oslo).
`CRON_RUN_ON_START=true` starts the first archive as soon as the pod is up, so
a fresh install does not wait for 04:15. A Git change to `config.yaml` or
`subscriptions.yaml` is picked up by the next run; a change to the `cron`
script itself needs a pod restart because an init container copies it to
`/config`, where the LinuxServer cron wrapper expects an executable file.

### Layout and metadata

The media PVC is mounted at `/media` and the library is `/media/ytdl-sub`.
Jellyfin mounts the same claim at `/data`, so add a **Shows** library for
`/data/ytdl-sub`. A series looks like:

```
Førstegangstjenesten/
  tvshow.nfo
  poster/season art when NRK provides it
  Season 01/
    Førstegangstjenesten - S01E01 - 1. Pilot - del 1 [MUHH35000119].mp4
    Førstegangstjenesten - S01E01 - 1. Pilot - del 1 [MUHH35000119].info.json
    Førstegangstjenesten - S01E01 - 1. Pilot - del 1 [MUHH35000119].nfo
    Førstegangstjenesten - S01E01 - 1. Pilot - del 1 [MUHH35000119]-thumb.jpg
    Førstegangstjenesten - S01E01 - 1. Pilot - del 1 [MUHH35000119].nb.vtt
  Season 00/                       Ekstramateriale (trailers and bonus clips)
```

- The `.nfo` files carry the title, plot, air date, season/episode, genre,
  content rating, year, studio (`NRK`), country and language.
- The `.info.json` files are yt-dlp's full metadata (description, thumbnail
  URLs, subtitles, formats). The filename matches the video basename and
  includes the yt-dlp ID in square brackets, which is the layout the
  `jellyfin-youtube-metadata-plugin` looks for. If that plugin is enabled for
  this library, put the NFO reader first in Jellyfin's local metadata reader
  order; see Troubleshooting.
- The `-thumb.jpg` files are episode thumbnails that Jellyfin reads natively.
  NRK has no channel avatar, so ytdl-sub may write a season poster but not a
  show `poster.jpg`; add `poster.jpg`/`fanart.jpg` to the series folder (or
  upload them in Jellyfin) if you want custom show art.
- Norwegian subtitles (`nb-ttv` from NRK) are written as `<video>.nb.vtt`.
- Episode numbers come from the NRK playlist order for the full-scan shows
  and Sámi Grand Prix. `Nytt på nytt` uses date-based numbers (`MMDD` plus a
  two-digit same-day index) because its year-seasons are listed newest first;
  a playlist index would renumber every episode when a new one airs. Season 0
  (Ekstramateriale) uses the upload date because those entries are individual
  program URLs with no playlist index.

### No transcoding or remuxing

ytdl-sub does not convert, remux or re-encode the media. No `file_convert`
plugin is configured, video tags and chapter embedding are disabled, and the
only ffmpeg step is yt-dlp merging NRK's separate HLS video and audio streams
into an `.mp4` (stream copy, same H.264/AAC codecs). Metadata lives in sidecar
files, not in the container.

### Adding series and seasons

Add a subscription under the `nrk_tv` or `nrk_tv_full_scan` key in
`subscriptions.yaml`. Each season is an `sNN_name`/`sNN_url` pair; the
collection preset supports up to 40 seasons. For example, when NRK starts the
2027 season of Nytt på nytt, add:

```yaml
s18_name: "2027"
s18_url: "https://tv.nrk.no/serie/nytt-paa-nytt/sesong/2027"
```

Use `nrk_tv` for newest-first season pages and `nrk_tv_full_scan` for
oldest-first pages. The full-scan preset disables `break_on_existing`: on an
oldest-first page yt-dlp would otherwise stop at episode 1 on every run and
never see newly published episodes at the end. The full-scan series are small
enough to rescan completely each day; Nytt på nytt and Sámi Grand Prix are
newest-first and keep the fast break-on-existing path (expired seasons are
still enumerated, but each season is a separate, small playlist).

NRK only serves this content from Norwegian addresses, and a season page can
list episodes that are not published yet ("Kommer om 14 dager") or have been
removed ("Ikke tilgjengelig lenger"). yt-dlp skips those; they are not errors.
Nytt på nytt's 1999 and 2011-2022 seasons are currently expired at NRK, so the
usable archive is 2023-2026 (about 115 episodes). The older seasons stay in
the config in case NRK republishes them.

The first archive is still sizeable: about 115 Nytt på nytt episodes plus
about 190 episodes of the other series. Expect roughly 250-450 GB at 1080p
(the 50 fps episodes are the larger ones). The media claim was grown by
3000Gi (about 3TB) for this library; see the capacity section below.

### Operations

The cron output goes to the container log (the LinuxServer stdout-logs mod
links `.cron.log` to stdout):

```sh
kubectl -n media logs deploy/ytdl-sub
```

To validate a change without downloading, run a dry run inside the pod:

```sh
kubectl -n media exec deploy/ytdl-sub -- \
  ytdl-sub --dry-run --config /configs/config.yaml sub /configs/subscriptions.yaml
```

Do not run a second real `ytdl-sub` process while cron is running: it can
download the same episode twice. The download archive is written after each
episode, so an interrupted run resumes where it stopped.

The image is pinned to `ghcr.io/jmbannon/ytdl-sub:2026.11.19`; update it with
the other media images. The container uses uid/gid 1000, writes to the media
volume as uid 1000, and keeps only cron state, logs and the LinuxServer
defaults on the `ytdl-sub-config-ceph` volume. `/tmp` is an emptyDir for
ytdl-sub's file locks.

## qBittorrent network modes

`qbittorrent.yaml` currently runs **direct mode**: the gluetun sidecar is
removed, so BitTorrent traffic uses the node's normal WAN path. This is a
throughput test to find out whether the Windscribe tunnel is the bottleneck.

The torrent port is fixed at **61775** and exposed on the dedicated MetalLB VIP
**192.168.6.97** (`qbittorrent-torrent`, TCP and UDP). Add these UniFi port
forwards:

| WAN port | Forward to |
|---|---|
| TCP 61775 | 192.168.6.97:61775 |
| UDP 61775 | 192.168.6.97:61775 |

The Web UI stays on the `qbittorrent` ClusterIP Service (8080) and is published
by Traefik at <https://torrent.glem.men>; it is not on the torrent VIP.

The WireGuard deployment is preserved in `qbittorrent-vpn.yaml`. To restore the
VPN, swap the resource in `kustomization.yaml`:

```diff
-  - qbittorrent.yaml
+  - qbittorrent-vpn.yaml
```

Both files run a small `network-mode` init container that sets
`Session\Interface` / `Session\InterfaceName` in `qBittorrent.conf` (empty for
direct mode, `tun0` for VPN mode), so switching modes does not require editing
the config PVC. The LoadBalancer Service lives in `qbittorrent.yaml`, so the
`.97` VIP is released when the VPN variant is selected.

## WireGuard

The WireGuard Secret is only needed by `qbittorrent-vpn.yaml`; it is unused in
direct mode. The configuration is never committed. Create the Secret from the
Windscribe profile. Remove the IPv6 `Address` and `::/0` allowed IP first if
the profile contains them; the cluster and pod network are IPv4-only. Keep the
private key, peer public key, preshared key, endpoint and IPv4 address.

```sh
kubectl -n media create secret generic qbittorrent-wireguard \
  --from-file=wg0.conf=./Windscribe-Oslo-Rakfisk-WG.conf \
  --dry-run=client -o yaml | kubectl apply -f -
```

Gluetun reads the file at `/gluetun/wireguard/wg0.conf`. Its custom provider
requires the `Endpoint` line to contain an IPv4 address, not a hostname. Resolve
`osl-433-wg.whiskergalaxy.com` once and put the address in the Secret:

```sh
getent ahostsv4 osl-433-wg.whiskergalaxy.com
# Endpoint = 79.127.150.99:443
```

The IP at the time of writing is `79.127.150.99`. If Windscribe changes the
server address or you regenerate the profile, update the Secret. If
`/dev/net/tun` is denied, set `privileged: true` on the gluetun container; the
namespace already permits it.

## Authentik

Create two groups in Authentik: `media-users` (normal viewers/requesters) and
`media-admins` (Sonarr/Radarr/Prowlarr/Profilarr/qBittorrent administrators,
plus Calibre-Web/Shelfmark administrators). Bind the Jellyfin application to
`media-users`, and the proxy applications to `media-admins`. Do not grant the
admin-only apps to `media-users`: the *arr apps and Profilarr run with their own
authentication disabled and trust the proxy. Seerr is not an Authentik
application; it keeps its own login. Bokami is not an Authentik application
either; it keeps its built-in reader/admin passwords.

Create an outpost named `glemmen-media` of type Proxy with these providers:

| Application | Provider type | External host | Internal host |
|---|---|---|---|
| Sonarr | Proxy | https://sonarr.glem.men | http://sonarr.media.svc.cluster.local:8989 |
| Radarr | Proxy | https://radarr.glem.men | http://radarr.media.svc.cluster.local:7878 |
| Prowlarr | Proxy | https://prowlarr.glem.men | http://prowlarr.media.svc.cluster.local:9696 |
| Profilarr | Proxy | https://profilarr.glem.men | http://profilarr.media.svc.cluster.local:6868 |
| qBittorrent | Proxy | https://torrent.glem.men | http://qbittorrent.media.svc.cluster.local:8080 |

The outpost is deployed by this Kustomization, not by an Authentik service
connection. Copy its token into the `authentik-outpost` Secret and restart the
outpost:

```sh
kubectl -n media create secret generic authentik-outpost \
  --from-literal=token='<outpost token>'
kubectl -n media rollout restart deploy/authentik-outpost
```

For Jellyfin, reuse the existing `jellyfin` OAuth2/OpenID provider (or create a
new confidential provider) and add the redirect URI:

```
https://jellyfin.glem.men/sso/OID/redirect/authentik
```

Install the SSO-Auth plugin from
`https://raw.githubusercontent.com/k0lin/jellyfin-plugin-sso/manifest-release/manifest.json`
(plugin >= 5.1 for Jellyfin >= 12), add an OIDC provider with issuer
`https://auth.blalange.org/application/o/jellyfin/`, the client ID/secret, and
the redirect URI above. Map `media-admins` to Jellyfin administrators and
`media-users` to normal users. Keep a local Jellyfin administrator as a
break-glass account.

Seerr is exposed directly rather than through the outpost because it has its
own login page. The stable image has no native OIDC, so users sign in with
their Jellyfin or local Seerr account. The `preview-new-oidc` image adds OIDC
but is not recommended for production.

Calibre-Web and Shelfmark are also exposed directly: both have native OIDC
support, so they do not use the proxy outpost. Create two OAuth2/OpenID
providers in Authentik:

| Application | Slug | Redirect URI |
|---|---|---|
| Calibre-Web | `calibre-web` | `https://calibre.glem.men/login/generic/authorized` |
| Shelfmark | `shelfmark` | `https://shelfmark.glem.men/api/auth/oidc/callback` |

Use confidential clients, select a signing key on each provider, and bind both
applications to `media-users` and `media-admins`. An Authentik provider without
a signing key serves an empty JWKS document, which both apps reject with an
authentication error. The `profile` scope must include the `groups` claim; both
apps use it to map `media-admins` to their administrator role.

Shelfmark reads the client ID and secret from a hand-created Secret, so create
it before the Deployment starts. The Calibre-Web provider's credentials are
also kept in a hand-created Secret for the UI setup and recovery; CWA does not
read that Secret itself.

```sh
kubectl -n media create secret generic shelfmark-oidc \
  --from-literal=client-id='<client id>' \
  --from-literal=client-secret='<client secret>'

kubectl -n media create secret generic calibre-web-oidc \
  --from-literal=client-id='<client id>' \
  --from-literal=client-secret='<client secret>'
```

The Deployment sets `DISABLE_LOCAL_AUTH=true`, so Shelfmark has no local
password login: the first `media-admins` user who signs in through Authentik
becomes the administrator. The OIDC discovery URL is
`https://auth.blalange.org/application/o/shelfmark/.well-known/openid-configuration`.

Calibre-Web stores its OIDC settings in `/config/app.db`, not in a Kubernetes
Secret. After the first start, open <https://calibre.glem.men>, sign in with the
default `admin`/`admin123`, change the local admin password immediately, then go
to **Admin -> Basic Configuration -> OAuth** and set:

| Setting | Value |
|---|---|
| Login type | Use OAuth (requires HTTPS) |
| OAuth Metadata URL | `https://auth.blalange.org/application/o/calibre-web/.well-known/openid-configuration` |
| Client ID / Client Secret | from the `calibre-web-oidc` Secret |
| OAuth Redirect Host | `https://calibre.glem.men` |
| Username field | `preferred_username` |
| Email field | `email` |
| OAuth group for admin | `media-admins` |
| Scopes | `openid profile email` |

Save the settings, restart CWA if it asks, and test the SSO login. The local
`admin` account remains useful as break-glass access; disable standard login in
the same screen once OIDC is confirmed. If the 20Gi config volume is recreated,
the OAuth settings and users are lost and must be entered again.

## CephFS capacity and backups

The media library is `media-data-ceph`, a 12000Gi (about 11.7TiB)
`ReadWriteMany` claim on the `fast-fs` StorageClass. It was grown from 2300Gi
for the ytdl-sub NRK archive and the later media growth, and from 10000Gi to
12000Gi for the final migration passes. The claim is still provisioned on `fast-fs`, so
its CephFS subvolume was created with `cephfs-fast` as the first data pool.
Placement is controlled by the directory layout, not the StorageClass: after
the migration the subvolume root points at `cephfs-tempbulk`, so new files land
on the EC 4+2 pool. `ceph fs subvolume info` still reports
`data_pool: cephfs-fast`; that is the subvolume's first data pool, not the
current directory layout. The book library and CWA ingest folder live under
`/data/books` on the same claim and now follow the same layout. The 12000Gi
request is a logical CephFS quota: it counts every file in the tree regardless
of pool, so it must cover the whole library. A PVC resize only raises that
quota; the pool that holds the bytes still needs the physical space.

The temporary capacity tier is `tempbulk`, an EC 4+2 (`k=4`, `m=2`) data pool
on the same CMR OSDs, attached to the same `cephfs` filesystem. The
StorageClass is also `tempbulk`; the actual Ceph pool is `cephfs-tempbulk`. It
is intentionally not called `bulk`, because the glemmen80 24 × 12 TB disks
will get a separate `bulk`/`bulk-fs` tier later. EC uses 1.5x raw space instead
of 2x for RF2. The filesystem metadata pool remains `cephfs-metadata` on the
NVMe OSDs with RF2 and `failureDomain: host`; CephFS metadata pools are
per-filesystem, so a separate RF2/OSD metadata pool on CMR would require a
second filesystem and a second MDS. The existing filesystem is what makes a
low-space, in-place migration possible.

The media subvolume root and the `downloads`, `media`, `ytdl-sub` and `books`
directories point at `cephfs-tempbulk`, so new files (including book imports)
land on EC. Existing files keep their current pool until a transcoder pass
moves them. The transcoder's 1 MiB floor leaves existing tiny sidecars and files
below that threshold on `cephfs-fast`; files below about 600 KiB cannot be moved
to EC by the tool at all. New files written after the switch follow the
directory layout regardless of size.

With `failureDomain: osd`, `tempbulk` tolerates any two OSD failures but not
necessarily a whole glemmen60 failure: glemmen60 holds six of the twelve CMR
OSDs, so one host failure can take out more than two chunks of a PG. A
host-level EC pool would survive that, but would leave the six glemmen60 OSDs
underused because the other five CMR hosts have one OSD each. That is the
capacity/durability trade-off; the media library is re-downloadable and this
is the temporary tier.

### Capacity math

Before the migration, `cephfs-fast` held about 9.5TiB stored, which is about
19TiB raw at RF2. EC 4+2 stores the same logical data in about 14.25TiB raw, so
a completed migration frees roughly **4.75TiB** of CMR raw capacity. The catch is
that a normal full copy needs the destination data before the source is
deleted: another ~14.25TiB raw. At the start the CMR tier had only ~1.6TiB
free (92.77% used), so **do not use `pv-migrate`, `rsync` or `cp` for this
migration**. It
will fill the cluster.

The CephFS transcoder instead copies a bounded number of files concurrently,
verifies each, and atomically renames the new inode over the old path. Peak
staging is roughly `THREADS` × the largest file in the pass in logical bytes;
the EC pool consumes about 1.5x that in raw space. The largest media file is
currently a ~92GB remux, so eight concurrent copies stage about 736GB logical
(~1.1TB raw) in the EC pool. That fits, but it is why the unlimited pass uses
fewer threads than the smaller bands. Before the migration the fullest CMR OSD
was at ~94.6% and Ceph's `full_ratio` is 95%, so **do not start with the largest
files**. The staged passes below free space with smaller files first.

### Migrating to `tempbulk`

This is an online, path-preserving migration. Jellyfin can keep serving reads.
qBittorrent, Sonarr and Radarr should be stopped or paused for the first
passes so they do not hold old inodes open or import new hardlinks while the
walk is in progress; restart them after the final sweep to make sure they
reopen the new files. The transcoder also skips files that are open for write
or younger than `min_age_days`, so a sweep can run while they are live.

> **Run the transcoder close to the cluster.** The walk reads and rewrites
> about 9.5 TiB of data, and an EC 4+2 write sends roughly 1.5x the file size
> to the OSDs. Do not run it from a laptop, over the internet/VPN, or from a
> workstation with a slow link. This runbook uses an in-cluster Job pinned to a
> CMR node, on the same `192.168.6.0/24` network as the mons/OSDs. A local
> mount on a low-bandwidth machine is fine for read-only inspection, not for
> the migration.

Prerequisites:

- `tempbulk` exists in Ceph, with `allow_ec_overwrites=true` (Rook sets this
  automatically for a CephFS EC data pool). The Ceph pool is `cephfs-tempbulk`.
- A CephX user with the `p` capability, because the transcoder sets file
  layouts. `client.cephfs-transcoder` has been created with
  `mds allow rwp`, `mon allow r`, `mgr allow r` (the Job reads
  `ceph osd df` for its safety threshold) and `osd allow rw tag cephfs data=*`.
- The user's key must be a legacy `aes` key. Ceph 20 creates `aes256k` keys
  (`Ag...`) by default, and the kernel client rejects them as
  `secret is not valid base64`. Rotate once and expect
  `AUTH_INSECURE_CLIENT_KEY_TYPE` until the user is removed:

  ```sh
  kubectl -n rook-ceph exec deploy/rook-ceph-tools -- \
    ceph auth rotate client.cephfs-transcoder --key-type aes
  ```

- A CMR node with the `ceph` kernel module, pinned through `nodeName`. The Job
  uses `hostNetwork` and `privileged` so it can call `mount -t ceph`.
  `ceph-fuse` is not enough: the transcoder refuses a FUSE mount because its
  removal session reads `/proc/self/mountinfo`. The example pins `glemmen130`.
- The upstream transcoder pinned to commit `c521860`. The 355 KB script goes
  into a ConfigMap; do not run it from the CephFS volume.

Create the Secret with the FSID, the monitor IPs and the rotated key:

```sh
fsid=$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.ceph.fsid}')
mons=$(kubectl -n rook-ceph get configmap rook-ceph-mon-endpoints \
  -o jsonpath='{.data.data}' | tr ',' '\n' | cut -d= -f2 | cut -d: -f1 | paste -sd,)
key=$(kubectl -n rook-ceph exec deploy/rook-ceph-tools -- \
  ceph auth get-key client.cephfs-transcoder)
kubectl -n media create secret generic cephfs-transcoder \
  --from-literal=fsid="$fsid" --from-literal=mon_host="$mons" \
  --from-literal=key="$key" \
  --dry-run=client -o yaml | kubectl apply -f -
```

`mon_host` is a comma-separated list in `/etc/ceph/ceph.conf`, which the kernel
client accepts. Do not pass the same list as the `mon_addr=` mount option:
`mount.ceph` splits that option on commas and fails. Let the Job read
`ceph.conf` instead.

Put the pinned script in a ConfigMap:

```sh
git clone https://github.com/anthonyeleven/vcephfs_transcoder \
  /tmp/vcephfs_transcoder
git -C /tmp/vcephfs_transcoder checkout c521860
kubectl -n media create configmap vcephfs-transcoder-script \
  --from-file=vcephfs_transcoder.py=/tmp/vcephfs_transcoder/vcephfs_transcoder.py \
  --dry-run=client -o yaml | kubectl apply -f -
```

The Job manifest is `flux/apps/media/migration/tempbulk-job.yaml`. It is not in
`kustomization.yaml`; apply it by hand. It mounts the filesystem root and walks
`downloads`, `media`, `ytdl-sub` and `books` in one invocation so every hardlink
is visible. Its live tunables stay in `/etc/tc/tc_cephfs.conf` on the container
layer: `min_age_days = 2` and `threads`, which the Job sets from the `THREADS`
environment variable (default 12; use 8 for the >32G pass). `min-size` is
1 MiB, so subtitles, NFO/JPG sidecars and existing files below that threshold
stay on the replicated pool during the migration; the Calibre database and book
files above 1 MiB move with the rest, and files written after the layout switch
follow the directory layout regardless of size. The prune
regex is the transcoder's default list plus `incomplete`, which skips
qBittorrent's active download area.

Stop the writers before the first pass; leave Jellyfin running for playback:

```sh
kubectl -n media scale deploy/qbittorrent deploy/sonarr deploy/radarr \
  deploy/ytdl-sub deploy/shelfmark deploy/calibre-web --replicas=0
```

Start with a five-file canary. It exercises the full replace path (a dry run
does not), and verifies the hardlink handling before a full pass:

```sh
# Set MAX_FILES to "5" in the manifest; MAX_SIZE is already "256M".
kubectl -n media delete job tc-tempbulk --ignore-not-found
kubectl apply -f flux/apps/media/migration/tempbulk-job.yaml
kubectl -n media wait --for=jsonpath='{.status.conditions[?(@.type=="Complete")].status}'=True \
  job/tc-tempbulk --timeout=600s
kubectl -n media logs job/tc-tempbulk --tail=100
```

Delete the Job before each rerun; the name is fixed. Then clear `MAX_FILES`
and run the staged passes from smallest to largest: `256M`, `2G`, `8G`, `32G`,
then an empty `MAX_SIZE` for the remainder. Set `THREADS=12` for the `256M`
through `32G` passes and `THREADS=8` for the unlimited pass: peak staging is
roughly `THREADS` × the largest file, so twelve 8G copies need ~96GB while
eight 92GB remuxes need ~736GB, against roughly 1TiB of logical EC-pool
headroom. Start with 256M because free space is only tens of GiB: a
2x-replicated source file frees twice its size while its EC 4+2 replacement
takes 1.5x, so each small file increases headroom. The larger files come after
the small pass has built it. The config is polled every 10s, so `threads` can
be tuned on a running Job: 12 gave about 120MiB/s on the 8G band, while 16
raised OSD latency and did not improve throughput.

The Job watches `ceph osd df` every two minutes and sends SIGTERM at 94.90%
utilization, below the 95% `full_ratio`; the transcoder finishes the in-flight
copy, cleans its staging directory and exits. Check `ceph df`,
`ceph osd df tree` and `ceph health detail` after each pass. Do not start a
second transcoder on the same filesystem.

The walk logs `Deferring ... due to hardlinks (1 link(s) left)` for the first
name of each pair; that is normal. With `--process-hardlinks` it waits until
all names are seen, copies the inode once, then relinks and renames every name.
A file with links outside the walked roots is deferred forever; add the missing
root or leave it on `cephfs-fast`. Files modified within `min_age_days` are
skipped (61 at the first pass), which also hides the second name of a recently
imported hardlink pair. After the last pass, let them age and re-apply the Job
once with `min_age_days = 1` (the minimum) to catch them; do not lower the
guard while qBittorrent or the *arr apps are writing.

After the final sweep, switch the layout so new files keep landing on
`cephfs-tempbulk`. Stop the media writers first, then run the one-off Job:

```sh
kubectl -n media scale deploy/qbittorrent deploy/sonarr deploy/radarr \
  deploy/ytdl-sub deploy/shelfmark deploy/calibre-web --replicas=0
kubectl -n media delete job tc-layout-switch --ignore-not-found
kubectl apply -f flux/apps/media/migration/layout-switch-job.yaml
kubectl -n media wait --for=condition=complete job/tc-layout-switch --timeout=900s
kubectl -n media logs job/tc-layout-switch
```

The Job rewrites the subvolume root and every explicit directory layout to
`cephfs-tempbulk`, including `books`, then creates a tiny test file in the root,
`downloads`, `media`, `ytdl-sub` and `books` and verifies its
`ceph.file.layout.pool`. Existing files are not rewritten; the directory layout
only controls new files. The `media-data-ceph` claim remains on the `fast-fs`
StorageClass; CephFS layouts are per-file, so the class name does not dictate
where the data lives. New claims that should start on EC can use the `tempbulk`
class.

The layout switch does not change the logical CephFS quota. The subvolume was
98.9% full at 10000Gi, so the manifest now requests 12000Gi. Apply the PVC
manifest and let the CSI driver resize the subvolume before restarting the
writers:

```sh
kubectl apply -f flux/apps/media/media-pvc.yaml
kubectl -n media get pvc media-data-ceph
```

Then restart the writers and verify a new file from each app lands on
`cephfs-tempbulk` (`getfattr -n ceph.file.layout.pool`). Start
qBittorrent/Sonarr/Radarr once so they drop old inodes, and play a few titles
in Jellyfin:

```sh
kubectl -n media scale deploy/qbittorrent deploy/sonarr deploy/radarr \
  deploy/ytdl-sub deploy/shelfmark deploy/calibre-web --replicas=1
```

The migration completed on 2026-12-14. The staged passes moved 1862 files
(hardlink groups counted once, about 9.4TiB) with 0 failures, 0 changed
during processing and 0 hardlink skips; a final `min_age_days = 1` sweep
caught the last hardlink pair. `cephfs-fast` fell from about 9.5TiB stored to
about 168GiB. The media volume's only remaining files are the 1702 existing
sidecars below the 1MiB floor; new files of any size follow the
`cephfs-tempbulk` directory layout. The pool later measured about 222GiB
because other `fast-fs` claims (the sftpgo homes, netbox media and bokami
books volumes) and qBittorrent's resumed partial inodes also live there. With
the media library gone, the autoscaler's floor for `cephfs-fast` is 64 PGs
rather than the 512 it needed at 8.3TiB; see the Rook README's PG sizing
section.

When the glemmen80 24 × 12TB disks and SAS HBA are installed, add them as a
separate `bulk` device class and a new EC 8+2 data pool, and expose it under a
new `bulk`/`bulk-fs` class. Do not reuse the `tempbulk` name for that tier.

The original migration copied the qBittorrent downloads and the existing Hærry
Pot movie with rsync, verified the file sizes and skipped unreadable source
files. The media Deployments were then switched to `media-data-ceph`; the old
SeaweedFS cluster and its volumes were removed once the copy was verified.
Media is re-downloadable and is not backed up off cluster. The Calibre
catalogue (`metadata.db`) and the CWA configuration are not re-downloadable and
have no off-cluster backup yet; back them up before rebuilding the book
volumes.

### Library import and hardlinks

The rest of the library was re-imported from `/data/downloads` with Radarr and
Sonarr using `DownloadedMoviesScan` / `DownloadedEpisodesScan` and
`importMode: copy`. Both apps have `copyUsingHardlinks` enabled, so the import
created hardlinks in `/data/media` rather than copies. The media files share
inodes with the qBittorrent downloads, which is why both directories can be
used at the same time without doubling Ceph usage:

```sh
# Hardlinks are counted once when both paths are passed to du.
# downloads ~2.0T + media ~50G (the unique Hærry Pot file)
du -sh /data/downloads /data/media
```

Two releases are still RAR-only and were not imported because extracting them
would create a second copy and break seeding:

- `Charterfeber.SE.S01.SWEDiSH.1080p.WEB.h264-OLLONBORRE` (Sonarr 0/206)
- `Key.And.Peele.S04.NORDiC.1080p.WEB.x264-PE2PE`

The higher-quality `Foundation (2021) ... HONE` releases were imported; the
smaller duplicate `Vyndros` sets remain in downloads. The English `Once Upon a
Time... Man` Bluray set was imported; the multi-series French `Il Etait Une
Fois` pack remains in downloads. Radarr still reports missing movies only where
there is no complete download (Kung Fu Panda 2/3, Porco Rosso, The Hunger
Games: Mockingjay Parts 1/2 and Sunrise on the Reaping) or the torrent is
incomplete (`Alibi.com`, `Alibi.com 2`).

Some old SeaweedFS EC volumes had corrupt metadata and could not be read; the
rsync job logs those files and skips them. Re-download them through qBittorrent
if the corresponding media is still wanted.

The CMR `tempbulk` EC 4+2 pool is the temporary capacity tier; use the runbook
above rather than waiting for glemmen80. Do not keep growing `fast-fs`.

## Errored downloads

qBittorrent can leave torrents in the `error` state after gluetun reconnects or
a transient tracker/disk failure. The `qbittorrent-resume-errored` CronJob runs
every 15 minutes, asks `/api/v2/torrents/info?filter=errored` for the torrent
hashes and resumes them with `/api/v2/torrents/start`. It reaches the
ClusterIP Service from a pod IP in `10.42.0.0/16`, which is in qBittorrent's
Web UI authentication bypass subnet, so it needs no credentials.

The script builds the URL from `QBITTORRENT_SERVICE_HOST` and
`QBITTORRENT_SERVICE_PORT`, which kubelet injects for the same-namespace
Service, so the first hop does not depend on CoreDNS. `QBITTORRENT_URL` is
still accepted as an override for manual runs. Curl uses `--retry-all-errors`
so transient DNS/connection failures are retried instead of being masked, and
`set -e` plus `--fail-with-body` make a failed API call exit nonzero.

qBittorrent 5.x renamed the old `/api/v2/torrents/resume` endpoint to
`/api/v2/torrents/start`; the old endpoint returns `404 Endpoint does not
exist` on 5.3.0. The CronJob is pinned to the 5.x image, so it uses `start`.
If the image is ever downgraded below 5.0, switch the script back to `resume`.

To trigger it without waiting for the next run:

```sh
kubectl -n media create job --from=cronjob/qbittorrent-resume-errored resume-now
kubectl -n media logs -f job/resume-now
```

## First-run configuration

1. **qBittorrent**: the template already configures `/data/downloads`,
   `/data/downloads/incomplete`, interface `tun0` (gluetun names its VPN interface tun0), host-header validation off,
   and the `10.42.0.0/16` authentication bypass. Verify these in
   Options > Downloads/Web UI. The permanent Web UI password is in the
   `qbittorrent-webui` Secret (`username`/`password`); use it if you need the
   direct-login break-glass page. UPnP/NAT-PMP is disabled.
2. **Prowlarr**: add indexers, then add Sonarr and Radarr as applications and
   sync. Use `http://sonarr.media.svc.cluster.local:8989` and
   `http://radarr.media.svc.cluster.local:7878` if you configure them manually.
3. **Sonarr/Radarr**: add qBittorrent at `http://qbittorrent.media.svc.cluster.local:8080`
   (any username/password works because of the subnet whitelist), set the root
   folders to `/data/media/tv` and `/data/media/movies`, and confirm downloads
   are imported from `/data/downloads`.
4. **Jellyfin**: the local `admin` account is already created; its password is
   in the `jellyfin-admin` Secret. Add libraries for `/data/media/movies`,
   `/data/media/tv`, `/data/ytdl-sub` (Shows) and `/data/books/calibre`
   (Books). The SSO-Auth 5.1.1 plugin is already installed under
   `/config/plugins/SSO-Auth` and configured with the `authentik` OIDC provider
   (issuer `https://auth.blalange.org/application/o/jellyfin/`, redirect
   `https://jellyfin.glem.men/sso/OID/redirect/authentik`). If you rebuild the
   config volume, reinstall the plugin from the K0lin manifest and re-add the
   provider with `POST /SSO/OID/Add/authentik`.
5. **Seerr**: add Jellyfin at `http://jellyfin.media.svc.cluster.local:8096`,
   then add Sonarr and Radarr with their API keys.
6. **Profilarr**: add Sonarr and Radarr under Settings > Instances with the
   internal URLs above and their API keys, then link a profile database and
   sync. Do this after Prowlarr has added the indexers and the Arr apps are
   otherwise configured.
7. **ytdl-sub**: nothing to create. The subscriptions are in Git and the cron
   job runs on pod start. Add the Jellyfin Shows library for `/data/ytdl-sub`
   (step 4), enable the built-in NFO metadata reader, and check the first run
   with `kubectl -n media logs -f deploy/ytdl-sub`. The NRK archive is large;
   let the first run finish before adding more series.
8. **Calibre-Web**: create the Authentik provider and configure OIDC in the CWA
   UI as described under Authentik. Open <https://calibre.glem.men>, sign in
   with `admin`/`admin123`, change the password, then verify that
   `/calibre-library/metadata.db` exists and that the library path in the UI is
   `/calibre-library`. Do not point CWA's ingest setting at the library folder;
   Shelfmark writes to `/data/books/ingest` and CWA consumes it.
9. **Shelfmark**: create the `shelfmark-oidc` Secret and the Authentik provider
   before the pod starts, then sign in at <https://shelfmark.glem.men> with a
   `media-admins` user. In Settings add qBittorrent at
   `http://qbittorrent.media.svc.cluster.local:8080` (empty credentials; the
   pod subnet is in the Web UI bypass list) and Prowlarr at
   `http://prowlarr.media.svc.cluster.local:9696` with its API key. Verify that
   the destination is `/data/books/ingest`, the download path is
   `/data/downloads`, and hardlinks are off. Test one direct download and watch
   CWA import it into `/data/books/calibre`.

## Troubleshooting

- `media-data-ceph` Pending: check `kubectl -n rook-ceph get cephcluster` and
  the CephFS CSI controller/node pods. The media Kustomization waits for the
  claim.
- `qbittorrent-torrent` has no external IP or `.97` does not answer: check
  `kubectl -n media get svc qbittorrent-torrent` and MetalLB. The service uses
  `externalTrafficPolicy: Local`, so the VIP follows the qBittorrent pod's node.
- qBittorrent is not connectable in direct mode: confirm UniFi forwards **both**
  TCP and UDP 61775 to `192.168.6.97`, and that qBittorrent's listen port is
  61775. The `network-mode` init container should leave `Session\Interface`
  empty.
- gluetun restarting: check its log for `/dev/net/tun`, endpoint DNS or
  WireGuard handshake errors. The `media` namespace is privileged, so
  `privileged: true` is a valid fallback.
- gluetun's startup probe fails with `context deadline exceeded` and the
  container is killed about every five minutes: its firewall defaults to
  `INPUT DROP`, and `FIREWALL_INPUT_PORTS` must include **both** `8080` (Web UI)
  and `9999` (health server) or kubelet cannot reach the probes.
- gluetun loops on `adding IPv4/IPv6 rule ... file exists`: a previous container
  in the shared pod network namespace left the `table 51820` rules behind. Keep
  `strategy: Recreate` and the `postStart` hook that deletes the IPv4 and IPv6
  rules. Gluetun's own OOM kill (a 256Mi limit is too small during blocklist
  download) also leaves the rules behind, so keep the 512Mi limit.
- qBittorrent shows the Authentik page but then its own login: add
  `10.42.0.0/16` to the Web UI subnet whitelist.
- qBittorrent says `The configured network interface is invalid`: use `tun0`,
  not `wg0`. Gluetun creates the WireGuard tunnel as `tun0` inside the pod.
- qBittorrent keeps restarting with `OOMKilled`: do not use a build with
  libtorrent 2.1.x. qBittorrent 5.3.0 with libtorrent 2.1.2 leaks memory while
  downloading ([qbittorrent/qBittorrent#25202](https://github.com/qbittorrent/qBittorrent/issues/25202)).
  The image is pinned to the 2.0.15 build; bump it only after the upstream
  issue is fixed and verified.
- Sonarr/Radarr/Prowlarr report `Version string portion was too short or too
  long` or `Failed to load system status`: they are connecting to YSQL. They
  must use SQLite; there is no `media-db` Secret. If an old Deployment still
  has `*__POSTGRES__*` env vars, remove them and recreate the Deployment
  (`kubectl -n media delete deploy <app>` then re-apply), because a normal
  `kubectl apply` can retain env entries owned by another manager.
- ytdl-sub downloads at 480p or stops with `downloaded at a low resolution ...
  you've probably been throttled`: NRK rate-limited the run. The resolution
  assert stops the archive rather than filling it with bad copies; wait a few
  hours and run again. Set `enable_resolution_assert: False` only if low
  resolution is acceptable.
- ytdl-sub logs `Ikke tilgjengelig lenger` or `Kommer om ... dager`: the season
  page lists an episode that has been removed or is not published yet. yt-dlp
  skips it; no action is needed.
- ytdl-sub reports `No files changed` for every series: the yt-dlp download
  archive already contains those episodes. Delete
  `.ytdl-sub-<series>-download-archive.json` in the series folder to force a
  re-check, or confirm the ConfigMap still has the expected `sNN_url` entries.
- Jellyfin shows every ytdl-sub episode in Season 1: the
  `jellyfin-youtube-metadata-plugin` local episode provider always reports
  season 1. Put the built-in NFO reader (or `Local Metadata`) before
  `YoutubeMetadata` in the `/data/ytdl-sub` library's local metadata reader
  order, or disable YoutubeMetadata for that library; the generated `.nfo`
  files contain the correct season and episode. The `.info.json` sidecars are
  still written for the plugin.
- A new Nytt på nytt or Sámi Grand Prix year is missing: add the next
  `sNN_name`/`sNN_url` pair under that subscription and commit. The season page
  is not discovered automatically, and the collection preset supports up to 40
  seasons.
- A ConfigMap edit is not visible yet: the file is mounted read-only at
  `/configs` and Kubernetes can take about a minute to update it. The next
  cron run reads the new file; a manual `kubectl -n media rollout restart
  deploy/ytdl-sub` is the reliable option.
- `calibre-web` stays in `ContainerCreating` with `failed to create subPath
  directory`: `/data/books/calibre` or `/data/books/ingest` is missing. The
  qBittorrent `media-dirs` init container creates them, but a qBittorrent pod
  that predates this change has not run it yet. Create them manually:
  `kubectl -n media exec deploy/qbittorrent -- mkdir -p /data/books/calibre /data/books/ingest`.
- Calibre-Web reports `database is locked` or cannot write `metadata.db`: check
  the file owner. With `NETWORK_SHARE_MODE=true`, CWA does not chown the
  library. Run `kubectl -n media exec deploy/calibre-web -- chown 1000:1000
  /calibre-library/metadata.db` (the container runs as root, so this works), or
  recreate the library with the `books-dirs` init container.
- Calibre-Web's OIDC login loops or redirects to the wrong host: set **OAuth
  Redirect Host** to `https://calibre.glem.men` in the CWA OAuth settings and
  confirm `TRUSTED_PROXY_COUNT=1` is set. The Authentik redirect URI must be
  exactly `https://calibre.glem.men/login/generic/authorized`, and the provider
  must have a signing key selected.
- Shelfmark's OIDC login builds an `http://` redirect URI or rejects the
  token: `FORWARDED_ALLOW_IPS="*"` and `SESSION_COOKIE_SECURE=true` are set in
  the Deployment so Gunicorn trusts Traefik's `X-Forwarded-Proto`. If the
  problem persists, confirm Traefik sends that header and that the Authentik
  redirect URI is `https://shelfmark.glem.men/api/auth/oidc/callback`.
- Shelfmark signs in but the user has no admin rights: the Authentik provider
  must include the `groups` claim, and the user must be in `media-admins`.
  Check the token with Authentik's preview or add a group scope mapping.
- Shelfmark downloads stay in `/data/books/ingest`: check
  `kubectl -n media logs deploy/calibre-web` for the ingest service. CWA must
  have `NETWORK_SHARE_MODE=true` (polling watcher) and the file must be a format
  CWA imports. Do not drop files directly into `/calibre-library`.
- Shelfmark's Chromium exits with an out-of-memory error: the standard image
  needs about 2GiB for Direct Download. The limit is 3Gi; check the pod memory
  and the node's free memory before lowering it, or use the Lite image and an
  external resolver.
- Jellyfin's Books library is empty: the library path is
  `/data/books/calibre`, CWA must have imported at least one book, and Jellyfin
  scans the library periodically. Check that Jellyfin still mounts
  `media-data-ceph` at `/data` read-only.
- Bokami does not see the new books: expected. It is still on its separate
  `bokami-books-ceph` volume. See the Books section for the follow-up.
