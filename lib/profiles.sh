# shellcheck shell=bash
# Profiles - a named (runtime, model, thinking level) triple a workspace can
# point any agent launch at (solo agents, lanes, reviewers, team members).
#
# The problem this solves: `runtime:` already chose the CLI per role, but a CLI
# is not a model. A profile is the smallest thing that makes "run this agent
# on something else" a flag or a role binding (the yaml key keeps its name):
#
#   profiles:                  (worker_profiles: before the rename, still read)
#     default:  { runtime: omp,      model: gpt-5.6-sol }
#     astra:    { runtime: codex,    model: gpt-6-astra, thinking: xhigh }
#     deepseek: { runtime: omp,      model: deepseek/deepseek-v4-flash,
#                 fallback: openrouter/deepseek/deepseek-v4.1-flash }
#
#   cel agent start solo --product p --profile astra
#
# Two behaviours are worth knowing about before reading the code:
#
# FALLBACK IS ABOUT REACHABILITY, NOT QUALITY. `fallback:` names the same model
# reached a different way (a direct provider API vs an aggregator). It is used
# only when the primary's provider has no credential on this box, and that is
# decided BEFORE the pane spawns - because the alternative is an agent that
# starts, prints an auth error and idles, which from the outside is
# indistinguishable from an agent thinking hard.
#
# THE LEVEL IS CLAMPED, NOT PASSED THROUGH. Runtimes accept different ladders
# (claude has no `minimal`, codex has no `off`), so a level outside a runtime's
# set is walked DOWN to the strongest one it does accept rather than handed
# over to be rejected at launch.
[ -n "${_CEL_PROFILES:-}" ] && return 0
_CEL_PROFILES=1
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/manifest.sh
. "${BASH_SOURCE[0]%/*}/manifest.sh"
# shellcheck source=lib/quota.sh
. "${BASH_SOURCE[0]%/*}/quota.sh"
# shellcheck source=lib/gateway.sh
. "${BASH_SOURCE[0]%/*}/gateway.sh"

# shellcheck source=lib/yaml.sh
. "${BASH_SOURCE[0]%/*}/yaml.sh"

profile_names() { _yqr_ws -r "$_WS_PROFILES | keys_unsorted[]" "$1"; }

# Which profile a role launches on when nobody passes --profile.
#
# This exists because THE ROLES THAT MOST NEED A FIXED MODEL ARE THE ONES
# NOBODY LAUNCHES BY HAND: the product agents come up from the layout or the
# steward. A per-launch flag for those is really an instruction to an agent,
# and agents forget. Keyed by the same role names cel agent start takes -
# orchestrator, solo, reviewer, direct.
role_profile() { # <wsdir> <role>
  _yqr_ws -r --arg r "$2" '.role_profiles[$r] // "" | tostring' "$1"
}

# The same binding, narrowed to one product or repo. A workspace's products are
# not alike: the one under active research wants a different orchestrator from
# the one grinding through well-specified work. Without this the only choices
# were to re-point EVERY product agent in the workspace or to pass --profile by
# hand at each launch - and a flag nobody is there to type is the exact thing
# role bindings exist to avoid.
#
# Resolution order, strongest first: a products[] entry whose name is $3, then
# a repos[] entry whose name is $3, then the workspace's own role_profiles.
# Products come first because a product agent is launched per PRODUCT - its
# name is a product name, and a repo that happens to share it must not steal
# the binding.
#   products:
#     - name: bundle
#       role_profiles: { orchestrator: deep-model }
#   repos:
#     - name: widget
#       role_profiles: { orchestrator: deep-model }
role_profile_for() { # <wsdir> <role> [name]
  if [ -n "${3:-}" ]; then
    local p
    p="$(_yqr_ws -r --arg n "$3" --arg r "$2" \
      '((.products // [] | map(select(.name == $n))[0].role_profiles[$r])
        // (.repos // [] | map(select(.name == $n))[0].role_profiles[$r])
        // "") | tostring' \
      "$1")"
    [ -n "$p" ] && { printf '%s' "$p"; return 0; }
  fi
  role_profile "$1" "$2"
}

profile_get() { # <wsdir> <name> <key>
  _yqr_ws -r --arg n "$2" --arg k "$3" "$_WS_PROFILES"'[$n][$k] // "" | tostring' "$1"
}

profile_exists() { # <wsdir> <name>
  [ "$(_yqr_ws -r --arg n "$2" "$_WS_PROFILES"' | has($n)' "$1")" = "true" ]
}

# The workspace's default reasoning level, else the plane's (agents.yaml
# defaults.thinking). Never empty: every launch gets a level unless the runtime
# has no way to take one.
ws_thinking() { # <wsdir>
  local t; t="$(_wsy "$1" '.thinking')"
  [ -n "$t" ] || t="$(manifest_default thinking)"
  printf '%s' "${t:-high}"
}

