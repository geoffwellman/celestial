# shellcheck shell=bash
# cel settings - the Settings screen's verbs. The dashboard runs these with
# --json and shows their answer; it reads no config file and writes none.
#
#   cel settings list [--json]            every setting cel reads: where it is
#                                         set, its value, its default, who reads
#                                         it and how it is changed. Secrets are
#                                         shown as set or not set, never a value.
#   cel settings set <key> <value> [--check] [--json]
#                                         change one box setting that has a
#                                         setter. Validated first; a refused
#                                         value writes nothing. The owner's:
#                                         an agent is refused (--check is open).
#   cel settings unused [--json]          keys in live files that nothing reads
#
# THE LIST of keys is lib/settings-registry.json, one row per key (scope, page,
# default, range, reader, how it is changed). A key not in it cannot be set
# here. A key with a setter is a box config scalar; every other key is read-only
# on the screen and names the file to edit by hand, or the screen that owns it.
[ -n "${_CEL_SETTINGS:-}" ] && return 0
_CEL_SETTINGS=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/config.sh
. "${BASH_SOURCE[0]%/*}/config.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/decide.sh
. "${BASH_SOURCE[0]%/*}/decide.sh"

_SETTINGS_JSON=0
_settings_registry() { printf '%s' "${CEL_SETTINGS_REGISTRY:-${BASH_SOURCE[0]%/*}/settings-registry.json}"; }

# A refusal: one JSON line on stdout with --json, else a line on stderr. Exit 1.
_settings_die() { # <key> <message>
  if [ "$_SETTINGS_JSON" = 1 ]; then
    jq -nc --arg k "$1" --arg m "$2" '{ok: false, key: $k, message: $m}' >&7
  else
    printf '%s\n' "$2" >&2
  fi
  exit 1
}

# THE PERSON TEST, as cel skills applies it: an agent in any mark of its launch
# is refused; a person reaches the verb from their own shell or from the
# dashboard's server.
_settings_person() {
  local v
  [ -z "$(cel_agent_role)" ] \
    || _settings_die "$1" "cel settings set: an agent does not change settings - the owner does, from his own shell or his dashboard; nothing written"
  for v in $_DECIDE_AGENT_VARS; do
    [ -z "${!v:-}" ] \
      || _settings_die "$1" "cel settings set: this process carries $v=${!v} but no agent role - an agent that shed its role is not a person; nothing written"
  done
  _decide_from_dashboard && return 0
  _decide_at_terminal \
    || _settings_die "$1" "cel settings set: no terminal on stdin - a person changes settings from their own shell or the dashboard; nothing written"
  _decide_human_chain \
    || _settings_die "$1" "cel settings set: $_DECIDE_CHAIN_WHY - a person changes settings from a shell they opened or the dashboard; nothing written"
}

_settings_json_of() { # <file> -> its content as compact JSON, {} when absent or unreadable
  local j
  [ -f "$1" ] || { printf '{}'; return 0; }
  j="$(_yaml_json "$1" 2>/dev/null)" && [ -f "$j" ] && jq -c 'if type == "object" then . else {} end' "$j" 2>/dev/null || printf '{}'
}

# The names (never the values) an env.local file sets.
_settings_env_names() { # <file> -> JSON array of names
  [ -f "$1" ] || { printf '[]'; return 0; }
  sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=.*/\2/p' "$1" | jq -R . | jq -sc .
}

