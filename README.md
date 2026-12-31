# tailscale-services

Hardened Docker Compose stack running **Tailscale**, **AdGuard Home**, **RustDesk (`hbbs` + `hbbr`)**, **Egress Guard**, **Hermes AI Agent**, **Immich**, **Rclone Manager**, **MoneyEasy**, and **Golink** inside a private Tailscale WireGuard mesh.

## Services

- **Zero host app ports:** Only `41642/udp` is published (pins WireGuard without colliding with a host `tailscaled` on `41641`). Tailscale Serve terminates tailnet-only HTTPS via [`config/serve.json`](config/serve.json) (`AllowFunnel: false`) and proxies through [`config/Caddyfile`](config/Caddyfile) to each app network.
- **Shared namespace with firewall rules:** Only `adguardhome`, `rustdesk-*`, and `caddy` share `network_mode: "service:tailscale"`. [`scripts/tailscale-entrypoint.sh`](scripts/tailscale-entrypoint.sh) enforces `APP_BRIDGE_INPUT` (blocks NEW inbound connections from internal app bridges to AdGuard `:53` and RustDesk) plus per-UID `iptables`/`ip6tables` egress rules for `rustdesk-*` (UID `10001`: `lo` + `tailscale0`), `caddy` (UID `10002`: `lo` + internal bridge backend ports only, blocking `tailscale0` and external/LAN routes), and `adguardhome` (UID `10003`: `lo`, `tailscale0`, fixed Quad9/Cloudflare DNS IPs, and internal `egress-guard:3128`).
- **Isolated app networks:** `hermes`, `immich-server`, `rclone-manager`, and `moneyeasy` run on `internal: true` per-app bridges with no `tailscale0` or direct internet route. `hermes`, `rclone-manager`, and `moneyeasy` reach allowlisted domains only via `egress-guard`; `immich-server` stays air-gapped on `immich-net` (with Postgres and Valkey on `immich-internal`), while `immich-machine-learning` reaches HuggingFace via `immich-ml-egress-net` → `egress-guard`.

| Service | Purpose | Tailnet Ports | Limits |
| :--- | :--- | :--- | :--- |
| **`tailscale`** | WireGuard mesh, Exit Node, HTTPS Serve | `41642/udp` *(host)*, `2443`/`3443`/`5443`/`7443`/`8443`/`9443` (HTTPS) | 512M / 256 PIDs |
| **`caddy`** | Internal loopback-to-bridge HTTP proxy | *(loopback only)* | 128M / 128 PIDs |
| **`egress-guard`** | Allowlisted egress proxy & live Web UI (Rust + SQLite) | `7443` (HTTPS UI, `go/egress`), `:3128` *(internal)* | 128M / 128 PIDs |
| **`adguardhome`** | Ad-blocking DNS (DoH/DoT + DNSSEC) | `53` (DNS), `3443` (HTTPS UI) | 2G / 256 PIDs |
| **`rustdesk-hbbs` / `hbbr`** | Private RustDesk ID & relay (`-k _`) | `21115–21119` | 256M / 256 PIDs each |
| **`hermes`** | Containerized Hermes AI Agent + UI | `9443` (HTTPS, Basic Auth) | 2G / 1024 PIDs |
| **`immich`** | Private photo/video backup + ML | `2443` (HTTPS UI / Mobile App) | 2G server, 4G ML, 1.5G DB, 256M cache |
| **`rclone-manager`** | Cloud backup, versioning & file browser | `5443` (HTTPS UI, Login) | 1G / 256 PIDs |
| **`moneyeasy`** | Personal expense tracker PWA (`go` + SQLite) | `8443` (HTTPS UI / Ingest API) | 512M / 256 PIDs |
| **`golink`** | Private `go/` shortlinks (`tsnet` + SQLite) | `http://go/` (own `go` tailnet node) | 256M / 128 PIDs |

## Quick Start

