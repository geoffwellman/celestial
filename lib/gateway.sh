# shellcheck shell=bash
# cel gateway - several subscriptions behind one loopback door.
#
# CLIProxyAPI is ONE supervised process that is both the credential vault (one
# OAuth JSON per account in its auth-dir) and the OpenAI/Anthropic-shaped
# surface on loopback, so work spreads across every signed-in Codex or Claude
# subscription instead of queueing on one. Nothing here calls omp's own auth
# gateway: two credential vaults is the failure this design avoids.
#
# THE SESSION KEY IS THE WHOLE BALANCING MECHANISM, AND PI DOES NOT SEND ONE:
# pi's --session-id is local bookkeeping and never leaves the process. So the
# launcher injects one: a provider `headers` entry bound to $CEL_SESSION_ID,
# set per worker. CLIProxyAPI reads exactly that header, and
# `routing.session-affinity: true` then pins one account for the length of the
# conversation.
#
# THE API-KEY IS NEVER PRINTED. One key unlocks every subscription in the
# vault to anything that can reach the port, which is why the service binds
# 127.0.0.1, the management API is loopback-only, and client provider blocks
# name the VARIABLE ($OMP_GATEWAY_TOKEN) rather than holding the value.
[ -n "${_CEL_GATEWAY:-}" ] && return 0
_CEL_GATEWAY=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/config.sh
. "${BASH_SOURCE[0]%/*}/config.sh"
# shellcheck source=lib/services.sh
. "${BASH_SOURCE[0]%/*}/services.sh"   # svc_box_write, svc_start

# CLIProxyAPI's own default (config.example.yaml:7).
_GATEWAY_DEFAULT_PORT=8317

# The box's gateway state: the config CLIProxyAPI reads, the api-key it
# accepts, and the vault of OAuth files. NEVER inside a repo - a worktree gets
# committed, pushed and read by a reviewer.
gateway_state_dir() { printf '%s' "${CEL_GATEWAY_STATE:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/gateway}"; }
gateway_config_file() { printf '%s/config.yaml' "$(gateway_state_dir)"; }
gateway_auth_dir()   { printf '%s/auth' "$(gateway_state_dir)"; }
_gateway_key_file()  { printf '%s/api-key' "$(gateway_state_dir)"; }
# A rotation in flight (cel gateway rotate-key, lib/gateway-rotate.sh): the
# minted key waits in api-key.next until the gateway accepts it, then becomes
# api-key while the old one waits in api-key.previous for --finish.
_gateway_key_next_file()     { printf '%s/api-key.next' "$(gateway_state_dir)"; }
_gateway_key_previous_file() { printf '%s/api-key.previous' "$(gateway_state_dir)"; }
_gateway_mgmt_key_file() { printf '%s/management-key' "$(gateway_state_dir)"; }

# The port, from the box config, with CLIProxyAPI's default. `gateway.port` is
# the key install writes; the legacy `gateway.gateway_port` is still read so an
# existing box keeps answering on the port its workers know. Loopback is not
# configurable: see the api-key note above.
gateway_port() {
  local v; v="$(cel_config_get gateway port)"
  [ -n "$v" ] || v="$(cel_config_get gateway gateway_port)"
  printf '%s' "${v:-$_GATEWAY_DEFAULT_PORT}"
}

gateway_url()        { printf 'http://127.0.0.1:%s' "$(gateway_port)"; }
gateway_health_url() { printf '%s/healthz' "$(gateway_url)"; }

# Installed means the config says so, not that the port answers - a box whose
# service is merely down is installed and broken, which is a different
# sentence from "there is no gateway here".
gateway_installed() {
  [ -n "$(cel_config_get gateway port)" ] || [ -n "$(cel_config_get gateway gateway_port)" ]
}

# Mint a 32-byte hex secret into <file> once, in a 0700 dir. MINTED ONCE
# MATTERS: replacing a key in place would 401 every client already holding it;
# the client key changes only through `cel gateway rotate-key`, which keeps
# the old one accepted until its holders have been restarted.
_gateway_mint_secret() { # <file>
  local f="$1"
  [ -s "$f" ] && return 0
  mkdir -p "$(dirname "$f")"; chmod 700 "$(dirname "$f")" 2>/dev/null || true
  ( umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$f" )
}

# The api-key, read from a 0600 file. A key swapped under a running pi worker
# reads as "the model is gone" to it - hence rotate-key's two-key window.
_gateway_api_key() {
  local f; f="$(_gateway_key_file)"
  _gateway_mint_secret "$f"
  tr -d '\r\n' < "$f"
}

# The keys config.yaml lists, as its `api-keys:` entries, oldest first: api-key alone, and
# during a rotation api-key.previous before it or api-key.next after it. Read
# from the files on every write, so a config rewritten mid-rotation (cel
# update's refresh) keeps accepting the key every running agent still holds.
# Never printed: it feeds the config file only.
_gateway_accepted_keys() {
  local f k seen=" "
  for f in "$(_gateway_key_previous_file)" "$(_gateway_key_file)" "$(_gateway_key_next_file)"; do
    if [ "$f" = "$(_gateway_key_file)" ]; then
      k="$(_gateway_api_key)"
    elif [ -s "$f" ]; then
      k="$(tr -d '\r\n' < "$f")"
    else
      continue
    fi
    [ -n "$k" ] || continue
    case "$seen" in *" $k "*) continue ;; esac
    seen="$seen$k "
    printf '  - "%s"\n' "$k"
  done
}

# The management secret: a panel already open in a browser holds it. 0600 in
# the gateway's own state dir, never printed and never in a repo.
_gateway_mgmt_key() {
  local f; f="$(_gateway_mgmt_key_file)"
  _gateway_mint_secret "$f"
  chmod 600 "$f" 2>/dev/null || true
  tr -d '\r\n' < "$f"
}

# The web panel CLIProxyAPI serves, and how to reach it from somewhere that is
# not this box. It is loopback only: the tunnel is the way in, never a
# tailnet bind.
gateway_panel_url() { printf '%s/management.html' "$(gateway_url)"; }
gateway_panel_ssh() {
  local p; p="$(gateway_port)"
  printf 'ssh -L %s:127.0.0.1:%s %s' "$p" "$p" "$(hostname -s 2>/dev/null || hostname)"
}

# TEST SEAM, set by the gateway, quota and profiles suites:
# `$CEL_GATEWAY_STUB ready|models` stands in for the HTTP reads so no suite
# depends on which accounts this box is signed in to.
_gateway_stub() { [ -n "${CEL_GATEWAY_STUB:-}" ]; }

# Is the door open? GET /healthz is UNAUTHENTICATED, so a health check never
# carries the key that unlocks every subscription just to say "up".
gateway_ready() {
  _gateway_stub && { "$CEL_GATEWAY_STUB" ready; return $?; }
  curl -sf -m 5 -o /dev/null "$(gateway_health_url)" 2>/dev/null
}

# GET /v1/models, which every /v1 route requires the api-key for. The key
# rides STDIN, never argv - a bearer in a command line is a bearer in `ps` -
# and never through a proxy (curl_direct, lib/common.sh): every read here that
# carries the key goes direct to the loopback gateway.
#
# The catalog every client but omp sees: ids published only because an
# account carries the omp prefix (`omp/<model>`) are omp's and are dropped
# here, so pi's models.json, the reviewer catalog and doctor never see them.
gateway_models_json() {
  local js; js="$(_gateway_models_json_raw)" || return 1
  [ -n "$js" ] || return 1
  jq -c --arg p "$GATEWAY_OMP_PREFIX/" \
    'if (.data | type) == "array" then .data |= map(select((.id // "") | startswith($p) | not)) else . end' \
    <<<"$js" 2>/dev/null
}
_gateway_models_json_raw() {
  _gateway_stub && { "$CEL_GATEWAY_STUB" models; return $?; }
  local key; key="$(_gateway_api_key)"
  [ -n "$key" ] || return 1
  printf 'Authorization: Bearer %s\n' "$key" \
    | curl_direct -sf -m 10 "$(gateway_url)/v1/models" -H @- 2>/dev/null
}

# Dedicated read-only path: unlike the general helper, absent credentials are
# an error, never an invitation to mint, repair, refresh or inspect accounts.
_gateway_models_json_readonly() (
  set +x
  set -o pipefail
  local key
  export -n key
  key="$(python3 - "$(_gateway_key_file)" <<'PY'
import os, re, stat, sys
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as f:
        s = os.fstat(f.fileno())
        if not stat.S_ISREG(s.st_mode) or s.st_uid != os.geteuid() or s.st_mode & 0o077:
            raise ValueError()
        raw = f.read(514)
    if not re.fullmatch(rb'[A-Za-z0-9._~+/-]{16,512}\n?', raw):
        raise ValueError()
    sys.stdout.write(raw.decode('ascii').rstrip('\n'))
except Exception:
    sys.stderr.write('opencode catalog: existing private gateway key unavailable or unsafe\n')
    sys.exit(1)
PY
  )" || return 1
  printf 'Authorization: Bearer %s\n' "$key" \
    | curl_direct --silent --fail --max-time 10 --max-filesize 8388608 \
        --proto '=http' "$(gateway_url)/v1/models" -H @- 2>/dev/null \
    || { printf 'opencode catalog: gateway model listing failed\n' >&2; return 1; }
)

_gateway_opencode_models() {
  local sync=0 dry=0 workspace="" agent="" raw catalog wsdir
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --sync) [ "$sync" -eq 0 ] || return 2; sync=1; shift ;;
      --dry-run) [ "$dry" -eq 0 ] || return 2; dry=1; shift ;;
      --workspace|--agent)
        [ "$#" -ge 2 ] && [[ "$2" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || return 2
        if [ "$1" = --workspace ]; then [ -z "$workspace" ] || return 2; workspace="$2"
        else [ -z "$agent" ] || return 2; agent="$2"; fi
        shift 2 ;;
      *) printf 'cel gateway opencode-models: use [--sync --workspace NAME --agent ALIAS [--dry-run]]\n' >&2; return 2 ;;
    esac
  done
  if [ "$sync" -eq 1 ]; then
    [ -n "$workspace" ] && [ -n "$agent" ] || { printf 'OpenCode sync requires a registered workspace and existing agent alias\n' >&2; return 2; }
    declare -F registry_path >/dev/null || . "${BASH_SOURCE[0]%/*}/registry.sh"
    wsdir="$(registry_path "$workspace" 2>/dev/null || true)"
    [ -n "$wsdir" ] && [ -f "$wsdir/workspace.yaml" ] || {
      printf "cel gateway opencode-models: no workspace named '%s' is registered here - cel ws list shows the names\n" "$workspace" >&2; return 1; }
  else
    if [ "$dry" -eq 1 ] || [ -n "$workspace$agent" ]; then
      printf 'cel gateway opencode-models: --workspace, --agent and --dry-run go with --sync\n' >&2; return 2
    fi
  fi
  raw="$(_gateway_models_json_readonly)" || return 1
  catalog="$(printf '%s' "$raw" | node "${BASH_SOURCE[0]%/*}/../tools/opencode/catalog.mjs" \
    --metadata-db "$(gateway_omp_dir)/models.db" --pools "$(_gateway_pool_names_json)")" || return 1
  if [ "$sync" -eq 0 ]; then printf '%s\n' "$catalog"; return 0; fi
  local -a options=(--workspace-dir "$wsdir" --agent "$agent" --plugin-file "$CEL_ROOT/tools/opencode/plugin" --base-url "$(gateway_client_url)/v1")
  [ "$dry" -eq 0 ] || options+=(--dry-run)
  printf '%s' "$catalog" | node "$CEL_ROOT/tools/opencode/sync.mjs" "${options[@]}"
}

# Metadata maintenance must never create/repair authentication. Read only the
# existing private key; unlike _gateway_api_key this has no write side effects.
_gateway_existing_api_key() {
  local f mode owner
  f="$(_gateway_key_file)"
  [ -f "$f" ] && [ -r "$f" ] && [ -s "$f" ] || return 1
  mode="$(stat -c %a "$f" 2>/dev/null)" || return 1
  owner="$(stat -c %u "$f" 2>/dev/null)" || return 1
  [ "$owner" = "$(id -u)" ] || return 1
  case "$mode" in *00) ;; *) return 1 ;; esac
  tr -d '\r\n' < "$f"
}

gateway_models_json_existing() {
  if [ -n "${CEL_TESTING:-}" ] && _gateway_stub; then
    "$CEL_GATEWAY_STUB" models
    return $?
  fi
  local key
  key="$(_gateway_existing_api_key)" && [ -n "$key" ] || {
    printf 'cel gateway pi-models: existing private gateway api-key required; authentication was not changed\n' >&2
    return 1
  }
  printf 'Authorization: Bearer %s\n' "$key" \
    | curl_direct -sf -m 10 "$(gateway_url)/v1/models" -H @- 2>/dev/null || {
    printf 'cel gateway pi-models: could not read the published model catalog from %s/v1/models\n' "$(gateway_url)" >&2
    return 1
  }
}

# --- the account table ----------------------------------------------------

# THE AUTH-DIR IS THE ACCOUNT LIST. The files ARE the evidence, and reading
# them costs no quota and needs no management-API call.
#
# The filenames carry what the table needs:
#   claude-<hash>-<email>.json          internal/auth/claude/filename.go:27,32
#   codex-<hash>-<email>-<plan>.json    internal/auth/codex/filename.go:24-31
# The PLAN exists only in the name, which is why the name is parsed at all
# rather than only the JSON inside.
#
# Rows come out in the shape a subscription row has, so the QUOTA view can
# list gateway accounts beside the direct ones:
#   { source, provider, id, org, pool, email, plan, file, type, ok, disabled, windows: [] }
#
# THE HASH IN THE NAME IS AN ORGANISATION, NOT AN ACCOUNT: CLIProxyAPI hashes
# the claude file's organization_uuid into it (internal/auth/claude/filename.go),
# so two seats of one organisation share it. `id` is the account's own: 6 hex
# of sha256 of the file's account_uuid (codex: account_id), which survives a
# token refresh and a re-login and needs no email. `org` is the name's 6 hex.
# A file with neither (or one that is not JSON) falls back to `org` as its id.
# `pool` is the gateway.pools entry naming the id (null when none names it).
# `file` is the vault file's name: the gateway's own per-credential state
# (GET /v0/management/auth-files) is keyed by it, and so is `cel quota`'s
# reading of that state per pool.
#
# `windows` is EMPTY, always, and that is not a bug: CLIProxyAPI has no
# built-in usage accounting, and its per-credential quota snapshot is the last
# upstream response's rate-limit headers - empty until an account serves
# traffic, so "no usage probe" and not "0% used". lib/quota.sh reads usage
# from these same files.
_gateway_file_account() { _gateway_file_account_read "$1" || true; } # <file> -> "<ok true|false> <disabled true|false> <account id or empty>"
# The same words, and status 3 when a process of the look did not run to its end: the words are then not the file's. jq's own 2 and 5
# are its answer for a file that is no JSON or cannot be opened, so they are the file's.
_gateway_file_account_read() { # <file>
  local ok disabled uuid out rc=0
  out="$(jq -r 'if type == "object"
      then [true, (.disabled == true), (.account_uuid // .account_id // "" | tostring)]
      else [false, false, ""] end | map(tostring) | join(" ")' "$1" 2>/dev/null)" || rc=$?
  read -r ok disabled uuid <<<"$out" || true
  case "$rc" in 0|2|5) rc=0 ;; *) rc=3 ;; esac
  [ -z "$uuid" ] || { uuid="$(printf '%s' "$uuid" | sha256sum | cut -c1-6)"; [ "${#uuid}" = 6 ] || rc=3; }
  printf '%s %s %s' "${ok:-false}" "${disabled:-false}" "$uuid"
  return "$rc"
}
gateway_accounts_json() {
  command -v _gateway_accounts_memo >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/quota.sh"
  _gateway_accounts_memo || printf '[]'
}

# THE ACCOUNT LIST, OR A FAILURE to make it (rc 1): gateway_accounts_json answers [] for that, which reads as "no account",
# so a caller that must tell "none" from "could not be read" (quota_sign_in) must see it. Status 3 is a list of which a part could
# not be looked at this time: it is given as it is, and never kept (lib/quota.sh _gateway_accounts_memo).
_gateway_accounts_read() {
  local d; d="$(gateway_auth_dir)"
  [ -d "$d" ] || { printf '[]'; return 0; }
  local f base rest provider hash email plan ok disabled acct row rows="" part=0
  for f in "$d"/*.json; do
    [ -f "$f" ] || continue
    base="${f##*/}"; base="${base%.json}"
    provider="${base%%-*}"
    rest="${base#*-}"
    [ "$rest" != "$base" ] || continue
    hash="${rest%%-*}"
    rest="${rest#*-}"
    plan=""
    email="$rest"
    # A trailing segment that is not part of the address is the plan: emails
    # may contain a hyphen, so the test is "the last segment has no @".
    case "$rest" in
      *-*) case "${rest##*-}" in *@*) ;; *) plan="${rest##*-}"; email="${rest%-*}" ;; esac ;;
    esac
    # PRESENT IS NOT USABLE: a file that is not a JSON object is no credential
    # the proxy can load, so it is listed (it exists) but never counted.
    row="$(_gateway_file_account_read "$f")" || part=3
    read -r ok disabled acct <<<"$row"
    row="$(jq -nc --arg p "$provider" --arg i "${acct:-${hash:0:6}}" --arg o "${hash:0:6}" --arg e "$email" --arg pl "$plan" \
      --arg f "${f##*/}" --argjson ok "$ok" --argjson dis "$disabled" \
      '{source:"gateway", provider:$p, id:$i, org:$o, email:$e, plan:$pl, file:$f, type:"oauth", ok:$ok, disabled:$dis, windows:[]}')" || part=3
    rows="$rows$row"$'\n'
  done
  local pools; pools="$(cel_config_get_json gateway pools 2>/dev/null)" || { pools=""; part=3; }
  printf '%s' "$rows" | jq -sc --argjson pools "${pools:-null}" '
    ([$pools | objects | to_entries[] | .key as $k | .value | objects | .accounts | arrays | .[] | strings
      | {key: ascii_downcase, value: $k}] | reverse | from_entries) as $of
    | map(. + {pool: (if .provider == "claude" then ($of[.id] // null) else null end)})' 2>/dev/null || return 1
  return "$part"
}

# How many accounts the balancer could actually pick from, all providers or
# one. A credential file that loads is a credential the proxy will try; it
# cannot be known to be spent without spending a request on finding out.
gateway_usable_count() { # [provider]
  local js; js="$(gateway_accounts_json)"
  if [ -n "${1:-}" ]; then
    printf '%s' "$js" | jq --arg p "$1" '[.[] | select(.provider == $p and .ok != false)] | length'
  else
    printf '%s' "$js" | jq '[.[] | select(.ok != false)] | length'
  fi
}

gateway_status_json() {
  local accounts ready=false door='{"applied":false,"url":null,"ready":false}'
  accounts="$(gateway_accounts_json)"
  gateway_ready && ready=true
  if gateway_pools_applied; then
    door="$(jq -nc --arg url "$(gateway_door_url)" --argjson ready "$(gateway_door_ready && echo true || echo false)" \
      '{applied: true, url: $url, ready: $ready}')"
  fi
  jq -n --argjson accounts "$accounts" \
        --arg port "$(gateway_port)" \
        --arg url "$(gateway_url)" \
        --arg authdir "$(gateway_auth_dir)" \
        --argjson installed "$(gateway_installed && echo true || echo false)" \
        --argjson ready "$ready" \
        --argjson door "$door" '{
    installed: $installed, ready: $ready,
    port: ($port | tonumber), url: $url, auth_dir: $authdir,
    door: $door,
    credentials: ($accounts | length),
    accounts: $accounts }'
}

# --- the config file ------------------------------------------------------
_gateway_claude_cli_version() {
  local output
  output="$(claude --version 2>/dev/null)" || return 1
  if [[ "$output" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  else
    return 1
  fi
}

# force-model-prefix: true ONLY once pools are applied - the file
# `cel gateway pools --apply` writes, never the box config, so a refresh
# (cel update) cannot flip it before every claude account carries its pool's
# prefix and every launch names one.
_gateway_force_prefix_lines() {
  # an apply that was cut off counts as well: accounts may have moved, so a gateway that starts from this file must not serve
  # plain names until the apply is finished or undone
  if gateway_pools_applied || [ -f "$(gateway_pools_applying_file)" ]; then
    cat <<'EOS'
# Named pools are applied (cel gateway pools --apply): every claude account
# carries its pool's prefix, so an unprefixed claude id matches no account and
# is refused - a launch names <pool>/<id>. Codex accounts carry no prefix and
# still serve plain ids.
force-model-prefix: true
EOS
  else
    cat <<'EOS'
# Provider prefixes stay off, so model ids reach pi plain (gpt-5.5, not
# ompgw/openai-codex/gpt-5.5): the plane splits a model id on the first slash.
force-model-prefix: false
EOS
  fi
}

# THE MODEL CATALOG, ONLY WHEN THE OWNER SETS ONE (gateway.models_catalog in the box
# config): the gateway routes only ids its catalog lists, and that catalog is upstream's
# (router-for-me/models, re-read every 3 h). A model Anthropic released before upstream
# lists it is refused ('unknown provider'). The key names a copy that lists it: an absolute
# file path or an http(s) URL, written as models.catalog (CLIProxyAPI 8.0.29 reads it, and
# re-reads it every 3 h and when it changes). While it is set the gateway never falls back
# to upstream's catalog, so doctor says so until the key is removed. Prints the value, or
# nothing when unset; rc 1 (with why on stderr) for a value it will not write.
gateway_models_catalog() {
  local v; v="$(cel_config_get gateway models_catalog 2>/dev/null)" || v=""
  [ -n "$v" ] || return 0
  case "$v" in
    http://*|https://*) ;;
    /*) [ -f "$v" ] && [ -r "$v" ] || { printf 'gateway.models_catalog: %s is not a readable file - not written\n' "$v" >&2; return 1; } ;;
    *) printf 'gateway.models_catalog: %s is neither an absolute file path nor an http(s) URL - not written\n' "$v" >&2; return 1 ;;
  esac
  case "$v" in *'"'*|*\\*|*$'\n'*|*$'\r'*) printf 'gateway.models_catalog: %s holds a quote, backslash or line break - not written\n' "$v" >&2; return 1 ;; esac
  printf '%s' "$v"
}
_gateway_models_catalog_lines() {
  # stdout is the config file being written: the warning goes to stderr, once
  local v why
  if ! v="$(gateway_models_catalog 2>/dev/null)"; then
    why="$(gateway_models_catalog 2>&1 >/dev/null)" || true
    c_warn "$why" >&2
    return 0
  fi
  [ -n "$v" ] || return 0
  cat <<EOS

# The owner's model catalog (gateway.models_catalog): the gateway lists and routes only
# the models in it, and never falls back to upstream's catalog while it is set.
models:
  catalog: "$v"
EOS
}

# CLIProxyAPI HAS NO FLAG-ONLY MODE (cmd/server/main.go): every setting below
# exists only in this file, so install writes it and the suite asserts each
# line by key. The comments say WHY, because the next person to edit this file
# is deciding whether a line matters.
_gateway_config_write() {
  local f; f="$(gateway_config_file)"
  local d; d="$(gateway_state_dir)"
  mkdir -p "$d" "$(gateway_auth_dir)"
  chmod 700 "$d" "$(gateway_auth_dir)"
  local tmp; tmp="$(mktemp "$d/.config.XXXXXX")"
  {
    cat <<'EOS'
# Written by `cel gateway install` - edit the box config (cel.yaml) and run it
# again rather than hand-editing, or the next install overwrites you.
EOS
    cat <<EOS
# ONE API-KEY BELOW UNLOCKS EVERY SUBSCRIPTION IN THE VAULT, so the listener
# never leaves this machine. A LAN bind would hand the owner's accounts to
# whatever else is on the network.
host: "127.0.0.1"
port: $(gateway_port)

# The vault: one OAuth JSON per account, 0700, in the box state dir. Never
# inside a repo - a worktree gets committed, pushed and read by a reviewer.
auth-dir: "$(gateway_auth_dir)"

# The static bearer every /v1 route requires. pi is handed the NAME of the
# variable that holds it, never the value. Two entries only while a rotation
# is in flight (cel gateway rotate-key): the old key and the new one.
api-keys:
$(_gateway_accepted_keys)

$(_gateway_force_prefix_lines)

routing:
  # THE DEFAULT IS false AND false IS WORSE THAN ONE ACCOUNT: without affinity
  # a worker switches account mid-conversation, so the second turn of a task
  # is answered by a subscription that never saw the first. The key it pins on
  # is the x-session-id header the launcher injects per worker.
  session-affinity: true
  session-affinity-ttl: 1h

# THE MANAGEMENT API, LOOPBACK ONLY: the web panel at /management.html needs
# it. CLIProxyAPI v8 still reads this legacy layout as written and does not
# rewrite it on load. allow-remote: false is what keeps it on this machine -
# the panel is reached over an ssh tunnel (cel gateway panel), never on the
# tailnet. CLIProxyAPI hashes a plaintext secret-key in place on load; the
# plaintext stays in the 0600 key file.
remote-management:
  allow-remote: false
  secret-key: "$(_gateway_mgmt_key)"
  disable-control-panel: false
EOS
    _gateway_models_catalog_lines
  } > "$tmp"
  local claude_version; claude_version="$(_gateway_claude_cli_version || true)"
  if [ -n "$claude_version" ]; then
    cat >> "$tmp" <<EOF

# Match the installed Claude Code version for Opus model routing.
claude-header-defaults:
  user-agent: "claude-cli/$claude_version (external, cli)"
EOF
  fi
  chmod 600 "$tmp"
  mv "$tmp" "$f"
}

# --- the service ----------------------------------------------------------

# ONE box service. It belongs to the BOX and not to any workspace - every
# workspace's workers go through this one door - so its home is `services.d`,
# where `cel services` and the steward sweep already look.
#
# The name `cel-auth-gateway` is the handle lib/doctor.sh and lib/orphans.sh
# key off; keep it stable.
#
# The health check carries NO bearer: /healthz is unauthenticated
# (internal/api/server_routes.go:44-52).
gateway_service_specs() {
  jq -n --arg p "$(gateway_port)" --arg cfg "$(gateway_config_file)" '[
    { name: "cel-auth-gateway",
      cmd: ("cli-proxy-api --config " + $cfg),
      url: ("http://127.0.0.1:" + $p),
      health: ("http://127.0.0.1:" + $p + "/healthz"),
      restart: "auto",
      env: {} }
  ]'
}

_gateway_register_services() {
  local spec name
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    name="$(printf '%s' "$spec" | jq -r '.name')"
    svc_box_write "$name" "$spec"
  done < <(gateway_service_specs | jq -c '.[]')
  c_ok "the gateway service is in $(svc_box_dir) - supervised by the steward"
  return 0
}

# Start it through the SAME path everything else on this box is started by: a
# pane the steward can read and restart, rather than a nohup and a pid file.
# Idempotent by construction - a port already listening is left alone.
_gateway_start() {
  local p; p="$(gateway_port)"
  svc_listening "$p" || svc_start "" cel-auth-gateway || true
}

# --- the catalog after a start ---------------------------------------------
#
# CLIPROXYAPI FETCHES ITS MODEL CATALOG ONLY WHEN IT STARTS (8.0.29: from
# raw.githubusercontent.com), and when that fetch fails it keeps the catalog
# built into the binary, which lacks every newer model. After a reboot the
# gateway starts before DNS works and comes up serving fewer models: an agent
# on one it dropped fails every request ("unknown provider") until someone
# restarts the gateway by hand. Nothing in a unit orders it after DNS - a
# user manager has no network-online.target.
#
# So the steward watches what it serves (its `gateway_catalog` step asks
# gateway_catalog_tick). The ids /v1/models served at its fullest are kept in
# <state>/catalog.json, and a tick that finds some of them gone
#   - while the catalog host does not resolve, waits; once that has lasted
#     CEL_GATEWAY_DNS_WAIT_S (default 600 s) the owner is told which models
#     are missing. The gateway keeps serving what it has;
#   - once the host resolves, restarts the gateway ONCE - it fetches the
#     catalog as it starts - and tells the owner;
#   - still short at a later tick, looks once more a tick after that - a
#     gateway that was restarted moments before may still be loading its
#     catalog - then tells the owner once more and never restarts it again
#     for this loss. With the host resolving, the catalog itself lists fewer
#     models now: the shorter list is kept from then on.
# A LOSS IN ONE AND THE SAME RUN OF THE GATEWAY IS NEVER RESTARTED: a run that
# served a model did fetch the catalog, so the gateway took the name off itself -
# the provider refused the model, or every account for it is at its limit or
# switched off. That is said once and mends itself. So the record carries the run
# seen last (_gateway_run_id) and every name that run has served (`had`), and only a
# name the present run never served, and gives no reason for, can be a missing catalog.
# Nor is anything looked at while an apply or an undo of the pools runs or is cut
# off, and a list kept from before one of them is no measure after it (`pools`).
# All of them back clears it. One loss is at most one restart and one notice
# (updated as it goes), never a loop. `cel gateway logout` forgets the kept
# list: dropping an account drops its models on purpose.
#
# What it prints is what the step says (rust/crates/cel-steward/src/steps/
# boot.rs), one record a line: `say <ok|warn|err> <line>` for the journal,
# `notice <title> <what happened>` for the owner, `mail <title> <text>` for core.
_GATEWAY_CATALOG_HOST=raw.githubusercontent.com
_GATEWAY_CATALOG_TITLE="The model gateway is serving fewer models than it did"
_gateway_catalog_file() { printf '%s/catalog.json' "$(gateway_state_dir)"; }
gateway_catalog_forget() { rm -f "$(_gateway_catalog_file)"; }

# Which run of the gateway answers now: a word that changes at each start. The unit's own when a unit runs it, else the process that
# holds its port, with its start time. Nothing when neither can be told.
_gateway_run_id() {
  local id="" pid
  if _gateway_unit_active; then id="$(systemctl --user show -p InvocationID --value cel-auth-gateway.service 2>/dev/null)" || id=""; fi
  if [ -z "$id" ]; then
    declare -F _orphans_port_pids >/dev/null || . "${BASH_SOURCE[0]%/*}/orphans.sh"
    pid="$(_orphans_port_pids "$(gateway_port)" | head -n 1)"
    [ -z "$pid" ] || id="$pid $(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f20)"
  fi
  printf '%s' "$id"
}
# The pools the served names stand for: the applied record's own time, or nothing.
_gateway_catalog_pools() { jq -r '.applied_at // ""' "$(gateway_pools_applied_file)" 2>/dev/null || true; }
# Do the names change now: an apply or an undo runs, or was cut off?
_gateway_pools_moving() { gateway_pools_locked || [ -f "$(gateway_pools_applying_file)" ] || [ -f "$(gateway_pools_undo_file)" ]; }
# Why the gateway serves these no longer, in its own word: an account that was refused a model, or is at its limit for it, carries a
# cooldown with the model's name, the reason and the time of the next try (CLIProxyAPI 8.0.29, GET /v0/management/auth-files). One line
# for each name that has one: <id> TAB <reason> TAB <retry at, UTC>. Nothing when the gateway does not say.
_gateway_catalog_cooldowns() { # <missing ids, one a line>
  [ -f "$(_gateway_mgmt_key_file)" ] || return 0
  _gateway_account_list "$(_gateway_mgmt_key)" | jq -r --arg m "$1" '
    [.files[]? | .cooldowns[]? | select(.scope == "model") | {id: (.model_key // "" | tostring), why: (.reason // "refused" | tostring | gsub("[^ -~]"; " ") | .[0:60]), at: (.retry_at // "" | tostring | .[0:19])}]
    | group_by(.id) | map(min_by(.at)) | .[] | select(.id | IN($m | split("\n")[])) | [.id, .why, .at] | @tsv' 2>/dev/null || true
}
# The one restart, with the pools' lock held shared: no apply and no undo can begin in the middle of it. rc 2: one of them was first,
# so nothing was restarted. The restart itself gets no descriptor, for what it starts outlives this.
_gateway_catalog_restart() { # <the pools the list was read under>
  local fd rc=0
  exec {fd}>>"$(gateway_pools_lock_file)" || return 2
  if ! flock -s -n "$fd" || _gateway_pools_moving || [ "$(_gateway_catalog_pools)" != "$1" ]; then exec {fd}>&-; return 2; fi
  gateway_restart {fd}>&- || rc=1
  exec {fd}>&-
  return "$rc"
}

# Does the catalog host resolve? A lookup while DNS is down can hang for the
# resolver's whole timeout, so it is bounded. With no getent it cannot be
# asked, and the one restart is how to find out.
gateway_catalog_host_resolves() {
  have getent || return 0
  timeout 5 getent hosts "$_GATEWAY_CATALOG_HOST" >/dev/null 2>&1
}

# The ids /v1/models serves every client but omp, one per line, sorted; read
# with the key that is there, never minting one. A pool's <pool>/<id> counts
# as <id>: applying pools (cel gateway pools --apply) turns every bare claude
# id into pool ids, which is the same catalog served under another name, not
# lost models to restart the gateway for.
_gateway_served_ids() {
  local js
  js="$(gateway_models_json_existing 2>/dev/null)" || return 1
  jq -r --arg p "$GATEWAY_OMP_PREFIX/" --argjson pools "$(_gateway_pool_names_json)" '
    .data[]? | .id // empty | select(startswith($p) | not)
    | if contains("/") and (split("/")[0] | IN($pools[])) then sub("^[^/]+/"; "") else . end' \
    <<<"$js" 2>/dev/null | LC_ALL=C sort -u
}

# THE GATEWAY RESTARTED THROUGH WHATEVER RUNS IT: its own user unit when one
# is active (a box may run cel-auth-gateway.service in place of the pane),
# else its box-service pane. The unit is asked under the suite only of a
# fixture's systemctl (CEL_SYSTEMD_DIR), never the live manager.
_gateway_unit_active() {
  if [ -n "${CEL_TESTING:-}" ] && [ -z "${CEL_SYSTEMD_DIR:-}" ]; then return 1; fi
  have systemctl && systemctl --user is-active --quiet cel-auth-gateway.service 2>/dev/null
}
_gateway_restart_cmd() {
  if _gateway_unit_active; then printf 'systemctl --user restart cel-auth-gateway.service'
  else printf 'cel services restart cel-auth-gateway'; fi
}
gateway_restart() { # -> the command it ran; on failure, with the last line it said
  local how out rc=0
  how="$(_gateway_restart_cmd)"
  if _gateway_unit_active; then
    out="$(systemctl --user restart cel-auth-gateway.service 2>&1)" || rc=$?
  else
    out="$(svc_restart "" cel-auth-gateway 2>&1)" || rc=$?
  fi
  if [ "$rc" -eq 0 ]; then printf '%s' "$how"; return 0; fi
  out="$(printf '%s\n' "$out" | sed 's/\x1b\[[0-9;]*m//g; s/^[[:space:]]*//' | grep -v '^$' | tail -n 1)"
  printf '%s, which failed: %s' "$how" "${out:-exit $rc}"
  return 1
}

_gateway_catalog_save() { # <ids, one a line> <the present run> <what it has served> <pools> [since restarted dns_said still_said looked] [gone, said]
  local f tmp; f="$(_gateway_catalog_file)"
  tmp="$(mktemp "$f.XXXXXX" 2>/dev/null)" || return 1
  if jq -Rn --arg run "$2" --arg h "$3" --arg p "$4" --argjson s "${5:-0}" --argjson r "${6:-0}" --argjson d "${7:-0}" --argjson x "${8:-0}" --argjson l "${9:-0}" --arg g "${10:-}" \
      '{ids: [inputs | select(length > 0)], run: $run, had: ($h | split("\n") | map(select(. != ""))), pools: $p}
       + (if $g != "" then {gone: ($g | split("\n"))} else {} end)
       + (if $s > 0 then {since: $s, restarted: $r, dns_said: $d, still_said: $x, looked: $l} else {} end)' \
      <<<"$1" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$f"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# Ids the gateway publishes for the first time are checked for capability data
# (see "capability data") on the tick that first sees them, and only then: one
# notice to the owner for those with none, never one per tick.
_gateway_catalog_new_ids_say() { # <newly served ids, one a line>
  local missing='[]' audit line
  if (have pi || [ -d "$(gateway_pi_dir)" ]) && audit="$(gateway_pi_models_audit_json 2>/dev/null)"; then
    missing="$(jq -c .missing <<<"$audit")"
  fi
  if (have "omp" || [ -d "$(gateway_omp_dir)" ]) && audit="$(gateway_omp_models_audit_json 2>/dev/null)"; then
    missing="$(jq -cs '.[0] + .[1]' <<<"$missing $(jq -c .missing <<<"$audit")")"
  fi
  missing="$(jq -c --arg new "$1" '[.[] | select(.id | IN($new | split("\n")[]))]' <<<"$missing")"
  [ "$missing" != '[]' ] || return 0
  line="$(gateway_models_missing_line "$missing")"
  printf 'say\twarn\tthe model gateway newly publishes %s\n' "$line"
  printf 'notice\t%s\t%s\n' "A newly published model has no capability data" "The model gateway newly publishes it: $line."
}

# WHILE THE OWNER'S CATALOG IS SET (gateway.models_catalog), once a day: the gateway takes no new model
# from upstream, so the steward says so; and the day upstream's catalog lists every model the owner's adds,
# it says the key can come off. State in <state>/models-catalog.json ({said: epoch}); the upstream catalog
# is read from CEL_GATEWAY_UPSTREAM_CATALOG_URL (default upstream's raw models.json; a file path also
# works), a URL bounded to 20 s.
_GATEWAY_UPSTREAM_CATALOG_URL=https://raw.githubusercontent.com/router-for-me/models/refs/heads/main/models.json
_gateway_catalog_ids() { jq -r '[.. | objects | .id? | strings] | unique[]' 2>/dev/null; }
_gateway_catalog_read_ids() { # <file or http(s) URL>
  case "$1" in
    http://*|https://*) curl -fsS -m 20 "$1" 2>/dev/null | _gateway_catalog_ids ;;
    *) _gateway_catalog_ids < "$1" 2>/dev/null ;;
  esac
}
gateway_models_catalog_tick() {
  local v f now="$EPOCHSECONDS" said ours up extra title="The model gateway reads the owner's catalog, not upstream's"
  v="$(gateway_models_catalog 2>/dev/null)" || return 0
  [ -n "$v" ] || { rm -f "$(gateway_state_dir)/models-catalog.json"; return 0; }
  f="$(gateway_state_dir)/models-catalog.json"
  local tried
  read -r said tried < <(jq -r '[.said // 0, .tried // 0] | map(floor) | @tsv' "$f" 2>/dev/null) || true
  [ $((now - ${said:-0})) -ge "${CEL_GATEWAY_CATALOG_SAY_S:-86400}" ] || return 0
  # a read that failed (no network) is tried again an hour later, not on every tick
  [ $((now - ${tried:-0})) -ge "${CEL_GATEWAY_CATALOG_RETRY_S:-3600}" ] || return 0
  ours="$(_gateway_catalog_read_ids "$v")"
  up="$(_gateway_catalog_read_ids "${CEL_GATEWAY_UPSTREAM_CATALOG_URL:-$_GATEWAY_UPSTREAM_CATALOG_URL}")"
  if [ -z "$ours" ] || [ -z "$up" ]; then
    jq -n --argjson s "${said:-0}" --argjson t "$now" '{said: $s, tried: $t}' > "$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f"
    printf 'say\twarn\tcould not read %s to compare gateway.models_catalog with upstream'"'"'s catalog - trying again in an hour\n' "$([ -z "$ours" ] && printf '%s' "$v" || printf "upstream's catalog")"
    return 0
  fi
  extra="$(LC_ALL=C comm -23 <(printf '%s\n' "$ours" | LC_ALL=C sort -u) <(printf '%s\n' "$up" | LC_ALL=C sort -u) | paste -sd, | sed 's/,/, /g')"
  if [ -z "$extra" ]; then
    printf 'say\tok\tupstream'"'"'s model catalog now lists every model in %s - gateway.models_catalog can come off\n' "$v"
    printf 'notice\t%s\t%s\n' "$title" "Upstream's model catalog now lists every model the owner's catalog ($v) adds. Remove gateway.models_catalog from $(cel_config_file) and run cel gateway refresh, so the gateway takes upstream's catalog again (and the models it adds from now on)."
  else
    printf 'say\twarn\tthe model gateway reads %s (gateway.models_catalog), not upstream'"'"'s catalog; upstream does not list %s yet\n' "$v" "$extra"
    printf 'notice\t%s\t%s\n' "$title" "The model gateway reads $v (gateway.models_catalog), so it takes no new model from upstream while that is set. Upstream does not list $extra yet; the steward says so once a day, and tells you the day it does, when the key can come off."
  fi
  jq -n --argjson s "$now" '{said: $s}' > "$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f"
}

# THE CUT APPLY'S MAIL (b309 a5): once per cut, keyed by the record's own time (applied_at of pools-applying.json). The steward records it
# only once the mailbox took it (gateway_callers_mailed), so a mail that was not taken is tried again at the next look. Which accounts were
# moved is read from the vault, each account against its pool: moved when its prefix is its pool.
_gwc_cut_mail() {
  local file at when vault moved notmoved text
  file="$(gateway_pools_applying_file)"
  at="$(jq -r '.applied_at // ""' "$file" 2>/dev/null)" || return 0
  [ -n "$at" ] || return 0
  when="$(date -d "$at" '+%Y-%m-%d %H:%M' 2>/dev/null)" || when="$at"
  # a record of its own: the mail about a cut re-apply must not make the one about the apply before it go out twice
  [ "$(jq -r '.cut_at // ""' "$(gateway_state_dir)/cut-said.json" 2>/dev/null)" != "$at" ] || return 0
  if ! vault="$(_gateway_pools_plan '{"pools":[]}' 2>/dev/null)"; then
    printf 'say\twarn\tthe accounts cannot be read, so which of them the cut apply moved is not known\n'
    vault='[]'
  fi
  moved="$(jq -r --argjson v "$vault" '[.accounts[] | . as $a | select(any($v[]; .id == $a.id and .prefix == $a.pool)) | $a.id] | join(", ")' "$file")"
  notmoved="$(jq -r --argjson v "$vault" '[.accounts[] | . as $a | select(any($v[]; .id == $a.id and .prefix == $a.pool) | not) | $a.id] | join(", ")' "$file")"
  text="The apply of the gateway pools that began at $when was cut off, and it has not been finished or undone since. Moved to their pools: ${moved:-none}. Not moved yet: ${notmoved:-none}. An old omp/ name still reaches each account not yet moved, whatever pool it belongs to, until the apply is finished or undone. Both ways out are the owner's to run, not core's: finish it with cel gateway pools --apply, or undo it with cel gateway pools --undo."
  printf 'mail\t%s\t%s\t%s\n' "cut $at" "Gateway pools: an apply was cut off" "$text"
  printf 'say\twarn\tan apply of the gateway pools was cut off at %s: core is told\n' "$when"
}

# THE STEWARD'S LOOK AT THE GATEWAY'S OTHER CALLERS (b286 a3, lib/gateway-callers.sh). Once pools are applied: the refusals before an
# account was picked since the apply, and the programs cel did not start that send Claude requests. Core is mailed once per apply, at
# the first refusal: the owner confirmed the programs by name before he applied. It prints say and notice lines, which the steward's step relays (as
# gateway_catalog_tick's do). Its record of what it mailed is callers-said.json, which holds no key. Before the apply it reads
# nothing and prints nothing: the step checks for the applied file before it starts this. A cut apply is the other case it looks at
# (_gwc_cut_mail, and the look reads nothing while an apply runs).
gateway_callers_tick() {
  local file at since keep box rep refused n requests names unread mailed=false text when title before
  title="Programs that call the gateway for Claude and that cel did not start"
  # A CUT APPLY is mailed at once, not at the hourly look; an apply or an undo that runs is not looked at until it ends.
  if gateway_pools_applying_cut; then _gwc_cut_mail; return 0; fi
  gateway_pools_locked && return 0
  file="$(gateway_pools_applied_file)"
  [ -f "$file" ] || return 0
  at="$(jq -r '.applied_at // ""' "$file" 2>/dev/null)" || at=""
  [ -n "$at" ] || return 0
  since="$(date -d "$at" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" || since=""
  [ -n "$since" ] || return 0
  keep="$(jq -r '(.pools // {}) | keys | join(" ")' "$file" 2>/dev/null)" || keep=""
  if ! box="$(_gateway_box_rows)"; then
    printf 'say\twarn\tcannot tell which programs are cel'"'"'s own: cel agent list cannot be read, so the gateway'"'"'s other callers are not looked at this time\n'
    return 0
  fi
  declare -F _gwc_report >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/gateway-callers.sh"
  rep="$(_gwc_report "$keep" "$since" "$box")" || return 0
  refused="$(jq -c '.refused_before_account // null' <<<"$rep")"
  n="$(jq -r '.count // 0' <<<"$refused")"
  names="$(jq -r '.programs[].name' <<<"$rep" | LC_ALL=C sort -u)"
  unread="$(jq -r '[.unread[].text] | join("; ")' <<<"$rep")"
  requests="$(jq -c '.requests // null' <<<"$rep")"
  if [ "$(jq -r '.applied_at // ""' "$(_gwc_said_file)" 2>/dev/null)" = "$at" ]; then
    mailed="$(jq -r '.mailed // false' "$(_gwc_said_file)")"
  fi
  if [ "$mailed" != true ] && [ "$n" -gt 0 ]; then
    when="$(date -d "$at" '+%Y-%m-%d %H:%M')"
    text="Since the pools were applied at $when, the gateway has refused $(_gwc_plural "$n" "Claude request") before an account was picked (the first at $(jq -r '.first' <<<"$refused"), the last at $(jq -r '.last' <<<"$refused")). The log does not tell which model a refused request named, nor which program sent it."
    before="$(_gwc_before_text "$requests" "$since")"; text+="${before:+ $before}"
    if [ -n "$names" ]; then
      text+=" These programs that cel did not start are running now and send Claude requests to the gateway: $(_gwc_program_list "$rep" "$names"). Their settings need a Claude model with a pool before it; cel does not change them."
    fi
    [ -z "$unread" ] || text+=" Cel cannot tell: $unread."
    printf 'mail\t%s\t%s\t%s\n' "$at" "$title" "$text"
    printf 'say\twarn\ttelling core about the gateway'"'"'s other Claude callers since the apply\n'
  fi
  [ -z "$unread" ] || printf 'say\twarn\tcannot tell about the gateway'"'"'s other callers: %s\n' "$unread"
}

# THE STEWARD'S RECORD THAT ITS MAIL WENT TO CORE for an apply. The look prints the mail (gateway_callers_tick); the steward writes this
# only once the mailbox took it, so a mail that failed is tried again.
gateway_callers_mailed() { # <applied at, UTC ISO>, or "cut <the cut apply's time>"
  local c
  if [ "${1#cut }" != "$1" ]; then
    c="$(gateway_state_dir)/cut-said.json"
    jq -nc --arg at "${1#cut }" '{cut_at: $at}' >"$c.tmp" && mv -f "$c.tmp" "$c"
    return
  fi
  declare -F _gwc_said_file >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/gateway-callers.sh"
  jq -nc --arg at "$1" '{applied_at: $at, mailed: true}' >"$(_gwc_said_file).tmp" && mv -f "$(_gwc_said_file).tmp" "$(_gwc_said_file)"
}

gateway_catalog_tick() {
  gateway_installed && gateway_ready || return 0
  gateway_models_catalog_tick
  _gateway_pools_moving && return 0
  local served pools run
  pools="$(_gateway_catalog_pools)"; run="$(_gateway_run_id)"
  served="$(_gateway_served_ids)" || return 0
  [ -n "$served" ] || return 0
  # begun, or begun and done, while the list was read: it is no measure of anything
  if _gateway_pools_moving || [ "$(_gateway_catalog_pools)" != "$pools" ]; then return 0; fi
  local st kept missing now="$EPOCHSECONDS" since restarted dns_said still_said looked
  st="$(jq -ce 'if type == "object" then . else empty end' "$(_gateway_catalog_file)" 2>/dev/null)" || st='{}'
  kept="$(jq -r '.ids // [] | .[] | strings' <<<"$st" | LC_ALL=C sort -u)"
  if [ -z "$kept" ] || [ "$(jq -r '.pools // ""' <<<"$st")" != "$pools" ]; then _gateway_catalog_save "$served" "$run" "$served" "$pools"; return 0; fi
  read -r since restarted dns_said still_said looked \
    < <(jq -r '[.since, .restarted, .dns_said, .still_said, .looked] | map(if type == "number" then floor else 0 end) | @tsv' <<<"$st")
  missing="$(LC_ALL=C comm -23 <(printf '%s\n' "$kept") <(printf '%s\n' "$served"))"
  # what the present run has served: a new run begins with what it serves now. A record from before the run was kept, or a run that
  # cannot be told, is taken for one that served them all, so nothing is restarted for it; the next start is told from it again.
  local ran had hold="" gone; ran="$(jq -r '.run // ""' <<<"$st")"; gone="$(jq -r '.gone // [] | .[]' <<<"$st" | LC_ALL=C sort -u)"
  # The record of what a run has served stays as it was while the run cannot be told (`hold`).
  if [ -z "$run" ]; then run="$ran"; had="$kept"; hold="$(jq -r '.had // [] | .[]' <<<"$st")"; [ -n "$ran" ] || hold="$kept"
  elif [ -z "$ran" ]; then had="$kept"
  elif [ "$run" = "$ran" ]; then had="$({ jq -r '.had // [] | .[]' <<<"$st"; printf '%s\n' "$served"; } | grep . | LC_ALL=C sort -u)"
  else had="$served"; fi
  hold="${hold:-$had}"
  if [ -z "$missing" ]; then
    { [ "${since:-0}" -eq 0 ] && [ -z "$gone" ]; } \
      || printf 'say\tok\tthe model gateway serves every model it served before again%s\n' \
        "$([ "${restarted:-0}" -gt 0 ] && printf ', after one restart')"
    local new; new="$(LC_ALL=C comm -13 <(printf '%s\n' "$kept") <(printf '%s\n' "$served"))"
    [ -z "$new" ] || _gateway_catalog_new_ids_say "$new"
    _gateway_catalog_save "$(printf '%s\n%s\n' "$kept" "$served" | LC_ALL=C sort -u)" "$run" "$hold" "$pools"
    return 0
  fi
  local lost host="$_GATEWAY_CATALOG_HOST" title="$_GATEWAY_CATALOG_TITLE"
  lost="$(grep -c . <<<"$missing") of the $(grep -c . <<<"$kept") models it served before ($(paste -sd, <<<"$missing" | sed 's/,/, /g'))"
  local cool never id_ why_ at_ words=""; cool="$(_gateway_catalog_cooldowns "$missing")"
  never="$(LC_ALL=C comm -23 <(printf '%s\n' "$missing") <({ printf '%s\n' "$had"; cut -f1 <<<"$cool"; } | grep . | LC_ALL=C sort -u))"
  if [ -z "$never" ]; then
    # the present run served each of them, or says itself why it is gone: no restart, and each name is said once
    if [ -n "$(LC_ALL=C comm -13 <(printf '%s\n' "$gone") <(printf '%s\n' "$missing"))" ]; then
      while IFS=$'\t' read -r id_ why_ at_; do
        [ -z "$id_" ] || words+="${words:+; }$id_: $why_${at_:+, tried again at $(date -d "${at_}Z" '+%Y-%m-%d %H:%M' 2>/dev/null || printf '%s UTC' "$at_")}"
      done <<<"$cool"
      local why="The gateway took them off itself: it does that when the provider refuses a model, or when every account for it is at its limit or switched off.${words:+ It says: $words.} They come back by themselves once an account can use them again, and a restart is no cure, so the steward does not restart it."
      [ -n "$words" ] || [ -n "$ran" ] || why="The steward cannot tell whether the gateway started anew since, so it does not restart it. If agents are refused on those models, restart it by hand: $(_gateway_restart_cmd)."
      printf 'say\twarn\tthe model gateway lacks %s - not restarted\n' "$lost"
      printf 'notice\t%s\t%s\n' "$title" "/v1/models lacks $lost. $why"
    fi
    # a loss before it that did want the one restart keeps its record: this one gives it no second
    _gateway_catalog_save "$kept" "$run" "$hold" "$pools" "$since" "$restarted" "$dns_said" "$still_said" "$looked" "$(printf '%s\n%s\n' "$gone" "$missing" | grep . | LC_ALL=C sort -u)"
    return 0
  fi
  [ "${since:-0}" -gt 0 ] || since="$now"
  lost="$(grep -c . <<<"$never") of the $(grep -c . <<<"$kept") models it served before ($(paste -sd, <<<"$never" | sed 's/,/, /g'))"
  if [ "${restarted:-0}" -eq 0 ]; then
    if gateway_catalog_host_resolves; then
      local how hrc=0
      restarted="$now"
      how="$(_gateway_catalog_restart "$pools")" || hrc=$?
      [ "$hrc" != 2 ] || return 0
      if [ "$hrc" = 0 ]; then
        printf 'mail\t%s\t%s\n' "The steward restarted the model gateway" "it started anew and came up without $lost, since it had not fetched its model catalog. It was restarted once ($how); requests that were running then were cut."
        printf 'say\tok\trestarted the model gateway once (%s): /v1/models lacked %s\n' "$how" "$lost"
        printf 'notice\t%s\t%s\n' "$title" "/v1/models lacked $lost. CLIProxyAPI fetches its model catalog only when it starts, and $host resolves again, so the steward restarted the gateway once ($how) to fetch it; agents on those models failed until then. It is not restarted again for this."
      else
        still_said=1
        printf 'say\terr\tthe model gateway lacks %s; its one restart failed: %s\n' "$lost" "$how"
        printf 'notice\t%s\t%s\n' "$title" "/v1/models lacks $lost, and the one restart the steward tries failed: $how. It is not tried again for this - restart the gateway by hand once you know why."
      fi
    elif [ "${dns_said:-0}" -eq 0 ] && [ $((now - since)) -ge "${CEL_GATEWAY_DNS_WAIT_S:-600}" ]; then
      dns_said=1
      printf 'say\twarn\tthe model gateway lacks %s, and %s has not resolved for %s minutes\n' "$lost" "$host" "$(((now - since) / 60))"
      printf 'notice\t%s\t%s\n' "$title" "The model gateway serves only the catalog built into cli-proxy-api: it lacks $lost. It started while $host did not resolve, and DNS has not come back in $(((now - since) / 60)) minutes. Agents on those models fail until it does. The gateway keeps serving what it has, and the steward restarts it once when $host resolves again."
    else
      printf 'say\twarn\tthe model gateway lacks %s - waiting for %s to resolve before restarting it\n' "$lost" "$host"
    fi
  elif [ "${still_said:-0}" -eq 0 ] && [ "${looked:-0}" -eq 0 ]; then
    # the first look after the restart: a gateway that came back moments ago
    # may still be loading its catalog. Nothing is kept or said until a tick
    # later finds it short too.
    looked="$now"
    printf 'say\twarn\tthe model gateway lacks %s just after its one restart - looking again next tick before keeping the shorter list\n' "$lost"
  elif [ "${still_said:-0}" -eq 0 ]; then
    still_said=1
    if gateway_catalog_host_resolves; then
      printf 'say\twarn\tafter one restart the model gateway still lacks %s; %s resolves, so that is the catalog now\n' "$lost" "$host"
      printf 'notice\t%s\t%s\n' "$title" "After one restart /v1/models still lacks $lost, and $host resolves, so the catalog itself lists fewer models now. The steward keeps the shorter list from here and does not restart the gateway for these again."
      _gateway_catalog_save "$(LC_ALL=C comm -23 <(printf '%s\n' "$kept") <(printf '%s\n' "$never"))" "$run" "$hold" "$pools" 0 0 0 0 0 "$gone"
      return 0
    fi
    printf 'say\twarn\tafter one restart the model gateway still lacks %s, and %s does not resolve\n' "$lost" "$host"
    printf 'notice\t%s\t%s\n' "$title" "After one restart /v1/models still lacks $lost, and $host does not resolve. The steward does not restart it again for this; once DNS works, restart it by hand: $(_gateway_restart_cmd)."
  fi
  _gateway_catalog_save "$kept" "$run" "$hold" "$pools" "$since" "$restarted" "$dns_said" "$still_said" "$looked" "$gone"
}

# --- the pi provider ------------------------------------------------------

# pi's agent dir. An AMBIENT PI_CODING_AGENT_DIR is deliberately not read here:
# omp reads that same variable, and a shell under an omp that carries it (a
# custom CEL_OMP_AGENT_DIR, or one launched before cel stopped exporting omp's
# default) holds omp's root - a pi launched from it would put its sessions
# in omp's tree, where omp's startup renames them from under the live process.
# A custom pi-only root is an explicit choice, spelled CEL_PI_AGENT_DIR (the
# twin of CEL_OMP_AGENT_DIR). Every consumer - the models writer, the child's
# environment, doctor - asks this function. The child is handed the answer
# only when it is not pi's own default (_run_launch_env).
gateway_pi_dir() { _agent_root_abs "${CEL_PI_AGENT_DIR:-$HOME/.pi/agent}"; }

# Register published gateway chat IDs; enrich capabilities only by exact ID.
# Anthropic uses the gateway root; Codex uses /v1 with openai-responses.
# Missing enrichment leaves Pi to its own defaults, never sibling-model caps.
# Provider family selection retains the existing canonical launch policy.
GATEWAY_CODEX_ID_RE='^(gpt-|codex-|o[0-9])'
gateway_codex_bare_id() { # <any spelling of a codex model id> -> the id the gateway publishes
  local id="$1"
  id="${id#ompgw/}"; id="${id#ompgw-codex/}"; id="${id#celgw-codex/}"
  id="${id#openai-codex/}"; id="${id#codex/}"; id="${id#openai/}"
  printf '%s' "$id"
}
gateway_codex_model_p() { # <model id> - 0 when it names a Codex-family model
  case "$(gateway_codex_bare_id "$1")" in gpt-*|codex-*|o[0-9]*) return 0 ;; esac
  return 1
}
# The omp route's spellings of one Claude id: celgw/omp/<id>, omp/<id>,
# anthropic/<id> and claude/<id> are all <id> (_profile_gateway_route_omp),
# and so is a pool's <pool>/<id> under either route (celgw/<pool>/<id>) once
# gateway.pools names that pool. A segment that names no configured pool is
# kept: it is not this id.
gateway_omp_bare_id() { # <model id> -> the bare id
  local id="$1"
  id="${id#"$GATEWAY_OMP_PROVIDER"/}"; id="${id#"$GATEWAY_OMP_PREFIX"/}"
  id="${id#anthropic/}"; id="${id#claude/}"
  case "$id" in */*) ! _gateway_is_pool "${id%%/*}" || id="${id#*/}" ;; esac
  printf '%s' "$id"
}
# EVERY SPELLING OF ONE MODEL ID, reduced to the id the provider serves: the
# Codex prefixes (gateway_codex_bare_id), pi's ompgw-claude/ and the omp
# route's. It erases the route: pair it with gateway_model_route to compare.
gateway_model_bare_id() { # <model id> -> the bare id
  local id; id="$(gateway_codex_bare_id "$1")"
  gateway_omp_bare_id "${id#ompgw-claude/}"
}
# The configured pool a gateway spelling names - celgw/<pool>/<id>,
# ompgw-claude/<pool>/<id> or <pool>/<id> - or nothing. Pools are the box
# config's gateway.pools; omp is no pool (it is the omp-scope route).
gateway_model_pool() { # <model spelling> -> pool name or nothing
  local id="$1"
  id="${id#"$GATEWAY_OMP_PROVIDER"/}"; id="${id#ompgw-claude/}"; id="${id#ompgw/claude/}"
  case "$id" in */*) ;; *) return 0 ;; esac
  ! _gateway_is_pool "${id%%/*}" || printf '%s' "${id%%/*}"
}
# THE ROUTE AND ID A MODEL SPELLING NAMES, for "is this the same model": the
# same id over another route is another model. Every spelling the gateway
# owns is `gateway` - omp's celgw/ and celgw-codex/, pi's ompgw/,
# ompgw-claude/ and ompgw-codex/, and the gateway's own omp/-prefixed ids -
# and a pool's is `gateway:<pool>` (celgw/work/<id>, ompgw-claude/work/<id>,
# work/<id>): the same id from another pool is served by other accounts. A
# direct provider is itself: anthropic/, openai-codex/, openrouter/... A
# spelling that names no provider - a bare id, or claude/<id>, a model
# family - is route `-`, which proves no route.
gateway_model_route() { # <model spelling> -> route<TAB>bare id
  local s="$1" route pool
  case "$s" in
    "$GATEWAY_OMP_PROVIDER"/*|"$GATEWAY_OMP_PROVIDER"-codex/*|ompgw/*|ompgw-claude/*|ompgw-codex/*|"$GATEWAY_OMP_PREFIX"/*)
      route=gateway ;;
    claude/*) route=- ;;
    */*) if _gateway_is_pool "${s%%/*}"; then route=gateway; else route="${s%%/*}"; s="${s#*/}"; fi ;;
    *) route=- ;;
  esac
  if [ "$route" = gateway ]; then pool="$(gateway_model_pool "$s")"; route="gateway${pool:+:$pool}"; fi
  printf '%s\t%s' "$route" "$(gateway_model_bare_id "$s")"
}
gateway_pi_provider_for_model() { # <model id>
  local id="${1#ompgw/}"
  case "$id" in */*) ! _gateway_is_pool "${id%%/*}" || id="${id#*/}" ;; esac
  case "$id" in claude/*|claude-*) printf 'ompgw-claude'; return 0 ;; esac
  if gateway_codex_model_p "$1"; then printf 'ompgw-codex'; else printf 'ompgw'; fi
}

# New providers carry environment resolvers, never literal credentials or session
# identities. Existing providers retain their own resolvers on a metadata refresh.
#
# CONCURRENT LAUNCHES AND A REFRESH PUBLISH INTO ONE FILE. read -> merge -> rename
# without a lock loses one writer's update. Every models writer therefore runs
# its whole read-merge-rename under an exclusive flock on a sibling `<file>.lock`,
# on the SYMLINK-RESOLVED path (the rename must replace the target, not the
# link) and keeps the existing file's mode.
_gateway_locked_publish() { # <file> <function> <args...> - function gets <real path> first
  local f="$1" fn="$2" real; shift 2
  real="$(readlink -f "$f" 2>/dev/null)" || real="$f"
  [ -n "$real" ] || real="$f"
  mkdir -p "$(dirname "$real")" || return 1
  ( flock -x 9 || exit 1; "$fn" "$real" "$@" ) 9>"$real.lock"
}

# --- capability data: one source, never defaults ---------------------------
#
# Every Claude and Codex id the gateway publishes is registered for Pi and omp
# WITH its context window, max output, reasoning and thinking levels, all from
# ONE source: OMP's model cache (<omp agent dir>/models.db), its newest
# authoritative anthropic and openai-codex rows (tools/omp-model-cache.mjs).
# Pi's installed catalog adds only Pi's own wire settings for the same exact
# id. The gateway's /v1/models states no capabilities, and no id ever borrows
# a neighbouring model's.
#
# An id with no data is NEVER registered (Pi and omp would give it their
# defaults: 128K, 16K output, no thinking - an agent on it silently thinks
# less and overflows), and existing entries are kept exactly as they are. A
# refresh that leaves such an id exits 3 naming it, and doctor says the same
# line - unless the owner listed the id under
# gateway.models_without_capabilities in the box config: a model no source
# on this box describes, left out on purpose. Doctor reports those once, as
# the owner's choice, and names any listed id the gateway no longer publishes.
GATEWAY_IMAGE_ID_RE='^(gpt-image([-.]|$)|chatgpt-image([-.]|$)|dall-e([-.]|$))'

# THE THINKING EFFORTS omp's models.yml may carry. omp 19.4.11 refuses the WHOLE
# file, and so turns off every custom provider, for any other value: its schema
# error names exactly these six. A catalog's other effort (`persistent`, a Codex
# level no client selects) is dropped by the omp writer, with its effortMap key,
# and a refresh names each id that lost one. Pi's writer already keeps only
# THINKING_EFFORTS (tools/omp-model-cache.mjs clientEfforts), so Pi is not exposed.
GATEWAY_OMP_EFFORTS='["minimal","low","medium","high","xhigh","max"]'

# The omp check (_gateway_omp_refusal) is bounded per omp binary, in seconds, and a
# publish takes _GATEWAY_OMP_PUBLISH_TRIES lock-free checks before one under the lock (b223).
_GATEWAY_OMP_CHECK_SECS=10
_GATEWAY_OMP_PUBLISH_TRIES=5

# gateway.models_without_capabilities: bare ids, a YAML list or a comma or
# space separated string. A JSON array.
gateway_models_without_caps_json() {
  local v; v="$(cel_config_get_json gateway models_without_capabilities 2>/dev/null)" || v=""
  jq -c '[(if type == "array" then .[] elif type == "string" then splits("[,\\s]+") else empty end)
    | strings | select(length > 0)] | unique' <<<"${v:-null}" 2>/dev/null || printf '[]'
}

gateway_caps_source() { printf "OMP's model cache %s (its newest authoritative anthropic and openai-codex rows)" "$(gateway_omp_dir)/models.db"; }

# THE ONE LINE for published ids with no capability data, from any number of
# [{id, reason}] arrays (Pi's and omp's): which ids, and what to do.
gateway_models_missing_line() { # <missing json>...
  local ids n
  ids="$(printf '%s\n' "$@" | jq -rs '[.[][]?.id] | unique | join(", ")')" || return 1
  [ -n "$ids" ] || return 0
  n="$(printf '%s\n' "$@" | jq -s '[.[][]?.id] | unique | length')"
  printf 'no capability data for %s published model(s): %s - not registered, existing entries kept. Start omp once so its catalog refreshes, then cel gateway refresh; if you never use it, add it to gateway.models_without_capabilities in %s\n' \
    "$n" "$ids" "$(cel_config_file)"
}

# 3 when a refresh (GATEWAY_PI_WRITE=refresh|metadata) left a published id
# without data; a launch writes what has data and never fails for the rest.
_gateway_missing_rc() { # <missing json>
  [ "${GATEWAY_PI_WRITE:-launch}" != launch ] || return 0
  [ "$(jq 'length' <<<"$1")" -eq 0 ] || return 3
}

# Credential-blind metadata from the exact installed Pi distribution joined
# with the OMP cache above, for exact ids only.
gateway_pi_catalog_json() {
  if [ -n "${CEL_TESTING:-}" ]; then
    if [ -n "${CEL_PI_CODEX_CATALOG_FILE:-}" ]; then cat "$CEL_PI_CODEX_CATALOG_FILE"; else printf '[]\n'; fi
    return
  fi
  local exe real db
  exe="$(command -v pi)" || return 1
  real="$(readlink -f "$exe")" || return 1
  if [ "${real##*/}" = mise ]; then
    exe="$(mise which pi)" || return 1
    real="$(readlink -f "$exe")" || return 1
  elif grep -qF '# cel pi launcher' "$real" 2>/dev/null; then
    # the launcher's version: what a new pi launch runs (tools/pi/install.sh)
    real="$("$CEL_ROOT/tools/pi/install.sh" cli)" || return 1
  fi
  db="$(gateway_omp_dir)/models.db"
  if [ -f "$db" ]; then node "$CEL_ROOT/tools/pi/codex-catalog.mjs" "$real" "$db"
  else node "$CEL_ROOT/tools/pi/codex-catalog.mjs" "$real"; fi
}

# The last line a failed step printed on stderr: its {"error": ...} message,
# else the line itself, bounded. Never cached data - the Pi capability helper
# and the audit only report their own fixed messages, URLs and integer versions.
_gateway_stderr_cause() { # <stderr file> <fallback>
  local line
  line="$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n 1)"
  line="$(jq -er '.error | select(type == "string")' <<<"$line" 2>/dev/null || printf '%s' "$line")"
  line="$(printf '%s' "$line" | tr -d '\000-\037' | cut -c1-240)"
  printf '%s' "${line:-$2}"
}

# Discovery is the availability authority; the cache is the capability one.
# .models are the published chat ids WITH data, .missing those without (and
# not listed by the owner), .unregistered the listed ones without data,
# .omitted ids that are no chat model for Pi. A helper failure is LOUD: then
# every published id is missing, with its cause.
gateway_pi_models_audit_json() {
  local native published err cause="" omitted='[]'
  err="$(mktemp)" || return 1
  if native="$(gateway_pi_catalog_json 2>"$err")"; then
    omitted="$(jq -sc '[.[] | objects | .omitted // [] | .[]]' "$err" 2>/dev/null)" || omitted='[]'
  else
    cause="$(_gateway_stderr_cause "$err" 'the Pi capability helper failed without a message')"
    printf 'cel gateway: WARNING: Pi capability data unavailable (%s); published Claude/Codex chat IDs are not registered for Pi and existing entries are kept. Fix the cause, then cel gateway refresh\n' "$cause" >&2
    native='[]'
  fi
  rm -f "$err"
  published="$(gateway_models_json_existing)" || return 1
  jq -cn --argjson native "$native" --argjson published "$published" --arg codex_re "$GATEWAY_CODEX_ID_RE" --arg cause "$cause" \
      --arg image_re "$GATEWAY_IMAGE_ID_RE" --argjson omitted "$omitted" --argjson listed "$(gateway_models_without_caps_json)" \
      --arg source "$(gateway_caps_source), with Pi's installed catalog for Pi's own wire settings" \
      --argjson pools "$(_gateway_pool_names_json)" '
    if ($native | type) != "array" or ($published.data | type) != "array"
    then error("invalid Pi metadata or gateway model catalog") else . end |
    ($native | map(select(.api == "anthropic-messages" or .api == "openai-responses"))
      | map({key:.id,value:(with_entries(select(.key as $k |
          ["id","name","api","reasoning","input","contextWindow","maxTokens","thinkingLevelMap","compat"] | index($k))))})
      | from_entries) as $byid |
    ($omitted | map(select(type == "object" and (.id | type) == "string") | {key:.id,value:.reason}) | from_entries) as $why |
    (reduce $published.data[] as $m ([];
      if ($m.id | type) != "string" then error("gateway model ID is not a string")
      elif any(.[]; . == $m.id) then . else . + [$m.id] end)) as $ids |
    def image_only: test($image_re);
    # A pool id (<pool>/claude-..., once pools are applied) is the bare
    # id served by that pool: registered under its own id, with the bare
    # id'"'"'s metadata.
    def bare: if contains("/") and (split("/")[0] | IN($pools[])) then sub("^[^/]+/"; "") else . end;
    def pooled: bare != . and (bare | startswith("claude-") and (contains("/") | not));
    def chat_api:
      if pooled then "anthropic-messages"
      elif contains("/") or image_only then null
      elif startswith("claude-") then "anthropic-messages"
      elif test($codex_re) then "openai-responses"
      else null end;
    def nodata: chat_api != null and $byid[bare] == null;
    {source: $source,
     enrichment: (if $cause == "" then {available:true} else {available:false,cause:$cause} end),
     models: [$ids[] | . as $id | select(chat_api != null) | $byid[bare] | select(. != null) | . + {id:$id}],
     missing: ([$ids[] | select(nodata and (bare | IN($listed[]) | not)) | bare
               | {id:., reason:(if $cause != "" then $cause else ($why[.] // "not in the cache") end)}] | unique_by(.id)),
     unregistered: ([$ids[] | select(nodata and (bare | IN($listed[]))) | bare] | unique),
     omitted: [$ids[] | . as $id |
       if pooled then empty
       elif contains("/") then {id:$id,reason:"scoped or aliased model ID"}
       elif image_only then {id:$id,reason:"image-only model API is unsupported by Pi chat"}
       elif chat_api == null then {id:$id,reason:"no supported gateway chat transport"}
       else empty end]}'
}

# What the last pi or omp write found without data, [{id, reason}], for the
# refresh's one line; and the Pi audit doctor ran, for its capability lines.
GATEWAY_PI_MISSING='[]'
GATEWAY_OMP_MISSING='[]'
GATEWAY_PI_AUDIT=''

gateway_pi_models_write() { # [models.json path] - 3: a refresh left published ids without data
  local f="${1:-$(gateway_pi_dir)/models.json}" audit models
  GATEWAY_PI_MISSING='[]'
  audit="$(gateway_pi_models_audit_json)" || return 1
  models="$(jq -c .models <<<"$audit")" || return 1
  _gateway_locked_publish "$f" _gateway_pi_publish "$models" || return 1
  GATEWAY_PI_MISSING="$(jq -c .missing <<<"$audit")"
  _gateway_missing_rc "$GATEWAY_PI_MISSING"
}

# Narrow operator action: no service/config/account refresh or auth minting;
# no other client registry or native session histories are touched. --refresh
# exits 3 when a published id has no data (the line says which and what to do).
_gateway_pi_models_cmd() {
  local refresh=0 json=0 arg audit models rc=0
  for arg in "$@"; do
    case "$arg" in
      --refresh) refresh=1 ;;
      --json) json=1 ;;
      --list) ;;
      *) printf 'cel gateway pi-models: unknown argument %s\n' "$arg" >&2; return 2 ;;
    esac
  done
  audit="$(gateway_pi_models_audit_json)" || return 1
  if [ "$refresh" = 1 ]; then
    models="$(jq -c .models <<<"$audit")" || return 1
    GATEWAY_PI_WRITE=metadata _gateway_locked_publish "$(gateway_pi_dir)/models.json" _gateway_pi_publish "$models" || return 1
    GATEWAY_PI_WRITE=metadata _gateway_missing_rc "$(jq -c .missing <<<"$audit")" || rc=$?
  fi
  if [ "$json" = 1 ]; then
    jq --argjson refreshed "$([ "$refresh" = 1 ] && printf true || printf false)" '. + {refreshed:$refreshed}' <<<"$audit"
  else
    [ "$refresh" = 0 ] || printf 'Pi gateway model metadata refreshed; existing provider settings and legacy entries preserved.\n'
    jq -r '"source: \(.source)"' <<<"$audit"
    jq -r '.models[] | "\(.api)  \(.id)  context=\(.contextWindow) output=\(.maxTokens) reasoning=\(.reasoning)"' <<<"$audit"
    jq -r '.missing[] | "missing: \(.id) — \(.reason)"' <<<"$audit"
    jq -r '.unregistered[] | "unregistered by the owner'"'"'s choice: \(.) (gateway.models_without_capabilities)"' <<<"$audit"
    jq -r '.omitted[] | "omitted: \(.id) — \(.reason)"' <<<"$audit"
  fi
  [ "$rc" -eq 0 ] || printf 'cel gateway pi-models: %s' "$(gateway_models_missing_line "$(jq -c .missing <<<"$audit")")" >&2
  return "$rc"
}

# The read-merge-rename of the shared models.json, run UNDER the file lock with
# the symlink-resolved path (see _gateway_locked_publish).
_gateway_pi_publish() { # <real path> <models json>
  local f="$1" models="$2" tmp
  [ -f "$f" ] || ( umask 077; printf '{"providers":{}}' > "$f" )
  tmp="$(mktemp "$(dirname "$f")/.models.XXXXXX")"
  local claude_provider; claude_provider="$(gateway_pi_provider_for_model claude-sonnet-4-6)"
  # NON-DESTRUCTIVE BY DEFAULT. This writer runs at every gateway launch,
  # workers and reviewers alike, against ONE shared models.json that live
  # sessions have already read, so a launch must never rewrite capability
  # metadata under them. A launch ADDS ids that are missing and leaves every
  # existing model entry exactly as it is (existing fields win); ids no longer
  # published are kept, not deleted. Only an explicit refresh (cel gateway
  # refresh / cel update, GATEWAY_PI_WRITE=refresh) lets the catalog's fields
  # win - and even then nothing is removed. A write that would change nothing
  # is skipped entirely: no temp file, no rename, no mtime churn.
  local refresh=false metadata=false
  case "${GATEWAY_PI_WRITE:-launch}" in refresh) refresh=true ;; metadata) refresh=true; metadata=true ;; esac
  jq --argjson models "$models" --arg url "$(gateway_client_url)/v1" --arg root "$(gateway_client_url)" --arg claude_provider "$claude_provider" --argjson refresh "$refresh" --argjson metadata "$metadata" '
    def mm($old; $new):
      [ $new[] | . as $x | (($old // []) | map(select(.id == $x.id)) | .[0]) as $e
        | if $e == null then $x
          elif $refresh and ($x | has("contextWindow")) then ($e | del(.name,.reasoning,.input,.contextWindow,.maxTokens,.thinkingLevelMap,.compat)) + $x
          elif $refresh then $e + $x
          else $x + $e end ]
      + [ ($old // [])[] | select(.id as $i | ($new | map(.id) | index($i)) | not) ];
    # Metadata refresh changes models ONLY: all provider fields, including absent
    # resolvers, custom headers and base URLs, remain exactly as configured.
    def pblk($old; $new):
      if $metadata and $old != null then $old + {models:$new.models}
      else
        (if $refresh then ($old // {}) + ($new | del(.models)) else ($new | del(.models)) + ($old // {}) end)
        + { headers: (if $refresh then (($old.headers // {}) + $new.headers) else ($new.headers + ($old.headers // {})) end),
            models: $new.models }
      end;
    ([$models[] | select(.api == "openai-responses") | del(.api)]) as $codex
    | ([$models[] | select(.api == "anthropic-messages") | del(.api)]) as $claude
    | (.providers // {}) as $cur
    | .providers = ($cur
      + (if ($codex | length) > 0 then {
        "ompgw-codex": pblk($cur["ompgw-codex"]; {
          name: "cel gateway (codex, responses)",
          baseUrl: $url,
          apiKey: "$OMP_GATEWAY_TOKEN",
          api: "openai-responses",
          headers: { "x-session-id": "$CEL_SESSION_ID" },
          models: mm($cur["ompgw-codex"].models; $codex) }) } else {} end)
      + (if ($claude | length) > 0 then {
        ($claude_provider): pblk($cur[$claude_provider]; {
          name: "cel gateway (anthropic)",
          baseUrl: $root,
          apiKey: "$OMP_GATEWAY_TOKEN",
          api: "anthropic-messages",
          headers: { "x-session-id": "$CEL_SESSION_ID" },
          models: mm($cur[$claude_provider].models; $claude) }) } else {} end))' "$f" > "$tmp" || { rm -f "$tmp"; return 1; }
  if [ "$(jq -cS . "$tmp")" = "$(jq -cS . "$f")" ]; then rm -f "$tmp"; return 0; fi
  chmod --reference="$f" "$tmp" 2>/dev/null || true
  mv "$tmp" "$f"
}

# Is <provider>/<id> (the spelling a launch line carries) in pi's models.json?
gateway_pi_registered() { # <provider/id> [models.json]
  local m="$1" f="${2:-$(gateway_pi_dir)/models.json}"
  [ -s "$f" ] || return 1
  jq -e --arg p "${m%%/*}" --arg id "${m#*/}" \
    '[.providers[$p].models[]? | select(.id == $id)] | length > 0' "$f" >/dev/null 2>&1
}

# --- the omp provider -----------------------------------------------------
#
# omp's orchestrator reaches the gateway through ONE scoped pool: the claude
# accounts that carry CLIProxyAPI's per-credential `prefix: omp`. A prefixed
# account publishes `omp/<model>` beside its plain ids, a request for
# `omp/<model>` is served ONLY by prefixed accounts, and plain ids keep the
# whole vault - so other clients' pool is unchanged and `force-model-prefix`
# stays false. The personal account never carries the prefix, so omp can
# never be routed to it: an exhausted pool answers 429, it does not widen.
#
# The prefix is set THROUGH THE RUNNING GATEWAY (management PATCH
# /v0/management/auth-files/fields). CLIProxyAPI rewrites these files itself
# on every token refresh and keeps metadata it does not own across the
# rewrite; its PATCH serialises with that. A second writer on the vault is
# how a refresh would quietly drop the prefix or a token.
GATEWAY_OMP_PREFIX=omp
GATEWAY_OMP_PROVIDER=celgw

# omp's agent dir. omp reads PI_CODING_AGENT_DIR exactly as pi does, so an omp
# pane is pinned to this dir explicitly - otherwise a pi-oriented export would
# hand omp pi's directory and its models.yml would be written where omp never
# looks.
gateway_omp_dir() { _agent_root_abs "${CEL_OMP_AGENT_DIR:-$HOME/.omp/agent}"; }

# A root is pinned into the child by value, and the child runs in another cwd
# (a worktree): a relative root would mean a different directory there. Make it
# absolute against the launcher's cwd here, lexically (symlinks are resolved
# only by the overlap check, so the pinned path stays what the owner wrote).
_agent_root_abs() {
  case "$1" in /*) printf '%s' "$1" ;; *) realpath -m -s -- "$1" 2>/dev/null || printf '%s/%s' "$PWD" "$1" ;; esac
}

# pi and omp must never share session storage. omp's startup migrates every
# pi-style `--home-...--` directory under its root to a short name, with no
# liveness check, and pi never re-creates a vanished directory. So the two
# resolved roots, with symlinks and `..` resolved, must be disjoint: neither
# equal to the other nor inside it. Refuses; never moves, copies or rewrites.
_agent_root_real() { realpath -m -- "$1" 2>/dev/null || printf '%s' "$1"; }
agent_roots_check() { # [runtime]: 0 when disjoint, 1 with an actionable message
  local pi omp
  pi="$(_agent_root_real "$(gateway_pi_dir)")"; omp="$(_agent_root_real "$(gateway_omp_dir)")"
  case "$pi/" in "$omp"/*) ;; *) case "$omp/" in "$pi"/*) ;; *) pi="" ;; esac ;; esac
  if [ -z "$pi" ]; then
    # an ambient value that is not the resolved one is ignored, not obeyed
    if [ -n "${PI_CODING_AGENT_DIR:-}" ] && [ "${1:-}" = pi ] \
       && [ "$(_agent_root_real "$PI_CODING_AGENT_DIR")" != "$(_agent_root_real "$(gateway_pi_dir)")" ]; then
      printf 'note: ignoring inherited PI_CODING_AGENT_DIR (%s): pi uses %s. For a custom pi-only root set CEL_PI_AGENT_DIR.\n' \
        "$PI_CODING_AGENT_DIR" "$(gateway_pi_dir)" >&2
    fi
    return 0
  fi
  printf 'agent roots overlap: pi would use %s and OMP uses %s (after resolving symlinks). OMP renames pi-style session directories under its root when it starts, which silently breaks a running pi. Give pi its own directory: unset CEL_PI_AGENT_DIR (default %s) or point it somewhere that is not inside OMP'"'"'s root. Nothing was moved or changed.\n' \
    "$(_agent_root_real "$(gateway_pi_dir)")" "$(_agent_root_real "$(gateway_omp_dir)")" "$HOME/.pi/agent" >&2
  return 1
}

# The identities omp must never be served by: `gateway.omp_exclude` in the box
# config, comma- or space-separated. Lowercased; never printed.
_gateway_omp_exclusions() {
  cel_config_get gateway omp_exclude | tr 'A-Z,' 'a-z ' | tr -s ' ' '\n' | sed '/^$/d'
}

# One row per claude credential: { file, id, excluded, prefix, action }.
# action: add (pool account, unprefixed), keep (pool, prefixed), remove
# (EXCLUDED but prefixed - in omp's pool right now), none (excluded,
# unprefixed) or foreign (some other prefix - not ours, left alone).
# An account is excluded when an excluded address is in its filename OR
# anywhere in its JSON, so a renamed file cannot slip in. FAILS CLOSED with no
# exclusion configured: the pool would then be every claude account.
#
# Owner opt-in: `gateway.omp_include_all: true` (the literal word, nothing
# else) permits an EMPTY exclusion list, so every claude account - personal
# included - joins the omp pool. Precedence: configured exclusions ALWAYS win;
# the opt-in only lifts the empty-list refusal. Absent or any other value
# (yes, 1, on, typos) keeps the fail-closed refusal.
_gateway_omp_include_all() { [ "$(cel_config_get gateway omp_include_all)" = true ]; }

gateway_omp_scope_plan() {
  local ex; ex="$(_gateway_omp_exclusions)"
  if [ -z "$ex" ] && ! _gateway_omp_include_all; then
    c_err "no gateway.omp_exclude in $(cel_config_file) - the omp-scoped pool would include every claude account; set it to the personal address(es) first"
    return 1
  fi
  local d f base rows="" excluded e lc
  d="$(gateway_auth_dir)"
  for f in "$d"/*.json; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    case "$(jq -r '.type // empty' "$f" 2>/dev/null)" in
      claude) ;;
      "") case "$base" in claude-*) ;; *) continue ;; esac ;;
      *) continue ;;
    esac
    lc="$(printf '%s ' "$base"; jq -c . "$f" 2>/dev/null)"
    lc="$(printf '%s' "$lc" | tr 'A-Z' 'a-z')"
    excluded=false
    if [ -n "$ex" ]; then
      while IFS= read -r e; do
        case "$lc" in *"$e"*) excluded=true ;; esac
      done <<<"$ex"
    fi
    rows="$rows$(jq -c --arg file "$base" --argjson ex "$excluded" --arg want "$GATEWAY_OMP_PREFIX" '
      (.prefix // "") as $p
      | ($file | sub("^claude-"; "") | .[0:6]) as $id
      | { file: $file, id: $id, excluded: $ex, prefix: $p,
          action: (if $ex then (if $p == $want then "remove" else "none" end)
                   elif $p == $want then "keep" elif $p == "" then "add" else "foreign" end) }' "$f")
"
  done
  printf '%s' "$rows" | jq -sc '.'
}

# Prefixed pool accounts serving omp now.
gateway_omp_scoped_count() {
  local plan; plan="$(gateway_omp_scope_plan 2>/dev/null)" || { printf 0; return 1; }
  jq '[.[] | select(.action == "keep")] | length' <<<"$plan"
}

# Pass: an exclusion is configured (or the owner opted in with
# gateway.omp_include_all: true) and no excluded account carries the prefix.
gateway_omp_scope_check() {
  local plan; plan="$(gateway_omp_scope_plan)" || return 1
  local bad; bad="$(jq -r '[.[] | select(.action == "remove") | .id] | join(" ")' <<<"$plan")"
  if [ -n "$bad" ]; then
    c_err "excluded claude account(s) $bad carry the '$GATEWAY_OMP_PREFIX' prefix - cel gateway omp-scope --apply"
    return 1
  fi
  return 0
}

# One management PATCH per change, key on stdin. Excluded accounts are only
# ever UN-prefixed; nothing outside claude is touched.
gateway_omp_scope_apply() {
  local plan; plan="$(gateway_omp_scope_plan)" || return 1
  local mk; mk="$(_gateway_mgmt_key)"
  [ -n "$mk" ] || { c_err "no management key - cel gateway install"; return 1; }
  local row file id action want body rc=0
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    file="$(jq -r .file <<<"$row")"; id="$(jq -r .id <<<"$row")"; action="$(jq -r .action <<<"$row")"
    case "$action" in add) want="$GATEWAY_OMP_PREFIX" ;; remove) want="" ;; *) continue ;; esac
    body="$(jq -nc --arg n "$file" --arg p "$want" '{name: $n, prefix: $p}')"
    # curl_direct (lib/common.sh): the management key never goes to a proxy
    if printf 'Authorization: Bearer %s\n' "$mk" \
        | curl_direct -sf -m 10 -X PATCH -H @- -H 'Content-Type: application/json' \
            -d "$body" "$(gateway_url)/v0/management/auth-files/fields" >/dev/null 2>&1; then
      c_ok "claude $id: $action prefix '$GATEWAY_OMP_PREFIX'"
    else
      c_err "claude $id: management PATCH failed (is the gateway up? cel gateway status)"; rc=1
    fi
  done < <(jq -c '.[]' <<<"$plan")
  return "$rc"
}

# omp's own resolved catalog for one provider: the family's newest
# authoritative models.db row (tools/omp-model-cache.mjs, the one source), []
# when there is none yet. The thinking MODE is only here (`omp models --json`
# flattens it to levels), and copying it is what keeps the profile's thinking
# level meaning the same thing through the gateway as it does direct.
# `anthropic` for the Claude block, `openai-codex` for the Codex block. A
# refusal exits 1 with {"error": ...} on stderr.
# CEL_OMP_CATALOG_FILE / CEL_OMP_CODEX_CATALOG_FILE are TEST SEAMS (the file
# stands in for the database), honoured only under CEL_TESTING.
gateway_omp_catalog_json() { # [provider-id: anthropic|openai-codex]
  local prov="${1:-anthropic}" seam=""
  if [ -n "${CEL_TESTING:-}" ]; then
    case "$prov" in
      anthropic) seam="${CEL_OMP_CATALOG_FILE:-}" ;;
      openai-codex) seam="${CEL_OMP_CODEX_CATALOG_FILE:-}" ;;
    esac
    [ -z "$seam" ] || { cat "$seam"; return; }
  fi
  node "$CEL_ROOT/tools/omp-model-cache.mjs" "$(gateway_omp_dir)/models.db" "$prov"
}

# omp's blocks from the published ids and the two catalogs: {claude, codex,
# missing, unregistered, cause, anthropic_entries}, by the rules at
# "capability data" above. An entry counts as data when it is a chat model
# with a positive context window and max output, a reasoning flag and, when it
# reasons, thinking efforts.
_gateway_omp_blocks_json() { # <published json> <anthropic catalog> <codex catalog> <cause>
  jq -c --argjson cat "$2" --argjson codex "$3" --arg cause "$4" \
      --argjson pre "$(_gateway_pool_names_json | jq -c --arg p "$GATEWAY_OMP_PREFIX" '[$p] + .')" \
      --argjson efforts "$GATEWAY_OMP_EFFORTS" --arg k "$GATEWAY_OMP_PROVIDER" \
      --argjson listed "$(gateway_models_without_caps_json)" --arg re "$GATEWAY_CODEX_ID_RE" --arg image_re "$GATEWAY_IMAGE_ID_RE" \
      --arg url "$(gateway_client_url)" '
    def data: type == "object" and (.id | type) == "string" and ((.type // .kind // "chat") == "chat")
      and (.contextWindow | type) == "number" and .contextWindow > 0
      and (.maxTokens | type) == "number" and .maxTokens > 0 and (.reasoning | type) == "boolean"
      and (if .reasoning then ((.thinking.efforts? // []) | length) > 0 else true end);
    # THE EFFORTS OMP READS. An effort outside GATEWAY_OMP_EFFORTS goes, with its
    # effortMap key, before any row counts as data; `dropped` names each one.
    def writable: if (.thinking | type) == "object" and (.thinking.efforts | type) == "array"
      then .thinking |= (.efforts |= map(select(IN($efforts[])))
        | if (.effortMap | type) == "object"
          then .effortMap |= with_entries(select(.key | IN($efforts[])))
            | if .effortMap == {} then del(.effortMap) else . end
          else . end)
      else . end;
    def bad_efforts: if (.thinking | type) == "object" and (.thinking.efforts | type) == "array"
      then [.thinking.efforts[] | select(IN($efforts[]) | not)] else [] end;
    def rawmap($c): if ($c | type) == "array" then $c | map(select(type == "object" and (.id | type) == "string") | {key: .id, value: .}) | from_entries else {} end;
    def byid($c): if ($c | type) == "array" then $c | map(writable | select(data) | {key: .id, value: .}) | from_entries else {} end;
    byid($cat) as $claude_by | byid($codex) as $codex_by
    | rawmap($cat) as $raw_claude | rawmap($codex) as $raw_codex
    | ([$raw_claude[], $raw_codex[]] | map(select(data) | .id)) as $raw_ok
    | [(.data // [])[] | .id | strings] as $ids
    | [$ids[] | select(split("/") | length == 2 and (.[0] | IN($pre[])) and (.[1] | startswith("claude")))] as $claude_ids
    | [$ids[] | select(test($re) and (contains("/") | not) and (test($image_re) | not))] as $codex_ids
    | ([$claude_ids[] | split("/")[1] | select($claude_by[.] == null)] + [$codex_ids[] | select($codex_by[.] == null)] | unique) as $nodata
    | { claude: { name: "cel gateway (omp-pool)", baseUrl: $url, api: "anthropic-messages",
          apiKey: "OMP_GATEWAY_TOKEN", headers: { "x-session-id": "CEL_SESSION_ID" },
          models: [ $claude_ids[] | . as $full | $claude_by[split("/")[1]] | select(. != null)
            | { id: $full }
              + (with_entries(select(.key | IN("name","reasoning","input","contextWindow","maxTokens","cost","tokenizer"))))
              + (if .thinking then {thinking: (.thinking | with_entries(select(.key | IN("mode","efforts","supportsDisplay"))))} else {} end) ] },
        codex: { name: "cel gateway (codex, responses)", baseUrl: ($url + "/v1"), api: "openai-responses",
          apiKey: "OMP_GATEWAY_TOKEN", headers: { "x-session-id": "CEL_SESSION_ID" },
          models: [ $codex_ids[] | . as $id | $codex_by[$id] | select(. != null)
            | { id: $id } + with_entries(select(.key | IN("name","reasoning","input","contextWindow","maxTokens","cost","thinking"))) ] },
        missing: [ $nodata[] | select(IN($listed[]) | not)
          | {id: ., reason: (if $cause != "" then $cause elif IN($raw_ok[]) then "no thinking effort omp reads" else "not in the cache" end)} ],
        unregistered: [ $nodata[] | select(IN($listed[])) ],
        dropped: ([$claude_ids[] as $full | ($full | split("/")[1]) as $i | $raw_claude[$i] | select(. != null)
            | bad_efforts as $b | select($b | length > 0) | {provider: $k, id: $full, efforts: $b}]
          + [$codex_ids[] as $i | $raw_codex[$i] | select(. != null)
            | bad_efforts as $b | select($b | length > 0) | {provider: ($k + "-codex"), id: $i, efforts: $b}]),
        cause: $cause, anthropic_entries: (if ($cat | type) == "array" then $cat | length else 0 end) }' <<<"$1"
}

# omp's audit: the blocks it would write, nothing written.
gateway_omp_models_audit_json() { # [catalog json file] [codex catalog json file]
  local cat_file="${1:-}" codex_file="${2:-}" raw catalog codex_catalog err cause=""
  raw="$(_gateway_models_json_raw)" || return 1
  err="$(mktemp)" || return 1
  if [ -n "$cat_file" ]; then catalog="$(cat "$cat_file")"
  elif ! catalog="$(gateway_omp_catalog_json anthropic 2>"$err")"; then
    cause="$(_gateway_stderr_cause "$err" "omp's model cache could not be read")"; catalog='[]'
  fi
  if [ -n "$codex_file" ]; then codex_catalog="$(cat "$codex_file")"
  elif ! codex_catalog="$(gateway_omp_catalog_json openai-codex 2>"$err")"; then
    cause="$(_gateway_stderr_cause "$err" "omp's model cache could not be read")"; codex_catalog='[]'
  fi
  rm -f "$err"
  _gateway_omp_blocks_json "$raw" "${catalog:-[]}" "${codex_catalog:-[]}" "$cause"
}

# Merge the gateway's providers into omp's models.yml (omp 18.11 schema):
#   celgw        Claude, one model per `omp/<id>` - and, once gateway.pools
#                names pools, per `<pool>/<id>` - the gateway publishes, with
#                omp's catalog entry for the bare <id>.
#   celgw-codex  Codex over `openai-responses`, every Codex-family chat id the
#                gateway publishes, versioned ids included, with omp's catalog
#                entry for the EXACT id.
# An id with no entry is not registered (see "capability data" above); the
# gateway's /v1/models states nothing to fall back on. apiKey and the session
# header are ENV NAMES, resolved by omp in the pane. A block with no models is
# not written, so a gateway that has Codex and no Claude pool yet still
# registers Codex. Published ids NONE of which has data (the cache lost them,
# or cannot be read) leave the file exactly as it is: entries an earlier
# refresh wrote stay, so a launch on one still starts, and the ids are
# reported. The call fails only when the gateway publishes nothing for omp. A
# refresh that leaves published ids without data returns 3.
gateway_omp_models_write() { # [models.yml] [catalog json file] [codex catalog json file]
  local f="${1:-$(gateway_omp_dir)/models.yml}" blocks cause claude_block codex_block n_claude n_codex
  GATEWAY_OMP_MISSING='[]'
  blocks="$(gateway_omp_models_audit_json "${2:-}" "${3:-}")" || return 1
  GATEWAY_OMP_MISSING="$(jq -c .missing <<<"$blocks")"
  cause="$(jq -r .cause <<<"$blocks")"
  if [ "${GATEWAY_PI_WRITE:-launch}" = refresh ] && [ "$(jq '.dropped | length' <<<"$blocks")" -gt 0 ]; then
    c_warn "omp: dropped a thinking effort the omp 19.4.11 reader refuses (its whole models.yml would be refused): $(jq -r '[.dropped[] | "\(.provider)/\(.id) \(.efforts | join(","))"] | join("; ")' <<<"$blocks")"
  fi
  claude_block="$(jq -c .claude <<<"$blocks")"; codex_block="$(jq -c .codex <<<"$blocks")"
  n_claude="$(jq '.models | length' <<<"$claude_block")"
  n_codex="$(jq '.models | length' <<<"$codex_block")"
  if [ "$n_claude" -eq 0 ] && [ "$n_codex" -eq 0 ]; then
    if [ "$(jq '.missing + .unregistered | length' <<<"$blocks")" -gt 0 ]; then
      [ "${GATEWAY_PI_WRITE:-launch}" != launch ] || [ "$GATEWAY_OMP_MISSING" = '[]' ] \
        || c_warn "omp: $(gateway_models_missing_line "$GATEWAY_OMP_MISSING")"
      _gateway_missing_rc "$GATEWAY_OMP_MISSING"; return
    fi
    if [ -n "$cause" ]; then
      c_err "omp's model cache could not be read: $cause"
    elif [ "$(jq .anthropic_entries <<<"$blocks")" -eq 0 ]; then
      c_err "no anthropic catalog in $(gateway_omp_dir)/models.db - omp's catalog is built the first time it starts"
    else
      c_err "the gateway publishes no omp/claude model in omp's catalog and no Codex model - cel gateway omp-scope"
    fi
    return 1
  fi
  _gateway_omp_publish "$f" "$claude_block" "$codex_block" "$n_claude" "$n_codex" || return 1
  _gateway_missing_rc "$GATEWAY_OMP_MISSING"
}

# omp's read-merge-rename, with the file lock held only for the reads and the
# rename. NON-DESTRUCTIVE like pi's writer: existing model entries keep their
# fields and ids no longer published are kept; only GATEWAY_PI_WRITE=refresh lets
# the catalog's fields win (nothing is ever removed). Provider-level fields (name,
# baseUrl, api, apiKey, headers) follow the same precedence: existing values win on
# launch, the plane's on refresh.
#
# THE ORDER (b223 follow-up). The candidate is built under the lock from the file
# as it is, then every running omp reads it with NO lock held (a check takes up to
# _GATEWAY_OMP_CHECK_SECS per binary, and another launch's write must not wait for
# that), then the rename happens under the lock only if the file still holds the
# bytes the candidate was built from. If it changed meanwhile the candidate is built
# again from the new file and checked again, so a write that landed in between is
# merged, never overwritten, and nothing is published that was not checked. A file
# that keeps changing for _GATEWAY_OMP_PUBLISH_TRIES builds gets one last try that
# builds, checks and renames under the lock, so a busy file still gets the write.
_gateway_omp_publish() { # <models.yml> <claude block> <codex block> <n claude> <n codex>
  local f="$1" real dir cand base n=0 rc=0
  shift
  real="$(readlink -f "$f" 2>/dev/null)" || real="$f"
  [ -n "$real" ] || real="$f"
  mkdir -p "$(dirname "$real")" || return 1
  dir="$(dirname "$real")"
  cand="$(mktemp "$dir/.models.cand.XXXXXX")" || return 1
  base="$(mktemp "$dir/.models.base.XXXXXX")" || { rm -f "$cand"; return 1; }
  while :; do
    rc=0
    _gateway_locked_publish "$real" _gateway_omp_candidate "$cand" "$base" "$@" || rc=$?
    case "$rc" in
      0) ;;
      3) rc=0; break ;;          # unchanged: nothing to write
      *) break ;;
    esac
    _gateway_omp_validate "$cand" || { rc=1; break; }
    rc=0
    _gateway_locked_publish "$real" _gateway_omp_commit "$cand" "$base" || rc=$?
    [ "$rc" -eq 4 ] || break     # 0 published; anything else is an error
    n=$((n + 1))
    if [ "$n" -ge "$_GATEWAY_OMP_PUBLISH_TRIES" ]; then
      # other writers kept landing during the check: one last try builds, checks and
      # commits under the lock, so a busy file still gets this write (the others wait
      # for one bounded check instead of this one giving up)
      rc=0
      _gateway_locked_publish "$real" _gateway_omp_locked_cycle "$cand" "$base" "$@" || rc=$?
      [ "$rc" -ne 3 ] || rc=0
      break
    fi
  done
  rm -f "$cand" "$base"
  return "$rc"
}

# The candidate, under the file lock: <real path> <candidate> <base> <claude
# block> <codex block> <n claude> <n codex>. The base is a copy of the file it was
# built from (empty when there is none). rc 0 with the candidate written, 3 when
# the file would not change (nothing to write), 1 on error.
_gateway_omp_candidate() {
  local f="$1" cand="$2" base="$3" claude_block="$4" codex_block="$5" n_claude="$6" n_codex="$7" cur refresh=false
  [ "${GATEWAY_PI_WRITE:-launch}" = refresh ] && refresh=true
  if [ -e "$f" ]; then cp -- "$f" "$base" || return 1; else : >"$base"; fi
  cur='{}'; [ -s "$f" ] && cur="$(yq -c '. // {}' "$f")"
  jq --argjson c "$claude_block" --argjson x "$codex_block" --arg k "$GATEWAY_OMP_PROVIDER" --argjson nc "$n_claude" --argjson nx "$n_codex" --argjson refresh "$refresh" '
      def mm($old; $new):
        [ $new[] | . as $e0 | (($old // []) | map(select(.id == $e0.id)) | .[0]) as $e
          | if $e == null then $e0 elif $refresh then $e + $e0 else $e0 + $e end ]
        + [ ($old // [])[] | select(.id as $i | ($new | map(.id) | index($i)) | not) ];
      def blk($key; $b): (.providers[$key] // {}) as $o
        | (if $refresh then ($o + ($b | del(.models))) else (($b | del(.models)) + $o) end)
          + { headers: (if $refresh then (($o.headers // {}) + $b.headers) else ($b.headers + ($o.headers // {})) end),
              models: mm($o.models; $b.models) };
      .providers = ((.providers // {})
        + (if $nc > 0 then {($k): blk($k; $c)} else {} end)
        + (if $nx > 0 then {($k + "-codex"): blk($k + "-codex"; $x)} else {} end))' <<<"$cur" \
    | yq -y . >"$cand" || return 1
  # unchanged => no write (the file is shared with live sessions)
  if [ -s "$f" ] && [ "$(yq -cS . "$cand")" = "$(yq -cS . "$f")" ]; then return 3; fi
  chmod --reference="$f" "$cand" 2>/dev/null || true
}

# Build, check and commit in one hold of the lock: the publish's last try, when other
# writers kept changing the file during its checks. rc 0 published, 3 nothing to write.
_gateway_omp_locked_cycle() { # <real path> <candidate> <base> <claude block> <codex block> <n claude> <n codex>
  local f="$1" cand="$2"
  _gateway_omp_candidate "$@" || return $?
  _gateway_omp_validate "$cand" || return 1
  touch -- "$cand" && mv -- "$cand" "$f"
}

# The rename, under the file lock: <real path> <candidate> <base>. rc 4 when the
# file no longer holds the bytes the candidate was built from (a write landed while
# the candidate was checked), so the caller builds it again; nothing is replaced then.
_gateway_omp_commit() {
  local f="$1" cand="$2" base="$3"
  if [ -e "$f" ]; then cmp -s -- "$f" "$base" || return 4
  elif [ -s "$base" ]; then return 4; fi
  # stamped now: the file was built before its check, and a load failure omp logged meanwhile
  # must read as older than the file that replaced it (run_omp_failures compares the two)
  touch -- "$cand" && mv -- "$cand" "$f"
}

# THE CANDIDATE IS READ BY EVERY OMP THAT IS RUNNING, BEFORE IT REPLACES THE FILE.
# omp reloads models.yml on its own (every four hours, or when the file's mtime
# moves), and a file it refuses turns off EVERY custom provider until a good file
# is read: agents then fail with "No API key for provider" until they restart. So
# each distinct omp binary a live process runs reads the candidate alone
# (_gateway_omp_refusal). One refusal keeps the file as it is; with no omp
# running, the allow-list alone stands. CEL_PROC_ROOT is the process-table seam;
# under CEL_TESTING it is the only one read, so a test never reads the box's own
# omp processes.
_gateway_omp_validate() { # <candidate models.yml>
  local exe why
  while IFS= read -r exe; do
    [ -n "$exe" ] || continue
    if ! why="$(_gateway_omp_refusal "$1" "$exe")"; then
      c_err "refusing to publish $(gateway_omp_dir)/models.yml - the file stays as it was: $why"
      return 1
    fi
  done < <(_gateway_omp_binaries)
  return 0
}

# One /proc/<pid>/exe path per distinct running omp binary (its name is omp; a
# binary replaced under a running process still reads as omp).
_gateway_omp_binaries() {
  local proc="${CEL_PROC_ROOT:-/proc}" d p
  local -A seen=()
  if [ -n "${CEL_TESTING:-}" ] && [ -z "${CEL_PROC_ROOT:-}" ]; then return 0; fi
  for d in "$proc"/[0-9]*; do
    p="$(readlink "$d/exe" 2>/dev/null)" || continue
    p="${p% (deleted)}"
    [ "${p##*/}" = omp ] || continue
    [ -z "${seen[$p]:-}" ] || continue
    seen[$p]=1
    printf '%s/exe\n' "$d"
  done
}

# Whether one omp binary reads the candidate: prints nothing and returns 0 when
# it does; returns 1 and prints the reason (its version, its pid, what it said)
# when it refuses. It reads the candidate alone, in an empty agent dir and HOME,
# so its own state never lands in the owner's; each run is bounded at _GATEWAY_OMP_CHECK_SECS.
_gateway_omp_refusal() { # <candidate models.yml> <omp exe>
  local cand="$1" exe="$2" s rc=0 out err want have missing n why ver pid
  s="$(mktemp -d)" || { printf 'no temporary directory to read it in'; return 1; }
  mkdir -p "$s/agent" "$s/home"
  cp "$cand" "$s/agent/models.yml" || { rm -rf "$s"; printf 'the candidate could not be copied to read it'; return 1; }
  out="$(cd "$s/home" && PI_CODING_AGENT_DIR="$s/agent" HOME="$s/home" timeout "$_GATEWAY_OMP_CHECK_SECS" "$exe" models --json 2>"$s/err")" || rc=$?
  pid="${exe%/exe}"; pid="${pid##*/}"
  if [ "$rc" -ne 0 ]; then
    why="exited $rc: $(sed -n 1p "$s/err")"
  elif grep -q 'validation failed' "$s/err"; then
    why="warned that models.yml failed validation: $(grep -e 'validation failed' -e 'Schema error' "$s/err" | sed -n 1,2p | paste -sd' ' -)"
  elif ! printf '%s' "$out" | jq -e '.models | type == "array"' >/dev/null 2>&1; then
    why="printed no model list"
  else
    want="$(yq -c . "$cand" | jq -r '(.providers // {}) | to_entries[] | select(.key == "celgw" or .key == "celgw-codex")
      | .key as $p | (.value.models // [])[] | "\($p)/\(.id)"')"
    have="$(printf '%s' "$out" | jq -r '.models[] | "\(.provider)/\(.id)"')"
    missing="$(comm -23 <(printf '%s\n' "$want" | sed '/^$/d' | sort -u) <(printf '%s\n' "$have" | sed '/^$/d' | sort -u))"
    if [ -n "$missing" ]; then
      n="$(printf '%s\n' "$missing" | wc -l | tr -d ' ')"
      why="does not list $n of the celgw ids the candidate carries, e.g. $(sed -n 1p <<<"$missing")"
    fi
  fi
  if [ -z "${why:-}" ]; then rm -rf "$s"; return 0; fi
  ver="$(cd "$s/home" && HOME="$s/home" timeout "$_GATEWAY_OMP_CHECK_SECS" "$exe" --version 2>/dev/null | sed -n 1p)"
  rm -rf "$s"
  ver="${ver##*/}"
  printf 'omp %s (pid %s) %s' "${ver:-version unknown}" "$pid" "$why"
  return 1
}

# Is <provider>/<id> (the launch spelling) registered in omp's models.yml?
gateway_omp_registered() { # <provider/id> [models.yml]
  local m="$1" f="${2:-$(gateway_omp_dir)/models.yml}"
  [ -s "$f" ] || return 1
  yq -e --arg p "${m%%/*}" --arg id "${m#*/}" \
    '[.providers[$p].models[]? | select(.id == $id)] | length > 0' "$f" >/dev/null 2>&1
}

_gateway_omp_scope_cmd() { # [--check|--apply|--json]
  case "${1:-}" in
    --check) gateway_omp_scope_check && c_ok "omp-pool: $(gateway_omp_scoped_count) claude account(s), no excluded account prefixed" ;;
    --apply) gateway_omp_scope_apply ;;
    --json)  gateway_omp_scope_plan | jq -c 'map(del(.file))' ;;
    "")
      local plan; plan="$(gateway_omp_scope_plan)" || return 1
      jq -r '.[] | "  claude \(.id)  \(if .excluded then "excluded" else "pool" end)  prefix=\(if .prefix == "" then "-" else .prefix end)  -> \(.action)"' <<<"$plan" ;;
    *) die "cel gateway omp-scope: unknown option '$1' (--check, --apply, --json)" ;;
  esac
}

# --- named account pools --------------------------------------------------
#
# `gateway.pools` in the box config (never a repo): each pool a list of the
# account ids `cel gateway status` prints, plus `default_pool` and
# `default_overflow` - what a launch takes when its workspace is not on the map
# and its profile names no `pool:` or `overflow:` of its own - and
# `gateway.workspace_pools`, a map of workspace name to pool. A workspace on the
# map is STRICT: its launches bill its mapped pool, a launch that names another
# pool is refused by name, and it never overflows - the owner's rule, personal
# usage for his own agents and work usage for work's, is only true if no pool
# spills into another.
#
#   gateway:
#     pools:
#       work:     { accounts: [a1b2c3, d4e5f6] }
#       personal: { accounts: [0a1b2c] }
#     default_pool: personal
#     workspace_pools:
#       alpha: work
#
# Nothing here touches the gateway: the checks read the config, the vault's
# files and each registered workspace's workspace.yaml.
_GATEWAY_POOL_NAME_RE='^[a-z][a-z0-9-]*$'

# The config's own checks, with no workspace read: a launch can afford it, and
# gateway_pool_for runs it on every gated launch. One object: set, ok, pools
# ([{name, accounts: [{id, org, usable}]}]), default_pool, default_overflow,
# workspace_pools (the map, or null), faults and warnings, each {field, line}.
# Each fault names its field. rc 1 when the config file cannot be read.
_gateway_pools_base_json() {
  local f pools dp dov wp
  f="$(cel_config_file)"
  pools="$(cel_config_get_json gateway pools)" \
    && dp="$(cel_config_get_json gateway default_pool)" \
    && dov="$(cel_config_get_json gateway default_overflow)" \
    && wp="$(cel_config_get_json gateway workspace_pools)" \
    || { c_err "$f is unreadable, so gateway.pools is unknown"; return 1; }
  jq -nc --argjson acc "$(gateway_accounts_json)" --argjson P "${pools:-null}" \
      --argjson dp "${dp:-null}" --argjson dov "${dov:-null}" --argjson wp "${wp:-null}" \
      --argjson cp "$(_gateway_core_config_json)" \
      --arg re "$_GATEWAY_POOL_NAME_RE" '
    def fault($f; $m): {field: $f, line: "\($f): \($m)"};
    def n($k; $w): "\($k) \($w)\(if $k == 1 then "" else "s" end)";
    ($acc | map(select(.provider == "claude"))) as $cl
    | ($P | if type == "object" then to_entries else [] end) as $E
    | ([ if $P != null and ($P | type) != "object"
           then fault("gateway.pools"; "must be a map of pool name to { accounts: [...] }") else empty end,
         ($E[] | "gateway.pools.\(.key)" as $pf
           | if (.key | test($re) | not) then fault($pf; "a pool name is lowercase letters, digits and -, starting with a letter")
             elif .key == "omp" then fault($pf; "the name is reserved while the omp-scope pool (cel gateway omp-scope) exists")
             elif (.value | type) != "object" or (.value.accounts | type) != "array"
               then fault("\($pf).accounts"; "must be a list of account ids (cel gateway status lists them)")
             else empty end) ]) as $shape
    | [ $E[] | select((.key | test($re)) and .key != "omp") | .key as $k
        | (.value | objects | .accounts | arrays | to_entries[]) | {pool: $k, i: .key, v: .value} ] as $flat
    | (reduce $flat[] as $x ({seen: {}, faults: [], members: {}};
        "gateway.pools.\($x.pool).accounts[\($x.i)]" as $f
        | if ($x.v | type) != "string"
            then .faults += [fault($f; "\($x.v | tojson) is not an account id - quote it, YAML read it as a \($x.v | type)")]
          else ($x.v | ascii_downcase) as $id
          | ($cl | map(select(.id == $id))) as $hit
          | ($cl | map(select(.org == $id) | .id) | unique) as $org
          | if ($hit | length) == 0 then
              if ($org | length) > 0
                then .faults += [fault($f; "\u0027\($id)\u0027 is an organisation with \(n($org | length; "account")) (\($org | join(", "))) - name each")]
                else .faults += [fault($f; "\u0027\($id)\u0027 is no claude account in the vault (cel gateway status lists them)")] end
            elif ($hit | length) > 1 then .faults += [fault($f; "two vault files share account id \($id) (\($hit | length) files, org \($hit | map(.org) | unique | join(", "))) - keep one")]
            elif .seen[$id] then .faults += [fault($f; "\($id) is already in \(.seen[$id]) - an account belongs to one pool")]
            else .seen[$id] = $f | .members[$x.pool] += [$hit[0]] end
          end)) as $acc_check
    | ([$E[] | .key]) as $names
    | def dflt($k; $v):
        if $v == null then empty
        elif ($v | type) != "string" then fault("gateway.\($k)"; "must be a pool name")
        elif ($names | index($v)) == null then fault("gateway.\($k)"; "\u0027\($v)\u0027 is no pool in gateway.pools")
        else empty end;
      ([dflt("default_pool"; $dp), dflt("default_overflow"; $dov),
        (if $dp != null and $dp == $dov
           then fault("gateway.default_overflow"; "\u0027\($dov)\u0027 is gateway.default_pool itself - an overflow names another pool")
           else empty end)]) as $defaults
    | ([ if $wp == null then empty
         elif ($wp | type) != "object" then fault("gateway.workspace_pools"; "must be a map of workspace name to pool name")
         elif $P == null then fault("gateway.workspace_pools"; "maps workspaces to pools, but gateway.pools is not set")
         else ($wp | to_entries[]
           | if (.value | type) != "string" then fault("gateway.workspace_pools.\(.key)"; "must be a pool name")
             elif (.value as $v | $names | index($v)) == null then fault("gateway.workspace_pools.\(.key)"; "\u0027\(.value)\u0027 is no pool in gateway.pools")
             else empty end) end ]) as $wfaults
    | ([ if $cp == null then empty
         elif $P == null then fault("core.pool"; "names a pool, but gateway.pools is not set")
         elif ($names | index($cp)) == null then fault("core.pool"; "\u0027\($cp)\u0027 is no pool in gateway.pools")
         else empty end ]) as $cfaults
    | ($shape + $acc_check.faults + $defaults + $wfaults + $cfaults) as $faults
    | [ $E[] | select((.key | test($re)) and .key != "omp" and (.value | type) == "object" and (.value.accounts | type) == "array")
        | {name: .key, accounts: [($acc_check.members[.key] // [])[]
            | {id, org, usable: (.ok != false and .disabled != true)}]} ] as $pools
    | { set: ($P != null), ok: ($faults | length == 0), pools: $pools,
        default_pool: $dp, default_overflow: $dov,
        workspace_pools: (if $P == null then null else $wp end),
        faults: $faults,
        warnings: (if $P == null then [] else
          [ ($pools[] | select(.accounts | length > 0) | select([.accounts[] | .usable] | any | not)
              | {field: "gateway.pools.\(.name)", line: "gateway.pools.\(.name): no usable account (all disabled or need login)"}),
            ($cl[] | select($acc_check.seen[.id] == null)
              | {field: "gateway.pools", line: "claude account \(.id) (org \(.org)) is in no pool - it would serve any request; place it"}) ] end) }'
}

# The lines "<field><TAB><line>" saying a workspace's own settings (each
# profile's pool: and overflow:, the review block's pool: and overflow:)
# contradict its mapped pool; nothing for a setting unset or agreeing with the
# map. One jq over the workspace's files, whatever its number of profiles: the
# profiles as a launch reads them (workspace.local.yaml merged), the review
# block from workspace.yaml alone, as ws_review reads it. A profiles: that is
# not a map gives no profile lines (profile_names failed on it) and still the
# review's.
_gateway_pools_contradictions() { # <workspace> <wsdir> <mapped pool>
  local wf rf rc=0
  # the merged view and the committed file, each read through its descriptor (_yaml_pin)
  _yaml_pin _ws_effective_json "$2" || return 0
  wf="$_YAML_PIN_FD"
  _yaml_pin _yaml_json "$2/workspace.yaml" || { exec {wf}<&-; return 0; }
  rf="$_YAML_PIN_FD"
  jq -r --arg w "$1" --arg m "$3" --slurpfile r "/dev/fd/$rf" '
    def val($o; $k): ((try ($o[$k]) catch null) // "") | tostring;
    def line($tail; $what; $v): select($v != "" and $v != $m)
      | "workspace.\($w).\($tail)\tworkspace.\($w).\($tail): \($w)\u0027s agents bill pool \($m) (gateway.workspace_pools); \($what) \($v)";
    (try ('"$_WS_PROFILES"' | to_entries[]) catch empty | .key as $p | .value as $o
       | ("pool", "overflow") as $k | line("profiles.\($p).\($k)"; "profile \($p) names \($k)"; val($o; $k))),
    (("pool", "overflow") as $k | line("review.\($k)"; "review names \($k)"; val($r[0].review; $k)))' "/dev/fd/$wf" || rc=$?
  exec {wf}<&- {rf}<&-
  return "$rc"
}

# A PROFILE IN USE ON CLAUDE WITH NO `via: gateway` STOPS AN APPLY. Once
# the pools apply, every launch of such a profile is refused (lib/run.sh
# _run_box_login_refuse), so the owner is told here before he applies them. In
# use is what a launch of the workspace would name: a role binding (role_profiles
# at the top, or on a repos[] or products[] entry - a reviewer's or QA agent's is
# none, it runs on pi through the gateway whatever it names), a pipeline step's
# or recurring job's profile, or a lane's launch-profile. A profile that nothing
# names is declared, not in use, and is not listed. Prints one "field<TAB>line" per
# profile, for gateway_pools_json's unbilled list: it does not block a save, but
# `pools --apply` refuses until it is fixed. Reads only: the merged workspace, its
# pipelines and its lanes' files.
_gateway_claude_profile_unbilled() { # <workspace> <wsdir> -> the rows; a look that cannot run: its reason on stderr, rc 1
  local name="$1" wsdir="$2" wf extra="" f d p prod pn rc=0 rows field line
  # The merged workspace, read through its descriptor (_yaml_pin). Nothing the look reads may fail silently: each
  # read that fails is the look's reason, in plain words, and the look returns 1.
  _yaml_pin _ws_effective_json "$wsdir" || { echo "its settings cannot be merged" >&2; return 1; }
  wf="$_YAML_PIN_FD"
  if [ -e "$wsdir/.cel/pipelines" ] && [ ! -x "$wsdir/.cel/pipelines" -o ! -r "$wsdir/.cel/pipelines" ]; then
    echo "the .cel/pipelines folder cannot be listed" >&2; exec {wf}<&-; return 1
  fi
  for f in "$wsdir"/.cel/pipelines/*.yaml; do
    [ -f "$f" ] || continue
    pn="${f##*/}"; pn="${pn%.yaml}"
    rows="$(_yaml_with _yaml_json "$f" jq -r --arg p "$pn" '
      ((.steps // [])[]? | select(.profile) | [.profile, "a step of pipeline \($p)"]),
      ((.recurring // [])[]? | select(.profile) | [.profile, "a recurring job of pipeline \($p)"])
      | @tsv' 2>/dev/null)" || { echo "pipeline ${f##*/} cannot be read" >&2; exec {wf}<&-; return 1; }
    extra+="$rows"$'\n'
  done
  for d in "$wsdir"/.cel/solo/*/; do
    [ -d "$d" ] || continue
    if [ ! -x "$d" ] || [ ! -r "$d" ]; then
      prod="${d%/}"; echo "the ${prod#"$wsdir"/} folder cannot be listed" >&2; exec {wf}<&-; return 1
    fi
  done
  for d in "$wsdir"/.cel/solo/*/lane-*; do
    p=""
    [ -d "$d" ] || continue
    prod="${d%/lane-*}"; prod="${prod##*/}"
    _gateway_listable "$d" || { echo "the folder of lane $prod/${d##*/lane-} cannot be listed" >&2; exec {wf}<&-; return 1; }
    [ -s "$d/launch-profile" ] || continue
    if ! IFS= read -r p < "$d/launch-profile" && [ -z "$p" ]; then
      echo "the launch-profile of lane $prod/${d##*/lane-} cannot be read" >&2; exec {wf}<&-; return 1
    fi
    extra+="$p"$'\t'"a lane ($prod/${d##*/lane-}) launch-profile"$'\n'
  done
  # A binding's profile with no runtime: of its own runs on the runtime its launch
  # defaults to, which is ws_runtime orchestrator for every binding a launch takes
  # (run.sh: solo, orchestrator, lead, member and lane each take it, and
  # profile_resolve fills an empty runtime from it). A reviewer's binding is
  # excluded above, since it runs on pi. A profile nothing defines is no profile.
  # exec: every steward pass runs this for every workspace, and the capture would otherwise start a shell beside jq.
  rows="$(exec jq -r --arg w "$name" --arg extra "$extra" --arg dr "$(ws_runtime "$wsdir" orchestrator)" --slurpfile c "/dev/fd/$wf" '
    def binds($scope; $rp):
      ($rp // {}) | to_entries[] | select(.key != "reviewer" and .key != "qa") | [.value, "\($scope).\(.key)"];
    $c[0] as $ws
    | ($ws | ((.worker_profiles // {}) + (.profiles // {}))) as $P
    | [ binds("role_profiles"; $ws.role_profiles),
        (($ws.repos // [])[]? as $r | binds("repos[\($r.name)].role_profiles"; $r.role_profiles)),
        (($ws.products // [])[]? as $q | binds("products[\($q.name)].role_profiles"; $q.role_profiles)),
        ($extra | split("\n")[] | select(length > 0) | split("\t") | [.[0], .[1]]) ]
    | group_by(.[0])[]
    | (.[0][0]) as $pn
    | select($P[$pn] != null and ((($P[$pn].runtime // "") | if . == "" then $dr else . end) == "claude") and (($P[$pn].via // "") != "gateway"))
    | "workspace.\($w).profiles.\($pn)\tworkspace.\($w).profiles.\($pn): profile \($pn) runs claude on the box\u0027s own login (no via: gateway), and \($w) uses it (\(map(.[1]) | unique | join(", "))) - once pools apply its launches are refused; add via: gateway to profile \($pn)"' "/dev/fd/$wf" 2>/dev/null)" || rc=$?
  exec {wf}<&-
  [ "$rc" = 0 ] || { echo "its settings could not be checked for Claude billing" >&2; return 1; }
  # the line says which file the fix goes in: the one that names the profile (workspace.yaml, or workspace.local.yaml when only
  # the box's own file has it), so the owner is not left to find it
  [ -n "$rows" ] || return 0
  declare -F _run_profile_file >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/run.sh"
  while IFS=$'\t' read -r field line <&3; do
    [ -n "$field" ] || continue
    printf '%s\t%s in %s\n' "$field" "$line" "$wsdir/$(_run_profile_file "$wsdir" "${field##*.profiles.}")"
  done 3<<<"$rows"
  return 0
}

# A product agent that would launch on claude with no profile bound runs on the
# box's own login: profile resolution finds nothing, so the runtime is the
# workspace's orchestrator runtime (claude by default). Once pools apply, its
# launch is refused, so --check warns now and names the key to bind. It mirrors
# the launch: the bindings are read from the merged workspace in the order a
# product agent takes them (solo, then orchestrator; the product's own before the
# workspace's), and the runtime with ws_runtime, as cel_run_role does. A product is any
# ws_product_names lists: a declared one, or a bare repo, whose bindings are its repos[] entry's.
# A warning only - it does not stop an apply.
_gateway_product_unbound_warnings() { # <workspace> <wsdir> -> the rows; a look that cannot run: its reason on stderr, rc 1
  local name="$1" wsdir="$2" names pnames wf rc=0
  [ "$(ws_runtime "$wsdir" orchestrator)" = claude ] || return 0
  pnames="$(ws_product_names "$wsdir")" || { echo "its products cannot be listed" >&2; return 1; }
  names="$(jq -Rnc '[inputs | select(length > 0)]' <<<"$pnames")" || { echo "its products cannot be listed" >&2; return 1; }
  _yaml_pin _ws_effective_json "$wsdir" || { echo "its settings cannot be merged" >&2; return 1; }
  wf="$_YAML_PIN_FD"
  jq -nr --arg w "$name" --argjson names "$names" --slurpfile c "/dev/fd/$wf" '
    $c[0] as $ws
    | $names[] as $n
    | ([($ws.products // [])[]?, ($ws.repos // [])[]?] | map(select(.name == $n) | .role_profiles // {})) as $own
    | select(([$own[].solo, $own[].orchestrator, $ws.role_profiles.solo, $ws.role_profiles.orchestrator]
        | map(select(. != null and . != "")) | length) == 0)
    | "workspace.\($w).products[\($n)]\tworkspace.\($w).products[\($n)]: product \($n) would launch on claude with no profile bound, so it runs on the box\u0027s own login (outside every pool) - bind role_profiles.solo (or role_profiles.orchestrator) to a profile with via: gateway"' "/dev/fd/$wf" 2>/dev/null || rc=$?
  exec {wf}<&-
  [ "$rc" = 0 ] || { echo "its products could not be checked for Claude billing" >&2; return 1; }
  return 0
}

# A pipeline's shape, as its profile bindings are read: "" when it can be read, "is not a map" for a root that
# is not one, else the first step or list that is not. The look reads every step and recurring job.
_GATEWAY_PIPELINE_JQ='
  if . == null then ""
  elif type != "object" then "is not a map"
  else
    [
      (if (.steps != null) and ((.steps | type) != "array") then "steps is not a list (it is \(.steps | type))" else empty end),
      (if (.recurring != null) and ((.recurring | type) != "array") then "recurring is not a list (it is \(.recurring | type))" else empty end),
      ((if (.steps | type) == "array" then .steps else [] end) | to_entries[] | select(.value | type != "object") | "step \(.key + 1) is not a map"),
      ((if (.recurring | type) == "array" then .recurring else [] end) | to_entries[] | select(.value | type != "object") | "recurring job \(.key + 1) is not a map")
    ] | join("; ")
  end'

# A folder the look lists: readable and searchable. A glob over one that is not matches nothing, so it is checked first.
_gateway_listable() { [ -r "$1" ] && [ -x "$1" ]; }

# A WORKSPACE THAT CANNOT BE CHECKED. The pools' checks read each registered workspace's settings. When one
# of them cannot be read the check has not looked, and a clean answer would be a lie. Every read the looks make is
# covered here, and every reason found is named, joined by "; ". Returns 1 with the reasons when some read fails;
# the looks still run, since the keys that are sound can still be answered. Returns 2 with the reason when there
# is nothing to read at all (a missing folder, or a workspace.yaml that is missing or not YAML): the looks are
# skipped. Returns 0 and prints nothing when the workspace can be checked.
_gateway_settings_why() { # <wsdir>
  local wsdir="$1" fd shape f dir lane prod why=""
  [ -n "$wsdir" ] || { printf 'its registry entry names no folder'; return 2; }
  [ -d "$wsdir" ] || { printf 'its folder %s is missing' "$wsdir"; return 2; }
  [ -f "$wsdir/workspace.yaml" ] || { printf 'its folder has no workspace.yaml'; return 2; }
  _yaml_pin _yaml_json "$wsdir/workspace.yaml" || { printf 'its workspace.yaml cannot be read or parsed as YAML'; return 2; }
  fd="$_YAML_PIN_FD"; exec {fd}<&-
  # A broken workspace.local.yaml is no reason here: the merge drops it (with its own warning), and the launch
  # resolves from the same merged view, so what the check looked at is what would run. gateway_pools_json says it
  # as a warning.
  _yaml_pin _ws_effective_json "$wsdir" || { printf 'its workspace.yaml and workspace.local.yaml cannot be merged'; return 2; }
  fd="$_YAML_PIN_FD"; exec {fd}<&-
  if ! shape="$(_yaml_with _ws_effective_json "$wsdir" jq -r "$_GATEWAY_SHAPE_JQ" 2>/dev/null)"; then why="${why:+$why; }its settings cannot be read as a map"
  elif [ -n "$shape" ]; then why="${why:+$why; }$shape"; fi
  for dir in "$wsdir/.cel" "$wsdir/.cel/pipelines" "$wsdir/.cel/solo"; do
    [ -e "$dir" ] || continue
    _gateway_listable "$dir" || why="${why:+$why; }the ${dir#"$wsdir"/} folder cannot be listed"
  done
  for dir in "$wsdir"/.cel/solo/*/; do
    [ -d "$dir" ] || continue
    _gateway_listable "$dir" || { prod="${dir%/}"; why="${why:+$why; }the ${prod#"$wsdir"/} folder cannot be listed"; }
  done
  for f in "$wsdir"/.cel/pipelines/*.yaml; do
    [ -f "$f" ] || continue
    if ! _yaml_pin _yaml_json "$f"; then why="${why:+$why; }pipeline ${f##*/} cannot be read or parsed as YAML"; continue; fi
    fd="$_YAML_PIN_FD"; exec {fd}<&-
    if ! shape="$(_yaml_with _yaml_json "$f" jq -r "$_GATEWAY_PIPELINE_JQ" 2>/dev/null)"; then why="${why:+$why; }pipeline ${f##*/} cannot be read"
    else
      case "$shape" in
        "") ;;
        "is not a map") why="${why:+$why; }pipeline ${f##*/} is not a map" ;;
        *) why="${why:+$why; }pipeline ${f##*/}: $shape" ;;
      esac
    fi
  done
  for lane in "$wsdir"/.cel/solo/*/lane-*; do
    [ -d "$lane" ] || continue
    prod="${lane%/lane-*}"; prod="${prod##*/}"
    # a lane folder that cannot be opened hides its launch-profile: -s would read it as absent
    _gateway_listable "$lane" || { why="${why:+$why; }the folder of lane $prod/${lane##*/lane-} cannot be listed"; continue; }
    [ -s "$lane/launch-profile" ] || continue
    [ -r "$lane/launch-profile" ] \
      || why="${why:+$why; }the launch-profile of lane $prod/${lane##*/lane-} cannot be read"
  done
  [ -z "$why" ] || { printf '%s' "$why"; return 1; }
  return 0
}

# The settings' shape, as the pools' checks read it: each problem in words, joined; empty when none. A key
# named here is the one at fault, so the owner is told which key to look at, never a jq message.
_GATEWAY_SHAPE_JQ='
  def bad: . != null and (type != "object");
  def listed($k): if (.[$k] | type) == "array" then .[$k] else [] end;
  [
    (if (.role_profiles | bad) then "role_profiles is not a map (it is \(.role_profiles | type))" else empty end),
    (if .repos != null and (.repos | type) != "array" then "repos is not a list (it is \(.repos | type))" else empty end),
    (if .products != null and (.products | type) != "array" then "products is not a list (it is \(.products | type))" else empty end),
    (if (.worker_profiles | bad) then "worker_profiles is not a map (it is \(.worker_profiles | type))" else empty end),
    (if (.profiles | bad) then "profiles is not a map (it is \(.profiles | type))" else empty end),
    (if .runtime != null and (.runtime | type) != "object" then "runtime is not a map (it is \(.runtime | type))" else empty end),
    (listed("repos")[] | if type != "object" then "a repo entry is not a map"
        elif (.role_profiles | bad) then "role_profiles of repo \(.name // "?") is not a map (it is \(.role_profiles | type))" else empty end),
    (listed("products")[] | if type != "object" then "a product entry is not a map"
        elif (.role_profiles | bad) then "role_profiles of product \(.name // "?") is not a map (it is \(.role_profiles | type))" else empty end)
  ] | join("; ")'

# The one sentence a workspace that cannot be checked gets: --check and --json, --apply's refusal, and a
# Claude launch's refusal (lib/run.sh) all say it in these words. <name> <reason>.
_gateway_unchecked_line() {
  printf 'workspace.%s: %s could not be checked - %s. Until it can be, its Claude agents could bill outside the pools: fix it, then run --check again' "$1" "$1" "$2"
}

# The whole picture, read only, for `cel gateway pools --json` and the
# dashboard: the base check, every gateway account (claude and codex) with its
# pool and whether it is usable, every workspace on this box with the pool it
# gets and from where, and whether the settings are applied. A workspace on the
# map is also checked against its own workspace.yaml - a profile's, or the
# review block's, pool: or overflow: that names another pool than the mapped
# one is a fault, as the launch would refuse it. rc 1 when the config is
# unreadable.
# THE POOLS ONLY (--pools-only): the pools, their accounts and whether they are applied, which is what the steward's
# pool view reads. The registry is not read, so the per-workspace checks (settings, profiles, faults, warnings) run zero
# times, and the core block is skipped. The pools, their accounts and the applied state are the same as the full answer's:
# the same base, the same accounts and the same sign-in reading.
# --live adds the running gateway's own state: the names it serves, a cut apply, an undo that goes on (below).
gateway_pools_json() { # [--pools-only | --live]
  local pools_only=0
  [ "${1:-}" != --pools-only ] || pools_only=1
  local base names wmap dp dov set_on applied accounts sign corepool corefrom="" ws_rows="" contra="" warns="" unp="" cunb="" pwarn="" mapwarn="" chk=""
  local name path kind mapped pool from p pp po why wrc look c u w errf ovl="" out waits=false
  base="$(_gateway_pools_base_json)" || return 1
  declare -F profile_names >/dev/null 2>&1 || { . "${BASH_SOURCE[0]%/*}/workspace.sh"; . "${BASH_SOURCE[0]%/*}/profiles.sh"; }
  declare -F registry_names >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/registry.sh"
  set_on="$(jq -r .set <<<"$base")"
  wmap="$(jq -c '.workspace_pools // {}' <<<"$base")"
  dp="$(jq -r '.default_pool // empty' <<<"$base")"
  dov="$(jq -r '.default_overflow // empty' <<<"$base")"
  if [ "$pools_only" = 1 ]; then
    names='[]'
  else
    # a registry that cannot be read names no workspace: nothing would be checked, so that is said
    names="$( { registry_names 2>/dev/null || true; } | jq -Rc 'select(length > 0)' | jq -sc '.')"
    registry_names >/dev/null 2>&1 \
      || chk="$(printf 'workspace.registry\t%s' "workspace.registry: the workspace registry cannot be read, so no workspace is checked - fix or restore it, then run --check again")"$'\n'
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    path="$(registry_path "$name" 2>/dev/null)" || path=""
    kind=""; [ -z "$path" ] || kind="$(ws_kind "$path" 2>/dev/null)" || kind=""
    mapped=""
    [ "$set_on" != true ] || mapped="$(jq -r --arg w "$name" '.[$w] // empty' <<<"$wmap")"
    pool="$(_gateway_pool_of "$set_on" "$mapped" "$dp")"
    if [ -n "$mapped" ]; then from="map"; elif [ -n "$pool" ]; then from="box default"; else from="none"; fi
    # With pools set, a workspace that would get no pool is a fault of apply: its map, else the box default, must name one
    if [ -z "$pool" ] && [ "$set_on" = true ]; then
      unp="$unp$(printf 'gateway.workspace_pools.%s\t%s' "$name" "gateway.workspace_pools.$name: $name would get no pool - map it to a pool in gateway.workspace_pools, or set gateway.default_pool")"$'\n'
    fi
    ws_rows="$ws_rows$(jq -nc --arg n "$name" --arg k "$kind" --arg m "$mapped" --arg p "$pool" --arg f "$from" \
      '{name: $n, kind: (if $k == "" then null else $k end), mapped: (if $m == "" then null else $m end),
        pool: (if $p == "" then null else $p end), from: $f}')
"
    # a workspace off the map bills the box default pool: named, so the owner maps it or knows it is there (a warning, not a fault)
    if [ "$set_on" = true ] && [ -z "$mapped" ] && [ -n "$pool" ]; then
      mapwarn="$mapwarn$(printf 'gateway.workspace_pools.%s\t%s' "$name" "gateway.workspace_pools.$name: $name is not on gateway.workspace_pools - it bills the box default pool $pool; map it to a pool to say which pool its agents bill")"$'\n'
    fi
    # A workspace whose settings cannot be read is named whether or not the pools are set. Where the settings
    # parse, the looks still run and answer for the keys that are sound: a look that fails because of a key the
    # settings already named adds no second row for it.
    # `|| wrc=$?`: bin/cel runs under set -e, where a bare assignment from a look that says no ends cel with nothing said
    wrc=0; why="$(_gateway_settings_why "$path")" || wrc=$?
    if [ "$wrc" != 0 ]; then
      chk="$chk$(printf 'workspace.%s\t%s' "$name" "$(_gateway_unchecked_line "$name" "$why")")"$'\n'
    fi
    # a broken overlay is a warning: the merge drops it, so the check and a launch both read workspace.yaml's view
    if [ -f "$path/workspace.local.yaml" ] && ! _yaml_json "$path/workspace.local.yaml" >/dev/null 2>&1; then
      ovl="$ovl$(printf 'workspace.%s\t%s' "$name" "workspace.$name: its workspace.local.yaml is not YAML, so its overrides are ignored; checked with workspace.yaml alone")"$'\n'
    fi
    [ "$wrc" != 2 ] || continue
    look=""; errf="$(mktemp)"
    if [ -n "$mapped" ]; then
      c="$(_gateway_pools_contradictions "$name" "$path" "$mapped")" && contra="$contra$c"$'\n' \
        || look="its profiles could not be compared with the pool its workspace maps to"
    fi
    if [ "$set_on" = true ]; then
      u="$(_gateway_claude_profile_unbilled "$name" "$path" 2>"$errf")" && cunb="$cunb$u"$'\n' \
        || { look="$(head -n 1 "$errf")"; look="${look:-its profiles could not be checked for Claude billing}"; }
      w="$(_gateway_product_unbound_warnings "$name" "$path" 2>"$errf")" && pwarn="$pwarn$w"$'\n' \
        || { look="$(head -n 1 "$errf")"; look="${look:-its products could not be checked for Claude billing}"; }
    fi
    rm -f "$errf"
    [ -z "$look" ] || [ "$wrc" != 0 ] \
      || chk="$chk$(printf 'workspace.%s\t%s' "$name" "$(_gateway_unchecked_line "$name" "$look")")"$'\n'
  done < <(jq -r '.[]' <<<"$names")
  # core launches on core.pool, else gateway.default_pool (run.sh _run_core_default): with neither, it would get no pool
  # core.pool is the box config's, else agents.yaml defaults.core.pool - the same two places a launch reads
  local core_pool core_from=""
  if [ "$pools_only" = 1 ]; then core_pool=""
  else
    core_pool="$(cel_config_get core pool)"
    if [ -n "$core_pool" ]; then core_from="core.pool"
    else
      core_pool="$(manifest_default core 2>/dev/null | jq -r '.pool // empty' 2>/dev/null)" || core_pool=""
      [ -z "$core_pool" ] || core_from="agents.yaml default"
    fi
  fi
  if [ "$set_on" = true ] && [ -z "$core_pool" ] && [ -z "$dp" ]; then
    unp="$unp"$'core.pool\tcore.pool: core would get no pool - set core.pool, or set gateway.default_pool\n'
  fi
  # A map entry for a workspace this box does not have maps nothing yet: a
  # warning, since the owner may map before creating one.
  warns="$(jq -r --argjson n "$names" 'keys[] | select(. as $k | ($n | index($k)) == null)
    | "gateway.workspace_pools.\(.)\tgateway.workspace_pools.\(.): no workspace named \(.) on this box - it maps nothing until one is registered (cel ws list)"' <<<"$wmap")"
  [ -z "$warns" ] || warns+=$'\n'
  warns+="$pwarn"
  warns+="$ovl"
  warns+="$mapwarn"
  if [ "$set_on" = true ] && [ -n "$dov" ] && [ "$(jq 'length' <<<"$wmap")" -gt 0 ]; then
    warns="$warns$(printf 'gateway.default_overflow\tgateway.default_overflow: %s does not reach a workspace on gateway.workspace_pools - a mapped workspace never overflows (strict pools)' "$dov")"$'\n'
  fi
  applied=false; gateway_pools_applied && applied=true
  # THE SIGN-IN READING (quota.sh quota_sign_in): an account whose login is dead, or whose sign-in could not be read, is as
  # unusable as a disabled one. A reading that fails says so in the same shape, so it is unknown for every claude account
  # it would judge - never "no one needs a login".
  command -v quota_sign_in >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/quota.sh"
  sign="$(quota_sign_in)" && jq -e 'type == "object" and (.readable | type == "boolean")' <<<"$sign" >/dev/null 2>&1 \
    || sign='{"readable":false,"why":"the sign-in reading could not be made","accounts":{}}'
  # core launches on core_pool (core.pool, else the agents.yaml default), else the box default pool
  corepool=""
  if [ "$set_on" = true ]; then
    if [ -n "$core_pool" ]; then corepool="$core_pool"; corefrom="$core_from"
    elif [ -n "$dp" ]; then corepool="$dp"; corefrom="box default"
    else corefrom="none"; fi
  fi
  # the configured core.pool is reported whether or not pools are set: a save reads it as the owner's, never as absent
  if [ "$set_on" != true ] && [ "$core_from" = "core.pool" ]; then corepool="$core_pool"; corefrom="core.pool"; fi
  accounts="$(gateway_accounts_json | jq -c --argjson sign "$sign" '
    def sign_of($a): if $a.provider != "claude" or $a.ok == false or $a.disabled == true then null
      elif $sign.readable != true then {state: "unknown", why: ("the sign-in could not be read: " + $sign.why)}
      else ($sign.accounts[$a.id] // {state: "unknown", why: "its sign-in was not read"}) end;
    map(. as $a | sign_of($a) as $sg
      | {provider, id, org,
         email: (if .email == "" then null else .email end), plan: (if .plan == "" then null else .plan end),
         disabled, usable: (.ok != false and .disabled != true and (($sg.state // "ok") | . != "needs_login" and . != "unknown")),
         pool, sign_in: $sg})')"
  out="$(jq -nc --argjson base "$base" --argjson accounts "$accounts" --argjson applied "$applied" --argjson sign "$sign" --arg corepool "$corepool" --arg corefrom "$corefrom" \
      --argjson ws "$(printf '%s' "$ws_rows" | jq -sc '.')" \
      --argjson wf "$(printf '%s' "$contra" | jq -Rsc 'split("\n") | map(select(length > 0) | split("\t") | {field: .[0], line: .[1]})')" \
      --argjson wv "$(printf '%s' "$warns" | jq -Rsc 'split("\n") | map(select(length > 0) | split("\t") | {field: .[0], line: .[1]})')" \
      --argjson cu "$(printf '%s' "$cunb" | jq -Rsc 'split("\n") | map(select(length > 0) | split("\t") | {field: .[0], line: .[1]})')" \
      --argjson up "$(printf '%s' "$unp" | jq -Rsc 'split("\n") | map(select(length > 0) | split("\t") | {field: .[0], line: .[1]})')" \
      --argjson ck "$(printf '%s' "$chk" | jq -Rsc 'split("\n") | map(select(length > 0) | split("\t") | {field: .[0], line: .[1]})')" '
    $base
    | .core = {pool: ($corepool | if . == "" then null else . end), from: ($corefrom | if . == "" then null else . end)}
    | .applied = $applied | .workspaces = ($ws | sort_by(.name))
    | .accounts = $accounts
    | .pools |= map(.accounts |= map(. as $m
        | ([$accounts[] | select(.provider == "claude" and .id == $m.id)][0] // {usable: false, sign_in: null}) as $ua
        | .usable = $ua.usable | .sign_in = $ua.sign_in))
    | .warnings |= map(select(.line | test("no usable account") | not))
    | .unchecked = $ck
    | .faults += $wf + (if .set then $ck else [] end) | .unbilled = $cu
    | .warnings += $wv + (if .set then [] else $ck end)
    | .unpooled = $up
    | . as $all
    # A pool some workspace maps to (or defaults to) with no usable account refuses every request from those workspaces:
    # an account that is disabled or cannot be read (needs login) is unusable; one merely cooling or full for its window is
    # usable, it recovers on its own, so it never counts here.
    | ([ .pools[] | select([.accounts[] | .usable] | any | not) | .name as $p
        | ([$all.workspaces[] | select(.pool == $p) | .name] + (if $corepool == $p then ["core"] else [] end)) as $refused
        | select($refused | length > 0)
        | ([.accounts[] | .id as $i | ([$accounts[] | select(.id == $i and .provider == "claude")][0]) as $ua
             | "\($i) (" + (if $ua.disabled == true then "disabled"
                            elif $ua.sign_in.state == "needs_login" then "needs login, read \($ua.sign_in.read) - cel quota --refresh re-reads it"
                            elif $ua.sign_in.state == "unknown" then "sign-in could not be read"
                            else "its credential file cannot be read" end) + ")"]) as $why
        | ([.accounts[] | .id as $i | ([$accounts[] | select(.id == $i and .provider == "claude")][0]) as $ua | $ua.sign_in.state]) as $states
        | ($states | any(. == "unknown")) as $unk
        | ([.accounts[] | .id as $i | ([$accounts[] | select(.id == $i and .provider == "claude")][0]) as $ua
             | select($ua.usable != true and $ua.sign_in.state != "unknown")] | length > 0) as $other
        | {unread: $unk, field: "gateway.pools.\($p)",
           line: (if $unk and ($other | not)
             then "gateway.pools.\($p): pool \($p) has no account known to be usable (\($why | join(", "))) - the apply is refused, because every request from \($refused | join(", ")) is refused if that sign-in is dead: try again, or read the quota afresh with cel quota --refresh, then run cel gateway pools --apply"
             elif $unk
             then "gateway.pools.\($p): pool \($p) has no usable account (\($why | join(", "))) - applying now would refuse every request from \($refused | join(", ")) - enable or log in an account, or map \(if ($refused | length) == 1 then "that workspace" else "those workspaces" end) to another pool; where a sign-in could not be read, try again or read the quota afresh with cel quota --refresh, then run cel gateway pools --apply"
             else "gateway.pools.\($p): pool \($p) has no usable account (\($why | join(", "))) - applying now would refuse every request from \($refused | join(", ")) - enable or log in an account, or map \(if ($refused | length) == 1 then "that workspace" else "those workspaces" end) to another pool" end)} ]) as $deadall
    | ($deadall | map(del(.unread))) as $dead
    # the faults that stand only because a sign-in could not be read: an apply waits for them, a launch or a bot does not
    | .unread = ($deadall | map(select(.unread) | del(.unread)))
    | .unpooled += $dead | .faults += .unpooled
    # a dead pool nothing uses is a note; one something uses is the fault above, said once
    | .warnings += (if .set then [ .pools[] | select(.accounts | length > 0) | select([.accounts[] | .usable] | any | not)
        | select(("gateway.pools.\(.name)") as $f | ($dead | map(.field) | index($f)) == null)
        | {field: "gateway.pools.\(.name)", line: "gateway.pools.\(.name): no usable account (\(if ([.accounts[] | .sign_in.state] | any(. == "unknown")) then "all disabled, need login or sign-in unknown" else "all disabled or need login" end))"} ] else [] end)
    # the sign-in reading names each account it could not read, once, whatever its pool: a warning, since a pool with a known
    # good account still applies. A reading that could not be made at all names every claude account it would judge.
    | ([$accounts[] | select(.sign_in.state == "unknown") | .id]) as $unk_ids
    | .warnings += (if ($unk_ids | length) == 0 then []
        elif $sign.readable != true
          then [{field: "gateway.sign_in", line: "gateway.sign_in: the sign-in state could not be read (\($sign.why)) - it is unknown for \($unk_ids | join(", ")), so none of them counts as usable: try again, or read the quota afresh with cel quota --refresh"}]
        else [{field: "gateway.sign_in", line: "gateway.sign_in: the sign-in state could not be read for \($unk_ids | join(", ")) - it is not counted as usable until cel quota --refresh reads it again"}] end)
    | .ok = (.faults | length == 0)')"
  # apply_waits is read from the plan the apply would make (the auth files and the pools above): no gateway call, and no
  # look at the auth files on a box whose pools are not applied
  ! gateway_pools_applied || waits="$(_gateway_apply_waits "$(_gateway_pools_plan "$out")")"
  # THE LIVE STATE (the names the gateway serves, a cut apply, an undo that goes on) is read only for who shows it (--live): the
  # steward's pass and its quota read ask for the pools several times and use none of it
  if [ "${1:-}" != --live ]; then jq -c --argjson w "$waits" '.apply_waits = $w' <<<"$out"; return; fi
  local undo_on=false; [ -f "$(gateway_pools_undo_file)" ] && undo_on=true
  local sv cut=false; sv="$(gateway_served_json)"; gateway_pools_applying_cut && cut=true
  declare -F gateway_pools_hold_json >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway-hold.sh"
  # THE OWNER'S FILE AFTER AN UNDO (b322): named only while the pools are not applied and the file names a pool that is not served, so
  # that there is a model line to put back. A model cel cannot read, or the door's address alone, is no such name. With nothing
  # applied, the gateway serves what the accounts carry now, so those prefixes are the ones kept (as the undo's own list keeps them).
  local ofb=null
  if [ "$(jq -r .applied <<<"$out")" != true ]; then
    declare -F claude_route_owner_back >/dev/null || . "${BASH_SOURCE[0]%/*}/claude-route.sh"
    local kept ownr
    # when the accounts' list fails there is no answer here
    if kept="$(_gateway_pools_plan '{"pools":[]}' | jq -ce '[.[] | .prefix | select(. != "")] | unique')" \
        && ownr="$(claude_route_owner_back "$kept" 2>/dev/null)" \
        && jq -e '.before_block | fromjson | has("model") or ((.env // {}) | del(.ANTHROPIC_BASE_URL) | length > 0)' >/dev/null 2>&1 <<<"$ownr"; then ofb="$ownr"; fi
  fi
  printf '%s' "$out" | jq -c --arg ways "$_GATEWAY_CUT_WAYS" --argjson w "$waits" --argjson u "$undo_on" --argjson sv "$sv" --argjson cut "$cut" --argjson hold "$(gateway_pools_hold_json)" --argjson ofb "$ofb" '.apply_waits = $w | .undo_in_progress = $u
    | (if $ofb == null then . else . + {owner_file_back: $ofb} end)
    | .served = $sv | .applying_cut = $cut | .hold = $hold
    | if $cut then .warnings += [{field: "gateway.apply", line: ("gateway.apply: an apply was cut off (pools-applying.json). That lasts " + $ways + ".")}] else . end
    | if $u then .warnings += [{field: "gateway.undo", line: "gateway.undo: an undo of the gateway pools is in progress - cel gateway pools --undo finishes it, and an apply waits until then"}] else . end'
}

# The table, the pool each workspace gets, each warning and then each fault (one
# line each). rc 1 on any fault. The JSON is gateway_pools_json, read by
# `cel gateway pools --json`, which exits 0 even with faults.
gateway_pools_check() {
  local js; js="$(gateway_pools_json --live)" || return 1
  if [ "$(jq -r .set <<<"$js")" != true ]; then
    printf '  gateway pools are not set (gateway.pools in %s) - every claude account serves every request\n' "$(cel_config_file)"
    # a workspace that cannot be checked is said as a warning: nothing is applied, so it is no fault
    local k; while IFS= read -r k; do [ -z "$k" ] || c_warn "$k"; done < <(jq -r '.warnings[] | select(.field | (startswith("workspace.") or startswith("gateway.sign_in"))) | .line' <<<"$js")
  else
    printf '  %-10s %s\n' POOL ACCOUNTS
    jq -r '.pools[] | "  \(.name | .[0:10] | . + (" " * (10 - length))) " +
      ([.accounts[] | "\(.id) (org \(.org)\(if .usable then "" else ", not usable" + (if .sign_in.state == "unknown" then " (sign-in unknown)" else "" end) end))"] | join("  ") | if . == "" then "-" else . end)' <<<"$js"
    jq -r '"  core: pool \(.core.pool // "none") (\(.core.from // "none"))"' <<<"$js"
    printf '  default pool %s, overflow %s\n' \
      "$(jq -r '.default_pool // "- (each profile names its pool:)"' <<<"$js")" "$(jq -r '.default_overflow // "-"' <<<"$js")"
    jq -r '.workspaces[] | select(.pool != null)
      | "  workspace \(.name): pool \(.pool) (\(if .from == "map" then "gateway.workspace_pools, strict" else .from end))"' <<<"$js"
    _gateway_claude_route_lines
    local w; while IFS= read -r w; do [ -z "$w" ] || c_warn "$w"; done < <(jq -r '.warnings[].line' <<<"$js")
    local u; while IFS= read -r u; do [ -z "$u" ] || c_warn "$u - stops --apply until fixed"; done < <(jq -r '.unbilled[].line' <<<"$js")
  fi
  local line; while IFS= read -r line; do [ -z "$line" ] || c_err "$line" >&2; done < <(jq -r '.faults[].line' <<<"$js")
  [ "$(jq -r .ok <<<"$js")" = true ] || return 1
  [ "$(jq -r .set <<<"$js")" != true ] || c_ok "gateway pools: no fault"
  return 0
}

# WHERE EACH CLAUDE CODE AGENT'S REQUESTS GO (lib/claude-route.sh), one line each, read from its process and the files its launch
# and its folder name. A route is said only as far as it can be read: an agent whose route is not known says why, and its
# own login is said only when nothing sends it elsewhere.
_gateway_claude_route_lines() {
  declare -F _quota_claude_routes >/dev/null || . "${BASH_SOURCE[0]%/*}/quota.sh"
  command -v cel_agent_list >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/rex.sh"
  local roster
  roster="$(cel_agent_list 2>/dev/null)" || return 0
  _quota_claude_routes "$roster" 2>/dev/null | jq -r '.rows[]? | "  claude \(.name): " + (
    if .route == "own" then "uses its own Claude login (no pool)"
    elif .route == "door" then "goes through the gateway door"
    elif .route == "gateway" then "goes to the gateway directly"
      + (if .pool then " on pool \(.pool); a restart puts it behind the door" else " on no pool" end)
    elif .route == "elsewhere" then (if .provider then "goes to another provider (" + .provider + ")" else "goes to an address that is neither the gateway nor its door" end)
    else "its route is not known (\(.blocked_by // "unread"))" end)'
}

# THE SERVED NAMES, as the running gateway lists them, read ONCE and never waited for (cel gateway pools --json, cel doctor, the
# dashboard's Accounts page). state: not_applied (nothing to check), ok (no bare claude id is served), plain (a bare claude id is
# served: its names are in plain), unknown (the gateway does not answer: not known, never fine).
gateway_served_json() {
  local models plain
  gateway_pools_applied || { printf '{"state":"not_applied","plain":[]}'; return 0; }
  models="$(_gateway_models_json_raw 2>/dev/null)" || models=""
  if [ -z "$models" ] || ! jq -e '(.data | type) == "array"' >/dev/null 2>&1 <<<"$models"; then
    printf '{"state":"unknown","plain":[]}'; return 0
  fi
  plain="$(jq -c '[.data[] | (.id // "") | select(startswith("claude-") and (contains("/") | not))]' <<<"$models")"
  if [ "$(jq length <<<"$plain")" -gt 0 ]; then jq -nc --argjson p "$plain" '{state: "plain", plain: $p}'
  else printf '{"state":"ok","plain":[]}'; fi
}

# One line for `cel doctor`, or nothing when no pools are set. A plain name served while the pools are applied is said with the
# command that mends it; a gateway that does not answer is "not known"; an apply cut off (pools-applying.json) names the undo.
gateway_pools_doctor_line() {
  local js sv
  declare -F _gwh_read >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway-hold.sh"
  _gwh_read
  [ "$_GWH_STATE" = none ] || printf '  gateway pools: %s\n' "$(_gwh_words)"
  if gateway_pools_applying_cut; then
    printf '  gateway pools: an apply was cut off (pools-applying.json). That lasts %s.\n' "$_GATEWAY_CUT_WAYS"
  elif gateway_pools_locked; then
    printf '  gateway pools: an apply or an undo is running - it ends by itself\n'
  fi
  js="$(gateway_pools_json --live 2>/dev/null)" \
    || { printf '  gateway pools: %s is unreadable - cel gateway pools --check\n' "$(cel_config_file)"; return 0; }
  [ "$(jq -r .set <<<"$js")" = true ] || return 0
  if [ "$(jq -r .ok <<<"$js")" = true ]; then
    jq -r '"  gateway pools: \([.pools[].name] | join(", ")) (default \(.default_pool // "-"), overflow \(.default_overflow // "-"))"' <<<"$js"
  else
    jq -r '"  gateway pools: \(.faults | length) fault(s), first \(.faults[0].line) - cel gateway pools --check"' <<<"$js"
  fi
  sv="$(jq -c '.served // {state: "unknown", plain: []}' <<<"$js")"
  case "$(jq -r .state <<<"$sv")" in
    plain) jq -r '"  gateway pools: applied, but the running gateway still serves a claude name without a pool (\(.plain | join(", "))) - cel gateway pools --apply mends it"' <<<"$sv" ;;
    unknown) [ "$(jq -r .applied <<<"$js")" != true ] || printf '  gateway pools: applied; the gateway does not answer, so its served names are not known - cel gateway status\n' ;;
  esac
}

# --- applying pools ---------------------------------------------------------
#
# `cel gateway pools --apply` makes the pools real: one management PATCH
# `prefix=<pool>` per claude account (omp-scope's mechanism, the key on
# stdin, curl_direct), so <pool>/<id> is served only by that pool's accounts.
# Then it writes <state>/pools-applied.json, and the config it rewrites says
# force-model-prefix: true, so an unprefixed claude id is refused. Every
# launch path reads that same file: without it they spell what they did
# before pools existed, and merging the code changes nothing on a box.
gateway_pools_applied_file() { printf '%s/pools-applied.json' "$(gateway_state_dir)"; }
gateway_pools_applied() { [ -f "$(gateway_pools_applied_file)" ]; }
# The record of an undo in progress: the applied record, moved aside by the undo's one rename (lib/gateway-undo.sh).
gateway_pools_undo_file() { printf '%s/pools-undo.json' "$(gateway_state_dir)"; }
# The record of an apply that has begun and not finished: written before the first switch, renamed to pools-applied.json by
# the apply's last step, so a cut apply leaves a record the undo can read.
gateway_pools_applying_file() { printf '%s/pools-applying.json' "$(gateway_state_dir)"; }
# THE LOCK OF AN APPLY OR AN UNDO: one file, taken by each from before its record is written until it ends. The kernel
# frees it when the last descriptor on it closes. A PATCH inherits the descriptor on purpose, the apply's in the background and the
# undo's own: when the command is killed, its PATCHes may still land for ten seconds, so the lock is not free while one can, and the
# cut is not shown until the last is over. The door the apply starts is given no descriptor (_gateway_pools_unlocked): a process that
# outlives the apply must not keep the next one out.
_GWPL_FD=""
gateway_pools_lock_file() { printf '%s/pools.lock' "$(gateway_state_dir)"; }
# Takes the lock: rc 0 with its descriptor in _GWPL_FD; rc 1 when an apply or an undo holds it. It waits one second, no more: a look
# at the lock (gateway_pools_locked: the dashboard, doctor, the steward) holds it for a moment, and that is no apply that runs.
_gateway_pools_lock_take() {
  mkdir -p "$(gateway_state_dir)" || return 1
  exec {_GWPL_FD}>"$(gateway_pools_lock_file)" || return 1
  if flock -w 1 "$_GWPL_FD"; then return 0; fi
  exec {_GWPL_FD}>&-; _GWPL_FD=""
  return 1
}
_gateway_pools_lock_release() { [ -n "${_GWPL_FD:-}" ] || return 0; exec {_GWPL_FD}>&-; _GWPL_FD=""; }
# Runs a command without the lock's descriptor, for one that leaves a process behind. The caller keeps the lock. With no lock held
# there is nothing to close, and a redirection from an empty name would keep the command from running at all.
_gateway_pools_unlocked() { if [ -n "${_GWPL_FD:-}" ]; then "$@" {_GWPL_FD}>&-; else "$@"; fi; }
# Is an apply or an undo holding the lock now? A shared probe (flock -s -n) is refused only by the exclusive lock, so probes never refuse
# each other. A lock file that is not there is free.
gateway_pools_locked() { local f; f="$(gateway_pools_lock_file)"; [ -e "$f" ] && ! flock -s -n "$f" true 2>/dev/null; }
# THE ONE ANSWER TO "CUT OFF OR STILL RUNNING": apply, undo, json, doctor and the steward's look read this and nothing else. Cut off: the
# apply's record is there and nothing holds the lock.
gateway_pools_applying_cut() { [ -f "$(gateway_pools_applying_file)" ] && ! gateway_pools_locked; }

# THE SWITCH ON THE RUNNING GATEWAY. A running gateway does not read a config file that is moved over the old one (measured on
# cli-proxy-api 8.0.29: the file watcher is not reached), so force-model-prefix is changed through the management API, which
# takes effect at once in either direction. The file is written afterwards, in the gateway's layout, with the same value
# (_gateway_config_write): it is never the step that makes the change. Args: <true|false>. rc 0 when the gateway says the
# value, which it reads back with a limit; else rc 1 with the reason in _GFP_WHY.
# _GFP_PUT says what became of the PUT, as curl's code: 7 never sent, 22 refused, anything else may have been carried out.
_gateway_patch_why() { # <curl's code of a management PATCH that failed> -> what became of it, in words
  case "$1" in
    7) printf 'the gateway cannot be reached - cel gateway status' ;;
    22) printf 'the gateway answered with an error' ;;
    *) printf 'the gateway gave no answer in time, curl %s' "$1" ;;
  esac
}
_gateway_force_prefix_get() { # -> true or false as the running gateway says it, or nothing
  printf 'Authorization: Bearer %s\n' "$(_gateway_mgmt_key)" \
    | curl_direct -sf -m 5 -H @- "$(gateway_url)/v0/management/force-model-prefix" 2>/dev/null \
    | jq -r '."force-model-prefix"' 2>/dev/null || true
}
_gateway_force_prefix_set() {
  local want="$1" mk got="" i=0
  _GFP_PUT=7
  case "$want" in true|false) ;; *) _GFP_WHY="not a switch value: $want"; return 2 ;; esac
  mk="$(_gateway_mgmt_key)"
  [ -n "$mk" ] || { _GFP_WHY="no management key - cel gateway install"; return 1; }
  _GFP_PUT=0
  printf 'Authorization: Bearer %s\n' "$mk" \
    | curl_direct -sf -m 10 -X PUT -H @- -H 'Content-Type: application/json' \
        -d "{\"value\": $want}" "$(gateway_url)/v0/management/force-model-prefix" >/dev/null 2>&1 || _GFP_PUT=$?
  [ "$_GFP_PUT" = 0 ] || { _GFP_WHY="the switch to force-model-prefix $want failed (management PUT, curl $_GFP_PUT)"; return 1; }
  while [ "$i" -lt 10 ]; do
    got="$(_gateway_force_prefix_get)"
    [ "$got" = "$want" ] && return 0
    sleep 0.5; i=$((i + 1))
  done
  _GFP_WHY="the gateway does not say force-model-prefix is $want (it says '${got:-nothing}')"
  return 1
}

# THE LOOK AT THE SERVED NAMES: /v1/models, read with a limit (a freshly patched gateway needs a moment, a freshly started one
# about four seconds), until it lists what it should. Args: <applied|undone> <plan rows json: id, pool, before; for undone also
# pools, cur and action>. rc 0 when it does. An undo's look asks no pool to be gone that an account it left alone still carries.
# The last answer is in _GLOOK_WHY (what is still served, in words) when it does not.
# THE WINDOW the owner is told before he presses Apply (b309 a1, the lead's ruling): from the first account moved the gateway
# serves no plain claude name and no name of another pool (the switch is on before any account moves, and no account is
# switched off for the apply); an old omp/ name may still reach an account not yet moved, for 15 seconds at most in all.
_GATEWAY_WINDOW_SECONDS=15
# How a cut apply lasts, said in the same words wherever it is said (the window before Apply, the json warning, doctor, the refusal, the
# Accounts page): until it is finished (apply again) or undone (cel gateway pools --undo).
_GATEWAY_CUT_WAYS='until it is finished (apply again) or undone (cel gateway pools --undo)'
_gateway_window_sentence() {
  printf 'From the first account moved, the running gateway serves no plain claude name and no name of another pool; an old omp/ name may still reach an account not yet moved, for %s seconds at most in all. If the apply is cut off, that lasts %s.' "$_GATEWAY_WINDOW_SECONDS" "$_GATEWAY_CUT_WAYS"
}

# THE LOOK'S LIMIT: a freshly started gateway lists its models after about four seconds, sometimes more (measured): the look
# waits up to this long, and ends as soon as the list is right.
_GATEWAY_LOOK_SECONDS=15
_gateway_served_look() {
  local want="$1" rows="$2" models names why deadline
  deadline=$(( $(date +%s) + _GATEWAY_LOOK_SECONDS ))
  while [ "$(date +%s)" -le "$deadline" ]; do
    models="$(_gateway_models_json_raw 2>/dev/null)" || models=""
    names="$(jq -r '(.data // [])[]?.id // empty' <<<"$models" 2>/dev/null)"
    if [ -n "$names" ]; then
      why="$(jq -rn --arg want "$want" --argjson rows "$rows" --arg names "$names" '
        ($names | split("\n") | map(select(length > 0))) as $ids
        | if $want == "applied" then
            ([$ids[] | select(startswith("claude-"))] | if length > 0 then "a bare claude id is still served (" + (.[0]) + ")" else empty end),
            ([$rows[] | select(.pool != null) | .pool] | unique[] | . as $p
              | select(([$ids[] | select(startswith($p + "/claude-"))] | length) == 0) | "pool " + $p + " serves no claude id")
          else
            ([$rows[] | select(.action != "left")] ) as $back
            | ([$rows[] | select(.action == "left") | .cur // empty]) as $kept
            | ([$back[] | select(.before != null and .before != "") | .before] | unique[] | . as $b
              | select(([$ids[] | select(startswith($b + "/claude-"))] | length) == 0) | "prefix " + $b + " serves no claude id"),
            ([$back[] | (.pools // [.pool])[] | values] | unique[] | . as $p
              | select(([$back[] | select(.before == $p)] | length) == 0 and ($kept | index($p)) == null)
              | select(([$ids[] | select(startswith($p + "/claude-"))] | length) > 0) | "pool " + $p + " is still served")
          end' 2>/dev/null)" || why="names that cel cannot judge"   # a look that breaks is never "all is well"
      if [ -z "$why" ]; then _GLOOK_WHY=""; return 0; fi
      _GLOOK_WHY="$(printf '%s' "$why" | paste -sd ';' -)"
    else
      _GLOOK_WHY="the gateway lists no models"
    fi
    sleep 0.5
  done
  return 1
}

# THE POOL A WORKSPACE PAYS WITH - the one rule gateway.pools is read by: its gateway.workspace_pools entry, else
# gateway.default_pool, and none when gateway.pools is not set. Args: <set true|false> <mapped entry, may be empty>
# <default pool, may be empty>. Prints the pool, or nothing.
_gateway_pool_of() {
  [ "$1" = true ] || return 0
  if [ -n "$2" ]; then printf '%s' "$2"; else printf '%s' "$3"; fi
}

# gateway.pools' own settings in ONE yq read: {set, default_pool, workspace_pools}. No vault and no profiles, so a list
# that needs each workspace's pool name does not pay for the checks gateway_pools_json makes.
gateway_pool_settings_json() {
  local f; f="$(cel_config_file)"
  [ -f "$f" ] || { printf '%s' '{"set":false,"default_pool":null,"workspace_pools":{}}'; return 0; }
  cel_config_yq -c '(.gateway // {}) | {set: (.pools != null), default_pool: (.default_pool // null), workspace_pools: (.workspace_pools // {})}' "$f" 2>/dev/null \
    || printf '%s' '{"set":false,"default_pool":null,"workspace_pools":{}}'
}

# --- the door (cel gateway-door, rust/crates/cel-gateway-door) --------------
#
# Once pools apply, every client of the gateway goes THROUGH the door, on
# loopback, bearing its workspace's door token. The gateway cannot fence a
# client to a pool (one key reaches every pool and a model id names the pool
# it bills), so the door does: it holds the gateway key, judges each model
# against the caller's pool, and only then forwards. Before pools apply the
# door is not in the path: a client's words name the gateway and its key file,
# exactly as they always did.
#
#   <state>/door/tokens/<workspace>  one door token per workspace (0600); "-" is core
#   <state>/door/policy.json         each token's SHA-256 -> workspace and pool (0600)
#   box service cel-gateway-door     steward-watched (health, restart: auto)
_GATEWAY_DOOR_DEFAULT_PORT=8319
gateway_door_port() { local v; v="$(cel_config_get gateway door_port)"; printf '%s' "${v:-$_GATEWAY_DOOR_DEFAULT_PORT}"; }
gateway_door_url() { printf 'http://127.0.0.1:%s' "$(gateway_door_port)"; }
gateway_door_health_url() { printf '%s/healthz' "$(gateway_door_url)"; }
gateway_door_dir() { printf '%s/door' "$(gateway_state_dir)"; }
gateway_door_token_file() { printf '%s/tokens/%s' "$(gateway_door_dir)" "$1"; }
gateway_door_policy_file() { printf '%s/policy.json' "$(gateway_door_dir)"; }

# The URL a client of the gateway is written with: the door once pools apply.
gateway_client_url() { if gateway_pools_applied; then gateway_door_url; else gateway_url; fi; }

# Does the door answer? Its health is unauthenticated, as the gateway's is.
gateway_door_ready() {
  _gateway_stub && { "$CEL_GATEWAY_STUB" door; return $?; }
  curl -sf -m 5 -o /dev/null "$(gateway_door_health_url)" 2>/dev/null
}

# The runtime that runs the door: the suite's seam under the suite, else the
# box's runtime for this checkout (lib/rt.sh). `gateway-door` is not a bash
# command, so the path is the binary's own.
_gateway_door_bin() {
  if [ -n "${CEL_TEST_DOOR_BIN:-}" ] && cel_under_suite; then printf '%s' "$CEL_TEST_DOOR_BIN"; return 0; fi
  declare -F rt_bin_dir >/dev/null || . "${BASH_SOURCE[0]%/*}/rt.sh"
  printf '%s/cel' "$(rt_bin_dir)"
}

# The box service that runs the door: a services.d row like the gateway's own.
gateway_door_service_spec() {
  local p bin; p="$(gateway_door_port)"; bin="$(_gateway_door_bin)"
  jq -n --arg cmd "$(printf '%q' "$bin") gateway-door --state $(printf '%q' "$(gateway_state_dir)") --port $p" \
    --arg url "http://127.0.0.1:$p" --arg health "http://127.0.0.1:$p/healthz" '{
      name: "cel-gateway-door", cmd: $cmd, url: $url, health: $health,
      restart: "auto", env: {} }'
}

# The policy the door reads, from the box config: each door token's SHA-256 with
# its workspace and that workspace's mapped pool (null for core and an unmapped
# workspace), and the pool names. It is written from a config that reads clean
# only: an unreadable or faulty gateway.pools writes nothing, so the door keeps
# the policy it has and a launch of an unmapped workspace is never fenced by
# mistake (the caller of a launch refuses on rc 1).
gateway_door_policy_write() {
  local d js pools map rows="" t ws tok sha pool tmp
  d="$(gateway_door_dir)"
  mkdir -p "$d/tokens" && chmod 700 "$d" "$d/tokens" || return 1
  js="$(_gateway_pools_base_json 2>/dev/null)" && [ "$(jq -r .ok <<<"$js")" = true ] || return 1
  pools="$(jq -c '[.pools[].name]' <<<"$js")"
  map="$(jq -c '.workspace_pools // {}' <<<"$js")"
  for t in "$d/tokens"/*; do
    [ -f "$t" ] || continue
    ws="${t##*/}"
    tok="$(tr -d '\r\n' <"$t")"; [ -n "$tok" ] || return 1
    sha="$(printf '%s' "$tok" | sha256sum | cut -d' ' -f1)"
    pool="$(jq -r --arg w "$ws" '.[$w] // empty' <<<"$map")"
    rows="$rows$(jq -nc --arg s "$sha" --arg w "$ws" --arg p "$pool" \
      '{sha256: $s, workspace: $w, pool: (if $p == "" then null else $p end)}')"$'\n'
  done
  tmp="$(mktemp "$d/.policy.XXXXXX")" || return 1
  if jq -nc --argjson pools "$pools" --argjson callers "$(printf '%s' "$rows" | jq -sc .)" \
      '{schema: 1, pools: $pools, callers: $callers}' >"$tmp" \
     && chmod 600 "$tmp" && mv -f "$tmp" "$(gateway_door_policy_file)"; then
    return 0
  fi
  rm -f "$tmp"; return 1
}

# The workspace's door token, minted once in a 0600 file, and the policy written
# with it. A name that is not a workspace name (or "-" for core) is refused.
gateway_door_token_ensure() { # <workspace|->
  local ws="$1" f
  [[ "$ws" =~ ^(-|[A-Za-z0-9][A-Za-z0-9_-]*)$ ]] || return 1
  f="$(gateway_door_token_file "$ws")"
  mkdir -p "$(dirname "$f")" && chmod 700 "$(gateway_door_dir)" "$(dirname "$f")" || return 1
  _gateway_mint_secret "$f" || return 1
  chmod 600 "$f" || return 1
  gateway_door_policy_write
}

# Apply's door step: the runtime has the door, the policy is written, the
# service is registered and started, and the door answers. rc 1 otherwise, and
# the caller marks nothing applied.
_gateway_door_bring_up() {
  local bin out i=0
  bin="$(_gateway_door_bin)"
  out="$("$bin" gateway-door --probe 2>&1)" || true
  grep -qx 'usage: cel gateway-door' <<<"$out" \
    || { _gwp_err "the runtime at $bin has no gateway door - cel update, then apply again"; return 1; }
  gateway_door_policy_write \
    || { _gwp_err "cannot write the door's policy from gateway.pools - nothing applied"; return 1; }
  svc_box_write cel-gateway-door "$(gateway_door_service_spec)" \
    || { _gwp_err "cannot register the door service - nothing applied"; return 1; }
  # the door gets no descriptor of the apply's lock: a process that outlives the apply must not hold it (gateway_pools_lock_file)
  svc_listening "$(gateway_door_port)" || _gateway_pools_unlocked svc_start "" cel-gateway-door >/dev/null 2>&1 || true
  while [ "$i" -lt 10 ]; do
    gateway_door_ready && return 0
    sleep 0.5; i=$((i + 1))
  done
  _gwp_err "the gateway door is not answering on $(gateway_door_health_url) - nothing applied (cel gateway status)"
  return 1
}

# Clients' provider files take the door's URL only on a refresh: a launch keeps
# the URL a provider was written with, so apply refreshes pi's and OMP's files.
# 3 is a written file that left an id without capability data (doctor says it).
_gateway_door_refresh_writers() { # sets _GDR_ALL=1 when every model file was rewritten
  local rc; _GDR_ALL=1
  if have pi || [ -d "$(gateway_pi_dir)" ]; then
    rc=0; GATEWAY_PI_WRITE=refresh gateway_pi_models_write >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || { _GDR_ALL=0; _gwp_warn "pi's model file keeps the gateway's URL - cel gateway refresh"; }
  fi
  if have "omp" || [ -d "$(gateway_omp_dir)" ]; then
    rc=0; GATEWAY_PI_WRITE=refresh gateway_omp_models_write >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || { _GDR_ALL=0; _gwp_warn "OMP's model file keeps the gateway's URL - cel gateway refresh"; }
  fi
  return 0
}

# gateway.pools' names (well-formed ones; never omp, the omp-scope route's
# prefix), as a JSON array, or one a line.
_gateway_pool_names_json() {
  local p; p="$(cel_config_get_json gateway pools 2>/dev/null)" || p=""
  jq -c --arg re "$_GATEWAY_POOL_NAME_RE" '[objects | keys[] | select(test($re) and . != "omp")]' <<<"${p:-null}" 2>/dev/null \
    || printf '[]'
}
gateway_pool_names() { _gateway_pool_names_json | jq -r '.[]'; }
_gateway_is_pool() { [ -n "$1" ] && gateway_pool_names | grep -qxF -- "$1"; }

# A gateway Claude spelling: celgw/..., ompgw-claude/... or ompgw/claude/...
# whose last segment is a claude id (celgw/omp/<id>, ompgw-claude/<id>,
# celgw/<pool>/<id>, and a pool this box does not have).
gateway_claude_route_p() { # <model spelling>
  case "$1" in "$GATEWAY_OMP_PROVIDER"/*|ompgw-claude/*|ompgw/claude/*) [[ "${1##*/}" == claude-* ]] ;; *) return 1 ;; esac
}

# A pi model that ends as a Claude id at the gateway when the agent runs in a sandbox, whatever its profile's via: says, since the
# sandbox's proxy is its only way out: a bare id, anthropic/, claude/, ompgw-claude/ (with a pool or without one) or ompgw/claude/.
# Another provider's model (openrouter/anthropic/<id>, a Codex id) is not one: it keeps the launch it has.
gateway_sandbox_claude_p() { # <model spelling>
  case "$1" in claude-*|anthropic/claude-*|claude/claude-*|ompgw-claude/claude-*|ompgw-claude/*/claude-*|ompgw/claude/claude-*) return 0 ;; esac
  return 1
}

# CLAUDE CODE'S SWITCHES TO ANOTHER PROVIDER: any of them in a settings file sends a request past ANTHROPIC_BASE_URL. All that
# Claude Code 2.1.358 has, each measured (docs/gateway.md). A launch on the gateway route empties every one.
CLAUDE_ELSEWHERE_ENV=(CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY CLAUDE_CODE_USE_MANTLE
  CLAUDE_CODE_USE_ANTHROPIC_AWS CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD)

# CLAUDE CODE'S ALIASES ON A GATEWAY ROUTE, as the ids they stand for: a launch sets Claude Code's own alias settings from here,
# and once pools apply an alias on its line is launched as that id. [1m] is kept; any other spelling is given back as it is.
gateway_claude_alias_id() { # <alias>
  local long=""
  [[ "$1" != *"[1m]" ]] || long="[1m]"
  case "${1%"[1m]"}" in
    opus) printf 'claude-opus-5-6%s' "$long" ;;
    sonnet) printf 'claude-sonnet-5-6%s' "$long" ;;
    haiku) printf 'claude-haiku-5-5%s' "$long" ;;
    fable) printf 'claude-fable-5%s' "$long" ;;
    *) printf '%s' "$1" ;;
  esac
}

# A model on a Claude Code launch's line, as its gateway route takes one: <id>, or <pool>/<id> when it names a pool.
gateway_claude_line_model() { # <model spelling>
  local pool; pool="$(_gateway_spelled_pool "$1")"
  printf '%s%s' "${pool:+$pool/}" "$(gateway_claude_alias_id "${1##*/}")"
}

# The pool a gateway Claude spelling names, whether or not this box has it; nothing when it names none.
_gateway_spelled_pool() { # <model spelling>
  local rest="${1#"$GATEWAY_OMP_PROVIDER"/}"; rest="${rest#ompgw-claude/}"; rest="${rest#ompgw/claude/}"
  case "$rest" in anthropic/*|claude/*) rest="${rest#*/}" ;; esac
  [[ "$rest" != */* ]] || printf '%s' "${rest%%/*}"
}

# WHICH POOL A GATEWAY CLAUDE LAUNCH BILLS, once pools are applied. <workspace>
# is the launch's workspace name, `-` for a box-level launch (core belongs to no
# workspace), and empty when the caller cannot tell - refused, since guessing
# would bill the wrong person's pool. A workspace on gateway.workspace_pools is
# STRICT: it bills its mapped pool, so a pool spelled in the model, or set by a
# profile's pool:, review.pool or core.pool, that differs is refused by name,
# and an explicit overflow to another pool is refused too - nothing spills. A
# workspace not on the map, and core, keep the order they always had: a pool
# spelled in the model, then <pool setting> (<where> names it), then
# gateway.default_pool; the overflow is <overflow setting>, else
# gateway.default_overflow. Sets GATEWAY_POOL, GATEWAY_POOL_FROM,
# GATEWAY_POOL_OVERFLOW, GATEWAY_POOL_USABLE and GATEWAY_POOL_SIZE; rc 1 with
# GATEWAY_POOL_VETO saying why - a launch on it would be refused by the
# gateway, so it is refused before a pane spawns.
gateway_pool_for() { # <workspace|-|> <model spelling> <pool setting> <overflow setting> <where the settings are>
  GATEWAY_POOL="" GATEWAY_POOL_FROM="" GATEWAY_POOL_OVERFLOW="" GATEWAY_POOL_USABLE=0 GATEWAY_POOL_SIZE=0 GATEWAY_POOL_VETO=""
  local ws="$1" model="$2" want="$3" over="$4" where="$5"
  local js names mapped spelled spelled_from=""
  if ! js="$(_gateway_pools_base_json 2>/dev/null)"; then
    GATEWAY_POOL_VETO="$(cel_config_file) is unreadable, so gateway.pools is unknown - cel gateway pools --check"; return 1
  fi
  if [ "$(jq -r .ok <<<"$js")" != true ]; then
    GATEWAY_POOL_VETO="gateway.pools has a fault ($(jq -r '.faults[0].line' <<<"$js")) - cel gateway pools --check"; return 1
  fi
  names="$(jq -r '[.pools[].name] | join(", ")' <<<"$js")"
  if [ -z "$ws" ]; then
    GATEWAY_POOL_VETO="this launch cannot tell which workspace it is for, so the pool $model bills is unknown - refused (the gateway refuses an unprefixed claude id; cel gateway pools --check)"; return 1
  fi
  mapped=""
  [ "$ws" = - ] || mapped="$(jq -r --arg w "$ws" '.workspace_pools[$w] // empty' <<<"$js")"
  spelled="$(_gateway_spelled_pool "$model")"; [ -z "$spelled" ] || spelled_from="named in the model"
  if [ -n "$mapped" ]; then
    if [ -n "$spelled" ] && [ "$spelled" != "$mapped" ]; then
      GATEWAY_POOL_VETO="$ws's agents bill pool $mapped (gateway.workspace_pools); this launch names $spelled ($spelled_from)"; return 1
    fi
    if [ -n "$want" ] && [ "$want" != "$mapped" ]; then
      GATEWAY_POOL_VETO="$ws's agents bill pool $mapped (gateway.workspace_pools); this launch names $want ($where)"; return 1
    fi
    if [ -n "$over" ] && [ "$over" != "$mapped" ]; then
      GATEWAY_POOL_VETO="$ws's agents never overflow (gateway.workspace_pools is strict); this launch names overflow $over ($where)"; return 1
    fi
    GATEWAY_POOL="$mapped"; GATEWAY_POOL_FROM="gateway.workspace_pools"
  elif [ -n "$spelled" ]; then
    GATEWAY_POOL="$spelled"; GATEWAY_POOL_FROM="$spelled_from"
  elif [ -n "$want" ]; then
    GATEWAY_POOL="$want"; GATEWAY_POOL_FROM="$where"
  else
    GATEWAY_POOL="$(jq -r '.default_pool // empty' <<<"$js")"; GATEWAY_POOL_FROM="box default"
  fi
  if [ -z "$GATEWAY_POOL" ]; then
    GATEWAY_POOL_VETO="$model names no pool and gateway.default_pool is unset - the gateway refuses an unprefixed claude id; give the profile pool: or set gateway.default_pool in $(cel_config_file) (pools here: $names)"
    return 1
  fi
  if ! jq -e --arg p "$GATEWAY_POOL" 'any(.pools[]; .name == $p)' <<<"$js" >/dev/null; then
    GATEWAY_POOL_VETO="'$GATEWAY_POOL' ($GATEWAY_POOL_FROM) is no pool in gateway.pools (pools here: $names)"
    return 1
  fi
  if [ -n "$mapped" ]; then GATEWAY_POOL_OVERFLOW=""
  else GATEWAY_POOL_OVERFLOW="${over:-$(jq -r '.default_overflow // empty' <<<"$js")}"; fi
  if [ -n "$GATEWAY_POOL_OVERFLOW" ]; then
    if ! jq -e --arg p "$GATEWAY_POOL_OVERFLOW" 'any(.pools[]; .name == $p)' <<<"$js" >/dev/null; then
      GATEWAY_POOL_VETO="overflow '$GATEWAY_POOL_OVERFLOW' is no pool in gateway.pools (pools here: $names)"; return 1
    fi
    # an overflow onto the pool itself is no overflow
    [ "$GATEWAY_POOL_OVERFLOW" != "$GATEWAY_POOL" ] || GATEWAY_POOL_OVERFLOW=""
  fi
  read -r GATEWAY_POOL_USABLE GATEWAY_POOL_SIZE < <(jq -r --arg p "$GATEWAY_POOL" \
    '.pools[] | select(.name == $p) | "\([.accounts[] | select(.usable)] | length) \(.accounts | length)"' <<<"$js")
  if ! [ "${GATEWAY_POOL_USABLE:-0}" -gt 0 ] 2>/dev/null; then
    GATEWAY_POOL_VETO="pool $GATEWAY_POOL ($GATEWAY_POOL_FROM) has no usable account (all disabled or need login) - cel gateway pools --check"
    return 1
  fi
  return 0
}

# One row per claude credential in the vault: {file, id, prefix, pool};
# pool is null for an account gateway.pools does not name.
_gateway_pools_plan() { # <gateway_pools_json>
  local f base hash acct prefix rows=""
  for f in "$(gateway_auth_dir)"/claude-*.json; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"; hash="${base#claude-}"; hash="${hash%%-*}"
    acct="$(_gateway_file_account "$f")"; acct="${acct#* * }"; acct="${acct:-${hash:0:6}}"
    prefix="$(jq -r 'if type == "object" then (.prefix // "" | tostring) else "" end' "$f" 2>/dev/null)"
    rows="$rows$(jq -nc --arg file "$base" --arg id "$acct" --arg pre "$prefix" --argjson P "$1" \
      '{file: $file, id: $id, prefix: $pre, pool: ([$P.pools[] | select(any(.accounts[]; .id == $id)) | .name][0] // null)}')
"
  done
  printf '%s' "$rows" | jq -sc '.'
}

# Whether the pools are applied and a claude account in the plan would still change its prefix (the feed's apply_waits): true
# when applied and some account with a pool has a prefix that is not its pool. An unpooled account is refused by the apply, not
# waited for.
_gateway_apply_waits() { # <plan json>
  if gateway_pools_applied && jq -e 'any(.[]; .pool != null and .prefix != .pool)' >/dev/null <<<"$1"; then printf true; else printf false; fi
}

# THE OUTCOME OF AN APPLY OR A SAVE. A person reads it as lines; with --json it
# is collected instead and printed as one object: _GWP_JSON, the first refusal
# (_GWP_REFUSED), the faults the check gave (_GWP_FAULTS), its warnings
# (_GWP_WARNINGS) and the account prefixes the apply changed (_GWP_CHANGED).
_GWP_JSON=0 _GWP_REFUSED="" _GWP_FAULTS='[]' _GWP_WARNINGS='[]' _GWP_CHANGED=() _GWP_GIVEN="" _GWP_AFFECTED=null _GWP_CONFIRM=""
_GWP_NEEDS=false _GWP_LIST_CHANGED=false _GWP_WAITS=false
_gwp_say() { [ "$_GWP_JSON" = 1 ] || printf '%s\n' "$1"; }
_gwp_ok() { [ "$_GWP_JSON" = 1 ] || c_ok "$1"; }
_gwp_warn() { [ "$_GWP_JSON" = 1 ] || c_warn "$1"; }
# 1 while `cel gateway pools look` runs (gateway_pools_look), never from the environment: this line sets it when the file is read.
_GWP_LOOK=0
_gwp_err() { if [ "$_GWP_JSON" = 1 ]; then [ -n "$_GWP_REFUSED" ] || _GWP_REFUSED="$1"; else c_err "$1"; fi; }
_gwp_changed_json() { printf '%s\n' "${_GWP_CHANGED[@]:-}" | jq -Rsc 'split("\n") | map(select(length > 0))'; }

# An agent is this process or a launch above it with a role mark (cel_agent_marked,
# the rule cel-inbox applies); prints the mark, or nothing for a person.
_gateway_pools_agent() {
  declare -F cel_agent_marked >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/identity.sh"
  cel_agent_marked || true
}

# --- what an apply would stop serving ---------------------------------------
#
# An apply prefixes each claude account with its pool and refuses an unprefixed
# claude id (force-model-prefix). Nothing relaunches an agent, so a pipeline
# run's step, a sandbox agent and a box agent keep the model id they were
# launched with, and the gateway refuses their Claude requests from the apply on.
# These readers name each one the apply would break, from the plan it would
# make: an id is still served after the apply when it is not a claude id (Codex
# is never pooled), or its pool prefix is a pool that keeps an account in the
# plan. A model that cannot be read, and a source that cannot be read, is "cannot
# tell": it is listed and asked about, never counted as fine. A box agent alone
# is never asked about: it is listed by name with the restart it needs. The
# readers only read - nothing here patches, restarts or relaunches.

# A bare claude model id: claude-..., or one of the runtimes' aliases.
_gateway_claude_id_p() {
  case "$1" in claude-*|claude|opus|sonnet|haiku|fable|opusplan|best|opus\[*|sonnet\[*|haiku\[*|fable\[*|opusplan\[*|best\[*) return 0 ;; esac
  return 1
}

# THE FATE OF ONE MODEL SPELLING AFTER THE APPLY. Args: <spelling> <the pools that
# keep an account in the plan, one a line>. Prints served, refused or unknown (an
# empty spelling or the runtime's "default": nothing to read). The gateway's own
# routes come off first (celgw/, ompgw/, ompgw-claude/, ompgw-codex/, celgw-codex/,
# gw/), then the spellings that name no pool (omp/, anthropic/, claude/); what is
# left is <pool>/<id> or <id>. A claude id is served only under a pool that keeps
# an account; any other id is not claude and is served.
_gateway_spelling_after_apply() {
  local s="$1" keep="$2" pool="" bare
  case "$s" in ""|default) printf unknown; return 0 ;; esac
  case "$s" in celgw/*|celgw-codex/*|ompgw/*|ompgw-claude/*|ompgw-codex/*|gw/*) s="${s#*/}" ;; esac
  case "$s" in omp/*|anthropic/*|claude/*) s="${s#*/}" ;; esac
  case "$s" in */*) pool="${s%%/*}"; bare="${s#*/}" ;; *) bare="$s" ;; esac
  if _gateway_claude_id_p "$bare"; then
    if [ -n "$pool" ] && grep -qxF -- "$pool" <<<"$keep"; then printf served; else printf refused; fi
  else
    printf served
  fi
}

# The pools that keep an account in the plan (the apply's plan JSON), one a line.
_gateway_plan_pools() { jq -r '[.[] | select(.pool != null) | .pool] | unique[]' <<<"$1"; }

# THE BOX'S LIVE AGENTS as `cel agent list --json` gives them: Rex receipts with
# their launch words, and Herdr panes. One JSON object a line. rc 1 when the list
# cannot be read.
_gateway_box_rows() {
  local out
  # without the apply's lock: a listing may leave a refresh behind
  out="$(_gateway_pools_unlocked "$CEL_ROOT/bin/cel" agent list --json 2>/dev/null)" || return 1
  jq -e '.result.agents | type == "array"' >/dev/null 2>&1 <<<"$out" || return 1
  jq -c '.result.agents[]' <<<"$out"
}

# THE SANDBOX AGENTS, read from their receipts (as doctor.sh reads them, so this
# works whether or not the runtime is built): one TAB line a live agent sandbox -
# id, agent, workspace, state, and the models its token may use, comma-joined.
# A receipt that is not JSON is a line `unreadable<TAB>file`. Destroyed and failed
# sandboxes are over and not listed.
_gateway_sandbox_rows() {
  local f out
  for f in "${XDG_DATA_HOME:-$HOME/.local/share}/cel/sandbox/receipts"/*.json; do
    [ -f "$f" ] || continue
    if ! out="$(jq -r 'select(.purpose == "agent" and .state != "destroyed" and .state != "failed")
        | [(.id // ""), (.agent // ""), (.workspace // ""), (.state // ""), ((.caps.models // []) | join(","))] | join("\u001f")' "$f" 2>/dev/null)"; then
      printf 'unreadable\x1f%s\n' "${f##*/}"; continue
    fi
    [ -z "$out" ] || printf '%s\n' "$out"
  done
}

# THE PIPELINE RUNS IN PROGRESS, in every registered workspace that keeps runs
# (<ws>/.cel/runs: a workspace without it has no run). One TAB line a running
# agent step: run, workspace, product, run id, step id, the step's agent, when it
# started and its time limit in seconds. A run or workspace that cannot be read
# is a line `unread<TAB>what<TAB>why`. A finished run is not listed.
_gateway_run_rows() {
  local name path out row prod id st
  declare -F registry_names >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/registry.sh"
  registry_names >/dev/null 2>&1 \
    || { printf 'unread\x1fthe workspace registry\x1fit cannot be read, so no run is read\n'; return 0; }
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    path="$(registry_path "$name" 2>/dev/null)" || path=""
    if [ -z "$path" ] || [ ! -d "$path" ]; then
      printf 'unread\x1fworkspace %s\x1fits folder is missing, so its runs cannot be read\n' "$name"; continue
    fi
    [ -d "$path/.cel/runs" ] || continue
    if ! out="$(cd "$path" && "$CEL_ROOT/bin/cel" pipeline run list --json 2>/dev/null)" \
        || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$out"; then
      printf 'unread\x1fworkspace %s\x1fcel pipeline run list did not answer\n' "$name"; continue
    fi
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      prod="$(jq -r '.product // ""' <<<"$row")"; id="$(jq -r '.id // ""' <<<"$row")"
      if jq -e 'has("error")' >/dev/null 2>&1 <<<"$row"; then
        printf 'unread\x1frun %s %s\x1fits record cannot be read (%s)\n' "$prod" "$id" "$(jq -r '.error' <<<"$row" | tr '\n' ' ')"
        continue
      fi
      [ "$(jq -r '.status // ""' <<<"$row")" != done ] || continue
      if ! st="$(cd "$path" && "$CEL_ROOT/bin/cel" pipeline run show "$prod" "$id" --json 2>/dev/null)" \
          || ! jq -e '.steps | type == "array"' >/dev/null 2>&1 <<<"$st"; then
        printf 'unread\x1frun %s %s\x1fcel pipeline run show did not answer\n' "$prod" "$id"; continue
      fi
      jq -r --arg ws "$name" --arg p "$prod" --arg id "$id" '.steps[] | select(.state == "running" and ((.agent // "") != ""))
        | ["run", $ws, $p, $id, .id, .agent, (.started_at // ""), ((.timeout_secs // "") | tostring)] | join("\u001f")' <<<"$st"
    done < <(jq -c '.[]' <<<"$out")
  done < <(registry_names 2>/dev/null)
}

# The model a box agent's restart line starts it on, whatever its profile says: "named<TAB><model>" for the --model in its
# launch words or the model a lane remembers, "none<TAB>" when neither names one, "unknown<TAB>" when a lane's memory cannot
# be read.
_gateway_row_named() { # <row json>
  local row="$1" model cwd rt lf lm
  model="$(jq -r '(.relaunch // []) as $a | ($a | index("--model")) as $i | if $i == null then "" else ($a[$i + 1] // "") end' <<<"$row")"
  if [ -n "$model" ]; then printf 'named\t%s' "$model"; return 0; fi
  # A lane keeps its model in <its folder>/launch-model (run.sh _run_lane_choices_commit), never in its relaunch words, so that
  # file's model comes before the profile's. A file that cannot be read or parsed, or names no model, is unknown (never fine); a
  # file for another runtime is not this lane's model; a lane with no folder on its receipt has no file to read, so is unknown.
  if jq -e '(.relaunch // []) | index("--lane") != null' >/dev/null <<<"$row"; then
    cwd="$(jq -r '.cwd // ""' <<<"$row")"; rt="$(jq -r '.agent // ""' <<<"$row")"
    [ -n "$cwd" ] || { printf 'unknown\t'; return 0; }
    lf="$cwd/launch-model"
    if [ -e "$lf" ]; then
      if [ ! -f "$lf" ] || [ ! -r "$lf" ] || ! jq -e 'type == "object"' "$lf" >/dev/null 2>&1; then printf 'unknown\t'; return 0; fi
      if [ "$(jq -r '.runtime // ""' "$lf")" = "$rt" ]; then
        lm="$(jq -r 'if (.model | type) == "string" then .model else "" end' "$lf")"
        if [ -n "$lm" ]; then printf 'named\t%s' "$lm"; else printf 'unknown\t'; fi
        return 0
      fi
    fi
  fi
  printf 'none\t'
}

# Where a Claude Code agent's launch sends it: `gateway`, `own` (the box's own login), or nothing when that cannot be told. Its
# line's profile says, else the one bound to its role, read in the order the launch reads them (cel_run_role, lib/run.sh).
_gateway_row_route() { # <row json> <the profile its line names, or ""> <workspace dir>
  local role product key via profile="$2"; local -a keys=()
  IFS=$'\x1f' read -r role product < <(jq -r '(.relaunch // []) as $a | ($a | index("--product")) as $i
    | [(.role // ""), (if $i == null then .product // "" else $a[$i + 1] // "" end)] | join("\u001f")' <<<"$1")
  case "$role" in
    # core has a gateway route on omp and pi only (_run_core_check)
    core) printf own; return 0 ;;
    solo) keys=(solo orchestrator) ;;
    orchestrator) keys=(orchestrator) ;;
    lead) keys=(lead solo orchestrator) ;;
  esac
  [ -d "$3" ] || return 0
  if [ -z "$profile" ]; then
    [ "${#keys[@]}" -gt 0 ] || return 0
    for key in "${keys[@]}"; do
      profile="$(role_profile_for "$3" "$key" "$product" 2>/dev/null)" || return 0
      [ -z "$profile" ] || break
    done
    # nothing bound: Claude Code is there as the default runtime, which has no route
    [ -n "$profile" ] || { printf own; return 0; }
  fi
  profile_exists "$3" "$profile" 2>/dev/null || return 0
  via="$(profile_get "$3" "$profile" via 2>/dev/null)" || return 0
  if [ "$via" = gateway ]; then printf gateway; else printf own; fi
}

# The epoch second an agent's process began, from its receipt's pid_start (its start in clock ticks since boot, /proc's field 22)
# and the boot time. The kernel gives the boot in whole seconds, so a second less: the earlier of the two, never later than the
# start was. Nothing when the receipt has no start, or /proc has no boot time.
_gateway_row_started() { # <row json>
  local ticks boot
  ticks="$(jq -r '.pid_start // "" | tostring' <<<"$1")"
  [[ "$ticks" =~ ^[0-9]+$ ]] || return 0
  boot="$(awk '/^btime /{print $2}' /proc/stat 2>/dev/null)"; [ -n "$boot" ] || return 0
  printf '%s' "$((boot + ticks / $(getconf CLK_TCK) - 1))"
}

# The model an omp or pi agent's running process has shown in its session (session_model_now), or nothing: another runtime, a
# session that cannot be read, a process that has answered nothing yet, or a row that does not say when its process began.
# A row that _gateway_rows_sessions has read keeps the answer (session_model), so that one list reads each session once.
_gateway_row_session() { # <row json>
  local rt f known started
  IFS=$'\x1f' read -r rt f known < <(jq -r '[(.agent // ""), (.agent_session | if type == "object" then (.value // "") else "" end | tostring),
    (if has("session_model") then "=" + (.session_model // "") else "" end)] | join("\u001f")' <<<"$1")
  case "$rt" in omp|pi) ;; *) return 0 ;; esac
  if [ -n "$known" ]; then printf '%s' "${known#=}"; return 0; fi
  [ -n "$f" ] || return 0
  started="$(_gateway_row_started "$1")"; [ -n "$started" ] || return 0
  declare -F session_model_now >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/session-model.sh"
  session_model_now "$f" "$started"
}

# The box rows on stdin, each omp and pi one with its session's model, "" when its line has to answer.
_gateway_rows_sessions() {
  local row
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    case "$(jq -r '.agent // ""' <<<"$row")" in
      omp|pi) jq -c --arg m "$(_gateway_row_session "$row")" '.session_model = $m' <<<"$row" ;;
      *) printf '%s\n' "$row" ;;
    esac
  done
}

# What a box agent runs, in the words of _gateway_row_line_spelling. THE SESSION COMES BEFORE THE LINE: the owner can choose
# another model in an open session, and its requests are on that one, while the receipt and the launch line go on naming the
# model it was started with. The line answers only where no session does. A session on a direct provider is not the gateway's.
_gateway_row_spelling() { # <row json>
  local m; m="$(_gateway_row_session "$1")"
  [ -n "$m" ] || { _gateway_row_line_spelling "$1"; return 0; }
  case "$(gateway_model_route "$m")" in
    gateway*) printf 'gw\t%s' "$m" ;;
    -*) _gateway_row_line_spelling "$1" ;;
    *) printf 'direct\t' ;;
  esac
}

# The session's model when the agent's line would start it on another one, so that the restart line has to name it; nothing
# when the line starts the same model, or when it cannot be told which one it starts.
_gateway_row_switched() { # <row json>
  local m kind line
  m="$(_gateway_row_session "$1")"; [ -n "$m" ] || return 0
  IFS=$'\t' read -r kind line < <(_gateway_row_line_spelling "$1")
  [ "$kind" = gw ] && [ -n "$line" ] || return 0
  [ "$(gateway_model_bare_id "$m")" = "$(gateway_model_bare_id "$line")" ] || printf '%s' "$m"
}

# A box agent's model spelling, from its receipt: "gw<TAB><spelling>" for a launch
# through the gateway, "direct<TAB>" for one that runs on the box's own login
# (its profile is not via gateway), or "unknown<TAB>" when the receipt names no
# model that can be read. The spelling is the gateway_model the launch was recorded
# with, else the model its restart line names, else its profile's model. Once the
# pools apply, a claude profile launch names its pool: a receipt from before cel
# kept that does not say which, so that is unknown too.
_gateway_row_line_spelling() { # <row json>
  local row="$1" gm kind model profile ws via pm
  declare -F profile_get >/dev/null 2>&1 || { . "${BASH_SOURCE[0]%/*}/workspace.sh"; . "${BASH_SOURCE[0]%/*}/profiles.sh"; }
  gm="$(jq -r '.gateway_model // ""' <<<"$row")"
  if [ -n "$gm" ]; then printf 'gw\t%s' "$gm"; return 0; fi
  IFS=$'\t' read -r kind model < <(_gateway_row_named "$row")
  profile="$(jq -r '(.relaunch // []) as $a | ($a | index("--profile")) as $i | if $i == null then "" else ($a[$i + 1] // "") end' <<<"$row")"
  ws="$(jq -r '.workspace // ""' <<<"$row")"
  # A CLAUDE CODE AGENT WITH NO ID ON ITS RECEIPT, whose line names a bare id or an alias, may be on the box's own login, which
  # the apply does not touch, or on the gateway since before the id was kept (b265). The missing id proves neither: its route does.
  if [ "$kind" = named ] && [[ "$model" != */* ]] && [ "$(jq -r '.agent // ""' <<<"$row")" = claude ]; then
    case "$(_gateway_row_route "$row" "$profile" "$ws")" in
      gateway) ;;
      own) kind=direct ;;
      *) kind=unknown ;;
    esac
  fi
  case "$kind" in
    named) printf 'gw\t%s' "$model"; return 0 ;;
    unknown|direct) printf '%s\t' "$kind"; return 0 ;;
  esac
  if [ -z "$profile" ] || [ ! -d "$ws" ] || ! profile_exists "$ws" "$profile" 2>/dev/null; then printf 'unknown\t'; return 0; fi
  via="$(profile_get "$ws" "$profile" via 2>/dev/null || true)"
  [ "$via" = gateway ] || { printf 'direct\t'; return 0; }
  pm="$(profile_get "$ws" "$profile" model 2>/dev/null || true)"
  if gateway_pools_applied && _gateway_claude_id_p "$(gateway_model_bare_id "$pm")"; then printf 'unknown\t'; return 0; fi
  if [ -n "$pm" ]; then printf 'gw\t%s' "$pm"; else printf 'unknown\t'; fi
}

# A Codex id on the gateway's own route: omp's celgw-codex/ or pi's ompgw-codex/ spelling.
_gateway_codex_spelling_p() { # <spelling>
  case "$1" in celgw-codex/*|ompgw-codex/*) return 0 ;; esac
  return 1
}

# An omp or pi agent on a gateway Codex spelling holds the key it had before the apply, so its requests are refused once the pools
# apply, until it starts again. It is stale (rc 0) when the pools are not applied yet, when its process began before the first apply
# had rewritten the model files (first_applied_at, _gwp_stamp_first), or when either time is not known. Any other agent, or a
# spelling that is not Codex's, is not stale (rc 1).
_gateway_row_codex_stale() { # <row json> <spelling>
  local rt at at_s started
  rt="$(jq -r '.agent // ""' <<<"$1")"
  case "$rt" in omp|pi) ;; *) return 1 ;; esac
  _gateway_codex_spelling_p "$2" || return 1
  gateway_pools_applied || return 0
  at="$(jq -r '.first_applied_at // ""' "$(gateway_pools_applied_file)" 2>/dev/null)"
  [ -n "$at" ] && at_s="$(date -u -d "$at" +%s 2>/dev/null)" || return 0
  started="$(_gateway_row_started "$1")"
  [ -n "$started" ] || return 0
  [ "$started" -lt "$at_s" ]
}

# The fate of one box agent after the apply, as "<verdict> <US> <spelling>": served, refused, unknown (its model is not
# known) or direct (its profile runs on the box's own login, which the apply does not touch). A Codex spelling the gateway
# serves is refused when the agent is stale (_gateway_row_codex_stale).
_gateway_box_verdict() { # <row json> <keep>
  local kind sp v
  IFS=$'\t' read -r kind sp < <(_gateway_row_spelling "$1")
  case "$kind" in direct|unknown) printf '%s\x1f' "$kind"; return 0 ;; esac
  v="$(_gateway_spelling_after_apply "$sp" "$2")"
  if [ "$v" = served ] && _gateway_row_codex_stale "$1" "$sp"; then v=refused; fi
  printf '%s\x1f%s' "$v" "$sp"
}

# A line the owner is asked about that cannot be read or told, with why, in cel's words.
_gwa_unread_add() { # <line> <why>
  _GWA_UNREAD+=("$(jq -nc --arg l "$1" --arg w "$2" '{line: $l, why: $w, text: ("cannot tell about " + $l + ": " + $w)}')")
}

_GWA_UNSETTLED="; no pool is settled for it yet (no default pool), so which one it starts on is not known"
# The pool a box agent's workspace bills: the map's, core's own, or the box default; nothing when none is settled.
_gwa_row_pool() { # <box row>
  local ws wsn mapped="" settings
  settings="$(gateway_pool_settings_json)"
  if [ "$(jq -r '.name // ""' <<<"$1")" = core ]; then
    mapped="$(cel_config_get core pool)"
    [ -n "$mapped" ] || mapped="$(manifest_default core 2>/dev/null | jq -r '.pool // empty' 2>/dev/null)" || mapped=""
  else
    ws="$(jq -r '.workspace // ""' <<<"$1")"; wsn="${ws##*/}"
    [ -z "$ws" ] || wsn="$(ws_name "$ws" 2>/dev/null || printf '%s' "$wsn")"
    mapped="$(jq -r --arg w "$wsn" '.workspace_pools[$w] // empty' <<<"$settings")"
  fi
  _gateway_pool_of true "$mapped" "$(jq -r '.default_pool // empty' <<<"$settings")"
}
# The refusal of a list that is not whole: cel could not look at every agent, or could not put the list together.
_gwa_blind_row() { # <why>
  jq -nc --arg w "$1" '{name: "the running agents",
    text: "Cel could not look at every running agent (\($w)), so this list may leave one out that the apply would cut off. Run cel agent list to see why, then run this again."}'
}
# EVERY AGENT LOOKED AT LEAVES SOMETHING: an entry (named, refused, or cannot tell), or the judge's own word that the apply leaves it
# alone (_GWA_LEFT=1). One that left neither had a step fail on the way, and is a cannot-tell line.
_GWA_LEFT=0
_gwa_made() { printf '%s' "$((${#_GWA_RUNS[@]} + ${#_GWA_SBX[@]} + ${#_GWA_AGT[@]} + ${#_GWA_UNREAD[@]} + ${#_GWA_REFUSALS[@]}))"; }
_gwa_accounted() { # <name> <the entries made before it was judged>
  [ "$_GWA_LEFT" = 1 ] || [ "$(_gwa_made)" -gt "$2" ] || _gwa_unread_add "agent $1" "what becomes of it could not be told"
}
# The entries, each a JSON object on a line, as one JSON array ([] for none).
_gwa_arr_json() { # [entry...]
  if [ "$#" -eq 0 ]; then printf '[]'; else printf '%s\n' "$@" | jq -sc .; fi
}

# When a step's time limit ends (its start plus its limit, UTC to the minute), or nothing when either is not known.
_gwa_stops_by() { # <started at> <limit in seconds>
  local e
  [ -n "$1" ] && [[ "$2" =~ ^[0-9]+$ ]] || return 0
  e="$(date -u -d "$1" +%s 2>/dev/null)" || return 0
  date -u -d "@$((e + $2))" +%Y-%m-%dT%H:%MZ 2>/dev/null || return 0
}

# The box agent of one name that is not in a sandbox (its receipt, one JSON object), or nothing.
_gwa_box_row_named() { # <name> <box rows>
  jq -rnc --arg n "$1" 'first(inputs | select(.name == $n and ((.sandbox // "") == ""))) | tojson' <<<"$2" 2>/dev/null || true
}

# The sandbox lines of one agent name in one workspace (every live receipt of it there), or nothing.
_gwa_sbx_rows_named() { # <agent> <workspace> <sandbox rows>
  awk -F $'\x1f' -v a="$1" -v w="$2" '$2 == a && $3 == w' <<<"$3"
}

# A sandbox's models after the apply: served, unknown, or refused with the refused models (comma-joined) after a US.
_gwa_sandbox_verdict() { # <models, comma-joined> <keep>
  local models="$1" keep="$2" m v refused="" unknown=0
  local -a ms=()
  [ -n "$models" ] || { printf 'unknown\x1f'; return 0; }
  IFS=, read -ra ms <<<"$models"
  for m in "${ms[@]}"; do
    v="$(_gateway_spelling_after_apply "$m" "$keep")"
    case "$v" in served) ;; refused) refused="${refused:+$refused, }$m" ;; *) unknown=1 ;; esac
  done
  if [ -n "$refused" ]; then printf 'refused\x1f%s' "$refused"
  elif [ "$unknown" = 1 ]; then printf 'unknown\x1f'
  else printf 'served\x1f'; fi
}

# The restart line a box agent needs: its own launch words with --restart (empty when its receipt keeps none), with <model>
# as its --model when one is given.
_gwa_restart_of() { # <box row> [model]
  jq -r --arg m "${2:-}" '(.relaunch // []) as $a | ($a | index("--model")) as $i
    | if ($a | length) == 0 then "" else
        ["cel"] + (if $m == "" then $a elif $i == null then $a + ["--model", $m] else $a[:$i + 1] + [$m] + $a[$i + 2:] end) + ["--restart"]
        | join(" ") end' <<<"$1"
}

# A Codex agent's restart line: its own launch words, with the model its session runs when that is not the one its line starts
# (_gateway_row_switched). Never respelled: a pool's spelling is for Claude's ids (_gwa_launch_model), and a Codex id has none.
_gwa_codex_restart() { # <box row>
  _gwa_restart_of "$1" "$(_gateway_row_switched "$1")"
}

# What a refused agent's requests are, in the words of its spelling after the apply. A Codex spelling is refused because the agent
# holds the key it had before the apply (_gateway_row_codex_stale); a Claude one because the gateway no longer serves it.
_gwa_refused_words() { # <spelling>
  if _gateway_codex_spelling_p "$1"; then printf 'its Codex requests are refused from then on, since it holds the key from before the apply'
  else printf 'its Claude requests are refused from then on'; fi
}

# A refused spelling, as a launch takes it once pools apply. A launch puts a gateway id that names no pool on its workspace's
# own (_profile_gateway_pool, lib/profiles.sh), so only a named pool this box does not have (celgw/omp/<id>) is taken out.
# Claude Code's launch on a gateway profile does so for a bare claude id and an alias too. Nothing for a spelling no launch
# puts on a pool: those two on another runtime, or an alias that stands for no one id (opusplan).
_gwa_launch_model() { # <spelling> <runtime>
  # the gateway's own spelling keeps its prefix below: it is what sends a launch with no gateway profile there
  if [ "$2" = claude ] && ! gateway_claude_route_p "$1"; then
    [[ "$(gateway_claude_alias_id "${1##*/}")" != claude-* ]] || printf '%s' "${1##*/}"
    return 0
  fi
  gateway_claude_route_p "$1" || return 0
  if [ -z "$(_gateway_spelled_pool "$1")" ]; then printf '%s' "$1"
  elif [[ "$1" == "$GATEWAY_OMP_PROVIDER"/* ]]; then printf '%s/%s' "$GATEWAY_OMP_PROVIDER" "${1##*/}"
  else printf 'ompgw-claude/%s' "${1##*/}"; fi
}

# THE OPENCODE PROFILES IN THE LIST (b320 a3): OpenCode cannot be started through the gateway after the apply yet, so each profile of
# OpenCode that goes through it is named in each workspace it is in, as an agent entry: shown, and not in the sum. One read of each
# registered workspace's merged settings, and one jq over its profiles. A profile's runtime is its own, else the workspace's
# orchestrator runtime (as _gateway_claude_profile_unbilled reads it); it goes through the gateway by via: gateway, or by a model on a
# gateway route.
_gwa_opencode_profiles() {
  local name path rows p m text file
  declare -F registry_names >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/registry.sh"
  declare -F _run_profile_file >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/run.sh"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    path="$(registry_path "$name" 2>/dev/null)" || continue
    [ -d "$path" ] || continue
    rows="$(_yqr_ws -r "$_WS_PROFILES"' | ((try .runtime.orchestrator catch null) // "claude") as $dr
      | to_entries[] | (.value // {}) as $o | (($o.runtime // "") | if . == "" then $dr else . end) as $rt
      | (($o.model // "") | tostring) as $m
      | select($rt == "opencode" and ((($o.via // "") == "gateway") or ($m | test("^(ompgw-claude/|ompgw-codex/|celgw)"))))
      | [.key, $m] | @tsv' "$path")" || { _gwa_unread_add "the profiles of workspace $name" "its settings cannot be read"; continue; }
    while IFS=$'\t' read -r p m <&3; do
      [ -n "$p" ] || continue
      file="$path/$(_run_profile_file "$path" "$p")"
      text="profile $p of workspace $name ($file): OpenCode cannot be started through the gateway after the apply yet; its agents need another runtime until cel can"
      _GWA_AGT+=("$(jq -nc --arg n "profile $p" --arg ws "$path" --arg m "$m" --arg t "$text" \
        '{name: $n, runtime: "opencode", workspace: $ws, model: $m, restart: null, text: $t}')")
    done 3<<<"$rows"
  done < <(registry_names 2>/dev/null)
}

# THE AFFECTED LIST OF AN APPLY, from the plan it would make. Sets _GWP_AFFECTED, the object {runs, sandboxes, agents,
# unread, claude...}, each entry carrying cel's own words in text. _GWP_CONFIRM is the sum of what the owner confirms - the runs,
# the sandboxes, the unread lines and what asks for his word of his own Claude Code (_gwa_claude_words) - 16 hex; _GWP_NEEDS says
# whether there is any of them. Box agents are
# listed but are not in the sum: the owner is never asked about a box agent alone. A step, sandbox or agent is named
# once: a run's step is listed with its run, and its agent is not listed again on its own.
#
# ERREXIT IS OFF IN HERE (local - puts it back). bin/cel runs under set -e, and a `read < <(f)` inside f's own process substitution
# answers 1 when the text has no line end, so under it the judge ended before it had said its verdict: the owner's own command named
# no running agent at all, with exit code 0, while every test that called this function named them. A verdict that is empty all the
# same is an unread line, never nothing.
_gateway_affected_compute() { # <plan json>
  local -; set +e
  declare -F claude_route_read >/dev/null || . "${BASH_SOURCE[0]%/*}/claude-route.sh"
  local plan="$1" keep out box="" sbx="" matched="" matched_sbx="" kind a b c d e f g verdict sp named switched refused row name rt ws wsn words text
  local line stops sbrs sid sag sws sst smodels rids rmodels unk what to by_line=""
  keep="$(_gateway_plan_pools "$plan")"
  # the owner's settings file, before the agents: one that takes its route from it is judged on his new lines too
  local ownr _GWA_OWNER_AFTER=""
  ownr="$(claude_route_owner_report "$(jq -r '.default_pool // empty' <<<"$(gateway_pool_settings_json)")" 2>/dev/null)" || ownr=""
  [ -n "$ownr" ] || ownr='{"path":null,"state":"unreadable"}'
  [ "$(jq -r '.wants // empty' <<<"$ownr")" != lines ] || _GWA_OWNER_AFTER="$(jq -c .layer_after <<<"$ownr")"
  _GWA_RUNS=() _GWA_SBX=() _GWA_AGT=() _GWA_UNREAD=() _GWA_REFUSALS=()
  # How many agents cel agent list shows, and how many of them were judged below: a list that is short of one refuses the apply.
  local listed=0 looked=0 made
  _GWA_BLIND=""
  if out="$(_gateway_box_rows)"; then
    listed="$(grep -c . <<<"$out")"
    box="$(_gateway_rows_sessions <<<"$out")"
  else
    _GWA_BLIND="cel agent list cannot be read"
    _gwa_unread_add "the box's agents" "$_GWA_BLIND"
  fi
  while IFS=$'\x1f' read -r a b c d e; do
    [ -n "$a" ] || continue
    if [ "$a" = unreadable ]; then _gwa_unread_add "sandbox receipt $b" "it is not JSON, so its sandbox cannot be read"; continue; fi
    sbx+="$a"$'\x1f'"$b"$'\x1f'"$c"$'\x1f'"$d"$'\x1f'"$e"$'\n'
  done < <(_gateway_sandbox_rows)

  # 1. the pipeline runs in progress: each running step names its agent, and the agent's receipt gives the spelling
  while IFS=$'\x1f' read -r kind a b c d e f g; do
    case "$kind" in
      unread) _gwa_unread_add "$a" "$b"; continue ;;
      run) ;;
      *) continue ;;
    esac
    # a: workspace, b: product, c: run id, d: step id, e: the step's agent, f: when it started, g: its limit in seconds
    line="run $b $c, step $d ($e)"
    matched+="$e"$'\n'
    row="$(_gwa_box_row_named "$e" "$box")"
    if [ -n "$row" ]; then
      IFS=$'\x1f' read -r verdict sp < <(_gateway_box_verdict "$row" "$keep")
      case "$verdict" in
        refused)
          stops="$(_gwa_stops_by "$f" "$g")"
          text="$line: $(_gwa_refused_words "$sp"); the step stops when it times out${stops:+, by $stops}; its work is kept; start it again after the apply"
          _GWA_RUNS+=("$(jq -nc --arg p "$b" --arg id "$c" --arg step "$d" --arg ag "$e" --arg m "$sp" --arg s "$stops" --arg t "$text" \
            '{product: $p, id: $id, step: $step, agent: $ag, sandbox: null, model: $m, stops_by: ($s | if . == "" then null else . end), text: $t}')")
          ;;
        served|direct) ;;
        *) _gwa_unread_add "$line" "its model is not known" ;;
      esac
      continue
    fi
    # Every live sandbox of this agent name in the run's workspace is judged. The step is refused when any is, and names the
    # refused ones; those ids are left out of the sandbox loop below, and only those. A sandbox that is only unknown is listed
    # there on its own, as the step's line says only that the step's model is not known.
    sbrs="$(_gwa_sbx_rows_named "$e" "$a" "$sbx")"
    if [ -n "$sbrs" ]; then
      rids="" rmodels="" unk=0
      while IFS=$'\x1f' read -r sid sag sws sst smodels; do
        IFS=$'\x1f' read -r verdict refused < <(_gwa_sandbox_verdict "$smodels" "$keep")
        case "$verdict" in
          refused)
            rids="${rids:+$rids, }$sid"; matched_sbx+="$sid"$'\n'
            case ", $rmodels, " in *", $refused, "*) ;; *) rmodels="${rmodels:+$rmodels, }$refused" ;; esac ;;
          served) ;;
          *) unk=1 ;;
        esac
      done <<<"$sbrs"
      if [ -n "$rids" ]; then
        stops="$(_gwa_stops_by "$f" "$g")"
        what=sandbox; case "$rids" in *,*) what=sandboxes ;; esac
        text="$line, in $what $rids: its Claude requests are refused from then on; the step stops when it times out${stops:+, by $stops}; its work is kept; start it again after the apply"
        _GWA_RUNS+=("$(jq -nc --arg p "$b" --arg id "$c" --arg step "$d" --arg ag "$e" --arg sid "$rids" --arg m "$rmodels" --arg s "$stops" --arg t "$text" \
          '{product: $p, id: $id, step: $step, agent: $ag, sandbox: $sid, model: $m, stops_by: ($s | if . == "" then null else . end), text: $t}')")
      elif [ "$unk" = 1 ]; then
        _gwa_unread_add "$line" "its model is not known"
      fi
      continue
    fi
    _gwa_unread_add "$line" "its agent has no live record, so its model is not known"
  done < <(_gateway_run_rows)

  # 2. the box agents that no run names: listed by name, with the restart each needs
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    looked=$((looked + 1))
    name="$(jq -r '.name // ""' <<<"$row")"
    rt="$(jq -r '.agent // ""' <<<"$row")"
    [ "$rt" != codex ] || continue
    [ -n "$name" ] || { _gwa_unread_add "an agent of cel agent list" "its name cannot be read"; continue; }
    [ -z "$(jq -r '.sandbox // ""' <<<"$row")" ] || continue
    grep -qxF -- "$name" <<<"$matched" && continue
    # A claude agent with a live process is read from that process (where its requests really go); one with none keeps the
    # receipt's route, as before, since its process cannot say where it would send them.
    _GWA_LEFT=0 made="$(_gwa_made)"
    if [ "$rt" = claude ] && [ -n "$(jq -r '.pid // empty' <<<"$row")" ]; then _gwa_claude_row "$row" "$keep"; _gwa_accounted "$name" "$made"; continue; fi
    IFS=$'\x1f' read -r verdict sp < <(_gateway_box_verdict "$row" "$keep")
    ws="$(jq -r '.workspace // ""' <<<"$row")"; wsn="${ws##*/}"
    # served or not, an agent whose session has not answered was judged by its launch line, and that is said
    case "$rt" in omp|pi) [ "$verdict" = unknown ] || [ -n "$(_gateway_row_session "$row")" ] || by_line+="${by_line:+, }$name" ;; esac
    case "$verdict" in
      served|direct) _GWA_LEFT=1 ;;
      unknown) _gwa_unread_add "agent $name" "its model is not recorded" ;;
      refused)
        if _gateway_codex_spelling_p "$sp"; then
          words="$(_gwa_codex_restart "$row")"
          text="agent $name (workspace $wsn): $(_gwa_refused_words "$sp"); restart it after the apply${words:+: $words}"
        else
          # the model its line starts it on is respelled in the line when the launch would refuse it as it stands; a model that
          # was chosen in the session is put in the line, or the restart would take the choice back
          switched="$(_gateway_row_switched "$row")"
          if [ -n "$switched" ]; then named="$switched"; to="$(_gwa_launch_model "$named" "$rt")"; words="$(_gwa_restart_of "$row" "$to")"
          else
            IFS=$'\t' read -r _ named < <(_gateway_row_named "$row")
            to="$(_gwa_launch_model "$named" "$rt")"
            words="$(_gwa_restart_of "$row" "$([ "$to" = "$named" ] || printf '%s' "$to")")"
          fi
          text="agent $name (workspace $wsn): $(_gwa_refused_words "$sp"); restart it after the apply${words:+: $words}"
          if [ -n "$named" ] && [ -z "$to" ]; then text+="; that line starts it on $named again, which is refused, so give it --model with a pool's own id (<pool>/<id>)"; fi
        fi
        if ! _gateway_codex_spelling_p "$sp" && [ -z "$(_gwa_row_pool "$row")" ]; then text+="$_GWA_UNSETTLED"; fi
        _GWA_AGT+=("$(jq -nc --arg n "$name" --arg rt "$rt" --arg ws "$ws" --arg m "$sp" --arg r "$words" --arg t "$text" \
          '{name: $n, runtime: $rt, workspace: $ws, model: $m, restart: ($r | if . == "" then null else . end), text: $t}')")
        ;;
    esac
    _gwa_accounted "$name" "$made"
  done <<<"$box"
  if [ "$looked" != "$listed" ]; then
    _GWA_BLIND="cel agent list shows $listed and only $looked could be looked at"
    _gwa_unread_add "the box's agents" "$_GWA_BLIND"
  fi

  # 3. the sandbox agents that no run names
  while IFS=$'\x1f' read -r sid sag sws sst smodels; do
    [ -n "$sid" ] || continue
    grep -qxF -- "$sid" <<<"$matched_sbx" && continue
    IFS=$'\x1f' read -r verdict refused < <(_gwa_sandbox_verdict "$smodels" "$keep")
    case "$verdict" in
      served) ;;
      refused)
        text="sandbox $sid (agent $sag, workspace $sws): its Claude requests are refused from then on; its work is kept; start it again after the apply"
        _GWA_SBX+=("$(jq -nc --arg id "$sid" --arg ag "$sag" --arg ws "$sws" --arg st "$sst" --arg models "$smodels" --arg refused "$refused" --arg t "$text" \
          '{id: $id, agent: $ag, workspace: $ws, state: $st, models: ($models | split(",")), refused: $refused, text: $t}')")
        ;;
      *) _gwa_unread_add "sandbox $sid" "its model is not recorded or not known" ;;
    esac
  done <<<"$sbx"

  # 4. the OpenCode profiles that go through the gateway, one entry each (_gwa_opencode_profiles)
  _gwa_opencode_profiles

  # THE PROGRAMS THAT CEL DID NOT START (lib/gateway-callers.sh): the ones running now, which the owner confirms by name and folder,
  # and the Claude requests without a pool that the gateway's log shows them sending. What cannot be read is an unread line, as the
  # others are, and never a count of none.
  declare -F _gwc_report >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/gateway-callers.sh"
  local rep rl j_progs j_req j_cannot
  rep="$(_gwc_report "$keep" "" "$box")" \
    || rep='{"requests":null,"programs":[],"unread":[{"line":"the programs that call the gateway","why":"they cannot be read","text":"cannot tell about the programs that call the gateway: they cannot be read"}],"cannot_tell":null}'
  while IFS= read -r rl; do [ -n "$rl" ] && _GWA_UNREAD+=("$rl"); done < <(jq -c '.unread[]' <<<"$rep")
  j_progs="$(jq -c '.programs' <<<"$rep")"
  j_req="$(jq -c '.requests' <<<"$rep")"
  j_cannot="$(jq -c '.cannot_tell' <<<"$rep")"

  local j_runs j_sbx j_agt j_unr j_refusals sess projs dir
  j_refusals="$(_gwa_arr_json "${_GWA_REFUSALS[@]+"${_GWA_REFUSALS[@]}"}")"
  sess="$(_gwa_claude_sessions "$(jq -r '.pid // empty' <<<"$box")")"
  # his own file or session on a model name that cel cannot read: refused as an agent's is, since nothing can be said of it; and
  # his file on a pool that is not there, which cel reads well: no line can be given for it
  j_refusals="$(jq -nc --argjson r "$j_refusals" --argjson o "$ownr" --argjson s "$sess" '
    def why($models): ($models | map(select(test("^[^/]+/claude-") and (test("^[^/]+/claude-fable-5-dd-") | not)))) as $gone | ($models - $gone) as $odd
      | " asks for " + ([(if ($gone | length) > 0 then "\($gone | join(", ")), on a pool that this gateway does not have" else empty end),
          (if ($odd | length) > 0 then "\($odd | join(", ")), a model name that cel cannot read: it cannot tell whether the gateway serves it after the apply" else empty end)]
        | join(", and for ")) + ".";
    $r + (if (($o.strange // []) | length) > 0 then
        [{name: "your Claude Code settings file", text: "Your Claude Code settings file \($o.path)\(why($o.strange)) Put a model there that cel knows, \($o.pool // "<pool>")/<id>, and run this again."}] else [] end)
      + ([$s[] | select(.billing == "strange")] | unique_by(.folder, .model)
        | map({name: "your Claude Code in \(.folder)", text: "Your Claude Code in \(.folder)\(why([.model])) Choose another with /model there, or end it, and run this again."}))')"
  [ -z "$_GWA_BLIND" ] || j_refusals="$(jq -c --argjson b "$(_gwa_blind_row "$_GWA_BLIND")" '. + [$b]' <<<"$j_refusals")"
  projs="$({ while IFS= read -r n; do dir="$(registry_path "$n" 2>/dev/null)"; [ -z "$dir" ] || printf '%s\n' "$dir"; done < <(registry_names 2>/dev/null); } \
    | { mapfile -t dirs; [ "${#dirs[@]}" -eq 0 ] || claude_route_project_report "${dirs[@]}"; } | jq -sc .)"
  [ -n "$projs" ] || projs='[]'
  j_runs="$(_gwa_arr_json "${_GWA_RUNS[@]+"${_GWA_RUNS[@]}"}")"
  j_sbx="$(_gwa_arr_json "${_GWA_SBX[@]+"${_GWA_SBX[@]}"}")"
  j_agt="$(_gwa_arr_json "${_GWA_AGT[@]+"${_GWA_AGT[@]}"}")"
  j_unr="$(_gwa_arr_json "${_GWA_UNREAD[@]+"${_GWA_UNREAD[@]}"}")"
  _GWP_AFFECTED="$(jq -nc --argjson runs "$j_runs" --argjson sandboxes "$j_sbx" --argjson agents "$j_agt" --argjson unread "$j_unr" \
    --argjson programs "$j_progs" --argjson requests "$j_req" --argjson cannot "$j_cannot" \
    --argjson refusals "$j_refusals" --argjson owner "$ownr" --argjson sessions "$sess" --argjson projects "$projs" --arg line "$by_line" \
    --argjson looked "$looked" --arg blind "$_GWA_BLIND" \
    '{runs: $runs, sandboxes: $sandboxes, agents: $agents, unread: $unread, programs: $programs, requests: $requests, cannot_tell: $cannot,
      looked: {agents: $looked, text: (if $blind != "" then null else "Looked at \($looked) running agent\(if $looked == 1 then "" else "s" end), all that cel agent list shows." end)},
      by_line: (if $line == "" then null else "Judged by the launch line, since no answer of the session since the agent started can be read: \($line). A model chosen there since then is not seen." end),
      refusals: $refusals, owner_file: ($owner | del(.layer_after)), claude_sessions: $sessions, project_files: $projects}')"
  _GWP_AFFECTED="$(jq -c --argjson c "$(_gwa_claude_words)" '.claude = $c' <<<"$_GWP_AFFECTED")"
  # Errexit is off, so a step that failed above has not stopped anything: every entry made must be in the list, or it is no list.
  if ! jq -e --argjson n "$((${#_GWA_RUNS[@]} + ${#_GWA_SBX[@]} + ${#_GWA_AGT[@]} + ${#_GWA_UNREAD[@]}))" \
      --argjson r "${#_GWA_REFUSALS[@]}" \
      '(.runs + .sandboxes + .agents + .unread | length) == $n and (.refusals | length) >= $r and (.claude | type) == "array"' >/dev/null 2>&1 <<<"$_GWP_AFFECTED"; then
    _GWA_BLIND="the list could not be put together"
    _GWP_AFFECTED="$(jq -nc --argjson b "$(_gwa_blind_row "$_GWA_BLIND")" '{runs: [], sandboxes: [], agents: [], programs: [], requests: null, cannot_tell: null,
      unread: [{line: "the running agents", why: "the list could not be put together", text: "cannot tell about the running agents: the list could not be put together"}],
      looked: null, by_line: null, refusals: [$b], owner_file: null, claude_sessions: [], project_files: [], claude: []}')"
  fi
  # the sum leaves out each sandbox's state (an idle stop is not a change to the list the owner was shown) and each program's pid and
  # the requests' count (both change by the minute); a program is confirmed by its name and its folder, and of his own Claude Code
  # what asks for his word, by its key
  _GWP_CONFIRM="$(jq -Sc '{runs, sandboxes: [.sandboxes[] | del(.state)], unread, programs: ([.programs[] | {name, folder}] | sort),
      claude: ([.claude[] | select(.asks) | .key] | unique)}' <<<"$_GWP_AFFECTED" | sha256sum | cut -c1-16)"
  _GWP_NEEDS=false
  if jq -e '(.runs | length) + (.sandboxes | length) + (.unread | length) + (.programs | length) + ([.claude[] | select(.asks)] | length) > 0' \
    >/dev/null <<<"$_GWP_AFFECTED"; then _GWP_NEEDS=true; fi
  return 0
}

# THE BOX-LOGIN WORDS FOR A PROFILE WITH NO via: gateway, shared by the launch's refusal (lib/run.sh _run_box_login_refuse) and the apply
# list, so both say it the same way.
gateway_box_login_profile_why() { # <who> <profile>
  printf "%s would run claude on the box's own login: profile %s has no via: gateway" "$1" "$2"
}

# CLAUDE CODE IN THE LIST (b304, lib/claude-route.sh): a box agent's route is read from its process and its folder, and judged on
# where its requests go AFTER the apply. A work agent the box's own login or another pool would pay for is refused (_GWA_REFUSALS);
# a refused id or omp/ is cut off, and listed. One already on its own pool's id is untouched by the apply and not listed, through
# the door or straight to the gateway (cel gateway pools --check says which). A route that cannot be read is unread.
_gwa_claude_row() { # <box row> <the pools the plan keeps>
  local row="$1" keep="$2" name pid cwd ws wsn rd route model billing wp mapped dp settings verdict why restart text prof file named to dplan prov both noprof
  name="$(jq -r '.name // ""' <<<"$row")"
  pid="$(jq -r '.pid // empty' <<<"$row")"; cwd="$(jq -r '.cwd // ""' <<<"$row")"
  ws="$(jq -r '.workspace // ""' <<<"$row")"; wsn="${ws##*/}"
  [ -z "$ws" ] || wsn="$(ws_name "$ws" 2>/dev/null || printf '%s' "$wsn")"
  settings="$(gateway_pool_settings_json)"
  mapped="$(jq -r --arg w "$wsn" '.workspace_pools[$w] // empty' <<<"$settings")"
  dp="$(jq -r '.default_pool // empty' <<<"$settings")"
  wp="$(_gateway_pool_of true "$mapped" "$dp")"
  rd='{"route":"unknown","model":null,"blocked_by":"its process is not known"}'
  [ -z "$pid" ] || rd="$(claude_route_of_pid "$pid" "$cwd")"
  route="$(jq -r .route <<<"$rd")"; model="$(jq -r '.model // empty' <<<"$rd")"; prov="$(jq -r '.provider // empty' <<<"$rd")"
  [ -n "$wp" ] || wp="$(_gwa_row_pool "$row")"
  billing="$(claude_route_billing "$route" "$model" "$wp")"
  verdict="$(claude_route_judge "$route" "$billing" "$wp")"
  # NO POOL IS SETTLED FOR IT: a name without a pool is refused after the apply whatever pool it gets; who would pay for any other is
  # not known until it has one, and that is said, never passed over.
  if [ "$verdict" = none ]; then
    case "$billing" in
      omp|bare|gone) verdict=cut ;;
      *) _gwa_unread_add "agent $name" "no pool is settled for its workspace (no default pool), so who would pay for it is not known"; return 0 ;;
    esac
  fi
  # An agent that is refused or cut now may take its model from the owner's file. With the new lines of that file it would work
  # again, on his pool: that is another account paying for its work, so it is refused here.
  local later=""
  if [ "$route" = gateway ] && [ -n "${_GWA_OWNER_AFTER:-}" ] && [ "$verdict" != refuse ]; then
    local _CLAUDE_ROUTE_OWNER_LAYER="$_GWA_OWNER_AFTER" rd2 b2 v2
    rd2="$(claude_route_of_pid "$pid" "$cwd")"
    b2="$(claude_route_billing "$(jq -r .route <<<"$rd2")" "$(jq -r '.model // empty' <<<"$rd2")" "$wp")"
    v2="$(claude_route_judge "$(jq -r .route <<<"$rd2")" "$b2" "$wp")"
    if [ "$v2" = refuse ]; then
      verdict=refuse billing="$b2" later=" once your settings file has its new lines" model="$(jq -r '.model // empty' <<<"$rd2")"
    elif [ -z "$v2" ]; then verdict=""; fi # the second judge failed: nothing can be said of it (_gwa_accounted)
    _CLAUDE_ROUTE_OWNER_LAYER=""
  fi
  # the restart line is the receipt path's: the model its line starts it on is respelled when the launch would refuse it as it stands
  IFS=$'\t' read -r _ named < <(_gateway_row_named "$row")
  to="$(_gwa_launch_model "$named" claude)"
  restart="$(_gwa_restart_of "$row" "$([ "$to" = "$named" ] || printf '%s' "$to")")"
  dplan=""
  if [ -n "$named" ] && [ -z "$to" ]; then dplan="; that line starts it on $named again, which is refused, so give it --model with a pool's own id (<pool>/<id>)"; fi
  case "$verdict" in
    refuse)
      declare -F profile_get >/dev/null 2>&1 || { . "${BASH_SOURCE[0]%/*}/workspace.sh"; . "${BASH_SOURCE[0]%/*}/profiles.sh"; }
      prof="$(jq -r '(.relaunch // []) as $a | ($a | index("--profile")) as $i | if $i == null then "" else ($a[$i + 1] // "") end' <<<"$row")"
      # The receipt may say the gateway while the process, read whole, says the box's own login: the process wins, the apply refuses,
      # and the row says both.
      both=""
      if [ "$billing" = box-login ] && [ -n "$(jq -r '.gateway_model // empty' <<<"$row")" ]; then
        both=" Its receipt says it was sent to the gateway, but its process says the box's own login, which is the one paid for."
      fi
      if [ "$billing" = box-login ] && [ -n "$prof" ] && [ -n "$ws" ] && [ "$(profile_get "$ws" "$prof" via 2>/dev/null)" != gateway ]; then
        declare -F _run_profile_file >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/run.sh"
        file="$ws/$(_run_profile_file "$ws" "$prof")"
        text="$(gateway_box_login_profile_why "$name" "$prof") (workspace $wsn). Fix: add \`via: gateway\` to profile $prof in $file, then restart it and run this again.$both"
        _GWA_REFUSALS+=("$(jq -nc --arg n "$name" --arg t "$text" --arg w "$wsn" --arg p "$prof" --arg f "$file" \
          '{name: $n, text: $t, workspace: $w, profile: $p, file: $f}')")
        return 0
      fi
      case "$billing" in
        box-login) why="would be paid for by its own login" ;;
        elsewhere) why="would be paid for by an address that is neither the gateway nor its door"
          [ -z "$prov" ] || why="would be paid for by another provider ($prov)" ;;
        pool:*) why="would be paid for by pool ${billing#pool:}$later, and its workspace bills $wp" ;;
      esac
      noprof=""; [ "$billing" = box-login ] && [ -z "$prof" ] && noprof="; its launch names no profile"
      text="$name $why (workspace $wsn$noprof). Fix: restart it on a profile with via: gateway, so its requests go through the door, then run this again.$both"
      [ "$billing" != strange ] \
        || text="$name asks for $model$later, a model name that cel cannot read: it cannot tell who would pay for it (workspace $wsn). Fix: restart it with --model $wp/<id>, then run this again."
      _GWA_REFUSALS+=("$(jq -nc --arg n "$name" --arg t "$text" '{name: $n, text: $t}')") ;;
    cut)
      text="$name (workspace $wsn): its Claude requests are refused from then on; restart it after the apply${restart:+: $restart}$dplan"
      [ -n "$wp" ] || text+="$_GWA_UNSETTLED"
      _GWA_AGT+=("$(jq -nc --arg n "$name" --arg ws "$ws" --arg m "$model" --arg r "$restart" --arg t "$text" \
        '{name: $n, runtime: "claude", workspace: $ws, model: $m, restart: ($r | if . == "" then null else . end), text: $t}')") ;;
    unknown)
      _gwa_unread_add "agent $name" "its route is not known ($(jq -r '.blocked_by // "unread"' <<<"$rd"))" ;;
    served) _GWA_LEFT=1 ;;
  esac
}

# THE OWNER'S OWN CLAUDE CODE SESSIONS, the ones cel did not start: each live claude process outside cel's receipts, by its folder
# and its route. A claude that an agent of cel's or another claude started is its parent's, not a session of his. It refuses
# nothing; the apply's list names it. Only the folder and the route go into the sum.
_gwa_claude_sessions() { # <box pids, one a line> -> a JSON array
  local d pid folder rd route model billing peer comm stat up out='[]' root="${CEL_PROC_DIR:-/proc}"
  for d in "$root"/[0-9]*; do
    comm=""; { IFS= read -r comm <"$d/comm"; } 2>/dev/null || true
    [ "$comm" = claude ] || continue
    pid="${d##*/}"
    grep -qxF -- "$pid" <<<"$1" && continue
    up="$pid"
    while :; do
      stat=""; { IFS= read -r stat <"$root/$up/stat"; } 2>/dev/null || break
      stat="${stat##*) }"; read -r _ up _ <<<"$stat"
      [ "${up:-0}" -gt 1 ] 2>/dev/null || break
      grep -qxF -- "$up" <<<"$1" && continue 2
      comm=""; { IFS= read -r comm <"$root/$up/comm"; } 2>/dev/null || true
      [ "$comm" != claude ] || continue 2
    done
    folder="$(readlink "$d/cwd" 2>/dev/null || true)"
    rd="$(claude_route_of_pid "$pid" "$folder")"
    route="$(jq -r .route <<<"$rd")"; model="$(jq -r '.model // ""' <<<"$rd")"
    billing="$(claude_route_billing "$route" "$model" "")"
    peer="$(claude_route_peer "$pid")"
    out="$(jq -c --arg f "$folder" --arg r "$route" --arg m "$model" --arg b "$billing" --arg p "$peer" \
      '. + [{folder: $f, route: $r, model: ($m | if . == "" then null else . end), billing: $b, peer: $p}]' <<<"$out")"
  done
  printf '%s' "$out"
}

# THE WORDS ON THE OWNER'S OWN CLAUDE CODE, from _GWP_AFFECTED: his settings file, his running sessions, the project files. The
# terminal, a re-apply that waits and the Accounts screen show these same entries, so he is asked for nothing he has not seen:
#   text   the line; block: lines of a file to show as they are, or null
#   asks   whether it needs his word: his file has lines to change, cannot be read or cannot be named a pool; a session of his that
#          would be refused, or whose route is not known. What the apply does not touch is said, and asks nothing.
#   key    what the sum of the list holds of it; it does not change by the minute, or with a second session in a folder
_gwa_claude_words() {
  local before="" after=""
  if [ "$(jq -r '.owner_file.wants // empty' <<<"$_GWP_AFFECTED")" = lines ]; then
    # Only the lines that change (claude_route_changed): he copies the second block into his file, and one that also held the
    # token, the key or the helper as dots would put the dots over the secret.
    declare -F claude_route_changed >/dev/null || . "${BASH_SOURCE[0]%/*}/claude-route.sh"
    before="$(claude_route_changed "$(jq -c .owner_file <<<"$_GWP_AFFECTED")" before)"
    after="$(claude_route_changed "$(jq -c .owner_file <<<"$_GWP_AFFECTED")" after)"
  fi
  jq -c --arg before "$before" --arg after "$after" --argjson lines "$_CLAUDE_ROUTE_ALIAS_LINES" '
    # nothing of his changes and only alias lines are added: the aliases he has no line for, by name
    def missing: .owner_file.before as $has | [$lines | to_entries[] | select($has[.value] == null) | .key]
      | if length == 1 then "no line for the alias \(.[0]): it is" else "no lines for the aliases \(.[:-1] | join(", ")) and \(.[-1]): they are" end;
    missing as $missing |
    def said($text): {text: $text, block: null, asks: false, key: null};
    def asked($text; $key): {text: $text, block: null, asks: true, key: $key};
    (.owner_file | ("Your Claude Code settings file " + (.path // "")) as $file
      | if .state == "absent" then empty
        elif .state != "ok" then asked("\($file) cannot be read, so cel cannot tell where your own Claude Code goes."; "file:unreadable")
        elif .wants == "strange" then empty # said by the refusal
        elif .wants == "pool" then asked("\($file) sends to the gateway, and no default pool is set (gateway.default_pool), so cel cannot name its lines: your own Claude Code is refused from then on."; "file:no pool")
        elif .wants == "lines" then
          (asked("\($file) sends to the gateway, which refuses these models of it from then on:"; "file:\([.path, .before, .after, .top_model, .top_after] | tojson)")
            | if $before == "{}" then .text = "\($file) sends to the gateway and has \($missing) refused from then on." else .block = $before end),
          (said("Give it these lines after the apply, on pool \(.pool), and leave every other line, the token and the key too, as it is:") | .block = $after),
          said("An open session on the alias opus (/model opus, before the apply) takes these lines by itself at its next message. In one on a full name, choose the model once after the apply with /model \(.pool)/<id>, or start a new one. /model also writes that choice into this file as your default.")
        elif .route == "door" or .route == "gateway" then said("\($file) has its lines already: the apply changes nothing for it.")
        elif .route == "own" then said("\($file) names no address, so your shell or your own Claude login decides where it goes. The apply does not touch it: leave it as it is.")
        else said("\($file) sends to " + (if .provider then "another provider (\(.provider))" else "another address" end)
          + ", which the apply does not touch: leave it as it is.") end),
    (.claude_sessions[] | select(.billing != "strange") | (.billing | IN("omp", "bare", "gone")) as $cut | (.route == "unknown" or .billing == "unknown") as $dark
      | ("Your Claude Code in \(.folder) goes to " + ({door: "the door of the gateway", gateway: "the gateway",
            own: "Anthropic on its own login", elsewhere: "another address"}[.route] // "a place cel cannot read")
          + (if $cut then "; refused from then on" elif (.billing | startswith("pool:")) then "; bills " + (.billing | ltrimstr("pool:")) else "" end)
          + (if (.peer == "door" or .peer == "gateway" or .peer == "elsewhere") and .peer != .route
             then "; its open connection goes to " + ({door: "the door", gateway: "the gateway"}[.peer] // "another address") else "" end) + ".") as $text
      | if $cut or $dark then asked($text; "session:\(.folder):\(.route)") else said($text) end),
    (.project_files[] | said("Project file \(.path) sets \(.keys | join(", "))"
      + (if .address then " (address \(.address))" else "" end) + (if .model then " (model \(.model))" else "" end) + "."))' <<<"$_GWP_AFFECTED" | jq -sc .
}
_gwa_say_claude() {
  local t
  while IFS= read -r t; do _gwp_say "$t"; done < <(jq -r '.claude[] | .text, ((.block // empty) | split("\n")[] | "  " + .)' <<<"$_GWP_AFFECTED")
}

# The list in words, one line each - runs, sandbox agents, programs cel did not start, sources that cannot be read, then box agents -
# under a heading; then what the requests show and what cannot be told, once, with no heading.
_gwa_say_list() { # <heading>
  local t
  if [ "$(jq '[.runs, .sandboxes, .programs, .unread, .agents] | map(length) | add' <<<"$_GWP_AFFECTED")" -gt 0 ]; then
    _gwp_say "$1"
    while IFS= read -r t; do _gwp_say "  $t"; done < <(jq -r '(.runs + .sandboxes + .programs + .unread + .agents)[].text' <<<"$_GWP_AFFECTED")
  fi
  while IFS= read -r t; do _gwp_say "$t"; done < <(jq -r '(.looked.text // empty), (.requests.text // empty), (.cannot_tell // empty), (.by_line // empty)' <<<"$_GWP_AFFECTED")
}

# The box agents that need a restart, by name with the restart each needs - before the apply and after it.
_gwa_say_restarts() { # <heading>
  local t
  [ "$(jq '.agents | length' <<<"$_GWP_AFFECTED")" -gt 0 ] || return 0
  _gwp_say "$1"
  while IFS= read -r t; do _gwp_say "  $t"; done < <(jq -r '.agents[].text' <<<"$_GWP_AFFECTED")
}

# The one question, asked on a terminal: plain, and the default is no. Only a yes goes on.
_gwa_ask() {
  local ans=""
  printf 'Apply the pools anyway? [y/N] ' >&2
  IFS= read -r ans || ans=""
  case "$ans" in y|Y|yes|Yes|YES) return 0 ;; esac
  return 1
}

# Nothing is applied: the list has something the owner must confirm and was not confirmed.
_gwa_refuse_unconfirmed() {
  _gwp_err "nothing applied: read the list above - if it is right, run cel gateway pools --apply --confirm $_GWP_CONFIRM${_GWP_DESPITE:+ --despite-hold $_GWP_DESPITE}"
  return 1
}

# Nothing is applied: the list is not the one the owner was shown (it changed, or --confirm does not match it). The list as
# it stands is shown, with the sum to confirm.
_gwa_refuse_changed() {
  _GWP_LIST_CHANGED=true
  _gwa_say_list "The list has changed since it was shown. This is what the apply would stop serving now:"
  _gwa_say_claude
  _gwp_err "nothing applied: the list changed, or --confirm does not match it - read the list above, then cel gateway pools --apply --confirm $_GWP_CONFIRM${_GWP_DESPITE:+ --despite-hold $_GWP_DESPITE}"
  return 1
}
# The apply itself. Refused - nothing patched, nothing written - while the check
# has a fault or a claude account is in no pool: an unprefixed account would
# serve whatever an agent asks for. A PATCH that fails leaves pools-applied.json
# unwritten, so the gateway keeps serving unprefixed ids and every launch is
# unchanged. rc 0 when applied, or when a dry run is valid.
#
# A DRY RUN THAT CANNOT BE APPLIED YET SHOWS ITS LIST ALL THE SAME (b326): the reasons first, then what the apply would stop with the
# pools as they are saved now. It ends with 1 and gives no sum, so nobody takes it for a go.
_gateway_pools_apply_run() { # <1 for a dry run, 0 to apply>
  local dry="$1" js plan unpooled line row file id pool body mk f tmp rc=0 prev applying notnow=""
  js="$(gateway_pools_json)" || { _gwp_err "$(cel_config_file) is unreadable - nothing applied"; return 1; }
  _GWP_FAULTS="$(jq -c .faults <<<"$js")"
  _GWP_WARNINGS="$(jq -c .warnings <<<"$js")"
  if [ "$(jq -r .set <<<"$js")" != true ]; then
    _gwp_err "no gateway.pools in $(cel_config_file) - nothing to apply (cel gateway pools --check)"; return 1
  fi
  if [ "$dry" = 1 ]; then
    notnow="$(jq -r '[.faults[].line, .unbilled[].line] | unique[]' <<<"$js")"
  elif [ "$(jq -r .ok <<<"$js")" != true ]; then
    if [ "$(jq -c '.faults - .unpooled | length' <<<"$js")" -gt 0 ]; then
      if [ "$_GWP_JSON" != 1 ]; then
        while IFS= read -r line; do c_err "$line"; done < <(jq -r '.faults[].line' <<<"$js")
      fi
      _gwp_err "gateway.pools has a fault - nothing applied (cel gateway pools --check)"
    else
      _gwp_err "nothing applied: $(jq -r '[.unpooled[].line] | join("; ")' <<<"$js")"
    fi
    return 1
  fi
  # A profile in use on claude with no via: gateway stops the apply: once the
  # pools apply, its launches would be refused, so none of the pools change.
  if [ "$dry" != 1 ] && [ "$(jq '.unbilled | length' <<<"$js")" -gt 0 ]; then
    if [ "$_GWP_JSON" != 1 ]; then
      while IFS= read -r line; do c_err "$line"; done < <(jq -r '.unbilled[].line' <<<"$js")
    fi
    line="cel gateway pools --check names it"   # said above; the dashboard shows only this one line, so it names the profile
    [ "$_GWP_JSON" != 1 ] || line="$(jq -r '[.unbilled[].line] | join("; ")' <<<"$js")"
    _gwp_err "a profile in use runs claude on the box's own login - nothing applied: $line"
    return 1
  fi
  plan="$(_gateway_pools_plan "$js")" || return 1
  [ "$(jq length <<<"$plan")" -gt 0 ] || { _gwp_err "no claude account in the vault - nothing to apply"; return 1; }
  unpooled="$(jq -r '[.[] | select(.pool == null) | .id] | join(", ")' <<<"$plan")"
  if [ -n "$unpooled" ]; then
    line="claude account(s) $unpooled in no pool - an unprefixed account would serve whatever an agent asks for; name each in gateway.pools"
    [ "$dry" = 1 ] || { _gwp_err "$line - nothing applied"; return 1; }
    notnow+="${notnow:+$'\n'}$line"
  fi
  if [ -n "$notnow" ]; then
    if [ "$(jq '[.[] | select(.pool != null)] | length' <<<"$plan")" = 0 ]; then
      _gwp_err "this cannot be applied now, and there is no list, since no account is in a pool: $(paste -sd';' <<<"$notnow" | sed 's/;/; /g')"; return 1
    fi
    _gwp_err "THIS CANNOT BE APPLIED NOW, because: $(paste -sd$'\x1f' <<<"$notnow" | sed $'s/\x1f/; /g')"
    _gwp_say "What follows is what an apply would stop with the pools as they are saved now. It is no go: mend the above, then look again."
  fi
  _gwp_say "$(jq -r '.[] | "  claude \(.id): prefix \(if .prefix == "" then "-" else .prefix end) -> \(.pool // "in no pool")\(if .prefix == .pool then " (already)" else "" end)"' <<<"$plan")"
  _gateway_affected_compute "$plan"
  # the window, said before the list: the lead's ruling (b309 a1). The same sentence is in the JSON (affected.window) that the
  # dashboard's dialog reads.
  _GWA_WINDOW="$(_gateway_window_sentence)"
  _GWP_AFFECTED="$(jq -c --arg w "$_GWA_WINDOW" '.window = $w' <<<"$_GWP_AFFECTED")"
  _gwp_say "$_GWA_WINDOW"
  _gwa_say_list "The apply would stop serving these - each is named, with what happens to it:"
  _gwa_say_claude
  # why it cannot be applied now is the first refusal of the list too, so the Accounts page shows it with the list; and there is no sum
  if [ -n "$notnow" ]; then
    _GWP_CONFIRM="" _GWP_NEEDS=false
    [ "$_GWP_JSON" != 1 ] || _GWP_AFFECTED="$(jq -c --arg w "$notnow" '.refusals = [{name: "not now", text: ("This cannot be applied now, because: " + ($w | gsub("\n"; "; ")))}] + .refusals' <<<"$_GWP_AFFECTED")"
  fi
  if [ "$(jq '.refusals | length' <<<"$_GWP_AFFECTED")" -gt 0 ]; then
    [ "$(jq '[.refusals[] | select(.name != "the running agents")] | length' <<<"$_GWP_AFFECTED")" = 0 ] \
      || _gwp_say "Refused: a Claude Code agent of a workspace that bills a pool would be paid for by another account, or by the box's own login:"
    while IFS= read -r t; do _gwp_say "  $t"; done < <(jq -r '.refusals[].text' <<<"$_GWP_AFFECTED")
    # a dry run that could not look at every agent is no answer either, so it does not end with 0
    if [ "$dry" != 1 ] || [ -n "$_GWA_BLIND" ]; then
      _gwp_err "nothing applied: $(jq -r '[.refusals[].text] | join(" ")' <<<"$_GWP_AFFECTED")"
      return 1
    fi
  fi
  if [ "$dry" = 1 ]; then
    _gwp_say "  then: write $(gateway_pools_applied_file), rewrite $(gateway_config_file) with force-model-prefix: true (an unprefixed claude id is refused), forget the kept model catalog"
    _gwp_say "  dry run: nothing was changed"
    [ -z "$notnow" ] || return 1
    return 0
  fi
  # THE OWNER'S WORD ON THE LIST: --confirm must name the list shown, by its sum, whatever the list holds. A list with a run,
  # a sandbox agent or a source that cannot be read is asked about on a terminal, and refused everywhere else.
  if [ -n "$_GWP_GIVEN" ] && [ "$_GWP_GIVEN" != "$_GWP_CONFIRM" ]; then _gwa_refuse_changed; return 1; fi
  if [ "$_GWP_NEEDS" = true ] && [ -z "$_GWP_GIVEN" ]; then
    if [ "$_GWP_JSON" != 1 ] && [ -t 0 ]; then
      _gwa_ask || { _gwp_err "nothing applied: you did not confirm the list above"; return 1; }
    else
      _gwa_refuse_unconfirmed; return 1
    fi
  fi
  gateway_ready || { _gwp_err "the gateway is not answering on $(gateway_url) - nothing applied (cel gateway status)"; return 1; }
  mk="$(_gateway_mgmt_key)"
  [ -n "$mk" ] || { _gwp_err "no management key - cel gateway install"; return 1; }
  # THE FIRST PREFIXES: a re-apply keeps the prefix_before each account's record already holds (the prefix it had before the
  # pools, not the pool it was moved from), so an undo gives every account back its first one. An unreadable record is refused
  # here, before any switch or PATCH: a re-apply cannot keep what it cannot read.
  # A SECOND APPLY (from a cut one, or over an applied one that was cut) keeps the first prefixes: the cut record holds them for every
  # account it names, and the applied record for an account only it holds. An unreadable one refuses here, before anything is changed.
  prev="$(_gateway_pools_first_rows "$(gateway_pools_applying_file)" "$(gateway_pools_applied_file)")" \
    || { _gwp_err "the record of an apply cannot be read ($(gateway_pools_applying_file) or $(gateway_pools_applied_file)) - nothing applied (docs/gateway.md, Undoing the pools)"; return 1; }
  if [ "$_GWP_CUT" = 1 ]; then
    _gwp_say "this finishes an apply that was cut off (pools-applying.json): each account keeps the prefix it had before the first apply"
  fi
  # THE STATE THIS RUN BEGINS FROM, which a failure puts back: the record of a cut apply as it stands, and the switch, which is on
  # whenever accounts may already have moved (the pools are applied, or an apply was cut off).
  _GWP_EARLIER="" _GWP_WANT=false
  if [ -f "$(gateway_pools_applying_file)" ]; then
    _GWP_EARLIER="$(cat "$(gateway_pools_applying_file)")" && [ -n "$_GWP_EARLIER" ] \
      || { _gwp_err "$(gateway_pools_applying_file) cannot be read - nothing applied"; return 1; }
  fi
  if [ -n "$_GWP_EARLIER" ] || gateway_pools_applied; then _GWP_WANT=true; fi
  # THE LIST, WORKED OUT AGAIN RIGHT BEFORE THE FIRST SWITCH: nothing is changed past a run, a sandbox agent or a source that has
  # come or gone since the owner was shown it. A box agent alone never changes the sum.
  local shown="$_GWP_CONFIRM"
  _gateway_affected_compute "$plan"
  # a refusal that was not there at the first look is no matter of the sum: it refuses, in its own words
  if [ "$(jq '.refusals | length' <<<"$_GWP_AFFECTED")" != 0 ]; then
    _gwp_err "nothing applied: $(jq -r '[.refusals[].text] | join(" ")' <<<"$_GWP_AFFECTED")"; return 1
  fi
  if [ "$_GWP_CONFIRM" != "$shown" ]; then _gwa_refuse_changed; return 1; fi
  f="$(gateway_pools_applied_file)"; applying="$(gateway_pools_applying_file)"
  # THE RECORD FIRST: written as the apply begins, before the door, the switch and any PATCH, so a cut apply leaves a record the
  # undo reads (its prefix_before is what a PATCH below replaces). The last step renames it to the applied record.
  _gwp_write_record "$applying" "$plan" "$prev" || { _gwp_err "could not write $applying - nothing applied"; return 1; }
  _GWP_DONE=()
  # THE DOOR before the accounts move: it is the step most likely to fail, and a door that does not answer changes nothing. No
  # client uses the door until the record is final (gateway_client_url), so bringing it up first is safe.
  if ! _gateway_door_bring_up; then
    _gwp_record_back || true
    _gwp_err "nothing applied: the gateway door does not answer$(_gwp_still_cut)"; return 1
  fi
  # THE SWITCH on the running gateway, before any PATCH. One that failed may still have been carried out, and with the switch on and
  # no account moved every plain name is refused: it is set back, and this run's record goes only once that is certain.
  if ! _gateway_force_prefix_set true; then
    local why="$_GFP_WHY"
    local late=0; ! _gwp_no_answer "$_GFP_PUT" || late=1
    if ! _gwp_switch_back; then
      _gwp_err "the apply did not go through: $why. The switch may be on, and then plain claude names are refused - cel gateway pools --undo sets it back"
    elif [ "$late" = 1 ] && [ "$_GWP_WANT" != true ]; then
      _gwp_err "the apply did not go through: $why. The switch was false again when cel looked, and no account was moved. $(_gwp_late_words)"
    else
      _gwp_record_back || true
      _gwp_err "nothing applied: $why$(_gwp_still_cut)"
    fi
    return 1
  fi
  # THE PATCHES, all sent at once: the time in which old omp/ names can reach an account not yet moved is the time from the first to
  # the last of them, so it is that of the slowest and not their sum (on a loaded box four in a row took 18 seconds, measured
  # 2026-12-29). Each has ten seconds; one that fails or runs out of them puts everything back, so the window has an end.
  local -a pf=() pi=() pp=() pr=() pb=()
  local f_ i_ p_ r_ b_
  while IFS=$'\x1f' read -r f_ i_ p_ r_ b_; do
    pf+=("$f_"); pi+=("$i_"); pp+=("$p_"); pr+=("$r_"); pb+=("$b_")
  done < <(jq -r '.[] | select(.prefix != .pool) | [.file, .id, .pool, .prefix, ({name: .file, prefix: .pool} | tojson)] | join("\u001f")' <<<"$plan")
  local k t0 t1 url prc
  local -a pids=()
  url="$(gateway_url)/v0/management/auth-files/fields"
  t0="$(date +%s)"
  for ((k = 0; k < ${#pf[@]}; k++)); do
    # curl_direct (lib/common.sh): the management key never goes to a proxy
    { printf 'Authorization: Bearer %s\n' "$mk" \
        | curl_direct -sf -m 10 -X PATCH -H @- -H 'Content-Type: application/json' -d "${pb[k]}" "$url"; } >/dev/null 2>&1 &
    pids+=("$!")
  done
  for ((k = 0; k < ${#pf[@]}; k++)); do
    prc=0; wait "${pids[k]}" || prc=$?
    # Never sent (7): not moved. Anything else that failed may have been carried out, a timeout above all, which the gateway may
    # still carry out after we stopped waiting, so it is put back as well.
    [ "$prc" = 7 ] || _GWP_DONE+=("${pf[k]}"$'\x1f'"${pi[k]}"$'\x1f'"${pr[k]}"$'\x1f'"$prc")
    if [ "$prc" = 0 ]; then
      _GWP_CHANGED+=("claude ${pi[k]}: prefix ${pr[k]:--} -> ${pp[k]}")
      _gwp_ok "claude ${pi[k]}: prefix '${pp[k]}'"
    else
      _gwp_err "claude ${pi[k]}: management PATCH failed ($(_gateway_patch_why "$prc"))"; rc=1   # the others are out: each is waited for
    fi
  done
  t1="$(date +%s)"
  # the time from the first account moved to the last, measured against the window the owner was told
  if [ "$rc" = 0 ] && [ "$(( t1 - t0 ))" -gt "$_GATEWAY_WINDOW_SECONDS" ]; then
    _gwp_warn "the accounts took $(( t1 - t0 )) seconds to move, longer than the $_GATEWAY_WINDOW_SECONDS seconds the owner was told"
  fi
  if [ "$rc" != 0 ]; then
    _gwp_rollback "a PATCH failed"; return 1
  fi
  mv -f "$applying" "$f" && chmod 600 "$f" \
    || { _gwp_rollback "the record could not be finished"; return 1; }
  # The file, in the gateway's layout, with the value the switch already set: the file is never the step that changed it.
  _gateway_config_write || { _gwp_err "could not rewrite $(gateway_config_file) - cel gateway refresh"; return 1; }
  # Every bare claude id becomes pool ids: a changed catalog, not a loss.
  gateway_catalog_forget
  _gateway_door_refresh_writers
  _gwp_stamp_first "$f"
  # THE LOOK: the apply is said done only when the gateway lists what the pools mean.
  if _gateway_served_look applied "$plan"; then
    _gwp_ok "pools applied: the gateway serves claude ids only under their pools (<pool>/<id>); launches name <pool>/<id> from now on (cel gateway refresh re-registers the pi and OMP models)"
    _gwa_say_restarts "Restart these now: each is refused until it restarts on its pool:"
    return 0
  fi
  _gwp_err "pools NOT confirmed: the gateway still serves $_GLOOK_WHY - restart it ($(_gateway_restart_cmd)) and read the names with cel gateway pools --check"
  return 1
}

# THE FIRST PREFIXES OF THE ACCOUNTS IN THE RECORDS GIVEN, in order (the first file's row wins for an account two of them hold): one
# accounts array, {id, pool, pools, prefix_before} a row. `pools` is every pool that any record put the account in: a run that was cut
# off may have left it on an earlier one. Only the files that are there are read. rc 1 when one of them cannot be read.
_gateway_pools_first_rows() { # <record file>...
  local f
  local -a there=()
  for f in "$@"; do [ -f "$f" ] && there+=("$f"); done
  [ "${#there[@]}" -gt 0 ] || { printf '[]'; return 0; }
  for f in "${there[@]}"; do
    jq -e '(.accounts | type == "array") and all(.accounts[]; (.id | type == "string") and (.pool | type == "string") and (.prefix_before | type == "string"))' "$f" >/dev/null 2>&1 || return 1
  done
  jq -sc '[.[].accounts[]] | group_by(.id) | map({id: .[0].id, pool: .[0].pool, prefix_before: .[0].prefix_before,
    pools: ([.[] | .pool, (.pools // [])[]] | unique)})' "${there[@]}"
}

# THE FIRST APPLY'S TIME, in the applied record, once pi's and omp's model files are rewritten: an agent that starts before that still
# takes the key and the address of before, however late in the apply. (A process's start is read a second early, _gateway_row_started,
# so one from the same second counts as from before.) A record that has the time keeps it; a file that was not rewritten, or a write
# that fails, leaves it unset, and then every Codex agent counts as one from before, which is the safe side.
_gwp_stamp_first() { # <applied record>
  local tmp
  [ "${_GDR_ALL:-0}" = 1 ] && jq -e '.first_applied_at == null' "$1" >/dev/null 2>&1 || return 0
  tmp="$(mktemp "$1.XXXXXX")" || return 0
  if ! jq --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.first_applied_at = $at' "$1" >"$tmp" \
     || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$1"; then rm -f "$tmp"; fi
  return 0
}

# THE RECORD, written atomically (0600): the applied account rows, each with the prefix it had before the pools (a re-apply keeps
# the first one: $prev), and the pools by name. Args: <file> <plan json> <prev accounts json>.
_gwp_write_record() {
  local tmp at first
  at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  # the first apply's time is kept through a re-apply (first_applied_at): an agent started after it holds the key the apply gave it. The
  # first apply has none yet: it is stamped once the model files are rewritten (_gwp_stamp_first)
  first="$(jq -r '.first_applied_at // ""' "$(gateway_pools_applied_file)" 2>/dev/null)" || first=""
  tmp="$(mktemp "$1.XXXXXX")" || return 1
  if ! jq -n --argjson plan "$2" --argjson prev "$3" --arg at "$at" --arg first "$first" \
      '{applied_at: $at, first_applied_at: (if $first == "" then null else $first end),
        pools: ($plan | group_by(.pool) | map({key: .[0].pool, value: map(.id)}) | from_entries),
        accounts: ([$plan[] | . as $p | ([$prev[] | select(.id == $p.id)][0]) as $o
          | {id: $p.id, pool: $p.pool, pools: ([$p.pool] + ($o.pools // []) | unique), prefix_before: (if $o == null then $p.prefix else $o.prefix_before end)}]
          # an account the cut or applied record holds and this plan does not keeps its first prefix too
          + [$prev[] | . as $o | select(any($plan[]; .id == $o.id) | not) | {id: $o.id, pool: $o.pool, pools: $o.pools, prefix_before: $o.prefix_before}])}' >"$tmp" \
     || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$1"; then
    rm -f "$tmp"; return 1
  fi
}

# THE RECORD AS THIS RUN FOUND IT: a run removes only the record it made. One that a cut apply left holds the first prefix of
# every account, the only way back there is, so it is put back as it was (its time too: core is not told of the same cut twice).
_gwp_record_back() {
  local f tmp; f="$(gateway_pools_applying_file)"
  [ -n "$_GWP_EARLIER" ] || { rm -f "$f"; return 0; }
  # when it cannot be written, this run's own record stays, which holds the same first prefixes
  tmp="$(mktemp "$f.XXXXXX")" || return 1
  printf '%s\n' "$_GWP_EARLIER" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
}
_gwp_still_cut() { [ -z "$_GWP_EARLIER" ] || printf ' - the apply stays cut off, as it was before this run, %s' "$_GATEWAY_CUT_WAYS"; }

# A REQUEST THAT GOT NO ANSWER (curl's code: not 0, not 7 never sent, not 22 refused) may still be carried out after everything was put
# back, however long that took (measured: a PUT and a PATCH held for 12 s, after curl's 10). No look can rule that out, so the record
# stays as the way back, and the owner is told to run the undo.
_gwp_no_answer() { case "$1" in 0|7|22) return 1 ;; esac; }
_gwp_late_words() {
  printf 'A request got no answer and may still be carried out: '
  # over pools that are applied the undo would take those away too, so there the apply is run again
  if gateway_pools_applied; then printf 'run cel gateway pools --apply again once the gateway answers, which settles it'
  else printf 'run cel gateway pools --undo once the gateway answers, which is safe also when nothing moved'; fi
}

# THE SWITCH AS THIS RUN FOUND IT, after it was asked to turn it on. rc 0 when the running gateway has it that way again.
_gwp_switch_back() {
  local put="$_GFP_PUT"
  [ "$_GWP_WANT" != true ] || return 0   # it was to be on, and nothing here turned it off
  [ "$put" != 7 ] || return 0            # never sent
  _gateway_force_prefix_set false && return 0
  [ "$put" = 22 ] && [ "$(_gateway_force_prefix_get)" = false ]   # refused both times, and the gateway says that it is off
}

# A FAILED APPLY, PUT BACK: each account the apply patched gets its prefix from before this run again, newest first, and the
# switch goes back to what it was when the run began (_GWP_WANT). An account is back when the gateway took its PATCH, or refused
# it as it refused the first one, and the vault says its old prefix. What cannot be put back is named, with the one command that
# mends it; this run's record goes only when everything is back and every request was answered (_gwp_no_answer).
_gwp_rollback() { # <why>
  local i file id prior first back left="" mk body vault late=0
  local -a backs=()
  mk="$(_gateway_mgmt_key)"
  for ((i = ${#_GWP_DONE[@]} - 1; i >= 0; i--)); do
    IFS=$'\x1f' read -r file id prior first <<<"${_GWP_DONE[i]}"
    body="$(jq -nc --arg n "$file" --arg p "$prior" '{name: $n, prefix: $p}')"
    back=0
    printf 'Authorization: Bearer %s\n' "$mk" \
      | curl_direct -sf -m 10 -X PATCH -H @- -H 'Content-Type: application/json' \
          -d "$body" "$(gateway_url)/v0/management/auth-files/fields" >/dev/null 2>&1 || back=$?
    backs[i]=$back
    if _gwp_no_answer "$first" || _gwp_no_answer "$back"; then late=1; fi
  done
  vault="$(_gateway_pools_plan '{"pools":[]}' 2>/dev/null)" || vault='[]'
  for ((i = 0; i < ${#_GWP_DONE[@]}; i++)); do
    IFS=$'\x1f' read -r file id prior first <<<"${_GWP_DONE[i]}"
    if { [ "${backs[i]}" = 0 ] || { [ "${backs[i]}" = 22 ] && [ "$first" = 22 ]; }; } \
        && jq -e --arg id "$id" --arg p "$prior" 'any(.[]; .id == $id and .prefix == $p)' <<<"$vault" >/dev/null 2>&1; then continue; fi
    left="${left:+$left, }claude $id"
  done
  _gateway_force_prefix_set "$_GWP_WANT" || left="${left:+$left; }the switch (force-model-prefix $_GWP_WANT is not confirmed)"
  ! _gwp_no_answer "$_GFP_PUT" || late=1
  # this run's record stays also when a cut apply's was there before it: it holds the same first prefixes, and besides them each pool
  # that this run was to put an account in, which is where a late request puts it
  if [ -z "$left" ] && [ "$late" = 1 ]; then
    _gwp_err "the apply did not go through: $1. Every account was back as before when cel looked, and the switch was $_GWP_WANT. $(_gwp_late_words)"
  elif [ -z "$left" ]; then
    _gwp_record_back || true
    _gwp_err "nothing applied: $1 - every account patched is back as it was, and the switch is $_GWP_WANT again$(_gwp_still_cut)"
  else
    _gwp_err "nothing applied, and NOT all put back ($1): still to put back: $left - cel gateway pools --undo puts them back"
  fi
  return 1
}

# THE ONE WAY INTO AN APPLY, for the command and for a save on an applied box: under the lock, and never over an undo that was cut
# off. With the lock held nobody else applies, so an apply's record that is there is one that was cut off.
_gateway_pools_apply_locked() { # <1 for a dry run, 0 to apply> [the hold's id that --despite-hold named]
  local rc=0
  # the id is kept for the confirm line the refusals print: the owner's next line must carry it too, or it is refused once
  _GWP_DESPITE="${2:-}"
  declare -F _gwh_gate >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway-hold.sh"
  # core's or the lead's look takes no lock: it must never be what keeps the owner's apply waiting
  if [ "$_GWP_LOOK" = 1 ]; then
    ! gateway_pools_locked || { _gwp_err "an apply (or an undo) is running - look again when it has ended"; return 1; }
  elif ! _gateway_pools_lock_take; then
    _gwp_err "an apply (or an undo) is running - nothing was applied; it ends by itself"
    return 1
  fi
  _GWP_CUT=0; [ ! -f "$(gateway_pools_applying_file)" ] || _GWP_CUT=1
  if [ -f "$(gateway_pools_undo_file)" ]; then
    _gwp_err "an undo was cut off (pools-undo.json) - finish it with cel gateway pools --undo, then apply"
    rc=1
  elif [ "$1" = 0 ] && ! _gwh_gate "${2:-}"; then
    rc=1
  else
    # a dry run changes nothing and shows its list all the same, with the hold named first
    if [ "$1" = 1 ]; then _gwh_read; [ "$_GWH_STATE" = none ] || _gwp_warn "$(_gwh_words)"; fi
    _gateway_pools_apply_run "$1" || rc=1
  fi
  [ "$_GWP_LOOK" = 1 ] || _gateway_pools_lock_release
  return "$rc"
}

# cel gateway pools look [--json]: the list of the owner's dry run, for core and the plane's lead (and the owner), reading only. It is
# the dry run itself, so what they check is what he reads; it gives no sum, and the apply, the save and the undo refuse them as before.
gateway_pools_look() {
  local rc=0; local -a args=(--dry-run)
  case "$#:${1:-}" in 0:) ;; 1:--json) args+=(--json) ;; *) die "cel gateway pools look: takes nothing but --json" ;; esac
  declare -F _gwh_asker >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway-hold.sh"
  _gwh_asker look >/dev/null || return 1
  _GWP_LOOK=1
  gateway_pools_apply "${args[@]}" || rc=$?
  _GWP_LOOK=0
  return "$rc"
}

# cel gateway pools --apply [--dry-run] [--json]. Owner only: an agent is refused
# here as well as by the guard. --json prints {ok, applied, changed, refused,
# faults} and nothing else.
gateway_pools_apply() { # [--dry-run] [--json] [--confirm <sum>] [--despite-hold <id>]
  local dry=0 json=0 a role rc=0 given="" despite=""
  while [ $# -gt 0 ]; do
    a="$1"
    case "$a" in
      --dry-run) dry=1 ;;
      --json) json=1 ;;
      --confirm)
        [ $# -ge 2 ] && [[ "$2" =~ ^[0-9a-f]{16}$ ]] \
          || { c_err "cel gateway pools --apply: --confirm takes the 16-character sum the apply printed"; return 2; }
        given="$2"; shift ;;
      --confirm=*)
        [[ "${a#--confirm=}" =~ ^[0-9a-f]{16}$ ]] \
          || { c_err "cel gateway pools --apply: --confirm takes the 16-character sum the apply printed"; return 2; }
        given="${a#--confirm=}" ;;
      --despite-hold)
        [ $# -ge 2 ] && [ -n "$2" ] || { c_err "cel gateway pools --apply: --despite-hold takes the hold's id (cel gateway pools hold shows it)"; return 2; }
        despite="$2"; shift ;;
      *) return 2 ;;
    esac
    shift
  done
  _GWP_JSON=$json _GWP_REFUSED="" _GWP_FAULTS='[]' _GWP_WARNINGS='[]' _GWP_CHANGED=() _GWP_GIVEN="$given" _GWP_AFFECTED=null \
    _GWP_CONFIRM="" _GWP_NEEDS=false _GWP_LIST_CHANGED=false _GWP_WAITS=false
  role="$(_gateway_pools_agent)"
  # gateway_pools_look has asked who it is, and only its dry run passes here
  if [ -n "$role" ] && ! { [ "$_GWP_LOOK" = 1 ] && [ "$dry" = 1 ]; }; then
    _gwp_err "applying the gateway pools is the owner's, from his own shell - an agent ($role) may not; cel gateway pools --check and --json are open to agents, cel gateway pools look to core and the plane's lead"
    rc=1
  else
    _gateway_pools_apply_locked "$dry" "$despite" || rc=1
  fi
  [ "$_GWP_LOOK" != 1 ] || _GWP_CONFIRM=""
  if [ "$json" = 1 ]; then
    jq -nc --argjson ok "$([ "$rc" = 0 ] && echo true || echo false)" \
      --argjson applied "$(gateway_pools_applied && echo true || echo false)" \
      --argjson changed "$(_gwp_changed_json)" --arg refused "$_GWP_REFUSED" --argjson faults "$_GWP_FAULTS" \
      --argjson affected "$_GWP_AFFECTED" --arg confirm "$_GWP_CONFIRM" --argjson needs "$_GWP_NEEDS" --argjson moved "$_GWP_LIST_CHANGED" \
      '{ok: $ok, applied: $applied, changed: $changed, refused: (if $refused == "" then null else $refused end), faults: $faults,
        affected: $affected, confirm: (if $confirm == "" then null else $confirm end), needs_confirm: $needs, list_changed: $moved}'
  fi
  return "$rc"
}

# One edit for cel_config_section_rewrite: S<TAB><key><TAB><yaml> or U<TAB><key>.
_gwp_op() { # <key> <json value, or null to remove>
  if [ "$2" = null ]; then printf 'U\t%s' "$1"; else printf 'S\t%s\t%s' "$1" "$2"; fi
}
_gwp_sum() { if [ -f "$1" ]; then sha256sum <"$1" | cut -d' ' -f1; else printf none; fi; }

# The outcome of a save, as one object under --json (exit with the same rc).
_gwp_set_done() { # <rc> <saved true|false>
  [ "$_GWP_JSON" = 1 ] || return 0
  jq -nc --argjson ok "$([ "$1" = 0 ] && echo true || echo false)" --argjson saved "$2" \
    --argjson applied "$(gateway_pools_applied && echo true || echo false)" \
    --argjson faults "$_GWP_FAULTS" --argjson warnings "$_GWP_WARNINGS" --argjson changed "$(_gwp_changed_json)" \
    --arg refused "$_GWP_REFUSED" --argjson waits "$_GWP_WAITS" --argjson affected "$_GWP_AFFECTED" --arg confirm "$_GWP_CONFIRM" \
    '{ok: $ok, saved: $saved, applied: $applied, faults: $faults, warnings: $warnings, changed: $changed,
      refused: (if $refused == "" then null else $refused end), apply_waits: $waits, affected: $affected,
      confirm: (if $confirm == "" then null else $confirm end)}'
}

# cel gateway pools set [--file f | stdin] [--check] [--dry-run] [--json]: the whole
# pool settings as JSON - {pools: {name: [account ids]}, default_pool,
# default_overflow, workspace_pools: {workspace: pool}} - and an absent key is
# removed from the box config. The candidate is checked exactly as --check checks
# the file (gateway_pools_json, run on the candidate), and a fault refuses it with
# the check's words, writing nothing. Only the gateway keys change, and the rest of
# the box config keeps its values, comments and order (cel_config_section_rewrite).
# The write is one atomic rename, and only if the file is what was checked. When
# pools are applied, a save re-applies, so the gateway's prefixes follow the new
# membership. An agent may check and dry-run, never save.
_gateway_pools_set() { # [--file f] [--check] [--dry-run] [--json]
  local file="" check=0 dry=0 json=0 raw role unknown v f snap now cand js line fd rc=0 saved=false
  local -a ops=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --file) [ $# -ge 2 ] || die "cel gateway pools set: --file names a path"; file="$2"; shift ;;
      --check) check=1 ;;
      --dry-run) dry=1 ;;
      --json) json=1 ;;
      *) die "cel gateway pools set: unknown option '$1' (--file, --check, --dry-run, --json)" ;;
    esac
    shift
  done
  _GWP_JSON=$json _GWP_REFUSED="" _GWP_FAULTS='[]' _GWP_WARNINGS='[]' _GWP_CHANGED=() _GWP_GIVEN="" _GWP_AFFECTED=null \
    _GWP_CONFIRM="" _GWP_NEEDS=false _GWP_LIST_CHANGED=false _GWP_WAITS=false
  role="$(_gateway_pools_agent)"
  if [ "$check" = 0 ] && [ "$dry" = 0 ] && [ -n "$role" ]; then
    _gwp_err "saving the gateway pools is the owner's, from his own shell - an agent ($role) may not; check a draft with cel gateway pools set --check (or --dry-run) and read the pools with cel gateway pools --json"
    _gwp_set_done 1 false; return 1
  fi
  if [ -n "$file" ]; then
    raw="$(cat -- "$file" 2>/dev/null)" || { _gwp_err "cannot read $file - nothing saved"; _gwp_set_done 1 false; return 1; }
  else
    raw="$(cat)"
  fi
  if ! jq -e 'type == "object"' <<<"$raw" >/dev/null 2>&1; then
    _gwp_err "the settings are not a JSON object ({pools, default_pool, default_overflow, workspace_pools}) - nothing saved"
    _gwp_set_done 1 false; return 1
  fi
  unknown="$(jq -r '[keys[] | select(. as $k | ["pools", "default_pool", "default_overflow", "workspace_pools", "core_pool"] | index($k) | not)] | join(", ")' <<<"$raw")"
  if [ -n "$unknown" ]; then
    _gwp_err "unknown setting(s) $unknown - the settings are pools, default_pool, default_overflow, workspace_pools and core_pool - nothing saved"
    _gwp_set_done 1 false; return 1
  fi
  # pools: a list of account ids is the config's { accounts: [...] }
  v="$(jq -c 'if .pools == null then null
    elif (.pools | type) == "object" then .pools | with_entries(.value |= (if type == "array" then {accounts: .} else . end))
    else .pools end' <<<"$raw")"
  ops+=("$(_gwp_op pools "$v")")
  ops+=("$(_gwp_op default_pool "$(jq -c '.default_pool' <<<"$raw")")")
  ops+=("$(_gwp_op default_overflow "$(jq -c '.default_overflow' <<<"$raw")")")
  ops+=("$(_gwp_op workspace_pools "$(jq -c '.workspace_pools' <<<"$raw")")")
  # core_pool is core.pool in the box config: absent leaves it as it is, null or "" clears it (back to the default)
  local -a core_ops=()
  if jq -e 'has("core_pool")' <<<"$raw" >/dev/null; then
    core_ops+=("$(_gwp_op pool "$(jq -c '.core_pool | if . == "" then null else . end' <<<"$raw")")")
  fi
  f="$(cel_config_file)"
  mkdir -p "$(dirname "$f")" 2>/dev/null \
    || { _gwp_err "cannot create $(dirname "$f") - nothing saved"; _gwp_set_done 1 false; return 1; }
  snap="$(_gwp_sum "$f")"
  cand="$(mktemp "$(dirname "$f")/.config.XXXXXX")" \
    || { _gwp_err "cannot make a candidate beside $f - nothing saved"; _gwp_set_done 1 false; return 1; }
  if ! cel_config_section_rewrite gateway "${ops[@]}" >"$cand"; then
    rm -f "$cand"; _gwp_err "cannot read $f - nothing saved"; _gwp_set_done 1 false; return 1
  fi
  chmod 600 "$cand"
  if [ "${#core_ops[@]}" -gt 0 ]; then
    local cand2
    cand2="$(mktemp "$(dirname "$f")/.config.XXXXXX")" \
      || { rm -f "$cand"; _gwp_err "cannot make a candidate beside $f - nothing saved"; _gwp_set_done 1 false; return 1; }
    if ! CEL_CONFIG_FILE="$cand" cel_config_section_rewrite core "${core_ops[@]}" >"$cand2"; then
      rm -f "$cand" "$cand2"; _gwp_err "cannot read $f - nothing saved"; _gwp_set_done 1 false; return 1
    fi
    mv -f "$cand2" "$cand"
  fi
  # the candidate is checked exactly as --check checks the real file
  js="$(CEL_CONFIG_FILE="$cand" gateway_pools_json)" \
    || { rm -f "$cand"; _gwp_err "the candidate settings could not be read - nothing saved"; _gwp_set_done 1 false; return 1; }
  # a workspace that cannot be checked is said, never a reason to refuse the save: it is how the owner corrects it
  _GWP_WARNINGS="$(jq -c '.unpooled + .warnings + .unbilled + .unchecked' <<<"$js")"
  # Before apply a save may leave a workspace or core on no pool: the owner maps it
  # next, and apply stays refused. Once applied, a save re-applies, and that refuses it.
  local blockers
  if gateway_pools_applied; then blockers="$(jq -c '.faults - .unchecked' <<<"$js")"
  else blockers="$(jq -c '.faults - .unpooled - .unchecked' <<<"$js")"; fi
  if [ "$(jq length <<<"$blockers")" -gt 0 ]; then
    rm -f "$cand"
    _GWP_FAULTS="$blockers"
    if [ "$json" != 1 ]; then while IFS= read -r line; do c_err "$line"; done < <(jq -r '.[].line' <<<"$blockers"); fi
    _gwp_err "gateway.pools has a fault - nothing saved: $(jq -r '.[0].line' <<<"$blockers")"
    _gwp_set_done 1 false; return 1
  fi
  if [ "$json" != 1 ]; then while IFS= read -r line; do c_warn "$line"; done < <(jq -r '.[].line' <<<"$_GWP_WARNINGS"); fi
  if [ "$check" = 1 ] || [ "$dry" = 1 ]; then
    rm -f "$cand"
    if [ "$dry" = 1 ]; then _gwp_say "dry run: the gateway pools would be saved to $f - nothing was changed"
    else _gwp_ok "gateway pools settings are valid - nothing saved (--check)"; fi
    _gwp_set_done 0 false; return 0
  fi
  # the rename happens only if the file is still what was checked
  exec {fd}>"$f.lock" && flock -x "$fd" \
    || { rm -f "$cand"; _gwp_err "cannot lock $f - nothing saved"; _gwp_set_done 1 false; return 1; }
  now="$(_gwp_sum "$f")"
  if [ "$now" != "$snap" ]; then
    rm -f "$cand"; _gwp_err "$f changed while it was checked - nothing saved; run it again"
    rc=1
  elif mv -f "$cand" "$f" && chmod 600 "$f"; then
    saved=true; _gwp_ok "saved the gateway pools to $f"
  else
    rm -f "$cand"; _gwp_err "could not write $f - nothing saved"; rc=1
  fi
  flock -u "$fd"; exec {fd}>&-
  if [ "$rc" = 0 ] && gateway_pools_applied; then
    local plan_now; plan_now="$(_gateway_pools_plan "$js")"
    _GWP_WAITS="$(_gateway_apply_waits "$plan_now")"
    # A profile in use on claude with no via: gateway stops the apply, so the
    # applied pools keep their old membership until it is fixed - say so.
    if [ "$(jq '.unchecked | length' <<<"$js")" -gt 0 ]; then
      _gwp_say "pools stay applied on their old membership: a workspace cannot be checked, so the apply stops - fix it, then cel gateway pools --apply"
    elif [ "$(jq '.unbilled | length' <<<"$js")" -gt 0 ]; then
      _gwp_say "pools stay applied on their old membership: a profile in use runs claude on the box's own login, so the apply stops - fix it, then cel gateway pools --apply"
    else
      # The re-apply is the apply: what it would stop serving is worked out first. A list that needs the owner's word waits for
      # it, and the save stays: the applied pools keep their old membership until he applies. Only a re-apply that would change
      # an account's prefix waits; a list with nothing that needs his word is applied now. Once it is applied, it no longer waits.
      _gateway_affected_compute "$plan_now"
      declare -F _gwh_read >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway-hold.sh"
      _gwh_read
      if [ "$_GWH_STATE" != none ]; then
        _gwp_say "saved, and the pools stay applied on their old membership: $(_gwh_words)"
      elif [ "$_GWP_NEEDS" = true ]; then
        if [ "$_GWP_WAITS" = true ]; then
          _gwa_say_list "The re-apply waits. Applying the saved pools would stop serving these:"
          _gwa_say_claude
          _gwp_say "pools stay applied on their old membership until you apply: read the list above, then cel gateway pools --apply --confirm $_GWP_CONFIRM"
        fi
      else
        _gwp_say "pools are applied, so the gateway's prefixes follow the new membership - re-applying"
        if _gateway_pools_apply_locked 0; then _GWP_WAITS=false; else rc=1; fi
      fi
    fi
  fi
  _gwp_set_done "$rc" "$saved"
  return "$rc"
}

# cel gateway pools [--check] [--json] | --apply [--dry-run] [--json] | set ...
_gateway_pools_cmd() {
  if [ "${1:-}" = set ]; then shift; _gateway_pools_set "$@"; return; fi
  case "${1:-}" in
    hold | lift)
      declare -F gateway_pools_hold >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway-hold.sh"
      a="$1"; shift; "gateway_pools_$a" "$@"; return ;;
    look) shift; gateway_pools_look "$@"; return ;;
  esac
  local json=0 apply=0 dry=0 undo=0 yes=0 given="" despite="" a
  while [ $# -gt 0 ]; do
    a="$1"
    case "$a" in
      --check) ;;
      --json) json=1 ;;
      --apply) apply=1 ;;
      --undo) undo=1 ;;
      --yes) yes=1 ;;
      --dry-run) dry=1 ;;
      --confirm) [ $# -ge 2 ] || die "cel gateway pools: --confirm takes the sum the apply printed"; given="$2"; shift ;;
      --confirm=*) given="${a#--confirm=}" ;;
      --despite-hold) [ $# -ge 2 ] || die "cel gateway pools: --despite-hold takes the hold's id (cel gateway pools hold shows it)"; despite="$2"; shift ;;
      *) die "cel gateway pools: unknown option '$a' (set, hold, lift, look, --check, --json, --apply, --undo, --dry-run, --confirm, --despite-hold)" ;;
    esac
    shift
  done
  if [ "$undo" = 1 ]; then
    [ "$apply" = 0 ] && [ -z "$given" ] || die "cel gateway pools: --undo goes alone (with --dry-run, --json, --yes)"
    declare -F gateway_pools_undo >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway-undo.sh"
    local -a uargs=()
    [ "$dry" = 0 ] || uargs+=(--dry-run)
    [ "$json" = 0 ] || uargs+=(--json)
    [ "$yes" = 0 ] || uargs+=(--yes)
    gateway_pools_undo "${uargs[@]}"
    return
  fi
  if [ -n "$given" ] && [ "$apply" = 0 ]; then die "cel gateway pools: --confirm goes with --apply (the sum of the list the apply showed)"; fi
  if [ -n "$despite" ] && [ "$apply" = 0 ]; then die "cel gateway pools: --despite-hold goes with --apply"; fi
  if [ "$apply" = 1 ]; then
    local -a args=()
    [ "$dry" = 0 ] || args+=(--dry-run)
    [ "$json" = 0 ] || args+=(--json)
    [ -z "$given" ] || args+=(--confirm "$given")
    [ -z "$despite" ] || args+=(--despite-hold "$despite")
    gateway_pools_apply "${args[@]}"
    return
  fi
  [ "$dry" = 0 ] || die "cel gateway pools: --dry-run goes with --apply or set"
  # the read: --json exits 0 even with faults, so a dashboard can show them
  if [ "$json" = 1 ]; then gateway_pools_json --live; return; fi
  gateway_pools_check
}

# The box config's core.pool as JSON (a string, or null when unset): the one core pool the config names.
_gateway_core_config_json() {
  local v; v="$(cel_config_get core pool)"
  jq -nc --arg v "$v" 'if $v == "" then null else $v end'
}

# --- cel gateway account on|off <id> ---------------------------------------
#
# One gateway account's disabled flag, through the gateway's management API:
# PATCH /v0/management/auth-files/status with {name, disabled}, the call the
# web panel makes. The key rides stdin, never argv, and never a proxy
# (curl_direct). The file name is the gateway's own: the vault file that holds
# the account, found by its account id. After the PATCH the state is READ BACK
# from the gateway's own listing (GET /v0/management/auth-files), so the answer
# is what is true, not what was asked. Refused in words, sending nothing: an
# unknown or ambiguous id, an organisation id, a gateway that is down or whose
# list cannot be read, a file it does not list, a state already the one asked
# for. A pool that a workspace or core uses and that the switch would leave
# with no usable account is named before the change, as a warning: the owner
# decides with the names in front of him. --check reads all of it and changes
# nothing; it is the one form an agent may run.
_GWA_JSON=0 _GWA_ACTION="" _GWA_ID="" _GWA_PROVIDER="" _GWA_POOL="" _GWA_DISABLED=null _GWA_CHANGED=false
_GWA_APPLIED=false _GWA_USES='[]' _GWA_WARN='[]' _GWA_REFUSED="" _GWA_SAY=""

_gwa_word() { if [ "$1" = true ]; then printf off; else printf on; fi; }

# The gateway's listing of its auth files (GET /v0/management/auth-files), read with the key on stdin;
# nothing when it cannot be read.
_gateway_account_list() { # <management key>
  printf 'Authorization: Bearer %s\n' "$1" \
    | curl_direct -sf -m 5 "$(gateway_url)/v0/management/auth-files" -H @- 2>/dev/null
}

# The answer: as words, or as one object under --json. rc is the verb's exit status.
_gwa_finish() { # <rc>
  local rc="$1" w
  if [ "$_GWA_JSON" = 1 ]; then
    jq -nc --argjson ok "$([ "$rc" = 0 ] && echo true || echo false)" --arg action "$_GWA_ACTION" --arg id "$_GWA_ID" \
      --arg provider "$_GWA_PROVIDER" --arg pool "$_GWA_POOL" --argjson disabled "$_GWA_DISABLED" \
      --argjson changed "$_GWA_CHANGED" --argjson applied "$_GWA_APPLIED" --argjson uses "$_GWA_USES" \
      --argjson warnings "$_GWA_WARN" --argjson lines "$_GWA_LINES" --argjson sent "$_GWA_SENT" \
      --arg read_back "$_GWA_READ_BACK" --arg refused "$_GWA_REFUSED" \
      '{ok: $ok, action: $action, id: $id, provider: ($provider | if . == "" then null else . end),
        pool: ($pool | if . == "" then null else . end), disabled: $disabled, changed: $changed,
        applied: $applied, uses: $uses, lines: $lines, warnings: $warnings, sent: $sent,
        read_back: ($read_back | if . == "" then null else . end),
        refused: ($refused | if . == "" then null else . end)}'
  else
    while IFS= read -r w; do [ -z "$w" ] || printf '%s\n' "$w"; done < <(jq -r '.[]' <<<"$_GWA_LINES")
    while IFS= read -r w; do [ -z "$w" ] || c_warn "$w"; done < <(jq -r '.[]' <<<"$_GWA_WARN")
    if [ -n "$_GWA_REFUSED" ]; then c_err "$_GWA_REFUSED"
    elif [ -n "$_GWA_SAY" ]; then printf '%s\n' "$_GWA_SAY"
    fi
  fi
  return "$rc"
}

gateway_account_cmd() {
  local action="${1:-}" id="" check=0 json=0 a
  case "$action" in on|off) shift ;; *) die "cel gateway account: name on or off, then the account id (cel gateway status lists them)" ;; esac
  for a in "$@"; do
    case "$a" in
      --check) check=1 ;;
      --json) json=1 ;;
      -*) die "cel gateway account: unknown option '$a' (--check, --json)" ;;
      *) [ -z "$id" ] || die "cel gateway account: one account id at a time"; id="$(printf '%s' "$a" | tr 'A-Z' 'a-z')" ;;
    esac
  done
  [ -n "$id" ] || die "cel gateway account: name the account id (cel gateway status lists them)"
  _GWA_JSON=$json _GWA_ACTION=$action _GWA_ID=$id _GWA_PROVIDER="" _GWA_POOL="" _GWA_DISABLED=null _GWA_CHANGED=false
  _GWA_APPLIED=false _GWA_USES='[]' _GWA_WARN='[]' _GWA_REFUSED="" _GWA_SAY="" _GWA_LINES='[]' _GWA_SENT=false _GWA_READ_BACK=""
  local want=false cur="" now="" file="" hits n js pj pool="" role mk listing="" body
  local -a warns=() lines=()
  local acc_state others_good uses="[]" names when=""
  [ "$action" = off ] && want=true

  role="$(_gateway_pools_agent)"
  if [ -n "$role" ] && [ "$check" = 0 ]; then
    _GWA_REFUSED="switching a gateway account is the owner's, from his own shell - an agent ($role) may not; cel gateway account $action $id --check says what it would do"
    _gwa_finish 1; return
  fi

  js="$(gateway_accounts_json)"
  hits="$(jq -c --arg i "$id" '[.[] | select(.id == $i)]' <<<"$js")"; n="$(jq length <<<"$hits")"
  if [ "$n" = 0 ]; then
    if [ "$(jq --arg i "$id" '[.[] | select(.org == $i)] | length' <<<"$js")" -gt 0 ]; then
      _GWA_REFUSED="$id is an organisation, not an account - name each account by its own id (cel gateway status lists them)"
    else
      _GWA_REFUSED="no account $id in the vault (cel gateway status lists them)"
    fi
    _gwa_finish 1; return
  fi
  if [ "$n" -gt 1 ]; then _GWA_REFUSED="two vault files share account id $id ($n) - keep one (cel gateway status lists them)"; _gwa_finish 1; return; fi
  _GWA_PROVIDER="$(jq -r '.[0].provider' <<<"$hits")"
  file="$(jq -r '.[0].file' <<<"$hits")"
  pool="$(jq -r '.[0].pool // empty' <<<"$hits")"

  gateway_ready || { _GWA_REFUSED="the gateway is not answering on $(gateway_url) - nothing changed (cel gateway status)"; _gwa_finish 1; return; }
  mk="$(_gateway_mgmt_key)"
  [ -n "$mk" ] || { _GWA_REFUSED="no management key - cel gateway install"; _gwa_finish 1; return; }
  listing="$(_gateway_account_list "$mk")" || listing=""
  jq -e 'type == "object"' <<<"${listing:-null}" >/dev/null 2>&1 \
    || { _GWA_REFUSED="could not read the gateway's account list - nothing changed (cel gateway status)"; _gwa_finish 1; return; }
  cur="$(jq -r --arg n "$file" '(.files // [])[] | select(.name == $n) | (.disabled == true)' <<<"$listing" | head -1)"
  if [ -z "$cur" ]; then _GWA_REFUSED="the gateway does not list $id's file - nothing changed (cel gateway status)"; _gwa_finish 1; return; fi
  _GWA_DISABLED="$cur"
  if [ "$cur" = "$want" ]; then _GWA_REFUSED="account $id is already $action - nothing changed"; _gwa_finish 1; return; fi

  # The question, by provider, pooled, applied and on or off. Every sentence here is a row of
  # tests/fixtures/account-questions.json, which the gateway suite and the Accounts dialog both check.
  # Codex and an account in no pool are never restricted by an apply: any agent can use them, applied or not.
  pj="$(gateway_pools_json 2>/dev/null)" || pj='{}'
  _GWA_APPLIED="$(jq -c '.applied // false' <<<"$pj")"
  local reason=""
  if [ "$_GWA_PROVIDER" = codex ]; then reason="Codex accounts are never pooled"
  elif [ -z "$pool" ]; then reason="it is in no pool"; fi
  if [ -n "$reason" ]; then
    if [ "$want" = true ]; then lines+=("Any agent on this box loses this account, applied or not, because $reason.")
    else warns+=("Any agent on this box can use this account, applied or not, because $reason."); fi
  else
    _GWA_POOL="$pool"
    uses="$(jq -c --arg p "$pool" '[.workspaces[] | select(.pool == $p) | .name] + (if .core.pool == $p then ["core"] else [] end)' <<<"$pj")"
    _GWA_USES="$uses"
    names=""; [ "$uses" = "[]" ] || names="$(jq -r 'if length == 1 then .[0] else (.[:-1] | join(", ")) + " and " + .[-1] end' <<<"$uses")"
    # the account's standing as launches see it: usable (known good), unknown (its sign-in could not be read - launches still
    # use it, so it may be the last one that works), or no. Known-good accounts left in the pool are counted without it.
    acc_state="$(jq -r --arg i "$id" '[.accounts[] | select(.id == $i)][0] | if . == null then "no" elif .usable == true then "usable" elif .sign_in.state == "unknown" then "unknown" else "no" end' <<<"$pj")"
    others_good="$(jq -r --arg p "$pool" --arg i "$id" '[.pools[] | select(.name == $p) | .accounts[] | select(.id != $i and .usable)] | length' <<<"$pj")"
    if [ "$_GWA_APPLIED" != true ]; then
      if [ "$want" = true ]; then lines+=("Before the pools are applied, every agent on this box loses this account, not only the workspaces that bill $pool.")
      else warns+=("Until the pools are applied, every agent on this box can use this account, whatever its pool."); fi
    elif [ "$want" = true ]; then
      if [ -n "$names" ]; then lines+=("Pool $pool stops serving this account. It is lost to what bills $pool ($names) and to any workspace that overflows to $pool.")
      else lines+=("Pool $pool stops serving this account. No workspace or core is mapped to $pool, but any workspace that overflows to it loses this account."); fi
      if [ -n "$names" ] && [ "$others_good" = 0 ] && [ "$acc_state" = usable ]; then
        warns+=("It is the last usable account in $pool, so $names will be refused.")
      elif [ -n "$names" ] && [ "$others_good" = 0 ] && [ "$acc_state" = unknown ]; then
        warns+=("Its sign-in could not be read, so it may be the last account in $pool that works: if it does not, $names will be refused. Read the quota afresh with cel quota --refresh.")
      fi
    else
      if [ -n "$names" ]; then lines+=("Pool $pool may serve this account again, to what bills $pool ($names) and to any workspace that overflows to $pool.")
      else lines+=("Pool $pool may serve this account again. No workspace or core is mapped to $pool, but a workspace may overflow to it."); fi
    fi
  fi
  _GWA_LINES="$(printf '%s\n' "${lines[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')"
  _GWA_WARN="$(printf '%s\n' "${warns[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')"

  if [ "$check" = 1 ]; then
    _GWA_SAY="check: $id is $(_gwa_word "$cur") now; $action would change it (nothing sent)"
    _gwa_finish 0; return
  fi

  # Once the PATCH is sent it may have taken effect, even when its answer timed out or failed, so the state is read
  # back from the gateway's listing and the answer says one of three things: read back as asked, read back as not
  # asked, or not read back at all (then the change may or may not have happened).
  body="$(jq -nc --arg n "$file" --argjson d "$want" '{name: $n, disabled: $d}')"
  _GWA_SENT=true
  printf 'Authorization: Bearer %s\n' "$mk" \
      | curl_direct -sf -m 10 -X PATCH -H @- -H 'Content-Type: application/json' -d "$body" "$(gateway_url)/v0/management/auth-files/status" >/dev/null 2>&1 || true
  listing="$(_gateway_account_list "$mk")" || listing=""
  now="$(jq -r --arg n "$file" '(.files // [])[] | select(.name == $n) | (.disabled == true)' <<<"${listing:-null}" 2>/dev/null | head -1)"
  _GWA_DISABLED="${now:-null}"
  if [ -z "$now" ]; then
    _GWA_READ_BACK=unknown
    _GWA_REFUSED="the change was sent but the gateway could not be read back, so $id may have changed - read it with cel gateway status"
    _gwa_finish 1; return
  fi
  if [ "$now" = "$want" ]; then
    _GWA_READ_BACK=as_asked
    _GWA_CHANGED=true
    _GWA_SAY="account $id is $action (read back from the gateway)"
    _gwa_finish 0; return
  fi
  _GWA_READ_BACK=not_as_asked
  _GWA_REFUSED="the gateway did not keep the change - $id is still $(_gwa_word "$now") (read back from the gateway), nothing changed"
  _gwa_finish 1
}

# Logout names an ACCOUNT id, and drops ONE vault file. More than one file
# matching is refused and nothing is deleted: two seats of one organisation
# share its hash, a re-login under another email keeps the account_uuid, and
# files with no uuid fall back to their organisation hash as their id - so
# one word can name several files, and dropping them all is the hazard
# per-account ids fix. (The 8-hex name hash, today's spelling, still reaches
# a lone file.) The refusal names each file by account and org, never email.
_gateway_logout() { # <provider> <id>
  local p="$1" id; id="$(printf '%s' "$2" | tr 'A-Z' 'a-z')"
  local f base hash acct pick=() orgs=() pick_ids=() org_ids=()
  for f in "$(gateway_auth_dir)/$p"-*.json; do
    [ -f "$f" ] || continue
    base="$(basename "$f" .json)"; hash="${base#"$p"-}"; hash="${hash%%-*}"
    acct="$(_gateway_file_account "$f")"; acct="${acct#* * }"; acct="${acct:-${hash:0:6}}"
    if [ "$acct" = "$id" ]; then pick+=("$f"); pick_ids+=("$acct (org ${hash:0:6})")
    else case "$hash" in "$id"*) orgs+=("$f"); org_ids+=("$acct (org ${hash:0:6})") ;; esac; fi
  done
  if [ "${#pick[@]}" = 0 ]; then pick=("${orgs[@]}"); pick_ids=("${org_ids[@]}"); fi
  [ "${#pick[@]}" -gt 0 ] || die "cel gateway logout: no $p account with id '$id' (cel gateway status lists them)"
  if [ "${#pick[@]}" -gt 1 ]; then
    local named; named="$(printf '%s\n' "${pick_ids[@]}" | sort | paste -sd, | sed 's/,/, /g')"
    die "cel gateway logout: '$id' matches ${#pick[@]} vault files ($named) - nothing dropped; name an account id that matches one file (cel gateway status lists them)"
  fi
  # Only `*.json` is an account; CLIProxyAPI's `<file>.json.lock` beside it is
  # never counted, and goes with its own file.
  rm -f "${pick[0]}" "${pick[0]}.lock"; c_ok "dropped $(basename "${pick[0]}" .json)"
  # its models go with it on purpose: not a loss for the steward to restore
  gateway_catalog_forget
}

# --- refresh after `cel update` -------------------------------------------
#
# Re-applies everything the plane writes for the gateway, whether or not
# Celestial's own git moved: the proxy config (it carries the installed Claude
# Code version for header matching, which an agent update changes), the box
# service entry, pi's models.json and omp's models.yml (so a gateway catalog
# that gained a versioned Codex id is registered), and the agent-root
# invariant. Idempotent: the api-key and management key are minted once and
# never rolled here (a rotation in flight keeps both its keys in the rewrite),
# unrelated providers in the owner's files are preserved, no
# credential is read or written, nothing is restarted - CLIProxyAPI reloads
# its config file on change. Returns non-zero when anything that SHOULD have
# been registered was not, and says which.
gateway_refresh() {
  gateway_installed || { c_ok "gateway: not installed on this box - nothing to refresh"; return 0; }
  local rc=0
  if _gateway_config_write; then c_ok "gateway: config rewritten ($(gateway_config_file))"
  else c_err "gateway: could not rewrite $(gateway_config_file)"; rc=1; fi
  _gateway_register_services || rc=1
  if have cli-proxy-api; then
    c_ok "gateway: $(cli-proxy-api -h 2>&1 | sed -n 's/^CLIProxyAPI Version: \([^,]*\),.*/cli-proxy-api \1/p' | head -1) (pinned by agents.yaml base_tools; cel setup owns it)"
  fi
  agent_roots_check >/dev/null 2>&1 || { c_err "gateway: pi and OMP agent roots overlap - $(agent_roots_check 2>&1 >/dev/null | head -1)"; rc=1; }
  if ! gateway_ready; then
    c_err "gateway: installed but not answering on $(gateway_url) - models were NOT re-registered (cel gateway status)"
    return 1
  fi
  # Both files are refreshed: the cache's fields win over what an entry held.
  # 3 is a written file that left published ids without capability data;
  # the ids and what to do are said once, for both runtimes, below.
  local wrc missing
  GATEWAY_PI_MISSING='[]'; GATEWAY_OMP_MISSING='[]'
  if have pi || [ -d "$(gateway_pi_dir)" ]; then
    wrc=0; GATEWAY_PI_WRITE=refresh gateway_pi_models_write || wrc=$?
    if [ "$wrc" -eq 0 ] || [ "$wrc" -eq 3 ]; then c_ok "gateway: pi models registered ($(gateway_pi_dir)/models.json)"
    else c_err "gateway: pi models could not be registered - cel gateway status"; rc=1; fi
  fi
  if have "omp" || [ -d "$(gateway_omp_dir)" ]; then
    wrc=0; GATEWAY_PI_WRITE=refresh gateway_omp_models_write || wrc=$?
    if [ "$wrc" -eq 0 ] || [ "$wrc" -eq 3 ]; then c_ok "gateway: OMP models registered ($(gateway_omp_dir)/models.yml)"
    else c_warn "gateway: OMP models not registered - OMP builds its catalog the first time it starts, or the gateway publishes nothing for it (cel gateway omp-scope --check)"; fi
  fi
  missing="$(gateway_models_missing_line "$GATEWAY_PI_MISSING" "$GATEWAY_OMP_MISSING")"
  [ -z "$missing" ] || { c_err "gateway: $missing"; rc=1; }
  return "$rc"
}

# --- doctor ---------------------------------------------------------------

# One line, and the verb that fixes it. The failure this exists for is silent:
# a provider with no credential in the vault serves no model of that shape at
# all, so a worker launched at it dies with "Unknown model" rather than "auth
# expired", and nothing on the box said the account was never signed in.
# CEL_GATEWAY_WATCH names the providers worth asserting about on this box.
gateway_doctor_line() {
  if ! gateway_installed; then
    printf '  gateway: not installed - cel gateway install\n'
    return 0
  fi
  gateway_pools_doctor_line
  gateway_models_catalog_doctor_line
  if ! gateway_ready; then
    printf '  gateway: installed, NOT ready on %s - cel gateway status\n' "$(gateway_url)"
    return 0
  fi
  local accounts; accounts="$(gateway_accounts_json)"
  local per; per="$(printf '%s' "$accounts" \
    | jq -r 'group_by(.provider)[] | "\(.[0].provider) \([.[] | select(.ok != false)] | length)"')"
  local summary="" p n
  while read -r p n; do
    [ -n "$p" ] || continue
    summary="${summary:+$summary, }$p $n"
  done <<< "$per"
  printf '  gateway: ready on %s - accounts signed in: %s\n' "$(gateway_url)" "${summary:-none}"
  if gateway_pools_applied; then
    if gateway_door_ready; then printf '  gateway door: ready on %s (pools applied)\n' "$(gateway_door_url)"
    else printf '  gateway door: NOT ready on %s - cel gateway status\n' "$(gateway_door_url)"; fi
  fi
  for p in ${CEL_GATEWAY_WATCH:-}; do
    n="$(gateway_usable_count "$p")"
    [ "$n" -gt 0 ] 2>/dev/null && continue
    printf '  gateway: no %s account in the vault - cel gateway login %s\n' "$p" "$p"
  done
  GATEWAY_PI_AUDIT=''
  if have pi || [ -d "$(gateway_pi_dir)" ]; then gateway_pi_doctor_lines; fi
  gateway_caps_doctor_lines
  return 0
}

# The owner's catalog override, while it is set: the gateway takes no new model from
# upstream until it is removed.
gateway_models_catalog_doctor_line() {
  local v why
  if ! v="$(gateway_models_catalog 2>/dev/null)"; then
    why="$(gateway_models_catalog 2>&1 >/dev/null)" || true
    printf '  gateway: %s (%s)\n' "$why" "$(cel_config_file)"
    return 0
  fi
  [ -z "$v" ] || printf '  gateway: the model catalog is %s (gateway.models_catalog), not upstream'"'"'s - no model upstream adds reaches the gateway until the key is removed from %s and cel gateway refresh runs\n' "$v" "$(cel_config_file)"
}

# Capability data, once for both runtimes (see "capability data" above): the
# published ids with no data, the owner's left-out list, and any id on that
# list the gateway no longer publishes. Reuses the Pi audit doctor just ran.
gateway_caps_doctor_lines() {
  local missing='[]' listed='[]' audit stale served
  [ -z "$GATEWAY_PI_AUDIT" ] || {
    missing="$(jq -c .missing <<<"$GATEWAY_PI_AUDIT")"
    listed="$(jq -c .unregistered <<<"$GATEWAY_PI_AUDIT")"
  }
  if (have "omp" || [ -d "$(gateway_omp_dir)" ]) && audit="$(gateway_omp_models_audit_json 2>/dev/null)"; then
    missing="$(jq -cs '.[0] + .[1]' <<<"$missing $(jq -c .missing <<<"$audit")")"
    listed="$(jq -cs '.[0] + .[1] | unique' <<<"$listed $(jq -c .unregistered <<<"$audit")")"
  fi
  missing="$(gateway_models_missing_line "$missing")"
  [ -z "$missing" ] || printf '  gateway: %s\n' "$missing"
  [ "$listed" = '[]' ] \
    || printf '  gateway: unregistered by the owner'"'"'s choice (gateway.models_without_capabilities): %s\n' "$(jq -r 'join(", ")' <<<"$listed")"
  served="$(_gateway_served_ids)" || return 0
  stale="$(jq -r --arg served "$served" '. - ($served | split("\n")) | join(", ")' <<<"$(gateway_models_without_caps_json)")"
  [ -z "$stale" ] \
    || printf '  gateway: gateway.models_without_capabilities lists %s, which the gateway no longer publishes - take them off the list in %s\n' "$stale" "$(cel_config_file)"
}

# Pi registered a published Claude/Codex chat ID bare when capability data
# was unavailable (before entries with no data stopped being written); Pi then
# runs it at its own defaults (128K context, 16K output, no thinking) and a
# long session overflows. The audit itself failing (no readable published
# catalog, no private key) is reported too; gateway_doctor_line only gets here
# once the gateway is installed and ready. Leaves the audit in
# GATEWAY_PI_AUDIT for gateway_caps_doctor_lines.
gateway_pi_doctor_lines() {
  local audit f bare claude_provider err
  err="$(mktemp)" || return 0
  if ! audit="$(gateway_pi_models_audit_json 2>"$err")"; then
    printf '  gateway: Pi model audit failed (%s) - cel gateway status, then cel gateway pi-models --list\n' \
      "$(_gateway_stderr_cause "$err" 'the Pi model audit failed without a message')"
    rm -f "$err"
    return 0
  fi
  rm -f "$err"
  GATEWAY_PI_AUDIT="$audit"
  if [ "$(jq -r '.enrichment.available' <<<"$audit")" = false ]; then
    printf '  gateway: Pi capability data unavailable (%s) - fix it, then cel gateway refresh\n' \
      "$(jq -r '.enrichment.cause' <<<"$audit")"
  fi
  f="$(gateway_pi_dir)/models.json"
  [ -s "$f" ] || return 0
  claude_provider="$(gateway_pi_provider_for_model claude-sonnet-4-6)"
  bare="$(jq -r --argjson audit "$audit" --arg claude "$claude_provider" '
    ($audit.models | map(.id)) as $published
    | [(.providers["ompgw-codex"].models // [])[], (.providers[$claude].models // [])[]
       | select((.id | IN($published[])) and (has("contextWindow") | not)) | .id] | unique | join(" ")' "$f" 2>/dev/null)" || return 0
  [ -n "$bare" ] || return 0
  printf '  gateway: pi models.json: %s published Claude/Codex chat model(s) without contextWindow (Pi defaults apply): %s - cel gateway pi-models --refresh\n' \
    "$(wc -w <<<"$bare" | tr -d ' ')" "$bare"
}

# --- the verbs ------------------------------------------------------------

_gateway_usage() {
  cat <<'EOS'
cel gateway - several subscriptions behind one loopback door

  cel gateway install [--no-start]   write the proxy config, register the box
                                     service, mint the api-key
  cel gateway refresh                re-apply config, service and pi/OMP model
                                     registrations (cel update runs this)
  cel gateway pi-models [--list] [--json] [--refresh]
                                     audit published Pi chat models and defaults;
                                     --refresh changes model metadata only,
                                     preserving provider settings and legacy IDs
  cel gateway status [--json]        the door, and one row per account
  cel gateway login <provider>       sign another subscription in
                                     --no-browser: device flow, headless box
  cel gateway logout <provider> <id> drop one account from the vault, by the
                                     ACCOUNT id status prints (an organisation
                                     id naming two seats is refused)
  cel gateway pools --check [--json] check gateway.pools in the box config: each
                                     pool's accounts, the workspace map, the default
                                     pool and overflow; each fault names its field
  cel gateway pools --apply [--dry-run] [--json] [--confirm <sum>]
                                     apply the pools: prefix each claude account
                                     with its pool, then refuse unprefixed claude
                                     ids; launches name <pool>/<id>. --dry-run
                                     changes nothing. First it names what would stop
                                     serving: a run or sandbox asks first, with
                                     --confirm <sum> (the sum the question showed);
                                     box agents are listed, each with its restart
  cel gateway pools set [--file f] [--check] [--dry-run] [--json]
                                     save the pool settings as JSON (owner only;
                                     --check and --dry-run are open to agents)
  cel gateway account on|off <id> [--check] [--json]
                                     switch one gateway account on or off through the
                                     gateway's own API, then read it back (owner only;
                                     --check changes nothing and is open to agents)
  cel gateway panel [--json]         the web panel's loopback URL, and the
                                     ssh tunnel that reaches it from a laptop
  cel gateway omp-scope [--check|--apply|--json]
                                     omp's scoped claude pool: prefix every
                                     account but gateway.omp_exclude, via the
                                     running gateway's management API; an
                                     empty exclusion list is refused unless
                                     gateway.omp_include_all: true
  cel gateway opencode-models        read-only JSON chat models and omissions
      [--sync --workspace NAME --agent ALIAS [--dry-run]]
                                     opt-in private scoped config publication;
                                     requires coordinated activation, never reloads
  cel gateway rotate-key [--status]  a client-key rotation: which keys the
                                     config accepts, who still holds the old
                                     key, and the restart plan (agents may read)
  cel gateway rotate-key --stage|--finish [--force]|--abort [--force]
                                     owner only: replace the client key with
                                     no downtime (lib/gateway-rotate.sh)
EOS
}

# The login flags CLIProxyAPI itself takes, per provider. Claude and Codex are
# what this box signs in; anything else is named rather than guessed at.
_gateway_login_flags() { # <provider> <no-browser 0|1>
  case "$1" in
    claude|anthropic) printf -- '-claude-login%s' "$([ "$2" = 1 ] && printf ' -no-browser')" ;;
    codex|openai)     [ "$2" = 1 ] && printf -- '-codex-device-login -no-browser' || printf -- '-codex-login' ;;
    *) return 1 ;;
  esac
}

_gateway_install() {
  local start=1
  while [ $# -gt 0 ]; do
    case "$1" in
      --no-start) start=0; shift ;;
      *) die "cel gateway install: unknown argument '$1'" ;;
    esac
  done
  have jq || die "cel gateway install: jq is not on PATH"
  have cli-proxy-api \
    || c_warn "cli-proxy-api is not on PATH - cel setup installs it; the config below is written anyway"

  cel_config_set gateway port "$(gateway_port)"
  _gateway_config_write
  c_ok "gateway: $(gateway_url) - config $(gateway_config_file), vault $(gateway_auth_dir)"

  _gateway_register_services
  [ "$start" -eq 1 ] && _gateway_start
  if gateway_ready; then
    c_ok "gateway ready on $(gateway_url) - $(gateway_usable_count) account(s) signed in"
  else
    c_warn "gateway not answering yet on $(gateway_url) - cel gateway status"
  fi
  return 0
}

_gateway_status_text() {
  local js; js="$(gateway_status_json)"
  local ready; ready="$(printf '%s' "$js" | jq -r '.ready')"
  # WHO IS WATCHING IT is the first thing to say. An unsupervised gateway is
  # one lid-close away from being down with nobody on the box able to notice,
  # and that is a different sentence from "not ready".
  local watched="(unsupervised)"
  svc_box_declared cel-auth-gateway && watched="(box service, steward-watched)"
  if [ "$(printf '%s' "$js" | jq -r '.installed')" != true ]; then
    c_warn "no gateway on this box - cel gateway install"
  else
    printf '  gateway on %s %s\n' "$(gateway_url)" "$watched"
  fi
  printf '  health   %s  %s\n' "$(gateway_health_url)" \
    "$([ "$ready" = true ] && echo ready || echo "NOT ready")"
  printf '  vault    %s\n' "$(gateway_auth_dir)"
  if gateway_pools_applied; then
    printf '  door     %s  %s  (pools applied: clients go through it)\n' "$(gateway_door_url)" \
      "$(gateway_door_ready && echo ready || echo "NOT ready")"
  fi
  # ACCOUNT is the id logout and gateway.pools take; ORG is the hash in the
  # file's name, shared by every seat of one organisation. POOL once pools
  # are set (- for an account no pool names).
  local pooled=0
  [ -z "$(cel_config_get_json gateway pools 2>/dev/null)" ] || pooled=1
  if [ "$pooled" = 1 ]; then
    printf '\n  %-10s %-8s %-8s %-10s %-8s %s\n' PROVIDER ACCOUNT ORG POOL PLAN EMAIL
  else
    printf '\n  %-10s %-8s %-8s %-8s %s\n' PROVIDER ACCOUNT ORG PLAN EMAIL
  fi
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    printf '  %s\n' "$line"
  done < <(printf '%s' "$js" | jq -r --argjson pooled "$pooled" 'def col($n): .[0:$n] | . + (" " * ($n - length));
    .accounts[] |
    "\(.provider | col(10)) \(.id | col(8)) \(.org | col(8)) " +
    (if $pooled == 1 then "\(.pool // "-" | col(10)) " else "" end) +
    "\((if .plan == "" then "-" else .plan end) | col(8)) " +
    .email')
  [ "$(printf '%s' "$js" | jq -r '.accounts | length')" != 0 ] \
    || printf '  no account in the vault - cel gateway login <provider>\n'
  return 0
}

cmd_gateway() {
  local verb="${1:-status}"; shift || true
  case "$verb" in
    install) _gateway_install "$@" ;;
    pi-models) _gateway_pi_models_cmd "$@" ;;
    status)
      if [ "${1:-}" = "--json" ]; then gateway_status_json; else _gateway_status_text; fi ;;
    login)
      local p="" nb=0 a
      for a in "$@"; do
        case "$a" in
          --no-browser) nb=1 ;;
          -*) die "cel gateway login: unknown option '$a'" ;;
          *) [ -n "$p" ] || p="$a" ;;
        esac
      done
      [ -n "$p" ] || die "cel gateway login: name a provider (claude or codex)"
      local flags; flags="$(_gateway_login_flags "$p" "$nb")" \
        || die "cel gateway login: no login flow for '$p' (claude or codex)"
      # An OAuth dance needs a human at a browser. Off a TTY - a steward tick,
      # a worker, a script - the instruction is the answer; a hung process
      # holding a terminal nobody is looking at is not.
      if [ -t 0 ] && [ -t 1 ]; then
        # the credential a login writes is the account it signed in: quota_login_recorded settles that account's needs-login reading
        local since rc=0
        since="$(mktemp)" || die "cel gateway login: cannot make a marker file"
        cli-proxy-api --config "$(gateway_config_file)" $flags || rc=$?
        [ "$rc" -ne 0 ] || { command -v quota_login_recorded >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/quota.sh"; quota_login_recorded "$since"; }
        rm -f -- "$since"
        return "$rc"
      else
        printf 'not a terminal - run this yourself, it opens a browser:\n\n  cli-proxy-api --config %s %s\n\n' \
          "$(gateway_config_file)" "$flags"
        printf 'then: cel quota --refresh (re-reads every account, so the pools and the doctor line follow), then cel gateway status\n'
      fi ;;
    logout)
      # Dropping an account is deleting its file: the vault has no other
      # registry, and the proxy rereads the directory.
      [ -n "${1:-}" ] && [ -n "${2:-}" ] \
        || die "cel gateway logout: name a provider and an account id (cel gateway status lists them)"
      _gateway_logout "$1" "$2" ;;
    pools) _gateway_pools_cmd "$@" ;;
    account) gateway_account_cmd "$@" ;;
    panel)
      # The URL and the tunnel, never the key: the key is typed into the
      # panel from the 0600 file, by someone already on the box.
      if [ "${1:-}" = --json ]; then
        jq -nc --arg u "$(gateway_panel_url)" --arg s "$(gateway_panel_ssh)" \
          --arg k "$(_gateway_mgmt_key_file)" '{url: $u, ssh: $s, key_file: $k}'
      else
        printf '  panel    %s\n' "$(gateway_panel_url)"
        printf '  laptop   %s   then open the URL above\n' "$(gateway_panel_ssh)"
        printf '  key      in %s (0600) - never on the tailnet\n' "$(_gateway_mgmt_key_file)"
      fi ;;
    omp-scope) _gateway_omp_scope_cmd "$@" ;;
    opencode-models) _gateway_opencode_models "$@" ;;
    rotate-key)
      # shellcheck source=lib/gateway-rotate.sh
      . "${BASH_SOURCE[0]%/*}/gateway-rotate.sh"
      gateway_rotate_key "$@" ;;
    refresh) gateway_refresh ;;
    help|-h|--help) _gateway_usage ;;
    *) c_err "cel gateway: unknown verb '$verb'"; echo; _gateway_usage; return 2 ;;
  esac
}
