# shellcheck shell=bash
# cel subagents - task-class models for subagents, per workspace.
#
# A subagent is a helper an agent starts mid-task. Cheap work (searching, commit
# messages) and hard work (planning, a second opinion) should not cost the same,
# so a task CLASS names a model: one box default, and per-workspace overrides, in
# the box config's `subagents:` section:
#
#   subagents:
#     scout: claude-haiku-5-5          the box default for a class
#     plan: claude-fable-5:auto
#     alpha.scout: claude-sonnet-5-5     a workspace's own override: <workspace>.<class>
#
# A model is a Claude id (a thinking suffix such as :auto is kept). Every launch
# writes the workspace's class models into the runtime's own subagent setting
# with the workspace's pool prefix, so a subagent bills its parent's pool: omp's
# modelRoles (lib/run.sh _run_subagent_overlay_args) and Claude Code's subagent
# env (_run_claude_settings). Pi subagents use their parent's model, which is
# already the pool's; per-class Pi models are not offered.
#
#   cel subagents list [--json]                     classes, defaults, each workspace's models
#   cel subagents check [--json]                    every effective model is served in its pool
#   cel subagents set <class> <model> [--ws <ws>] [--check] [--json]
#                                                   owner only; validated first, nothing written when refused
#   cel subagents unset <class> [--ws <ws>] [--check] [--json]
#                                                   owner only; takes a model back out
#   cel subagents spend [--json]                    spend per class, or why it cannot be told
[ -n "${_CEL_SUBAGENTS:-}" ] && return 0
_CEL_SUBAGENTS=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/config.sh
. "${BASH_SOURCE[0]%/*}/config.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/gateway.sh
. "${BASH_SOURCE[0]%/*}/gateway.sh"
# shellcheck source=lib/decide.sh
. "${BASH_SOURCE[0]%/*}/decide.sh"

_SUB_JSON=0
# class | label | what it is for | omp's modelRoles name for it
SUBAGENT_CLASSES=(
  "scout|Scouting and search|Searching and reading code|smol"
  "routine|Routine tasks|Routine edits and everyday subagent work|task"
  "plan|Planning|Planning a change before it is made|plan"
  "review|Review or second opinion|A second opinion on work|advisor"
  "quick|Tiny jobs|Commit messages and other tiny jobs|tiny"
  "vision|Vision|Reading screenshots and images|vision"
)

subagent_class_ids() { local c; for c in "${SUBAGENT_CLASSES[@]}"; do printf '%s\n' "${c%%|*}"; done; }
subagent_omp_role() { # <class> -> omp's role name
  local c; for c in "${SUBAGENT_CLASSES[@]}"; do [ "${c%%|*}" = "$1" ] && { printf '%s' "${c##*|}"; return 0; }; done; return 1
}
_sub_classes_json() {
  local c id label help role
  for c in "${SUBAGENT_CLASSES[@]}"; do
    IFS='|' read -r id label help role <<<"$c"
    jq -nc --arg i "$id" --arg l "$label" --arg h "$help" --arg r "$role" '{id: $i, label: $l, help: $h, omp_role: $r}'
  done | jq -sc .
}

# The box default for a class, or a workspace's override; empty when unset.
# A key is read by name, never as a path: an override's key <ws>.<class> has a dot in it.
_sub_cfg() { # <key>
  local f v; f="$(cel_config_file)"
  [ -f "$f" ] || return 0
  v="$(yq -r --arg k "$1" '.subagents[$k] // ""' "$f" 2>/dev/null || true)"
  [ "$v" = null ] || printf '%s' "$v"
}
subagent_model_default() { _sub_cfg "$1"; }
subagent_model_override() { _sub_cfg "$1.$2"; } # <ws> <class>