# Leading segment of an explicit `provider/model` id; empty for a bare model
# name, which means "whatever provider the runtime is already signed in to".
profile_provider() { # <model>
  case "$1" in */*) printf '%s' "${1%%/*}" ;; *) : ;; esac
}

# Is this provider's credential present in the WORKSPACE environment? The keys
# live in the workspace's gitignored env.local, not in cel's own shell, so the
# check has to load that environment - in a subshell, so nothing leaks into the
# caller and no key is ever printed.
profile_provider_ready() { # <wsdir> <provider>
  local p="$2" key
  [ -n "$p" ] || return 0                       # no provider named: runtime decides
  [ "$(provider_get "$p" auth)" = "cli" ] && return 0
  key="$(provider_get "$p" key_env)"
  [ -n "$key" ] || return 0                     # provider unknown to us: assume fine
  ( set +u
    eval "$(ws_env_exports "$1" 2>/dev/null)" >/dev/null 2>&1
    [ -n "${!key:-}" ] )
}

# Canonical ladder, weakest first. A runtime's own `levels` is a subset of it.
_PROFILE_LADDER="off minimal low medium high xhigh max"

_profile_ladder_index() { # <level> -> index, or empty when off-ladder (e.g. `auto`)
  local i=0 l
  for l in $_PROFILE_LADDER; do
    [ "$l" = "$1" ] && { printf '%s' "$i"; return 0; }
    i=$((i+1))
  done
  return 1
}

# The strongest level this runtime accepts that is no stronger than the one
# asked for; if it accepts nothing that weak, its weakest. Prints nothing when
# the request cannot be expressed at all, and the caller then omits the flag.
profile_clamp() { # <runtime> <level>
  local rt="$1" want="$2" have wi li best="" best_i=-1 low="" low_i=99
  mapfile -t have < <(agent_thinking_levels "$rt")
  [ "${#have[@]}" -gt 0 ] || return 1
  local l
  for l in "${have[@]}"; do [ "$l" = "$want" ] && { printf '%s' "$want"; return 0; }; done
  wi="$(_profile_ladder_index "$want")" || return 1   # off-ladder request
  for l in "${have[@]}"; do
    li="$(_profile_ladder_index "$l")" || continue    # skip the runtime's own `auto`
    if [ "$li" -le "$wi" ] && [ "$li" -gt "$best_i" ]; then best="$l"; best_i="$li"; fi
    if [ "$li" -lt "$low_i" ]; then low="$l"; low_i="$li"; fi
  done
  printf '%s' "${best:-$low}"
}

# Resolves a profile to what will actually be launched. Sets, for the caller:
#   PROFILE_RUNTIME  the CLI to start
#   PROFILE_MODEL    the model id ("" = the runtime's own default)
#   PROFILE_THINKING the requested level, before per-runtime clamping
#   PROFILE_NOTE     one line for logs/ledger, e.g. "fallback: DEEPSEEK_API_KEY unset"
#   PROFILE_VIA      "gateway" when the model is reached through the box's
#                    auth-gateway rather than a provider directly
#   PROFILE_TOOLS    the profile's `tools:` as the runtime's tools flag takes
#                    it (profile_tools), or empty
# Fails only for a profile that does not exist; everything else degrades with a
# warning, because refusing to start an agent is worse than starting a slower one.
profile_resolve() { # <wsdir> <name> [<default-runtime>]
  local d="$1" name="$2" rt_default="${3:-}"
  PROFILE_WSDIR="$d"
  PROFILE_RUNTIME=""; PROFILE_MODEL=""; PROFILE_THINKING=""; PROFILE_NOTE=""; PROFILE_VETO=""; PROFILE_VIA=""; PROFILE_TOOLS=""
  # The profile's pool: and overflow: (box pool names, so usually set in
  # workspace.local.yaml), read only once pools are applied (_profile_gateway_pool).
  # PROFILE_POOL_WS is the launch's workspace - the one the map names a pool for.
  PROFILE_POOL_WANT="" PROFILE_OVERFLOW_WANT="" PROFILE_POOL_SOURCE="profile $name pool:" PROFILE_POOL_WS=""
  if gateway_pools_applied; then
    PROFILE_POOL_WANT="$(profile_get "$d" "$name" pool)"; PROFILE_OVERFLOW_WANT="$(profile_get "$d" "$name" overflow)"
    PROFILE_POOL_WS="$(ws_name "$d")"
  fi
  profile_exists "$d" "$name" \
    || die "no profile '$name' in $(ws_name "$d")/workspace.yaml profiles (have: $(profile_names "$d" | tr '\n' ' '))"

  PROFILE_RUNTIME="$(profile_get "$d" "$name" runtime)"
  [ -n "$PROFILE_RUNTIME" ] || PROFILE_RUNTIME="$rt_default"
  [ -n "$PROFILE_RUNTIME" ] || die "profile '$name' names no runtime and no default applies"
  # A tools: the runtime cannot take, or an entry that is not one, refuses the
  # launch by name (cel agent start dies on the veto; cel profiles prints it).
  local tools_why
  if tools_why="$(profile_tools "$d" "$name" "$PROFILE_RUNTIME")"; then PROFILE_TOOLS="$tools_why"
  else PROFILE_VETO="$tools_why"; PROFILE_NOTE="VETOED: $tools_why"; c_err "profile $name: $tools_why"; fi

  PROFILE_MODEL="$(profile_get "$d" "$name" model)"
  PROFILE_VIA="$(profile_get "$d" "$name" via)"
  if [ "$PROFILE_VIA" = gateway ]; then
    _profile_gateway_route "$name" "$PROFILE_RUNTIME"
    return 0
  fi
  local fb; fb="$(profile_get "$d" "$name" fallback)"
  local prov; prov="$(profile_provider "$PROFILE_MODEL")"
  if [ -n "$PROFILE_MODEL" ] && ! profile_provider_ready "$d" "$prov"; then
    local key; key="$(provider_get "$prov" key_env)"
    if [ -n "$fb" ] && profile_provider_ready "$d" "$(profile_provider "$fb")"; then
      PROFILE_NOTE="fallback: $key unset, using $fb"
      c_warn "profile $name: $key is unset - falling back to $fb"
      PROFILE_MODEL="$fb"
    else
      PROFILE_NOTE="unreachable: $key unset"
      c_warn "profile $name: $key is unset and no reachable fallback - $PROFILE_MODEL will fail to authenticate (set it in $(ws_name "$d")/env.local; keys: $(provider_get "$prov" console))"
    fi
  fi

  PROFILE_THINKING="$(profile_get "$d" "$name" thinking)"
  [ -n "$PROFILE_THINKING" ] || PROFILE_THINKING="$(ws_thinking "$d")"

  # `isolated: true` on the profile means "use THIS workspace's credentials,
  # not whatever the runtime has stored". The name is per-workspace so two
  # workspaces never share a credential cache.
  PROFILE_ISOLATE=""
  [ "$(profile_get "$d" "$name" isolated)" = "true" ] && PROFILE_ISOLATE="cel-$(ws_name "$d")"

  # Isolation already guarantees the workspace key is the one used, so the
  # probe would only report a mismatch that no longer applies.
  [ -n "$PROFILE_ISOLATE" ] \
    || _profile_credential_check "$PROFILE_RUNTIME" "$(profile_provider "$PROFILE_MODEL")" "$d"

  _profile_quota_check "$d" "$name" "$fb"
}

# `tools:` - which tools the runtime enables, rendered as its agents.yaml
# `tools_flag` (pi's `--tools`; no other runtime declares one). A string
# (comma-separated) or a list; each entry is `+name` (added to the runtime's
# defaults) or `-name` (removed from them). A bare name is refused: to pi it
# replaces the whole tool set (read, bash, edit, write gone), and pi refuses
# bare names mixed with +/- at launch. Names only, never free-form arguments.
# Tool selection does not touch --extension: the inbox and guard extensions
# load either way (they register commands and event hooks, not tools). Prints
# the comma-joined value (nothing when unset); status 1 with the reason on
# stdout when the runtime takes no tools flag or an entry is bad.
profile_tools() { # <wsdir> <name> <runtime>
  local entries e out="" flag
  entries="$(_yqr_ws -r --arg n "$2" "$_WS_PROFILES"'[$n].tools // empty
    | if type == "array" then .[] elif type == "string" then split(",")[] else "<\(type)>" end
    | if type == "string" then gsub("^\\s+|\\s+$"; "") else "<\(type)>" end' "$1")" || entries="<unreadable>"
  [ -n "$entries" ] || return 0
  flag="$(agent_get "$3" tools_flag)"
  if [ -z "$flag" ]; then
    printf "profile '%s' sets tools:, which only pi takes (its --tools) - this profile runs %s" "$2" "$3"
    return 1
  fi
  while IFS= read -r e; do
    if ! [[ "$e" =~ ^[+-][a-z][a-z0-9_-]*$ ]]; then
      printf "profile '%s' tools entry '%s' is not +name or -name (lowercase letters, digits, _ and -): a bare name would replace pi's whole tool set" "$2" "$e"
      return 1
    fi
    out="$out${out:+,}$e"
  done <<<"$entries"
  printf '%s' "$out"
}

# `via: gateway` - the model is reached through this box's auth-gateway, which
# holds several subscriptions per provider and picks one per session key.
#
# Everything below the gateway is ITS business, not the plane's: there is no
# env key to check (the gateway mints the OAuth), no fallback provider to swap
# to, and no balance endpoint - the account table is `cel gateway status`.
# What IS the plane's business is the pair of ways this fails silently. A
# gateway that is down serves no models at all, and a credential the gateway
# has disabled vanishes from /v1/models entirely, so an agent sent there dies
# with "Unknown model" and looks from the outside like an agent thinking hard.
# Both are vetoes, decided here, before a pane spawns.
_profile_gateway_route() { # <profile name> [runtime]
  local name="$1"
  [ -n "$PROFILE_MODEL" ] || die "profile '$name' says via: gateway but names no model (gateway ids are <provider>/<model>)"
  PROFILE_THINKING="$(profile_get "$PROFILE_WSDIR" "$name" thinking)"
  [ -n "$PROFILE_THINKING" ] || PROFILE_THINKING="$(ws_thinking "$PROFILE_WSDIR")"
  PROFILE_ISOLATE=""
  _profile_gateway_route_model "$name" "${2:-}"
}

# The model's half of a gateway route: PROFILE_MODEL respelled the way the
# runtime's gateway provider lists it, PROFILE_GATEWAY_ACCOUNTS counted and
# PROFILE_VETO set when the route cannot serve it. Core takes this alone - it
# has no profile to read a thinking level from (lib/run.sh _run_core).
_profile_gateway_route_model() { # <name> [runtime]
  local name="$1"
  PROFILE_GATEWAY_ACCOUNTS=0 PROFILE_POOL_NOTE=""
  # The runtime is passed, not read from PROFILE_RUNTIME: the reviewer path
  # routes a pi reviewer while PROFILE_RUNTIME still names the profile's own.
  if [ "${2:-}" = claude ]; then
    _profile_gateway_route_claude "$name"
    return 0
  fi
  if gateway_codex_model_p "$PROFILE_MODEL"; then
    _profile_gateway_route_codex "$name" "${2:-pi}"
    return 0
  fi
  if [ "${2:-}" = omp ]; then
    _profile_gateway_route_omp "$name"
    return 0
  fi
  case "$PROFILE_MODEL" in
    ompgw/claude/*) PROFILE_MODEL="ompgw-claude/${PROFILE_MODEL#ompgw/claude/}" ;;
    ompgw/*|ompgw-claude/*) ;;
    *)
      local provider; provider="$(gateway_pi_provider_for_model "$PROFILE_MODEL")"
      if [ "$provider" = ompgw-claude ]; then
        PROFILE_MODEL="$provider/${PROFILE_MODEL#claude/}"
      else
        PROFILE_MODEL="$provider/$PROFILE_MODEL"
      fi
      ;;
  esac
  if ! gateway_installed; then
    PROFILE_VETO="no gateway on this box - cel gateway install"
  elif ! gateway_ready; then
    PROFILE_VETO="the gateway is not answering on $(gateway_url) - cel gateway status"
  elif [[ "$PROFILE_MODEL" == ompgw-claude/* ]] && gateway_pools_applied; then
    _profile_gateway_pool ompgw-claude || true
  else
    # The provider as the GATEWAY spells it: ompgw/openai-codex/gpt-5.5 is
    # three segments, and the account list is keyed by the middle one.
    local prov
    case "$PROFILE_MODEL" in
      ompgw-claude/*) prov=claude ;;
      ompgw/*) prov="${PROFILE_MODEL#ompgw/}"; prov="${prov%%/*}" ;;
      *) prov="${PROFILE_MODEL%%/*}" ;;
    esac
    PROFILE_GATEWAY_ACCOUNTS="$(gateway_usable_count "$prov" 2>/dev/null || printf 0)"
    [ "$PROFILE_GATEWAY_ACCOUNTS" -gt 0 ] 2>/dev/null \
      || PROFILE_VETO="the gateway has no usable $prov account (a disabled credential is not listed at all) - cel gateway login $prov"
  fi
  _profile_gateway_verdict "$name" "${PROFILE_POOL_NOTE:-via gateway ($PROFILE_GATEWAY_ACCOUNTS accounts usable)}"
  return 0
}

# ONCE POOLS ARE APPLIED (cel gateway pools --apply) a gateway Claude model is
# spelled with its pool, <provider>/<pool>/<id>: the gateway refuses an
# unprefixed claude id, so a launch that resolves to no pool is vetoed here,
# before a pane spawns. The pool is gateway_pool_for's, for PROFILE_POOL_WS (the
# launch's workspace): one spelled in the model, else PROFILE_POOL_WANT (the
# profile's pool:, core.pool or review.pool, which PROFILE_POOL_SOURCE names),
# else the box default - or the workspace's own pool when the map names one.
# Sets PROFILE_MODEL, PROFILE_GATEWAY_ACCOUNTS and PROFILE_POOL_NOTE, or
# PROFILE_VETO (rc 1).
_profile_gateway_pool() { # <provider: celgw|ompgw-claude>
  if ! gateway_pool_for "${PROFILE_POOL_WS:-}" "$PROFILE_MODEL" "${PROFILE_POOL_WANT:-}" "${PROFILE_OVERFLOW_WANT:-}" "${PROFILE_POOL_SOURCE:-}"; then
    PROFILE_VETO="$GATEWAY_POOL_VETO"
    return 1
  fi
  PROFILE_MODEL="$1/$GATEWAY_POOL/$(gateway_model_bare_id "$PROFILE_MODEL")"
  PROFILE_GATEWAY_ACCOUNTS="$GATEWAY_POOL_USABLE"
  PROFILE_POOL_NOTE="via gateway, pool $GATEWAY_POOL ($GATEWAY_POOL_FROM), overflow ${GATEWAY_POOL_OVERFLOW:--}, $GATEWAY_POOL_USABLE of $GATEWAY_POOL_SIZE accounts usable"
}

# PROFILE_NOTE for a gateway route: the veto, said on stderr too, or <note>.
_profile_gateway_verdict() { # <profile name> <note when admitted>
  if [ -n "$PROFILE_VETO" ]; then
    PROFILE_NOTE="VETOED: $PROFILE_VETO"
    c_err "profile $1: $PROFILE_VETO"
  else
    PROFILE_NOTE="$2"
  fi
}

# Codex through the gateway, for pi AND omp. The model is the
# profile's own, spelled the way the runtime's provider block lists it
# (`ompgw-codex/<id>` for pi, `celgw-codex/<id>` for omp) - the id the profile
# names is never swapped for a neighbour: an id the gateway does not publish is
# a veto BY NAME, and so is a vault with no Codex account. Codex accounts are
# not scoped or prefixed (that is the Claude pool's business), so no exclusion
# is consulted and no account is touched.
_profile_gateway_route_codex() { # <profile name> <pi|omp>
  local name="$1" rt="$2" id models
  id="$(gateway_codex_bare_id "$PROFILE_MODEL")"
  if [ "$rt" = omp ]; then PROFILE_MODEL="$GATEWAY_OMP_PROVIDER-codex/$id"; else PROFILE_MODEL="ompgw-codex/$id"; fi
  if ! gateway_installed; then
    PROFILE_VETO="no gateway on this box - cel gateway install"
  elif ! gateway_ready; then
    PROFILE_VETO="the gateway is not answering on $(gateway_url) - cel gateway status"
  else
    PROFILE_GATEWAY_ACCOUNTS="$(gateway_usable_count codex 2>/dev/null || printf 0)"
    if ! [ "$PROFILE_GATEWAY_ACCOUNTS" -gt 0 ] 2>/dev/null; then
      PROFILE_VETO="the gateway has no usable codex account (a disabled credential is not listed at all) - cel gateway login codex"
    elif ! models="$(gateway_models_json)" \
        || ! jq -e --arg m "$id" '[.data[]? | select(.id == $m)] | length > 0' <<<"$models" >/dev/null 2>&1; then
      PROFILE_VETO="the gateway does not publish $id (its Codex catalog: cel gateway status; ids are never substituted)"
    fi
  fi
  _profile_gateway_verdict "$name" "via gateway ($PROFILE_GATEWAY_ACCOUNTS accounts usable)"
  return 0
}

# omp through the gateway: omp's `celgw` provider (models.yml) and
# the gateway's omp-PREFIXED id, served only by the scoped pool - see
# lib/gateway.sh "the omp provider". The model is the profile's model, never
# a substitute: no prefixed id for it is a veto by name. Claude only, because
# only claude accounts are scoped.
_profile_gateway_route_omp() { # <profile name>
  local name="$1" id spelled="$PROFILE_MODEL"
  id="$(gateway_omp_bare_id "$PROFILE_MODEL")"
  PROFILE_MODEL="$GATEWAY_OMP_PROVIDER/$GATEWAY_OMP_PREFIX/$id"
  local models
  case "${id##*/}" in
    claude-*) ;;
    *) PROFILE_VETO="omp via gateway serves claude models only (got '$id')" ;;
  esac
  if [ -n "$PROFILE_VETO" ]; then :
  elif ! gateway_installed; then
    PROFILE_VETO="no gateway on this box - cel gateway install"
  elif ! gateway_ready; then
    PROFILE_VETO="the gateway is not answering on $(gateway_url) - cel gateway status"
  elif gateway_pools_applied; then
    # celgw/<pool>/<id>; the omp-scope pool is what pools replace
    PROFILE_MODEL="$spelled"
    if _profile_gateway_pool "$GATEWAY_OMP_PROVIDER" \
        && { ! models="$(_gateway_models_json_raw)" \
             || ! jq -e --arg m "${PROFILE_MODEL#"$GATEWAY_OMP_PROVIDER"/}" '[.data[]? | select(.id == $m)] | length > 0' <<<"$models" >/dev/null 2>&1; }; then
      PROFILE_VETO="the gateway does not publish ${PROFILE_MODEL#"$GATEWAY_OMP_PROVIDER"/} (cel gateway pools --check)"
    fi
  elif [[ "$id" == */* ]]; then
    PROFILE_VETO="omp via gateway serves claude models only (got '$id')"
  elif ! gateway_omp_scope_plan >/dev/null 2>&1; then
    PROFILE_VETO="no gateway.omp_exclude configured - the omp pool would include the personal account (set it, then cel gateway omp-scope --apply)"
  elif ! gateway_omp_scope_check >/dev/null 2>&1; then
    PROFILE_VETO="an excluded account carries the '$GATEWAY_OMP_PREFIX' prefix - cel gateway omp-scope --apply"
  else
    PROFILE_GATEWAY_ACCOUNTS="$(gateway_omp_scoped_count 2>/dev/null || printf 0)"
    if ! [ "$PROFILE_GATEWAY_ACCOUNTS" -gt 0 ] 2>/dev/null; then
      PROFILE_VETO="no claude account carries the '$GATEWAY_OMP_PREFIX' prefix - cel gateway omp-scope --apply"
    elif ! models="$(_gateway_models_json_raw)" \
        || ! jq -e --arg m "$GATEWAY_OMP_PREFIX/$id" '[.data[]? | select(.id == $m)] | length > 0' <<<"$models" >/dev/null 2>&1; then
      PROFILE_VETO="the gateway does not publish $GATEWAY_OMP_PREFIX/$id (cel gateway omp-scope --check)"
    fi
  fi
  _profile_gateway_verdict "$name" "${PROFILE_POOL_NOTE:-via gateway ($PROFILE_GATEWAY_ACCOUNTS accounts in the omp pool)}"
  return 0
}

# CLAUDE CODE THROUGH THE GATEWAY. Claude Code has no provider list: it
# takes one --model id and reads its base URL and key from its environment, so
# the route is a bare claude id (what a gateway with no pools serves today) or
# <pool>/<id> once pools are applied - never a provider prefix. A pool spelled
# in the model is refused until pools apply, as a reviewer's is (#559). Once
# applied the pool is gateway_pool_for's; no pool resolves is a veto by name.
_profile_gateway_route_claude() { # <profile name>
  local name="$1" spelled="$PROFILE_MODEL" id="" pool="" models
  case "$spelled" in
    claude-*) id="$spelled" ;;
    */claude-*) pool="${spelled%%/*}"; id="${spelled#*/}" ;;
    *) PROFILE_VETO="claude via gateway serves claude models only (got '$spelled')" ;;
  esac
  if [ -z "$PROFILE_VETO" ] && ! gateway_installed; then
    PROFILE_VETO="no gateway on this box - cel gateway install"
  elif [ -z "$PROFILE_VETO" ] && ! gateway_ready; then
    PROFILE_VETO="the gateway is not answering on $(gateway_url) - cel gateway status"
  elif [ -z "$PROFILE_VETO" ] && gateway_pools_applied; then
    if gateway_pool_for "${PROFILE_POOL_WS:-}" "$spelled" "${PROFILE_POOL_WANT:-}" "${PROFILE_OVERFLOW_WANT:-}" "${PROFILE_POOL_SOURCE:-}"; then
      PROFILE_MODEL="$GATEWAY_POOL/$id"
      PROFILE_GATEWAY_ACCOUNTS="$GATEWAY_POOL_USABLE"
      PROFILE_POOL_NOTE="via gateway, pool $GATEWAY_POOL ($GATEWAY_POOL_FROM), $GATEWAY_POOL_USABLE of $GATEWAY_POOL_SIZE accounts usable"
    else
      PROFILE_VETO="$GATEWAY_POOL_VETO"
    fi
  elif [ -z "$PROFILE_VETO" ]; then
    if [ -n "$pool" ]; then
      PROFILE_VETO="$spelled names pool '$pool', but pools are not applied on this gateway yet (cel gateway pools --apply) - name no pool, or apply"
    else
      PROFILE_MODEL="$id"
      PROFILE_GATEWAY_ACCOUNTS="$(gateway_usable_count claude 2>/dev/null || printf 0)"
      [ "$PROFILE_GATEWAY_ACCOUNTS" -gt 0 ] 2>/dev/null \
        || PROFILE_VETO="the gateway has no usable claude account (a disabled credential is not listed at all) - cel gateway login claude"
    fi
  fi
  # The gateway must publish the id it will be sent, or the launch dies with
  # "Unknown model" and looks like an agent thinking hard. [1m] is Claude Code's
  # own mark for the long context, which it takes off before it asks: once pools
  # apply an alias that carries it is launched as an id that does.
  if [ -z "$PROFILE_VETO" ]; then
    id="$PROFILE_MODEL"; ! gateway_pools_applied || id="${id%"[1m]"}"
    models="$(_gateway_models_json_raw)" \
      && jq -e --arg m "$id" '[.data[]? | select(.id == $m)] | length > 0' <<<"$models" >/dev/null 2>&1 \
      || PROFILE_VETO="the gateway does not publish $PROFILE_MODEL (cel gateway status)"
  fi
  _profile_gateway_verdict "$name" "${PROFILE_POOL_NOTE:-via gateway ($PROFILE_GATEWAY_ACCOUNTS accounts usable)}"
}