# What is on this box: the box config, and each workspace's committed file, local
# overlay, products, repos and env.local names. Secret values pass through here
# in memory only; the jq program below decides what is shown.
_settings_facts() {
  local facts w p q wj lj prods repos names pr_map
  facts="$(jq -nc --argjson box "$(_settings_json_of "$(cel_config_file)")" \
    --arg dk "${DAYTONA_API_KEY:+1}" '{box: $box, env_set: {DAYTONA_API_KEY: ($dk != "")}, workspaces: []}')"
  while IFS= read -r w; do
    [ -n "$w" ] || continue
    p="$(registry_path "$w" 2>/dev/null || true)"
    [ -n "$p" ] && [ -f "$p/workspace.yaml" ] || continue
    wj="$(_settings_json_of "$p/workspace.yaml")"
    lj="$(_settings_json_of "$p/workspace.local.yaml")"
    prods="$(ws_product_names "$p" 2>/dev/null | jq -R . | jq -sc .)" || prods='[]'
    repos="$(ws_repo_names "$p" 2>/dev/null | jq -R . | jq -sc .)" || repos='[]'
    names="$(_settings_env_names "$p/env.local")"
    pr_map='{}'
    for q in $(printf '%s' "$prods" | jq -r '.[]'); do
      pr_map="$(jq -c --arg q "$q" --argjson r "$(ws_product_repos "$p" "$q" 2>/dev/null | jq -R . | jq -sc .)" '. + {($q): $r}' <<<"$pr_map")"
    done
    facts="$(jq -c --arg n "$w" --argjson ws "$wj" --argjson lo "$lj" --argjson pr "${prods:-[]}" --argjson rp "${repos:-[]}" --argjson en "$names" --argjson pm "$pr_map" \
      '.workspaces += [{name: $n, ws: $ws, local: $lo, products: $pr, repos: $rp, envnames: $en, product_repos: $pm}]' <<<"$facts")"
  done < <(registry_names 2>/dev/null || true)
  printf '%s' "$facts"
}

