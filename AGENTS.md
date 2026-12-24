# AGENTS.md

AI agent instructions and invariants for `tailscale-services`. See [README.md](README.md) for setup and operational commands.

## Stack

Network-level services share `tailscale`'s namespace (`network_mode: "service:tailscale"`), while HTTP apps run on isolated per-app Docker bridge networks proxied from `127.0.0.1` via `caddy`:
- **`tailscale`**: WireGuard mesh, MagicDNS (`tailscale-services`, tagged `tag:services` with zero outbound ACL grants), and tailnet-only HTTPS proxy (`config/serve.json`). Attached to `hermes-net`, `immich-net`, `rclone-net`, and `moneyeasy-net` (not `immich-internal`). Tailnet ACLs are managed via GitOps (`config/policy.template.hujson` + `.github/workflows/tailscale-acl.yml`).
- **`caddy`**: Read-only internal reverse proxy (`config/Caddyfile`, `admin off`, `auto_https off`) sharing `tailscale`'s namespace; bridges Tailscale Serve (`127.0.0.1`-only) to each isolated app network while preserving forwarded headers.
- **`adguardhome`**: DNS ad-blocker (`0.0.0.0:53`), loopback Web UI (`127.0.0.1:3000` → HTTPS `:3443`).
- **`rustdesk-hbbs` / `rustdesk-hbbr`**: Private RustDesk ID & relay (`-k _`, ports `21115–21119`).
- **`hermes`**: Containerized Hermes AI agent (`nousresearch/hermes-agent`) on isolated `hermes-net`, gateway Webapp (`webapp` in `data/hermes/config.yaml`, `:9119` → Caddy → HTTPS `:9443`). Opt-in `/v1` API (`:8642`) requires `API_SERVER_ENABLED=true`, `API_SERVER_HOST=0.0.0.0`, and `API_SERVER_KEY` (plus a `Caddyfile` + `serve.json` route if exposed).
- **`immich-server`**: Private photo/video backup on `immich-net` + `immich-internal`, Web UI (`:2283` → Caddy → HTTPS `:2443`), mounts `./data/immich/cache:/cache`. Only `immich-server` reaches `immich-postgres` (Docker named volume `immich-postgres-data` to avoid OrbStack `virtiofs` corruption; rely on Immich built-in DB backups in `${IMMICH_UPLOAD_LOCATION}/backups/`) and password-authenticated `immich-redis` on `immich-internal` (`internal: true`); `immich-machine-learning` stays on `immich-net` (unreachable from `tailscale0`).
- **`rclone-manager`**: Cloud backup & encrypted file browser (`ghcr.io/kevindiu/rclone-manager`) on isolated `rclone-net`, Web UI (`:8085` → Caddy → HTTPS `:5443`), non-root `UID 1000`, mounts only backup-target dirs read-only (`/source/immich`, `/source/moneyeasy`, `/source/adguard`, `/source/hermes`, `/source/golink` — never all of `./data`) and `./data/rclone-manager/restore` at `/restore`. Uses built-in `/api/health` healthcheck and SQLite `DELETE` journal mode for OrbStack `virtiofs` safety.
- **`moneyeasy`**: Personal expense tracker PWA (`ghcr.io/kevindiu/moneyeasy`) on isolated `moneyeasy-net`, Web UI & ingest API (`:8086` → Caddy → HTTPS `:8443`), SQLite WAL persisted in `./data/moneyeasy/moneyeasy.db` (`stop_grace_period: 30s`).
- **`golink`**: Private tailnet shortlink service (`ghcr.io/tailscale/golink`, digest-pinned, distroless UID `65532`, `read_only: true`) on isolated `golink-net`, joining the tailnet directly as `go` via embedded `tsnet` (no host ports, explicit public `dns:` to avoid AdGuard DNS loops), persisting `tsnet` state and SQLite DB in `./data/golink` (`stop_grace_period: 30s`). `scripts/sync-golink.sh` (`make sync-golink`, invoked by `make up`) syncs `golink.short` / `golink.port` Compose labels to `golink` without Docker socket access.

## Security Invariants

1. **No host ports:** Never add `ports:` mappings. Sole exception: `${TAILSCALE_UDP_PORT:-41642}:.../udp` on `tailscale` (pins WireGuard port for mobile stability without colliding with host `41641`).
2. **Network isolation:** Only services requiring raw tailnet ports or loopback bridging (`adguardhome`, `rustdesk-*`, `caddy`) share `network_mode: "service:tailscale"` with `depends_on: tailscale: { condition: service_healthy, restart: true }`. HTTP apps (`hermes`, `immich-server`, `rclone-manager`, `moneyeasy`) stay on isolated per-app bridge networks with zero host ports and no `tailscale0` access. Internal backends (DB, cache) stay on `immich-internal` (`internal: true`), reachable only by `immich-server`.
3. **No Docker socket:** Never mount `/var/run/docker.sock` or add an updater container. Updates run manually via Compose.
4. **No host processes:** Hermes runs strictly inside Docker; never use host scripts or `host.docker.internal`.
5. **Tailnet-only HTTPS:** Keep `"AllowFunnel": false` for every port in `config/serve.json`. Mount `./config:/config:ro` as a directory (not a single file) so `containerboot` watches changes. If binding port `443`, add `NET_BIND_SERVICE` to `tailscale.cap_add`.
6. **Least privilege:** Every container must keep `no-new-privileges:true`, `cap_drop: ALL`, minimal `cap_add`, memory + `deploy.resources.limits.pids` caps, `<<: *default-logging`, and `TZ=${TZ:-Asia/Tokyo}`.
7. **Secrets:** Never commit `.env` or `data/`, and never hardcode real secrets, emails, or tailnet IDs in `env.example`, compose defaults, `config/policy.template.hujson`, or `.github/workflows/` (supply CI values via GitHub Secrets).

## Editing & Ops Gotchas

- Keep `name: tailscale-services` at the root of `docker-compose.yml`.
- Keep `TS_ACCEPT_DNS=false` and explicit public `dns:` on `tailscale` (prevents container/host DNS loop deadlocks with AdGuard; Tailscale Admin **Use with exit node** keeps exit-node clients on AdGuard).
- **Real healthchecks only:** Probe the actual service (`nc -z 127.0.0.1 53`, `GET /api/health`); never add catch-all fallbacks (e.g. `|| test -e /proc/net/tcp`). `tailscale` checks `BackendState == "Running"` explicitly (`tailscale status` exits 0 when logged out). Do not add shell healthchecks to `rustdesk` or `golink` (minimal/distroless images).
- **Caddy capability:** Keep `NET_BIND_SERVICE` on `caddy` — `/usr/bin/caddy` carries a file cap and fails to exec under `no-new-privileges:true` without it.
- **Stateful shutdowns:** Keep `stop_grace_period` on services writing DB state (Hermes uses `30s` for SQLite).
- **Namespace re-attachment:** Dependents bind to `tailscale` by container ID. Always update through `docker compose pull && docker compose up -d --remove-orphans`, and verify dependents recreated if `tailscale` was recreated by a config change.
- **AdGuard config edits:** Always `docker compose stop adguardhome` before editing `data/adguard/conf/AdGuardHome.yaml` (AdGuard overwrites it on exit).
- **Concise docs & comments:** Keep docs and inline comments brief and high-signal — record only key points, invariants, and non-obvious "why"s; avoid verbose prose, obvious comments, or duplicating `README.md`.
