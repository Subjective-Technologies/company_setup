#!/usr/bin/env bash
#
# company_verify.sh — check a machine provisioned by company_setup.sh.
#
# Usage:
#   sudo ./company_verify.sh
#   sudo ./company_verify.sh cardnexia
#   sudo ./company_verify.sh --ai-agents-only
#
# Read-only. Prints one line per check. Exits 0 when every required check
# passes. A missing provider login is a warning: the services can be up
# before anyone has logged Claude, Codex, Grok, or Kimi into CLIProxy.
# Secrets are not printed.

set -u

SUBJECTIVE_ROOT="${SUBJECTIVE_ROOT:-/subjective}"
COMPANY_FILE="${COMPANY_FILE:-/company_name}"
COMPANY_GUARD="${COMPANY_GUARD:-/usr/local/sbin/subjective-require-company-name}"
SETUP_USER="${SETUP_USER:-subjective}"
ENV_FILE="${ENV_FILE:-/etc/subjective-devagents-fastapi.env}"
MGMT_KEY_FILE="${MGMT_KEY_FILE:-/etc/cli-proxy-api.management-key}"
CLIPROXY_PUBLIC="${CLIPROXY_PUBLIC:-1}"

API_DIR="${SUBJECTIVE_ROOT}/services/subjective_devagents_fastapi"
PROXY_DIR="${SUBJECTIVE_ROOT}/services/CLIProxyAPI"
CHAT_DIR="${SUBJECTIVE_ROOT}/clients/desktop/subjective_chat"
PROXY_BIN="${PROXY_DIR}/bin/cli-proxy-api"
PROXY_CONFIG="${PROXY_DIR}/config.yaml"
RUNNER="${API_DIR}/run-systemd.sh"
AI_AGENTS="${AI_AGENTS:-1}"
AI_DIR="${SUBJECTIVE_ROOT}/services/worktwins_ai_agents"
AI_BIN="${AI_DIR}/.venv/bin/worktwins-ai-agents"
AI_STATE="${AI_STATE:-${SUBJECTIVE_ROOT}/data/worktwins_ai_agents}"
AI_SESSION_DIR="${AI_STATE}/session"
AI_UNIT="worktwins-ai-agents.service"
TLS_CERT="/etc/subjective-devagents-fastapi/tls/fullchain.pem"
TLS_KEY="/etc/subjective-devagents-fastapi/tls/privkey.pem"
API_TLS_ZONES="${API_TLS_ZONES:-subjectivetechnologies.com worktwins.com}"

AI_ONLY=0
if [[ "${1:-}" == "--ai-agents-only" ]]; then
  AI_ONLY=1
  shift
fi
EXPECTED_COMPANY="${1:-}"
failures=0
warnings=0

