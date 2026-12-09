#!/usr/bin/env bash
#
# restart_services.sh — restart CLIProxy, the DevAgents API and worktwins-ai-agents.
#
# Usage:
#   sudo ./restart_services.sh
#
# Restarts these systemd units. systemctl restart also starts a unit that
# is stopped. CLIProxy is restarted first: the API unit is ordered After it.
#
#   cli-proxy-api.service                   0.0.0.0:8317
#   subjective-devagents-fastapi.service    0.0.0.0:8080
#   worktwins-ai-agents.service             no port (AI users' WorkFootPrints)
#
# worktwins-ai-agents is restarted last, after the API answers, because it reads
# the DevAgents chats and sends text through CLIProxy. It listens on no port: it
# counts as up when it is still active, without a restart, a few seconds later.
# A server set up before company_setup.sh installed it gets a warning, not a
# failure; run company_setup.sh --ai-agents-only there.
#
# A unit that has hit its start limit is reset first so this run can bring
# it back. The script then waits until CLIProxy answers on :8317 and the
# API answers /healthz, and prints the public links and systemctl status
# for both. Secrets are not printed.
#
# Public links follow company_setup.sh: the company name in /company_name
# becomes a hyphenated DNS label, then
#   https://<label>-devagents.<zone>:8080
#   https://<label>-cliproxy.<zone>
# for each zone in API_TLS_ZONES.
#
# This is a hard restart. To let running agent turns finish first, use
# services/subjective_devagents_fastapi/scripts/drain_restart.sh instead.
# That script restarts only the API.

set -u

PROXY_UNIT="${PROXY_UNIT:-cli-proxy-api.service}"
API_UNIT="${API_UNIT:-subjective-devagents-fastapi.service}"
AI_UNIT="${AI_UNIT:-worktwins-ai-agents.service}"
AI_BIN="${AI_BIN:-/subjective/services/worktwins_ai_agents/.venv/bin/worktwins-ai-agents}"
AI_STATE="${AI_STATE:-/subjective/data/worktwins_ai_agents}"
TLS_CERT="${TLS_CERT:-/etc/subjective-devagents-fastapi/tls/fullchain.pem}"
TLS_KEY="${TLS_KEY:-/etc/subjective-devagents-fastapi/tls/privkey.pem}"
COMPANY_FILE="${COMPANY_FILE:-/company_name}"
API_TLS_ZONES="${API_TLS_ZONES:-subjectivetechnologies.com worktwins.com}"

usage() {
  cat <<'EOF'
Usage: restart_services.sh

Restart cli-proxy-api.service, subjective-devagents-fastapi.service and,
when installed, worktwins-ai-agents.service. Run as root. A stopped unit is
started. Exits 0 when all are active (and the first two answering), then
prints their public links and systemctl status.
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

AI_INSTALLED=0

# Up when still active, with no automatic restart, a few seconds after the restart
# (Restart=always would otherwise hide a crash). A live session is reported, not required.
wait_ai_agents() {
  local before after live
  before="$(systemctl show -p NRestarts --value "$AI_UNIT")"
  sleep 8
  after="$(systemctl show -p NRestarts --value "$AI_UNIT")"
  if ! systemctl is-active --quiet "$AI_UNIT" || [[ "$before" != "$after" ]]; then
    echo "fail: $AI_UNIT did not stay up after restart" >&2
    journalctl -u "$AI_UNIT" -n 40 --no-pager >&2 || true
    exit 1
  fi
  log "ok   $AI_UNIT stayed up"
  live="$( cd "$AI_STATE" 2>/dev/null && WORKTWINS_AI_AGENTS_STATE="$AI_STATE" "$AI_BIN" status 2>/dev/null \
    | python3 -c 'import json,sys; print("yes" if json.load(sys.stdin).get("live_session",{}).get("live") else "no")' 2>/dev/null )"
  if [[ "$live" == "yes" ]]; then
    log "ok   $AI_UNIT has a live session; WorkFootPrints are being submitted"
  else
    log "note $AI_UNIT processes chats; it submits WorkFootPrints while a collaborator uses DevAgents through the dashboard"
  fi
}

print_status() {
  local units=("$PROXY_UNIT" "$API_UNIT")
  [[ "$AI_INSTALLED" -eq 1 ]] && units+=("$AI_UNIT")
  log ""
  local unit
  for unit in "${units[@]}"; do
    log "status $unit"
  done
  systemctl --no-pager --full status "${units[@]}"
}

# Hostnames stay hyphenated, matching company_setup.sh. A space in
# "Company Name" must not land in a DNS label.
dns_label() {
  python3 - "$1" <<'PY'
import re, sys
label = re.sub(r"[^a-z0-9]+", "-", sys.argv[1].strip().lower()).strip("-")[:63].strip("-")
print(label)
PY
}

print_links() {
  local scheme="http" name="" label="" zone
  if [[ -f "$TLS_CERT" && -f "$TLS_KEY" ]]; then
    scheme="https"
  fi
  log ""
  log "links:"
  log "DevAgents API  ${scheme}://127.0.0.1:8080"
  log "CLIProxy       http://127.0.0.1:8317"
  log "CLIProxy panel http://127.0.0.1:8317/management.html"
  if [[ -f "$COMPANY_FILE" ]]; then
    name="$(head -n 1 "$COMPANY_FILE")"
  fi
  if [[ -n "$name" ]]; then
    label="$(dns_label "$name")"
  fi
  if [[ -z "$label" ]]; then
    log "public links skipped: company name missing in $COMPANY_FILE"
    return 0
  fi
  for zone in $API_TLS_ZONES; do
    log "DevAgents API  https://${label}-devagents.${zone}:8080"
    log "CLIProxy       https://${label}-cliproxy.${zone}"
    log "CLIProxy panel https://${label}-cliproxy.${zone}/management.html"
  done
}

require_unit "$PROXY_UNIT"
require_unit "$API_UNIT"

restart_unit "$PROXY_UNIT"
wait_proxy
restart_unit "$API_UNIT"
wait_api
if [[ -f "/etc/systemd/system/${AI_UNIT}" ]]; then
  AI_INSTALLED=1
  restart_unit "$AI_UNIT"
  wait_ai_agents
  log "services: $PROXY_UNIT, $API_UNIT and $AI_UNIT restarted"
else
  log "warn $AI_UNIT is not installed; run company_setup.sh --ai-agents-only"
  log "services: $PROXY_UNIT and $API_UNIT restarted"
fi
print_status
status_rc=$?
print_links
exit "$status_rc"
