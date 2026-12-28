#!/usr/bin/env bash
#
# company_setup.sh — provision a blank Ubuntu VPS with DevAgents API and CLIProxy.
#
# Usage:
#   sudo company_setup.sh <company_name>
#   company_setup.sh --dry-run <company_name>
#   sudo company_setup.sh --ai-agents-only <company_name>
#
# Writes the company name to /company_name.
# Creates /subjective and clones only what those two services execute:
#
#   services/subjective_devagents_fastapi   API, plus its plugin and lib submodules
#   services/CLIProxyAPI                    our fork; setup builds this binary
#   clients/desktop/subjective_chat         browser UI the API serves
#
# Then, as root, it installs and starts two systemd units:
#
#   cli-proxy-api.service                   0.0.0.0:8317
#   subjective-devagents-fastapi.service    0.0.0.0:8080
#
# and, unless AI_AGENTS=0, a third one that listens on no port:
#
#   worktwins-ai-agents.service             services/worktwins_ai_agents, as root
#
# It turns the company AI users' DevAgents chats into WorkFootPrints, all the
# time, and submits them to the semantizer while a collaborator's DevAgents
# session is alive: DevAgents hands the verified token to
# /subjective/data/worktwins_ai_agents/session/. The server keeps no long-lived
# credential. One service serves every AI user of the company. Text goes through
# this server's CLIProxy; vectors come from a local MiniLM. No local language
# model is installed. The company id is the API env's COORDINATION_COMPANY_ID
# (or WORKTWINS_COMPANY_ID for this run). Code is in
# /subjective/services/worktwins_ai_agents, data in
# /subjective/data/worktwins_ai_agents (mode 700, never removed by a re-run).
#
# The web dashboard reaches CLIProxy through Cloudflare at
# https://<company>-cliproxy.<zone>. This script publishes that name, the
# DevAgents names, and the origin rule that forwards CLIProxy to port 8317.
# Set CLOUDFLARE_API_TOKEN, or CLOUDFLARE_EMAIL and CLOUDFLARE_API_KEY.
# Names that already point here are left alone. A name that points somewhere
# else is refused. With no credentials, setup stops if the names do not
# already resolve to this machine. The host firewall is not changed: these
# units listen on all interfaces, and a closed provider firewall was not
# what left the names unreachable.
# CLIProxy listens on all interfaces with management.allow-remote: true and
# the control panel on. Model calls need the client key (/v1). The management
# panel signs in with the Firebase user id, the Firebase token, and the
# company name. Setup builds that binary from this fork. The upstream
# release, which asks for a management key, is not installed.
# CLIPROXY_PUBLIC=0 keeps the old localhost-only mode and skips the proxied
# CLIProxy name.
# The client key is generated once and stored in
# /etc/subjective-devagents-fastapi.env (mode 600). It is not printed.
#
# Not installed. They are not required to execute the API or CLIProxy:
#   nginx on 127.0.0.1:8788 and the port-80 socket (public hostname front)
#   legacy Node chat on :8787
#   logs service on :8799
#   vendor CLIs (claude, codex, grok, cursor)
#   GitHub Actions runners, IRC
#
# Provider OAuth files under CLIProxyAPI/auths/ are also not created. The proxy
# process starts without them. A model call works after a login, for example:
#   sudo -u subjective /subjective/services/CLIProxyAPI/bin/cli-proxy-api \
#     --config /subjective/services/CLIProxyAPI/config.yaml --claude-login
#
# It also prepares /<slug>/<slug> (e.g. /cardnexia/cardnexia), where the
# company's own repository is cloned and where the agents write its model and
# code: default ACLs let the service user write there even though the dashboard
# clones it as root, and a system safe.directory lets either user run git there.
#
# Re-running keeps existing checkouts, keys, env, and unit files. A CLIProxy
# binary that is not this fork, or that does not match the checkout, is rebuilt
# and the proxy is restarted. Setup restores the listener, remote access
# and panel settings in config.yaml and restarts the proxy if they change.
# If /subjective is already the full monorepo, the script stops and changes nothing.

set -euo pipefail

GIT_ORG="${GIT_ORG:-https://github.com/Subjective-Technologies}"
# A new DevAgents checkout starts at the tested release, the same `stable` tag the update
# timer follows, not at main's newest (possibly untested) commit. The timer only
# fast-forwards, so a checkout cloned ahead of `stable` would stay on untested code.
DEVAGENTS_REF="${DEVAGENTS_REF:-stable}"
SUBJECTIVE_ROOT="${SUBJECTIVE_ROOT:-/subjective}"
COMPANY_FILE="${COMPANY_FILE:-/company_name}"
COMPANY_GUARD="${COMPANY_GUARD:-/usr/local/sbin/subjective-require-company-name}"
SETUP_USER="${SETUP_USER:-subjective}"
ENV_FILE="${ENV_FILE:-/etc/subjective-devagents-fastapi.env}"
MGMT_KEY_FILE="${MGMT_KEY_FILE:-/etc/cli-proxy-api.management-key}"
FIREBASE_PROJECT_ID="${FIREBASE_PROJECT_ID:-subjectivetechnologies-login}"
CLIPROXY_PUBLIC="${CLIPROXY_PUBLIC:-1}"
if [[ "$CLIPROXY_PUBLIC" == "1" ]]; then
  PROXY_HOST=""
  PROXY_ALLOW_REMOTE="true"
  PROXY_DISABLE_PANEL="false"
else
  PROXY_HOST="127.0.0.1"
  PROXY_ALLOW_REMOTE="false"
  PROXY_DISABLE_PANEL="true"
fi
PROXY_CONFIG_CHANGED=0
PROXY_BINARY_CHANGED=0
# HTTPS for the DevAgents API on :8080. One certificate covers
# <company>-devagents.<zone> for every zone. The public URL is
# https://<company>-devagents.<zone>:8080. DNS is published above, before
# the certificate request. Until the names resolve, a timer retries every
# 15 minutes. API_TLS=0 disables the certificate.
API_TLS="${API_TLS:-1}"
API_TLS_ZONES="${API_TLS_ZONES:-subjectivetechnologies.com worktwins.com}"
API_TLS_DIR="/etc/subjective-devagents-fastapi/tls"

API_DIR="${SUBJECTIVE_ROOT}/services/subjective_devagents_fastapi"
PROXY_DIR="${SUBJECTIVE_ROOT}/services/CLIProxyAPI"
CHAT_DIR="${SUBJECTIVE_ROOT}/clients/desktop/subjective_chat"
PROXY_BIN="${PROXY_DIR}/bin/cli-proxy-api"
PROXY_CONFIG="${PROXY_DIR}/config.yaml"
RUNNER="${API_DIR}/run-systemd.sh"

# worktwins-ai-agents: AI users' WorkFootPrints. AI_AGENTS=0 skips it.
AI_AGENTS="${AI_AGENTS:-1}"
AI_DIR="${SUBJECTIVE_ROOT}/services/worktwins_ai_agents"
AI_BIN="${AI_DIR}/.venv/bin/worktwins-ai-agents"
# Service data lives in /subjective/data/<service> (a volume once this runs in Docker).
DATA_DIR="${SUBJECTIVE_ROOT}/data"
AI_STATE="${AI_STATE:-${DATA_DIR}/worktwins_ai_agents}"
AI_SESSION_DIR="${AI_STATE}/session"
AI_CONFIG="${AI_STATE}/config.env"
AI_UNIT="worktwins-ai-agents.service"
AI_COMPANY_ID=""
AI_COMPANY_SOURCE=""
AI_ENV_CHANGED=0
AI_UNIT_CHANGED=0

PYTHON_BIN="${PYTHON_BIN:-/usr/bin/python3}"

# No model ids are written by default. Any model id is retired sooner or later
# (claude-sonnet-4-5-20250929 in December 2026 failed every agent that relied on it).
# DevAgents uses whatever the company's CLIProxy serves, each agent keeps the model
# chosen for it, and the IDE asks for a model when one is missing or no longer served.
# An operator may still pin a provider default for this server by exporting
# SUBJECTIVE_DEVAGENTS_LLM_MODEL_<PROVIDER>=<model> before the run; it is copied as given.
MODEL_LINES="$(env | grep -E '^SUBJECTIVE_DEVAGENTS_LLM_MODEL_[A-Z0-9_]+=.+' | sort || true)"
PUBLIC_API="${SUBJECTIVE_DEVAGENTS_PUBLIC_API-}"

DRY_RUN=0
AI_ONLY=0
CLONE_ONLY=0

usage() {
  cat <<'EOF'
Usage: company_setup.sh [--dry-run] [--ai-agents-only | --company-clone-only] <company_name>

Write <company_name> to /company_name, clone the DevAgents API and CLIProxy
into /subjective, and install both as systemd services. A real run needs root.
Existing checkouts, config, and unit files are kept. CLIProxy is built from
our fork. The full Subjective monorepo at /subjective is never modified.

Public names are published when CLOUDFLARE_API_TOKEN is set, or both
CLOUDFLARE_EMAIL and CLOUDFLARE_API_KEY. The token is not printed. Without
those, the run stops if the names do not already point at this machine.

--ai-agents-only installs or updates only worktwins-ai-agents.service on a
machine that already runs DevAgents (also one whose /subjective is the full
monorepo). DNS, certificates, DevAgents and CLIProxy are not touched.

--company-clone-only sets up only /<company>/<company> on such a machine: its
ACLs, git safe.directory, and the timer that keeps files root creates there
writable by the agents. Nothing under /subjective is touched.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--dry-run) DRY_RUN=1; shift ;;
    --ai-agents-only) AI_ONLY=1; shift ;;
    --company-clone-only) CLONE_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*)
      echo "unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
    *) break ;;
  esac
done