usage() {
  cat <<'EOF'
Usage: company_verify.sh [--ai-agents-only] [company_name]

Check the DevAgents API, CLIProxy and worktwins-ai-agents install. Run as root. Pass a company
name to require that /company_name contains that exact name.
--ai-agents-only checks only worktwins-ai-agents.service.
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi
if [[ $# -gt 2 || ( $# -eq 2 && "$1" != "--ai-agents-only" ) ]]; then
  usage >&2
  exit 2
fi

ok() { printf 'ok   %s\n' "$*"; }
warn() { printf 'warn %s\n' "$*"; warnings=$((warnings + 1)); }
fail() { printf 'FAIL %s\n' "$*"; failures=$((failures + 1)); }

if [[ "$(id -u)" -ne 0 ]]; then
  echo "refuse: run as root so mode-600 files and service state can be read" >&2
  exit 1
fi

# Checks run commands as $SETUP_USER, who cannot enter root's folders. Started from
# /root/company_setup, git as that user stops at "failed to stat" and a good install
# reports a failure. Every path here is absolute, so run from /.
cd / || exit 1

mode_of() { stat -c '%a' "$1" 2>/dev/null || echo missing; }
owner_of() { stat -c '%U' "$1" 2>/dev/null || echo missing; }

env_value() {
  local key="$1"
  grep -m1 "^${key}=" "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true
}

check_company() {
  if [[ ! -f "$COMPANY_FILE" ]]; then
    fail "company file missing: $COMPANY_FILE"
    return
  fi
  local name
  name="$(head -n 1 "$COMPANY_FILE")"
  if [[ -z "$name" || "$name" == *"/"* || "$name" == *$'\n'* ]]; then
    fail "company file is empty or not a single name"
    return
  fi
  if [[ -n "$EXPECTED_COMPANY" && "$name" != "$EXPECTED_COMPANY" ]]; then
    fail "company file says '$name', expected '$EXPECTED_COMPANY'"
    return
  fi
  ok "company $name"
}

check_user() {
  if id "$SETUP_USER" >/dev/null 2>&1; then
    ok "user $SETUP_USER ($(getent passwd "$SETUP_USER" | cut -d: -f6))"
  else
    fail "user $SETUP_USER does not exist"
  fi
  local home="/home/$SETUP_USER/.subjective_chat"
  if [[ -d "$home" ]]; then
    ok "chat home $home"
  else
    fail "chat home missing: $home"
  fi
}

# Repos are owned by the service user. Root must opt in or git refuses them.
git_as_root() {
  git -c 'safe.directory=*' -C "$1" "${@:2}"
}

check_git_repo() {
  local dest="$1"
  local label="$2"
  if [[ ! -d "$dest" ]]; then
    fail "$label missing: $dest"
    return
  fi
  if [[ ! -d "$dest/.git" && ! -f "$dest/.git" ]]; then
    fail "$label is not a git checkout: $dest"
    return
  fi
  local sha err
  if ! err="$(git_as_root "$dest" rev-parse --verify HEAD 2>&1)"; then
    fail "$label git: ${err//$'\n'/ }"
    return
  fi
  sha="$err"
  if ! git_as_root "$dest" cat-file -e "$sha" 2>/dev/null; then
    fail "$label object database is missing $sha"
    return
  fi
  ok "$label ${sha:0:12} $dest"
}

check_submodules() {
  if [[ ! -f "$API_DIR/.gitmodules" ]]; then
    fail "API submodules file missing: $API_DIR/.gitmodules"
    return
  fi
  local status
  if ! status="$(git_as_root "$API_DIR" submodule status --recursive 2>&1)"; then
    fail "API submodule status: ${status//$'\n'/ }"
    return
  fi
  local missing=0 line path count=0
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    count=$((count + 1))
    case "$line" in
      -*)
        missing=1
        path="${line#* }"
        fail "API submodule not checked out: $path"
        ;;
    esac
  done <<<"$status"
  if [[ "$count" -eq 0 ]]; then
    fail "API submodule list is empty"
    return
  fi
  if [[ "$missing" -eq 0 ]]; then
    ok "API submodules checked out ($count)"
  fi
}

check_venv() {
  local py="$API_DIR/.venv/bin/python"
  if [[ ! -x "$py" ]]; then
    fail "API virtualenv missing: $py"
    return
  fi
  if sudo -u "$SETUP_USER" -H "$py" -c 'import fastapi, uvicorn' >/dev/null 2>&1; then
    ok "API virtualenv imports fastapi and uvicorn"
  else
    fail "API virtualenv cannot import fastapi and uvicorn"
  fi
}

check_proxy_binary() {
  if [[ ! -x "$PROXY_BIN" ]]; then
    fail "CLIProxy binary missing: $PROXY_BIN"
    return
  fi
  local magic
  magic="$(od -An -t x1 -N 4 "$PROXY_BIN" | tr -d ' \n')"
  if [[ "$magic" != "7f454c46" ]]; then
    fail "CLIProxy binary is not an ELF executable"
    return
  fi
  if [[ "$(owner_of "$PROXY_BIN")" != "$SETUP_USER" ]]; then
    fail "CLIProxy binary owner is $(owner_of "$PROXY_BIN"), expected $SETUP_USER"
    return
  fi
  ok "CLIProxy binary $PROXY_BIN"
  if LC_ALL=C grep -a -F -q "user id, firebase token, and company name are required" "$PROXY_BIN"; then
    ok "CLIProxy binary is our Firebase build"
  else
    fail "CLIProxy binary is not our fork; management would ask for a key (re-run company_setup.sh)"
  fi
  if [[ -f "$PROXY_DIR/internal/api/handlers/management/firebase_identity.go" ]]; then
    ok "CLIProxy source has Firebase sign-in"
  else
    fail "CLIProxy checkout has no Firebase sign-in (re-run company_setup.sh after updating $PROXY_DIR)"
  fi
}

check_secret_file() {
  local path="$1"
  local label="$2"
  local expect_owner="$3"
  if [[ ! -f "$path" ]]; then
    fail "$label missing: $path"
    return
  fi
  local mode owner
  mode="$(mode_of "$path")"
  owner="$(owner_of "$path")"
  if [[ "$mode" != "600" ]]; then
    fail "$label mode is $mode, expected 600"
  else
    ok "$label mode 600"
  fi
  if [[ "$owner" != "$expect_owner" ]]; then
    fail "$label owner is $owner, expected $expect_owner"
  else
    ok "$label owner $owner"
  fi
  if [[ ! -s "$path" ]]; then
    fail "$label is empty"
  fi
}

check_env_contract() {
  local key value
  for key in \
    SUBJECTIVE_CHAT_HOME \
    SUBJECTIVE_DEVAGENTS_CLIENT_ROOT \
    SUBJECTIVE_DEVAGENTS_LLM_WORKSPACE \
    SUBJECTIVE_DEVAGENTS_LLM_PROXY_URL \
    SUBJECTIVE_DEVAGENTS_LLM_PROXY_API_KEY \
    FIREBASE_PROJECT_ID
  do
    value="$(env_value "$key")"
    if [[ -z "$value" ]]; then
      fail "env $key is unset"
    else
      ok "env $key is set"
    fi
  done
  for key in COORDINATION_COMPANY_ID COORDINATION_CALLBACK_URL SUBJECTIVE_DEVAGENTS_WORKFLOW_SERVICE_TOKEN; do
    if [[ -z "$(env_value "$key")" ]]; then
      warn "env $key is unset; channel runs that outlive the member's sign-in fail with invalid_token"
    else
      ok "env $key is set"
    fi
  done
  value="$(env_value SUBJECTIVE_DEVAGENTS_LLM_PROXY_URL)"
  if [[ "$value" != "http://127.0.0.1:8317/v1" ]]; then
    fail "proxy URL is '$value', expected http://127.0.0.1:8317/v1"
  else
    ok "proxy URL points at localhost:8317"
  fi
  value="$(env_value SUBJECTIVE_DEVAGENTS_LLM_WORKSPACE)"
  if [[ "$value" != "$SUBJECTIVE_ROOT" || ! -d "$value" ]]; then
    fail "workspace is not $SUBJECTIVE_ROOT"
  else
    ok "workspace $value"
  fi
  value="$(env_value SUBJECTIVE_DEVAGENTS_CLIENT_ROOT)"
  if [[ "$value" != "$CHAT_DIR" || ! -d "$value" ]]; then
    fail "client root is not $CHAT_DIR"
  else
    ok "client root $value"
  fi
}

check_key_agreement() {
  local key
  key="$(env_value SUBJECTIVE_DEVAGENTS_LLM_PROXY_API_KEY)"
  if [[ -z "$key" || ! -f "$PROXY_CONFIG" ]]; then
    fail "cannot compare proxy client key with config"
    return
  fi
  if python3 - "$PROXY_CONFIG" "$key" <<'PY'
import pathlib, sys
text = pathlib.Path(sys.argv[1]).read_text(errors="replace")
key = sys.argv[2]
sys.exit(0 if key and key in text else 1)
PY
  then
    ok "proxy config contains the API client key"
  else
    fail "proxy config does not contain the API client key"
  fi
}

check_unit() {
  local unit="$1"
  local marker="$2"
  local unit_path="/etc/systemd/system/$unit"
  if [[ ! -f "$unit_path" ]]; then
    fail "unit file missing: $unit_path"
    return
  fi
  if ! grep -F -q "$marker" "$unit_path"; then
    fail "$unit does not reference $marker"
  else
    ok "$unit references its program"
  fi
  if grep -q "^ExecStartPre=${COMPANY_GUARD}$" "$unit_path"; then
    ok "$unit refuses to start without a company name"
  else
    fail "$unit can start with no company name; re-run company_setup.sh"
  fi
  if systemctl is-enabled --quiet "$unit"; then
    ok "$unit enabled"
  else
    fail "$unit is not enabled"
  fi
  if systemctl is-active --quiet "$unit"; then
    local user pid
    user="$(systemctl show -p User --value "$unit")"
    pid="$(systemctl show -p MainPID --value "$unit")"
    if [[ "$user" == "$SETUP_USER" && "$pid" != "0" ]]; then
      ok "$unit active pid $pid user $user"
    else
      fail "$unit active but user='$user' pid='$pid'"
    fi
  else
    fail "$unit is not active"
  fi
}

check_public_dns() {
  local company label ip zone name got
  company="$(head -n 1 "$COMPANY_FILE" 2>/dev/null || true)"
  if [[ -z "$company" ]]; then
    fail "public DNS not checked; company file is empty"
    return
  fi
  label="$(python3 - "$company" <<'PY'
import re, sys
label = re.sub(r"[^a-z0-9]+", "-", sys.argv[1].strip().lower()).strip("-")[:63].strip("-")
print(label)
PY
)"
  if [[ -z "$label" ]]; then
    fail "public DNS not checked; company name does not make a DNS label"
    return
  fi
  ip="$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}')"
  for zone in $API_TLS_ZONES; do
    name="${label}-devagents.${zone}"
    got="$(python3 - "$name" "$zone" <<'PY'
import random, socket, struct, sys
name, zone = sys.argv[1], sys.argv[2]

def read_name(data, offset):
    labels, jumped, end, hops = [], False, offset, 0
    while True:
        length = data[offset]
        if length == 0:
            return ".".join(labels), (end if jumped else offset + 1)
        if length & 0xC0 == 0xC0:
            if not jumped:
                end = offset + 2
            offset = ((length & 0x3F) << 8) | data[offset + 1]
            jumped, hops = True, hops + 1
            if hops > 20:
                raise ValueError("dns pointer loop")
            continue
        offset += 1
        labels.append(data[offset:offset + length].decode())
        offset += length

def query(qname, server, qtype):
    header = struct.pack(">HHHHHH", random.randint(0, 65535), 0x0100, 1, 0, 0, 0)
    question = b"".join(bytes([len(p)]) + p.encode() for p in qname.rstrip(".").split("."))
    question += b"\x00" + struct.pack(">HH", qtype, 1)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(5)
    sock.sendto(header + question, (server, 53))
    data, _ = sock.recvfrom(2048)
    _rid, flags, qd, an, _ns, _ar = struct.unpack(">HHHHHH", data[:12])
    if flags & 0xF:
        return []
    _n, i = read_name(data, 12)
    i += 4
    answers = []
    for _ in range(an):
        _n, i = read_name(data, i)
        typ, _cls, _ttl, rdlen = struct.unpack(">HHIH", data[i:i + 10])
        start = i + 10
        i = start + rdlen
        if typ == qtype == 1 and rdlen == 4:
            answers.append(".".join(str(b) for b in data[start:start + 4]))
        elif typ == qtype == 2:
            host, _ = read_name(data, start)
            answers.append(host)
    return answers

ns = query(zone, "1.1.1.1", 2)
ns_ip = query(ns[0].rstrip("."), "1.1.1.1", 1)[0] if ns else ""
print(" ".join(query(name, ns_ip, 1) if ns_ip else []))
PY
)"
    if [[ " $got " == *" $ip "* ]]; then
      ok "DevAgents DNS $name -> $ip"
    else
      fail "DevAgents DNS $name does not point at this machine (${got:-no A record})"
    fi
    name="${label}-cliproxy.${zone}"
    got="$(python3 - "$name" "$zone" <<'PY'
import random, socket, struct, sys
name, zone = sys.argv[1], sys.argv[2]

def read_name(data, offset):
    labels, jumped, end, hops = [], False, offset, 0
    while True:
        length = data[offset]
        if length == 0:
            return ".".join(labels), (end if jumped else offset + 1)
        if length & 0xC0 == 0xC0:
            if not jumped:
                end = offset + 2
            offset = ((length & 0x3F) << 8) | data[offset + 1]
            jumped, hops = True, hops + 1
            if hops > 20:
                raise ValueError("dns pointer loop")
            continue
        offset += 1
        labels.append(data[offset:offset + length].decode())
        offset += length

def query(qname, server, qtype):
    header = struct.pack(">HHHHHH", random.randint(0, 65535), 0x0100, 1, 0, 0, 0)
    question = b"".join(bytes([len(p)]) + p.encode() for p in qname.rstrip(".").split("."))
    question += b"\x00" + struct.pack(">HH", qtype, 1)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(5)
    sock.sendto(header + question, (server, 53))
    data, _ = sock.recvfrom(2048)
    _rid, flags, qd, an, _ns, _ar = struct.unpack(">HHHHHH", data[:12])
    if flags & 0xF:
        return []
    _n, i = read_name(data, 12)
    i += 4
    answers = []
    for _ in range(an):
        _n, i = read_name(data, i)
        typ, _cls, _ttl, rdlen = struct.unpack(">HHIH", data[i:i + 10])
        start = i + 10
        i = start + rdlen
        if typ == qtype == 1 and rdlen == 4:
            answers.append(".".join(str(b) for b in data[start:start + 4]))
        elif typ == qtype == 2:
            host, _ = read_name(data, start)
            answers.append(host)
    return answers

ns = query(zone, "1.1.1.1", 2)
ns_ip = query(ns[0].rstrip("."), "1.1.1.1", 1)[0] if ns else ""
print(" ".join(query(name, ns_ip, 1) if ns_ip else []))
PY
)"
    if [[ "$CLIPROXY_PUBLIC" == "1" ]]; then
      if [[ -n "$got" ]]; then
        ok "CLIProxy DNS $name resolves"
      else
        fail "CLIProxy DNS $name has no A record"
      fi
    fi
  done
}