# <ws> -> {class: model} for every class that has one: the workspace's override, else the box default.
subagent_models_for() {
  local c id out="{}" m
  while IFS= read -r id; do
    m=""
    [ "$1" = - ] || [ -z "$1" ] || m="$(subagent_model_override "$1" "$id")"
    [ -n "$m" ] || m="$(subagent_model_default "$id")"
    [ -z "$m" ] || out="$(jq -c --arg k "$id" --arg v "$m" '. + {($k): $v}' <<<"$out")"
  done < <(subagent_class_ids)
  printf '%s' "$out"
}

_sub_die() { # <message> - one JSON line with --json (on fd 7), else stderr; exit 1
  if [ "$_SUB_JSON" = 1 ]; then jq -nc --arg m "$1" '{ok: false, message: $m}' >&7; else printf '%s\n' "$1" >&2; fi
  exit 1
}

# A model spelling is a Claude id with an optional :thinking suffix.
_sub_model_shape() { [[ "$1" =~ ^claude-[a-z0-9.-]+(:[a-z]+)?$ ]]; }

# Is <model> served by the gateway in <ws>'s pool? rc 0, or rc 1 with SUB_WHY saying why.
SUB_WHY=""
_sub_served() { # <ws|-> <model>
  local ws="$1" model="$2" bare models id pool="" js
  SUB_WHY=""
  bare="$(gateway_model_bare_id "${model%%:*}")"
  models="$(_gateway_models_json_raw 2>/dev/null)" || { SUB_WHY="the gateway's models could not be read, so $bare cannot be checked (cel gateway status)"; return 1; }
  if gateway_pools_applied && [ "$ws" = core ]; then
    # core launches on core.pool, else gateway.default_pool, and takes the box default for each class
    pool="$(cel_config_get core pool)"; [ -n "$pool" ] || pool="$(cel_config_get gateway default_pool)"
    [ -n "$pool" ] || { SUB_WHY="core has no pool (core.pool, or gateway.default_pool), so $bare is served to it by none (cel gateway pools --check)"; return 1; }
    jq -e --arg m "$pool/$bare" '[.data[]? | select(.id == $m)] | length > 0' <<<"$models" >/dev/null 2>&1 \
      || { SUB_WHY="the gateway does not serve $bare in pool $pool, core's pool (cel gateway status)"; return 1; }
  elif gateway_pools_applied && [ "$ws" != - ]; then
    js="$(gateway_pools_json 2>/dev/null)" || { SUB_WHY="gateway.pools could not be read"; return 1; }
    pool="$(jq -r --arg w "$ws" '[.workspaces[] | select(.name == $w) | .pool // empty][0] // empty' <<<"$js")"
    [ -n "$pool" ] || { SUB_WHY="workspace $ws has no pool, so $bare is served to it by none (cel gateway pools --check)"; return 1; }
    id="$pool/$bare"
    jq -e --arg m "$id" '[.data[]? | select(.id == $m)] | length > 0' <<<"$models" >/dev/null 2>&1 \
      || { SUB_WHY="the gateway does not serve $bare in pool $pool, the pool of workspace $ws (cel gateway status)"; return 1; }
  else
    jq -e --arg m "$bare" '[.data[]? | select(.id == $m or .id == "omp/" + $m)] | length > 0' <<<"$models" >/dev/null 2>&1 \
      || { SUB_WHY="the gateway does not serve $bare (cel gateway status)"; return 1; }
  fi
  return 0
}

_sub_workspaces() { registry_names 2>/dev/null || true; }