if [[ $# -ne 1 ]]; then
  usage >&2
  exit 2
fi

COMPANY_NAME="$1"

case "$COMPANY_NAME" in
  ""|[-.]*|*/*|*$'\n'* )
    echo "refuse: company name must not be empty, start with '-' or '.', or contain a slash or newline" >&2
    exit 2
    ;;
esac

trimmed="${COMPANY_NAME#"${COMPANY_NAME%%[![:space:]]*}"}"
trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
if [[ -z "$trimmed" || "$trimmed" != "$COMPANY_NAME" ]]; then
  echo "refuse: company name has leading or trailing whitespace" >&2
  exit 2
fi

log() { printf '%s\n' "$*"; }

refuse_monorepo() {
  if [[ -e "$SUBJECTIVE_ROOT/.git" || -e "$SUBJECTIVE_ROOT/.gitmodules" ]]; then
    echo "refuse: $SUBJECTIVE_ROOT is already the full Subjective checkout. This script only creates a DevAgents API tree and will not change that checkout." >&2
    exit 1
  fi
}

read_company_file() {
  if [[ ! -e "$COMPANY_FILE" ]]; then
    return 0
  fi
  if [[ ! -f "$COMPANY_FILE" ]]; then
    echo "refuse: $COMPANY_FILE exists and is not a file" >&2
    exit 1
  fi
  local existing
  existing="$(head -n 1 "$COMPANY_FILE")"
  if [[ "$existing" != "$COMPANY_NAME" ]]; then
    echo "refuse: $COMPANY_FILE already records '$existing'" >&2
    exit 1
  fi
}

clone_repo() {
  local rel_url="$1"
  local rel_dest="$2"
  # Optional: the tag or branch a NEW checkout starts at. An existing checkout is kept.
  local start_ref="${3:-}"
  local url="$GIT_ORG/$rel_url"
  local dest="$SUBJECTIVE_ROOT/$rel_dest"

  if [[ -d "$dest/.git" || -f "$dest/.git" ]]; then
    log "keep  $dest"
    if [[ -f "$dest/.gitmodules" ]]; then
      log "submodules  $dest"
      if [[ "$DRY_RUN" -eq 1 ]]; then
        log "dry-run: git -C $dest submodule update --init --recursive"
      else
        git -C "$dest" -c 'safe.directory=*' -c url.https://github.com/.insteadOf=git@github.com: submodule update --init --recursive
      fi
    fi
    return 0
  fi
  if [[ -e "$dest" ]]; then
    echo "refuse: $dest exists and is not a git checkout" >&2
    exit 1
  fi
  log "clone $url${start_ref:+ at $start_ref}"
  log "  ->  $dest"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  # Submodule URLs in the API repo are SSH. Rewrite them to HTTPS for this clone
  # so a server with no GitHub key can fetch the public repositories.
  GIT_TERMINAL_PROMPT=0 git -c url.https://github.com/.insteadOf=git@github.com: \
    clone "$url" "$dest"
  if [[ -n "$start_ref" ]]; then
    local target
    if target="$(git -C "$dest" rev-parse -q --verify "${start_ref}^{commit}")" \
       || target="$(git -C "$dest" rev-parse -q --verify "origin/${start_ref}^{commit}")"; then
      # The default branch stays checked out, moved back to the release: the update
      # timer fast-forwards it from there.
      git -C "$dest" reset -q --hard "$target"
      log "  at  $start_ref ${target:0:7}"
    else
      log "warn $url has no $start_ref; the checkout stays at the default branch"
    fi
  fi
  GIT_TERMINAL_PROMPT=0 git -C "$dest" -c url.https://github.com/.insteadOf=git@github.com: \
    submodule update --init --recursive
}

install_packages() {
  local packages=(python3 python3-venv python3-pip git ca-certificates curl tar gzip iproute2 acl)
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: apt-get install ${packages[*]}"
    return 0
  fi
  if ! command -v apt-get >/dev/null 2>&1; then
    echo "refuse: apt-get is required (Ubuntu or Debian)" >&2
    exit 1
  fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y "${packages[@]}"
}

ensure_user() {
  if id "$SETUP_USER" >/dev/null 2>&1; then
    log "keep user $SETUP_USER"
  else
    log "useradd $SETUP_USER"
    if [[ "$DRY_RUN" -eq 0 ]]; then
      useradd --create-home --shell /bin/bash --user-group "$SETUP_USER"
    fi
  fi
  if getent group users >/dev/null 2>&1; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "dry-run: usermod -aG users $SETUP_USER"
    elif id "$SETUP_USER" >/dev/null 2>&1; then
      usermod -aG users "$SETUP_USER"
    fi
  fi
}

chown_tree() {
  local group="$SETUP_USER"
  if id "$SETUP_USER" >/dev/null 2>&1; then
    group="$(id -gn "$SETUP_USER")"
  fi
  log "chown $SETUP_USER:$group $SUBJECTIVE_ROOT"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    return 0
  fi
  chown -R "$SETUP_USER:$group" "$SUBJECTIVE_ROOT"
  chmod 2775 "$SUBJECTIVE_ROOT"
  install -d -o "$SETUP_USER" -g "$group" -m 700 "/home/$SETUP_USER/.subjective_chat"
  install -d -o "$SETUP_USER" -g "$group" -m 700 "$PROXY_DIR/auths"
  install -d -o "$SETUP_USER" -g "$group" -m 755 "$PROXY_DIR/bin"
}

ensure_python() {
  if [[ -x "$PYTHON_BIN" ]] && "$PYTHON_BIN" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)'; then
    log "python $("$PYTHON_BIN" -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
    return 0
  fi
  log "install python3.11"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    PYTHON_BIN="python3.11"
    return 0
  fi
  apt-get install -y python3.11 python3.11-venv
  PYTHON_BIN="$(command -v python3.11)"
  if [[ -z "$PYTHON_BIN" ]] || ! "$PYTHON_BIN" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)'; then
    echo "refuse: Python 3.11 or newer is required" >&2
    exit 1
  fi
  log "python $("$PYTHON_BIN" -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
}

install_venv() {
  local py="$API_DIR/.venv/bin/python"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: $PYTHON_BIN -m venv $API_DIR/.venv && pip install -e $API_DIR"
    return 0
  fi
  if [[ ! -x "$py" ]]; then
    sudo -u "$SETUP_USER" -H "$PYTHON_BIN" -m venv "$API_DIR/.venv"
  fi
  if ! sudo -u "$SETUP_USER" -H "$py" -c 'import fastapi, uvicorn' >/dev/null 2>&1; then
    sudo -u "$SETUP_USER" -H "$py" -m pip install -U pip setuptools wheel
    sudo -u "$SETUP_USER" -H "$py" -m pip install -e "$API_DIR" "requests>=2.25.1"
  fi
  log "venv $py"
}

# The string our management middleware returns when the Firebase fields are
# missing. The upstream release does not contain it; it asks for a management key.
CLIPROXY_FIREBASE_MARK="user id, firebase token, and company name are required"
CLIPROXY_FORK_MARK="internal/api/handlers/management/firebase_identity.go"

go_arch() {
  case "$(uname -m)" in
    x86_64) printf '%s\n' amd64 ;;
    aarch64|arm64) printf '%s\n' arm64 ;;
    *)
      echo "refuse: no Go toolchain for $(uname -m)" >&2
      exit 1
      ;;
  esac
}

go_at_least() {
  local bin="$1"
  "$bin" version 2>/dev/null | python3 -c '
import re, sys
major, minor = (int(x) for x in sys.argv[1:3])
match = re.search(r"go(\d+)\.(\d+)", sys.stdin.read())
raise SystemExit(0 if match and (int(match.group(1)), int(match.group(2))) >= (major, minor) else 1)
' "$2" "$3"
}

# CLIProxy's go.mod needs Go 1.26. Use one that is already installed, or fetch
# the current stable release for this machine.
ensure_go() {
  local gobin=""
  if command -v go >/dev/null 2>&1; then
    gobin="$(command -v go)"
  elif [[ -x /usr/local/go/bin/go ]]; then
    gobin="/usr/local/go/bin/go"
  fi
  if [[ -n "$gobin" ]] && go_at_least "$gobin" 1 26; then
    export PATH="$(dirname "$gobin"):${PATH}"
    log "go $("$gobin" version | awk '{print $3}')"
    return 0
  fi
  local arch json picked version filename sha url tmp
  arch="$(go_arch)"
  log "install Go 1.26+ for linux/${arch}"
  json="$(curl -fsSL -H "User-Agent: company-setup" "https://go.dev/dl/?mode=json")"
  if ! picked="$(printf '%s' "$json" | python3 -c '
import json, sys
arch = sys.argv[1]
releases = json.load(sys.stdin)

def parse(version):
    numbers = version.removeprefix("go").split(".")
    return tuple(int(part) for part in numbers[:2])

for release in releases:
    if not release.get("stable", True):
        continue
    if parse(release["version"]) < (1, 26):
        continue
    for item in release.get("files", []):
        if item.get("os") == "linux" and item.get("arch") == arch and item.get("kind") == "archive":
            print(release["version"])
            print(item["filename"])
            print(item["sha256"])
            raise SystemExit(0)
raise SystemExit("refuse: no Go release for linux/%s" % arch)
' "$arch")"; then
    exit 1
  fi
  version="$(sed -n '1p' <<<"$picked")"
  filename="$(sed -n '2p' <<<"$picked")"
  sha="$(sed -n '3p' <<<"$picked")"
  url="https://go.dev/dl/${filename}"
  tmp="$(mktemp -d)"
  log "download $url"
  curl -fL --retry 3 -o "$tmp/$filename" "$url"
  echo "${sha}  ${tmp}/${filename}" | sha256sum -c -
  rm -rf /usr/local/go
  tar -C /usr/local -xzf "$tmp/$filename"
  rm -rf "$tmp"
  export PATH="/usr/local/go/bin:${PATH}"
  if ! go_at_least /usr/local/go/bin/go 1 26; then
    echo "refuse: installed Go is older than 1.26" >&2
    exit 1
  fi
  log "go ${version}"
}

ensure_build_tools() {
  if command -v gcc >/dev/null 2>&1; then
    log "gcc $(gcc -dumpversion)"
    return 0
  fi
  log "install build-essential (CLIProxy uses CGO)"
  if ! command -v apt-get >/dev/null 2>&1; then
    echo "refuse: gcc is required to build CLIProxy" >&2
    exit 1
  fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y build-essential
}

cliproxy_head() {
  local full
  full="$(git -C "$PROXY_DIR" -c 'safe.directory=*' rev-parse HEAD)"
  printf '%s\n' "${full:0:7}"
}

# Our build embeds the Firebase error and the short commit. An upstream binary
# has neither, so a re-run replaces it instead of keeping it.
cliproxy_binary_matches() {
  local file="$1"
  local commit="$2"
  [[ -f "$file" ]] || return 1
  LC_ALL=C grep -a -F -q "$CLIPROXY_FIREBASE_MARK" "$file" || return 1
  LC_ALL=C grep -a -F -q "$commit" "$file"
}

refuse_foreign_cliproxy() {
  echo "refuse: ${PROXY_DIR} is not our CLIProxy (missing ${CLIPROXY_FORK_MARK}). Setup builds Subjective-Technologies/CLIProxyAPI and does not install the upstream release." >&2
  exit 1
}

install_cliproxy_binary() {
  local commit=""
  if [[ "$DRY_RUN" -eq 1 ]]; then
    if [[ -d "$PROXY_DIR/.git" || -f "$PROXY_DIR/.git" ]]; then
      [[ -f "$PROXY_DIR/$CLIPROXY_FORK_MARK" ]] || refuse_foreign_cliproxy
      commit="$(cliproxy_head)"
      if cliproxy_binary_matches "$PROXY_BIN" "$commit"; then
        log "dry-run: keep $PROXY_BIN ($commit)"
        return 0
      fi
    fi
    log "dry-run: build $PROXY_DIR (our Firebase CLIProxy) -> $PROXY_BIN"
    return 0
  fi
  [[ -f "$PROXY_DIR/$CLIPROXY_FORK_MARK" ]] || refuse_foreign_cliproxy
  commit="$(cliproxy_head)"
  if cliproxy_binary_matches "$PROXY_BIN" "$commit"; then
    log "keep $PROXY_BIN ($commit)"
    return 0
  fi
  ensure_go
  ensure_build_tools
  local built out group
  built="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  out="$(mktemp /tmp/cli-proxy-api.build.XXXXXX)"
  log "build CLIProxy ${commit} (our Firebase sign-in)"
  mkdir -p /var/cache/company-setup/go /var/cache/company-setup/gomod
  if ! (
    cd "$PROXY_DIR"
    export GOCACHE=/var/cache/company-setup/go
    export GOMODCACHE=/var/cache/company-setup/gomod
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0=safe.directory
    export GIT_CONFIG_VALUE_0='*'
    CGO_ENABLED=1 GOOS=linux go build -buildvcs=false \
      -ldflags="-s -w -X 'main.Version=${commit}' -X 'main.Commit=${commit}' -X 'main.BuildDate=${built}'" \
      -o "$out" ./cmd/server/
  ); then
    rm -f "$out"
    echo "refuse: CLIProxy build failed" >&2
    exit 1
  fi
  if ! cliproxy_binary_matches "$out" "$commit"; then
    rm -f "$out"
    echo "refuse: built CLIProxy has no Firebase sign-in" >&2
    exit 1
  fi
  group="$(id -gn "$SETUP_USER")"
  install -d -o "$SETUP_USER" -g "$group" -m 755 "$PROXY_DIR/bin"
  install -o "$SETUP_USER" -g "$group" -m 755 "$out" "$PROXY_BIN"
  rm -f "$out"
  PROXY_BINARY_CHANGED=1
  log "installed $PROXY_BIN ($commit)"
}

write_env_file() {
  if [[ -f "$ENV_FILE" ]]; then
    log "keep $ENV_FILE"
    return 0
  fi
  log "write $ENV_FILE"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    return 0
  fi
  local key
  key="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
  umask 077
  cat >"$ENV_FILE" <<EOF
SUBJECTIVE_CHAT_HOME=/home/${SETUP_USER}/.subjective_chat
SUBJECTIVE_DEVAGENTS_CLIENT_ROOT=${CHAT_DIR}
SUBJECTIVE_DEVAGENTS_SERVE_UI=1
SUBJECTIVE_DEVAGENTS_PUBLIC_API=${PUBLIC_API}
SUBJECTIVE_DEVAGENTS_AUTH_MODE=owner
# The Firebase project whose accounts may sign in. Members reach this server through
# the dashboard, which signs them in there, so our project is the default. A company
# with its own project overrides it with FIREBASE_PROJECT_ID=... before the run.
# Unset, every token is refused as "invalid firebase token".
FIREBASE_PROJECT_ID=${FIREBASE_PROJECT_ID}
# Only the browser sign-in form in the DevAgents UI needs these.
# FIREBASE_AUTH_DOMAIN=
# FIREBASE_API_KEY=
# FIREBASE_APP_ID=
# SUBJECTIVE_DEVAGENTS_DASHBOARD_URL=
# SUBJECTIVE_DEVAGENTS_PARENT_ORIGINS=
SUBJECTIVE_DEVAGENTS_EXEC_ENABLED=0
SUBJECTIVE_DEVAGENTS_LLM_WORKSPACE=${SUBJECTIVE_ROOT}
SUBJECTIVE_DEVAGENTS_LLM_PROXY_URL=http://127.0.0.1:8317/v1
SUBJECTIVE_DEVAGENTS_LLM_PROXY_API_KEY=${key}
${MODEL_LINES}
PYTHONPATH=${API_DIR}/src:${API_DIR}/libs/dependencies/subjective-abstract-data-source-package:${API_DIR}/libs/dependencies/brainboost_configuration_package:${API_DIR}/libs/dependencies/brainboost_data_source_logger_package
EOF
  chmod 600 "$ENV_FILE"
}

env_value() {
  local key="$1"
  grep -m1 "^${key}=" "$ENV_FILE" | cut -d= -f2-
}

# Keep the installed panel paired with the Firebase session format in the binary.
# Preserve credentials and the indentation used by CLIProxy when it saves YAML.
enforce_proxy_network() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: enforce $PROXY_CONFIG host='${PROXY_HOST}' allow-remote=${PROXY_ALLOW_REMOTE} disable-control-panel=${PROXY_DISABLE_PANEL} disable-auto-update-panel=true"
    return 0
  fi
  local result
  result="$(python3 - "$PROXY_CONFIG" "$PROXY_HOST" "$PROXY_ALLOW_REMOTE" "$PROXY_DISABLE_PANEL" <<'PY'
import pathlib, re, sys
path, host, allow, panel = sys.argv[1:5]
want = {
    "server": {"host": '"%s"' % host},
    "management": {
        "allow-remote": allow,
        "disable-control-panel": panel,
        "disable-auto-update-panel": "true",
    },
}
lines = pathlib.Path(path).read_text().splitlines()
out, section, seen = [], None, {k: set() for k in want}
indents = {}
sections = set()
def flush(sec):
    if sec in want:
        for key, val in want[sec].items():
            if key not in seen[sec]:
                out.append("%s%s: %s" % (indents.get(sec, "  "), key, val))
                seen[sec].add(key)
for line in lines:
    top = re.match(r"^([A-Za-z0-9_-]+):\s*(#.*)?$", line)
    if top or (line and not line.startswith((" ", "#"))):
        flush(section)
        section = top.group(1) if top else None
        if section in want:
            sections.add(section)
        out.append(line)
        continue
    m = re.match(r"^( +)([A-Za-z0-9_-]+):", line)
    if section in want and m:
        indent, key = m.groups()
        if indent == indents.setdefault(section, indent) and key in want[section]:
            out.append("%s%s: %s" % (indent, key, want[section][key]))
            seen[section].add(key)
            continue
    out.append(line)
flush(section)
for sec in want:
    if sec not in sections:
        out.append(sec + ":")
        for key, val in want[sec].items():
            out.append("  %s: %s" % (key, val))
new = "\n".join(out) + "\n"
old = pathlib.Path(path).read_text()
if new != old:
    pathlib.Path(path).write_text(new)
    print("changed")
else:
    print("same")
PY
)"
  if [[ "$result" == "changed" ]]; then
    PROXY_CONFIG_CHANGED=1
    log "fix  $PROXY_CONFIG host='${PROXY_HOST}' allow-remote=${PROXY_ALLOW_REMOTE} disable-control-panel=${PROXY_DISABLE_PANEL} disable-auto-update-panel=true"
  else
    log "ok   $PROXY_CONFIG network settings"
  fi
}

write_proxy_config() {
  if [[ -f "$PROXY_CONFIG" ]]; then
    log "keep $PROXY_CONFIG"
    enforce_proxy_network
    return 0
  fi
  log "write $PROXY_CONFIG"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    return 0
  fi
  local client_key management_key group
  client_key="$(env_value SUBJECTIVE_DEVAGENTS_LLM_PROXY_API_KEY)"
  if [[ -z "$client_key" ]]; then
    echo "refuse: $ENV_FILE has no SUBJECTIVE_DEVAGENTS_LLM_PROXY_API_KEY" >&2
    exit 1
  fi
  management_key="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
  umask 077
  cat >"$PROXY_CONFIG" <<EOF
config-version: 8
server:
  host: "${PROXY_HOST}"
  port: 8317
  tls:
    enable: false
management:
  allow-remote: ${PROXY_ALLOW_REMOTE}
  secret-key: "${management_key}"
  disable-control-panel: ${PROXY_DISABLE_PANEL}
  disable-auto-update-panel: true
access:
  api-keys:
    - "${client_key}"
oauth:
  auth-dir: "${PROXY_DIR}/auths"
EOF
  group="$(id -gn "$SETUP_USER")"
  chown "$SETUP_USER:$group" "$PROXY_CONFIG"
  chmod 600 "$PROXY_CONFIG"
  printf '%s\n' "$management_key" >"$MGMT_KEY_FILE"
  chmod 600 "$MGMT_KEY_FILE"
}

write_runner() {
  if [[ -f "$RUNNER" ]]; then
    log "keep $RUNNER"
    return 0
  fi
  log "write $RUNNER"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    return 0
  fi
  cat >"$RUNNER" <<EOF
#!/bin/bash
set -euo pipefail
args=(
  -m uvicorn subjective_devagents_fastapi.app:app
  --app-dir ${API_DIR}/src
  --host 0.0.0.0
  --port 8080
)
cert=/etc/subjective-devagents-fastapi/tls/fullchain.pem
key=/etc/subjective-devagents-fastapi/tls/privkey.pem
if [[ -f "\$cert" && -f "\$key" ]]; then
  args+=(--ssl-certfile "\$cert" --ssl-keyfile "\$key")
fi
exec ${API_DIR}/.venv/bin/python "\${args[@]}"
EOF
  chown "$SETUP_USER:$(id -gn "$SETUP_USER")" "$RUNNER"
  chmod 755 "$RUNNER"
}

install_unit() {
  local name="$1"
  local marker="$2"
  local body="$3"
  local dest="/etc/systemd/system/${name}"
  if [[ -f "$dest" ]]; then
    if grep -F -q "$marker" "$dest"; then
      log "keep $dest"
      return 0
    fi
    echo "refuse: $dest already exists and does not belong to $SUBJECTIVE_ROOT" >&2
    exit 1
  fi
  log "write $dest"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    return 0
  fi
  printf '%s\n' "$body" >"$dest"
  chmod 644 "$dest"
}

install_units() {
  install_unit "cli-proxy-api.service" "$PROXY_BIN" "[Unit]
Description=CLIProxyAPI (OpenAI-compatible proxy for DevAgents)
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
User=${SETUP_USER}
Group=$(id -gn "$SETUP_USER" 2>/dev/null || echo "$SETUP_USER")
WorkingDirectory=${PROXY_DIR}
Environment=HOME=/home/${SETUP_USER}
Environment=FIREBASE_PROJECT_ID=${FIREBASE_PROJECT_ID}
ExecStartPre=${COMPANY_GUARD}
ExecStart=${PROXY_BIN} --config ${PROXY_CONFIG}
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
KillMode=control-group
KillSignal=SIGTERM
UMask=0077
StandardOutput=journal
StandardError=journal
SyslogIdentifier=cli-proxy-api

[Install]
WantedBy=multi-user.target"

  install_unit "subjective-devagents-fastapi.service" "$RUNNER" "[Unit]
Description=Subjective DevAgents FastAPI
Wants=network-online.target cli-proxy-api.service
After=network-online.target cli-proxy-api.service
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
User=${SETUP_USER}
Group=$(id -gn "$SETUP_USER" 2>/dev/null || echo "$SETUP_USER")
WorkingDirectory=${API_DIR}
EnvironmentFile=${ENV_FILE}
ExecStartPre=${COMPANY_GUARD}
ExecStart=${RUNNER}
Restart=on-failure
RestartSec=5
TimeoutStopSec=45
KillMode=control-group
KillSignal=SIGINT
UMask=0077
StandardOutput=journal
StandardError=journal
SyslogIdentifier=devagents-fastapi

[Install]
WantedBy=multi-user.target"
}

port_open() {
  local port="$1"
  ss -ltn | awk -v p=":${port}" 'NR > 1 && index($4, p) { found = 1 } END { exit !found }'
}

start_unit() {
  local unit="$1"
  local port="$2"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: systemctl enable --now $unit"
    return 0
  fi
  systemctl daemon-reload
  if systemctl is-active --quiet "$unit"; then
    local why=""
    if [[ "$unit" == "cli-proxy-api.service" ]]; then
      if [[ "$PROXY_CONFIG_CHANGED" -eq 1 ]]; then
        why="config"
      fi
      if [[ "$PROXY_BINARY_CHANGED" -eq 1 ]]; then
        why="${why:+$why, }binary"
      fi
      if [[ "$PROXY_FIREBASE_CHANGED" -eq 1 ]]; then
        why="${why:+$why, }firebase project"
      fi
    fi
    if [[ "$COMPANY_GUARD_CHANGED" -eq 1 ]]; then
      why="${why:+$why, }company name guard"
    fi
    if [[ -n "$why" ]]; then
      log "restart $unit ($why)"
      systemctl restart "$unit"
      return 0
    fi
    log "active $unit"
    return 0
  fi
  if port_open "$port"; then
    echo "refuse: port $port is already in use, not starting $unit" >&2
    ss -ltnp | awk -v p=":${port}" 'NR == 1 || index($4, p)' >&2 || true
    exit 1
  fi
  systemctl enable --now "$unit"
}

wait_http() {
  local url="$1"
  local extra=()
  if [[ $# -gt 1 ]]; then
    extra=("${@:2}")
  fi
  local i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if curl -fsS --max-time 2 "${extra[@]}" "$url" >/dev/null 2>&1; then
      log "ok $url"
      return 0
    fi
    sleep 1
  done
  echo "fail: $url did not become ready" >&2
  return 1
}

verify_services() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: curl http://127.0.0.1:8317/v1/models and http://127.0.0.1:8080/healthz"
    return 0
  fi
  local key curlcfg
  key="$(env_value SUBJECTIVE_DEVAGENTS_LLM_PROXY_API_KEY)"
  curlcfg="$(mktemp)"
  chmod 600 "$curlcfg"
  printf 'header = "Authorization: Bearer %s"\n' "$key" >"$curlcfg"
  if ! wait_http "http://127.0.0.1:8317/v1/models" -K "$curlcfg"; then
    rm -f "$curlcfg"
    journalctl -u cli-proxy-api.service -n 40 --no-pager >&2 || true
    exit 1
  fi
  rm -f "$curlcfg"
  local api_url="http://127.0.0.1:8080/healthz" api_extra=()
  if [[ -f "$API_TLS_DIR/fullchain.pem" && -f "$API_TLS_DIR/privkey.pem" ]]; then
    api_url="https://127.0.0.1:8080/healthz"
    api_extra=(-k)
  fi
  if ! wait_http "$api_url" "${api_extra[@]}"; then
    journalctl -u subjective-devagents-fastapi.service -n 40 --no-pager >&2 || true
    exit 1
  fi
  local cfg="${api_url%/healthz}/api/auth/config"
  local body
  if ! body="$(curl -fsS --max-time 8 "${api_extra[@]}" "$cfg")"; then
    echo "refuse: API /api/auth/config did not answer" >&2
    exit 1
  fi
  if ! COMPANY_NAME="$COMPANY_NAME" python3 -c 'import json,os,sys; got=str(json.loads(sys.stdin.read()).get("companyName") or "").strip(); sys.exit(0 if got==os.environ["COMPANY_NAME"].strip() else 1)' <<<"$body"; then
    echo "refuse: API company name is not '$COMPANY_NAME'. Write that name to $COMPANY_FILE and restart subjective-devagents-fastapi.service." >&2
    exit 1
  fi
}

# Keep SUBJECTIVE_DEVAGENTS_PUBLIC_API empty (same-origin) in an existing env
# file. The old default http://127.0.0.1:8080 made the served page call the
# visitor's own machine.
enforce_public_api() {
  [[ "$DRY_RUN" -eq 1 || ! -f "$ENV_FILE" ]] && return 0
  if grep -q '^SUBJECTIVE_DEVAGENTS_PUBLIC_API=http://127.0.0.1:8080$' "$ENV_FILE"; then
    sed -i 's#^SUBJECTIVE_DEVAGENTS_PUBLIC_API=http://127.0.0.1:8080$#SUBJECTIVE_DEVAGENTS_PUBLIC_API=#' "$ENV_FILE"
    API_ENV_CHANGED=1
    log "fix  $ENV_FILE SUBJECTIVE_DEVAGENTS_PUBLIC_API= (same-origin)"
  fi
}
API_ENV_CHANGED=0

# A server installed before the project id was written has it commented out, and then
# refuses every sign-in with "invalid firebase token". Re-running repairs it.
enforce_firebase_project() {
  [[ "$DRY_RUN" -eq 1 || ! -f "$ENV_FILE" ]] && return 0
  if grep -q '^FIREBASE_PROJECT_ID=.' "$ENV_FILE"; then
    return 0
  fi
  sed -i '/^# *FIREBASE_PROJECT_ID=/d' "$ENV_FILE"
  printf 'FIREBASE_PROJECT_ID=%s\n' "$FIREBASE_PROJECT_ID" >>"$ENV_FILE"
  API_ENV_CHANGED=1
  log "fix  $ENV_FILE FIREBASE_PROJECT_ID=$FIREBASE_PROJECT_ID"
}

# The company's Key Vault lives on this server: DevAgents keeps the secrets in
# $SUBJECTIVE_CHAT_HOME/key_vault.sqlite3, encrypted with this key, and serves them
# to the dashboard's Key Vault page and to agents' tools. The key is generated once,
# kept only in the root-only env file and never printed. Back up the env file and the
# vault file together: without this key the stored secrets cannot be read.
enforce_key_vault_key() {
  [[ "$DRY_RUN" -eq 1 || ! -f "$ENV_FILE" ]] && return 0
  if grep -q '^SUBJECTIVE_KEY_VAULT_KEY=.' "$ENV_FILE"; then
    return 0
  fi
  local key
  key="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
  printf 'SUBJECTIVE_KEY_VAULT_KEY=%s\n' "$key" >>"$ENV_FILE"
  unset key
  API_ENV_CHANGED=1
  log "fix  $ENV_FILE SUBJECTIVE_KEY_VAULT_KEY=<generated>"
}

# CLIProxy verifies the same Firebase project as DevAgents. A unit installed
# before that check existed has no FIREBASE_PROJECT_ID, and then every
# management sign-in is refused.
PROXY_FIREBASE_CHANGED=0
# A channel run reports to the Chat API. Without these three values DevAgents keeps
# using the member's Firebase sign-in for every callback, and a run that outlives it
# (ID tokens last an hour) fails with invalid_token. With them the run switches to
# the company's workflow service identity when it is admitted.
# The company id and service token come from SUBJECTIVE_WORKFLOW_COMPANY and
# SUBJECTIVE_WORKFLOW_SERVICE_TOKEN in the environment of this run, or from the
# .env of the company repository the dashboard cloned into $COMPANY_CLONE.
COORDINATION_CALLBACK_URL="${COORDINATION_CALLBACK_URL:-https://subjective-api-chat.subjectivetechnologies.workers.dev}"

company_setting() {
  local key="$1" file value="${!1:-}"
  if [[ -z "$value" && -n "$COMPANY_CLONE" ]]; then
    for file in "$COMPANY_CLONE"/*/.env; do
      [[ -f "$file" ]] || continue
      value="$(grep -m1 "^${key}=" "$file" | cut -d= -f2-)"
      [[ -n "$value" ]] && break
    done
  fi
  printf '%s' "$value"
}

enforce_coordination_callbacks() {
  [[ "$DRY_RUN" -eq 1 || ! -f "$ENV_FILE" ]] && return 0
  local company token
  company="$(company_setting SUBJECTIVE_WORKFLOW_COMPANY)"
  token="$(company_setting SUBJECTIVE_WORKFLOW_SERVICE_TOKEN)"
  if [[ -z "$company" || -z "$token" ]]; then
    if [[ -z "$(env_value COORDINATION_COMPANY_ID)" ]]; then
      log "warn no company id or workflow service token yet; channel runs longer than the member's sign-in fail with invalid_token. Re-run after cloning the company repository."
    fi
    return 0
  fi
  if [[ -z "$(env_value COORDINATION_COMPANY_ID)" ]]; then
    printf 'COORDINATION_COMPANY_ID=%s\n' "$company" >>"$ENV_FILE"
    API_ENV_CHANGED=1
    log "fix  $ENV_FILE COORDINATION_COMPANY_ID=$company"
  fi
  if [[ -z "$(env_value COORDINATION_CALLBACK_URL)" ]]; then
    printf 'COORDINATION_CALLBACK_URL=%s\n' "$COORDINATION_CALLBACK_URL" >>"$ENV_FILE"
    API_ENV_CHANGED=1
    log "fix  $ENV_FILE COORDINATION_CALLBACK_URL=$COORDINATION_CALLBACK_URL"
  fi
  if [[ -z "$(env_value SUBJECTIVE_DEVAGENTS_WORKFLOW_SERVICE_TOKEN)" ]]; then
    printf 'SUBJECTIVE_DEVAGENTS_WORKFLOW_SERVICE_TOKEN=%s\n' "$token" >>"$ENV_FILE"
    API_ENV_CHANGED=1
    log "fix  $ENV_FILE SUBJECTIVE_DEVAGENTS_WORKFLOW_SERVICE_TOKEN (not printed)"
  fi
  chmod 600 "$ENV_FILE"
}

# Finish receipts the coordination journal refuses for good (a credential in the result)
# go to a dead-letter table after one try; others back off from 5 s to 10 min. Until
# DevAgents 54eeb7a a refused receipt was resent every second forever: one VPS
# sent five of them about 290,000 times a day (2026-12-28). The tables are created when
# the service starts, so they show that the running release has the fix.
completion_replay_db() {
  local db home
  db="$(env_value SUBJECTIVE_LANGUAGE_MODELS_DB)"
  if [[ -z "$db" ]]; then
    home="$(env_value SUBJECTIVE_CHAT_HOME)"
    db="${home:-/home/${SETUP_USER}/.subjective_chat}/language_models.sqlite3"
  fi
  printf '%s\n' "$db"
}

# Prints the missing tables, nothing when both exist. Reads only the schema.
completion_replay_missing_tables() {
  python3 - "$1" <<'PY'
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
}

verify_completion_replay() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: check finish-receipt replay (secret_redaction.py, retry and dead-letter tables)"
    return 0
  fi
  local src="$API_DIR/src/subjective_devagents_fastapi"
  if [[ ! -f "$src/secret_redaction.py" ]] || ! grep -q '^REPLAY_PERMANENT' "$src/collaboration.py"; then
    echo "refuse: DevAgents at $(git -C "$API_DIR" -c safe.directory='*' rev-parse --short HEAD) replays refused finish receipts every second (no 54eeb7a). Update it: sudo API_DIR=$API_DIR $API_DIR/scripts/update_from_stable.sh" >&2
    exit 1
  fi
  local db missing
  db="$(completion_replay_db)"
  missing="$(completion_replay_missing_tables "$db")"
  if [[ -n "$missing" ]]; then
    echo "refuse: $db lacks $(tr '\n' ' ' <<<"$missing")after the restart; the running service is not this checkout" >&2
    journalctl -u subjective-devagents-fastapi.service -n 40 --no-pager >&2 || true
    exit 1
  fi
  log "ok   finish receipts: backoff and dead letters ($db)"
}

