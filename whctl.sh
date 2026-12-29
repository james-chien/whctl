#!/usr/bin/env bash
# whctl — Wormhole devnet and AlgoKit LocalNet management.

# --- Settings and shared helpers ---
set -uo pipefail
umask 077

VERSION=1.1.0
PROFILE="${WHCTL_PROFILE:-${WORMHOLECTL_PROFILE:-wormhole}}"
NAMESPACE="${WHCTL_NAMESPACE:-${WORMHOLECTL_NAMESPACE:-wormhole}}"
REPO="${WHCTL_REPO:-${WORMHOLECTL_REPO:-$HOME/wormhole}}"
STATE="${WHCTL_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/whctl}"
ALGOKIT_HOME="${WHCTL_ALGOKIT_HOME:-${ALGOKIT_LOCALNET_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/algokit}}"
CPUS="${WHCTL_CPUS:-8}"
MEMORY="${WHCTL_MEMORY:-8192}"
DISK="${WHCTL_DISK:-50g}"
SHARED_NETWORK="${WHCTL_SHARED_NETWORK-$PROFILE}"
# The manager has no Minikube node. Only share on an explicit or saved bridge.
private_by_default() { [[ ${WHCTL_CONTAINER:-} == 1 && ! -v WHCTL_SHARED_NETWORK ]]; }

