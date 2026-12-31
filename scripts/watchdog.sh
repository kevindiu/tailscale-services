#!/usr/bin/env bash
set -euo pipefail

# Host-side watchdog for tailscale, adguardhome, and shared-namespace dependents.
# Runs via macOS launchd without exposing /var/run/docker.sock to any container.
#
# Usage:
#   ./scripts/watchdog.sh              # Run one health check & recovery pass
#   ./scripts/watchdog.sh --install    # Install & start macOS LaunchAgent (every 60s)
#   ./scripts/watchdog.sh --uninstall  # Stop & remove macOS LaunchAgent
#   ./scripts/watchdog.sh --status     # Show LaunchAgent state and recent log

export PATH="/usr/local/bin:/opt/homebrew/bin:${HOME}/.orbstack/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LABEL="com.tailscale-services.watchdog"
PLIST_PATH="${HOME}/Library/LaunchAgents/${LABEL}.plist"
LOG_FILE="${HOME}/Library/Logs/tailscale-services-watchdog.log"
STATE_DIR="${XDG_STATE_HOME:-${HOME}/.local/state}/tailscale-services-watchdog"
LOCK_DIR="${STATE_DIR}/run.lock"

FAIL_THRESHOLD="${WATCHDOG_FAIL_THRESHOLD:-2}"
COOLDOWN_SEC="${WATCHDOG_COOLDOWN_SEC:-300}"
MAX_LOG_BYTES=1048576

SHARED_NS_SERVICES=(caddy adguardhome rustdesk-hbbs rustdesk-hbbr)

mkdir -p "${STATE_DIR}" "$(dirname "${LOG_FILE}")"

rotate_log() {
  if [ -f "${LOG_FILE}" ]; then
    local size
    size="$(wc -c < "${LOG_FILE}" 2>/dev/null || echo 0)"
    if [ "${size}" -ge "${MAX_LOG_BYTES}" ]; then
      mv -f "${LOG_FILE}" "${LOG_FILE}.1"
    fi
  fi
}

log() {
  rotate_log
  printf '%s [watchdog] %s\n' "$(date '+%Y-%m-%d %H:%M:%S%z')" "$*" >> "${LOG_FILE}"
}

install_agent() {
  mkdir -p "$(dirname "${PLIST_PATH}")"
  cat > "${PLIST_PATH}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${ROOT_DIR}/scripts/watchdog.sh</string>
  </array>
  <key>WorkingDirectory</key>
  <string>${ROOT_DIR}</string>
  <key>StartInterval</key>
  <integer>60</integer>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${LOG_FILE}</string>
  <key>StandardErrorPath</key>
  <string>${LOG_FILE}</string>
</dict>
</plist>
EOF
  local uid
  uid="$(id -u)"
  launchctl bootout "gui/${uid}/${LABEL}" 2>/dev/null || true
  launchctl bootstrap "gui/${uid}" "${PLIST_PATH}"
  log "LaunchAgent installed and started (${PLIST_PATH})"
  echo "Installed LaunchAgent: ${PLIST_PATH}"
  echo "Log file: ${LOG_FILE}"
}

uninstall_agent() {
  local uid
  uid="$(id -u)"
  launchctl bootout "gui/${uid}/${LABEL}" 2>/dev/null || true
  rm -f "${PLIST_PATH}"
  log "LaunchAgent uninstalled"
  echo "Uninstalled LaunchAgent: ${LABEL}"
}

show_status() {
  local uid
  uid="$(id -u)"
  if launchctl print "gui/${uid}/${LABEL}" >/dev/null 2>&1; then
    echo "LaunchAgent: loaded (${LABEL})"
    launchctl print "gui/${uid}/${LABEL}" | grep -E 'state =|runs =|last exit code =' || true
  else
    echo "LaunchAgent: not loaded (${LABEL})"
  fi
  echo "Log file: ${LOG_FILE}"
  if [ -f "${LOG_FILE}" ]; then
    echo "--- recent log ---"
    tail -n 15 "${LOG_FILE}"
  fi
}

get_state() {
  local container="$1"
  docker inspect --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${container}" 2>/dev/null || echo "missing|none"
}

read_int() {
  local file="$1"
  if [ -f "${file}" ]; then
    cat "${file}" 2>/dev/null || echo 0
  else
    echo 0
  fi
}

in_cooldown() {
  local name="$1"
  local now last
  now="$(date +%s)"
  last="$(read_int "${STATE_DIR}/${name}.last_recover")"
  [ $((now - last)) -lt "${COOLDOWN_SEC}" ]
}

mark_recovered() {
  local name="$1"
  date +%s > "${STATE_DIR}/${name}.last_recover"
  rm -f "${STATE_DIR}/${name}.fails"
}

record_failure() {
  local name="$1"
  local count
  count=$(( $(read_int "${STATE_DIR}/${name}.fails") + 1 ))
  printf '%s\n' "${count}" > "${STATE_DIR}/${name}.fails"
  echo "${count}"
}

clear_failure() {
  local name="$1"
  rm -f "${STATE_DIR}/${name}.fails"
}