# QUOTA PREFLIGHT. A provider that is running dry is vetoed before the pane
# spawns. If the profile declares a fallback on a DIFFERENT provider that is
# not also dry, the route swaps and says so; otherwise PROFILE_VETO carries
# the refusal for the caller (cel agent start) to die on - `cel profiles` prints it
# instead, so a dead account never breaks the listing. Unknown balance never
# vetoes: an unavailable balance endpoint must not stop work.
#
# A veto swaps ROUTE, never reasoning class. Silently dropping the thinking
# level to stretch a budget would trade a visible refusal for invisible
# worse work; if the money is not there, the answer is to say so.
_profile_quota_check() { # <wsdir> <name> <fallback-model>
  [ "${CEL_NO_QUOTA_PROBE:-0}" = 1 ] && return 0
  local d="$1" name="$2" fb="$3"
  local prov; prov="$(profile_provider "$PROFILE_MODEL")"
  [ -n "$prov" ] || return 0
  local rem; rem="$(quota_remaining "$prov" "$d")"
  if [ "$rem" = unknown ]; then
    [ -n "$(provider_balance "$prov" url)" ] && c_warn "profile $name: could not read $prov balance - proceeding on that provider without a quota check"
    return 0
  fi
  quota_vetoed "$prov" "$rem" || return 0
  local floor; floor="$(provider_balance "$prov" floor)"
  local fprov=""; [ -n "$fb" ] && fprov="$(profile_provider "$fb")"
  if [ -n "$fb" ] && [ -n "$fprov" ] && [ "$fprov" != "$prov" ] && profile_provider_ready "$d" "$fprov"; then
    local frem; frem="$(quota_remaining "$fprov" "$d")"
    if ! quota_vetoed "$fprov" "$frem"; then
      c_warn "profile $name: $prov balance $rem is below its floor of $floor - routing via $fb instead"
      PROFILE_NOTE="${PROFILE_NOTE:+$PROFILE_NOTE; }vetoed: $prov balance $rem below floor $floor; using $fb"
      PROFILE_MODEL="$fb"
      return 0
    fi
  fi
  PROFILE_VETO="$prov balance is $rem $(provider_balance "$prov" unit), below its floor of $floor - an agent sent there would die mid-flight. Top up at $(provider_get "$prov" console), or point the profile at another provider."
  PROFILE_NOTE="${PROFILE_NOTE:+$PROFILE_NOTE; }VETOED: $prov balance $rem below floor $floor"
  c_err "profile $name: $PROFILE_VETO"
}