check_listeners() {
  local rows
  rows="$(ss -ltn 'sport = :8317' | awk 'NR > 1 { print $4 }')"
  if [[ -z "$rows" ]]; then
    fail "nothing is listening on port 8317"
  elif grep -Eq '(^|[^0-9])(\*|0\.0\.0\.0|\[::\]):8317$' <<<"$rows"; then
    if [[ "$CLIPROXY_PUBLIC" == "1" ]]; then
      ok "CLIProxy listens on all interfaces for the dashboard: $rows"
    else
      fail "CLIProxy is listening outside localhost: $rows (CLIPROXY_PUBLIC=0)"
    fi
  elif grep -q '127.0.0.1:8317' <<<"$rows"; then
    if [[ "$CLIPROXY_PUBLIC" == "1" ]]; then
      fail "CLIProxy listens on 127.0.0.1 only; the dashboard cannot reach it (re-run company_setup.sh)"
    else
      ok "CLIProxy listens on 127.0.0.1:8317"
    fi
  else
    fail "CLIProxy listener is unexpected: $rows"
  fi
  if ss -ltn 'sport = :8080' | awk 'NR > 1 { found = 1 } END { exit !found }'; then
    ok "DevAgents API listens on port 8080"
  else
    fail "nothing is listening on port 8080"
  fi
}