# registry + facts -> {keys: [row...], workspaces: [{name, products, repos}], unused: [...], box_config: path}
_settings_program() {
  cat <<'JQ'
def pathof($k): $k | split(".");
def getp($o; $p): try ($o | getpath($p)) catch null;
def prod($doc; $n): [$doc.products[]? | select(type == "object" and .name == $n)][0];
def rep($doc; $n): [$doc.repos[]? | select(type == "object" and .name == $n)][0];
def present($v): $v != null and $v != "" and $v != [] and $v != {};
def shown($r; $v):
  if $v == null then null
  elif $r.private then (if ($v | type) == "array" then "\($v | length) set" else "set" end)
  elif ($v | type) == "array" then
    (if length == 0 then null
     elif all($v[]; type == "string" or type == "number" or type == "boolean") then ($v | map(tostring) | join(", "))
     else "\($v | length) set" end)
  elif ($v | type) == "object" then (if $r.type == "map" then ($v | keys | join(", ")) else "set" end)
  else $v end;
def how($r):
  if $r.screen then "screen"
  elif $r.secret then "hand"
  elif $r.scope == "box" and $r.file == "box" and ($r.hand == null) and ($r.type | IN("int", "num", "enum", "bool", "text")) then "cel"
  else "hand" end;
def handfile($r):
  if how($r) != "hand" then null
  elif $r.hand then (if $r.hand == "box config" then "~/.local/share/cel/config.yaml" else $r.hand end)
  elif $r.file == "env" then "the environment" else "workspace.yaml" end;
def base($r): {
    key: $r.k, scope: $r.scope, page: $r.page, label: $r.label, help: $r.help, type: $r.type,
    default: $r.def, options: ($r.opts // null), min: ($r.min // null), max: ($r.max // null), unit: ($r.unit // null),
    read_by: $r.by, effect: $r.eff, restart: ($r.restart // false), env_override: ($r.env // null),
    how: how($r), edit_file: handfile($r), screen: ($r.screen // null), secret: ($r.secret // false)
  };
def row($r; $where; $v; $from):
  base($r) + {where: $where}
  + (if $r.secret then {set: ($v == true), from: (if $v == true then $from else "def" end)}
     else {value: shown($r; $v), from: (if present($v) then $from else "def" end)} end);
def layered($r; $w; $getter):  # the overlay first, then the committed file
  ($getter.local) as $lo | ($getter.ws) as $co
  | if present($lo) then [$lo, "local"] elif present($co) then [$co, "ws"] else [null, "def"] end;

. as $f
| $reg.keys as $keys
| (
  [ $keys[] | select(.scope == "box") as $r
    | (pathof($r.k)) as $p
    | (if $r.k == "classifier.key" then (getp($f.box; $p) | type == "string" and length > 0)
       elif $r.k == "DAYTONA_API_KEY" then ($f.env_set.DAYTONA_API_KEY // false)
       else getp($f.box; $p) end) as $v
    | row($r; "box"; $v; (if $r.file == "env" then "env" else "box" end)) ]
  + [ $f.workspaces[] as $w | $keys[] | select(.scope == "workspace") as $r
    | (pathof($r.k)) as $p
    | (if $r.k == "env.local" then (($w.envnames | length) > 0)
       elif $r.k == "services" then (($w.ws.services // []) | length > 0)
       else null end) as $special
    | if $r.secret then row($r; $w.name; $special; "env")
      else (layered($r; $w; {local: getp($w.local; $p), ws: getp($w.ws; $p)})) as $x
        | row($r; $w.name; $x[0]; $x[1]) end ]
  + [ $f.workspaces[] as $w | $w.products[] as $pn | $keys[] | select(.scope == "product") as $r
    | (pathof($r.k | sub("^products\\[\\]\\."; ""))) as $p
    | (layered($r; $w; {local: getp(prod($w.local; $pn); $p), ws: getp(prod($w.ws; $pn); $p)})) as $x
    | row($r; "\($w.name)/\($pn)"; $x[0]; $x[1]) ]
  + [ $f.workspaces[] as $w | $w.repos[] as $rn | $keys[] | select(.scope == "repo") as $r
    | (pathof($r.k | sub("^repos\\[\\]\\."; ""))) as $p
    | (layered($r; $w; {local: getp(rep($w.local; $rn); $p), ws: getp(rep($w.ws; $rn); $p)})) as $x
    | row($r; "\($w.name)/\($rn)"; $x[0]; $x[1]) ]
  + [ $keys[] | select(.scope == "pipeline") as $r | row($r; "each product's pipeline"; null; "pipe") ]
) as $rows
| {
    keys: $rows,
    workspaces: [$f.workspaces[] | {name, products, repos, product_repos}],
    unused: [
      $reg.unused[] as $u
      | (if $u.file == "box" then [{where: "box config", doc: $f.box}]
         else [$f.workspaces[] | {where: "\(.name) workspace.yaml", doc: .ws}] end)[]
      | select(getp(.doc; ($u.k | split("."))) != null)
      | {key: $u.k, in: .where, why: $u.why}
    ]
  }
JQ
}

_settings_list() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) _SETTINGS_JSON=1 ;;
      *) die "cel settings list: unknown option $1" ;;
    esac
    shift
  done
  local out
  out="$(_settings_facts | jq -c --slurpfile reg "$(_settings_registry)" \
    "$(printf '($reg[0]) as $reg | %s' "$(_settings_program)")" 2>&1)" \
    || die "cel settings list: could not read the settings: $out"
  out="$(jq -c --arg f "$(cel_config_file)" '. + {box_config: $f}' <<<"$out")"
  if [ "$_SETTINGS_JSON" = 1 ]; then
    printf '%s\n' "$out"
  else
    jq -r '.keys[] | "\(.where)\t\(.key)\t\(if .secret then (if .set then "set" else "not set" end) else (.value // "-" | tostring) end)\t(\(.from))"' <<<"$out" | column -t -s "$(printf '\t')"
  fi
}

_settings_unused() {
  [ "${1:-}" != --json ] || _SETTINGS_JSON=1
  local out
  out="$(_settings_facts | jq -c --slurpfile reg "$(_settings_registry)" \
    "$(printf '($reg[0]) as $reg | %s' "$(_settings_program)")" | jq -c .unused)" || die "cel settings unused: could not read the settings"
  if [ "$_SETTINGS_JSON" = 1 ]; then printf '%s\n' "$out"
  else jq -r '.[] | "\(.key)\t\(.in)\t\(.why)"' <<<"$out"; fi
}

# The validation for one key and value: prints the value to write, or dies.
_settings_validate() { # <key> <value> -> prints the cleaned value
  local key="$1" val="$2" r type min max unit opts
  r="$(jq -c --arg k "$key" '[.keys[] | select(.k == $k)][0] // empty' "$(_settings_registry)")"
  [ -n "$r" ] || _settings_die "$key" "cel settings set: no setting named $key (cel settings list shows them); nothing written"
  if [ "$(jq -r '.scope != "box" or .file != "box" or (.hand != null) or (.screen != null) or (.secret // false) or (.type | IN("list","struct","map","secret"))' <<<"$r")" = true ]; then
    local why
    why="$(jq -r 'if .screen then "it is edited on its own screen (\(.screen))" elif .secret then "it is a secret; cel never takes it here" else "it has no setter yet - edit it by hand in \(.hand // "workspace.yaml")" end' <<<"$r")"
    _settings_die "$key" "cel settings set: $key cannot be changed here: $why; nothing written"
  fi
  type="$(jq -r .type <<<"$r")"; min="$(jq -r '.min // empty' <<<"$r")"; max="$(jq -r '.max // empty' <<<"$r")"
  unit="$(jq -r '.unit // ""' <<<"$r")"
  case "$type" in
    int)
      [[ "$val" =~ ^[0-9]+$ ]] || _settings_die "$key" "cel settings set: $key is a whole number${unit:+ of $unit}, not \"$val\"; nothing written"
      val=$((10#$val))
      { [ "$val" -ge "$min" ] && [ "$val" -le "$max" ]; } \
        || _settings_die "$key" "cel settings set: $key must be from $min to $max${unit:+ $unit}, not $val; nothing written"
      ;;
    num)
      [[ "$val" =~ ^[0-9]+(\.[0-9]+)?$ ]] || _settings_die "$key" "cel settings set: $key is a number${unit:+ ($unit)}, not \"$val\"; nothing written"
      [ "$(awk -v v="$val" -v lo="$min" -v hi="$max" 'BEGIN { print (v + 0 >= lo + 0 && v + 0 <= hi + 0) ? 1 : 0 }')" = 1 ] \
        || _settings_die "$key" "cel settings set: $key must be from $min to $max${unit:+ $unit}, not $val; nothing written"
      ;;
    bool)
      case "$val" in true | false) ;; *) _settings_die "$key" "cel settings set: $key is true or false, not \"$val\"; nothing written" ;; esac
      ;;
    enum)
      opts="$(jq -r '.opts | join(", ")' <<<"$r")"
      jq -e --arg v "$val" '.opts | index($v) != null' <<<"$r" >/dev/null \
        || _settings_die "$key" "cel settings set: $key is one of $opts, not \"$val\"; nothing written"
      ;;
    text)
      [[ "$val" =~ ^[A-Za-z0-9._/@+-]{1,120}$ ]] \
        || _settings_die "$key" "cel settings set: $key takes letters, digits and . _ / @ + - only (up to 120), not \"$val\"; nothing written"
      ;;
  esac
  # rules that span keys, against what the box would hold after the change
  local cur_restart cur_min cur_warn cur_port cur_door
  cur_restart="$(cel_config_get memory restart_mb)"; cur_restart="${cur_restart:-2560}"
  cur_min="$(cel_config_get box min_available_mb)"; cur_min="${cur_min:-3072}"
  cur_warn="$(cel_config_get box warn_available_mb)"; cur_warn="${cur_warn:-5120}"
  cur_port="$(cel_config_get gateway port)"; cur_port="${cur_port:-8317}"
  cur_door="$(cel_config_get gateway door_port)"; cur_door="${cur_door:-8319}"
  case "$key" in
    memory.ceiling_mb) [ "$val" -gt "$cur_restart" ] || _settings_die "$key" "cel settings set: memory.ceiling_mb ($val) must be above memory.restart_mb ($cur_restart); nothing written" ;;
    memory.restart_mb)
      local ceil; ceil="$(cel_config_get memory ceiling_mb)"
      { [ -z "$ceil" ] || [ "$ceil" -gt "$val" ]; } 2>/dev/null || _settings_die "$key" "cel settings set: memory.restart_mb ($val) must stay below memory.ceiling_mb ($ceil); nothing written" ;;
    box.min_available_mb) [ "$val" -le "$cur_warn" ] || _settings_die "$key" "cel settings set: box.min_available_mb ($val) must not be above box.warn_available_mb ($cur_warn); nothing written" ;;
    box.warn_available_mb) [ "$val" -ge "$cur_min" ] || _settings_die "$key" "cel settings set: box.warn_available_mb ($val) must not be below box.min_available_mb ($cur_min); nothing written" ;;
    gateway.port) [ "$val" != "$cur_door" ] || _settings_die "$key" "cel settings set: gateway.port and gateway.door_port are both $val; nothing written" ;;
    gateway.door_port) [ "$val" != "$cur_port" ] || _settings_die "$key" "cel settings set: gateway.door_port and gateway.port are both $val; nothing written" ;;
  esac
  printf '%s' "$val"
}

