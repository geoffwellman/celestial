# shellcheck shell=bash
# cel claude-route - where a Claude Code goes (b304). Claude Code takes its address, token and model from its launch's
# --settings, the project's settings.local.json and settings.json, the owner's settings.json and its own shell, in that order
# (measured on Claude Code 2.1.358; CEL-b304-claude-route.design.md). This file is the one reader of that order: every
# surface that says where a Claude Code goes takes its answer from claude_route_read. A value that cannot be read is not
# known, never the box's own login. A token, key or helper is only checked for presence; no token is ever printed.
#
#   claude_route_read <cwd> <launch --settings json | "" | -> <launch --model or ""> <shell layer json>
#       -> {route, address, address_from, model, model_from, auth, address_blocked, model_blocked}
#          route: door | gateway | elsewhere | own | unknown
#   claude_route_of_pid <pid> <cwd>   the same for a live process (its argv and environment, read as cel reads them)
#   claude_route_billing <route> <model> <workspace pool>   what the request bills: pool:<p> | omp | bare | box-login | elsewhere | unknown
#   claude_route_judge <route> <billing> <workspace pool>   refuse | cut | served | none | unknown, and why it matters
#   claude_route_owner_report <default pool>                the owner's settings file: its lines as they are and as they would be
#   claude_route_project_report <workspace dir...>           project settings files that set a route key, by path and key

[ -n "${_CEL_CLAUDE_ROUTE:-}" ] && return 0
_CEL_CLAUDE_ROUTE=1

# THE ORDER, for the address and for the model. A layer that cannot be read stops the order: a route below it is not known.
_CLAUDE_ROUTE_ENV_ORDER='["launch","local","project","owner","shell"]'
_CLAUDE_ROUTE_TOP_ORDER='["launch","local","project","owner"]'
_CLAUDE_ROUTE_LABELS='{"launch":"launch --settings","local":"project settings.local.json","project":"project settings.json","owner":"owner settings.json","shell":"shell"}'

# THE KEYS OF THE OWNER'S LINES: every model his sessions ask for. Claude Code's main model, its small background model, its four
# aliases and its subagents. The measured set goes here, and the lines follow it.
_CLAUDE_ROUTE_MODEL_KEYS='["ANTHROPIC_MODEL","ANTHROPIC_SMALL_FAST_MODEL","ANTHROPIC_DEFAULT_OPUS_MODEL","ANTHROPIC_DEFAULT_SONNET_MODEL","ANTHROPIC_DEFAULT_HAIKU_MODEL","ANTHROPIC_DEFAULT_FABLE_MODEL","CLAUDE_CODE_SUBAGENT_MODEL"]'
# The keys a claude gateway route answers for, whose values are never shown: a token, a key and a helper.
_CLAUDE_ROUTE_SECRET_KEYS='["ANTHROPIC_AUTH_TOKEN","ANTHROPIC_API_KEY"]'
# The provider switches that send a request away from the address are the array CLAUDE_ELSEWHERE_ENV in lib/gateway.sh (#956), read
# here and never copied. ANTHROPIC_CUSTOM_HEADERS does not divert: the door is found by its Authorization header, so headers are not read.
_claude_route_elsewhere() { # the switches' names, as a JSON array (names of letters and underscores: nothing to escape)
  local n out=""
  declare -F gateway_door_url >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway.sh"
  for n in "${CLAUDE_ELSEWHERE_ENV[@]}"; do out="$out${out:+,}\"$n\""; done
  printf '[%s]' "$out"
}

