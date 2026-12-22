#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

exec python3 - <<'PY'
import json
import os
import re
import subprocess
import sys
import time


def run(cmd: list[str], *, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, check=check, text=True, capture_output=True)


def fail(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


# 1. Read Tailscale node FQDN and MagicDNS suffix from the tailscale container
ts_proc = run(["docker", "compose", "exec", "-T", "tailscale", "tailscale", "status", "--json"], check=False)
if ts_proc.returncode != 0:
    fail(f"could not query tailscale container status: {ts_proc.stderr.strip()}")

ts_status = json.loads(ts_proc.stdout)
fqdn = (ts_status.get("Self", {}).get("DNSName") or "").rstrip(".")
suffix = (ts_status.get("MagicDNSSuffix") or "").strip(".")
if not fqdn or not suffix:
    fail("tailscale MagicDNS FQDN not available; ensure MagicDNS is enabled and tailscale is Running")

golink_url = os.environ.get("GOLINK_URL", f"https://go.{suffix}").rstrip("/")

# 2. Extract golink.short / golink.port labels from docker compose config (no Docker socket needed)
cfg_proc = run(["docker", "compose", "config", "--format", "json"], check=False)
if cfg_proc.returncode != 0:
    fail(f"could not read docker compose config: {cfg_proc.stderr.strip()}")

compose_cfg = json.loads(cfg_proc.stdout)
desired: list[tuple[str, str]] = []
seen: dict[str, str] = {}
for svc_name, svc in sorted((compose_cfg.get("services") or {}).items()):
    labels = svc.get("labels") or {}
    if isinstance(labels, list):
        parsed: dict[str, str] = {}
        for entry in labels:
            if "=" in entry:
                k, v = entry.split("=", 1)
                parsed[k] = v
        labels = parsed
    shorts_raw = str(labels.get("golink.short") or "").strip()
    port = str(labels.get("golink.port") or "").strip()
    path = str(labels.get("golink.path") or "").strip()
    if not shorts_raw or not port:
        continue
    if path and not path.startswith("/"):
        path = "/" + path
    target = f"https://{fqdn}{path}" if port == "443" else f"https://{fqdn}:{port}{path}"
    for short in (s.strip() for s in shorts_raw.split(",") if s.strip()):
        key = short.lower()
        if key in seen:
            fail(f"duplicate golink.short '{short}' defined on services '{seen[key]}' and '{svc_name}'")
        seen[key] = svc_name
        desired.append((short, target))

if not desired:
    print("No golink.short/golink.port labels found in docker-compose.yml")
    sys.exit(0)

# 3. Wait briefly for golink to be reachable and grab an XSRF token
xsrf = None
last_err = ""
for attempt in range(10):
    home = run(["curl", "-fsS", "--max-time", "5", f"{golink_url}/"], check=False)
    if home.returncode == 0:
        m = re.search(
            r'<input\b[^>]*\bname="xsrf"[^>]*\bvalue="([^"]+)"'
            r'|<input\b[^>]*\bvalue="([^"]+)"[^>]*\bname="xsrf"',
            home.stdout,
        )
        if m:
            xsrf = m.group(1) or m.group(2)
            break
        last_err = "XSRF token not found in golink homepage"
    else:
        last_err = home.stderr.strip() or f"curl exited {home.returncode}"
    if attempt < 9:
        time.sleep(3)

if not xsrf:
    fail(f"could not reach {golink_url}/ ({last_err}). Ensure this host is on the tailnet and golink is running.")

# 4. Read existing links so unchanged and manually added links are preserved
existing: dict[str, str] = {}
exp = run(["curl", "-fsS", "--max-time", "5", f"{golink_url}/.export"], check=False)
if exp.returncode != 0:
    fail(f"could not read existing links from {golink_url}/.export: {exp.stderr.strip() or f'curl exited {exp.returncode}'}")
for line in exp.stdout.splitlines():
    line = line.strip()
    if not line:
        continue
    try:
        item = json.loads(line)
    except json.JSONDecodeError as exc:
        fail(f"invalid JSON in {golink_url}/.export response: {exc}")
    if "Short" in item and "Long" in item:
        existing[item["Short"].lower()] = item["Long"]

# 5. Upsert each desired shortlink
print(f"Syncing golink ({golink_url}) -> {fqdn}:")
for short, target in desired:
    current = existing.get(short.lower())
    if current == target:
        print(f"  = go/{short} -> {target}")
        continue
    post = run(
        [
            "curl",
            "-fsS",
            "-o",
            "/dev/null",
            "--max-time",
            "10",
            "-X",
            "POST",
            f"{golink_url}/",
            "-H",
            "Sec-Golink: 1",
            "--data-urlencode",
            f"xsrf={xsrf}",
            "--data-urlencode",
            f"short={short}",
            "--data-urlencode",
            f"long={target}",
        ],
        check=False,
    )
    if post.returncode != 0:
        fail(f"failed to sync go/{short}: {post.stderr.strip()}")
    symbol = "~" if current is not None else "+"
    print(f"  {symbol} go/{short} -> {target}")
PY
