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
# shellcheck source=lib/gateway.sh
. "${BASH_SOURCE[0]%/*}/gateway.sh"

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

# Whether a secret file holds anything: the bridge's token and the gateway's key files. Never their content.
_settings_file_set() { # <file> -> true | false
  if [ -s "$1" ]; then printf true; else printf false; fi
}

# What is on this box: the box config, the plane's own agents.yaml, and each workspace's committed file, local
# overlay, products, repos, pipeline files and env.local names. A SECRET NEVER TRAVELS IN A COMMAND LINE: every
# document is written to a file in a private folder and handed to jq as --slurpfile, so nothing the config or a
# workspace file holds (classifier.key, a service's health_auth) is in any process's argv (/proc/<pid>/cmdline,
# readable by every process of this user). Secret values pass through here in memory and those files only; the
# jq program below decides what is shown.
_settings_facts() {
  [ "$(type -t daytona_key_source)" = function ] || . "${BASH_SOURCE[0]%/*}/daytona-keys.sh"
  local tmp facts w p q prods repos names pr_map plmap bridge gw
  tmp="$(mktemp -d)" || return 1
  chmod 700 "$tmp"
  _settings_json_of "$(cel_config_file)" >"$tmp/box.json"
  _settings_json_of "${CEL_MANIFEST:-$CEL_ROOT/agents.yaml}" >"$tmp/plane.json"
  bridge="$(declare -F _decide_bridge_dir >/dev/null && _decide_bridge_dir || printf '%s' "${XDG_DATA_HOME:-$HOME/.local/share}/cel/decide-bridge")"
  gw="$(gateway_state_dir 2>/dev/null || printf '%s' "${XDG_DATA_HOME:-$HOME/.local/share}/cel/gateway")"
  # the environment the box and budget readers take first (lib/boxguard.sh, lib/fleet.sh): a set variable is read
  # as the reader reads it, the box's CEL_BOX_ name falling back to CEL_HOST_ only when CEL_BOX_ is unset
  local envv='{}' en alt ev
  while IFS= read -r en; do
    [ -n "$en" ] || continue
    alt="${en/CEL_BOX_/CEL_HOST_}"
    if [ -n "${!en+x}" ]; then ev="${!en}"
    elif [ "$alt" != "$en" ] && [ -n "${!alt+x}" ]; then ev="${!alt}"
    else continue; fi
    envv="$(jq -c --arg k "$en" --arg v "$ev" '. + {($k): $v}' <<<"$envv")"
  done < <(jq -r '.keys[] | select(.env != null and ((.reader // "") | startswith("cel_config_get") | not)) | .env' "$(_settings_registry)")
  facts="$(jq -nc --argjson envv "$envv" --slurpfile box "$tmp/box.json" --slurpfile plane "$tmp/plane.json" --arg dk "${DAYTONA_API_KEY:+1}" --arg dks "$(daytona_key_source DAYTONA_API_KEY 2>/dev/null || true)" --arg tn "$(tailnet_ip 2>/dev/null || true)" --arg mx "$(_rex_agent_memory max_mb 1 40 MemTotal 2>/dev/null || true)" --arg sh "$(_rex_agent_memory slice_high_mb 1 75 MemTotal 2>/dev/null || true)" --arg sm "$(_rex_agent_memory slice_max_mb 1 85 MemTotal 2>/dev/null || true)" --arg sw "$(_rex_agent_memory swap_max_mb 0 25 SwapTotal 2>/dev/null || true)" \
    --argjson bt "$(_settings_file_set "$bridge/token")" --argjson ak "$(_settings_file_set "$gw/api-key")" --argjson mk "$(_settings_file_set "$gw/management-key")" \
    '{envv: $envv, box: $box[0], plane: $plane[0], env_set: {DAYTONA_API_KEY: (($dk != "") or ($dks != ""))}, daytona_src: (if $dk != "" then "env" else "file" end), file_set: {"decide-bridge/token": $bt, "gateway/api-key": $ak, "gateway/management-key": $mk}, tailnet_ip: $tn, rexmem: {max_mb: $mx, slice_high_mb: $sh, slice_max_mb: $sm, swap_max_mb: $sw}, workspaces: []}')"
  while IFS= read -r w; do
    [ -n "$w" ] || continue
    p="$(registry_path "$w" 2>/dev/null || true)"
    [ -n "$p" ] && [ -f "$p/workspace.yaml" ] || continue
    # each file is hashed once, here in this shell (lib/yaml.sh's memo): every read below, its subshells' too, starts nothing for it
    _yaml_json "$p/workspace.yaml" >/dev/null 2>&1 || true
    [ ! -f "$p/workspace.local.yaml" ] || _yaml_json "$p/workspace.local.yaml" >/dev/null 2>&1 || true
    _settings_json_of "$p/workspace.yaml" >"$tmp/ws.json"
    # cel's own merge of the committed file and this box's overlay: the values come from it, so no rule about
    # what an overlay may change is written here a second time
    q="$(_ws_effective_json "$p" 2>/dev/null)" && [ -f "$q" ] \
      && jq -c 'if type == "object" then . else {} end' "$q" >"$tmp/eff.json" 2>/dev/null || cp "$tmp/ws.json" "$tmp/eff.json"
    prods="$(ws_product_names "$p" 2>/dev/null | jq -R . | jq -sc .)" || prods='[]'
    repos="$(ws_repo_names "$p" 2>/dev/null | jq -R . | jq -sc .)" || repos='[]'
    names="$(_settings_env_names "$p/env.local")"
    pr_map='{}'; plmap='{}'
    for q in $(printf '%s' "$prods" | jq -r '.[]'); do
      pr_map="$(jq -c --arg q "$q" --argjson r "$(ws_product_repos "$p" "$q" 2>/dev/null | jq -R . | jq -sc .)" '. + {($q): $r}' <<<"$pr_map")"
      if [ -f "$p/.cel/pipelines/$q.yaml" ]; then
        _settings_json_of "$p/.cel/pipelines/$q.yaml" >"$tmp/pl.json"
        plmap="$(jq -c --arg q "$q" --slurpfile d "$tmp/pl.json" '. + {($q): $d[0]}' <<<"$plmap")"
      fi
    done
    jq -nc --arg n "$w" --slurpfile ws "$tmp/ws.json" --slurpfile eff "$tmp/eff.json" --argjson pr "${prods:-[]}" --argjson rp "${repos:-[]}" \
      --argjson en "${names:-[]}" --argjson pm "$pr_map" --argjson pl "$plmap" \
      '{name: $n, ws: $ws[0], eff: $eff[0], products: $pr, repos: $rp, envnames: $en, product_repos: $pm, pipelines: $pl}' >"$tmp/one.json"
    facts="$(jq -c --slurpfile x "$tmp/one.json" '.workspaces += [$x[0]]' <<<"$facts")"
  done < <(registry_names 2>/dev/null || true)
  rm -rf "$tmp"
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
  if $v == null or $v == [] or $v == {} or $v == "" then null
  elif ($r.validated == true) and ($r.opts != null) and (($v | type) == "string") and (($r.opts | index([$v])) == null)
    then "\($v) (refused by cel: it must be \($r.opts | join(" or ")))"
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
  elif $r.file == "env" then "the environment"
  elif $r.file == "secretfile" then "its file on this box"
  else "workspace.yaml" end;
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
# A value as cel's merged file has it, and where it is from: this box's overlay when the committed file says otherwise.
def layered($eff; $co):
  if present($eff) | not then [null, "def"] elif $eff == $co then [$eff, "ws"] else [$eff, "local"] end;
def both($w; f): layered(($w.eff | f); ($w.ws | f));
# cel reads profiles under either spelling (the merge folds the old one in)
def profiles: (getp(.; ["worker_profiles"]) // {}) + (getp(.; ["profiles"]) // {});

. as $f
| $reg.keys as $keys
| (
  [ $keys[] | select(.scope == "box") as $r
    | (pathof($r.k)) as $p
    | (if $r.k == "classifier.key" then (getp($f.box; $p) | type == "string" and length > 0)
       elif $r.k == "DAYTONA_API_KEY" then ($f.env_set.DAYTONA_API_KEY // false)
       elif $r.file == "secretfile" then ($f.file_set[$r.k] // false)
       elif $r.k == "dash.host" then
         (if present(getp($f.box; ["dash", "host"])) then getp($f.box; ["dash", "host"])
          elif present($f.tailnet_ip) then $f.tailnet_ip else "127.0.0.1" end)
       elif ($r.k | startswith("core.")) then
         (if present(getp($f.box; $p)) then getp($f.box; $p) else getp($f.plane; ["defaults", "core", ($r.k | sub("core."; ""))]) end)
       elif ($r.k | IN("agent_memory.max_mb", "agent_memory.slice_high_mb", "agent_memory.slice_max_mb", "agent_memory.swap_max_mb")) then
         (if present(getp($f.box; $p)) then getp($f.box; $p) else (($f.rexmem[$r.k | sub("agent_memory."; "")] // "") | if . == "" then null else tonumber end) end)
       elif $r.file == "plane" then getp($f.plane; $p)
       # _update_channel reads anything but main as release
       elif $r.k == "update.channel" and present(getp($f.box; $p)) then (if getp($f.box; $p) == "main" then "main" else "release" end)
       elif (($f.envv[$r.env // ""] // "") != "") then ($f.envv[$r.env] | if test("^[0-9]+$") then tonumber else null end)
       else (getp($f.box; $p) as $own
             | if present($own) or ($r.alt == null) then $own else getp($f.box; pathof($r.alt)) end) end) as $v
    | row($r; "box"; $v; (if $r.k == "DAYTONA_API_KEY" then $f.daytona_src
        elif $r.file == "env" or $r.file == "secretfile" then "env" elif $r.file == "plane" then "plane"
        elif (($f.envv[$r.env // ""] // "") != "") then "env"
        elif present(getp($f.box; $p)) or ($r.alt != null and present(getp($f.box; pathof($r.alt)))) then "box" else "def" end)) ]
  + [ $f.workspaces[] as $w | $keys[] | select(.scope == "workspace") as $r
    | (pathof($r.k)) as $p
    | (if $r.k == "env.local" then (($w.envnames | length) > 0)
       elif $r.k == "services" then (($w.ws.services // []) | length > 0)
       else null end) as $special
    | if $r.secret then row($r; $w.name; $special; "env")
      else (if $r.k == "profiles" then both($w; profiles) else both($w; getp(.; $p)) end) as $x
        | row($r; $w.name; $x[0]; $x[1]) end ]
  + [ $f.workspaces[] as $w | $w.products[] as $pn | $keys[] | select(.scope == "product") as $r
    | (pathof($r.k | sub("^products\\[\\]\\."; ""))) as $p
    | (if $r.k == "products[].name" then [$pn, "ws"]
       elif $r.k == "products[].repos" then layered($w.product_repos[$pn]; $w.product_repos[$pn])
       elif $r.repo_fallback == true and prod($w.ws; $pn) == null then both($w; getp(rep(.; $pn); $p))
       elif $r.k == "products[].backlog.archive_after_days" and getp(prod($w.ws; $pn); $p) == null then
         both($w; getp(.; ["backlog", "archive_after_days"]))
       elif $r.k == "products[].orchestrator" then
         # ws_orchestrator_modes' own precedence: the product's committed value when it names a mode, else the layout's,
         # else the default; a local overlay's manual turns an auto into manual, as there
         ((getp(prod($w.ws; $pn); $p) | tostring) as $c
          | (getp($w.ws; ["layout", "orchestrators"]) | tostring) as $lay
          | (getp(prod($w.eff; $pn); $p) | tostring) as $e
          | (if ($c | IN("auto", "manual", "none")) then [$c, "ws"]
             elif ($lay | IN("auto", "manual", "none")) then [$lay, "ws"]
             else [null, "def"] end) as $b
          | if $b[0] == "auto" and $e == "manual" then ["manual", "local"] else $b end)
       elif $r.k == "products[].backlog.backend" and getp(prod($w.ws; $pn); ["backlog"]) == null then
         both($w; getp(.; ["backlog", "backend"]))
       else both($w; getp(prod(.; $pn); $p)) end) as $x
    | row($r; "\($w.name)/\($pn)"; $x[0]; $x[1]) ]
  + [ $f.workspaces[] as $w | $w.repos[] as $rn | $keys[] | select(.scope == "repo") as $r
    | (pathof($r.k | sub("^repos\\[\\]\\."; ""))) as $p
    | (if $r.k == "repos[].pr" and (present(getp(rep($w.ws; $rn); $p)) | not) then both($w; getp(.; ["policy", "pr"]))
       else both($w; getp(rep(.; $rn); $p)) end) as $x
    | row($r; "\($w.name)/\($rn)"; $x[0]; $x[1]) ]
  + [ $f.workspaces[] as $w | $w.products[] as $pn | $keys[] | select(.scope == "pipeline") as $r
    | ($w.pipelines[$pn] // null) as $doc
    | row($r; "\($w.name)/\($pn)"; (if $doc == null then null else getp($doc; pathof($r.k)) end); "pipe") ]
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

# What the box would hold for <key> (section.key): a value assumed by the caller (the other changes in the same
# save, see --assume), else the config as the readers read it - the box section's legacy `host:` spelling and the
# gateway port's legacy name included - else the default.
declare -A _SETTINGS_ASSUME=()
_settings_eff() { # <key> <default>
  local k="$1" v="" sec="${1%%.*}" name="${1#*.}"
  if [ -n "${_SETTINGS_ASSUME[$k]+x}" ]; then printf '%s' "${_SETTINGS_ASSUME[$k]}"; return 0; fi
  v="$(cel_config_get "$sec" "$name" 2>/dev/null || true)"
  [ -n "$v" ] || case "$sec" in box) v="$(cel_config_get host "$name" 2>/dev/null || true)" ;; esac
  [ "$k" != gateway.port ] || [ -n "$v" ] || v="$(cel_config_get gateway gateway_port 2>/dev/null || true)"
  [[ "$v" =~ ^[0-9]+$ ]] || v=""
  printf '%s' "${v:-$2}"
}

# The validation for one key and value: prints the value to write, or dies.
_settings_validate() { # <key> <value> -> prints the cleaned value
  local key="$1" val="$2" r type min max unit opts re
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
      # at most 9 digits before any arithmetic: bash arithmetic wraps at 2^63 and a wrapped number is a wrong "valid" one
      [[ "$val" =~ ^[0-9]{1,9}$ ]] || _settings_die "$key" "cel settings set: $key is a whole number${unit:+ of $unit}${min:+ from $min to $max}, not \"$val\"; nothing written"
      val=$((10#$val))
      { [ "$val" -ge "$min" ] && [ "$val" -le "$max" ]; } \
        || _settings_die "$key" "cel settings set: $key must be from $min to $max${unit:+ $unit}, not $val; nothing written"
      ;;
    num)
      [[ "$val" =~ ^[0-9]{1,9}(\.[0-9]{1,6})?$ ]] || _settings_die "$key" "cel settings set: $key is a number${unit:+ ($unit)}${min:+ from $min to $max}, not \"$val\"; nothing written"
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
      # exactly what the key's reader takes: the registry's own pattern, else the general one
      re="$(jq -r '.re // "^[A-Za-z0-9._/@+-]{1,120}$"' <<<"$r")"
      [[ "$val" =~ $re ]] \
        || _settings_die "$key" "cel settings set: $key is not a value its reader takes (pattern $re), not \"$val\"; nothing written"
      # YAML would read these as another kind of value, and the reader would then see a boolean, null or number
      case "${val,,}" in
        y | n | yes | no | true | false | on | off | null | "~")
          _settings_die "$key" "cel settings set: $key: \"$val\" would be read by YAML as a yes, no or null, not text; nothing written" ;;
      esac
      [[ "$val" =~ ^[-+]?[0-9._]+([eE][-+]?[0-9]+)?$ ]] \
        && _settings_die "$key" "cel settings set: $key: \"$val\" would be read by YAML as a number, not text; nothing written"
      ;;
  esac
  # Rules that span keys, checked against what the box would hold with this change AND any other change in the
  # same save (--assume key=value), so a pair saved together is judged together, in either order.
  local cur_restart cur_min cur_warn cur_port cur_door
  cur_restart="$(_settings_eff memory.restart_mb 2560)"
  cur_min="$(_settings_eff box.min_available_mb 3072)"
  cur_warn="$(_settings_eff box.warn_available_mb 5120)"
  cur_port="$(_settings_eff gateway.port 8317)"
  cur_door="$(_settings_eff gateway.door_port 8319)"
  case "$key" in
    memory.ceiling_mb) [ "$val" -gt "$cur_restart" ] || _settings_die "$key" "cel settings set: memory.ceiling_mb ($val) must be above memory.restart_mb ($cur_restart); nothing written" ;;
    memory.restart_mb)
      local ceil; ceil="$(_settings_eff memory.ceiling_mb "")"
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
      --assume) shift; [[ "${1:-}" =~ ^([][A-Za-z0-9_./-]+)=([0-9]{1,9})$ ]] || _settings_die "" "cel settings set: --assume takes key=number; nothing written"
        _SETTINGS_ASSUME["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}" ;;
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
       cel settings set <key> <value> [--check] [--assume key=number]... [--json]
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