write_company_guard() {
  log "write $COMPANY_GUARD"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    return 0
  fi
  cat >"$COMPANY_GUARD" <<'EOF'
#!/bin/bash
# DevAgents and CLIProxy read /company_name when their env override is empty.
# Without that name they still listen, and every sign-in is refused.
set -euo pipefail
file="${COMPANY_FILE:-/company_name}"
if [[ -n "${SUBJECTIVE_DEVAGENTS_COMPANY_NAME:-}" || -n "${CLIPROXY_COMPANY_NAME:-}" ]]; then
  exit 0
fi
if [[ -f "$file" ]]; then
  name="$(head -n 1 "$file" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  if [[ -n "$name" ]]; then
    exit 0
  fi
fi
echo "refuse: no company name. Write one line to $file before starting this service." >&2
exit 1
EOF
  chmod 755 "$COMPANY_GUARD"
}

# A unit installed before this check starts with an empty company name and
# then rejects every dashboard sign-in. Re-running setup adds the guard.
COMPANY_GUARD_CHANGED=0
enforce_company_guard() {
  [[ "$DRY_RUN" -eq 1 ]] && return 0
  local unit dest
  for unit in cli-proxy-api.service subjective-devagents-fastapi.service; do
    dest="/etc/systemd/system/$unit"
    [[ -f "$dest" ]] || continue
    if grep -q "^ExecStartPre=${COMPANY_GUARD}$" "$dest"; then
      continue
    fi
    if ! grep -q '^ExecStart=' "$dest"; then
      echo "refuse: $dest has no ExecStart; cannot add the company-name guard" >&2
      exit 1
    fi
    sed -i "/^ExecStart=/i ExecStartPre=${COMPANY_GUARD}" "$dest"
    COMPANY_GUARD_CHANGED=1
    log "fix  $dest company-name guard"
  done
}