# Every effective class model is checked in the pool of each workspace it reaches. One line per refusal,
# naming the class, the model and the workspace. rc 1 when any is refused.
_sub_check_all() { # -> lines on stdout
  local ws id m rc=0
  while IFS= read -r id; do
    m="$(subagent_model_default "$id")"
    if [ -n "$m" ] && ! _sub_model_shape "$m"; then printf 'subagents.%s: %s is not a Claude model id (claude-<name>, with an optional :thinking suffix)\n' "$id" "$m"; rc=1; fi
  done < <(subagent_class_ids)
  # core takes the box default of each class, in core's own pool
  while IFS=$'\t' read -r id m; do
    [ -n "$id" ] && _sub_model_shape "$m" || continue
    _sub_served core "$m" || { printf 'class %s: %s - %s\n' "$id" "$m" "$SUB_WHY"; rc=1; }
  done < <(subagent_models_for - | jq -r 'to_entries[] | "\(.key)\t\(.value)"')
  while IFS= read -r ws; do
    [ -n "$ws" ] || continue
    while IFS= read -r id; do
      m="$(subagent_model_override "$ws" "$id")"
      if [ -n "$m" ] && ! _sub_model_shape "$m"; then printf 'subagents.%s.%s: %s is not a Claude model id\n' "$ws" "$id" "$m"; rc=1; fi
    done < <(subagent_class_ids)
    while IFS=$'\t' read -r id m; do
      [ -n "$id" ] || continue
      _sub_model_shape "$m" || continue
      _sub_served "$ws" "$m" || { printf 'class %s: %s - %s\n' "$id" "$m" "$SUB_WHY"; rc=1; }
    done < <(subagent_models_for "$ws" | jq -r 'to_entries[] | "\(.key)\t\(.value)"')
  done < <(_sub_workspaces)
  return $rc
}

_sub_list() {
  [ "${1:-}" != --json ] || _SUB_JSON=1
  local ws id js="" rows="" def="{}" pool pools
  while IFS= read -r id; do
    m="$(subagent_model_default "$id")"; [ -z "$m" ] || def="$(jq -c --arg k "$id" --arg v "$m" '. + {($k): $v}' <<<"$def")"
  done < <(subagent_class_ids)
  pools="[]"
  if gateway_pools_applied || [ "$(jq -r .set <<<"$(gateway_pools_json 2>/dev/null || echo '{}')")" = true ]; then
    pools="$(gateway_pools_json 2>/dev/null | jq -c '.workspaces // []' 2>/dev/null || echo '[]')"
  fi
  while IFS= read -r ws; do
    [ -n "$ws" ] || continue
    pool="$(jq -r --arg w "$ws" '[.[] | select(.name == $w) | .pool // empty][0] // empty' <<<"$pools")"
    rows="$rows$(jq -nc --arg n "$ws" --arg p "$pool" --argjson eff "$(subagent_models_for "$ws")" --argjson def "$def" \
      --argjson ov "$(while IFS= read -r id; do v="$(subagent_model_override "$ws" "$id")"; [ -z "$v" ] || jq -nc --arg k "$id" --arg v "$v" '{($k): $v}'; done < <(subagent_class_ids) | jq -sc 'add // {}')" \
      '{name: $n, pool: (if $p == "" then null else $p end), models: $eff, overrides: $ov}')"$'\n'
  done < <(_sub_workspaces)
  js="$(jq -nc --argjson c "$(_sub_classes_json)" --argjson d "$def" --argjson w "$(printf '%s' "$rows" | jq -sc .)" '{classes: $c, default: $d, workspaces: $w}')"
  if [ "$_SUB_JSON" = 1 ]; then printf '%s\n' "$js"; else
    jq -r '.classes[] as $c | "\($c.id)\t\($c.label)\t\(.default[$c.id] // "-")"' <<<"$js" | column -t -s "$(printf '\t')"
  fi
}

_sub_check() {
  [ "${1:-}" != --json ] || _SUB_JSON=1
  local out rc=0
  out="$(_sub_check_all)" || rc=$?
  if [ "$_SUB_JSON" = 1 ]; then
    jq -nc --arg o "$out" --argjson rc "$rc" '{ok: ($rc == 0), faults: ($o | split("\n") | map(select(length > 0)))}'
  else
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    [ "$rc" = 0 ] || return 1
    c_ok "subagent models: every class model is served in its pool"
  fi
  return $rc
}