# Does the runtime actually intend to use the workspace's credential?
#
# "The env var is set" is NOT the same as "this account gets billed". omp keeps
# its own credential vault and that vault beats the environment outright, so a
# key exported from env.local can be silently ignored - and the workspace's
# traffic billed to whichever account omp holds, while a check of the
# variable reports the route reachable.
#
# Keys are compared by HASH and never printed, and a mismatch is a warning
# rather than a refusal: the run may well be what you wanted, but you should
# know whose credit it is spending before an agent starts.
_profile_credential_check() { # <runtime> <provider> <wsdir>
  local rt="$1" prov="$2" d="$3" probe wskey rtkey
  # The probe shells out to the runtime and reads a real credential store, so
  # it is opt-out-able: tests must not depend on which accounts this box
  # happens to be signed in to.
  [ "${CEL_NO_CREDENTIAL_PROBE:-0}" = 1 ] && return 0
  [ -n "$prov" ] || return 0
  probe="$(agent_get "$rt" credential_probe)"
  [ -n "$probe" ] || return 0
  local keyenv; keyenv="$(provider_get "$prov" key_env)"
  [ -n "$keyenv" ] || return 0

  wskey="$( set +u; eval "$(ws_env_exports "$d" 2>/dev/null)" >/dev/null 2>&1; printf '%s' "${!keyenv:-}" )"
  [ -n "$wskey" ] || return 0
  rtkey="$($probe "$prov" 2>/dev/null | tr -d '\r\n')"
  [ -n "$rtkey" ] || return 0
  [ "$wskey" != "$rtkey" ] || return 0

  PROFILE_NOTE="${PROFILE_NOTE:+$PROFILE_NOTE; }credential mismatch: $rt uses its own $prov credential, not $keyenv"
  c_err "$rt will NOT use this workspace's $keyenv for '$prov' - it has its own stored credential and that wins."
  c_err "  a different account will be billed. Either point the runtime's vault at the workspace key, or launch it with an isolated profile so the environment is used."
}