enforce_cliproxy_firebase() {
  [[ "$DRY_RUN" -eq 1 ]] && return 0
  local unit="/etc/systemd/system/cli-proxy-api.service"
  [[ -f "$unit" ]] || return 0
  if grep -q '^Environment=FIREBASE_PROJECT_ID=.' "$unit"; then
    return 0
  fi
  sed -i "/^Environment=HOME=/a Environment=FIREBASE_PROJECT_ID=${FIREBASE_PROJECT_ID}" "$unit"
  PROXY_FIREBASE_CHANGED=1
  log "fix  $unit FIREBASE_PROJECT_ID"
}

# Hostnames stay hyphenated. The company folder uses underscores; a space in
# "Company Name" must not land in a certificate name.
dns_label() {
  python3 - "$1" <<'PY'
import re, sys
label = re.sub(r"[^a-z0-9]+", "-", sys.argv[1].strip().lower()).strip("-")[:63].strip("-")
print(label)
PY
}

api_tls_domains() {
  local label domains="" zone
  label="$(dns_label "$COMPANY_NAME")"
  for zone in $API_TLS_ZONES; do
    domains+="${domains:+,}${label}-devagents.${zone}"
  done
  printf '%s\n' "$domains"
}

# Publish the names the dashboard and the certificate use. DevAgents and the
# older -api name are DNS-only, because the client connects to :8080 on this
# machine. CLIProxy is proxied and the shared origin rule sends it to :8317.
sync_public_dns() {
  local label
  label="$(dns_label "$COMPANY_NAME")"
  if [[ -z "$label" ]]; then
    echo "refuse: company name does not make a DNS label" >&2
    exit 1
  fi
  if [[ "$DRY_RUN" -eq 1 ]]; then
    local zone
    for zone in $API_TLS_ZONES; do
      log "dry-run: DNS ${label}-devagents.${zone} and ${label}-api.${zone} -> this machine"
      if [[ "$CLIPROXY_PUBLIC" == "1" ]]; then
        log "dry-run: DNS ${label}-cliproxy.${zone} proxied, origin :8317"
      fi
    done
    return 0
  fi
  python3 - "$label" "$CLIPROXY_PUBLIC" "$COMPANY_NAME" $API_TLS_ZONES <<'CLOUDFLARE_PY'
import ipaddress, json, os, random, re, socket, struct, sys, urllib.error, urllib.request

label, cliproxy_public, company = sys.argv[1], sys.argv[2], sys.argv[3]
zones = sys.argv[4:]
ORIGIN_RULE = "TAGGY-3505 company cliproxy -> :8317"
SSL_RULE = "TAGGY-3505 company cliproxy plain-http origin"
API = "https://api.cloudflare.com/client/v4"

def log(msg):
    print(msg, flush=True)

def refuse(msg):
    print("refuse: " + msg, file=sys.stderr)
    raise SystemExit(1)

def public_ipv4():
    route = os.popen("ip -4 route get 1.1.1.1").read().split()
    ip = route[route.index("src") + 1] if "src" in route else ""
    try:
        if ipaddress.ip_address(ip).is_global:
            return ip
    except ValueError:
        pass
    try:
        with urllib.request.urlopen("https://api.ipify.org", timeout=10) as response:
            ip = response.read().decode().strip()
        if ipaddress.ip_address(ip).is_global:
            return ip
    except (OSError, ValueError):
        pass
    refuse("could not find this machine's public IPv4")

def auth_headers():
    token = os.environ.get("CLOUDFLARE_API_TOKEN", "").strip()
    email = os.environ.get("CLOUDFLARE_EMAIL", "").strip()
    key = os.environ.get("CLOUDFLARE_API_KEY", "").strip()
    if token:
        return {"Authorization": "Bearer " + token}
    if email and key:
        return {"X-Auth-Email": email, "X-Auth-Key": key}
    return None

def cf(method, path, body=None, headers=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(
        API + path, data=data, method=method,
        headers={"Accept": "application/json", "Content-Type": "application/json", **headers},
    )
    try:
        with urllib.request.urlopen(req, timeout=40) as response:
            payload = json.loads(response.read().decode())
            return response.status, payload
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode(errors="replace")
        try:
            payload = json.loads(raw)
        except ValueError:
            payload = {"success": False, "errors": [{"message": raw[:180]}]}
        return exc.code, payload

def cf_ok(method, path, body, headers, what):
    status, payload = cf(method, path, body, headers)
    if payload.get("success"):
        return payload
    errs = [(e.get("code"), (e.get("message") or "")[:160]) for e in payload.get("errors") or []]
    refuse(f"Cloudflare {what} failed ({status}) {errs}")

def read_name(data, offset):
    labels = []
    jumped = False
    end = offset
    hops = 0
    while True:
        if offset >= len(data):
            raise ValueError("truncated dns name")
        length = data[offset]
        if length == 0:
            if not jumped:
                end = offset + 1
            return ".".join(labels), end
        if length & 0xC0 == 0xC0:
            if offset + 1 >= len(data):
                raise ValueError("truncated dns pointer")
            if not jumped:
                end = offset + 2
            offset = ((length & 0x3F) << 8) | data[offset + 1]
            jumped = True
            hops += 1
            if hops > 20:
                raise ValueError("dns pointer loop")
            continue
        offset += 1
        labels.append(data[offset:offset + length].decode())
        offset += length
        if not jumped:
            end = offset

def query(name, server, qtype):
    header = struct.pack(">HHHHHH", random.randint(0, 65535), 0x0100, 1, 0, 0, 0)
    question = b"".join(bytes([len(part)]) + part.encode() for part in name.split("."))
    question += b"\x00" + struct.pack(">HH", qtype, 1)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(5)
    sock.sendto(header + question, (server, 53))
    data, _ = sock.recvfrom(2048)
    if len(data) < 12:
        return []
    _rid, flags, qd, an, _ns, _ar = struct.unpack(">HHHHHH", data[:12])
    if flags & 0xF:
        return []
    _name, i = read_name(data, 12)
    i += 4
    for _ in range(qd - 1):
        _name, i = read_name(data, i)
        i += 4
    answers = []
    for _ in range(an):
        _name, i = read_name(data, i)
        typ, _cls, _ttl, rdlen = struct.unpack(">HHIH", data[i:i + 10])
        i += 10
        rdata = data[i:i + rdlen]
        start = i
        i += rdlen
        if typ == qtype:
            if qtype == 1 and rdlen == 4:
                answers.append(".".join(str(b) for b in rdata))
            elif qtype == 2:
                host, _ = read_name(data, start)
                answers.append(host)
    return answers

def a_records(name, server):
    return query(name, server, 1)

def nameservers(zone):
    return query(zone, "1.1.1.1", 2)

def auth_a(name, zone):
    found = []
    for ns in nameservers(zone):
        ips = a_records(ns.rstrip("."), "1.1.1.1")
        if not ips:
            continue
        found = a_records(name, ips[0])
        break
    return found

def names_already_here(ip):
    missing = []
    for zone in zones:
        dev = f"{label}-devagents.{zone}"
        got = auth_a(dev, zone)
        if ip not in got:
            missing.append(f"{dev} ({', '.join(got) or 'no A record'})")
        api = f"{label}-api.{zone}"
        got = auth_a(api, zone)
        if ip not in got:
            missing.append(f"{api} ({', '.join(got) or 'no A record'})")
        if cliproxy_public == "1":
            host = f"{label}-cliproxy.{zone}"
            if not auth_a(host, zone):
                missing.append(f"{host} (no A record)")
    return missing

def ensure_record(headers, zone_id, name, ip, proxied):
    payload = cf_ok("GET", f"/zones/{zone_id}/dns_records?name={name}", None, headers, f"read {name}")
    existing = payload.get("result") or []
    ours = [rec for rec in existing if rec.get("type") == "A" and rec.get("content") == ip]
    others = [rec for rec in existing if rec not in ours]
    if others:
        shown = ", ".join(f"{rec.get('type')} {rec.get('content')}" for rec in others)
        refuse(f"{name} already points elsewhere ({shown})")
    body = {
        "type": "A", "name": name, "content": ip, "proxied": proxied, "ttl": 1,
        "comment": f"company_setup {company}",
    }
    if not ours:
        cf_ok("POST", f"/zones/{zone_id}/dns_records", body, headers, f"create {name}")
        log(f"create {name} proxied={proxied}")
        return
    rec = ours[0]
    if bool(rec.get("proxied")) == proxied:
        log(f"keep {name}")
        return
    cf_ok("PUT", f"/zones/{zone_id}/dns_records/{rec['id']}", body, headers, f"update {name}")
    log(f"update {name} proxied={proxied}")

def hosts_of(expression):
    return re.findall(r'"([^"]+)"', expression or "")

def merge_host(headers, zone_id, phase, description, host, rule_body):
    status, payload = cf("GET", f"/zones/{zone_id}/rulesets/phases/{phase}/entrypoint", None, headers)
    ruleset = payload.get("result") or {}
    if status == 404 or not ruleset:
        rule = {**rule_body, "description": description, "enabled": True,
                "expression": f'(http.host in {{"{host}"}})'}
        cf_ok("PUT", f"/zones/{zone_id}/rulesets/phases/{phase}/entrypoint",
              {"rules": [rule]}, headers, f"create {phase} rule")
        log(f"add {phase} {host}")
        return
    if not payload.get("success"):
        errs = [(e.get("code"), (e.get("message") or "")[:160]) for e in payload.get("errors") or []]
        refuse(f"Cloudflare read {phase} failed ({status}) {errs}")
    current = next((rule for rule in ruleset.get("rules") or [] if rule.get("description") == description), None)
    before = hosts_of(current.get("expression") or "") if current else []
    if host in before:
        log(f"keep {phase} {host}")
        return
    hosts = sorted(set(before + [host]))
    expression = "(http.host in {" + " ".join(f'"{item}"' for item in hosts) + "})"
    rule = {**rule_body, "description": description, "enabled": True, "expression": expression}
    if current:
        cf_ok("PATCH", f"/zones/{zone_id}/rulesets/{ruleset['id']}/rules/{current['id']}",
              rule, headers, f"patch {phase}")
    else:
        cf_ok("POST", f"/zones/{zone_id}/rulesets/{ruleset['id']}/rules",
              rule, headers, f"add {phase} rule")
    payload = cf_ok("GET", f"/zones/{zone_id}/rulesets/phases/{phase}/entrypoint", None, headers, f"read back {phase}")
    again = next((rule for rule in (payload.get("result") or {}).get("rules") or []
                  if rule.get("description") == description), None)
    after = hosts_of((again or {}).get("expression") or "")
    missing = [item for item in before if item not in after]
    if host not in after or missing:
        if current:
            restore = {**rule_body, "description": description, "enabled": True,
                       "expression": current.get("expression")}
            cf("PATCH", f"/zones/{zone_id}/rulesets/{ruleset['id']}/rules/{current['id']}", restore, headers)
        refuse(f"{phase} rule lost existing hosts: {', '.join(missing) or host}")
    log(f"add {phase} {host}")

ip = public_ipv4()
log(f"public ipv4 {ip}")
headers = auth_headers()
if headers is None:
    missing = names_already_here(ip)
    if missing:
        refuse("public DNS is missing and no Cloudflare credential is set. Export "
               "CLOUDFLARE_API_TOKEN, or CLOUDFLARE_EMAIL and CLOUDFLARE_API_KEY, and run again. "
               + "; ".join(missing))
    log("public DNS already points here")
    raise SystemExit(0)

zone_ids = {}
for zone in zones:
    payload = cf_ok("GET", f"/zones?name={zone}", None, headers, f"find {zone}")
    found = payload.get("result") or []
    if not found:
        refuse(f"Cloudflare token cannot see zone {zone}")
    zone_ids[zone] = str(found[0]["id"])

for zone in zones:
    zid = zone_ids[zone]
    ensure_record(headers, zid, f"{label}-devagents.{zone}", ip, False)
    ensure_record(headers, zid, f"{label}-api.{zone}", ip, False)
    if cliproxy_public != "1":
        continue
    host = f"{label}-cliproxy.{zone}"
    ensure_record(headers, zid, host, ip, True)
    merge_host(headers, zid, "http_request_origin", ORIGIN_RULE, host,
               {"action": "route", "action_parameters": {"origin": {"port": 8317}}})
    ssl = (cf_ok("GET", f"/zones/{zid}/settings/ssl", None, headers, f"{zone} ssl")
           .get("result") or {}).get("value")
    if ssl not in {"off", "flexible"}:
        merge_host(headers, zid, "http_config_settings", SSL_RULE, host,
                   {"action": "set_config", "action_parameters": {"ssl": "flexible"}})
CLOUDFLARE_PY
}

setup_api_tls() {
  if [[ "$API_TLS" != "1" ]]; then
    log "skip API TLS (API_TLS=$API_TLS)"
    return 0
  fi
  local domains
  domains="$(api_tls_domains)"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: certbot certonly --standalone -d $domains; install subjective-api-tls.timer"
    return 0
  fi
  apt-get install -y certbot
  mkdir -p "$API_TLS_DIR"
  chmod 755 /etc/subjective-devagents-fastapi
  cat >/usr/local/sbin/subjective-api-tls-deploy.sh <<EOF
#!/bin/bash
# certbot deploy hook: copy the certificate where run-systemd.sh looks, restart the API.
set -euo pipefail
live=/etc/letsencrypt/live/subjective-devagents
install -d -m 750 -o ${SETUP_USER} -g $(id -gn "$SETUP_USER") ${API_TLS_DIR}
install -m 600 -o ${SETUP_USER} -g $(id -gn "$SETUP_USER") "\$live/fullchain.pem" ${API_TLS_DIR}/fullchain.pem
install -m 600 -o ${SETUP_USER} -g $(id -gn "$SETUP_USER") "\$live/privkey.pem" ${API_TLS_DIR}/privkey.pem
systemctl restart subjective-devagents-fastapi.service
EOF
  chmod 755 /usr/local/sbin/subjective-api-tls-deploy.sh
  cat >/usr/local/sbin/subjective-api-tls.sh <<EOF
#!/bin/bash
# Obtain the DevAgents certificate for ${domains} once DNS resolves.
# A certificate that already has those names is left in place. Renewal is
# certbot.timer's job. The previous subjective-api lineage is not deleted.
set -uo pipefail
desired="${domains}"
live=/etc/letsencrypt/live/subjective-devagents/fullchain.pem

cert_names() {
  openssl x509 -in "\$1" -noout -ext subjectAltName 2>/dev/null \\
    | tr ',' '\\n' \\
    | sed -n 's/.*DNS://p' \\
    | tr -d ' ' \\
    | sort \\
    | paste -sd, -
}

want="\$(printf '%s\\n' "\${desired//,/ }" | tr ' ' '\\n' | sed '/^$/d' | sort | paste -sd, -)"
if [[ -f "\$live" ]]; then
  have="\$(cert_names "\$live")"
  if [[ "\$have" == "\$want" ]]; then
    installed="${API_TLS_DIR}/fullchain.pem"
    if [[ ! -f "\$installed" || "\$(cert_names "\$installed")" != "\$want" ]]; then
      /usr/local/sbin/subjective-api-tls-deploy.sh
    fi
    systemctl disable --now subjective-api-tls.timer >/dev/null 2>&1 || true
    exit 0
  fi
fi
certbot certonly --standalone --non-interactive --agree-tos \\
  --register-unsafely-without-email --cert-name subjective-devagents \\
  --deploy-hook /usr/local/sbin/subjective-api-tls-deploy.sh \\
  -d ${domains}
EOF
  chmod 755 /usr/local/sbin/subjective-api-tls.sh
  cat >/etc/systemd/system/subjective-api-tls.service <<EOF
[Unit]
Description=Obtain Let's Encrypt certificate for the DevAgents API (${domains})
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/subjective-api-tls.sh
EOF
  cat >/etc/systemd/system/subjective-api-tls.timer <<EOF
[Unit]
Description=Retry the DevAgents API certificate until DNS resolves

[Timer]
OnBootSec=2min
OnUnitActiveSec=15min

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  if /usr/local/sbin/subjective-api-tls.sh; then
    log "ok   API TLS for $domains"
  else
    log "wait API TLS for $domains (DNS not ready?); subjective-api-tls.timer retries every 15 min"
    systemctl enable --now subjective-api-tls.timer
  fi
}

# The company's own repository lives at /<slug>/<slug> (workflow vm_root). Agents
# write the company's model and code there, e.g.
# /<slug>/<slug>/architecture/<slug>.xmi. The dashboard clones it later over SSH
# as root, so the files end up owned by root while the agents run as
# $SETUP_USER. Default ACLs give $SETUP_USER write access to everything created
# there, now or later, and a system-wide safe.directory lets both root (the
# dashboard's fetch) and $SETUP_USER (the agents) run git in it whoever owns it.
# The slug rule matches DevAgents' architecture_file.company_slug.
company_slug() {
  python3 - "$1" <<'PY'
import re, sys
slug = re.sub(r"[^a-z0-9_]+", "_", sys.argv[1].strip().lower()).strip("_")
print("" if not slug or ".." in slug else slug[:80])
PY
}

prepare_company_clone() {
  local slug group
  slug="$(company_slug "$COMPANY_NAME")"
  if [[ -z "$slug" ]]; then
    echo "refuse: company name '$COMPANY_NAME' has no usable folder name" >&2
    exit 1
  fi
  local base="${COMPANY_CLONE_BASE:-}"
  COMPANY_CLONE="${base}/${slug}/${slug}"
  log "company clone $COMPANY_CLONE (writable by $SETUP_USER)"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: install -d $COMPANY_CLONE; setfacl -R u:$SETUP_USER:rwX + default; git config --system safe.directory $COMPANY_CLONE"
    return 0
  fi
  if [[ -e "${base}/$slug" && ! -d "${base}/$slug" ]] || [[ -e "$COMPANY_CLONE" && ! -d "$COMPANY_CLONE" ]]; then
    echo "refuse: $COMPANY_CLONE exists and is not a folder" >&2
    exit 1
  fi
  group="$(id -gn "$SETUP_USER")"
  # A new folder is root-owned with the service group; an existing one keeps its owner.
  [[ -d "${base}/$slug" ]] || install -d -o root -g "$group" -m 2775 "${base}/$slug"
  [[ -d "$COMPANY_CLONE" ]] || install -d -o root -g "$group" -m 2775 "$COMPANY_CLONE"
  setfacl -m "u:${SETUP_USER}:rwx" "${base}/$slug"
  # Existing files (a clone made before this ran) and everything created later.
  setfacl -R -m "u:${SETUP_USER}:rwX" "$COMPANY_CLONE"
  find "$COMPANY_CLONE" -type d -exec setfacl -m "d:u:${SETUP_USER}:rwX,d:g:${group}:rwX" {} +
  if ! git config --system --get-all safe.directory 2>/dev/null | grep -Fxq "$COMPANY_CLONE"; then
    git config --system --add safe.directory "$COMPANY_CLONE"
    log "git safe.directory $COMPANY_CLONE"
  fi
  # The dashboard clones the repository into a folder below $COMPANY_CLONE (for
  # example $COMPANY_CLONE/subjective) and each submodule is its own root-owned
  # work tree. safe.directory only matches exact paths before git 2.46, so the entry
  # above never covers them and every agent git call failed with "dubious
  # ownership" (DevAgents reported it as worktree_observation_failed). The service
  # user trusts every repository instead; it is the only account the agents run as
  # on this single-company machine.
  if ! sudo -u "$SETUP_USER" HOME="$(getent passwd "$SETUP_USER" | cut -d: -f6)" \
      git config --global --get-all safe.directory 2>/dev/null | grep -Fxq '*'; then
    sudo -u "$SETUP_USER" HOME="$(getent passwd "$SETUP_USER" | cut -d: -f6)" \
      git config --global --add safe.directory '*'
    log "git safe.directory * for $SETUP_USER"
  fi
  if sudo -u "$SETUP_USER" test -w "$COMPANY_CLONE"; then
    log "ok   $SETUP_USER can write $COMPANY_CLONE"
  else
    echo "fail: $SETUP_USER cannot write $COMPANY_CLONE" >&2
    exit 1
  fi
}
COMPANY_CLONE=""

# Default ACLs give $SETUP_USER rwX on every new file, but the ACL mask of a new file
# comes from the mode its creator asked for. root's git, npm and wrangler (umask 022,
# bins chmod 755) leave mask r-x, which hides the $SETUP_USER entry: agents then
# cannot change files root built or checked out (TAGGY-3573 found 151). This
# helper restores the mask on any file or folder missing group write, and a timer
# runs it every 2 minutes. Git object files stay read-only by design and are
# skipped; their folders are fixed, so $SETUP_USER can still add objects.
COMPANY_ACL_FIX=/usr/local/sbin/subjective-company-acl-fix

install_company_acl_fix() {
  local group
  group="$(id -gn "$SETUP_USER")"
  log "company clone ACL repair: $COMPANY_ACL_FIX every 2 min (subjective-company-acl.timer)"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: install $COMPANY_ACL_FIX and subjective-company-acl.{service,timer} for $COMPANY_CLONE"
    return 0
  fi
  cat >"$COMPANY_ACL_FIX" <<'SCRIPT'
#!/bin/bash
# subjective-company-acl-fix <folder> <user> <group>: give <user> and <group> rwX
# again on everything in <folder> whose ACL mask (shown as the group bits) lost
# write. Written by company_setup.sh.
set -u
folder="$1" user="$2" group="$3"
[[ -d "$folder" ]] || exit 0
found=0
while IFS= read -r -d '' path; do
  found=$((found + 1))
  if [[ -d "$path" && ! -L "$path" ]]; then
    setfacl -m "u:${user}:rwx,g:${group}:rwx,m::rwx,d:u:${user}:rwX,d:g:${group}:rwX" -- "$path"
  else
    setfacl -m "u:${user}:rwX,g:${group}:rwX,m::rwX" -- "$path"
  fi
done < <(find "$folder" -xdev ! -type l ! -perm -g=w ! \( -type f \( -path '*/.git/objects/*' \
  -o -path '*/.git/modules/*/objects/*' \) \) -print0)
if [[ "$found" -gt 0 ]]; then
  echo "repaired ACL on $found path(s) in $folder"
fi
SCRIPT
  chmod 755 "$COMPANY_ACL_FIX"
  cat >/etc/systemd/system/subjective-company-acl.service <<UNIT
[Unit]
Description=Keep the company clone writable by ${SETUP_USER}

[Service]
Type=oneshot
Nice=19
IOSchedulingClass=idle
ExecStart=${COMPANY_ACL_FIX} ${COMPANY_CLONE} ${SETUP_USER} ${group}
SyslogIdentifier=company-acl
UNIT
  cat >/etc/systemd/system/subjective-company-acl.timer <<'UNIT'
[Unit]
Description=Repair the company clone ACL mask every 2 minutes

[Timer]
OnBootSec=1min
OnUnitActiveSec=2min
AccuracySec=30s

[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload
  systemctl enable --now subjective-company-acl.timer >/dev/null
  # Repair now, so a re-run fixes an existing clone at once.
  "$COMPANY_ACL_FIX" "$COMPANY_CLONE" "$SETUP_USER" "$group"
  log "ok   subjective-company-acl.timer enabled"
}

# DevAgents has no single deploy target: each company server follows the `stable`
# tag, which the DevAgents pipeline moves only to commits whose tests passed. A timer
# runs the repository's own scripts/update_from_stable.sh: fast-forward only, local
# edits kept, rollback if the service is unhealthy. The checkout changes only once no
# agent turn runs: a busy server keeps its release and the next run tries again (2 min
# wait each time); an update pending for 6 hours waits 25 min and then restarts anyway.
# UPDATE_TIMER=0 skips it (the server is then updated by hand).
UPDATE_TIMER="${UPDATE_TIMER:-1}"

install_update_timer() {
  local updater="$API_DIR/scripts/update_from_stable.sh"
  if [[ "$UPDATE_TIMER" != "1" ]]; then
    log "skip DevAgents update timer (UPDATE_TIMER=$UPDATE_TIMER)"
    return 0
  fi
  log "DevAgents update timer: follows the tested 'stable' tag every 10 min"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: install subjective-devagents-update.{service,timer} running $updater"
    return 0
  fi
  cat >/etc/systemd/system/subjective-devagents-update.service <<UNIT
[Unit]
Description=Update DevAgents to the newest tested release (stable tag)
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
Environment=API_DIR=${API_DIR}
ExecStart=/bin/bash -c 'test -x ${updater} && exec ${updater} || echo "update_from_stable.sh not in this checkout yet; pull once by hand"'
SyslogIdentifier=devagents-update
UNIT
  cat >/etc/systemd/system/subjective-devagents-update.timer <<'UNIT'
[Unit]
Description=Check for a new tested DevAgents release

[Timer]
OnBootSec=5min
OnUnitActiveSec=10min
RandomizedDelaySec=120
Persistent=true

[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload
  systemctl enable --now subjective-devagents-update.timer >/dev/null
  log "ok   subjective-devagents-update.timer enabled"
}

# ---------------------------------------------------------------------------
# worktwins-ai-agents
# ---------------------------------------------------------------------------

valid_company_id() {
  [[ "$1" =~ ^company_[A-Za-z0-9]{1,64}$ && ! "$1" =~ ^company_x+$ ]]
}

# The company id, in this order: WORKTWINS_COMPANY_ID in this run's environment,
# the data folder's config.env, the API env's COORDINATION_COMPANY_ID, and
# SUBJECTIVE_WORKFLOW_COMPANY from the company repository's .env.
resolve_ai_company_id() {
  local candidate source
  AI_COMPANY_ID=""
  AI_COMPANY_SOURCE=""
  for source in run config api repo; do
    case "$source" in
      run) candidate="${WORKTWINS_COMPANY_ID:-}" ;;
      config) candidate="$( { [[ -f "$AI_CONFIG" ]] && grep -m1 '^WORKTWINS_COMPANY_ID=' "$AI_CONFIG" | cut -d= -f2-; } || true )" ;;
      api) candidate="$( { [[ -f "$ENV_FILE" ]] && env_value COORDINATION_COMPANY_ID; } || true )" ;;
      repo) candidate="$(company_setting SUBJECTIVE_WORKFLOW_COMPANY || true)" ;;
    esac
    if valid_company_id "$candidate"; then
      AI_COMPANY_ID="$candidate"
      AI_COMPANY_SOURCE="$source"
      return 0
    fi
  done
}

