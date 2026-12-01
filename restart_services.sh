#!/usr/bin/env bash
#
# restart_services.sh — restart CLIProxy and the DevAgents API.
#
# Usage:
#   sudo ./restart_services.sh
#
# Restarts these systemd units. systemctl restart also starts a unit that
# is stopped. CLIProxy is restarted first: the API unit is ordered After it.
#
#   cli-proxy-api.service                   0.0.0.0:8317
#   subjective-devagents-fastapi.service    0.0.0.0:8080
#
# A unit that has hit its start limit is reset first so this run can bring
# it back. The script then waits until CLIProxy answers on :8317 and the
# API answers /healthz, and prints systemctl status for both. Secrets are
# not printed.
#
# This is a hard restart. To let running agent turns finish first, use
# services/subjective_devagents_fastapi/scripts/drain_restart.sh instead.
# That script restarts only the API.

set -u

PROXY_UNIT="${PROXY_UNIT:-cli-proxy-api.service}"
API_UNIT="${API_UNIT:-subjective-devagents-fastapi.service}"
TLS_CERT="${TLS_CERT:-/etc/subjective-devagents-fastapi/tls/fullchain.pem}"
TLS_KEY="${TLS_KEY:-/etc/subjective-devagents-fastapi/tls/privkey.pem}"

usage() {
  cat <<'EOF'
Usage: restart_services.sh

Restart cli-proxy-api.service and subjective-devagents-fastapi.service.
Run as root. A stopped unit is started. Exits 0 when both are active and
answering, then prints systemctl status for both units.
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi
if [[ $# -gt 0 ]]; then
  usage >&2
  exit 2
fi

if [[ "$(id -u)" -ne 0 ]]; then
  echo "refuse: run as root" >&2
  exit 1
fi

log() { printf '%s\n' "$*"; }

require_unit() {
  local unit="$1"
  if [[ ! -f "/etc/systemd/system/${unit}" ]]; then
    echo "refuse: unit file missing: /etc/systemd/system/${unit}" >&2
    exit 1
  fi
}

restart_unit() {
  local unit="$1"
  log "restart $unit"
  systemctl reset-failed "$unit" 2>/dev/null || true
  if ! systemctl restart "$unit"; then
    echo "fail: systemctl restart $unit" >&2
    journalctl -u "$unit" -n 40 --no-pager >&2 || true
    exit 1
  fi
  if ! systemctl is-active --quiet "$unit"; then
    echo "fail: $unit is not active after restart" >&2
    systemctl --no-pager --full status "$unit" >&2 || true
    journalctl -u "$unit" -n 40 --no-pager >&2 || true
    exit 1
  fi
  local pid user
  pid="$(systemctl show -p MainPID --value "$unit")"
  user="$(systemctl show -p User --value "$unit")"
  log "ok   $unit active pid ${pid} user ${user}"
}

# CLIProxy is up when an unauthenticated /v1/models is rejected (401).
wait_proxy() {
  local i code
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 http://127.0.0.1:8317/v1/models || true)"
    if [[ "$code" == "401" ]]; then
      log "ok   CLIProxy http://127.0.0.1:8317/v1/models 401"
      return 0
    fi
    sleep 1
  done
  echo "fail: CLIProxy /v1/models returned ${code:-none}, expected 401" >&2
  journalctl -u "$PROXY_UNIT" -n 40 --no-pager >&2 || true
  exit 1
}

# The API listens with TLS when both certificate files are present.
wait_api() {
  local url extra=() i body
  if [[ -f "$TLS_CERT" && -f "$TLS_KEY" ]]; then
    url="https://127.0.0.1:8080/healthz"
    extra=(-k)
  else
    url="http://127.0.0.1:8080/healthz"
  fi
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if body="$(curl -fsS --max-time 2 "${extra[@]}" "$url" 2>/dev/null)" \
      && grep -q '"ok"[[:space:]]*:[[:space:]]*true' <<<"$body"; then
      log "ok   DevAgents API $url"
      return 0
    fi
    sleep 1
  done
  echo "fail: $url did not return ok" >&2
  journalctl -u "$API_UNIT" -n 40 --no-pager >&2 || true
  exit 1
}

print_status() {
  log ""
  log "status $PROXY_UNIT"
  log "status $API_UNIT"
  systemctl --no-pager --full status "$PROXY_UNIT" "$API_UNIT"
}

require_unit "$PROXY_UNIT"
require_unit "$API_UNIT"

restart_unit "$PROXY_UNIT"
wait_proxy
restart_unit "$API_UNIT"
wait_api

log "services: $PROXY_UNIT and $API_UNIT restarted"
print_status