check_api_certificate_names() {
  local company label zone expected="" have want
  company="$(head -n 1 "$COMPANY_FILE" 2>/dev/null || true)"
  if [[ -z "$company" ]]; then
    warn "API certificate names not checked; company file is empty"
    return
  fi
  label="$(python3 - "$company" <<'PY'
import re, sys
label = re.sub(r"[^a-z0-9]+", "-", sys.argv[1].strip().lower()).strip("-")[:63].strip("-")
print(label)
PY
)"
  for zone in $API_TLS_ZONES; do
    expected+="${expected:+,}${label}-devagents.${zone}"
  done
  have="$(openssl x509 -in "$TLS_CERT" -noout -ext subjectAltName 2>/dev/null | tr ',' '\n' | sed -n 's/.*DNS://p' | tr -d ' ' | sort | paste -sd, -)"
  want="$(tr ',' '\n' <<<"$expected" | sed '/^$/d' | sort | paste -sd, -)"
  if [[ "$have" == "$want" ]]; then
    ok "API certificate covers $expected"
  else
    warn "API certificate names are '${have:-none}'; expected $expected"
  fi
}

api_base() {
  if [[ -f "$TLS_CERT" && -f "$TLS_KEY" ]]; then
    printf '%s\n' "https://127.0.0.1:8080"
  else
    printf '%s\n' "http://127.0.0.1:8080"
  fi
}

check_http() {
  local base curl_tls=()
  base="$(api_base)"
  if [[ "$base" == https:* ]]; then
    curl_tls=(-k)
    ok "API TLS files present; checking $base"
    check_api_certificate_names
  else
    warn "API has no TLS files yet; browsers on https cannot call it (see subjective-api-tls.timer); checking $base"
  fi
  local body
  if body="$(curl -fsS --max-time 5 "${curl_tls[@]}" "$base/healthz" 2>/dev/null)" && grep -q '"ok"[[:space:]]*:[[:space:]]*true' <<<"$body"; then
    ok "API /healthz ok"
  else
    fail "API /healthz did not return ok"
  fi

  # Without a Firebase project the API answers, names its company, and then refuses
  # every member with "invalid firebase token". That reads as a sign-in problem.
  if body="$(curl -fsS --max-time 5 "${curl_tls[@]}" "$base/api/auth/config" 2>/dev/null)"; then
    if grep -q '"projectId"[[:space:]]*:[[:space:]]*"[^"]' <<<"$body"; then
      ok "API sign-in has a Firebase project"
    else
      fail "API has no Firebase project: set FIREBASE_PROJECT_ID in $ENV_FILE and restart, or nobody can sign in"
    fi
    if grep -q '"companyName"[[:space:]]*:[[:space:]]*"[^"]' <<<"$body"; then
      ok "API names its company"
    else
      fail "API does not know its company name; check $COMPANY_FILE"
    fi
  else
    fail "API /api/auth/config did not answer"
  fi

  local code key curlcfg
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8317/v1/models || true)"
  if [[ "$code" == "401" ]]; then
    ok "CLIProxy rejects a request with no key"
  else
    fail "CLIProxy /v1/models without a key returned $code, expected 401"
  fi
  key="$(env_value SUBJECTIVE_DEVAGENTS_LLM_PROXY_API_KEY)"
  if [[ -z "$key" ]]; then
    fail "cannot call CLIProxy with the client key"
    return
  fi
  curlcfg="$(mktemp)"
  chmod 600 "$curlcfg"
  printf 'header = "Authorization: Bearer %s"\n' "$key" >"$curlcfg"
  local models
  models="$(mktemp)"
  code="$(curl -s -o "$models" -w '%{http_code}' --max-time 8 -K "$curlcfg" http://127.0.0.1:8317/v1/models || true)"
  rm -f "$curlcfg"
  if [[ "$code" == "200" ]]; then
    ok "CLIProxy /v1/models accepts the client key"
    check_default_models
  else
    fail "CLIProxy /v1/models with the client key returned $code, expected 200"
  fi
  rm -f "$models"
}

# Provider defaults are optional. One that is set must still be served: an operator default
# the upstream retired failed every agent relying on it. The provider list and the
# model-to-provider grouping come from DevAgents' own code, so a new provider is checked
# too and no provider or model is named here.
check_default_models() {
  local report line
  report="$(cd "$API_DIR" && set -a && . "$ENV_FILE" && set +a && \
    PYTHONPATH="${API_DIR}/src" "${API_DIR}/.venv/bin/python" - <<'PY' 2>/dev/null
import os
from subjective_devagents_fastapi.language_models.catalog import proxy_models
from subjective_devagents_fastapi.language_models.legacy import PROXY_MODEL_ENV
served = proxy_models(force=True)
for provider, env in sorted(PROXY_MODEL_ENV.items()):
    model = os.environ.get(env, "").strip()
    models = served.get(provider, [])
    if not model:
        print(f"ok   {provider}: no default set; agents use their chosen model ({len(models)} served)")
    elif model in models:
        print(f"ok   default {env}={model} is served")
    elif models:
        print(f"FAIL default {env}={model} is not served (the proxy serves {len(models)} other {provider} models); unset it or pick a served one")
    else:
        print(f"warn default {env}={model}: the proxy serves no {provider} model yet")
PY
  )" || true
  if [[ -z "$report" ]]; then
    warn "could not read the CLIProxy model list through DevAgents to check provider defaults"
    return
  fi
  while IFS= read -r line; do
    case "$line" in
      "ok   "*) ok "${line#ok   }" ;;
      "warn "*) warn "${line#warn }" ;;
      "FAIL "*) fail "${line#FAIL }" ;;
    esac
  done <<<"$report"
}