# Code venv (CPU torch from requirements.txt, no language model), the data folders
# and the pinned MiniLM. The session folder belongs to the DevAgents user, which
# writes the live session there; the service (root) reads it.
install_ai_agents_venv() {
  local py="$AI_DIR/.venv/bin/python" group
  group="$(id -gn "$SETUP_USER" 2>/dev/null || echo "$SETUP_USER")"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: $PYTHON_BIN -m venv $AI_DIR/.venv; pip install --no-deps -r requirements.txt; pip install --no-deps -e $AI_DIR"
    log "dry-run: install -d -m 700 -o $SETUP_USER $AI_STATE $AI_SESSION_DIR; download the pinned MiniLM into $AI_STATE/hf"
    return 0
  fi
  if [[ ! -f "$AI_DIR/requirements.txt" ]]; then
    echo "refuse: $AI_DIR/requirements.txt is missing; the checkout is incomplete" >&2
    exit 1
  fi
  if [[ ! -x "$py" ]]; then
    "$PYTHON_BIN" -m venv "$AI_DIR/.venv"
  fi
  # Reinstall only when requirements.txt changed.
  local stamp="$AI_DIR/.venv/.requirements.sha256" want
  want="$(sha256sum "$AI_DIR/requirements.txt" | cut -d' ' -f1)"
  if [[ "$(cat "$stamp" 2>/dev/null)" != "$want" ]]; then
    log "pip install -r $AI_DIR/requirements.txt"
    "$py" -m pip install -q -U pip
    # requirements.txt is the whole tested set (pip freeze), so install it as is:
    # with dependency resolution, pip refuses the git-pinned logger package that
    # the data source package also asks for by bare URL.
    "$py" -m pip install -q --no-deps -r "$AI_DIR/requirements.txt"
    printf '%s\n' "$want" >"$stamp"
  fi
  if [[ ! -x "$AI_BIN" ]]; then
    "$py" -m pip install -q --no-deps -e "$AI_DIR"
  fi
  [[ -d "$DATA_DIR" ]] || install -d -o "$SETUP_USER" -g "$group" -m 755 "$DATA_DIR"
  install -d -o "$SETUP_USER" -g "$group" -m 700 "$AI_STATE" "$AI_SESSION_DIR"
  chown "$SETUP_USER:$group" "$AI_STATE" "$AI_SESSION_DIR"
  chmod 700 "$AI_STATE" "$AI_SESSION_DIR"
  # The embedding model the semantizer's compatibility id names. Already present: no download.
  if ! (cd "$AI_STATE" && HF_HOME="$AI_STATE/hf" "$py" -m worktwins_ai_agents.footprint install-embedding-model >/dev/null); then
    echo "fail: could not install the MiniLM embedding model into $AI_STATE/hf" >&2
    exit 1
  fi
  log "venv $py (data $AI_STATE, MiniLM in $AI_STATE/hf)"
}

