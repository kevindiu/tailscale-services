# AGENTS.md

AI agent instructions and invariants for `tailscale-services`. See [README.md](README.md) for setup and operational commands.

## Stack

All application containers share `tailscale`'s network namespace (`network_mode: "service:tailscale"`):
- **`tailscale`**: WireGuard mesh, MagicDNS (`tailscale-services`), exit node, and tailnet-only HTTPS proxy (`config/serve.json`).
- **`adguardhome`**: DNS ad-blocker (`0.0.0.0:53`), loopback Web UI (`127.0.0.1:3000` → HTTPS `:3443`).
- **`rustdesk-hbbs` / `rustdesk-hbbr`**: Private RustDesk ID & relay (`-k _`, ports `21115–21119`).
- **`hermes`**: Containerized Hermes AI agent (`nousresearch/hermes-agent`), loopback Web UI (`127.0.0.1:9119` → HTTPS `:9443`). Opt-in `/v1` API (`:8642`) requires `API_SERVER_ENABLED=true`, `API_SERVER_HOST=127.0.0.1`, and `API_SERVER_KEY`.
- **`immich-server`**: Private photo/video backup, loopback Web UI (`127.0.0.1:2283` → HTTPS `:2443`). `immich-postgres` and password-authenticated `immich-redis` run on the isolated `immich-internal` (`internal: true`) bridge; `immich-machine-learning` stays on the default Compose bridge (unreachable from `tailscale0`).
- **`rclone-manager`**: Cloud backup & encrypted file browser (`ghcr.io/kevindiu/rclone-manager`), loopback Web UI (`127.0.0.1:8085` → HTTPS `:5443`), non-root `UID 1000`, mounts `${IMMICH_UPLOAD_LOCATION}` read-only at `/source/immich` and `./data/rclone-manager/restore` at `/restore`. Uses SQLite `DELETE` journal mode for OrbStack `virtiofs` safety.
- **`moneyeasy`**: Personal expense tracker PWA (`ghcr.io/kevindiu/moneyeasy`), Web UI & ingest API (`:8086` → HTTPS `:8443`), SQLite WAL persisted in `./data/moneyeasy/moneyeasy.db` (`stop_grace_period: 30s`).

## Security Invariants

1. **No host ports:** Never add `ports:` mappings. Sole exception: `${TAILSCALE_UDP_PORT:-41642}:.../udp` on `tailscale` (pins WireGuard port for mobile stability without colliding with host `41641`).
2. **Shared namespace:** User-facing services must keep `network_mode: "service:tailscale"` and `depends_on: tailscale: { condition: service_healthy, restart: true }`. Internal backends (DB, cache, ML) stay on the private Compose bridge with zero host ports.
3. **No Docker socket:** Never mount `/var/run/docker.sock` or add an updater container. Updates run manually via Compose.
4. **No host processes:** Hermes runs strictly inside Docker; never use host scripts or `host.docker.internal`.
5. **Tailnet-only HTTPS:** Keep `"AllowFunnel": false` for every port in `config/serve.json`. Mount `./config:/config:ro` as a directory (not a single file) so `containerboot` watches changes. If binding port `443`, add `NET_BIND_SERVICE` to `tailscale.cap_add`.
6. **Least privilege:** Every container must keep `no-new-privileges:true`, `cap_drop: ALL`, minimal `cap_add`, memory + `deploy.resources.limits.pids` caps, `<<: *default-logging`, and `TZ=${TZ:-Asia/Tokyo}`.
7. **Secrets:** Never commit `.env` or `data/`, and never put real secrets in `env.example` or compose defaults.

## Editing & Ops Gotchas

- Keep `name: tailscale-services` at the root of `docker-compose.yml`.
- Keep `TS_ACCEPT_DNS=false` and explicit public `dns:` on `tailscale` (prevents container/host DNS loop deadlocks with AdGuard; Tailscale Admin **Use with exit node** keeps exit-node clients on AdGuard).
- **Real healthchecks only:** Probe the actual service (`nc -z 127.0.0.1 53`, `GET /api/health`); never add catch-all fallbacks (e.g. `|| test -e /proc/net/tcp`). Do not add shell healthchecks to `rustdesk` (minimal image).
- **Stateful shutdowns:** Keep `stop_grace_period` on services writing DB state (Hermes uses `30s` for SQLite).
- **Namespace re-attachment:** Dependents bind to `tailscale` by container ID. Always update through `docker compose pull && docker compose up -d --remove-orphans`, and verify dependents recreated if `tailscale` was recreated by a config change.
- **AdGuard config edits:** Always `docker compose stop adguardhome` before editing `data/adguard/conf/AdGuardHome.yaml` (AdGuard overwrites it on exit).
- **Concise docs & comments:** Keep docs and inline comments brief and high-signal — record only key points, invariants, and non-obvious "why"s; avoid verbose prose, obvious comments, or duplicating `README.md`.