check_cliproxy_signin() {
  local unit="/etc/systemd/system/cli-proxy-api.service"
  if [[ -f "$unit" ]] && grep -q '^Environment=FIREBASE_PROJECT_ID=.' "$unit"; then
    ok "CLIProxy unit has FIREBASE_PROJECT_ID"
  else
    fail "CLIProxy unit has no FIREBASE_PROJECT_ID; management sign-in is refused"
  fi
  local body code
  body="$(mktemp)"
  code="$(curl -s -o "$body" -w '%{http_code}' --max-time 5 http://127.0.0.1:8317/v8/management/config || true)"
  if [[ "$code" == "401" ]] && grep -F -q "user id, firebase token, and company name are required" "$body"; then
    ok "CLIProxy management asks for Firebase sign-in"
  else
    fail "CLIProxy management is not our Firebase build (HTTP ${code})"
  fi
  rm -f "$body"
}

check_proxy_remote() {
  [[ "$CLIPROXY_PUBLIC" == "1" && -f "$PROXY_CONFIG" ]] || return 0
  if grep -Eq '^[[:space:]]*allow-remote:[[:space:]]*true[[:space:]]*$' "$PROXY_CONFIG"; then
    ok "CLIProxy management allow-remote true"
  else
    fail "CLIProxy management allow-remote is not true; the dashboard cannot manage it"
  fi
  if grep -Eq '^[[:space:]]+disable-auto-update-panel:[[:space:]]*true[[:space:]]*(#.*)?$' "$PROXY_CONFIG"; then
    ok "CLIProxy keeps the installed management panel"
  else
    fail "CLIProxy can update the panel independently of Firebase sign-in. Re-run company_setup.sh"
  fi
  local body code
  body="$(mktemp)"
  code="$(curl -s -o "$body" -w '%{http_code}' --max-time 5 http://127.0.0.1:8317/management.html || true)"
  if [[ "$code" == "200" ]] && grep -F -q "Sign in to CLIProxy" "$body" && ! grep -F -q "Management Key" "$body"; then
    ok "CLIProxy control panel signs in with Firebase"
  else
    fail "CLIProxy /management.html is not the Firebase sign-in page (HTTP ${code})"
  fi
  rm -f "$body"
}

# /<slug>/<slug>: the company's own repository, written by the agents. The slug
# rule matches company_setup.sh and DevAgents' architecture_file.company_slug.
check_company_clone() {
  local name slug clone xmi
  name="$(head -n 1 "$COMPANY_FILE" 2>/dev/null)"
  slug="$(python3 - "$name" <<'PY'
import re, sys
slug = re.sub(r"[^a-z0-9_]+", "_", sys.argv[1].strip().lower()).strip("_")
print("" if not slug or ".." in slug else slug[:80])
PY
)"
  if [[ -z "$slug" ]]; then
    fail "company clone: no folder name for '$name'"
    return
  fi
  clone="/${slug}/${slug}"
  if [[ ! -d "$clone" ]]; then
    fail "company clone folder missing: $clone (re-run company_setup.sh)"
    return
  fi
  if sudo -u "$SETUP_USER" test -w "$clone"; then
    ok "company clone $clone writable by $SETUP_USER"
  else
    fail "company clone $clone is not writable by $SETUP_USER (re-run company_setup.sh)"
  fi
  if getfacl -p -n "$clone" 2>/dev/null | grep -q "^default:user:$(id -u "$SETUP_USER" 2>/dev/null):rw"; then
    ok "company clone default ACL for $SETUP_USER"
  else
    fail "company clone $clone has no default ACL for $SETUP_USER; files the dashboard clones as root will be read-only to the agents"
  fi
  if git config --system --get-all safe.directory 2>/dev/null | grep -Fxq "$clone"; then
    ok "git safe.directory $clone"
  else
    fail "git safe.directory missing for $clone"
  fi
  if sudo -u "$SETUP_USER" HOME="$(getent passwd "$SETUP_USER" | cut -d: -f6)" \
      git config --global --get-all safe.directory 2>/dev/null | grep -Fxq '*'; then
    ok "git safe.directory * for $SETUP_USER"
  else
    fail "$SETUP_USER does not trust root-owned repositories; agent git calls fail with dubious ownership (worktree_observation_failed). Re-run company_setup.sh"
  fi
  if [[ -x /usr/local/sbin/subjective-company-acl-fix ]] && systemctl is-enabled --quiet subjective-company-acl.timer 2>/dev/null \
      && systemctl is-active --quiet subjective-company-acl.timer; then
    ok "subjective-company-acl.timer keeps files root creates in $clone writable by $SETUP_USER"
  else
    fail "subjective-company-acl.timer is not running; files root builds or checks out become read-only to the agents (re-run company_setup.sh)"
  fi
  # Convention: the company's code is always at /<company>/<company>/workspace, usually a
  # symlink to the clone of its main repository. DevAgents runs agents there.
  local workspace="$clone/workspace" repo
  if [[ ! -d "$workspace" ]]; then
    warn "company workspace $workspace missing: agents work in $(env_value SUBJECTIVE_DEVAGENTS_LLM_WORKSPACE) instead (clone the company repository and link it as $workspace)"
    return
  fi
  repo="$(readlink -f "$workspace")"
  if [[ ! -e "$repo/.git" ]]; then
    fail "company workspace $workspace ($repo) is not a git repository"
    return
  fi
  if sudo -u "$SETUP_USER" git -C "$repo" rev-parse --verify -q HEAD >/dev/null 2>&1; then
    ok "company workspace $workspace -> $repo; agents work there"
  else
    fail "$SETUP_USER cannot run git in the company workspace $repo"
  fi
  # Files $SETUP_USER owns but keeps read-only (a JDK's legal notices) are its own to chmod.
  # Git keeps its objects read-only for everyone and never rewrites them, also in a nested
  # repository that has its own .git folder (websites/virtuaglass_com).
  local denied
  denied="$(sudo -u "$SETUP_USER" find "$repo" -path "$repo/.git" -prune -o -path "$repo/.worktrees" -prune -o -path "*/.git/objects" -prune -o ! -type l ! -writable ! -user "$SETUP_USER" -print 2>/dev/null | head -n 3)"
  if [[ -n "$denied" ]]; then
    fail "company clone has files $SETUP_USER cannot write, e.g. ${denied//$'\n'/, } (re-run company_setup.sh)"
  else
    ok "company clone files writable by $SETUP_USER"
  fi
  xmi="$clone/architecture/${slug}.xmi"
  if [[ -s "$xmi" ]]; then
    ok "architecture model $xmi ($(stat -c '%s' "$xmi") bytes)"
  else
    warn "architecture model missing or empty: $xmi; the UML editor opens the latest saved version instead"
  fi
}

