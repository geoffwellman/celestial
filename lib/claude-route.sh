# shellcheck shell=bash
# cel claude-route - where a Claude Code goes (b304). Claude Code takes its address, token and model from its launch's
# --settings, the project's settings.local.json and settings.json, the owner's settings.json and its own shell, in that order
# (measured on Claude Code 2.1.358; CEL-b304-claude-route.design.md). This file is the one reader of that order: every
# surface that says where a Claude Code goes takes its answer from claude_route_read. A value that cannot be read is not
# known, never the box's own login. A token, key or helper is only checked for presence; no token is ever printed.
#
#   claude_route_read <cwd> <launch --settings json | "" | -> <launch --model or ""> <shell layer json>
#       -> {route, address, address_from, model, model_from, model_alias, auth, address_blocked, model_blocked}
#          route: door | gateway | elsewhere | own | unknown
#          model: the id asked for; an alias (opus, sonnet...) is looked up in the lines that say what it stands for
#   claude_route_of_pid <pid> <cwd>   the same for a live process (its argv and environment, read as cel reads them)
#   claude_route_billing <route> <model> <workspace pool>   what the request bills: pool:<p> | omp | bare | gone | unpooled | strange | box-login | elsewhere | unknown
#   claude_route_judge <route> <billing> <workspace pool>   refuse | cut | served | none | unknown, and why it matters
#   claude_route_owner_report <default pool>                the owner's settings file: its lines as they are and as they would be
#   claude_route_owner_back <kept prefixes json>            the same file after an undo: the pool names no account keeps, put back (b322)
#   claude_route_changed <owner object> <before|after>      the lines that change on one side, in the apply's and the undo's shape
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