# One settings object as a layer: its env's address and models, its top-level model, and whether it holds a token, a key or a
# helper (presence only). A file that is not a JSON object, or whose env is not one, is unreadable.
_CLAUDE_ROUTE_LAYER_JQ='
  def val($v): if ($v | type) == "string" and $v != "" then $v else null end;
  if type != "object" or ((.env // {}) | type) != "object" then {state: "unreadable"}
  else (.env // {}) as $e
    | {state: "ok", address: val($e.ANTHROPIC_BASE_URL), env_model: val($e.ANTHROPIC_MODEL), top_model: val(.model),
       provider: ([$elsewhere[] | select((($e[.] // "") | tostring | length) > 0)] | .[0]),
       auth: ((($e.ANTHROPIC_AUTH_TOKEN // "") | tostring | length) > 0 or (($e.ANTHROPIC_API_KEY // "") | tostring | length) > 0
              or ((.apiKeyHelper // "") | tostring | length) > 0)}
  end'

# A settings JSON string (a launch's --settings) as a layer; empty when the launch passed none; "-" when it is not known.
_claude_route_json_layer() { # <settings json | "" | ->
  case "$1" in
    "") printf '{"state":"absent"}' ;;
    -) printf '{"state":"unknown"}' ;;
    *) printf '%s' "$1" | jq -c --argjson elsewhere "$(_claude_route_elsewhere)" "$_CLAUDE_ROUTE_LAYER_JQ" 2>/dev/null || printf '{"state":"unreadable"}' ;;
  esac
}

# A settings file as a layer: absent when there is no file, unreadable when it is there and cannot be read or parsed.
_claude_route_file_layer() { # <file or "">
  local f="$1"
  [ -n "$f" ] || { printf '{"state":"absent"}'; return 0; }
  if [ ! -e "$f" ] && [ ! -L "$f" ]; then printf '{"state":"absent"}'; return 0; fi
  if [ ! -f "$f" ] || [ ! -r "$f" ]; then printf '{"state":"unreadable"}'; return 0; fi
  jq -c --argjson elsewhere "$(_claude_route_elsewhere)" "$_CLAUDE_ROUTE_LAYER_JQ" "$f" 2>/dev/null || printf '{"state":"unreadable"}'
}

# A live process as a shell layer: its environment's address, model and token/key presence. Read from its proc entry; the
# values it holds are never printed or kept beyond these keys. Unknown when the entry cannot be read.
_claude_route_environ() { # <pid>
  local f="${CEL_PROC_DIR:-/proc}/$1/environ"
  [ -r "$f" ] || { printf '{"state":"unknown"}'; return 0; }
  tr '\0' '\n' <"$f" 2>/dev/null | jq -Rsc --argjson elsewhere "$(_claude_route_elsewhere)" '
    split("\n") as $l
    | def v($k): ([$l[] | select(startswith($k + "=")) | .[($k | length) + 1:]] | .[0]) // null;
      def val($x): if $x == null or $x == "" then null else $x end;
      {state: "ok", address: val(v("ANTHROPIC_BASE_URL")), env_model: val(v("ANTHROPIC_MODEL")), top_model: null,
       provider: ([$elsewhere[] | select(((v(.) // "") | length) > 0)] | .[0]),
       auth: (((v("ANTHROPIC_AUTH_TOKEN") // "") | length) > 0 or ((v("ANTHROPIC_API_KEY") // "") | length) > 0)}'
}

# A live process's argv: its --settings and --model, as the launch gave them. Unknown when the entry cannot be read.
_claude_route_argv() { # <pid>
  local f="${CEL_PROC_DIR:-/proc}/$1/cmdline"
  [ -r "$f" ] || { printf '{"state":"unknown"}'; return 0; }
  tr '\0' '\n' <"$f" 2>/dev/null | jq -Rsc '
    split("\n") as $l
    | def after($flag): ([range(0; $l | length) as $i | select($l[$i] == $flag) | $l[$i + 1]] | .[0])
        // ([$l[] | select(startswith($flag + "=")) | .[($flag | length) + 1:]] | .[0]) // null;
      {state: "ok", settings: after("--settings"), model: after("--model")}'
}

# A shown address: the scheme, the host and the path, without user info or a query; localhost is this box's 127.0.0.1.
_claude_route_shown() { # <address>
  local a="$1"
  a="${a%%[?#]*}"; a="${a%/}"
  if [[ "$a" =~ ^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@(.*)$ ]]; then a="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"; fi
  if [[ "$a" =~ ^([a-z]+://)localhost([:/].*)?$ ]]; then a="${BASH_REMATCH[1]}127.0.0.1${BASH_REMATCH[2]}"; fi
  printf '%s' "$a"
}

# THE READING. The address and the model are picked in the measured order; the route is what the address is: cel's door, cel's
# gateway, any other address (elsewhere), or no address at all with no token or key anywhere (the box's own login). An address
# with a token or key but none set by a file is Anthropic's own API (elsewhere).
claude_route_read() { # <cwd> <launch --settings json | "" | -> <launch --model or ""> <shell layer json>
  declare -F gateway_door_url >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway.sh"
  local cwd="$1" model="$3" shell="$4" owner layers picked addr route shown label auth prov addblk provblk
  owner="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  layers="$(jq -cn --argjson l "$(_claude_route_json_layer "$2")" \
    --argjson local "$(_claude_route_file_layer "${cwd:+$cwd/.claude/settings.local.json}")" \
    --argjson project "$(_claude_route_file_layer "${cwd:+$cwd/.claude/settings.json}")" \
    --argjson owner "$(_claude_route_file_layer "$owner/settings.json")" \
    --argjson shell "$shell" '{launch: $l, local: $local, project: $project, owner: $owner, shell: $shell}')"
  picked="$(jq -c --argjson layers "$layers" --arg model "$model" \
    --argjson env_order "$_CLAUDE_ROUTE_ENV_ORDER" --argjson top_order "$_CLAUDE_ROUTE_TOP_ORDER" '
    def pick($field; $order):
      reduce $order[] as $k ({done: false, from: null, value: null, blocked: null};
        if .done then . else ($layers[$k]) as $L
          | if ($L.state == "unknown" or $L.state == "unreadable") then .done = true | .blocked = $k
            elif $L[$field] != null then .done = true | .value = $L[$field] | .from = $k
            else . end end);
    pick("address"; $env_order) as $addr
    | pick("provider"; $env_order) as $prov
    | (if $model != "" then {done: true, value: $model, from: "--model", blocked: null}
       else pick("env_model"; $env_order) as $em
         | if $em.value != null or $em.blocked != null then $em else pick("top_model"; $top_order) end end) as $mod
    | {address: $addr.value, address_from: $addr.from, address_blocked: $addr.blocked,
       model: $mod.value, model_from: $mod.from, model_blocked: $mod.blocked,
       provider: $prov.value, provider_from: $prov.from, provider_blocked: $prov.blocked,
       auth: ([$layers[] | select(.state == "ok") | .auth] | any)}' <<<null)"
  IFS=$'\x1f' read -r auth prov addblk provblk addr < <(jq -r '[(.auth | tostring), .provider // "", .address_blocked // "",
    .provider_blocked // "", ((.address // "") | gsub("[[:cntrl:]]"; ""))] | join("\u001f")' <<<"$picked")
  label=""
  if [ -n "$prov" ]; then route=elsewhere; shown=""
  elif [ -n "$addblk$provblk" ]; then
    route=unknown; shown=""
    label="$(jq -rn --argjson l "$_CLAUDE_ROUTE_LABELS" --arg a "$addblk" --arg p "$provblk" '[$a, $p] | map(select(. != "")) | .[0] | $l[.]')"
  elif [ -n "$addr" ]; then
    shown="$(_claude_route_shown "$addr")"
    if [ "$shown" = "$(gateway_door_url)" ]; then route=door
    elif [ "$shown" = "$(gateway_url)" ]; then route=gateway
    else route=elsewhere; fi
  elif [ "$auth" = true ]; then route=elsewhere; shown="https://api.anthropic.com"
  else route=own; shown=""; fi
  jq -cn --argjson p "$picked" --arg route "$route" --arg address "$shown" --argjson labels "$_CLAUDE_ROUTE_LABELS" --arg blocked "$label" --arg prov "$prov" '
    {route: $route,
     address: (if $address == "" then null else $address end),
     address_from: (if $p.address_from == null then null else $labels[$p.address_from] end),
     model: $p.model,
     model_from: (if $p.model_from == null then null elif $p.model_from == "--model" then "--model" else $labels[$p.model_from] end),
     auth: $p.auth,
     address_blocked: (if $p.address_blocked == null then null else $labels[$p.address_blocked] end),
     model_blocked: (if $p.model_blocked == null then null else $labels[$p.model_blocked] end),
     provider: (if $prov == "" then null else $prov end),
     blocked_by: (if $route == "unknown" then $blocked else null end)}'
}

# THE READING OF A LIVE PROCESS: its own argv and environment, and the files of its folder and of the owner.
claude_route_of_pid() { # <pid> <cwd>
  local argv settings="-" model="" shell
  argv="$(_claude_route_argv "$1")"
  if [ "$(jq -r .state <<<"$argv")" = ok ]; then
    settings="$(jq -r '.settings // ""' <<<"$argv")"; model="$(jq -r '.model // ""' <<<"$argv")"
  fi
  shell="$(_claude_route_environ "$1")"
  claude_route_read "$2" "$settings" "$model" "$shell"
}

# What a request bills, from its route and its model spelling. The workspace's pool answers for the door; a model names its pool
# (gateway_model_pool); the omp/ spelling is the gateway's omp route, which no pool keeps.
claude_route_billing() { # <route> <model> <workspace pool>
  declare -F gateway_model_pool >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway.sh"
  local route="$1" model="$2" pool
  case "$route" in
    door) [ -n "$3" ] && printf 'pool:%s' "$3" || printf 'door:none' ;;
    gateway)
      if [ -z "$model" ]; then printf unknown
      elif [[ "$model" == "$GATEWAY_OMP_PREFIX"/* ]]; then printf omp
      else
        pool="$(gateway_model_pool "$model")"
        if [ -n "$pool" ]; then printf 'pool:%s' "$pool"; else printf bare; fi
      fi ;;
    own) printf box-login ;;
    elsewhere) printf elsewhere ;;
    *) printf unknown ;;
  esac
}

# What the reading means for an apply, judged on where the requests go AFTER it, with the owner's file as it is then:
#   refuse   the box's own login or an address that is neither gateway nor door, or the gateway asked directly for another
#            pool's id, for a workspace that bills a pool: the work would be paid by a personal or another account
#   cut      omp/ or a bare id: the gateway refuses it after the apply (listed, not refused)
#   served   the workspace's own pool, through the door or straight to the gateway: the apply changes nothing for it
#   none     the workspace bills no pool (its pools check already names it)
#   unknown  the route or its model cannot be read: unread, never refused
claude_route_judge() { # <route> <billing> <workspace pool>
  local route="$1" billing="$2" wp="$3"
  case "$route" in
    unknown) printf unknown; return 0 ;;
  esac
  if [ -z "$wp" ]; then printf none; return 0; fi
  case "$billing" in
    unknown) printf unknown ;;
    box-login|elsewhere) printf refuse ;;
    omp|bare) printf cut ;;
    pool:*) if [ "${billing#pool:}" = "$wp" ]; then printf served; else printf refuse; fi ;;
    *) printf unknown ;;
  esac
}

# The owner's settings file, as its lines: the model keys he sets, each as it is and as it would be on his own work's pool (the
# box default pool), the address shown without user info or a query, and the token, key and helper as dots. An alias he does not set
# is added, on the pool, with the id cel's own launches give that alias. Nothing is written.
claude_route_owner_report() { # <default pool, may be empty>
  declare -F gateway_claude_alias_id >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway.sh"
  local f="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" pool="${1:-}" layer addr
  local al_opus al_sonnet al_haiku al_fable
  al_opus="$(gateway_claude_alias_id opus)"; al_sonnet="$(gateway_claude_alias_id sonnet)"
  al_haiku="$(gateway_claude_alias_id haiku)"; al_fable="$(gateway_claude_alias_id fable)"
  if [ ! -e "$f" ]; then jq -nc --arg p "$f" '{path: $p, state: "absent"}'; return 0; fi
  if [ ! -f "$f" ] || [ ! -r "$f" ] || ! jq -e 'type == "object"' "$f" >/dev/null 2>&1; then
    jq -nc --arg p "$f" '{path: $p, state: "unreadable"}'; return 0
  fi
  jq -c --arg pool "$pool" --arg p "$f" --argjson mk "$_CLAUDE_ROUTE_MODEL_KEYS" --argjson sk "$_CLAUDE_ROUTE_SECRET_KEYS" \
    --arg opus "$al_opus" --arg sonnet "$al_sonnet" --arg haiku "$al_haiku" --arg fable "$al_fable" '
    # a claude id goes on the pool; an alias as the id it stands for, since the gateway serves no <pool>/opus; opusplan and best
    # stay, since Claude Code takes them through the alias lines, which stand in the lines on the pool
    def conv($v):
      ($v | tostring | sub("^omp/"; "")) as $b
      | ($b | sub("\\[1m\\]$"; "")) as $bare
      | {opus: $opus, sonnet: $sonnet, haiku: $haiku, fable: $fable}[$bare] as $id
      | if $pool == "" then $v
        elif $id != null then $pool + "/" + $id + $b[($bare | length):]
        elif ($bare | startswith("claude-")) and ($bare | index("/") == null) then $pool + "/" + $b
        else $v end;
    def alias_of: {ANTHROPIC_DEFAULT_OPUS_MODEL: $opus, ANTHROPIC_DEFAULT_SONNET_MODEL: $sonnet,
                   ANTHROPIC_DEFAULT_HAIKU_MODEL: $haiku, ANTHROPIC_DEFAULT_FABLE_MODEL: $fable};
    (.env // {}) as $e
    | (if ($e | type) != "object" then {} else $e end) as $env
    | ($mk | map(select(. as $k | ($env[$k] // null) != null)) ) as $have
    | ($mk | map(select(. as $k | ($env[$k] // null) == null and (alias_of | has($k)) and $pool != ""))) as $added
    | (if ($env.ANTHROPIC_BASE_URL // null) == null then null
       else ($env.ANTHROPIC_BASE_URL | sub("[?#].*$"; "") | sub("/+$"; "") | sub("://[^/@]*@"; "://")) end) as $base
    | {path: $p, state: "ok", pool: (if $pool == "" then null else $pool end),
       address: $base,
       secrets: [$sk[] | select(($env[.] // null) != null)],
       helper: ((.apiKeyHelper // null) != null),
       before: (reduce $have[] as $k ({}; . + {($k): $env[$k]}) + (if $base == null then {} else {ANTHROPIC_BASE_URL: $base} end)),
       after: (reduce $have[] as $k ({}; . + {($k): conv($env[$k])})
               + reduce $added[] as $k ({}; . + {($k): ($pool + "/" + alias_of[$k])})
               + (if $base == null then {} else {ANTHROPIC_BASE_URL: $base} end)),
       added: $added,
       top_model: (.model // null),
       top_after: (if (.model // null) == null then null else conv(.model) end)}' "$f" 2>/dev/null
}

# The project settings files of each given workspace (and its repos) that set an address, a token or key, a helper or a model:
# named by path and by the keys they set. Values are shown only for the address and the model.
claude_route_project_report() { # <workspace dir...>
  local d f found=""
  for d in "$@"; do
    [ -n "$d" ] || continue
    for f in "$d/.claude/settings.local.json" "$d/.claude/settings.json" "$d"/repos/*/.claude/settings.local.json "$d"/repos/*/.claude/settings.json; do
      [ -f "$f" ] && [ -r "$f" ] || continue
      jq -c --arg p "$f" '
        (.env // {}) as $e
        | ([$e | keys[] | select(. == "ANTHROPIC_BASE_URL" or . == "ANTHROPIC_MODEL" or . == "ANTHROPIC_AUTH_TOKEN" or . == "ANTHROPIC_API_KEY")]
           + (if (.apiKeyHelper // null) == null then [] else ["apiKeyHelper"] end)
           + (if (.model // null) == null then [] else ["model"] end)) as $keys
        | select(($keys | length) > 0)
        | {path: $p, keys: $keys,
           address: (if ($e.ANTHROPIC_BASE_URL // null) == null then null
                     else ($e.ANTHROPIC_BASE_URL | tostring | sub("[?#].*$"; "") | sub("/+$"; "") | sub("://[^/@]*@"; "://")) end),
           model: ($e.ANTHROPIC_MODEL // .model // null)}' "$f" 2>/dev/null && found=1
    done
  done
  return 0
}

# THE LIVE PEER OF A PROCESS'S CONNECTION, read from the TCP table as gateway-callers reads it: gateway, door, elsewhere, none (no
# connection), or unknown (the table cannot be read). It confirms or contradicts the reading; it never replaces it.
claude_route_peer() { # <pid>
  declare -F gateway_port >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway.sh"
  local out peer port
  out="$(ss -tnpH 2>/dev/null)" || { printf unknown; return 0; }
  peer="$(awk -v pid="pid=$1," 'index($0, pid) { print $5; exit }' <<<"$out")"
  [ -n "$peer" ] || { printf none; return 0; }
  port="${peer##*:}"
  if [ "$port" = "$(gateway_door_port)" ]; then printf door
  elif [ "$port" = "$(gateway_port)" ]; then printf gateway
  else printf elsewhere; fi
}