wait_healthy() {
  local container="$1"
  local timeout="${2:-60}"
  local elapsed=0
  while [ "${elapsed}" -lt "${timeout}" ]; do
    local state
    state="$(get_state "${container}")"
    if [ "${state}" = "running|healthy" ]; then
      return 0
    fi
    sleep 2
    elapsed=$((elapsed + 2))
  done
  return 1
}

recover_tailscale() {
  local status="$1"
  local health="$2"
  log "RECOVER tailscale (status=${status}, health=${health})"
  if [ "${status}" = "running" ]; then
    docker compose restart tailscale >> "${LOG_FILE}" 2>&1 || true
    if wait_healthy tailscale 60; then
      docker compose restart "${SHARED_NS_SERVICES[@]}" >> "${LOG_FILE}" 2>&1 || true
    else
      log "WARN tailscale not healthy after restart; running compose up -d"
      docker compose up -d --wait --wait-timeout 120 tailscale "${SHARED_NS_SERVICES[@]}" >> "${LOG_FILE}" 2>&1 || true
    fi
  else
    docker compose up -d --wait --wait-timeout 120 tailscale "${SHARED_NS_SERVICES[@]}" >> "${LOG_FILE}" 2>&1 || true
  fi
  mark_recovered tailscale
  for svc in "${SHARED_NS_SERVICES[@]}"; do
    clear_failure "${svc}"
  done
  log "RECOVER tailscale finished (now $(get_state tailscale), adguardhome=$(get_state adguardhome))"
}

recover_service() {
  local svc="$1"
  local status="$2"
  local health="$3"
  log "RECOVER ${svc} (status=${status}, health=${health})"
  if [ "${status}" = "running" ]; then
    docker compose restart "${svc}" >> "${LOG_FILE}" 2>&1 || true
  else
    docker compose up -d "${svc}" >> "${LOG_FILE}" 2>&1 || true
  fi
  mark_recovered "${svc}"
  log "RECOVER ${svc} finished (now $(get_state "${svc}"))"
}

acquire_lock() {
  if mkdir "${LOCK_DIR}" 2>/dev/null; then
    printf '%s\n' "$$" > "${LOCK_DIR}/pid"
    trap 'rm -rf "${LOCK_DIR}"' EXIT
    return 0
  fi
  local pid
  pid="$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)"
  if [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
    exit 0
  fi
  rm -rf "${LOCK_DIR}"
  if mkdir "${LOCK_DIR}" 2>/dev/null; then
    printf '%s\n' "$$" > "${LOCK_DIR}/pid"
    trap 'rm -rf "${LOCK_DIR}"' EXIT
    return 0
  fi
  exit 0
}

run_check() {
  [ -f "${STATE_DIR}/paused" ] && exit 0
  acquire_lock

  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    exit 0
  fi

  cd "${ROOT_DIR}"

  local ts_state ts_status ts_health
  ts_state="$(get_state tailscale)"
  ts_status="${ts_state%%|*}"
  ts_health="${ts_state##*|}"

  # Do not resurrect a stack that was intentionally brought down (`docker compose down`)
  if [ "${ts_status}" = "missing" ]; then
    exit 0
  fi

  # Grace period while tailscale is starting
  if [ "${ts_status}" = "running" ] && [ "${ts_health}" = "starting" ]; then
    exit 0
  fi

  if [ "${ts_status}" != "running" ] || [ "${ts_health}" = "unhealthy" ]; then
    local fails
    fails="$(record_failure tailscale)"
    log "DETECT tailscale unhealthy (status=${ts_status}, health=${ts_health}, streak=${fails}/${FAIL_THRESHOLD})"
    if [ "${fails}" -ge "${FAIL_THRESHOLD}" ]; then
      if in_cooldown tailscale; then
        log "SKIP tailscale recovery (in ${COOLDOWN_SEC}s cooldown)"
      else
        recover_tailscale "${ts_status}" "${ts_health}"
      fi
    fi
    exit 0
  fi

  clear_failure tailscale

  # tailscale is healthy — verify adguardhome and shared-namespace siblings
  for svc in "${SHARED_NS_SERVICES[@]}"; do
    local s_state s_status s_health
    s_state="$(get_state "${svc}")"
    s_status="${s_state%%|*}"
    s_health="${s_state##*|}"

    if [ "${s_status}" = "missing" ]; then
      continue
    fi
    if [ "${s_status}" = "running" ] && [ "${s_health}" = "starting" ]; then
      continue
    fi

    if [ "${s_status}" != "running" ] || [ "${s_health}" = "unhealthy" ]; then
      local fails
      fails="$(record_failure "${svc}")"
      log "DETECT ${svc} unhealthy (status=${s_status}, health=${s_health}, streak=${fails}/${FAIL_THRESHOLD})"
      if [ "${fails}" -ge "${FAIL_THRESHOLD}" ]; then
        if in_cooldown "${svc}"; then
          log "SKIP ${svc} recovery (in ${COOLDOWN_SEC}s cooldown)"
        else
          recover_service "${svc}" "${s_status}" "${s_health}"
        fi
      fi
    else
      clear_failure "${svc}"
    fi
  done
}

case "${1:-run}" in
  run)         run_check ;;
  --install)   install_agent ;;
  --uninstall) uninstall_agent ;;
  --status)    show_status ;;
  *)
    echo "Usage: $0 [run|--install|--uninstall|--status]" >&2
    exit 2
    ;;
esac