# Nothing to write when the API env has the company id. Otherwise the id found for
# this run goes to config.env, the service's optional overrides (no secrets).
write_ai_agents_config() {
  if [[ -z "$AI_COMPANY_ID" ]]; then
    log "warn no company id: $AI_UNIT not started. Re-run once the API env has COORDINATION_COMPANY_ID (clone the company repository), or with WORKTWINS_COMPANY_ID=company_... (dashboard: Companies)."
    return 0
  fi
  if [[ "$AI_COMPANY_SOURCE" == "api" || "$AI_COMPANY_SOURCE" == "config" ]]; then
    log "company id $AI_COMPANY_ID ($([[ "$AI_COMPANY_SOURCE" == api ]] && echo "$ENV_FILE" || echo "$AI_CONFIG"))"
    return 0
  fi
  log "write $AI_CONFIG WORKTWINS_COMPANY_ID=$AI_COMPANY_ID"
  [[ "$DRY_RUN" -eq 1 ]] && return 0
  if [[ -f "$AI_CONFIG" ]]; then
    sed -i '/^WORKTWINS_COMPANY_ID=/d' "$AI_CONFIG"
  else
    printf '# Optional overrides for worktwins-ai-agents (see systemd/config.env.example). No secrets.\n' >"$AI_CONFIG"
  fi
  printf 'WORKTWINS_COMPANY_ID=%s\n' "$AI_COMPANY_ID" >>"$AI_CONFIG"
  chmod 600 "$AI_CONFIG"
  AI_ENV_CHANGED=1
}