_settings_set() {
  local check=0 key="" val="" have_val=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) _SETTINGS_JSON=1 ;;
      --check) check=1 ;;
      --*) _settings_die "" "cel settings set: unknown option $1" ;;
      *) if [ -z "$key" ]; then key="$1"; elif [ "$have_val" = 0 ]; then val="$1"; have_val=1; else _settings_die "$key" "cel settings set: one key and one value"; fi ;;
    esac
    shift
  done
  { [ -n "$key" ] && [ "$have_val" = 1 ]; } || _settings_die "$key" "usage: cel settings set <key> <value> [--check] [--json]"
  [[ "$key" =~ ^[][A-Za-z0-9_./-]+$ ]] || _settings_die "" "cel settings set: not a setting name; nothing written"
  [ "$check" = 1 ] || _settings_person "$key"
  local clean
  clean="$(_settings_validate "$key" "$val")" || exit 1
  local msg
  if [ "$check" = 1 ]; then
    msg="$key = $clean is valid; nothing written"
  else
    cel_config_set "${key%%.*}" "${key#*.}" "$clean" || _settings_die "$key" "cel settings set: could not write $(cel_config_file); nothing written"
    jq -nc --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg by "$(id -un)" --arg k "$key" --arg v "$clean" \
      '{at: $at, by: $by, key: $k, value: $v}' >> "$(dirname "$(cel_config_file)")/settings-audit.jsonl" 2>/dev/null || true
    msg="$key = $clean saved in $(cel_config_file)"
  fi
  if [ "$_SETTINGS_JSON" = 1 ]; then
    jq -nc --arg k "$key" --arg v "$clean" --arg m "$msg" --argjson c "$check" '{ok: true, key: $k, value: $v, checked: ($c == 1), message: $m}'
  else
    printf '%s\n' "$msg"
  fi
}

_settings_usage() {
  cat <<'EOF'
usage: cel settings list [--json]
       cel settings set <key> <value> [--check] [--json]
       cel settings unused [--json]
EOF
}

cmd_settings() {
  local sub="${1:-}"
  # fd 7 is the command's own stdout, kept for refusals made inside $(...)
  exec 7>&1
  [ $# -eq 0 ] || shift
  case "$sub" in
    list) _settings_list "$@" ;;
    set) _settings_set "$@" ;;
    unused) _settings_unused "$@" ;;
    "" | help | -h | --help) _settings_usage ;;
    *) die "unknown: cel settings $sub (list|set|unused)" ;;
  esac
}