# Renders the tools, model and thinking flags for a runtime into the
# PROFILE_ARGS array. Empty for a runtime with no model_flag and no thinking
# block, so a caller can always splice it in unconditionally.
profile_launch_args() { # <runtime> <model> <thinking> [isolate-name] [tools]
  local rt="$1" model="$2" want="$3" iso="${4:-}" tools="${5:-}" flag strategy level
  PROFILE_ARGS=()

  # A profile's tools: (profile_tools, already validated against the
  # profile's runtime). A launch whose runtime changed since takes none.
  if [ -n "$tools" ]; then
    flag="$(agent_get "$rt" tools_flag)"
    [ -n "$flag" ] || die "cel agent start: the profile's tools: ($tools) is pi's --tools - runtime $rt takes no tools flag"
    PROFILE_ARGS+=("$flag" "$tools")
  fi

  # Native OpenCode v2 has no top-level model/thinking flags. Its admitted
  # scoped config owns the exact model object and medium base/variant settings;
  # keep the profile metadata intact for every generic consumer.
  [ "$rt" != opencode ] || return 0

  # ISOLATION: run the CLI under a profile with no credential vault of its own,
  # so it falls back to the environment - i.e. to the workspace's env.local.
  # This is the only way to make a workspace's key authoritative for a runtime
  # that otherwise prefers its own stored credentials, and it leaves the
  # personal credentials that runtime uses interactively completely alone.
  # Only worth it for providers keyed from env.local: an isolated profile has
  # no OAuth either, so a profile relying on a CLI sign-in must NOT set it.
  if [ -n "$iso" ]; then
    flag="$(agent_get "$rt" isolated_profile_flag)"
    if [ -n "$flag" ]; then
      PROFILE_ARGS+=("$flag" "$iso")
    else
      c_warn "runtime $rt has no isolated-profile flag - it will use its own stored credentials, not this workspace's"
    fi
  fi

  if [ -n "$model" ]; then
    flag="$(agent_model_flag "$rt")"
    if [ -n "$flag" ]; then
      PROFILE_ARGS+=("$flag" "$model")
    else
      c_warn "runtime $rt takes no model flag - ignoring model '$model' (agents.yaml declares no model_flag)"
    fi
  fi

  [ -n "$want" ] || return 0
  strategy="$(agent_thinking "$rt" strategy)"
  if [ -z "$strategy" ]; then
    # Not a warning on every launch: plenty of runtimes simply carry the level
    # in their own config, and saying so each time trains people to ignore it.
    return 0
  fi
  level="$(profile_clamp "$rt" "$want")" || return 0
  [ -n "$level" ] || return 0
  [ "$level" = "$want" ] || c_warn "runtime $rt does not accept thinking '$want' - using '$level'"
  case "$strategy" in
    flag)   PROFILE_ARGS+=("$(agent_thinking "$rt" flag)" "$level") ;;
    # Deliberately UNQUOTED. codex parses the value as TOML and falls back to
    # the raw string when that fails, so `key=high` and `key="high"` mean the
    # same thing to it - but this argument is typed into a shell pane by herdr
    # on its way to the CLI, and the bare form has nothing for a quoting layer
    # to mangle.
    config) PROFILE_ARGS+=(-c "$(agent_thinking "$rt" key)=$level") ;;
    *)      c_warn "runtime $rt: unknown thinking strategy '$strategy'" ;;
  esac
}