_sub_person() { # [verb]
  local v
  [ -z "$(cel_agent_role)" ] \
    || _sub_die "cel subagents ${1:-set}: an agent does not change subagent models - the owner does, from his own shell or his dashboard; nothing written"
  for v in $_DECIDE_AGENT_VARS; do
    [ -z "${!v:-}" ] || _sub_die "cel subagents set: this process carries $v=${!v} but no agent role - an agent that shed its role is not a person; nothing written"
  done
  _decide_from_dashboard && return 0
  _decide_at_terminal || _sub_die "cel subagents set: no terminal on stdin - a person changes subagent models from their own shell or the dashboard; nothing written"
  _decide_human_chain || _sub_die "cel subagents set: $_DECIDE_CHAIN_WHY - a person changes them from a shell they opened or the dashboard; nothing written"
}

_sub_set() {
  local check=0 class="" model="" ws="" n=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) _SUB_JSON=1 ;;
      --check) check=1 ;;
      --ws) shift; ws="${1:-}" ;;
      --*) _sub_die "cel subagents set: unknown option $1" ;;
      *) n=$((n + 1)); case $n in 1) class="$1" ;; 2) model="$1" ;; *) _sub_die "cel subagents set: one class and one model" ;; esac ;;
    esac
    shift
  done
  [ -n "$class" ] && [ -n "$model" ] || _sub_die "usage: cel subagents set <class> <model> [--ws <workspace>] [--check] [--json]"
  [ "$check" = 1 ] || _sub_person
  subagent_omp_role "$class" >/dev/null || _sub_die "cel subagents set: no task class named $class (classes: $(subagent_class_ids | paste -sd, -)); nothing written"
  _sub_model_shape "$model" || _sub_die "cel subagents set: class $class: $model is not a Claude model id (claude-<name>, with an optional :thinking suffix); nothing written"
  local targets=() w
  if [ -n "$ws" ]; then
    _sub_workspaces | grep -qx -- "$ws" || _sub_die "cel subagents set: no workspace named $ws (cel ws list shows them); nothing written"
    targets=("$ws")
  else
    # a default reaches every workspace that does not override the class
    while IFS= read -r w; do [ -z "$w" ] || [ -n "$(subagent_model_override "$w" "$class")" ] || targets+=("$w"); done < <(_sub_workspaces)
    targets+=(core)
  fi
  for w in ${targets[@]+"${targets[@]}"}; do
    _sub_served "$w" "$model" || _sub_die "cel subagents set: class $class: $model is refused for $([ "$w" = core ] && printf core || printf 'workspace %s' "$w"): $SUB_WHY; nothing written"
  done
  local key="$class" msg
  [ -z "$ws" ] || key="$ws.$class"
  if [ "$check" = 1 ]; then
    msg="class $class = $model${ws:+ for $ws} is valid; nothing written"
  else
    cel_config_set subagents "$key" "$model" || _sub_die "cel subagents set: could not write $(cel_config_file); nothing written"
    jq -nc --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg by "$(id -un)" --arg k "subagents.$key" --arg v "$model" '{at: $at, by: $by, key: $k, value: $v}' \
      >> "$(dirname "$(cel_config_file)")/settings-audit.jsonl" 2>/dev/null || true
    msg="class $class = $model${ws:+ for $ws} saved; it takes effect at the next launch"
  fi
  if [ "$_SUB_JSON" = 1 ]; then jq -nc --arg c "$class" --arg m "$model" --arg w "$ws" --arg msg "$msg" --argjson k "$check" \
    '{ok: true, class: $c, model: $m, ws: (if $w == "" then null else $w end), checked: ($k == 1), message: $msg}'
  else printf '%s\n' "$msg"; fi
}