# AN ADDRESS AS IT IS SHOWN, and as it is compared: the scheme, the host and the path, with no user info and no query; localhost is
# this box's 127.0.0.1. It is stripped in the jq that first reads it, from standard input: a raw address, which may hold a
# password, is never an argument of a process. One with an @ left in it (a / in its password, say) is not shown at all.
_CLAUDE_ROUTE_SHOWN_JQ='
  def shown: if type != "string" or . == "" then null
    else gsub("[[:cntrl:]]"; "") | capture("^(?<s>[A-Za-z][A-Za-z0-9+.-]*://)?(?<r>.*)$")
      | (.r | sub("^[^/]*@"; "") | sub("[?#].*$"; "") | sub("/+$"; "") | sub("^localhost(?=[:/]|$)"; "127.0.0.1")) as $r
      | if ($r | contains("@")) then "an address that cel does not show" else (.s // "") + $r end end;'
# A MODEL AS THE GATEWAY LISTS IT TO CLAUDE CODE. Claude Code takes only names that begin with claude-, so the gateway gives it
# every other one as claude-fable-5-dd- and the id written backwards, and turns it back when it is asked for (CLIProxyAPI,
# internal/client/claude/models). /model saves that form: omp/<id> or <pool>/<id> may stand so in a settings file, a launch or an
# environment. It is turned back in the jq that first reads it, so every judgement is on the id that is asked for. What stands
# behind it, Claude Code's [1m] or a thinking level in brackets, was never backwards.
_CLAUDE_ROUTE_PLAIN_JQ='
  def plain: if type != "string" then .
    else (capture("^claude-fable-5-dd-(?<id>.+?)(?<tail>\\([^()]*\\))?(?<ctx>\\[1m\\])?$") // null) as $m
      | if $m == null then . else ($m.id | explode | reverse | implode) + ($m.tail // "") + ($m.ctx // "") end end;'
# The lines that say what an alias stands for.
_CLAUDE_ROUTE_ALIAS_LINES='{"opus":"ANTHROPIC_DEFAULT_OPUS_MODEL","sonnet":"ANTHROPIC_DEFAULT_SONNET_MODEL","haiku":"ANTHROPIC_DEFAULT_HAIKU_MODEL","fable":"ANTHROPIC_DEFAULT_FABLE_MODEL"}'

# One settings object as a layer: its env's address and models, its top-level model, and whether it holds a token, a key or a
# helper (presence only). A file that is not a JSON object, or whose env is not one, is unreadable.
_CLAUDE_ROUTE_LAYER_JQ="$_CLAUDE_ROUTE_SHOWN_JQ$_CLAUDE_ROUTE_PLAIN_JQ"'
  def val($v): if ($v | type) == "string" and $v != "" then ($v | plain) else null end;
  if type != "object" or ((.env // {}) | type) != "object" then {state: "unreadable"}
  else (.env // {}) as $e
    | {state: "ok", address: ($e.ANTHROPIC_BASE_URL | shown), env_model: val($e.ANTHROPIC_MODEL), top_model: val(.model),
       alias: ('"$_CLAUDE_ROUTE_ALIAS_LINES"' | map_values(val($e[.]))),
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
  tr '\0' '\n' <"$f" 2>/dev/null | jq -Rsc --argjson elsewhere "$(_claude_route_elsewhere)" "$_CLAUDE_ROUTE_SHOWN_JQ$_CLAUDE_ROUTE_PLAIN_JQ"'
    split("\n") as $l
    | def v($k): ([$l[] | select(startswith($k + "=")) | .[($k | length) + 1:]] | .[0]) // null;
      def val($x): if $x == null or $x == "" then null else ($x | plain) end;
      {state: "ok", address: (v("ANTHROPIC_BASE_URL") | shown), env_model: val(v("ANTHROPIC_MODEL")), top_model: null,
       alias: ('"$_CLAUDE_ROUTE_ALIAS_LINES"' | map_values(val(v(.)))),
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

# THE READING. The address and the model are picked in the measured order; the route is what the address is: cel's door, cel's
# gateway, any other address (elsewhere), or no address at all with no token or key anywhere (the box's own login). An address
# with a token or key but none set by a file is Anthropic's own API (elsewhere).
claude_route_read() { # <cwd> <launch --settings json | "" | -> <launch --model or ""> <shell layer json>
  declare -F gateway_door_url >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway.sh"
  local cwd="$1" model="$3" shell="$4" owner picked addr route shown label auth prov addblk provblk
  owner="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  # the five layers, one a line, through standard input
  picked="$({ _claude_route_json_layer "$2"; echo
      _claude_route_file_layer "${cwd:+$cwd/.claude/settings.local.json}"; echo
      _claude_route_file_layer "${cwd:+$cwd/.claude/settings.json}"; echo
      if [ -n "${_CLAUDE_ROUTE_OWNER_LAYER:-}" ]; then printf '%s\n' "$_CLAUDE_ROUTE_OWNER_LAYER"
      else _claude_route_file_layer "$owner/settings.json"; echo; fi
      printf '%s\n' "$shell"; } | jq -cs --arg model "$model" \
    --argjson env_order "$_CLAUDE_ROUTE_ENV_ORDER" --argjson top_order "$_CLAUDE_ROUTE_TOP_ORDER" "$_CLAUDE_ROUTE_SHOWN_JQ$_CLAUDE_ROUTE_PLAIN_JQ"'
    {launch: .[0], local: .[1], project: .[2], owner: .[3], shell: .[4]} as $layers
    | def pick(f; $order):
        reduce $order[] as $k ({done: false, from: null, value: null, blocked: null};
          if .done then . else ($layers[$k]) as $L
            | if ($L.state == "unknown" or $L.state == "unreadable") then .done = true | .blocked = $k
              elif ($L | f) != null then .done = true | .value = ($L | f) | .from = $k
              else . end end);
      pick(.address; $env_order) as $addr
    | pick(.provider; $env_order) as $prov
    | (if $model != "" then {done: true, value: ($model | plain), from: "--model", blocked: null}
       else pick(.env_model; $env_order) as $em
         | if $em.value != null or $em.blocked != null then $em else pick(.top_model; $top_order) end end) as $asked
    # An alias is what its line says, picked as every env key is. opusplan and best run on two: they are looked up when both
    # lines name one pool, and stay as they are when not.
    | (($asked.value // "") | sub("\\[1m\\]$"; "")) as $bare
    | ({opus: ["opus"], sonnet: ["sonnet"], haiku: ["haiku"], fable: ["fable"], opusplan: ["opus", "sonnet"], best: ["fable", "opus"]}[$bare]) as $names
    | [($names // [])[] as $n | pick(.alias[$n]?; $env_order)] as $lines
    | (if $names == null then $asked
       elif any($lines[]; .blocked != null) then $asked + {value: null, blocked: ([$lines[].blocked | values] | .[0])}
       elif any($lines[]; .value == null) or ([$lines[].value | split("/")[0]] | unique | length) > 1 then $asked
       else $asked + {value: ($lines[0].value | if endswith("[1m]") then . else . + $asked.value[($bare | length):] end), alias: $asked.value} end) as $mod
    | {address: ($addr.value | shown), address_from: $addr.from, address_blocked: $addr.blocked,
       model: $mod.value, model_from: $mod.from, model_blocked: $mod.blocked, model_alias: $mod.alias,
       provider: $prov.value, provider_from: $prov.from, provider_blocked: $prov.blocked,
       auth: ([$layers[] | select(.state == "ok") | .auth] | any)}')"
  IFS=$'\x1f' read -r auth prov addblk provblk addr < <(jq -r '[(.auth | tostring), .provider // "", .address_blocked // "",
    .provider_blocked // "", .address // ""] | join("\u001f")' <<<"$picked")
  label=""
  if [ -n "$prov" ]; then route=elsewhere; shown=""
  elif [ -n "$addblk$provblk" ]; then
    route=unknown; shown=""
    label="$(jq -rn --argjson l "$_CLAUDE_ROUTE_LABELS" --arg a "$addblk" --arg p "$provblk" '[$a, $p] | map(select(. != "")) | .[0] | $l[.]')"
  elif [ -n "$addr" ]; then
    shown="$addr"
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
     model_alias: $p.model_alias,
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
# (gateway_model_pool); the omp/ spelling is the gateway's omp route, which no pool keeps. A plain id of the Codex accounts is
# unpooled: they are in no pool, and the gateway serves it after the apply as before. A claude id on a pool that is not there is gone:
# the gateway serves it to nobody. So is a pool in front of an alias, of another prefix or of an id of the Codex accounts (work/opus,
# work/omp/<id>): behind a pool it lists full claude ids only. Any other name is strange, behind a pool too: a spelling cel does
# not know. It is never passed over (the list says that cel cannot tell, and the apply refuses).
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
        if [ -n "$pool" ]; then
          local rest="${model#*"$pool"/}"; rest="${rest%"[1m]"}"; [[ "$rest" != *"("*")" ]] || rest="${rest%"("*}"
          case "$rest" in
            */*|opus|sonnet|haiku|fable|opusplan|best|default|inherit|gpt-*|codex-*|o[0-9]*) printf gone ;;
            claude-fable-5-dd-*) printf strange ;;
            claude-*) printf 'pool:%s' "$pool" ;;
            *) printf strange ;;
          esac
        else
          local bare="${model%"[1m]"}"; [[ "$bare" != *"("*")" ]] || bare="${bare%"("*}"
          if [[ "$bare" =~ ^[A-Za-z0-9._-]+/claude-[A-Za-z0-9._:-]+$ && "${bare%%/*}" != "$GATEWAY_OMP_PROVIDER" && "${bare%%/*}" != ompgw-claude ]]; then
            printf gone; return 0
          fi
          case "$bare" in
            opus|sonnet|haiku|fable|opusplan|best|default|inherit) printf bare ;;
            "$GATEWAY_OMP_PROVIDER"/*|ompgw-claude/*|ompgw/claude/*) printf bare ;;
            claude-fable-5-dd-*|*[!A-Za-z0-9._:-]*) printf strange ;;
            claude-*) printf bare ;;
            gpt-*|codex-*|o[0-9]*) printf unpooled ;;
            *) printf strange ;;
          esac
        fi
      fi ;;
    own) printf box-login ;;
    elsewhere) printf elsewhere ;;
    *) printf unknown ;;
  esac
}

# What the reading means for an apply, judged on where the requests go after it. The files are read as they are, since the apply
# changes none; the caller asks once more with the owner's file as his new lines make it (_CLAUDE_ROUTE_OWNER_LAYER):
#   refuse   the box's own login or an address that is neither gateway nor door, or the gateway asked directly for another
#            pool's id, for a workspace that bills a pool: the work would be paid by a personal or another account; or a model
#            name that cel cannot read, so that it cannot tell who would pay
#   cut      omp/, a bare id or one on a pool that is not there: the gateway refuses it after the apply (listed, not refused)
#   served   the workspace's own pool, through the door or straight to the gateway, or a model that is in no pool: the apply
#            changes nothing for it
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
    box-login|elsewhere|strange) printf refuse ;;
    omp|bare|gone) printf cut ;;
    unpooled) printf served ;;
    pool:*) if [ "${billing#pool:}" = "$wp" ]; then printf served; else printf refuse; fi ;;
    *) printf unknown ;;
  esac
}

# The owner's settings file: where it sends (route, as claude_route_read says it), its model lines as they are (before) and as they
# would be on his own work's pool, the box default pool (after), and what he has to do (wants):
#   lines  it sends to the gateway or its door, and the lines after are not the ones before
#   pool   it sends there, and no default pool is set, so its lines cannot be named
#   strange  it sends there and names models that cel cannot read, or on a pool that is not there (strange and gone, by
#          claude_route_billing): no line is given for them, and the apply refuses until one can be
#   null   nothing: the lines are on a pool already, or it sends to its own login, another address or another provider. An id on
#          a pool means nothing there and would be refused, so no line is ever given for such a file.
# An alias he does not set is added, on the pool, with the id cel's own launches give that alias. The address is shown without
# user info or a query; of a token, a key and a helper only the names are given, never a value. layer_after is the file with the
# new lines, as a layer of the reading. Nothing is written.
claude_route_owner_report() { # <default pool, may be empty>
  declare -F gateway_claude_alias_id >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway.sh"
  local f="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" pool="${1:-}" ids
  if [ ! -e "$f" ]; then jq -nc --arg p "$f" '{path: $p, state: "absent"}'; return 0; fi
  if [ ! -f "$f" ] || [ ! -r "$f" ] || ! jq -e 'type == "object" and ((.env // {}) | type) == "object"' "$f" >/dev/null 2>&1; then
    jq -nc --arg p "$f" '{path: $p, state: "unreadable"}'; return 0
  fi
  ids="$(jq -nc --arg o "$(gateway_claude_alias_id opus)" --arg s "$(gateway_claude_alias_id sonnet)" \
    --arg h "$(gateway_claude_alias_id haiku)" --arg f "$(gateway_claude_alias_id fable)" '{opus: $o, sonnet: $s, haiku: $h, fable: $f}')"
  local out m odd=()
  out="$(jq -c --arg pool "$pool" --arg p "$f" --arg prov "$GATEWAY_OMP_PROVIDER" --argjson mk "$_CLAUDE_ROUTE_MODEL_KEYS" --argjson sk "$_CLAUDE_ROUTE_SECRET_KEYS" \
    --argjson ids "$ids" --argjson pools "$(_gateway_pool_names_json)" --argjson lines "$_CLAUDE_ROUTE_ALIAS_LINES" --argjson elsewhere "$(_claude_route_elsewhere)" \
    --arg door "$(gateway_door_url)" --arg gateway "$(gateway_url)" "$_CLAUDE_ROUTE_SHOWN_JQ$_CLAUDE_ROUTE_PLAIN_JQ"'
    # a claude id goes on the pool; an alias as the id it stands for, since the gateway serves no <pool>/opus; opusplan and best
    # stay, since Claude Code takes them through the alias lines, which stand in the lines on the pool. What other runtimes put
    # before an id (their provider for the gateway) and omp/ come off, however many there are and on both sides of a pool: the
    # gateway serves none of them after the apply, and a line that kept one would be given to him as good. A pool he named
    # himself stays his choice, for an alias too. A level in brackets and [1m] stay behind the id. A name that is written
    # backwards and could not be turned round (plain) gets no pool: it would then look like one that cel can read.
    def bared: sub("^((" + $prov + "|ompgw-claude|ompgw/claude|omp)/)+"; "");
    def conv($v):
      ($v | tostring | plain) as $said
      | ($said | bared) as $b
      | ([$pools[] | select(. as $p | $b | startswith($p + "/"))] | .[0]) as $his
      | (if $his == null then $b else $b[($his | length) + 1:] | bared end) as $rest
      | ($rest | capture("^(?<id>.*?)(\\([^()]*\\))?(\\[1m\\])?$") | .id) as $bare
      | $ids[$bare] as $id
      | (if $id != null then ($his // $pool) + "/" + $id + $rest[($bare | length):]
         elif ($bare | startswith("claude-") and (startswith("claude-fable-5-dd-") | not)) and ($bare | index("/") == null) then ($his // $pool) + "/" + $rest
         elif $his == null then $rest
         elif $his == $pool and ($bare | IN("opusplan", "best", "default", "inherit")) then $rest
         elif $bare | test("^(gpt-|codex-|o[0-9])[^/]*$") then $rest
         else $his + "/" + $rest end) as $to
      | if $to == $said then $v else $to end;
    (.env // {}) as $env
    | ($env.ANTHROPIC_BASE_URL | shown) as $base
    | ([$elsewhere[] | select((($env[.] // "") | tostring | length) > 0)] | .[0]) as $provider
    | ([$sk[] | select((($env[.] // "") | tostring | length) > 0)]) as $secrets
    | (((.apiKeyHelper // "") | tostring | length) > 0) as $helper
    | (if $provider != null then "elsewhere" elif $base == $door then "door" elif $base == $gateway then "gateway"
       elif $base != null or $helper or ($secrets | length) > 0 then "elsewhere" else "own" end) as $route
    | ($route == "door" or $route == "gateway") as $ours
    | ($ours and $pool != "") as $moves
    | ([$mk[] | select(. as $k | ($env[$k] // null) != null)]) as $have
    | (if $base == null then {} else {ANTHROPIC_BASE_URL: $base} end) as $at
    | (.model // null) as $top
    | (reduce $have[] as $k ({}; . + {($k): $env[$k]}) + $at) as $before
    | (if $moves then reduce $have[] as $k ({}; . + {($k): conv($env[$k])})
         + reduce ($lines | to_entries[] | select(($env[.value] // null) == null)) as $a ({}; . + {($a.value): ($pool + "/" + $ids[$a.key])}) + $at
       else $before end) as $after
    | (if $moves and $top != null then conv($top) else $top end) as $top_after
    | {path: $p, state: "ok", route: $route, provider: $provider, pool: (if $pool == "" then null else $pool end), address: $base,
       secrets: $secrets, helper: $helper, before: $before, after: $after, top_model: $top, top_after: $top_after,
       wants: (if $ours and $pool == "" then "pool" elif $before != $after or $top != $top_after then "lines" else null end),
       models: (if $ours then [$after[$have[]], $top_after | values | tostring | plain | select(. != "")] | unique else [] end),
       layer_after: {state: "ok", address: $base, env_model: ($after.ANTHROPIC_MODEL // null | plain), top_model: ($top_after | plain), provider: $provider,
         auth: ($helper or ($secrets | length) > 0), alias: ($lines | map_values($after[.] // null | plain))}}' "$f" 2>/dev/null)" && [ -n "$out" ] || return 1
  while IFS= read -r m; do
    [ -z "$m" ] || case "$(claude_route_billing gateway "$m" "")" in strange|gone) odd+=("$m") ;; esac
  done < <(jq -r '.models[]' <<<"$out")
  if [ "${#odd[@]}" -eq 0 ]; then jq -c 'del(.models) + {strange: []}' <<<"$out"
  else printf '%s\n' "${odd[@]}" | jq -Rnc --argjson o "$out" '[inputs] as $s | $o | del(.models) + {strange: $s, wants: "strange"}'; fi
}

# THE LINES THAT CHANGE, in one shape for the apply's list and the undo's note (one shape, so the two never say it differently): the
# side's keys whose value differs from the other side, and the model when it differs. A token, a key or a helper is never in it, not
# even as dots, so a copied block cannot put dots over a secret. Prints the JSON, indented; "{}" when nothing changes.
_CLAUDE_ROUTE_CHANGED_JQ='def changed($env; $other; $model; $was): ($env | with_entries(select(.value != $other[.key]))) as $e
  | (if $model != $was and $model != null then {model: $model} else {} end) + (if $e == {} then {} else {env: $e} end);'
claude_route_changed() { # <owner file object> <before|after>
  if [ "$2" = after ]; then jq "$_CLAUDE_ROUTE_CHANGED_JQ"' changed(.after; .before; .top_after; .top_model)' <<<"$1"
  else jq "$_CLAUDE_ROUTE_CHANGED_JQ"' changed(.before; .after; .top_model; .top_after)' <<<"$1"; fi
}

# WHAT THE OWNER'S FILE NEEDS AFTER AN UNDO (b322). The undo leaves no pool on a prefix no account keeps, so a model line that names
# such a pool gets its plain name back; brackets and [1m] stay behind the id; an alias, a plain id and a model on a kept pool stay. A
# file that sends to the gateway needs its model lines only; one that sends to the door needs its address and its key back to the
# gateway's too, since the door refuses a plain name (the key is named, never shown). A name cel cannot read is strange: named, no line.
# Only a file whose address is the gateway or its door can need anything. Read only; nothing is written. A token, a key and a helper
# are never in the output. Prints {path, state: absent|unreadable|ok, wants: null|lines|door|strange, before, after, top_model,
# top_after, strange, key, sessions, before_block, after_block}; the blocks are claude_route_changed's shape.
_CLAUDE_ROUTE_SESSIONS_SAY='An open Claude Code session of yours is refused until the old lines are back and it is started again (claude --continue or --resume): /model does not bring it back, and a new session answers at once.'
_CLAUDE_ROUTE_BACK_JQ='
  def unwrapped: sub("^(celgw|celgw-codex|ompgw|ompgw-claude|ompgw-codex|gw)/"; "") | sub("^(omp|anthropic|claude)/"; "");
  def core: sub("\\[1m\\]$"; "") | sub("\\([^()]*\\)$"; "");
  def readable: core as $c
    | ($c | IN("opus", "sonnet", "haiku", "fable", "opusplan", "best", "default", "inherit"))
      or ($c | test("^(gpt-|codex-|o[0-9])[A-Za-z0-9._:-]*$"))
      or ($c | test("^claude-[A-Za-z0-9._:-]+$") and (startswith("claude-fable-5-dd-") | not));
  # a value as the undo leaves it: {to} for the plain name, {strange} for one cel cannot read, {} when it stays
  def back($kept):
    if type != "string" or . == "" then {}
    else plain | unwrapped as $u
      | (if ($u | contains("/")) then ($u | split("/")[0]) else null end) as $pool
      | ($u | if $pool == null then . else .[($pool | length) + 1:] end) as $rest
      | if ($rest | readable | not) then {strange: true}
        elif $pool == null or ($kept | index($pool)) != null then {}
        else {to: $rest} end
    end;
  def keyset($e; $k): ($e[$k] | type) == "string" and $e[$k] != "";
  (.env // {}) as $e
  | ($e.ANTHROPIC_BASE_URL | shown) as $addr
  | ([$elsewhere[] | select((($e[.] // "") | tostring | length) > 0)] | .[0]) as $provider
  | (if $provider != null then null elif $addr == $door then "door" elif $addr == $gateway then "gateway" else null end) as $route
  | ([$mk[] as $k | select(keyset($e; $k)) | {k: $k, raw: $e[$k], b: ($e[$k] | back($kept))}]) as $envs
  | (if (.model | type) == "string" and .model != "" then {raw: .model, b: (.model | back($kept))} else null end) as $top
  | ([$envs[] | select(.b.to != null)]) as $moved
  | ([$envs[] | select(.b.strange == true) | .k] + (if $top != null and $top.b.strange == true then ["model"] else [] end)) as $strange
  | ($moved | map({key: .k, value: .raw}) | from_entries) as $bef
  | ($moved | map({key: .k, value: .b.to}) | from_entries) as $aft
  | (if $top != null and $top.b.to != null then $top.b.to else ($top.raw // null) end) as $top_after
  | (if $route == null then {} else {
      wants: (if $route == "door" then "door" elif ($strange | length) > 0 then "strange"
              elif (($moved | length) > 0 or ($top != null and $top.b.to != null)) then "lines" else null end),
      before: ($bef + (if $route == "door" then {ANTHROPIC_BASE_URL: $addr} else {} end)),
      after: ($aft + (if $route == "door" then {ANTHROPIC_BASE_URL: $gateway} else {} end)),
      top_model: ($top.raw // null), top_after: $top_after, strange: $strange,
      key: (if $route != "door" then null else {
        name: (if ((.apiKeyHelper // "") | tostring | length) > 0 then "apiKeyHelper"
               elif keyset($e; "ANTHROPIC_AUTH_TOKEN") then "ANTHROPIC_AUTH_TOKEN"
               elif keyset($e; "ANTHROPIC_API_KEY") then "ANTHROPIC_API_KEY"
               else "apiKeyHelper" end),
        after: "the gateway'"'"'s key, not shown"} end)} end) as $r
  | {path: $p, state: "ok", wants: null, before: {}, after: {}, top_model: null, top_after: null, strange: [], key: null}
    + $r + {sessions: $s}'

claude_route_owner_back() { # <kept prefixes json>
  declare -F gateway_door_url >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway.sh"
  local f="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" kept="${1:-[]}" out
  local none='{path: $p, state: $st, wants: null, before: {}, after: {}, top_model: null, top_after: null, strange: [], key: null,
    sessions: $s, before_block: "{}", after_block: "{}"}'
  if [ ! -e "$f" ] && [ ! -L "$f" ]; then
    jq -nc --arg p "$f" --arg st absent --arg s "$_CLAUDE_ROUTE_SESSIONS_SAY" "$none"; return 0
  fi
  # one object and nothing after it: two documents would make two answers of one
  if [ ! -f "$f" ] || [ ! -r "$f" ] || ! jq -es 'length == 1 and (.[0] | type == "object" and ((.env // {}) | type) == "object")' "$f" >/dev/null 2>&1; then
    jq -nc --arg p "$f" --arg st unreadable --arg s "$_CLAUDE_ROUTE_SESSIONS_SAY" "$none"; return 0
  fi
  out="$(jq -c --argjson kept "$kept" --argjson mk "$_CLAUDE_ROUTE_MODEL_KEYS" --argjson elsewhere "$(_claude_route_elsewhere)" \
    --arg door "$(gateway_door_url)" --arg gateway "$(gateway_url)" --arg p "$f" --arg s "$_CLAUDE_ROUTE_SESSIONS_SAY" \
    "$_CLAUDE_ROUTE_SHOWN_JQ$_CLAUDE_ROUTE_PLAIN_JQ$_CLAUDE_ROUTE_BACK_JQ" "$f")" && [ -n "$out" ] || return 1
  jq -c --arg b "$(claude_route_changed "$out" before)" --arg a "$(claude_route_changed "$out" after)" \
    '. + {before_block: $b, after_block: $a}' <<<"$out" || return 1
}

# The project settings files of each given workspace (and its repos) that set an address, a token or key, a helper or a model:
# named by path and by the keys they set. Values are shown only for the address and the model.
claude_route_project_report() { # <workspace dir...>
  local d f found=""
  for d in "$@"; do
    [ -n "$d" ] || continue
    for f in "$d/.claude/settings.local.json" "$d/.claude/settings.json" "$d"/repos/*/.claude/settings.local.json "$d"/repos/*/.claude/settings.json; do
      [ -f "$f" ] && [ -r "$f" ] || continue
      jq -c --arg p "$f" "$_CLAUDE_ROUTE_SHOWN_JQ$_CLAUDE_ROUTE_PLAIN_JQ"'
        (.env // {}) as $e
        | ([$e | keys[] | select(. == "ANTHROPIC_BASE_URL" or . == "ANTHROPIC_MODEL" or . == "ANTHROPIC_AUTH_TOKEN" or . == "ANTHROPIC_API_KEY")]
           + (if (.apiKeyHelper // null) == null then [] else ["apiKeyHelper"] end)
           + (if (.model // null) == null then [] else ["model"] end)) as $keys
        | select(($keys | length) > 0)
        | {path: $p, keys: $keys,
           address: ($e.ANTHROPIC_BASE_URL | shown),
           model: ($e.ANTHROPIC_MODEL // .model // null | plain)}' "$f" 2>/dev/null && found=1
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
