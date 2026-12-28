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
#     alpha.scout: claude-sonnet-5-6     a workspace's own override: <workspace>.<class>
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

# The box config's `subagents:` section as compact JSON, {} when there is none: ONE yq read per call, and every lookup
# after it is jq. A key is looked up by name, never as a path: an override's key <ws>.<class> has a dot in it.
_sub_section() {
  local f; f="$(cel_config_file)"
  [ -f "$f" ] || { printf '{}'; return 0; }
  cel_config_yq -c 'if (.subagents | type) == "object" then .subagents else {} end' "$f" 2>/dev/null || printf '{}'
}

# <section JSON> <prefix> -> {class: model} for each class with a value under <prefix><class>: "" for the box default,
# "<ws>." for a workspace's override. An empty value is no value.
_sub_values() {
  jq -nc --argjson sec "$1" --arg p "$2" --arg ids "$(subagent_class_ids | paste -sd ' ' -)" '
    reduce ($ids | split(" ")[]) as $id ({};
      ($sec[$p + $id]) as $v
      | if $v == null or $v == "" then . else . + {($id): ($v | tostring)} end)'
}

# <section JSON> <ws|-> -> {class: model} for every class that has one: the workspace's override, else the box default.
_sub_effective() {
  local defaults; defaults="$(_sub_values "$1" "")"
  if [ "$2" = - ] || [ -z "$2" ]; then printf '%s' "$defaults"; return 0; fi
  jq -nc --argjson d "$defaults" --argjson o "$(_sub_values "$1" "$2.")" '$d + $o'
}

# <section JSON> <key> -> that key's value, "" when absent (a dotted key is one key).
_sub_get() { jq -r --arg k "$2" '.[$k] // empty' <<<"$1"; }

# <ws|-> -> {class: model}: the launch path's read. One yq for the section, and nothing more when it is absent.
subagent_models_for() {
  local sec; sec="$(_sub_section)"
  [ "$sec" != "{}" ] || { printf '{}'; return 0; }
  _sub_effective "$sec" "$1"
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
  local sec ws id m rc=0
  sec="$(_sub_section)"
  while IFS=$'\t' read -r id m; do
    _sub_model_shape "$m" || { printf 'subagents.%s: %s is not a Claude model id (claude-<name>, with an optional :thinking suffix)\n' "$id" "$m"; rc=1; }
  done < <(_sub_values "$sec" "" | jq -r 'to_entries[] | "\(.key)\t\(.value)"')
  # core takes the box default of each class, in core's own pool
  while IFS=$'\t' read -r id m; do
    [ -n "$id" ] && _sub_model_shape "$m" || continue
    _sub_served core "$m" || { printf 'class %s: %s - %s\n' "$id" "$m" "$SUB_WHY"; rc=1; }
  done < <(_sub_effective "$sec" - | jq -r 'to_entries[] | "\(.key)\t\(.value)"')
  while IFS= read -r ws; do
    [ -n "$ws" ] || continue
    while IFS=$'\t' read -r id m; do
      _sub_model_shape "$m" || { printf 'subagents.%s.%s: %s is not a Claude model id\n' "$ws" "$id" "$m"; rc=1; }
    done < <(_sub_values "$sec" "$ws." | jq -r 'to_entries[] | "\(.key)\t\(.value)"')
    while IFS=$'\t' read -r id m; do
      [ -n "$id" ] || continue
      _sub_model_shape "$m" || continue
      _sub_served "$ws" "$m" || { printf 'class %s: %s - %s\n' "$id" "$m" "$SUB_WHY"; rc=1; }
    done < <(_sub_effective "$sec" "$ws" | jq -r 'to_entries[] | "\(.key)\t\(.value)"')
  done < <(_sub_workspaces)
  return $rc
}

_sub_list() {
  [ "${1:-}" != --json ] || _SUB_JSON=1
  local sec def ws gws set_on pool_set pool ov eff rows="" js wl
  sec="$(_sub_section)"
  def="$(_sub_values "$sec" "")"
  # a workspace's pool is the one gateway.pools names for it (the rule gateway_pools_json applies); it PAYS only once pools apply
  gws="$(gateway_pool_settings_json)"
  set_on="$(jq -r .set <<<"$gws")"
  while IFS= read -r ws; do
    [ -n "$ws" ] || continue
    pool_set="$(_gateway_pool_of "$set_on" "$(jq -r --arg w "$ws" '.workspace_pools[$w] // empty' <<<"$gws")" "$(jq -r '.default_pool // empty' <<<"$gws")")"
    pool=""; if gateway_pools_applied; then pool="$pool_set"; fi
    ov="$(_sub_values "$sec" "$ws.")"
    eff="$(jq -nc --argjson d "$def" --argjson o "$ov" '$d + $o')"
    rows="$rows$(jq -nc --arg n "$ws" --arg p "$pool" --arg s "$pool_set" --argjson m "$eff" --argjson o "$ov" \
      '{name: $n, pool: (if $p == "" then null else $p end), pool_set: (if $s == "" then null else $s end), models: $m, overrides: $o}')"$'\n'
  done < <(_sub_workspaces)
  js="$(jq -nc --argjson c "$(_sub_classes_json)" --argjson d "$def" --argjson w "$(printf '%s' "$rows" | jq -sc .)" '{classes: $c, default: $d, workspaces: $w}')"
  if [ "$_SUB_JSON" = 1 ]; then printf '%s\n' "$js"; return 0; fi
  jq -r '.classes[] as $c | "\($c.id)\t\($c.label)\t\(.default[$c.id] // "-")"' <<<"$js" | column -t -s "$(printf '\t')"
  wl="$(jq -r '.workspaces[] | "\(.name)\t\(if .pool then "pool \(.pool)" elif .pool_set then "pool \(.pool_set) (set, not applied)" else "no pool" end)"' <<<"$js")"
  if [ -n "$wl" ]; then printf '\n'; printf '%s\n' "$wl" | column -t -s "$(printf '\t')"; fi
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
  local targets=() w sec="$(_sub_section)"
  if [ -n "$ws" ]; then
    _sub_workspaces | grep -Fqx -- "$ws" || _sub_die "cel subagents set: no workspace named $ws (cel ws list shows them); nothing written"
    targets=("$ws")
  else
    # a default reaches every workspace that does not override the class
    while IFS= read -r w; do [ -z "$w" ] || [ -n "$(_sub_get "$sec" "$w.$class")" ] || targets+=("$w"); done < <(_sub_workspaces)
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
  local key="$class" had msg sec
  sec="$(_sub_section)"
  if [ -n "$ws" ]; then
    _sub_workspaces | grep -Fqx -- "$ws" || _sub_die "cel subagents unset: no workspace named $ws (cel ws list shows them); nothing changed"
    key="$ws.$class"
  fi
  had="$(_sub_get "$sec" "$key")"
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