say() { printf '%s\n' "$*"; }
info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
fail() { printf '[ERROR] %s\n' "$*" >&2; return 1; }
usage() { printf '[ERROR] %s\n' "$*" >&2; return 2; }
confirm_action() {
  local description="$1" answer
  shift
  if [[ $# -eq 1 && "$1" == --yes ]]; then return 0; fi
  [[ $# -eq 0 ]] || { usage 'Expected only the optional --yes flag'; return 2; }
  [[ -t 0 ]] || { usage 'Confirmation requires a terminal. Pass --yes to confirm in automation.'; return 2; }
  printf '%s\nContinue? [y/N] ' "$description" >&2
  if ! IFS= read -r answer; then warn 'Cancelled'; return 2; fi
  case "${answer,,}" in
    y|yes) return 0;;
    *) warn 'Cancelled'; return 2;;
  esac
}
have() { command -v "$1" >/dev/null 2>&1; }
need() { have "$1" || fail "Missing command: $1"; }
valid_name() { [[ "$1" =~ ^[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; }
valid_bridge() {
  [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ && "$1" != bridge && "$1" != host && "$1" != none ]]
}
valid_path() { [[ "$1" != *$'\t'* && "$1" != *$'\n'* && "$1" != *$'\r'* ]]; }
init_state() {
  # umask 077 protects newly created directories. Never chmod a symlink target.
  [[ ! -L "$STATE" ]] || { fail "State directory is a symlink: $STATE"; return 1; }
  mkdir -p -- "$STATE" || return 1
  # Never change permissions on an existing host bind mount.
  [[ ${WHCTL_CONTAINER:-} == 1 ]] || chmod 700 -- "$STATE"
}
validate_env() {
  valid_name "$PROFILE" && valid_name "$NAMESPACE" || { usage 'Invalid Minikube profile/namespace'; return 2; }
  valid_path "$REPO" && valid_path "$STATE" && valid_path "$ALGOKIT_HOME" || { usage 'Paths must not contain tabs/newlines'; return 2; }
  [[ -z "$SHARED_NETWORK" ]] || { valid_name "$SHARED_NETWORK" && [[ "$SHARED_NETWORK" != bridge && "$SHARED_NETWORK" != host && "$SHARED_NETWORK" != none ]]; } ||
    { usage 'WHCTL_SHARED_NETWORK must name a user-defined Docker bridge using a lowercase DNS-safe name'; return 2; }
  return 0
}

local_curl() { curl --noproxy '*' "$@"; }

# --- Minikube and Kubernetes access ---
# --- Kubernetes is always pinned to the Wormhole Minikube profile. ---
k() {
  if have kubectl; then command kubectl --context="$PROFILE" "$@"
  elif have minikube; then command minikube -p "$PROFILE" kubectl -- "$@"
  else fail 'kubectl/minikube unavailable'; fi
}
ns() { k -n "$NAMESPACE" "$@"; }
cluster_running() { have minikube && minikube -p "$PROFILE" status >/dev/null 2>&1; }
require_cluster() {
  need minikube || return 1
  cluster_running || fail "Minikube profile '$PROFILE' is unavailable. Run 'minikube -p $PROFILE status' for details or 'whctl start' to start it."
}
exists() { ns get "$1" -o name >/dev/null 2>&1; }

# --- AlgoKit Compose discovery and preflight ---
# Discovery loops read on fd 8 so Docker and other commands can never consume
# subsequent names or IDs via stdin. Nested loops restore the outer descriptor.
chain_names() {
  local dir base name
  [[ -d "$ALGOKIT_HOME" ]] || return 0
  for dir in "$ALGOKIT_HOME"/sandbox "$ALGOKIT_HOME"/sandbox_*; do
    [[ -d "$dir" && ! -L "$dir" ]] || continue
    base="${dir##*/}"
    if [[ "$base" == sandbox ]]; then name=sandbox
    else name="${base#sandbox_}"; fi
    if valid_name "$name"; then printf '%s\n' "$name"; fi
  done | LC_ALL=C sort -u
}
find_compose() {
  local dir="$1" candidate found='' count=0
  for candidate in "$dir"/compose.yaml "$dir"/compose.yml "$dir"/docker-compose.yaml "$dir"/docker-compose.yml; do
    if [[ -f "$candidate" && ! -L "$candidate" ]]; then found="$candidate"; ((count+=1)); fi
  done
  (( count == 1 )) || return 1
  printf '%s\n' "$found"
}
resolve_chain() {
  local name="${1:-}"
  valid_name "$name" || { usage 'Chain name must be lowercase DNS-safe'; return 2; }
  CHAIN_NAME="$name"
  if [[ "$name" == sandbox ]]; then CHAIN_DIR="$ALGOKIT_HOME/sandbox"
  else CHAIN_DIR="$ALGOKIT_HOME/sandbox_$name"; fi
  [[ -d "$CHAIN_DIR" && ! -L "$CHAIN_DIR" ]] || { fail "AlgoKit LocalNet '$name' not found in $ALGOKIT_HOME"; return 3; }
  CHAIN_FILE=$(find_compose "$CHAIN_DIR") || {
    fail "Expected exactly one Compose file in $CHAIN_DIR (none or ambiguous)"; return 3;
  }
}
require_compose() {
  need docker && need python3 || return 1
  docker info >/dev/null 2>&1 || { fail 'Docker daemon unavailable'; return 1; }
  docker compose version >/dev/null 2>&1 || { fail 'Docker Compose v2 is required'; return 1; }
}
config_json() { printf '%s\n' "$CHAIN_CONFIG"; }
prepare_chain() {
  resolve_chain "$1" || return $?
  require_compose || return 1
  load_chain_config
}
load_chain_config() {
  # Use one normalized configuration for each prepared chain.
  CHAIN_CONFIG=$(docker compose --project-directory "$CHAIN_DIR" -f "$CHAIN_FILE" config --format json) ||
    { fail "Invalid Compose config for '$CHAIN_NAME'"; return 3; }
  CHAIN_PROJECT=$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("name",""))' <<< "$CHAIN_CONFIG") ||
    { fail "Invalid Compose config for '$CHAIN_NAME'"; return 3; }
  [[ "$CHAIN_PROJECT" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { fail 'Invalid or missing Compose project name'; return 3; }
}
compose() { docker compose --project-directory "$CHAIN_DIR" -f "$CHAIN_FILE" -p "$CHAIN_PROJECT" "$@"; }
# Docker labels ensure that a same-named project belonging to a different
# directory cannot be accidentally stopped or started by this tool.
check_identity() {
  local id working expected ids
  expected=$(cd -- "$CHAIN_DIR" && pwd -P) || return 1
  ids=$(docker ps -a --filter "label=com.docker.compose.project=$CHAIN_PROJECT" --format '{{.ID}}') || return 1
  while IFS= read -r -u 8 id; do
    [[ -n "$id" ]] || continue
    working=$(docker inspect --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$id" 2>/dev/null) || return 1
    [[ "$working" == "$expected" ]] || {
      fail "Project '$CHAIN_PROJECT' contains container $id from '$working'; refusing takeover"; return 3;
    }
  done 8<<< "$ids"
  # Also catch a project created by AlgoKit with an explicit -p name that
  # differs from the name inferred from its Compose configuration.
  local other_project
  ids=$(docker ps -a --filter "label=com.docker.compose.project.working_dir=$expected" --format '{{.ID}}') || return 1
  while IFS= read -r -u 8 id; do
    [[ -n "$id" ]] || continue
    other_project=$(docker inspect --format '{{ index .Config.Labels "com.docker.compose.project" }}' "$id" 2>/dev/null) || return 1
    [[ "$other_project" == "$CHAIN_PROJECT" ]] || {
      fail "Config directory already belongs to Compose project '$other_project' (expected '$CHAIN_PROJECT')"; return 3;
    }
  done 8<<< "$ids"
}
check_unique_project() {
  local other old_dir old_file old_project
  local names
  names=$(chain_names) || return 1
  while IFS= read -r -u 8 other; do
    [[ -n "$other" ]] || continue
    [[ "$other" != "$CHAIN_NAME" ]] || continue
    if [[ "$other" == sandbox ]]; then old_dir="$ALGOKIT_HOME/sandbox"
    else old_dir="$ALGOKIT_HOME/sandbox_$other"; fi
    old_file=$(find_compose "$old_dir") || continue
    old_project=$(docker compose --project-directory "$old_dir" -f "$old_file" config --format json 2>/dev/null |
      python3 -c 'import json,sys; print(json.load(sys.stdin).get("name",""))' 2>/dev/null) || continue
    [[ "$old_project" != "$CHAIN_PROJECT" ]] || {
      fail "'$CHAIN_NAME' and '$other' share Compose project '$CHAIN_PROJECT'; unsafe to manage independently"; return 3;
    }
  done 8<<< "$names"
}
chain_state() {
  local expected present running
  expected=$(compose config --services | LC_ALL=C sort -u) || return 1
  present=$(compose ps -a --services | LC_ALL=C sort -u) || return 1
  running=$(compose ps --status running --services | LC_ALL=C sort -u) || return 1
  if [[ -z "$expected" ]]; then printf 'invalid'
  elif [[ -z "$present" ]]; then printf 'not-created'
  elif [[ "$present" == "$expected" && -z "$running" ]]; then printf 'stopped'
  elif [[ "$present" == "$expected" && "$running" == "$expected" ]]; then printf 'running'
  else printf 'partial'; fi
}
# AlgoKit host ports (4001/4002) differ from container ports (8080/7833).
# Match the actual internal target port in normalized Compose JSON.
service_for_kind() {
  local kind="$1"
  config_json | python3 -c '
import json,sys
kind=sys.argv[1]
candidates={"algod":(8080,4001),"kmd":(7833,4002),"indexer":(8980,),"tealdbg":(9392,),"postgres":(5432,)}
if kind not in candidates: sys.exit(3)
d=json.load(sys.stdin); found=[]
for name,svc in (d.get("services") or {}).items():
 for p in svc.get("ports",[]) or []:
  if isinstance(p,dict) and p.get("protocol","tcp") == "tcp" and int(p.get("target",-1)) in candidates[kind]:
   found.append((name,int(p["target"])))
if len(found)!=1: sys.exit(3)
print("%s\t%s" % found[0])
' "$kind"
}

endpoint() {
  local kind="$1" route service target address port
  route=$(service_for_kind "$kind" 2>/dev/null) || return 1
  IFS=$'\t' read -r service target <<< "$route"
  address=$(compose port "$service" "$target" 2>/dev/null) || return 1
  address="${address%%$'\n'*}"
  [[ -n "$address" ]] || return 1
  port="${address##*:}"
  [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )) || return 1
  case "$address" in
    127.0.0.1:*|0.0.0.0:*) printf '127.0.0.1:%s\n' "$port";;
    \[::\]:*|\[::1\]:*) printf '[::1]:%s\n' "$port";;
    *) return 1;; esac
}

# The management container has no route to host loopback. Use curl from
# algod (also used by wallets) and the project's private Compose DNS.
chain_rpc() {
  local kind="$1" host="$2" path="$3" route algod service port
  shift 3
  if [[ ${WHCTL_CONTAINER:-} != 1 ]]; then
    local_curl "$@" "http://$host$path"
    return $?
  fi
  algod=$(service_for_kind algod) || return 1
  algod="${algod%%$'\t'*}"
  route=$(service_for_kind "$kind") || return 1
  IFS=$'\t' read -r service port <<< "$route"
  if [[ "$service" == "$algod" ]]; then service=127.0.0.1; fi
  compose exec -T "$algod" curl --noproxy '*' "$@" "http://$service:$port$path" </dev/null
}

chain_preflight() {
  [[ $# -eq 1 ]] || { usage 'Usage: chain preflight NAME'; return 2; }
  prepare_chain "$1" && check_unique_project && check_identity || return 1
  config_json | python3 -c '
import json,sys
c=json.load(sys.stdin); errors=[]; warnings=[]
services=c.get("services") or {}
if not services: errors.append("No Compose services")
for name,s in services.items():
 if s.get("network_mode")=="host": errors.append(name+": host network forbidden")
 if s.get("privileged"): warnings.append(name+": privileged container")
 if s.get("container_name"): warnings.append(name+": fixed container_name may conflict across chains")
 for p in s.get("ports",[]) or []:
  if not isinstance(p,dict): errors.append(name+": unsupported port definition"); continue
  if p.get("mode") not in (None,"host","ingress"): errors.append(name+": unknown port mode")
  if p.get("published") and p.get("host_ip") not in ("127.0.0.1","::1"):
   warnings.append(name+": original Compose publishes a port beyond localhost")
project=c.get("name","")
for name,v in (c.get("volumes") or {}).items():
 if v.get("external"): errors.append("external volume: "+name+" (shared ledger risk)")
 effective=v.get("name","")
 if effective and not (effective.startswith(project+"_") or effective.startswith(project+"-")):
  errors.append("volume outside project prefix: "+effective)
for w in sorted(set(warnings)): print("[WARN] "+w, file=sys.stderr)
for e in sorted(set(errors)): print("[ERROR] "+e, file=sys.stderr)
if errors: sys.exit(3)
print("[INFO] Compose structure inspected; project="+c.get("name","?"))
' || return 3
  info 'Preflight passed for configuration and project identity.'
  warn 'Genesis and volume independence are NOT guaranteed by Compose preflight.'
}

# --- AlgoKit LocalNet lifecycle ---
# Locate the Python interpreter belonging to the installed AlgoKit CLI.
# pipx/uv installs AlgoKit into an isolated Python venv, not system python3.
algokit_python() {
  local exe shebang candidate
  exe=$(command -v algokit) || { fail 'AlgoKit CLI missing'; return 1; }
  exe=$(readlink -f -- "$exe") || return 1
  shebang=$(head -n 1 -- "$exe" 2>/dev/null) || return 1
  case "$shebang" in
    '#!'/*)
      candidate="${shebang#\#!}"
      candidate="${candidate%% *}"
      if [[ -x "$candidate" ]] && "$candidate" -c 'import algokit.core.sandbox' >/dev/null 2>&1; then
        printf '%s\n' "$candidate"; return 0
      fi;;
  esac
  if python3 -c 'import algokit.core.sandbox' >/dev/null 2>&1; then
    command -v python3; return 0
  fi
  if [[ ${WHCTL_CONTAINER:-} == 1 ]]; then
    fail 'Cannot import AlgoKit templates in the manager. Rebuild from the checkout with docker compose build whctl, then run docker compose run --rm whctl doctor.'
  else
    fail 'Cannot import AlgoKit Python templates; install AlgoKit with pipx/uv and ensure its CLI is on PATH'
  fi
}

# Creates only a NEW named AlgoKit LocalNet. Uses AlgoKit's installed template
# functions; never copies a live ledger or resets an existing Docker project.
chain_create_one() (
  local name="$1" no_start="$2" network="$3" py target temp project ids
  valid_name "$name" || { usage 'Usage: create algorand NAME [--network NETWORK] [--no-start | --wait] (lowercase names)'; return 2; }
  case "$name" in sandbox|algorand|guardian|spy|eth-devnet)
    fail "Reserved chain name: $name"; return 3;; esac
  target="$ALGOKIT_HOME/sandbox_$name"
  [[ ! -e "$target" && ! -L "$target" ]] || { fail "'$name' already exists; refusing overwrite: $target"; return 3; }
  require_compose && need algokit && need mktemp && need mv || return 1
  py=$(algokit_python) || return 1
  [[ ! -L "$ALGOKIT_HOME" ]] || { fail 'AlgoKit config root must not be a symlink'; return 3; }
  mkdir -p -- "$ALGOKIT_HOME" || return 1
  project="algokit_sandbox_$name"
  ids=$(docker ps -a --filter "label=com.docker.compose.project=$project" --format '{{.ID}}') || return 1
  if [[ -n "$ids" ]]; then
    fail "Docker Compose project '$project' already exists; refusing overwrite"; return 3
  fi
  temp=$(mktemp -d "$ALGOKIT_HOME/.whctl-create-$name.XXXXXX") || return 1
  trap '[[ ! -d "$temp" ]] || rm -rf -- "$temp"' EXIT
  info "Generating independent AlgoKit LocalNet '$name' (no existing containers touched)"
  if ! "$py" - "$temp" "$name" <<'PYALGOKIT'
from pathlib import Path
import re
import secrets
import sys
from algokit.core import sandbox

target, name = Path(sys.argv[1]), sys.argv[2]
project = f"algokit_sandbox_{name}"
compose = sandbox.get_docker_compose_yml(name=project)

# The official template publishes fixed ports. Replace ALL published ports
# (including postgres) with Docker-assigned, loopback-only host ports.
pattern = re.compile(r'(?m)^(\s*-\s*)(["\']?)([0-9]{1,5}):([0-9]{1,5})(?:/(tcp|udp))?\2[ \t]*$')
found = []
def dynamic_port(m):
    found.append(int(m.group(4)))
    protocol = f"/{m.group(5)}" if m.group(5) else ""
    return f'{m.group(1)}"127.0.0.1::{m.group(4)}{protocol}"'
compose = pattern.sub(dynamic_port, compose)
if not {8080, 7833, 8980, 9392}.issubset(found):
    raise SystemExit("Unsupported AlgoKit Compose template: expected internal ports 8080, 7833, 8980, 9392")
if re.search(r'(?m)^\s*-\s*["\']?[0-9]{2,5}:[0-9]{2,5}', compose):
    raise SystemExit("Fixed host port remains in generated Compose file; refusing creation")

network = sandbox.get_algod_network_template()
# Fresh network name changes the genesis hash; never alter after first start.
unique_name = f"wh-{name[:10]}-{secrets.token_hex(6)}"
network, changed = re.subn(r'("NetworkName"\s*:\s*")[^"]+(")', lambda m: m.group(1)+unique_name+m.group(2), network)
if changed != 1:
    raise SystemExit("Cannot safely set a unique AlgoKit genesis network name")

files = {
    "docker-compose.yml": compose,
    "conduit.yml": sandbox.get_conduit_yaml(),
    "algod_config.json": sandbox.get_config_json(),
    "algod_network_template.json": network,
}
for filename, content in files.items():
    path = target / filename
    path.write_text(content, encoding="utf-8")

    if filename == "docker-compose.yml":
        path.chmod(0o600)
    else:
        path.chmod(0o644)
(target / "goal_mount").mkdir(mode=0o700)
PYALGOKIT
  then
    fail "AlgoKit template generation failed; '$name' not created"
    return 1
  fi
  # Validate the effective configuration before publishing the directory.
  docker compose --project-directory "$temp" -f "$temp/docker-compose.yml" config --format json |
    python3 -c '
import json, sys
c = json.load(sys.stdin)
ports = [p for service in c["services"].values() for p in service.get("ports", [])]
if c["name"] != sys.argv[1] or not ports or any(
    p.get("host_ip") != "127.0.0.1" or p.get("published") for p in ports
):
    sys.exit("Generated Compose project or port bindings are unsafe")
' "$project" || {
    fail 'Generated Compose config rejected; no chain created'; return 1;
  }
  [[ ! -e "$target" && ! -L "$target" ]] || { fail 'Target appeared during generation; refusing overwrite'; return 3; }
  if [[ -n "$network" ]]; then
    SHARED_NETWORK="$network"
    ensure_shared_network custom || return 1
    printf '%s\n' "$network" > "$temp/.whctl-network" || return 1
  fi
  mv -nT -- "$temp" "$target" || return 1
  [[ ! -d "$temp" ]] || { fail 'Target appeared during generation; refusing overwrite'; return 3; }
  trap - EXIT
  info "Created '$name' at $target (Docker chooses free 127.0.0.1 host ports)"
  if (( no_start )); then
    info "Next: whctl start algorand $name"
    return 0
  fi
  chain_start_one "$name" || {
    warn "Creation succeeded, but startup failed. Config preserved: $target"
    return 1
  }
  chain_ports_one "$name"
)

# Existing AlgoKit configs that have not yet created containers: apply an
# ephemeral port override. whctl-created configs already persist dynamic ports.
# JSON is valid YAML; Docker Compose accepts it on stdin (-f -).
start_new_chain() {
  local config
  config=$(config_json | python3 -c '
import json,sys
c=json.load(sys.stdin)
for name,s in (c.get("services") or {}).items():
 if s.get("network_mode")=="host": raise SystemExit("Host network forbidden")
 for p in s.get("ports",[]) or []:
  if not isinstance(p,dict): raise SystemExit("Unsupported Compose port definition")
  p.pop("published",None)
  p["host_ip"]="127.0.0.1"
  p.pop("mode",None)
# Compose interpolates input a second time; $$ preserves literal dollars.
def esc(v):
 if isinstance(v,str): return v.replace("$","$$")
 if isinstance(v,list): return [esc(x) for x in v]
 if isinstance(v,dict): return {k:esc(x) for k,x in v.items()}
 return v
print(json.dumps(esc(c)))
') || return 1
  docker compose --project-directory "$CHAIN_DIR" -f - -p "$CHAIN_PROJECT" up -d --no-recreate <<< "$config"
}
chain_start_one() {
  local name="$1" state
  chain_preflight "$name" || return 1
  state=$(chain_state) || return 1
  case "$state" in
    running) info "AlgoKit '$name' already running; preserving containers and ports";;
    stopped)
      info "Starting existing '$name' containers without recreation. Run 'whctl ports' to check the current endpoints."
      compose start || return 1;;
    not-created)
      info "Starting '$name' with OS-assigned 127.0.0.1 Host ports"
      if config_json | python3 -c '
import json,sys
c=json.load(sys.stdin); ports=[p for s in c.get("services",{}).values() for p in (s.get("ports") or [])]
if not ports or any(p.get("published") or p.get("host_ip")!="127.0.0.1" for p in ports): sys.exit(1)
'; then
        # whctl-generated Compose is already persistent and uses dynamic ports.
        compose up -d --no-recreate || return 1
      else
        # Legacy AlgoKit config: keep the file untouched; override only at creation.
        start_new_chain || { fail "Failed to start '$name'; no automatic cleanup performed"; return 1; }
      fi;;
    *) fail "'$name' state is '$state'; refusing unsafe reconciliation"; return 3;;
  esac
  info "AlgoKit '$name' startup requested."
  share_prepared_chain
}
chain_stop_one() {
  local name="$1" state
  prepare_chain "$name" && check_unique_project && check_identity || return 1
  state=$(chain_state) || return 1
  case "$state" in
    not-created|stopped) info "AlgoKit '$name' already stopped";;
    running|partial) compose stop && info "Stopped '$name' (no volume deletion)";;
    *) fail "Unsafe Compose state '$state'"; return 3;;
  esac
}
chain_restart_one() {
  local name="$1" state
  prepare_chain "$name" && check_unique_project && check_identity || return 1
  state=$(chain_state) || return 1
  [[ "$state" == running ]] || { fail "'$name' is $state. Run 'whctl start algorand $name'."; return 3; }
  compose restart || return 1
  info "Restarted '$name' and preserved its containers. Run 'whctl ports' to check the current endpoints."
  share_prepared_chain
}
with_chain_lock() {
  init_state && need flock || return 1
  # Opening in append mode avoids truncating an existing lock file.
  ( flock -x 9 || exit 1; "$@" ) 9>>"$STATE/chain-operations.lock"
}
chain_each() {
  local action="$1" selector="${2:-}" name bad=0 count=0
  [[ -n "$selector" ]] || { usage "Usage: chain $action NAME|--all"; return 2; }
  if [[ "$selector" == --all ]]; then
    while IFS= read -r -u 8 name; do
      [[ -n "$name" ]] || continue
      ((count+=1))
      with_chain_lock "chain_${action}_one" "$name" || bad=1
    done 8< <(chain_names)
    (( count )) || warn 'No AlgoKit LocalNet configurations found.'
    (( bad == 0 ))
  else with_chain_lock "chain_${action}_one" "$selector"; fi
}

# --- RPC access from other Docker containers ---
select_shared_network() {
  local required="${1:-0}" details owner actual
  # Do not redirect the manager's configured bridge to a host Minikube network.
  if [[ ${WHCTL_CONTAINER:-} == 1 ]]; then return 0; fi
  if ! details=$(docker inspect --type container --format \
    '{{println (index .Config.Labels "name.minikube.sigs.k8s.io")}}{{range $name, $net := .NetworkSettings.Networks}}{{println $name}}{{end}}' \
    "$PROFILE" 2>/dev/null); then
    if (( required )); then fail "Shared networking requires the Docker-backed Minikube container '$PROFILE'"; return 1; fi
    return 0
  fi
  owner="${details%%$'\n'*}"
  actual="${details#*$'\n'}"
  [[ "$owner" == "$PROFILE" && "$actual" != "$details" && "$actual" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] ||
    { fail "Expected '$PROFILE' to be a Minikube container with exactly one Docker network"; return 1; }
  # Minikube depends on its node having a single Docker network.
  if [[ "$SHARED_NETWORK" != "$actual" ]]; then
    warn "Using existing Minikube Docker network '$actual' for profile '$PROFILE'"
    SHARED_NETWORK="$actual"
  fi
}
ensure_shared_network() {
  local details
  local -a labels=()
  if [[ "${1:-}" != custom ]]; then labels=(--label "io.whctl.profile=$PROFILE"); fi
  if ! details=$(docker network inspect --format '{{.Name}} {{.Driver}}' "$SHARED_NETWORK" 2>/dev/null); then
    docker network create --driver bridge "${labels[@]}" "$SHARED_NETWORK" >/dev/null ||
      docker network inspect "$SHARED_NETWORK" >/dev/null || return 1
    details=$(docker network inspect --format '{{.Name}} {{.Driver}}' "$SHARED_NETWORK") || return 1
  fi
  [[ "$details" == "$SHARED_NETWORK bridge" ]] || fail "Docker network '$SHARED_NETWORK' must be a named bridge (use its name, not an ID)"
}
free_minikube_ip() {
  docker network inspect "$SHARED_NETWORK" | python3 -c '
import ipaddress
import json
import sys

network = json.load(sys.stdin)[0]
used = {c["IPv4Address"].split("/")[0] for c in (network.get("Containers") or {}).values()}
for config in network["IPAM"]["Config"]:
    subnet = ipaddress.ip_network(config["Subnet"])
    if subnet.version != 4 or not subnet.is_private:
        continue
    reserved = {config.get("Gateway"), *(config.get("AuxiliaryAddresses") or {}).values()}
    for ip in subnet.hosts():
        address = str(ip)
        if 2 <= ip.packed[-1] <= 254 and address not in used | reserved:
            print(address)
            sys.exit(0)
sys.exit("No free private IPv4 address for Minikube on the shared Docker network")
'
}
shared_ip() {
  docker inspect --type container --format "{{with index .NetworkSettings.Networks \"$SHARED_NETWORK\"}}{{.IPAddress}}{{end}}" "$1"
}
attach_shared_network() {
  local container="$1" alias="$2" attachment error attempt
  local attempts=30
  local -n connected="$3"
  for ((attempt=1; attempt<=attempts; attempt++)); do
    # Keep a marker even when Docker reports a null or empty alias list.
    attachment=$(docker inspect --type container --format \
      "{{with index .NetworkSettings.Networks \"$SHARED_NETWORK\"}}{{println \"attached\"}}{{range .Aliases}}{{println .}}{{end}}{{end}}" "$container") ||
      return 1
    if [[ -n "$attachment" ]]; then
      if grep -Fxq -- "$alias" <<< "$attachment"; then return 0; fi
      fail "Container $container is already on '$SHARED_NETWORK' without DNS alias '$alias'. Check its network settings and add the alias or choose another bridge."
      return 1
    fi
    # Keep Compose's default route. The indexer can restart while its DB initializes.
    if error=$(docker network connect --gw-priority -1 --alias "$alias" "$SHARED_NETWORK" "$container" 2>&1); then
      connected+=("$container")
      return 0
    fi
    if [[ "$error" != *"network sandbox for container "*" not found"* || "$attempt" == "$attempts" ]]; then
      fail "Cannot attach $container to '$SHARED_NETWORK': $error"
      return 1
    fi
    sleep 1
  done
}
show_shared_network() {
  info "Shared Docker network: $SHARED_NETWORK"
  say "  Start Codex: docker run --network $SHARED_NETWORK CODEX_IMAGE"
  say "  Attach an existing container: docker network connect $SHARED_NETWORK CONTAINER_NAME"
}
saved_chain_network() {
  local saved="$CHAIN_DIR/.whctl-network" network
  [[ -e "$saved" || -L "$saved" ]] || return 0
  [[ -f "$saved" && ! -L "$saved" ]] || { fail "Unsafe Docker network setting: $saved"; return 1; }
  network=$(<"$saved") || return 1
  valid_bridge "$network" || { fail "Invalid Docker bridge in $saved"; return 1; }
  say "$network"
}
save_chain_network() {
  local temp
  temp=$(mktemp "$CHAIN_DIR/.whctl-network.XXXXXX") || return 1
  if ! printf '%s\n' "$1" > "$temp" || ! mv -fT -- "$temp" "$CHAIN_DIR/.whctl-network"; then
    rm -f -- "$temp"
    fail "Could not save the Docker network for '$CHAIN_NAME'"
    return 1
  fi
}
# Only retire secondary endpoints bearing whctl's alias and gateway priority.
# Compose-managed networks and unrelated manual attachments must stay intact.
previous_chain_networks() {
  docker inspect --type container --format '{{json .NetworkSettings.Networks}}' "$1" |
    python3 -c '
import json,sys
alias, current = sys.argv[1:]
managed = {n.get("name") for n in (json.load(open(3)).get("networks") or {}).values()}
for name, endpoint in json.load(sys.stdin).items():
    if (name != current and name not in managed and endpoint.get("GwPriority") == -1
            and alias in (endpoint.get("Aliases") or [])):
        print(name)
' "$2" "$SHARED_NETWORK" 3<<< "$CHAIN_CONFIG"
}
rollback_connections() {
  local id
  for id in "${new_connections[@]}"; do
    docker network disconnect "$SHARED_NETWORK" "$id" ||
      warn "Could not undo the new connection for $id on '$SHARED_NETWORK'"
  done
}
share_prepared_chain() (
  local requested="${1:-}" selected="${1:-}" custom=0
  local SHARED_NETWORK="$SHARED_NETWORK" kind route service target container address alias old networks i
  local -a endpoints=() new_connections=() detach_networks=() detach_containers=()
  local -A seen=()
  [[ -n "$requested" || -n "$SHARED_NETWORK" ]] || return 0
  if [[ -z "$selected" ]]; then selected=$(saved_chain_network) || return 1; fi
  if [[ -n "$selected" ]]; then
    SHARED_NETWORK="$selected"
    custom=1
    ensure_shared_network custom || return 1
    # The subshell scopes this trap to one chain. Never undo a pre-existing endpoint.
    trap rollback_connections EXIT
  else
    if private_by_default; then
      if [[ ${2:-} == explicit ]]; then
        fail "No saved bridge. Use 'whctl share $CHAIN_NAME --network NETWORK'."
        return 1
      fi
      return 0
    fi
    select_shared_network && ensure_shared_network || return 1
  fi
  for kind in algod kmd indexer; do
    if ! route=$(service_for_kind "$kind"); then
      if [[ "$kind" == algod ]]; then fail "Cannot locate the algod service for '$CHAIN_NAME'"; return 1; fi
      continue
    fi
    IFS=$'\t' read -r service target <<< "$route"
    container=$(compose ps -a -q "$service") || return 1
    if [[ -z "$container" ]]; then
      warn "No '$CHAIN_NAME' $kind container yet. Retry with 'whctl share $CHAIN_NAME'."
      if (( custom )); then return 1; fi
      continue
    fi
    [[ "$container" != *$'\n'* ]] || { fail "Expected one container for '$CHAIN_NAME' $service"; return 1; }
    alias="$CHAIN_NAME-$service"
    [[ ${#alias} -le 63 ]] || alias="$service.$CHAIN_NAME"
    if [[ ! -v seen[$container] ]]; then
      seen[$container]=1
      if (( custom )); then
        networks=$(previous_chain_networks "$container" "$alias") || return 1
        while IFS= read -r -u 8 old; do
          [[ -n "$old" ]] || continue
          valid_bridge "$old" || return 1
          detach_networks+=("$old")
          detach_containers+=("$container")
        done 8<<< "$networks"
      fi
      attach_shared_network "$container" "$alias" new_connections || return 1
    fi
    endpoints+=("  AlgoKit $CHAIN_NAME $kind from Docker: http://$alias:$target")
    if (( ! custom )); then
      address=$(shared_ip "$container") || return 1
      if [[ -n "$address" ]]; then endpoints+=("  AlgoKit $CHAIN_NAME $kind from Kubernetes pods: http://$address:$target"); fi
    fi
  done
  # Keep the old route usable until every new connection has succeeded.
  if [[ -n "$requested" ]]; then save_chain_network "$requested" || return 1; fi
  trap - EXIT
  show_shared_network
  if (( ${#endpoints[@]} )); then printf '%s\n' "${endpoints[@]}"; fi
  local bad=0
  for i in "${!detach_networks[@]}"; do
    docker network disconnect "${detach_networks[i]}" "${detach_containers[i]}" || bad=1
  done
  if (( bad )); then
    fail "Connected to '$SHARED_NETWORK', but cleanup is incomplete. Retry 'whctl share $CHAIN_NAME --network $SHARED_NETWORK'."
    return 1
  fi
)
share_chain_one() {
  local requested="${2:-}" SHARED_NETWORK="$SHARED_NETWORK"
  prepare_chain "$1" && check_unique_project && check_identity || return 1
  local state
  state=$(chain_state) || return 1
  case "$state" in
    running|partial) share_prepared_chain "$requested" explicit;;
    stopped|not-created)
      if [[ -n "$requested" ]]; then
        SHARED_NETWORK="$requested"
        ensure_shared_network custom && save_chain_network "$requested" || return 1
        info "Saved Docker network '$requested' for '$1'. It will be applied on start."
        return 0
      fi
      warn "AlgoKit '$1' is $state. Run 'whctl start algorand $1' to share it.";;
    *) fail "Cannot share '$1' in state '$state'";;
  esac
}
share_wormhole_node() {
  [[ -n "$SHARED_NETWORK" ]] || return 0
  local namespace service managed
  select_shared_network 1 && ensure_shared_network || return 1
  namespace=$(k get namespace "$NAMESPACE" --ignore-not-found -o name) || return 1
  if [[ -z "$namespace" ]]; then k create namespace "$NAMESPACE" || return 1; fi
  for service in algorand eth-devnet guardian; do
    managed=$(ns get service "whctl-share-$service" --ignore-not-found \
      -o 'jsonpath={.metadata.name}{"|"}{.metadata.labels.whctl-managed}') || return 1
    if [[ -n "$managed" && "$managed" != *'|true' ]]; then
      fail "Service 'whctl-share-$service' already exists and is managed separately"
      return 1
    fi
  done
  python3 -c '
import json

ports = {
    "algorand": [("algod", "algod", 4001, 31401), ("kmd", "kmd", 4002, 31402),
                 ("indexer", "indexer", 8980, 31898)],
    "eth-devnet": [("rpc", 8545, 8545, 31545)],
    "guardian": [("grpc", 7070, 7070, 31770), ("rest", 7071, 7071, 31771)],
}
items = [{
    "apiVersion": "v1",
    "kind": "Service",
    "metadata": {"name": f"whctl-share-{app}", "labels": {"whctl-managed": "true"}},
    "spec": {
        "type": "NodePort", "selector": {"app": app},
        "ports": [{"name": name, "port": port, "targetPort": target, "nodePort": node}
                  for name, target, port, node in endpoints],
    },
} for app, endpoints in ports.items()]
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": items}))
' | ns apply -f - || return 1
  show_shared_network
  say "  Wormhole EVM RPC: http://$PROFILE:31545"
  say "  Wormhole Guardian REST: http://$PROFILE:31771"
  say "  Wormhole Guardian gRPC: $PROFILE:31770"
  say "  Wormhole Algorand algod: http://$PROFILE:31401"
  say "  Wormhole Algorand KMD: http://$PROFILE:31402"
  say "  Wormhole Algorand Indexer: http://$PROFILE:31898"
}
share() {
  if [[ $# -eq 3 && "$2" == --network ]] && valid_name "$1" && valid_bridge "$3"; then
    with_chain_lock share_chain_one "$1" "$3"
    return $?
  fi
  [[ $# -le 1 ]] || { usage 'Usage: share [NAME|--all] or share NAME --network NETWORK'; return 2; }
  [[ -n "$SHARED_NETWORK" ]] || { fail 'Shared networking is disabled by WHCTL_SHARED_NETWORK'; return 1; }
  need docker && need python3 || return 1
  local selector="${1:---all}" name bad=0
  if [[ "$selector" != --all ]]; then with_chain_lock share_chain_one "$selector"; return $?; fi
  if cluster_running; then share_wormhole_node || bad=1; fi
  while IFS= read -r -u 8 name; do
    [[ -n "$name" ]] || continue
    with_chain_lock share_chain_one "$name" </dev/null || bad=1
  done 8< <(chain_names)
  return "$bad"
}

# Destructive lifecycle: only the configured profile and discovered LocalNets.
chain_destroy_preflight() {
  local name="$1" action="$2" v owner configured existing
  chain_preflight "$name" || return 1
  # Refuse shared/external networks and unexpected host mounts. Only the
  # LocalNet directory may be bind-mounted; never erase arbitrary host paths.
  config_json | python3 -c '
import json,sys,os
c=json.load(sys.stdin); root=os.path.realpath(sys.argv[1]); project=sys.argv[2]
# AlgoKit templates mount these configuration files and the scratch directory
# with write access. Match both the LocalNet source and the container target.
allowed_writable = {
 "algod_config.json": "/etc/algorand/config.json",
 "algod_network_template.json": "/etc/algorand/template.json",
 "conduit.yml": "/etc/algorand/conduit.yml",
 "goal_mount": "/root/goal_mount",
}
for n in (c.get("networks") or {}).values():
 if n.get("external") or not n.get("name", "").startswith(project+"_"): sys.exit("Unsafe shared network")
for s in c.get("services",{}).values():
 for v in s.get("volumes",[]):
  if v.get("type") != "bind":
   continue
  source = os.path.abspath(v["source"])
  resolved = os.path.realpath(source)
  if os.path.commonpath([root, resolved]) != root:
   sys.exit("Bind mount outside LocalNet directory")
  if not v.get("read_only") and (
      resolved != source or allowed_writable.get(os.path.relpath(resolved, root)) != v["target"]
  ):
   sys.exit("Unexpected writable bind mount: " + source)
' "$CHAIN_DIR" "$CHAIN_PROJECT" || return 1
  if [[ "$action" == reset && -L "$CHAIN_DIR/goal_mount" ]]; then
    fail 'goal_mount is a symlink'; return 1
  fi
  # Verify no configured volume is owned by another project.
  local configured
  configured=$(config_json | python3 -c 'import json,sys; print("\n".join(v["name"] for v in (json.load(sys.stdin).get("volumes") or {}).values()))') || return 1
  existing=$(docker volume ls --format '{{.Name}}') || return 1
  while IFS= read -r -u 8 v; do
    [[ -n "$v" ]] || continue
    if grep -Fxq -- "$v" <<< "$existing"; then
      owner=$(docker volume inspect --format '{{index .Labels "com.docker.compose.project"}}' "$v") || return 1
      [[ "$owner" == "$CHAIN_PROJECT" ]] || { fail "Volume $v is not owned by $CHAIN_PROJECT"; return 1; }
    fi
  done 8<<< "$configured"
}
chain_destroy_one() {
  local name="$1" action="$2" volumes v
  chain_destroy_preflight "$name" "$action" || return 1
  info "Deleting containers and volumes for $name ($CHAIN_PROJECT)"
  compose down --volumes --remove-orphans || return 1
  volumes=$(docker volume ls --filter "label=com.docker.compose.project=$CHAIN_PROJECT" --format '{{.Name}}') || return 1
  while IFS= read -r -u 8 v; do
    [[ -n "$v" ]] || continue
    docker volume rm "$v" || return 1
  done 8<<< "$volumes"
  if [[ "$action" == delete ]]; then
    [[ ! -L "$ALGOKIT_HOME" && ! -L "$CHAIN_DIR" ]] || return 1
    rm -rf -- "$CHAIN_DIR" || return 1
    info "Deleted LocalNet $name"
  else
    # Keep genesis template and config; clear local goal scratch data too.
    [[ ! -L "$CHAIN_DIR/goal_mount" ]] || { fail 'goal_mount is a symlink'; return 1; }
    rm -rf -- "$CHAIN_DIR/goal_mount" || return 1
    mkdir -m 700 -- "$CHAIN_DIR/goal_mount" || return 1
    local f
    for f in algod_network_template.json algod_config.json conduit.yml; do
      if [[ -f "$CHAIN_DIR/$f" && ! -L "$CHAIN_DIR/$f" ]]; then chmod 644 -- "$CHAIN_DIR/$f" || return 1; fi
    done
    chain_start_one "$name"
  fi
}
chain_destroy_many() {
  local action="$1" selector="$2" name names include_wormhole="${3:-0}"
  [[ ! -L "$ALGOKIT_HOME" ]] || { fail 'AlgoKit config root is a symlink'; return 1; }
  if [[ "$selector" != --all ]]; then chain_destroy_one "$selector" "$action"; return $?; fi
  names=$(chain_names) || { fail "Could not list AlgoKit LocalNets in '$ALGOKIT_HOME'"; return 1; }
  while IFS= read -r -u 8 name; do
    [[ -n "$name" ]] || continue
    chain_destroy_preflight "$name" "$action" || return 1
  done 8<<< "$names"
  if (( include_wormhole )); then wormhole_destroy "$action" || return 1; fi
  while IFS= read -r -u 8 name; do
    [[ -n "$name" ]] || continue
    chain_destroy_one "$name" "$action" || return 1
  done 8<<< "$names"
  return 0
}

# --- AlgoKit LocalNet inspection ---
chain_network_status() {
  # Cache the profile lookup for this listing only. Never create or attach a bridge.
  local -n result="$1" fallback="$2"
  local SHARED_NETWORK="$SHARED_NETWORK"
  result=$(saved_chain_network 2>/dev/null) || result=invalid
  if [[ -z "$SHARED_NETWORK" ]]; then
    result="${result:+$result }(disabled)"
  elif [[ -z "$result" ]] && private_by_default; then
    result='(private)'
  elif [[ -z "$result" ]]; then
    if [[ -z "$fallback" ]]; then
      if select_shared_network 2>/dev/null; then fallback="$SHARED_NETWORK"; else fallback=unknown; fi
    fi
    result="$fallback"
  fi
}
chain_list() {
  local name state rpc network default_network='' found=0 compose_ready=''
  local row='%-20s %-14s %-21s %-20s %s\n'
  printf "$row" ALGOKIT STATE ALGOD_RPC DOCKER_NETWORK COMPOSE_DIR
  while IFS= read -r -u 8 name; do
    [[ -n "$name" ]] || continue
    ((found+=1))
    if ! resolve_chain "$name" 2>/dev/null; then
      printf "$row" "$name" invalid-config - - "$ALGOKIT_HOME"
      continue
    fi
    if [[ -z "$compose_ready" ]]; then
      if require_compose 2>/dev/null; then compose_ready=yes; else compose_ready=no; fi
    fi
    if [[ "$compose_ready" == no ]]; then
      state=unchecked; rpc=-
    elif load_chain_config 2>/dev/null && check_identity 2>/dev/null; then
      state=$(chain_state) || state=error
      rpc=$(endpoint algod 2>/dev/null) || rpc=-
    else state=invalid-config; rpc=-; fi
    chain_network_status network default_network
    printf "$row" "$name" "$state" "$rpc" "$network" "$CHAIN_DIR"
  done 8< <(chain_names)
  (( found )) || info "No AlgoKit LocalNet configs found in $ALGOKIT_HOME"
}
chain_status() {
  if (( $# == 0 )); then chain_list; return; fi
  [[ $# -eq 1 ]] || { usage 'Usage: chain status [NAME]'; return 2; }
  prepare_chain "$1" && check_identity || return 1
  # shellcheck disable=SC2034 # chain_network_status reads the cache by reference.
  local network default_network=''
  chain_network_status network default_network
  say "=== AlgoKit $CHAIN_NAME / project $CHAIN_PROJECT ==="
  say "Configured Docker network: $network"
  compose ps -a || return 1
  show_chain_ports
}
chain_ports_one() {
  prepare_chain "$1" && check_identity || return 1
  show_chain_ports
}
show_chain_ports() {
  local kind ep
  for kind in algod kmd indexer tealdbg postgres; do
    ep=$(endpoint "$kind" 2>/dev/null) || ep=-
    printf '%-16s %-10s %s\n' "$CHAIN_NAME" "$kind" "$ep"
  done
}
ports() {
  [[ $# -le 1 ]] || { usage 'Usage: ports [NAME]'; return 2; }
  if (( $# )); then valid_name "$1" || { usage 'Usage: ports [NAME]'; return 2; }; fi
  local name bad=0
  printf '%-16s %-10s %s\n' ALGOKIT SERVICE HOST_ENDPOINT
  if (( $# )); then chain_ports_one "$1"; return $?; fi
  while IFS= read -r -u 8 name; do
    [[ -z "$name" ]] || chain_ports_one "$name" || bad=1
  done 8< <(chain_names)
  return "$bad"
}
chain_goal() {
  prepare_chain "$1" && check_identity || return 1
  run_chain_goal "$2"
}
run_chain_goal() {
  local action="$1" service
  service=$(service_for_kind algod) || { fail 'Cannot locate AlgoKit algod service'; return 3; }
  service="${service%%$'\t'*}"
  case "$action" in
    status) compose exec -T "$service" goal node status;;
    partkeys) compose exec -T "$service" goal account listpartkeys;;
  esac
}

# --- Algorand development wallets ---
ALGO_FAUCET_WALLET=unencrypted-default-wallet
ACTIVE_ALGORAND_FILE="$STATE/active-algorand-chain"

valid_algo_address() { [[ "$1" =~ ^[A-Z2-7]{58}$ ]]; }
valid_algo_amount() { [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]; }
prepare_wallet_chain() {
  prepare_chain "$1" && check_identity || return 1
  local route port genesis
  route=$(service_for_kind algod) || { fail "Cannot locate algod for '$1'"; return 1; }
  IFS=$'\t' read -r ALGO_SERVICE port <<< "$route"
  ALGO_URL="http://127.0.0.1:$port"
  genesis=$(compose exec -T "$ALGO_SERVICE" curl -fsS --max-time 5 "$ALGO_URL/genesis" </dev/null) || return 1
  python3 -c 'import json,sys; sys.exit(json.load(sys.stdin).get("devmode") is not True)' <<< "$genesis" ||
    fail "Wallet commands require an AlgoKit DevMode LocalNet"
}
wallet_goal() {
  compose exec -T "$ALGO_SERVICE" goal "$@" </dev/null
}
running_wallet_chain() {
  local names name route service running selected=''
  names=$(chain_names) || return 1
  while IFS= read -r -u 8 name; do
    [[ -n "$name" ]] || continue
    prepare_chain "$name" || return 1
    running=$(compose ps --status running --services) || return 1
    [[ -n "$running" ]] || continue
    route=$(service_for_kind algod) || { fail "Cannot locate algod for '$name'"; return 1; }
    service="${route%%$'\t'*}"
    grep -Fxq -- "$service" <<< "$running" || continue
    if [[ -n "$selected" ]]; then
      fail "Multiple LocalNets are running. Set one with 'whctl use algorand CHAIN' or specify the chain in this command."
      return 1
    fi
    selected="$name"
  done 8<<< "$names"
  [[ -n "$selected" ]] || { fail 'Start an AlgoKit LocalNet or specify a chain'; return 1; }
  say "$selected"
}
default_wallet_chain() {
  local chain
  if [[ ! -e "$ACTIVE_ALGORAND_FILE" ]]; then running_wallet_chain; return $?; fi
  chain=$(cat -- "$ACTIVE_ALGORAND_FILE") || return 1
  valid_name "$chain" || { fail "Invalid active chain. Set one with 'whctl use algorand CHAIN'."; return 1; }
  resolve_chain "$chain" || { fail "Select another chain with 'whctl use algorand CHAIN'."; return 1; }
  say "$chain"
}
use_algorand() {
  [[ $# -ge 1 && $# -le 2 && "$1" == algorand ]] ||
    { usage 'Usage: use algorand [CHAIN|--clear]'; return 2; }
  if [[ $# -eq 1 ]]; then default_wallet_chain; return $?; fi
  if [[ "$2" == --clear ]]; then
    rm -f -- "$ACTIVE_ALGORAND_FILE" || return 1
    info 'Cleared the active Algorand chain'
    return 0
  fi
  resolve_chain "$2" || return $?
  init_state || return 1
  local temp
  temp=$(mktemp "$STATE/.active-algorand-chain.XXXXXX") || return 1
  if ! printf '%s\n' "$2" > "$temp" || ! mv -fT -- "$temp" "$ACTIVE_ALGORAND_FILE"; then
    rm -f -- "$temp"
    fail 'Could not save the active Algorand chain'
    return 1
  fi
  info "Active Algorand chain: $2"
}
wallet_for_address() {
  local address="$1" listing displayed wallet accounts candidates
  listing=$(wallet_goal wallet list) || return 1
  while IFS= read -r -u 8 displayed; do
    [[ -n "$displayed" ]] || continue
    candidates=("$displayed")
    if [[ "$displayed" == *' (default)' ]]; then candidates+=("${displayed% (default)}"); fi
    for wallet in "${candidates[@]}"; do
      accounts=$(wallet_goal account list --wallet="$wallet" 2>/dev/null) || continue
      if awk -F '\t' -v address="$address" '$3 == address { found=1 } END { exit !found }' <<< "$accounts"; then
        say "$wallet"
        return 0
      fi
    done
  done 8< <(sed -nE 's/^Wallet:[[:blank:]](.*)$/\1/p' <<< "$listing")
  fail "Address '$address' was not found in an accessible wallet on '$CHAIN_NAME'."
}
wallet_key() {
  local chain='' wallet='' address="${!#}" syntax='Usage: wallet key [CHAIN [WALLET]] ADDRESS'
  [[ $# -ge 1 && $# -le 3 ]] && valid_algo_address "$address" ||
    { usage "$syntax"; return 2; }
  if (( $# == 1 )); then chain=$(default_wallet_chain) || return 1
  else chain="$1"; fi
  if (( $# == 3 )); then
    [[ -n "$2" ]] || { usage "$syntax"; return 2; }
    wallet="$2"
  fi
  prepare_wallet_chain "$chain" || return 1
  if [[ -z "$wallet" ]]; then wallet=$(wallet_for_address "$address") || return 1; fi
  wallet_goal account export --wallet="$wallet" --address="$address"
}
wallet_add_account() {
  local result address
  result=$(wallet_goal account new --wallet="$1") || return 1
  address=$(sed -nE 's/^Created new account with address ([A-Z2-7]{58})$/\1/p' <<< "$result")
  valid_algo_address "$address" || { fail "Could not read the new address. Run 'whctl wallet accounts $CHAIN_NAME $1'."; return 1; }
  say "$address"
}
wallet_create() {
  prepare_wallet_chain "$1" || return 1
  wallet_goal wallet new --unencrypted --no-display-seed "$2" >/dev/null || return 1
  wallet_add_account "$2" || {
    fail "Wallet '$2' was created. Check 'whctl wallet accounts $1 $2' and use 'wallet add-account' if it is empty."
    return 1
  }
}
wallet_balance() {
  local response
  response=$(compose exec -T "$ALGO_SERVICE" sh -c '
    token=$(cat "$ALGORAND_DATA/algod.token") || exit 1
    exec curl -fsS --max-time 5 -H "X-Algo-API-Token: $token" "$1"
  ' sh "$ALGO_URL/v2/accounts/$1" </dev/null) || return 1
  python3 -c '
import json, sys
account = json.load(sys.stdin)
print("{} microALGO".format(account["amount"]))
for asset in account.get("assets") or []:
    print("Asset {}: {} base units".format(asset["asset-id"], asset["amount"]))
' <<< "$response"
}
wallet_fund() {
  local accounts sender
  accounts=$(wallet_goal account list --wallet="$ALGO_FAUCET_WALLET") || return 1
  sender=$(awk -v amount="$2" 'length($2)==58 && $2 ~ /^[A-Z2-7]+$/ && $4 > amount {print $2; exit}' <<< "$accounts")
  [[ -n "$sender" ]] || { fail 'No funded account found in the LocalNet faucet wallet'; return 1; }
  wallet_goal clerk send --wallet="$ALGO_FAUCET_WALLET" --from="$sender" --to="$1" --amount="$2"
}
algo_output() {
  local human="$1"
  shift
  if (( ! human )); then "$@"; return $?; fi
  "$@" | python3 -c '
import re
import sys

def algo(amount):
    whole, fraction = divmod(int(amount), 1_000_000)
    decimal = f".{fraction:06d}".rstrip("0") if fraction else ""
    return f"{whole:,}{decimal} ALGO"

units = re.compile(r"\b([0-9]+)[ \t]+microalgos?\b", re.IGNORECASE)
fee = re.compile(r"(Fee set to |\(fee )([0-9]+)(?=[)\r\n]|$)")

def with_units(text):
    return units.sub(lambda match: algo(match[1]), text)

for line in sys.stdin:
    fields = line.split("\t")
    if line.startswith("[") and len(fields) >= 4:
        fields[3] = with_units(fields[3])
        line = "\t".join(fields)
    else:
        line = with_units(line)
    if line.startswith(("Sent ", "Issued transaction from account ")):
        line = fee.sub(lambda match: match[1] + algo(match[2]), line)
    sys.stdout.write(line)
'
}
wallet_rename() {
  prepare_wallet_chain "$1" || return 1
  wallet_goal wallet rename -- "$2" "$3"
}
wallet_dispatch() {
  local action="${1:-}" chain='' count syntax detail='' human=0
  if (( $# )); then shift; fi
  case "$action" in
    key) wallet_key "$@"; return $?;;
    list)
      count=0; syntax='wallet list [CHAIN]';;
    faucet)
      count=0; syntax='wallet faucet [CHAIN] [--info] [--human]';;
    create|add-account)
      count=1; syntax="wallet $action [CHAIN] WALLET";;
    rename)
      count=2; syntax='wallet rename [CHAIN] OLD_NAME NEW_NAME';;
    accounts)
      count=1; syntax='wallet accounts [CHAIN] WALLET [--human]';;
    faucet-key)
      count=1; syntax='wallet faucet-key [CHAIN] ADDRESS';;
    balance)
      count=1; syntax='wallet balance [CHAIN] ADDRESS [--human]';;
    fund)
      count=2; syntax='wallet fund [CHAIN] ADDRESS MICROALGOS [--human]';;
    *) usage 'Usage: wallet create|rename|list|accounts|add-account|key|balance|faucet|faucet-key|fund'; return 2;;
  esac
  while (( $# )); do
    case "$action:${!#}" in
      faucet:--info)
        [[ -z "$detail" ]] || { usage "Usage: $syntax"; return 2; }
        detail=--info;;
      accounts:--human|balance:--human|faucet:--human|fund:--human)
        (( ! human )) || { usage "Usage: $syntax"; return 2; }
        human=1;;
      *) break;;
    esac
    set -- "${@:1:$#-1}"
  done
  if (( $# == count + 1 )); then
    valid_name "$1" || { usage "Usage: $syntax"; return 2; }
    chain="$1"
    shift
  fi
  [[ $# -eq "$count" ]] || { usage "Usage: $syntax"; return 2; }
  case "$action" in
    create) valid_name "$1" || { usage "Usage: $syntax (lowercase names)"; return 2; };;
    rename)
      [[ -n "$1" ]] && valid_name "$2" || { usage "Usage: $syntax (lowercase new name)"; return 2; }
      [[ "$1" != "$ALGO_FAUCET_WALLET" && "$2" != "$ALGO_FAUCET_WALLET" ]] ||
        { usage "The LocalNet faucet wallet name is reserved: $ALGO_FAUCET_WALLET"; return 2; };;
    accounts|add-account) [[ -n "$1" ]] || { usage "Usage: $syntax"; return 2; };;
    faucet-key|balance) valid_algo_address "$1" || { usage "Usage: $syntax"; return 2; };;
    fund)
      valid_algo_address "$1" && valid_algo_amount "$2" && [[ "$2" != 0 ]] ||
        { usage "Usage: $syntax"; return 2; };;
  esac
  if [[ -z "$chain" ]]; then chain=$(default_wallet_chain) || return 1; fi
  case "$action" in
    create) with_chain_lock wallet_create "$chain" "$1"; return $?;;
    rename) with_chain_lock wallet_rename "$chain" "$1" "$2"; return $?;;
  esac
  prepare_wallet_chain "$chain" || return 1
  case "$action" in
    list) wallet_goal wallet list;;
    faucet) algo_output "$human" wallet_goal account list --wallet="$ALGO_FAUCET_WALLET" ${detail:+"$detail"};;
    faucet-key) wallet_goal account export --wallet="$ALGO_FAUCET_WALLET" --address="$1";;
    accounts) algo_output "$human" wallet_goal account list --wallet="$1";;
    add-account) wallet_add_account "$1";;
    balance) algo_output "$human" wallet_balance "$1";;
    fund) algo_output "$human" wallet_fund "$1" "$2";;
  esac
}
transfer_algorand() {
  local syntax='Usage: transfer FROM TO AMOUNT [--asset ID] [--chain CHAIN] [--human]'
  local legacy=0 human=0 chain='' wallet='' asset='' option command=(clerk send)
  if [[ "${1:-}" == algorand ]]; then legacy=1; shift; fi
  while (( $# )); do
    option="${!#}"
    if [[ "$option" == --human ]]; then
      (( ! human )) || { usage "$syntax"; return 2; }
      human=1
      set -- "${@:1:$#-1}"
      continue
    fi
    (( $# >= 2 )) || break
    case "${@: -2:1}" in
      --asset)
        [[ -z "$asset" && "$option" != 0 ]] && valid_algo_amount "$option" || { usage "$syntax"; return 2; }
        asset="$option"
        command=(asset send --assetid="$asset");;
      --chain)
        [[ -z "$chain" ]] && valid_name "$option" || { usage "$syntax"; return 2; }
        chain="$option";;
      *) break;;
    esac
    set -- "${@:1:$#-2}"
  done
  # Older forms accepted a positional wallet, optionally preceded by a chain.
  if (( legacy && $# == 5 )); then
    [[ -z "$chain" ]] && valid_name "$1" || { usage "$syntax"; return 2; }
    chain="$1"; shift
  fi
  if (( legacy && $# == 4 )); then
    [[ -n "$1" ]] || { usage "$syntax"; return 2; }
    wallet="$1"; shift
  fi
  [[ $# -eq 3 ]] && valid_algo_address "$1" && valid_algo_address "$2" && valid_algo_amount "$3" ||
    { usage "$syntax"; return 2; }
  if [[ -z "$chain" ]]; then chain=$(default_wallet_chain) || return 1; fi
  prepare_wallet_chain "$chain" || return 1
  if [[ -z "$wallet" ]]; then wallet=$(wallet_for_address "$1") || return 1; fi
  algo_output "$human" wallet_goal "${command[@]}" --wallet="$wallet" --from="$1" --to="$2" --amount="$3"
}

chain_health_one() {
  local name="$1" strict="${2:-0}" state ep
  prepare_chain "$name" && check_identity || return 1
  state=$(chain_state) || return 1
  if [[ "$state" == stopped || "$state" == not-created ]]; then
    if (( strict )); then fail "AlgoKit $name: $state"; return 1; fi
    warn "AlgoKit $name: $state (skipped)"
    return 0
  fi
  [[ "$state" == running ]] || { fail "AlgoKit $name: $state"; return 1; }
  ep=$(endpoint algod) || { fail "AlgoKit $name: algod Host endpoint not found"; return 1; }
  if ! chain_rpc algod "$ep" /health -fsS --connect-timeout 2 --max-time 6 >/dev/null 2>&1; then
    fail "AlgoKit $name: algod /health failed at $ep"; return 1
  fi
  if ! run_chain_goal status >/dev/null 2>&1; then
    fail "AlgoKit $name: goal node status failed"; return 1
  fi
  local kmd_ep indexer_ep
  kmd_ep=$(endpoint kmd) || { fail "AlgoKit $name: KMD endpoint missing"; return 1; }
  if ! chain_rpc kmd "$kmd_ep" "/v1/wallets" -fsS --connect-timeout 2 --max-time 6 \
      -H 'X-KMD-API-Token: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' >/dev/null 2>&1; then
    fail "AlgoKit $name: KMD RPC failed at $kmd_ep"; return 1
  fi
  indexer_ep=$(endpoint indexer) || { fail "AlgoKit $name: Indexer endpoint missing"; return 1; }
  if ! chain_rpc indexer "$indexer_ep" /health -fsS --connect-timeout 2 --max-time 6 >/dev/null 2>&1; then
    fail "AlgoKit $name: Indexer /health failed at $indexer_ep"; return 1
  fi
  info "AlgoKit $name: healthy (algod, KMD, indexer and goal)"
}
chain_health() {
  local selector="${1:---all}" name bad=0 count=0 strict="${2:-0}"
  if [[ "$selector" == --all ]]; then
    while IFS= read -r -u 8 name; do
      [[ -n "$name" ]] || continue
      ((count+=1))
      # Compose exec can consume stdin even with -T. Reserve the loop input
      # for discovery so a probe cannot swallow the remaining chain names.
      chain_health_one "$name" "$strict" </dev/null || bad=1
    done 8< <(chain_names)
    (( count )) || warn 'No AlgoKit LocalNet chains discovered.'
    (( bad == 0 ))
  else chain_health_one "$selector" 1; fi
}
chain_wait() {
  local name="${1:-}" limit="${2-180}" deadline remaining output last_error=''
  [[ $# -ge 1 && $# -le 2 && "$limit" =~ ^[1-9][0-9]{0,3}$ ]] ||
    { usage 'Usage: wait algorand NAME [SECONDS] (1–9999 seconds)'; return 2; }
  need timeout || return 1
  prepare_chain "$name" || return $?
  check_identity || return $?
  deadline=$((SECONDS + limit))
  info "Waiting up to ${limit}s for AlgoKit '$name' RPCs"
  while (( (remaining = deadline - SECONDS) > 0 )); do
    # timeout runs the probe in another process group. Compose exec can
    # otherwise block on terminal input even with -T.
    if output=$(timeout --kill-after=2 "$remaining" bash "${BASH_SOURCE[0]}" chain health "$name" </dev/null 2>&1); then
      say "$output"
      return 0
    elif [[ $? == 124 ]]; then
      warn "Health probe for '$name' exceeded the remaining wait time."
      break
    fi
    [[ -z "$output" ]] || last_error="$output"
    remaining=$((deadline - SECONDS))
    if (( remaining > 1 )); then sleep 2
    elif (( remaining == 1 )); then sleep 1; fi
  done
  [[ -z "$last_error" ]] || say "$last_error" >&2
  fail "Timed out waiting for '$name'. Inspect it with 'whctl status algorand $name' or 'whctl logs $name'."
  return 124
}
chain_genesis() {
  local name ep hash output bad=0 count=0
  declare -A seen=()
  say '=== Wormhole / AlgoKit genesis hashes ==='
  if cluster_running && exists 'pod/algorand-0'; then
    output=$(ns exec pod/algorand-0 -c algorand-algod -- goal node status 2>/dev/null) || output=''
    hash=$(printf '%s\n' "$output" | sed -nE 's/^[[:space:]]*Genesis hash:[[:space:]]*([^[:space:]]+).*/\1/p' | head -1)
    if [[ -n "$hash" ]]; then
      printf '%-20s %s\n' wormhole-upstream "$hash"
      seen["$hash"]=wormhole-upstream; ((count+=1))
    else
      warn 'Wormhole upstream genesis hash unavailable from goal status'
    fi
  fi
  while IFS= read -r -u 8 name; do
    [[ -n "$name" ]] || continue
    if ! prepare_chain "$name" || ! check_identity; then bad=1; continue; fi
    ep=$(endpoint algod 2>/dev/null) || continue
    output=$(chain_rpc algod "$ep" "/versions" -fsS --connect-timeout 2 --max-time 6 \
      -H 'X-Algo-API-Token: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' 2>/dev/null) || { warn "$name: /versions unavailable"; bad=1; continue; }
    hash=$(printf '%s' "$output" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("genesis_hash_b64", ""))' 2>/dev/null) || hash=''
    [[ -n "$hash" ]] || { warn "$name: genesis hash unavailable"; bad=1; continue; }
    printf '%-20s %s\n' "$name" "$hash"
    if [[ -n "${seen[$hash]:-}" ]]; then warn "DUPLICATE genesis: $name and ${seen[$hash]}"; bad=1; fi
    seen["$hash"]="$name"; ((count+=1))
  done 8< <(chain_names)
  (( count >= 2 )) || warn 'Fewer than two running AlgoKit chains with readable genesis hashes.'
  (( bad == 0 ))
}

chain_logs() {
  local name="${1:-}" lines="${2:-100}"
  [[ $# -ge 1 && $# -le 2 && "$lines" =~ ^[0-9]{1,6}$ ]] || { usage 'Usage: chain logs NAME [LINES]'; return 2; }
  prepare_chain "$name" && check_identity || return 1
  compose logs --tail="$lines"
}

# These opt-in smoke tests submit transactions to local devnets.
chain_smoke() {
  [[ $# -eq 1 ]] || { usage 'Usage: smoke algorand NAME'; return 2; }
  prepare_chain "$1" && check_identity && need timeout || return 1
  local ep genesis route service accounts account receipt txid response
  ep=$(endpoint algod) || { fail "Algod endpoint unavailable for '$1'"; return 1; }
  genesis=$(chain_rpc algod "$ep" /genesis -fsS --max-time 5) || return 1
  python3 -c 'import json,sys; sys.exit(json.load(sys.stdin).get("devmode") is not True)' <<< "$genesis" ||
    { fail 'Algorand smoke test requires a DevMode network'; return 1; }
  route=$(service_for_kind algod) || return 1
  service="${route%%$'\t'*}"
  accounts=$(compose exec -T "$service" goal account list </dev/null) || return 1
  account=$(awk 'length($2) == 58 && $2 ~ /^[A-Z2-7]+$/ && $4 > 100000 {print $2; exit}' <<< "$accounts")
  [[ -n "$account" ]] || { fail 'No funded development wallet account found'; return 1; }
  info "Submitting a 1 microALGO self-payment on '$1'"
  receipt=$(timeout 30 docker compose --project-directory "$CHAIN_DIR" -f "$CHAIN_FILE" -p "$CHAIN_PROJECT" \
    exec -T "$service" goal clerk send -f "$account" -t "$account" -a 1 -n "whctl smoke $(date +%s%N)" </dev/null) || return 1
  txid=$(sed -nE 's/^Transaction ([A-Z2-7]{52}) committed in round [0-9]+$/\1/p' <<< "$receipt")
  [[ -n "$txid" ]] || { fail "Could not read transaction ID from goal output: $receipt"; return 1; }
  response=$(chain_rpc algod "$ep" "/v2/transactions/pending/$txid" -fsS --max-time 5 \
    -H 'X-Algo-API-Token: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa') || return 1
  python3 -c '
import json, sys
tx = json.load(sys.stdin)
round_number = tx.get("confirmed-round", 0)
if round_number <= 0:
    sys.exit("Payment was not confirmed")
print(f"[INFO] Algorand payment {sys.argv[1]} confirmed in round {round_number}")
' "$txid" <<< "$response"
}

wormhole_smoke() {
  [[ $# -eq 0 ]] || { usage 'Usage: smoke wormhole'; return 2; }
  require_cluster && sts_ready eth-devnet && sts_ready guardian || return 1
  ns exec -i eth-devnet-0 -c anvil -- node - <<'JS'
const { randomBytes } = require('node:crypto');
const core = '0xC89Ce4735882C9F0f0FE26686c53074E09B0D550';
const word = n => BigInt(n).toString(16).padStart(64, '0');
const hex = text => '0x' + Buffer.from(text).toString('hex');
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

async function rpc(method, ...params) {
  const response = await fetch('http://127.0.0.1:8545', {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
    signal: AbortSignal.timeout(5000),
  });
  const { result, error } = await response.json();
  if (error) throw new Error(method + ': ' + error.message);
  return result;
}

async function poll(description, check) {
  const end = Date.now() + 30_000;
  do {
    const result = await check();
    if (result) return result;
    await sleep(1000);
  } while (Date.now() < end);
  throw new Error('Timed out waiting for ' + description);
}

async function main() {
  if (BigInt(await rpc('eth_chainId')) !== 1337n || await rpc('eth_getCode', core, 'latest') === '0x')
    throw new Error('Expected the Wormhole Core contract on the local EVM devnet (chain 1337)');

  const [from] = await rpc('eth_accounts');
  if (!from) throw new Error('No unlocked EVM development account');
  const payload = randomBytes(16).toString('hex');
  const selector = (await rpc('web3_sha3', hex('publishMessage(uint32,bytes,uint8)'))).slice(0, 10);
  const feeSelector = (await rpc('web3_sha3', hex('messageFee()'))).slice(0, 10);
  const value = '0x' + BigInt(await rpc('eth_call', { to: core, data: feeSelector }, 'latest')).toString(16);
  const data = selector + word(0) + word(96) + word(200) + word(16) + payload.padEnd(64, '0');
  console.log('[INFO] Publishing a Wormhole Core test message on the EVM devnet');
  const tx = await rpc('eth_sendTransaction', { from, to: core, data, value });
  const receipt = await poll('EVM receipt ' + tx, () => rpc('eth_getTransactionReceipt', tx));
  if (receipt.status !== '0x1') throw new Error('Wormhole publish reverted: ' + tx);
  const topic = await rpc('web3_sha3', hex('LogMessagePublished(address,uint64,uint32,bytes,uint8)'));
  const event = receipt.logs.find(log => log.address.toLowerCase() === core.toLowerCase() && log.topics[0] === topic);
  if (!event) throw new Error('Wormhole publication event missing: ' + tx);
  const id = '2/' + event.topics[1].slice(2) + '/' + BigInt(event.data.slice(0, 66));
  const vaa = await poll('Guardian VAA ' + id, async () => {
    const response = await fetch('http://guardian:7071/v1/signed_vaa/' + id, { signal: AbortSignal.timeout(5000) });
    if (response.status === 404) return null;
    if (!response.ok) throw new Error('Guardian API returned HTTP ' + response.status);
    return Buffer.from((await response.json()).vaaBytes, 'base64').toString('hex');
  });
  if (!vaa.endsWith(payload)) throw new Error('VAA payload differs from the published message');
  const verify = (await rpc('web3_sha3', hex('parseAndVerifyVM(bytes)'))).slice(0, 10);
  const calldata = verify + word(32) + word(vaa.length / 2) + vaa.padEnd(Math.ceil(vaa.length / 64) * 64, '0');
  const verified = await rpc('eth_call', { to: core, data: calldata }, 'latest');
  if (BigInt('0x' + verified.slice(66, 130)) !== 1n) throw new Error('Core contract rejected the signed VAA');
  console.log('[INFO] Wormhole publication ' + tx + ' produced a verified Guardian VAA: ' + id);
}

main().catch(error => { console.error('[ERROR] ' + error.message); process.exitCode = 1; });
JS
}

# --- Wormhole and Tilt lifecycle ---
cluster_start() {
  need minikube || return 1
  if cluster_running; then info "Minikube '$PROFILE' already running"; return 0; fi
  need docker || return 1
  docker info >/dev/null 2>&1 || { fail 'Docker daemon unavailable'; return 1; }
  local node_ip network_args=()
  if [[ -n "$SHARED_NETWORK" ]] && ! docker inspect --type container "$PROFILE" >/dev/null 2>&1; then
    # If chains were started first, let Minikube join their existing bridge.
    if [[ "$SHARED_NETWORK" != "$PROFILE" ]]; then ensure_shared_network || return 1; fi
    if docker network inspect "$SHARED_NETWORK" >/dev/null 2>&1; then
      need python3 || return 1
      node_ip=$(free_minikube_ip) || return 1
      network_args=(--network "$SHARED_NETWORK" --static-ip "$node_ip")
    fi
  fi
  minikube start -p "$PROFILE" --driver=docker --cpus="$CPUS" --memory="$MEMORY" --disk-size="$DISK" "${network_args[@]}"
}
check_tilt_context() {
  local ctx
  need kubectl || return 1
  ctx=$(kubectl config current-context) || {
    fail "Set the kubectl context for Tilt with 'kubectl config use-context $PROFILE'."
    return 1
  }
  [[ "$ctx" == "$PROFILE" ]] || fail "Tilt requires kubectl context '$PROFILE'. Current context is '$ctx'. Run 'kubectl config use-context $PROFILE'."
}
require_tilt_devnet() {
  [[ -f "$REPO/Tiltfile" ]] || {
    fail "Wormhole Tiltfile not found at '$REPO/Tiltfile'. Set WHCTL_REPO to the path of your Wormhole checkout."
    return 1
  }
  require_cluster && need tilt && check_tilt_context
}
ensure_tilt_registry() {
  local runtime host current discovery
  runtime=$(k get node "$PROFILE" -o 'jsonpath={.status.nodeInfo.containerRuntimeVersion}') || return 1
  [[ "$runtime" == containerd://* ]] || return 0
  # The Docker driver publishes Minikube's node port for the registry addon.
  host=$(docker port "$PROFILE" 5000/tcp 2>/dev/null) || return 0
  [[ "$host" =~ ^127\.0\.0\.1:[1-9][0-9]{0,4}$ ]] || return 0
  current=$(k -n kube-public get configmap local-registry-hosting --ignore-not-found \
    -o 'jsonpath={.metadata.labels.whctl-managed}{"|"}{.data.localRegistryHosting\.v1}') || return 1
  if [[ -n "$current" && "$current" != true\|* ]]; then return 0; fi

  need curl || return 1
  if ! local_curl -fsS --max-time 2 "http://$host/v2/" >/dev/null 2>&1; then
    info "Enabling the Minikube registry for Tilt"
    minikube -p "$PROFILE" addons enable registry || return 1
    k -n kube-system rollout status daemonset/registry-proxy --timeout=90s || return 1
    local_curl -fsS --retry 5 --retry-connrefused --max-time 3 "http://$host/v2/" >/dev/null ||
      fail "Minikube registry did not respond at $host" || return 1
  fi

  printf -v discovery 'host: "%s"\nhostFromContainerRuntime: "127.0.0.1:5000"' "$host"
  if [[ "$current" != "true|$discovery" ]]; then
    k -n kube-public apply -f - <<EOF || return 1
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-registry-hosting
  labels:
    whctl-managed: "true"
data:
  localRegistryHosting.v1: |-
    host: "$host"
    hostFromContainerRuntime: "127.0.0.1:5000"
EOF
  fi
  info "Tilt will push images to the Minikube registry at $host"
}
proc_start() {
  local pid="$1" stat
  [[ "$pid" =~ ^[0-9]+$ && -r "/proc/$pid/stat" ]] || return 1
  stat=$(cat "/proc/$pid/stat") || return 1
  stat="${stat##*) }"
  local -a fields
  read -r -a fields <<< "$stat"
  printf '%s\n' "${fields[19]:-}"
}
tilt_owned_pid() {
  local pid start current args
  [[ -f "$STATE/tilt.pid" ]] || return 1
  IFS=$'\t' read -r pid start < "$STATE/tilt.pid" || return 1
  [[ "$pid" =~ ^[0-9]+$ && -n "$start" ]] || return 1
  current=$(proc_start "$pid") || return 1
  [[ "$current" == "$start" ]] || return 1
  args=$(ps -p "$pid" -o args= 2>/dev/null) || return 1
  [[ "$args" == *'tilt up'* ]] || return 1
  printf '%s\n' "$pid"
}
external_tilt_detected() {
  # A manual Tilt instance must never be silently adopted or killed.
  if have ss && ss -ltn 2>/dev/null | grep -Eq '(^|[[:space:]])(127\.0\.0\.1:|\*:|0\.0\.0\.0:)10350[[:space:]]'; then return 0; fi
  if have pgrep && pgrep -af '(^|/|[[:space:]])tilt up' >/dev/null 2>&1; then return 0; fi
  return 1
}
stop_owned_tilt() {
  local pid i
  pid=$(tilt_owned_pid || true)
  if [[ -n "$pid" ]]; then
    info "Stopping whctl-managed Tilt PID $pid (NOT tilt down)"
    if ! kill "$pid" 2>/dev/null && tilt_owned_pid >/dev/null; then
      fail "Could not stop Tilt PID $pid"; return 1
    fi
    for ((i=0;i<30;i++)); do
      tilt_owned_pid >/dev/null || break
      sleep 1
    done
    if tilt_owned_pid >/dev/null; then
      fail "Tilt PID $pid is still running"; return 1
    fi
  fi
  rm -f -- "$STATE/tilt.pid"
}
devnet_up() {
  local foreground=0 pid start arg
  local args=(--algorand --num=1)
  if [[ "${1:-}" == --foreground ]]; then foreground=1; shift; fi
  if [[ "${1:-}" == -- ]]; then
    shift
    (( $# )) || { usage 'Missing Tilt arguments after --'; return 2; }
    for arg in "$@"; do
      case "$arg" in
        --namespace|--namespace=*|-namespace|-namespace=*|--)
          usage 'Set WHCTL_NAMESPACE instead of overriding the Tilt namespace'; return 2;;
      esac
    done
    args=("$@")
  elif (( $# )); then usage 'Usage: devnet-up [--foreground] [-- TILT_ARGS...]'; return 2; fi
  args+=("--namespace=$NAMESPACE")
  require_tilt_devnet || return 1
  share_wormhole_node || return 1
  pid=$(tilt_owned_pid || true)
  [[ -z "$pid" ]] || { info "whctl-managed Tilt already running (PID $pid)"; return 0; }
  if external_tilt_detected; then
    warn 'Another Tilt instance appears active; not starting a second instance.'
    warn 'Use its existing Tilt UI or stop that instance manually.'
    return 3
  fi
  ensure_tilt_registry || return 1
  if (( foreground )); then
    cd -- "$REPO" || return 1
    exec tilt up -- "${args[@]}"
  fi
  init_state || return 1
  (
    cd -- "$REPO" || exit 1
    # The background process must release the chain lock inherited during reset all.
    nohup tilt up -- "${args[@]}" > "$STATE/tilt.log" 2>&1 < /dev/null 9>&- &
    pid=$!
    start=$(proc_start "$pid") || start=''
    [[ -n "$start" ]] || exit 1
    printf '%s\t%s\n' "$pid" "$start" > "$STATE/tilt.pid"
  ) || return 1
  sleep 2
  pid=$(tilt_owned_pid || true)
  [[ -n "$pid" ]] || { tail -15 "$STATE/tilt.log" >&2 || true; fail 'Tilt exited immediately'; return 1; }
  info "Tilt started in background (PID $pid; log=$STATE/tilt.log)"
}
devnet_stop() {
  [[ $# -eq 0 ]] || { usage 'Usage: devnet-stop'; return 2; }
  init_state || return 1
  if [[ -n "$(tilt_owned_pid || true)" ]]; then stop_owned_tilt
  else warn 'No whctl-owned Tilt process; external Tilt is not touched.'; fi
}
devnet_down() {
  confirm_action "Tilt down can remove Kubernetes resources from profile '$PROFILE' in namespace '$NAMESPACE' for the checkout '$REPO'." "$@" || return $?
  require_tilt_devnet || return 1
  stop_owned_tilt || return 1
  if external_tilt_detected; then fail 'External Tilt is active; stop it before running devnet-down'; return 1; fi
  ( cd -- "$REPO" && tilt down -- "--namespace=$NAMESPACE" )
}
start_wormhole() {
  local guardian
  cluster_start || return 1
  guardian=$(ns get statefulset/guardian --ignore-not-found -o name) || return 1
  if [[ -n "$guardian" ]]; then
    share_wormhole_node || return 1
    info 'Existing Wormhole deployment preserved; no Tilt reconciliation.'
  elif [[ -f "$REPO/Tiltfile" ]] && have tilt; then devnet_up || return 1
  else
    share_wormhole_node || return 1
    warn 'Minikube started, Wormhole not deployed; run devnet-up when ready.'
  fi
}
stop_wormhole() {
  need minikube || return 1
  stop_owned_tilt || return 1
  if cluster_running; then
    if external_tilt_detected; then warn 'External Tilt may still be running; stop it manually if necessary.'; fi
    info 'Stopping Minikube without deleting profile or PVCs.'
    minikube -p "$PROFILE" stop
  else info 'Minikube already stopped.'; fi
}
lifecycle_step() {
  case "$1:$2" in
    start:wormhole) start_wormhole;;
    stop:wormhole) stop_wormhole;;
    *:algorand) chain_each "$1" --all;;
    start:all) start_wormhole && chain_each start --all;;
    stop:all) chain_each stop --all && stop_wormhole;;
  esac
}
lifecycle() {
  local action="$1" scope
  shift
  scope="${1-wormhole}"
  [[ "$scope" != --all ]] || scope=all
  if [[ "$scope" == algorand && $# -ge 2 ]] && valid_name "$2"; then
    chain_dispatch "$action" "${@:2}"
    return $?
  fi
  [[ $# -le 1 && ( "$scope" == wormhole || "$scope" == algorand || "$scope" == all ) ]] ||
    { usage "Usage: $action [wormhole|algorand [NAME]|all]"; return 2; }
  if [[ "$action" == restart ]]; then
    lifecycle_step stop "$scope" && lifecycle_step start "$scope"
  else
    lifecycle_step "$action" "$scope"
  fi
}

wormhole_destroy() {
  local action="$1"
  need minikube || return 1
  if [[ "$action" == reset ]]; then
    need tilt && need kubectl && need docker && [[ -f "$REPO/Tiltfile" ]] || { fail 'Reset requires Tilt, kubectl, Docker and the Wormhole Tiltfile'; return 1; }
    docker info >/dev/null 2>&1 || { fail 'Docker daemon unavailable'; return 1; }
  fi
  stop_owned_tilt || return 1
  if external_tilt_detected; then fail 'Tilt still active; stop it manually before destructive operations'; return 1; fi
  warn "Deleting entire Minikube profile '$PROFILE' and its local Kubernetes data"
  minikube delete -p "$PROFILE" || return 1
  rm -f -- "$STATE/tilt.pid" "$STATE/tilt.log" || return 1
  if [[ "$action" == reset ]]; then
    cluster_start && devnet_up || return 1
  fi
}

remove_unused_networks() {
  local shared minikube id network name attached
  shared=$(docker network ls --no-trunc --filter "label=io.whctl.profile=$PROFILE" --format '{{.ID}}') || return 1
  minikube=$(docker network ls --no-trunc --filter 'label=created_by.minikube.sigs.k8s.io=true' \
    --filter "label=name.minikube.sigs.k8s.io=$PROFILE" --format '{{.ID}}') || return 1
  while IFS= read -r -u 8 id; do
    [[ -n "$id" ]] || continue
    network=$(docker network inspect --format '{{.Name}} {{len .Containers}}' "$id") || return 1
    read -r name attached <<< "$network"
    [[ -n "$name" && "$attached" =~ ^[0-9]+$ ]] || return 1
    if (( attached )); then
      warn "Keeping Docker network '$name' with $attached attached container(s). Run 'whctl remove all' again after they leave."
      continue
    fi
    docker network rm "$id" >/dev/null || return 1
    info "Removed Docker network '$name'"
  done 8< <(printf '%s\n' "$shared" "$minikube" | LC_ALL=C sort -u)
}
remove_all_devnets() {
  need docker && need minikube || return 1
  docker info >/dev/null 2>&1 || { fail 'Docker daemon unavailable'; return 1; }
  chain_destroy_many delete --all 1 || return 1
  remove_unused_networks
}

# --- Wormhole readiness and RPC probes ---
# --- Readiness + active RPC probes; no persistent port-forward command. ---
sts_ready() {
  local name="$1" result replicas ready
  result=$(ns get "statefulset/$name" --ignore-not-found \
    -o 'jsonpath={.spec.replicas}{"|"}{.status.readyReplicas}') || return 1
  [[ -n "$result" ]] || { warn "Wormhole $name: not deployed"; return 2; }
  IFS='|' read -r replicas ready <<< "$result"
  [[ -n "$replicas" ]] || replicas=1
  [[ -n "$ready" ]] || ready=0
  if [[ "$replicas" == 0 ]]; then warn "Wormhole $name: stopped"; return 2; fi
  [[ "$ready" == "$replicas" ]] || { fail "Wormhole $name: $ready/$replicas ready"; return 1; }
  info "Wormhole $name: $ready/$replicas ready"
}
probe_k8s_rpc() (
  local svc="$1" remote="$2" kind="$3" log pid port='' i response
  need curl || exit 1
  log=$(mktemp) || exit 1
  pid=''
  trap 'if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi; rm -f -- "$log"' EXIT
  if have kubectl; then
    kubectl --context="$PROFILE" -n "$NAMESPACE" port-forward --address 127.0.0.1 "svc/$svc" ":$remote" > "$log" 2>&1 &
  else
    minikube -p "$PROFILE" kubectl -- -n "$NAMESPACE" port-forward --address 127.0.0.1 "svc/$svc" ":$remote" > "$log" 2>&1 &
  fi
  pid=$!
  for ((i=0;i<60;i++)); do
    port=$(sed -n 's/.*Forwarding from 127\.0\.0\.1:\([0-9][0-9]*\) ->.*/\1/p' "$log" | head -1)
    [[ -z "$port" ]] || break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.15
  done
  [[ -n "$port" ]] || { warn "Wormhole $svc:$remote port-forward probe unavailable"; cat -- "$log" >&2; exit 1; }
  if [[ "$kind" == eth ]]; then
    response=$(local_curl -fsS --connect-timeout 2 --max-time 6 -H 'Content-Type: application/json' \
      -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' \
      "http://127.0.0.1:$port" 2>/dev/null) || exit 1
    python3 -c '
import json, re, sys
try:
    response = json.load(sys.stdin)
    valid = (response.get("jsonrpc") == "2.0" and response.get("id") == 1
             and "error" not in response and re.fullmatch(r"0x[0-9a-fA-F]+", response.get("result", "")))
except (ValueError, TypeError, AttributeError):
    valid = False
sys.exit(0 if valid else 1)
' <<< "$response" || { fail "Wormhole $svc:$remote returned an invalid block number response"; exit 1; }
  else
    local_curl -fsS --connect-timeout 2 --max-time 6 "http://127.0.0.1:$port/health" >/dev/null || exit 1
  fi
  info "Wormhole $svc:$remote RPC OK"
)

# --- Status, health, and diagnostics ---
wormhole_health() {
  local required="$1" name bad=0
  say '=== Wormhole / Minikube ==='
  if cluster_running; then
    for name in algorand eth-devnet guardian spy; do
      sts_ready "$name" || { bad=1; continue; }
      case "$name" in
        algorand) probe_k8s_rpc "$name" 4001 algo || bad=1;;
        eth-devnet) probe_k8s_rpc "$name" 8545 eth || bad=1;;
      esac
    done
  else
    if (( required )); then fail "Minikube profile '$PROFILE' is unavailable"; return 1; fi
    if [[ ${WHCTL_CONTAINER:-} == 1 ]]; then warn 'Wormhole unavailable in Docker manager (skipped)'
    else warn 'Wormhole Minikube stopped (skipped)'; fi
  fi
  return "$bad"
}
health() {
  local scope=all name='' strict=0 wormhole_required=0 bad=0
  case "${1:-}" in
    wormhole|algorand) scope="$1"; shift;;
    all) strict=1; shift;; # Keep the historical strict behavior of health all.
  esac
  if [[ "$scope" == algorand && $# -gt 0 ]] && valid_name "$1"; then name="$1"; shift; fi
  if [[ $# -eq 1 && "$1" == --strict ]]; then strict=1
  elif (( $# )); then usage 'Usage: health [wormhole|algorand [NAME]] [--strict]'; return 2; fi
  if [[ -n "$name" ]]; then chain_health "$name"; return $?; fi
  if [[ "$scope" != algorand ]]; then
    if [[ "$scope" == wormhole ]] || (( strict )); then wormhole_required=1; fi
    wormhole_health "$wormhole_required" || bad=1
  fi
  if [[ "$scope" != wormhole ]]; then
    say '=== AlgoKit LocalNet ==='
    chain_health --all "$strict" || bad=1
  fi
  if [[ "$scope" != algorand ]]; then warn 'Health checks do not verify cross-chain VAA/Token Bridge transfers.'; fi
  (( bad == 0 )) && info 'All running, discoverable components passed health checks.'
  (( bad == 0 ))
}
network() {
  say '=== Minikube ==='
  if cluster_running; then
    minikube -p "$PROFILE" ip 2>/dev/null || true
    ns get services -o wide || return 1
  elif [[ ${WHCTL_CONTAINER:-} == 1 ]]; then warn 'Minikube unavailable in Docker manager'
  else warn 'Minikube stopped'; fi
  say '=== AlgoKit localhost endpoints ==='
  local result=0
  ports || result=$?
  warn 'Docker Host loopback is not automatically reachable from other containers.'
  return "$result"
}
wormhole_status() {
  local output
  say '=== Wormhole Minikube ==='
  if have minikube && output=$(minikube -p "$PROFILE" status 2>/dev/null); then
    say "$output"
    ns get statefulsets,pods,services -o wide
  elif [[ ${WHCTL_CONTAINER:-} == 1 ]]; then warn 'Minikube unavailable in Docker manager'
  else warn 'Minikube stopped'; fi
}
status() {
  local scope="${1-all}" bad=0
  if [[ "$scope" == algorand && $# -eq 2 ]] && valid_name "$2"; then
    chain_status "$2"
    return $?
  fi
  [[ $# -le 1 && ( "$scope" == wormhole || "$scope" == algorand || "$scope" == all ) ]] ||
    { usage 'Usage: status [wormhole|algorand [NAME]|all]'; return 2; }
  if [[ "$scope" != algorand ]]; then wormhole_status || bad=1; fi
  if [[ "$scope" != wormhole ]]; then
    say '=== AlgoKit LocalNet ==='
    chain_list || bad=1
  fi
  return "$bad"
}
dashboard() {
  [[ $# -eq 0 ]] || { usage 'Usage: dashboard'; return 2; }
  say '============================================================'
  say " whctl $VERSION | $(date '+%Y-%m-%d %H:%M:%S %Z')"
  say '============================================================'
  if have df; then
    if [[ ${WHCTL_CONTAINER:-} == 1 ]]; then say '=== Manager disk ==='
    else say '=== Host disk ==='; fi
    df -h / | tail -1
  fi
  say '=== Wormhole workloads ==='
  if cluster_running; then
    ns get statefulsets -o custom-columns='NAME:.metadata.name,DESIRED:.spec.replicas,READY:.status.readyReplicas' || true
    say '=== Wormhole Pods ==='
    ns get pods -o wide || true
  elif [[ ${WHCTL_CONTAINER:-} == 1 ]]; then warn 'Minikube unavailable in Docker manager'
  else warn 'Minikube stopped'; fi
  say '=== AlgoKit LocalNets ==='
  chain_list
  say '=== AlgoKit Host Ports ==='
  ports
  say '=== Docker disk ==='
  if have docker && docker info >/dev/null 2>&1; then docker system df || true; fi
  warn 'Dashboard is a snapshot; use whctl health for active RPC checks.'
}
doctor() {
  local cmd py bad=0
  local -a commands=(bash git docker algokit curl python3 flock)
  if [[ ${WHCTL_CONTAINER:-} == 1 ]]; then
    info 'Docker manager: use native whctl for Wormhole and Minikube.'
    if py=$(algokit_python); then
      "$py" -c 'from importlib.metadata import version; print("AlgoKit version:", version("algokit"))' || bad=1
    else
      bad=1
    fi
  else
    commands+=(minikube kubectl tilt)
  fi
  say "whctl $VERSION | Profile=$PROFILE | Namespace=$NAMESPACE"
  say "Wormhole repo: $REPO"
  say "AlgoKit configs: $ALGOKIT_HOME"
  for cmd in "${commands[@]}"; do
    if have "$cmd"; then printf 'OK      %-10s %s\n' "$cmd" "$(command -v "$cmd")"
    else printf 'MISSING %-10s\n' "$cmd"; case "$cmd" in docker|minikube|python3|curl) bad=1;; esac; fi
  done
  if have docker; then
    docker info >/dev/null 2>&1 && info 'Docker daemon reachable' || { warn 'Docker daemon unavailable'; bad=1; }
    docker compose version 2>/dev/null || { warn 'Docker Compose v2 missing'; bad=1; }
  fi
  if [[ ${WHCTL_CONTAINER:-} != 1 ]]; then
    [[ -f "$REPO/Tiltfile" ]] && info 'Wormhole Tiltfile found' || warn 'Wormhole Tiltfile not found'
    cluster_running && info 'Minikube running' || warn 'Minikube stopped'
  fi
  [[ -d "$ALGOKIT_HOME" ]] && info 'AlgoKit config directory found' || warn 'No AlgoKit LocalNet configs found'
  df -h / 2>/dev/null | tail -1 || true
  (( bad == 0 ))
}
logs() {
  local name="${1:-}" lines="${2:-100}"
  [[ $# -ge 1 && $# -le 2 && "$lines" =~ ^[0-9]{1,6}$ ]] || { usage 'Usage: logs NAME [LINES]'; return 2; }
  case "$name" in
    algorand|guardian|spy|eth-devnet)
      require_cluster && ns logs "statefulset/$name" --all-containers=true --tail="$lines" --prefix=true;;
    *) chain_logs "$name" "$lines";;
  esac
}
describe() {
  [[ $# -eq 1 ]] || { usage 'Usage: describe NAME'; return 2; }
  case "$1" in
    algorand|guardian|spy|eth-devnet)
      require_cluster || return 1
      ns describe "statefulset/$1" || return 1
      ns describe "pod/$1-0" 2>/dev/null || true;;
    *) chain_status "$1";;
  esac
}
diagnostics() {
  [[ $# -le 1 ]] || { usage 'Usage: diagnostics [DIRECTORY]'; return 2; }
  local dir="${1:-$STATE/diagnostics-$(date +%Y%m%d-%H%M%S)}"
  mkdir -p -- "$(dirname -- "$dir")" || return 1
  mkdir -m 700 -- "$dir" || { fail "Choose a new directory for diagnostics. Could not create '$dir'."; return 1; }
  df -h / > "$dir/disk.txt" 2>&1 || true
  docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' > "$dir/docker.txt" 2>&1 || true
  chain_list > "$dir/algokit.txt" 2>&1 || true
  if cluster_running; then
    ns get statefulsets,pods,services,pvc -o wide > "$dir/wormhole.txt" 2>&1 || true
    ns get events --sort-by=.metadata.creationTimestamp > "$dir/events.txt" 2>&1 || true
    minikube -p "$PROFILE" status > "$dir/minikube.txt" 2>&1 || true
  fi
  if have git && [[ -d "$REPO/.git" ]]; then git -C "$REPO" rev-parse HEAD > "$dir/commit.txt" 2>/dev/null || true; fi
  info "Diagnostics: $dir (review before sharing; NOT a blockchain backup)"
}

# --- Installation and bootstrap ---
install_self() {
  [[ $# -eq 0 || ( $# -eq 1 && "$1" == --yes ) ]] || { usage 'Usage: install [--yes]'; return 2; }
  need install || return 1
  local dir="$HOME/.local/bin" source
  local target="$dir/whctl"
  source=$(readlink -f -- "${BASH_SOURCE[0]}") || return 1
  if [[ "$source" != "$(readlink -f -- "$target" 2>/dev/null || true)" ]]; then
    if [[ -e "$target" || -L "$target" ]]; then
      if [[ ! -f "$target" || ! -x "$target" || -L "$target" ]] || ! cmp -s -- "$source" "$target"; then
        confirm_action "Replace the existing executable at '$target'." "$@" || return $?
      else
        info "Already installed: $target"
        return 0
      fi
    fi
    mkdir -p -- "$dir" || return 1
    install -m 755 -T -- "$source" "$target" || return 1
  fi
  info "Installed: $target"
  say 'If needed: export PATH="$HOME/.local/bin:$PATH"'
}
bootstrap() {
  local do_install=0 remote confirm
  if [[ $# -eq 1 && "$1" == --install ]]; then do_install=1
  elif (( $# )); then usage 'Usage: bootstrap [--install]'; return 2; fi
  if (( do_install )); then
    [[ -t 0 ]] || { usage 'bootstrap --install requires a terminal to confirm host changes'; return 2; }
    say 'WARNING: upstream dev-setup.sh may change system packages and Docker permissions.'
    read -r -p 'Type INSTALL to allow upstream setup: ' confirm || { warn 'Cancelled'; return 2; }
    [[ "$confirm" == INSTALL ]] || { warn 'Cancelled'; return 2; }
    if ! have git || ! have curl; then
      need apt-get || return 1
      if (( EUID == 0 )); then apt-get update && apt-get install -y git curl ca-certificates || return 1
      else need sudo || return 1; sudo apt-get update && sudo apt-get install -y git curl ca-certificates || return 1; fi
    fi
  fi
  need git || return 1
  if [[ -e "$REPO" ]]; then
    [[ -d "$REPO/.git" ]] || { fail "Not a Git checkout: $REPO"; return 1; }
    remote=$(git -C "$REPO" remote get-url origin 2>/dev/null || true)
    case "$remote" in
      https://github.com/wormhole-foundation/wormhole|https://github.com/wormhole-foundation/wormhole.git|git@github.com:wormhole-foundation/wormhole.git)
        info "Preserving existing repository: $REPO";;
      *) fail "Unexpected Git origin '$remote'; refusing upstream setup"; return 3;;
    esac
  else
    mkdir -p -- "$(dirname "$REPO")" || return 1
    git clone https://github.com/wormhole-foundation/wormhole.git "$REPO" || return 1
  fi
  if (( do_install )); then
    [[ -f "$REPO/scripts/dev-setup.sh" ]] || { fail 'Official dev-setup.sh missing'; return 1; }
    ( cd -- "$REPO" && bash scripts/dev-setup.sh ) || return 1
    warn 'Reconnect SSH if Docker group or PATH changed.'
  fi
}

# --- Help and command dispatch ---
help() {
  local topic="${1-}"
  [[ $# -eq 0 || $# -eq 1 && ( "$topic" == quick || "$topic" == wormhole || "$topic" == algorand ||
    "$topic" == networking || "$topic" == troubleshoot ) ]] ||
    { usage 'Usage: whctl help [quick|wormhole|algorand|networking|troubleshoot]'; return 2; }

  if [[ ${WHCTL_CONTAINER:-} == 1 ]]; then
    say 'Use whctl update from the host wrapper to refresh the manager image.'
    say 'Docker manager supports LocalNets. Use native whctl for Wormhole and combined operations.'
    if [[ "$topic" == quick ]]; then
      say '  whctl create algorand dev --network rwa-dev-chain'
      say '  whctl ports dev'
      say '  whctl help algorand'
      return 0
    fi
  fi
  if [[ "$topic" == quick || $# -eq 0 ]]; then
    cat <<'HELP'
whctl — Local Wormhole and Algorand development

  whctl start wormhole       Start the Wormhole devnet
  whctl create algorand dev  Create and start an independent Algorand chain
  whctl status               See what is running
  whctl health               Check the running devnets
  whctl stop all             Stop both environments and keep their data

  whctl help                 List all commands
  whctl help TOPIC           quick | wormhole | algorand | networking | troubleshoot
HELP
  fi
  if [[ "$topic" == wormhole || $# -eq 0 ]]; then
    cat <<'HELP'

WORMHOLE
  start|stop|restart wormhole  Manage the Minikube devnet
  status|health wormhole       Inspect Wormhole
  reset wormhole [--yes]       Clear Wormhole data and start fresh
  remove wormhole [--yes]      Tear down the Minikube profile
  smoke wormhole               Publish and verify a signed test message

  pods | services | events     List Kubernetes resources in the configured namespace
  watch                        Watch pod changes

BOTH ENVIRONMENTS
  start|stop|restart all       Manage Wormhole and all LocalNets
  status|health all            Inspect both environments
  reset all [--yes]            Erase devnet data and start fresh
  remove all [--yes]           Remove devnets and unused managed Docker bridges
  clean [--yes]                Alias for remove all
  delete wormhole|algorand|all [--yes]  Remove devnets without extra bridge cleanup
HELP
  fi
  if [[ "$topic" == algorand || $# -eq 0 ]]; then
    cat <<'HELP'

ALGORAND
  create algorand NAME [--network NETWORK] [--no-start | --wait]  Create an independent test chain
  start|stop|restart algorand [NAME] Manage one or all named chains
  start|restart algorand NAME --wait  Also wait for RPC readiness (up to 180s)
  status|health algorand [NAME]      Inspect one or all chains
  wait algorand NAME [SECONDS]      Wait for a chain to be ready
  reset algorand [NAME] [--yes]      Clear ledger data and restart
  remove algorand [NAME] [--yes]     Remove ledger data and configuration
  smoke algorand NAME                Send and confirm a test self-payment

Omit NAME to target all discovered chains on commands that accept [NAME].

LOCALNET CHAIN COMMANDS
  chain list | chain status [NAME]    List chains or inspect one
  chain preflight NAME                Check Compose configuration and identity
  chain info NAME                     Show node status
  chain partkeys NAME                 List participation keys
  chain genesis                       Compare running chains' genesis hashes
  chain logs NAME [LINES]             Show Compose logs
  chain create NAME [--network NETWORK] [--no-start | --wait]
  chain start|stop NAME|--all
  chain start|restart NAME [--wait]
  chain reset|remove|delete NAME|--all [--yes]
  chain health [NAME|--all]
  chain wait NAME [SECONDS]
  chain smoke NAME

LOCALNET WALLETS
  use algorand [CHAIN|--clear]              Set, show, or clear the active chain
  wallet create [CHAIN] WALLET             Create a test wallet and print its first address
  wallet rename [CHAIN] OLD_NAME NEW_NAME  Rename a test wallet
  wallet list [CHAIN]                      List wallets
  wallet accounts [CHAIN] WALLET [--human] List addresses and balances
  wallet add-account [CHAIN] WALLET        Generate another address
  wallet balance [CHAIN] ADDRESS [--human] Show ALGO and asset holdings
  wallet key [CHAIN] ADDRESS               Find and export an account's private mnemonic
  wallet faucet [CHAIN] [--info] [--human] List pre-funded addresses and balances
  wallet faucet-key [CHAIN] ADDRESS        Export one faucet account's private mnemonic
  wallet fund [CHAIN] ADDRESS MICROALGOS [--human]
    Fund a test address from the LocalNet faucet.
  transfer FROM TO AMOUNT [--asset ID] [--chain CHAIN] [--human]
    Find the sender's wallet and send microALGO or asset base units.
HELP
  fi
  if [[ "$topic" == networking || $# -eq 0 ]]; then
    cat <<'HELP'

NETWORKING
  network                       Show Minikube services and LocalNet endpoints
  verify-network [all|--strict] Show network details and run health checks
  ports [NAME]                  Show current RPC ports
  share [NAME|--all]            Configure shared Docker networking
  share NAME --network NETWORK  Create or reuse a bridge and switch this chain to it

Omit NAME to share all running environments. A stopped chain uses its new
bridge on the next start.
HELP
  fi
  if [[ "$topic" == troubleshoot || $# -eq 0 ]]; then
    cat <<'HELP'

TROUBLESHOOTING
  doctor                        Check local tools and configuration
  dashboard                     Summarize disk usage, workloads and LocalNets
  describe NAME                 Inspect a workload or named chain
  logs NAME [LINES]             Show logs for a workload or named chain
  health --strict               Include inactive environments in health checks
  diagnostics [NEW_DIRECTORY]   Write a metadata snapshot

Wormhole setup and Tilt controls
  bootstrap [--install]                         Get the Wormhole checkout
  devnet-up [--foreground] [-- TILT_ARGS...]    Start Tilt
  devnet-stop | devnet-down [--yes]              Stop Tilt or remove its workloads

install [--yes] installs whctl to ~/.local/bin. version prints the CLI version.
HELP
  fi
}

destructive_dispatch() {
  local action="$1"; shift
  local target="${1:-}" scope description operation=delete
  case "$target" in
    wormhole) scope="Minikube profile '$PROFILE'";;
    algorand) scope="all AlgoKit LocalNets in '$ALGOKIT_HOME'";;
    all) scope="Minikube profile '$PROFILE' and all AlgoKit LocalNets in '$ALGOKIT_HOME'";;
    *) usage "Usage: $action wormhole|algorand [NAME]|all [--yes]"; return 2;;
  esac
  shift
  if [[ "$action" != delete && "$target" == algorand && $# -gt 0 ]] && valid_name "$1"; then
    chain_destroy_confirmed "$action" "$@"
    return $?
  fi
  if [[ "$action" == reset ]]; then
    operation=reset
    description="Permanently erase devnet data from $scope and start fresh."
  else
    if [[ "$action" == remove && "$target" == all ]]; then scope="$scope and unused managed Docker bridges"; fi
    description="Permanently remove $scope."
  fi
  confirm_action "$description" "$@" || return $?
  if [[ "$action" == remove && "$target" == all ]]; then
    info "Removing Minikube profile '$PROFILE' and AlgoKit LocalNets in '$ALGOKIT_HOME'"
    with_chain_lock remove_all_devnets
    return $?
  fi
  case "$target" in
    wormhole) wormhole_destroy "$operation";;
    algorand) with_chain_lock chain_destroy_many "$operation" --all;;
    all) with_chain_lock chain_destroy_many "$operation" --all 1;;
  esac
}

chain_destroy_confirmed() {
  local action="$1" target="$2" scope description operation=delete
  shift 2
  if [[ "$target" == --all ]]; then scope="all AlgoKit LocalNets in '$ALGOKIT_HOME'"
  else scope="AlgoKit LocalNet '$target' in '$ALGOKIT_HOME'"; fi
  if [[ "$action" == reset ]]; then
    operation=reset
    description="Permanently erase ledger data from $scope and restart."
  else
    description="Permanently remove $scope, including ledger data and chain configuration."
  fi
  confirm_action "$description" "$@" || return $?
  with_chain_lock chain_destroy_many "$operation" "$target"
}

chain_dispatch() {
  local sub="${1:-}"; (( $# == 0 )) || shift
  case "$sub" in
    reset|remove|delete)
      [[ "${1:-}" == --all ]] || valid_name "${1:-}" ||
        { usage "Usage: chain $sub NAME|--all [--yes]"; return 2; }
      chain_destroy_confirmed "$sub" "$@";;
    create)
      local name="${1:-}" network='' no_start=0 wait_ready=0
      local syntax='Usage: create algorand NAME [--network NETWORK] [--no-start | --wait]'
      valid_name "$name" || { usage "$syntax"; return 2; }
      shift
      while (( $# )); do
        if [[ "$1" == --no-start && "$no_start" == 0 && "$wait_ready" == 0 ]]; then
          no_start=1
          shift
        elif [[ "$1" == --wait && "$wait_ready" == 0 && "$no_start" == 0 ]]; then
          wait_ready=1
          shift
        elif [[ "$1" == --network && -z "$network" ]] && valid_bridge "${2:-}"; then
          network="$2"
          shift 2
        else
          usage "$syntax"
          return 2
        fi
      done
      with_chain_lock chain_create_one "$name" "$no_start" "$network" || return $?
      # Poll outside the mutation lock so unrelated chains remain manageable.
      if (( wait_ready )); then chain_wait "$name"; fi;;
    list)
      [[ $# -eq 0 ]] || { usage 'Usage: chain list'; return 2; }
      chain_list;;
    status) chain_status "$@";;
    preflight) chain_preflight "$@";;
    start|restart)
      if [[ "$sub" == start && $# -eq 1 && "$1" == --all ]]; then
        chain_each start --all
        return $?
      fi
      [[ $# -eq 1 || ( $# -eq 2 && "$2" == --wait ) ]] && valid_name "$1" ||
        { usage "Usage: chain $sub NAME [--wait]"; return 2; }
      with_chain_lock "chain_${sub}_one" "$1" || return $?
      if (( $# == 2 )); then chain_wait "$1"; fi;;
    stop)
      [[ $# -eq 1 ]] || { usage 'Usage: chain stop NAME|--all'; return 2; }
      chain_each stop "$1";;
    health)
      [[ $# -le 1 ]] || { usage 'Usage: chain health [NAME|--all]'; return 2; }
      chain_health "${1:---all}";;
    wait) chain_wait "$@";;
    smoke) chain_smoke "$@";;
    info)
      [[ $# -eq 1 ]] || { usage 'Usage: chain info NAME'; return 2; }
      chain_goal "$1" status;;
    partkeys)
      [[ $# -eq 1 ]] || { usage 'Usage: chain partkeys NAME'; return 2; }
      chain_goal "$1" partkeys;;
    genesis)
      [[ $# -eq 0 ]] || { usage 'Usage: chain genesis'; return 2; }
      chain_genesis;;
    logs) chain_logs "$@";;
    *) usage 'Usage: chain reset|remove|create|list|status|preflight|start|stop|restart|health|wait|smoke|info|partkeys|genesis|logs'; return 2;;
  esac
}

main() {
  validate_env || return $?
  if (( $# == 0 )); then help quick; return $?; fi
  local cmd="${1:-help}"
  shift
  # Reject combined operations before any LocalNet or shared Tilt state changes.
  if [[ ${WHCTL_CONTAINER:-} == 1 ]]; then
    case "$cmd" in
      start|stop|restart|reset|remove|delete|smoke)
        [[ ${1:-} == algorand ]] || { fail 'Use native whctl for Wormhole or combined operations'; return 1; };;
      bootstrap|clean|devnet-*|install)
        fail 'Use native whctl for this command or scripts/install.sh for the Docker wrapper'; return 1;;
    esac
  fi
  case "$cmd" in
    version|--version|doctor|network|pods|services|events|watch)
      [[ $# -eq 0 ]] || { usage "Usage: $cmd"; return 2; };;
    verify-network)
      [[ $# -eq 0 || ( $# -eq 1 && ( "$1" == all || "$1" == --strict ) ) ]] ||
        { usage 'Usage: verify-network [all|--strict]'; return 2; };;
  esac
  case "$cmd" in
    help|-h|--help) help "$@";;
    version|--version) say "$VERSION";;
    install) install_self "$@";;
    doctor) doctor "$@";;
    bootstrap) bootstrap "$@";;
    create|wait)
      [[ "${1:-}" == algorand ]] || { usage "Usage: $cmd algorand NAME"; return 2; }
      shift
      chain_dispatch "$cmd" "$@";;
    start|stop|restart) lifecycle "$cmd" "$@";;
    reset|remove|delete) destructive_dispatch "$cmd" "$@";;
    clean) destructive_dispatch remove all "$@";;
    devnet-up) devnet_up "$@";;
    devnet-stop) devnet_stop "$@";;
    devnet-down) devnet_down "$@";;
    status) status "$@";;
    dashboard) dashboard "$@";;
    health) health "$@";;
    smoke)
      case "${1:-}" in
        wormhole) shift; wormhole_smoke "$@";;
        algorand) shift; chain_smoke "$@";;
        *) usage 'Usage: smoke wormhole | smoke algorand NAME'; return 2;;
      esac;;
    network) network "$@";;
    verify-network) network && health "$@";;
    ports) ports "$@";;
    wallet) wallet_dispatch "$@";;
    use) use_algorand "$@";;
    transfer) transfer_algorand "$@";;
    share) share "$@";;
    chain) chain_dispatch "$@";;
    pods) require_cluster && ns get pods -o wide;;
    services) require_cluster && ns get services,endpoints -o wide;;
    events) require_cluster && ns get events --sort-by=.metadata.creationTimestamp;;
    watch) require_cluster && ns get pods -w;;
    logs) logs "$@";;
    describe) describe "$@";;
    diagnostics) diagnostics "$@";;
    *) usage "Unknown command: $cmd"; return 2;;
  esac
}

main "$@"