check_update_timer() {
  local status_file=/var/lib/subjective-devagents/update.json
  if systemctl is-enabled --quiet subjective-devagents-update.timer 2>/dev/null; then
    ok "update timer enabled (follows the tested 'stable' tag)"
  else
    warn "subjective-devagents-update.timer not enabled; DevAgents updates only by hand (re-run company_setup.sh)"
    return
  fi
  if [[ -f "$status_file" ]]; then
    local outcome detail
    outcome="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("outcome",""))' "$status_file" 2>/dev/null)"
    detail="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("at",""), d.get("detail",""))' "$status_file" 2>/dev/null)"
    case "$outcome" in
      current|updated|available) ok "last update check: $outcome ($detail)" ;;
      # Agent turns were running: the release waits for an idle moment (forced after 6 h).
      deferred) ok "last update check: deferred ($detail)" ;;
      *) warn "last update check: $outcome ($detail); see journalctl -t devagents-update" ;;
    esac
  else
    warn "update timer has not run yet"
  fi
}

# DevAgents 54eeb7a: a finish receipt the coordination journal refuses for good goes to
# coordination_completions_dead after one try; others back off from 5 s to 10 min. Older
# releases resent a refused receipt every second forever. The service creates both tables
# when it starts, so they show that the running release has the fix. Reads only the schema.
check_completion_replay() {
  local src="$API_DIR/src/subjective_devagents_fastapi" db home missing
  if [[ -f "$src/secret_redaction.py" ]] && grep -q '^REPLAY_PERMANENT' "$src/collaboration.py" 2>/dev/null; then
    ok "DevAgents backs off and dead-letters refused finish receipts"
  else
    fail "DevAgents in $API_DIR resends refused finish receipts every second (needs 54eeb7a). Update DevAgents (stable tag)."
    return
  fi
  db="$(env_value SUBJECTIVE_LANGUAGE_MODELS_DB)"
  if [[ -z "$db" ]]; then
    home="$(env_value SUBJECTIVE_CHAT_HOME)"
    db="${home:-/home/${SETUP_USER}/.subjective_chat}/language_models.sqlite3"
  fi
  missing="$(python3 - "$db" <<'PY'
import sqlite3, sys
try:
    db = sqlite3.connect("file:%s?mode=ro" % sys.argv[1], uri=True)
    names = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
except sqlite3.Error:
    names = set()
for table in ("coordination_completion_retries", "coordination_completions_dead"):
    if table not in names:
        print(table)
PY
)"
  if [[ -n "$missing" ]]; then
    fail "$db lacks $(tr '\n' ' ' <<<"$missing")- the running service predates the checkout (restart subjective-devagents-fastapi.service)"
    return
  fi
  ok "finish-receipt retry and dead-letter tables in $db"
  local dead
  dead="$(python3 -c 'import sqlite3,sys; print(sqlite3.connect("file:%s?mode=ro" % sys.argv[1], uri=True).execute("SELECT count(*) FROM coordination_completions_dead").fetchone()[0])' "$db" 2>/dev/null || echo "?")"
  if [[ "$dead" != "0" ]]; then
    warn "$dead finish receipt(s) refused for good in coordination_completions_dead (journalctl -u subjective-devagents-fastapi.service | grep -i 'dead letter')"
  fi
}