# The unit file comes from the checkout (systemd/worktwins-ai-agents.service), with
# its paths set to this machine's. Our own unit is replaced when the checkout's copy
# changed; a unit for another tree is refused.
install_ai_agents_unit() {
  local src="$AI_DIR/systemd/$AI_UNIT" dest="/etc/systemd/system/$AI_UNIT" body
  if [[ ! -f "$src" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "dry-run: write $dest from $src"
      return 0
    fi
    echo "refuse: $src is missing; the checkout is incomplete" >&2
    exit 1
  fi
  body="$(sed -e "s#/subjective/services/worktwins_ai_agents#${AI_DIR}#g" \
              -e "s#/subjective/data/worktwins_ai_agents#${AI_STATE}#g" "$src")"
  if [[ -f "$dest" ]]; then
    if ! grep -F -q "$AI_BIN" "$dest"; then
      echo "refuse: $dest already exists and does not belong to $SUBJECTIVE_ROOT" >&2
      exit 1
    fi
    if [[ "$(cat "$dest")" == "$body" ]]; then
      log "keep $dest"
      return 0
    fi
    log "update $dest (the checkout's unit changed)"
  else
    log "write $dest"
  fi
  [[ "$DRY_RUN" -eq 1 ]] && return 0
  printf '%s\n' "$body" >"$dest"
  chmod 644 "$dest"
  AI_UNIT_CHANGED=1
}

start_ai_agents() {
  if [[ -z "$AI_COMPANY_ID" ]]; then
    log "skip starting $AI_UNIT (no company id)"
    return 0
  fi
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run: systemctl enable --now $AI_UNIT"
    return 0
  fi
  systemctl daemon-reload
  if systemctl is-active --quiet "$AI_UNIT"; then
    if [[ "$AI_UNIT_CHANGED" -eq 1 || "$AI_ENV_CHANGED" -eq 1 ]]; then
      log "restart $AI_UNIT (unit or env changed)"
      systemctl restart "$AI_UNIT"
    else
      log "active $AI_UNIT"
    fi
  else
    systemctl enable --now "$AI_UNIT"
    log "ok   $AI_UNIT enabled and started"
  fi
  # Processing needs nothing more. Posting waits for a collaborator's DevAgents session.
  local live
  live="$( cd "$AI_STATE" && WORKTWINS_AI_AGENTS_STATE="$AI_STATE" "$AI_BIN" status 2>/dev/null \
    | python3 -c 'import json,sys; print("yes" if json.load(sys.stdin).get("live_session",{}).get("live") else "no")' 2>/dev/null || echo unknown )"
  if [[ "$live" == "yes" ]]; then
    log "ok   $AI_UNIT has a live session; WorkFootPrints are being submitted"
  else
    log "note $AI_UNIT processes chats now; it submits WorkFootPrints while a collaborator uses this server's DevAgents through the dashboard"
  fi
  if [[ ! -f "$API_DIR/src/subjective_devagents_fastapi/ai_session_handoff.py" ]]; then
    log "warn DevAgents in $API_DIR does not hand over sessions yet; subjective-devagents-update.timer brings it with the next 'stable' release"
  fi
}

install_ai_agents() {
  if [[ "$AI_AGENTS" != "1" ]]; then
    log "skip worktwins-ai-agents (AI_AGENTS=$AI_AGENTS)"
    return 0
  fi
  resolve_ai_company_id
  install_ai_agents_venv
  write_ai_agents_config
  install_ai_agents_unit
  start_ai_agents
}

foreign_unit() {
  local unit="$1"
  local marker="$2"
  local dest="/etc/systemd/system/${unit}"
  if [[ -f "$dest" ]] && ! grep -F -q "$marker" "$dest"; then
    echo "refuse: $dest is already installed for a different tree" >&2
    exit 1
  fi
}

# Only /<company>/<company>, on a machine already set up (or the monorepo server).
if [[ "$CLONE_ONLY" -eq 1 ]]; then
  if [[ "$AI_ONLY" -eq 1 ]]; then
    echo "refuse: --company-clone-only and --ai-agents-only are separate runs" >&2
    exit 2
  fi
  if [[ "$DRY_RUN" -eq 0 && "$(id -u)" -ne 0 ]]; then
    echo "refuse: run as root so ACLs, git config and systemd can be written" >&2
    exit 1
  fi
  if ! id "$SETUP_USER" >/dev/null 2>&1; then
    echo "refuse: user $SETUP_USER does not exist; run the full company_setup.sh first" >&2
    exit 1
  fi
  log "company $COMPANY_NAME (company clone only)"
  # Commands run as $SETUP_USER, who cannot enter root's folders (git: "failed to stat").
  cd /
  prepare_company_clone
  install_company_acl_fix
  log "done"
  exit 0
fi

# Only the AI users' service, on a machine already set up (or the monorepo server).
# The only change below /subjective is services/worktwins_ai_agents.
if [[ "$AI_ONLY" -eq 1 ]]; then
  if [[ "$AI_AGENTS" != "1" ]]; then
    echo "refuse: --ai-agents-only with AI_AGENTS=$AI_AGENTS" >&2
    exit 2
  fi
  foreign_unit "$AI_UNIT" "$AI_BIN"
  if [[ ! -f "$COMPANY_FILE" || ! -f "$ENV_FILE" ]]; then
    echo "refuse: $COMPANY_FILE or $ENV_FILE is missing; run the full company_setup.sh first" >&2
    exit 1
  fi
  read_company_file
  if [[ "$DRY_RUN" -eq 0 && "$(id -u)" -ne 0 ]]; then
    echo "refuse: run as root so /etc, /var/lib and systemd can be written" >&2
    exit 1
  fi
  log "company $COMPANY_NAME (worktwins-ai-agents only)"
  ensure_python
  clone_repo "worktwins_ai_agents.git" "services/worktwins_ai_agents"
  install_ai_agents
  log "done"
  log "AI users: $AI_UNIT (code $AI_DIR, data $AI_STATE); status: $AI_BIN status"
  exit 0
fi

refuse_monorepo
foreign_unit "cli-proxy-api.service" "$PROXY_BIN"
foreign_unit "subjective-devagents-fastapi.service" "$RUNNER"
if [[ "$AI_AGENTS" == "1" ]]; then
  foreign_unit "$AI_UNIT" "$AI_BIN"
fi
read_company_file

if [[ "$DRY_RUN" -eq 0 && "$(id -u)" -ne 0 ]]; then
  echo "refuse: run as root so users, /etc, and systemd can be installed" >&2
  exit 1
fi

log "company $COMPANY_NAME"
log "file    $COMPANY_FILE"
log "root    $SUBJECTIVE_ROOT"

install_packages
ensure_python
ensure_user

if [[ "$DRY_RUN" -eq 1 ]]; then
  log "dry-run: write $COMPANY_NAME to $COMPANY_FILE"
  log "dry-run: mkdir -p $SUBJECTIVE_ROOT"
else
  if [[ ! -e "$COMPANY_FILE" ]]; then
    printf '%s\n' "$COMPANY_NAME" >"$COMPANY_FILE"
    chmod 644 "$COMPANY_FILE"
  fi
  mkdir -p "$SUBJECTIVE_ROOT"
fi

clone_repo "subjective_devagents_fastapi.git" "services/subjective_devagents_fastapi" "$DEVAGENTS_REF"
clone_repo "CLIProxyAPI.git" "services/CLIProxyAPI"
clone_repo "subjective_chat.git" "clients/desktop/subjective_chat"
if [[ "$AI_AGENTS" == "1" ]]; then
  clone_repo "worktwins_ai_agents.git" "services/worktwins_ai_agents"
fi

chown_tree
prepare_company_clone
install_company_acl_fix
install_venv
install_cliproxy_binary
write_env_file
enforce_public_api
enforce_firebase_project
enforce_coordination_callbacks
enforce_key_vault_key
write_proxy_config
write_runner
write_company_guard
install_units
enforce_company_guard
enforce_cliproxy_firebase
start_unit "cli-proxy-api.service" 8317
start_unit "subjective-devagents-fastapi.service" 8080
if [[ "$API_ENV_CHANGED" -eq 1 && "$DRY_RUN" -eq 0 ]]; then
  log "restart subjective-devagents-fastapi.service (env changed)"
  systemctl restart subjective-devagents-fastapi.service
fi
verify_services
sync_public_dns
setup_api_tls
install_update_timer
install_ai_agents
# Last: a refusal here leaves the update timer installed, which brings the fix.
verify_completion_replay

log "done"
log "services: cli-proxy-api.service on ${PROXY_HOST:-0.0.0.0}:8317, subjective-devagents-fastapi.service on :8080"
log "client key: $ENV_FILE (not printed)"
log "management sign-in: Firebase user id, token, and the company name"
log "not installed: nginx :8788, port-80 socket, legacy Node :8787, logs service, vendor CLIs"
log "company repo: clone it into ${COMPANY_CLONE:-/<company>/<company>} (dashboard: Companies -> computer -> repositories); agents write there"
log "company clone ACL: subjective-company-acl.timer keeps files root creates writable by $SETUP_USER (journalctl -t company-acl)"
log "updates: subjective-devagents-update.timer follows the tested 'stable' tag (journalctl -t devagents-update)"
log "latency: sudo python3 $API_DIR/scripts/latency_report.py [--hours 24 | --turn <id>] (turns, model calls, CLIProxy, refusals)"
log "still manual: provider login into $PROXY_DIR/auths"
log "API: https://<company>-devagents.<zone>:8080 (Let's Encrypt; subjective-api-tls.timer retries until DNS resolves)"
log "public DNS: <company>-devagents.<zone>, <company>-api.<zone>, and proxied <company>-cliproxy.<zone> -> :8317"
if [[ "$AI_AGENTS" == "1" ]]; then
  log "AI users: $AI_UNIT (code $AI_DIR, data $AI_STATE); status: $AI_BIN status"
fi