# Takes a class's model back out: a workspace's override (it follows the box default again) or the box default
# (nothing is written for the class, so a launch keeps the runtime's own subagent model).
_sub_unset() {
  local check=0 class="" ws="" n=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) _SUB_JSON=1 ;;
      --check) check=1 ;;
      --ws) shift; ws="${1:-}" ;;
      --*) _sub_die "cel subagents unset: unknown option $1" ;;
      *) n=$((n + 1)); [ $n -eq 1 ] && class="$1" || _sub_die "cel subagents unset: one class" ;;
    esac
    shift
  done
  [ -n "$class" ] || _sub_die "usage: cel subagents unset <class> [--ws <workspace>] [--check] [--json]"
  [ "$check" = 1 ] || _sub_person unset
  subagent_omp_role "$class" >/dev/null || _sub_die "cel subagents unset: no task class named $class (classes: $(subagent_class_ids | paste -sd, -)); nothing changed"
  local key="$class" had msg
  if [ -n "$ws" ]; then
    _sub_workspaces | grep -qx -- "$ws" || _sub_die "cel subagents unset: no workspace named $ws (cel ws list shows them); nothing changed"
    key="$ws.$class"; had="$(subagent_model_override "$ws" "$class")"
  else
    had="$(subagent_model_default "$class")"
  fi
  [ -n "$had" ] || _sub_die "cel subagents unset: class $class has no ${ws:+override for $ws}${ws:-box default} to remove; nothing changed"
  if [ "$check" = 1 ]; then
    msg="class $class${ws:+ for $ws} can be removed; nothing changed"
  else
    cel_config_unset subagents "$key" || _sub_die "cel subagents unset: could not write $(cel_config_file); nothing changed"
    jq -nc --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg by "$(id -un)" --arg k "subagents.$key" '{at: $at, by: $by, key: $k, value: null}' \
      >> "$(dirname "$(cel_config_file)")/settings-audit.jsonl" 2>/dev/null || true
    msg="class $class${ws:+ for $ws} removed${ws:+; it follows the box default again}; it takes effect at the next launch"
  fi
  if [ "$_SUB_JSON" = 1 ]; then jq -nc --arg c "$class" --arg w "$ws" --arg msg "$msg" --argjson k "$check" \
    '{ok: true, class: $c, model: null, ws: (if $w == "" then null else $w end), checked: ($k == 1), message: $msg}'
  else printf '%s\n' "$msg"; fi
}

# Spend per task class. The gateway counts usage per account and per window, not per model or
# per call, and a subagent bills its parent's account, so a class's spend cannot be told apart
# from its parent's. Said plainly, with what is known: which model each class uses.
_sub_spend() {
  [ "${1:-}" != --json ] || _SUB_JSON=1
  local msg="The gateway does not count usage per model or per task class: it keeps one snapshot per account and window (cel quota). A subagent bills its parent's account, so its spend is part of that account's. Spend per class cannot be shown; what can be shown is which model each class uses (cel subagents list)."
  if [ "$_SUB_JSON" = 1 ]; then jq -nc --arg m "$msg" '{attributable: false, classes: [], message: $m}'; else printf '%s\n' "$msg"; fi
}

_sub_usage() {
  cat <<'EOF'
usage: cel subagents list [--json]
       cel subagents check [--json]
       cel subagents set <class> <model> [--ws <workspace>] [--check] [--json]
       cel subagents unset <class> [--ws <workspace>] [--check] [--json]
       cel subagents spend [--json]
EOF
}

cmd_subagents() {
  local sub="${1:-}"
  exec 7>&1
  [ $# -eq 0 ] || shift
  case "$sub" in
    list) _sub_list "$@" ;;
    check) _sub_check "$@" ;;
    set) _sub_set "$@" ;;
    unset) _sub_unset "$@" ;;
    spend) _sub_spend "$@" ;;
    "" | help | -h | --help) _sub_usage ;;
    *) die "unknown: cel subagents $sub (list|check|set|unset|spend)" ;;
  esac
}