# The company's Key Vault lives in DevAgents on this server (company_key_vault.py).
# Checks the encryption key, that a same-UID shell cannot read it back out of the
# running process, the vault file, the routes, and the dashboard's owner/admin check.
check_key_vault() {
  local key
  key="$(env_value SUBJECTIVE_KEY_VAULT_KEY)"
  if [[ -z "$key" ]]; then
    fail "env SUBJECTIVE_KEY_VAULT_KEY is unset; the Key Vault cannot open (re-run company_setup.sh)"
  elif [[ "$key" =~ ^[0-9a-fA-F]{64}$ || "$key" =~ ^[A-Za-z0-9_-]{43}=?$ ]]; then
    ok "env SUBJECTIVE_KEY_VAULT_KEY is set (32-byte key)"
  else
    fail "env SUBJECTIVE_KEY_VAULT_KEY is not 64 hex digits or 32 bytes of base64url"
  fi
  if [[ -z "$(env_value COORDINATION_COMPANY_ID)" ]]; then
    fail "Key Vault has no company: COORDINATION_COMPANY_ID is unset"
  fi

  # DevAgents drops the key from its environment and marks itself non-dumpable at
  # startup, so /proc/<pid>/environ belongs to root and agent shells cannot read it.
  local pids pid open=0
  pids="$(ss -ltnpH 'sport = :8080' 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u)"
  if [[ -z "$pids" ]]; then
    fail "Key Vault seal not checked; no process listens on port 8080"
  else
    for pid in $pids; do
      if sudo -u "$SETUP_USER" cat "/proc/$pid/environ" >/dev/null 2>&1; then
        open=$((open + 1))
      fi
    done
    if [[ "$open" -eq 0 ]]; then
      ok "Key Vault key sealed: $SETUP_USER cannot read the DevAgents process environment"
    else
      fail "$SETUP_USER can read the DevAgents process environment; the Key Vault key is not sealed (restart the API)"
    fi
  fi

  local home db mode owner
  db="$(env_value SUBJECTIVE_KEY_VAULT_DB)"
  home="$(env_value SUBJECTIVE_CHAT_HOME)"
  db="${db:-${home:-/home/$SETUP_USER/.subjective_chat}/key_vault.sqlite3}"
  if [[ -f "$db" ]]; then
    mode="$(mode_of "$db")"
    owner="$(owner_of "$db")"
    if [[ "$mode" == "600" && "$owner" == "$SETUP_USER" ]]; then
      ok "Key Vault file $db mode 600 owner $owner"
    else
      fail "Key Vault file $db is mode $mode owner $owner, expected 600 $SETUP_USER"
    fi
    if command -v sqlite3 >/dev/null && ! sqlite3 -readonly "$db" "SELECT 1 FROM key_vault_secret LIMIT 0" >/dev/null 2>&1; then
      fail "Key Vault file $db has no key_vault_secret table"
    fi
  else
    ok "Key Vault file not created yet; DevAgents creates $db on first use"
  fi
  printf 'note Key Vault backup: keep %s and %s together; without the key the secrets cannot be read\n' "$ENV_FILE" "$db"

  local base curl_tls=() code
  base="$(api_base)"
  [[ "$base" == https:* ]] && curl_tls=(-k)
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${curl_tls[@]}" "$base/api/company-key-vault/secrets" || true)"
  if [[ "$code" == "401" ]]; then
    ok "Key Vault API answers and refuses a request with no sign-in"
  elif [[ "$code" == "404" ]]; then
    fail "Key Vault API missing (/api/company-key-vault returned 404); update DevAgents"
  else
    fail "Key Vault API without a sign-in returned $code, expected 401"
  fi

  # Owners and admins are named by the dashboard. Ask about a user that cannot exist:
  # the answer must be {"allowed":false}, which also proves the service token works.
  local token company api curlcfg body
  token="$(env_value SUBJECTIVE_DEVAGENTS_WORKFLOW_SERVICE_TOKEN)"
  company="$(env_value COORDINATION_COMPANY_ID)"
  api="$(env_value SUBJECTIVE_DEVAGENTS_WORKFLOW_API)"
  api="${api:-https://dashboard.subjectivetechnologies.com/api/worktwins}"
  api="${api%/}"
  if [[ -z "$token" || -z "$company" ]]; then
    fail "Key Vault owner check not tested; service token or company id is unset"
    return
  fi
  curlcfg="$(mktemp)"
  chmod 600 "$curlcfg"
  printf 'header = "X-Workflow-Service-Token: %s"\n' "$token" >"$curlcfg"
  body="$(curl -sS --max-time 10 -K "$curlcfg" -A 'Mozilla/5.0 (Subjective company verify)' \
    -H 'Content-Type: application/json' --data '{"user":"company-verify-probe-not-a-user"}' \
    "$api/companies/$company/key-vault-access" 2>/dev/null || true)"
  rm -f "$curlcfg"
  if grep -q '"allowed"[[:space:]]*:[[:space:]]*false' <<<"$body"; then
    ok "Key Vault owner check: the dashboard answers for this company"
  else
    fail "Key Vault owner check failed at $api (answer: ${body:0:120}); nobody can open the vault"
  fi
}

check_provider_logins() {
  local count
  if [[ ! -d "$PROXY_DIR/auths" ]]; then
    warn "CLIProxy auth directory missing: $PROXY_DIR/auths"
    return
  fi
  count="$(find "$PROXY_DIR/auths" -maxdepth 1 -type f -name '*.json' | wc -l)"
  if [[ "$count" -eq 0 ]]; then
    warn "no provider logins in $PROXY_DIR/auths; the proxy is up and a chat turn still needs one"
  else
    ok "provider login files: $count"
  fi
}

# worktwins-ai-agents: the AI users' WorkFootPrints (company_setup.sh, AI_AGENTS=0 skips).
# Code in services/worktwins_ai_agents, data in data/worktwins_ai_agents. No live
# session, no AI user list yet and nothing submitted yet are warnings: posting waits
# for a collaborator's DevAgents session, and an AI user with no chats has nothing.
check_ai_agents() {
  if [[ "$AI_AGENTS" != "1" ]]; then
    ok "worktwins-ai-agents skipped (AI_AGENTS=$AI_AGENTS)"
    return
  fi
  check_git_repo "$AI_DIR" "AI agents"
  [[ -d "$AI_DIR" ]] || return
  local status line missing=0 count=0
  status="$(git_as_root "$AI_DIR" submodule status 2>&1)"
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    count=$((count + 1))
    if [[ "$line" == -* ]]; then
      missing=1
      fail "AI agents submodule not checked out: ${line#* }"
    fi
  done <<<"$status"
  if [[ "$count" -lt 2 ]]; then
    fail "AI agents submodules: expected workfootprint and the datasource, got $count"
  elif [[ "$missing" -eq 0 ]]; then
    ok "AI agents submodules checked out ($count)"
  fi

  if [[ ! -x "$AI_BIN" ]]; then
    fail "AI agents command missing: $AI_BIN (re-run company_setup.sh)"
    return
  fi
  if "$AI_DIR/.venv/bin/python" -c 'import torch, transformers, worktwins_ai_agents' >/dev/null 2>&1; then
    ok "AI agents virtualenv imports torch, transformers and worktwins_ai_agents"
  else
    fail "AI agents virtualenv cannot import torch, transformers and worktwins_ai_agents"
  fi
  local model
  model="$(cd /tmp && HF_HOME="$AI_STATE/hf" "$AI_DIR/.venv/bin/python" -m worktwins_ai_agents.footprint status 2>/dev/null \
    | python3 -c 'import json,sys; e=json.loads(sys.stdin.readline()).get("embedding",{}); print(("yes " if e.get("installed") else "no ") + str(e.get("model_id","")))' 2>/dev/null)"
  case "$model" in
    yes*) ok "AI agents embedding model installed: ${model#yes }" ;;
    *) fail "AI agents embedding model not installed in $AI_STATE/hf (re-run company_setup.sh)" ;;
  esac
  # No local language model on a company server.
  if [[ -n "$(find "$AI_STATE/hf" -maxdepth 3 -iname '*qwen*' -print -quit 2>/dev/null)" ]]; then
    fail "a Qwen model is present in $AI_STATE/hf; company servers use CLIProxy for text"
  fi

  local dir label
  for dir in "$AI_STATE" "$AI_SESSION_DIR"; do
    label="AI agents data"
    [[ "$dir" == "$AI_SESSION_DIR" ]] && label="AI agents session folder"
    if [[ ! -d "$dir" ]]; then
      fail "$label missing: $dir (re-run company_setup.sh)"
    # The setgid bit /subjective carries (2775) is inherited and harmless: compare the permissions only.
    elif [[ "$(mode_of "$dir")" =~ ^2?700$ && "$(owner_of "$dir")" == "$SETUP_USER" ]]; then
      ok "$label $dir mode 700 $SETUP_USER"
    else
      fail "$label $dir is mode $(mode_of "$dir") owner $(owner_of "$dir"), expected 700 $SETUP_USER"
    fi
  done
  if [[ -f "$AI_SESSION_DIR/session.json" && "$(mode_of "$AI_SESSION_DIR/session.json")" != "600" ]]; then
    fail "AI agents session file is mode $(mode_of "$AI_SESSION_DIR/session.json"), expected 600"
  fi
  if [[ -f "$API_DIR/src/subjective_devagents_fastapi/ai_session_handoff.py" ]]; then
    ok "DevAgents hands member sessions to worktwins-ai-agents"
  else
    fail "DevAgents in $API_DIR has no session hand-off (ai_session_handoff.py); WorkFootPrints are never submitted. Update DevAgents (stable tag)."
  fi

  local summary
  summary="$( cd "$AI_STATE" 2>/dev/null && WORKTWINS_AI_AGENTS_STATE="$AI_STATE" "$AI_BIN" status 2>/dev/null \
    | python3 -c '