cmd_profiles() { # [name] - the profiles agent launches can use, and the role bindings
  local wsdir; wsdir="$(ws_current)" \
    || die_err "cel profiles: not inside a workspace (cd into one)"
  local names; mapfile -t names < <(profile_names "$wsdir")
  if [ "${#names[@]}" -eq 0 ]; then
    c_warn "workspace '$(ws_name "$wsdir")' declares no profiles"
    printf '\nAdd them to %s/workspace.yaml:\n\n' "$wsdir"
    cat <<'EOS'
  thinking: high            # default reasoning level for every launch
  profiles:
    default: { runtime: omp, model: gpt-5.6-sol }
    astra:   { runtime: codex, model: gpt-6-astra, thinking: xhigh }
EOS
    return 0
  fi

  local n PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ARGS PROFILE_ISOLATE PROFILE_VETO
  local PROFILE_VIA PROFILE_WSDIR PROFILE_GATEWAY_ACCOUNTS PROFILE_TOOLS
  printf '%s (default thinking: %s)\n\n' "$(ws_name "$wsdir")" "$(ws_thinking "$wsdir")"
  for n in "${names[@]}"; do
    [ $# -eq 0 ] || [ "$n" = "$1" ] || continue
    profile_resolve "$wsdir" "$n" 2>/dev/null
    profile_launch_args "$PROFILE_RUNTIME" "$PROFILE_MODEL" "$PROFILE_THINKING" "${PROFILE_ISOLATE:-}" "${PROFILE_TOOLS:-}" 2>/dev/null
    local bal="" bp; bp="$(profile_provider "$PROFILE_MODEL")"
    if [ -n "$bp" ] && [ -n "$(provider_balance "$bp" url)" ]; then
      bal="$(quota_remaining "$bp" "$wsdir")"; [ "$bal" = unknown ] || bal="$(printf '%.2f' "$bal")"
      bal="  [$bp: $bal $(provider_balance "$bp" unit) left]"
    fi
    # A name present in BOTH files takes its whole body from local (see the
    # `+` merge in _ws_effective_json) - so "present in local" is the right
    # test for provenance, not "absent from base".
    local origin=""
    if [ -f "$wsdir/workspace.local.yaml" ] \
      && [ "$(_yqr -r --arg n "$n" "$_WS_PROFILES"' | has($n)' "$wsdir/workspace.local.yaml")" = "true" ]; then
      origin="  (local)"
    fi
    printf '  %-12s %-9s %s%s%s\n' "$n" "$PROFILE_RUNTIME" "${PROFILE_MODEL:-<runtime default>}" "$bal" "$origin"
    local for_; for_="$(profile_get "$wsdir" "$n" for)"
    [ -z "$for_" ] || printf '  %-12s for: %s\n' "" "$for_"
    [ -z "$PROFILE_TOOLS" ] || printf '  %-12s tools: %s\n' "" "$PROFILE_TOOLS"
    printf '  %-12s %s\n' "" "launch: ${PROFILE_ARGS[*]}"
    [ -z "$PROFILE_NOTE" ] || printf '  %-12s %s\n' "" "$PROFILE_NOTE"
  done

  # Which roles are BOUND to a profile - the part that applies without anyone
  # typing a flag, and therefore the part worth showing unprompted.
  local role bound any=0
  for role in orchestrator solo lead reviewer qa direct; do
    bound="$(role_profile "$wsdir" "$role")"
    [ -n "$bound" ] || continue
    [ "$any" -eq 1 ] || { printf '\nbound by role (no --profile needed):\n'; any=1; }
    local rorigin=""
    if [ -f "$wsdir/workspace.local.yaml" ] \
      && [ "$(_yqr -r --arg r "$role" '.role_profiles[$r] // "" | tostring' "$wsdir/workspace.local.yaml")" = "$bound" ]; then
      rorigin="  (local)"
    fi
    printf '  %-12s -> %s%s\n' "$role" "$bound" "$rorigin"
  done
  [ "$any" -eq 1 ] || printf '\nNo role_profiles: bindings - every role uses runtime: + the default level.\n'

  printf '\nOverride once: cel agent start solo --product <p> --profile <name>\n'
}