1. **Create a Tailscale auth key:** In [Tailscale Admin → Keys](https://login.tailscale.com/admin/settings/keys), generate a **Reusable**, **Pre-approved** key tagged **`tag:services`** (defines zero outbound ACL grants via [`config/policy.template.hujson`](config/policy.template.hujson) and automatically disables key expiry).
2. **Configure `.env` and start:**
   ```bash
   cp env.example .env && chmod 600 .env
   # Set TS_AUTHKEY, EGRESS_GUARD_PASSWORD, HERMES_DASHBOARD_PASSWORD, IMMICH_DB_PASSWORD, and IMMICH_REDIS_PASSWORD in .env
   make init
   make up
   ```
3. **Configure Tailscale Admin:**
   - **[Machines](https://login.tailscale.com/admin/machines):** Open `...` on `tailscale-services` → **Edit route settings** → check **Use as exit node** (confirm both `tailscale-services` and `go` carry `tag:services`).
     *(With `TS_AUTH_ONCE=true`, if the node is deleted, stop the stack, remove `data/tailscale/tailscaled.state`, and start again.)*
   - **[DNS](https://login.tailscale.com/admin/dns):** Add `tailscale-services`'s Tailscale IPv4 (and IPv6) as a custom nameserver, open `...` on it and enable **Use with exit node**, then enable **Override local DNS**, **MagicDNS**, and **HTTPS Certificates**.
     *(Don't add a secondary public DNS like `1.1.1.1` — clients race multiple nameservers and bypass AdGuard. Enabling **Use with exit node** keeps exit-node clients on AdGuard instead of the container's bootstrap DNS.)*
   - Verify HTTPS routes: `make serve-status`

## Service Setup

### AdGuard Home (`https://tailscale-services.<tailnet>.ts.net:3443`)
Restore [`AdGuardHome.template.yaml`](AdGuardHome.template.yaml) (pre-tuned with Cloudflare/Quad9 DoT+DoH load balancing, DNSSEC, 32 MB optimistic cache, Tailscale IPv4/IPv6 PTR, HaGeZi Multi PRO++, and HaGeZi TIF Full; default login `admin`/`admin`), or complete the wizard *(if using the wizard, set Admin Web Interface to `127.0.0.1` port `3000` — the default `0.0.0.0:80` breaks `:3443` and exposes plain HTTP)*:
```bash
docker compose stop adguardhome
cp AdGuardHome.template.yaml data/adguard/conf/AdGuardHome.yaml
htpasswd -nBC 10 "" | sed 's/^://'   # replace default password hash in AdGuardHome.yaml
docker compose start adguardhome
```
> Always `docker compose stop adguardhome` before editing `data/adguard/conf/AdGuardHome.yaml` or AdGuard will overwrite it on exit.
> Filter-list updates route through `egress-guard:3128`; allow `raw.githubusercontent.com` (seeded on fresh DBs via [`config/egress-allowlist.txt`](config/egress-allowlist.txt)) in the `egress-guard` Web UI (`http://go/egress`) when enabling new lists on an existing DB.

### RustDesk
Get the server key with `cat data/rustdesk/id_ed25519.pub`, then set in your client (**Settings → Network → ID/Relay Server**):
- **ID Server:** `tailscale-services` (or `<TAILSCALE_IP>`)
- **Relay Server:** `tailscale-services:21117` (or `<TAILSCALE_IP>:21117`)
- **Key:** contents of `id_ed25519.pub`

### Egress Guard (`https://tailscale-services.<tailnet>.ts.net:7443` / `http://go/egress`)
HTTP apps on `internal: true` networks (`hermes`, `rclone-manager`, `moneyeasy`) reach the internet only through `egress-guard` ([`ghcr.io/kevindiu/egress-guard`](https://github.com/kevindiu/egress-guard)), which enforces a hot-reloaded per-service domain allowlist, blocks private/LAN/tailnet CIDRs, and provides a live traffic monitor with one-click per-client Allow.
- On first startup with an empty DB, scoped rules are seeded from [`config/egress-allowlist.txt`](config/egress-allowlist.txt).
- Admin UI (`:8087`) is restricted via `ADMIN_ALLOWED_CIDRS=172.30.0.0/24` to the dedicated `egress-admin-net` bridge (Caddy connects via `egress-guard-admin:8087`; app containers on other bridges receive `403`). Keep `EGRESS_GUARD_PASSWORD` set as defense-in-depth.
- Persists SQLite (`DELETE` journal mode) in `./data/egress-guard` (UID `65532`, backed up via `rclone-manager` at `/source/data/egress-guard`).
- `immich-server` has no proxy and stays fully air-gapped on `immich-net`; `immich-machine-learning` reaches HuggingFace model downloads via `immich-ml-egress-net` → `egress-guard` (allow `.huggingface.co` and `.hf.co` in `http://go/egress` on existing DBs).
- MoneyEasy IMAP polling (`:993`) bypasses HTTP proxies; if you enable `IMAP_PASSWORD`, `moneyeasy-net` requires direct egress instead of `internal: true`.

### Hermes (`https://tailscale-services.<tailnet>.ts.net:9443`)
Sign in with `admin` and `HERMES_DASHBOARD_PASSWORD`.
```bash
docker compose exec -it hermes hermes setup   # LLM keys & channels
docker compose exec -it hermes hermes chat    # CLI chat
docker compose exec -it hermes hermes model   # List models
```
- `./data/hermes` is `700` owned by UID `10000` (`sudo` required from host).
- Gateway Webapp is served by `gateway run` when `webapp:` (`enabled: true`, `host: 0.0.0.0`, `port: 9119`, `public_url: https://tailscale-services.<tailnet>.ts.net:9443`) is set in `data/hermes/config.yaml`.
- OpenAI-compatible API (`:8642`) is off by default; enable with `API_SERVER_ENABLED=true`, `API_SERVER_HOST=0.0.0.0`, and `API_SERVER_KEY` in `data/hermes/.env` (reachable only inside `hermes-net` until a `Caddyfile` + `serve.json` route is added).

### Immich (`https://tailscale-services.<tailnet>.ts.net:2443`)
Open the URL in a browser to create your admin account, then point the Immich mobile app to `https://tailscale-services.<tailnet>.ts.net:2443`.
- Set `IMMICH_UPLOAD_LOCATION` in `.env` to relocate photo storage (defaults to `./data/immich/library`). Image tags are pinned in [`docker-compose.yml`](docker-compose.yml) and bumped via daily Renovate PRs.
- Postgres data uses the Docker named volume `immich-postgres-data` (native ext4 safety on OrbStack); Immich's built-in DB backups write to `${IMMICH_UPLOAD_LOCATION}/backups/`, already covered by `rclone-manager` at `/source/immich`.
- Keep `IMMICH_DB_PASSWORD` and `IMMICH_REDIS_PASSWORD` alphanumeric-only (`A-Za-z0-9`) to avoid URL/auth escaping issues.

### Rclone Manager (`https://tailscale-services.<tailnet>.ts.net:5443`)
Open the URL in a browser to create your admin account on first visit (or pre-seed via `RCLONE_MANAGER_ADMIN_USER` / `RCLONE_MANAGER_ADMIN_PASSWORD` in `.env`, min 8 chars).
- Mounts only backup targets read-only: `${IMMICH_UPLOAD_LOCATION}` at `/source/immich`, plus `/source/data/{moneyeasy,adguard/conf,hermes,golink,egress-guard,rustdesk}` (restored files target `/restore` → `./data/rclone-manager/restore`).
- Configure remotes (Google Drive, Crypt, S3, etc.) and scheduled incremental `--backup-dir` jobs directly in the Web UI.
- **Disaster recovery:** Keep an off-host backup of `.env` and `data/rclone-manager/rclone.conf` (contains crypt remote passwords) in a password manager — encrypted cloud backups cannot be decrypted without them.

### MoneyEasy (`https://tailscale-services.<tailnet>.ts.net:8443`)
Open the URL in a browser (or Safari **Add to Home Screen** for PWA).
- Optional `.env` settings: `MONEYEASY_APP_PASSWORD` (Web UI login), `MONEYEASY_INGEST_API_KEY` (fixed `X-API-Key` for iOS Shortcuts `/api/v1/ingest/push` & email webhooks `/api/v1/ingest/email`), LLM keys, and `MONEYEASY_IMAP_PASSWORD`.
- Persists SQLite WAL state in `./data/moneyeasy/moneyeasy.db` (backed up via `rclone-manager` at `/source/data/moneyeasy`).

### Golink (`http://go/`)
Joins the tailnet directly via embedded `tsnet` as `go` (reuses `TS_AUTHKEY`, or set a dedicated `tag:services` `GOLINK_TS_AUTHKEY` in `.env`).
- Confirm `go` carries `tag:services` in [Tailscale Admin → Machines](https://login.tailscale.com/admin/machines) (zero outbound tailnet grants, automatic key-expiry disable).
- Run `make sync-golink` (also auto-run by `make up` / `make update`) to sync `golink.short` / `golink.port` labels from [`docker-compose.yml`](docker-compose.yml) to `http://go/` without touching manually added links.
- Persists `tsnet` state and SQLite DB (`golink.db`) in `./data/golink` (runs as UID `65532`; on Linux hosts run `sudo chown 65532:65532 data/golink`).

## Maintenance & Troubleshooting

**GitOps & Security CI:**
- **Tailscale ACLs:** [`.github/workflows/tailscale-acl.yml`](.github/workflows/tailscale-acl.yml) tests PRs and applies [`config/policy.template.hujson`](config/policy.template.hujson) on `main` (requires GitHub Secrets: `TS_ADMIN_EMAIL`, `TS_TAILNET`, `TS_OAUTH_CLIENT_ID`, `TS_OAUTH_SECRET`).
- **Security scans:** [`.github/workflows/security.yml`](.github/workflows/security.yml) runs **Gitleaks** and **Trivy** (`config` + `image`, `HIGH`/`CRITICAL`) on pushes, PRs, and daily schedule.

**Update images** (daily [Renovate](.github/workflows/renovate.yml) PRs check all pinned images in `docker-compose.yml`; `make update` validates config, initializes volume dirs, pulls/updates Compose so dependents re-attach to `tailscale`'s namespace, and runs `make sync-golink`):
```bash
make update
make prune   # optional: remove unused old images and build cache
```
If a config edit recreates `tailscale`, verify with `docker compose ps` that dependents also recreated.

**Auto-recovery watchdog (macOS `launchd`, no Docker socket in containers):**
```bash
make watchdog-install   # Checks tailscale + shared-namespace services every 60s
make watchdog-status    # Check LaunchAgent state and recent recovery log
```

**Apple devices not blocking ads:**
1. Turn off **iCloud Private Relay** (Settings → Apple Account → iCloud).
2. Turn off **Limit IP Address Tracking** on the active Wi-Fi network (iOS/iPadOS).
3. Confirm **Override local DNS** is ON (Tailscale Admin → DNS) and **Use Tailscale DNS Settings** is checked (macOS menu bar).