import json, sys
d = json.load(sys.stdin)
s = d.get("live_session", {})
print(d.get("company_id") or "-", "yes" if s.get("live") else "no", s.get("email") or "-",
      d.get("ai_users", 0), d.get("pending", 0), d.get("submitted", 0))' 2>/dev/null )"
  local company live email users pending sent
  read -r company live email users pending sent <<<"${summary:-- unknown - 0 0 0}"
  if [[ "$company" =~ ^company_[A-Za-z0-9]{1,64}$ ]]; then
    ok "AI agents company id $company"
    local coord
    coord="$(env_value COORDINATION_COMPANY_ID)"
    if [[ -n "$coord" && "$coord" != "$company" ]]; then
      fail "AI agents company id $company differs from the API's COORDINATION_COMPANY_ID $coord"
    fi
  else
    fail "AI agents has no company id: COORDINATION_COMPANY_ID in $ENV_FILE, or WORKTWINS_COMPANY_ID in $AI_STATE/config.env"
  fi

  local unit_path="/etc/systemd/system/$AI_UNIT"
  if [[ ! -f "$unit_path" ]]; then
    fail "unit file missing: $unit_path"
  else
    if grep -F -q "$AI_BIN" "$unit_path"; then
      ok "$AI_UNIT references its program"
    else
      fail "$AI_UNIT does not reference $AI_BIN"
    fi
    if systemctl is-enabled --quiet "$AI_UNIT"; then
      ok "$AI_UNIT enabled"
    else
      fail "$AI_UNIT is not enabled"
    fi
    if systemctl is-active --quiet "$AI_UNIT"; then
      local user pid mem
      user="$(systemctl show -p User --value "$AI_UNIT")"
      pid="$(systemctl show -p MainPID --value "$AI_UNIT")"
      mem="$(systemctl show -p MemoryCurrent --value "$AI_UNIT")"
      [[ "$mem" =~ ^[0-9]+$ ]] || mem=0
      if [[ "$user" == "root" && "$pid" != "0" ]]; then
        ok "$AI_UNIT active pid $pid user root memory $(( ${mem:-0} / 1048576 )) MiB"
      else
        fail "$AI_UNIT active but user='$user' pid='$pid'"
      fi
    else
      fail "$AI_UNIT is not active"
    fi
  fi

  if [[ "$live" == "yes" ]]; then
    ok "AI agents live session ($email): WorkFootPrints are being submitted"
  else
    warn "AI agents: no live session; WorkFootPrints are submitted while a collaborator uses this server's DevAgents through the dashboard"
  fi
  if [[ "$users" -eq 0 ]]; then
    warn "AI agents: no AI user list yet; it is fetched during the first live session"
  elif [[ "$sent" -gt 0 ]]; then
    ok "AI agents: $users AI users, $sent with a submitted WorkFootPrint, $pending waiting"
  else
    warn "AI agents: $users AI users, no WorkFootPrint submitted yet ($pending waiting)"
  fi
}

if [[ "$AI_ONLY" -eq 1 ]]; then
  check_ai_agents
  echo
  if [[ "$failures" -eq 0 ]]; then
    printf 'passed (%s warning(s))\n' "$warnings"
    exit 0
  fi
  printf 'failed %s check(s), %s warning(s)\n' "$failures" "$warnings"
  exit 1
fi

check_company
check_user
check_git_repo "$API_DIR" "DevAgents API"
check_git_repo "$PROXY_DIR" "CLIProxy"
check_git_repo "$CHAT_DIR" "chat UI"
check_submodules
check_venv
check_proxy_binary
check_secret_file "$ENV_FILE" "API env" root
check_secret_file "$PROXY_CONFIG" "CLIProxy config" "$SETUP_USER"
check_secret_file "$MGMT_KEY_FILE" "CLIProxy management key" root
check_env_contract
check_key_agreement
if [[ -x "$RUNNER" ]]; then
  ok "API runner $RUNNER"
else
  fail "API runner missing: $RUNNER"
fi
if [[ -x "$COMPANY_GUARD" ]]; then
  ok "company-name guard $COMPANY_GUARD"
else
  fail "company-name guard missing: $COMPANY_GUARD (re-run company_setup.sh)"
fi
check_unit "cli-proxy-api.service" "$PROXY_BIN"
check_unit "subjective-devagents-fastapi.service" "$RUNNER"
check_listeners
check_public_dns
check_http
check_key_vault
check_cliproxy_signin
check_proxy_remote
check_company_clone
check_update_timer
check_completion_replay
check_provider_logins
check_ai_agents

echo
if [[ "$failures" -eq 0 ]]; then
  printf 'passed (%s warning(s))\n' "$warnings"
  exit 0
fi
printf 'failed %s check(s), %s warning(s)\n' "$failures" "$warnings"
exit 1
