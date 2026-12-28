# shellcheck shell=bash
# cel quota - how much credit a provider has left, asked of the provider.
#
# "The key is set" is not "the account can pay". Ask for the remaining balance
# before spawning a pane and veto a route that cannot finish the job.
# Never a hard dependency: any failure to learn the number is `unknown`,
# and unknown NEVER vetoes.
#
# Per-provider shape lives in agents.yaml providers.<p>.balance:
#   url        GET endpoint, bearer-authenticated with the provider's key_env
#   jq         expression over the response producing a NUMBER of `unit`
#   available  optional jq producing a boolean; false is a veto on its own
#   unit       usd (informational)
#   floor      below this the route is vetoed
# Cached five minutes under ~/.local/share/cel/quota/, keyed by provider and
# key fingerprint, so a steward tick or a burst of delegations does not hammer
# anyone's API.
[ -n "${_CEL_QUOTA:-}" ] && return 0
_CEL_QUOTA=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/manifest.sh
. "${BASH_SOURCE[0]%/*}/manifest.sh"
# shellcheck source=lib/config.sh
. "${BASH_SOURCE[0]%/*}/config.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"

_quota_dir() { printf '%s' "${CEL_QUOTA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/quota}"; }
_QUOTA_TTL="${CEL_QUOTA_TTL:-300}"

provider_balance() { # <provider> <key>
  _mq -r --arg p "$1" --arg k "$2" '.providers[$p].balance[$k] // "" | tostring'
}

# The four manifest facts a balance read needs - its url, its jq, its availability program and the name of its key
# variable - from ONE read of the provider's entry, separated by a unit separator (no field is ever empty by collapse).
_quota_facts() { # <provider>
  _mq -r --arg p "$1" '.providers[$p] as $e
    | [$e.balance.url, $e.balance.jq, $e.balance.available, $e.key_env]
    | map(. // "" | tostring | sub("\n+\\z"; "")) | join("\u001f")' # no newline at an end, as $( ) leaves none
}

# Read the provider key with workspace overrides in a subshell. The caller's
# environment is the fallback, but workspace overrides never leak back into
# it or into a later workspace. An absent key is handled by the caller.
# The key variable's name is the third argument when the caller has read it
# (quota_remaining reads the manifest once for all four facts); else it is read here.
_quota_key() { # <provider> [wsdir] [key variable name]
  local keyenv="${3-}"
  [ $# -ge 3 ] || keyenv="$(provider_get "$1" key_env)"
  [ -n "$keyenv" ] || return 0
  local d="${2:-}"
  [ -n "$d" ] || d="$(ws_current 2>/dev/null || true)"
  ( set +u
    [ -n "$d" ] && eval "$(ws_env_exports "$d" 2>/dev/null)" >/dev/null 2>&1
    printf '%s' "${!keyenv:-}" )
}

# WHY A CREDIT READ CAME BACK EMPTY. "There is no key for this provider in
# this workspace" is a fact about where you are standing (credit is
# workspace-scoped on purpose); "I asked and could not tell" is a fault. One
# word for both makes every workspace without an OpenRouter key read as broken.
#
#   ok      a number was read
#   no_key  this provider declares a balance and this workspace has no key
#   unknown asked and could not tell (or the provider declares no balance)
quota_state() { # <provider> [wsdir] [remaining]
  local p="$1" d="${2:-}" r="${3:-}"
  local url jqx; url="$(provider_balance "$p" url)"; jqx="$(provider_balance "$p" jq)"
  if [ -n "$url" ] && [ -n "$jqx" ] && [ -z "$(_quota_key "$p" "$d")" ]; then
    printf no_key; return 0
  fi
  [ -n "$r" ] || r="$(quota_remaining "$p" "$d")"
  [ "$r" = unknown ] && { printf unknown; return 0; }
  printf ok
}

# How that state reads to a human. One word each was the whole requirement.
quota_state_human() { # <state>
  case "$1" in
    no_key) printf 'unknown - no key in this workspace' ;;
    unknown) printf 'unknown - asked and could not tell' ;;
    *) printf ok ;;
  esac
}

# <number> | unknown. Number is the remaining credit in the provider's unit,
# possibly negative (DeepSeek reports overdrawn accounts as such). `unknown`
# for: no balance config, no key, network failure, unparseable response.
quota_remaining() { # <provider> [wsdir]
  local p="$1" d="${2:-}"
  # test seam: a script that prints a number or `unknown`
  if [ -n "${CEL_QUOTA_STUB:-}" ]; then "$CEL_QUOTA_STUB" "$p" 2>/dev/null || printf unknown; return 0; fi
  # cut by expansion and not by `read`, which stops at a newline: a filter written over two lines stays whole
  local facts url jqx avail keyenv; facts="$(_quota_facts "$p")"
  url="${facts%%$'\x1f'*}"; facts="${facts#*$'\x1f'}"
  jqx="${facts%%$'\x1f'*}"; facts="${facts#*$'\x1f'}"
  avail="${facts%%$'\x1f'*}"; keyenv="${facts#*$'\x1f'}"
  [ -n "$url" ] && [ -n "$jqx" ] || { printf unknown; return 0; }

  # The KEY decides the account, so the cache is per provider AND per key
  # (by fingerprint, never the key itself): two workspaces with different
  # keys are different accounts, and a workspace with no key must read
  # `unknown` rather than borrow a neighbour's balance.
  local key; key="$(_quota_key "$p" "$d" "$keyenv")"
  [ -n "$key" ] || { printf unknown; return 0; }
  local fp; fp="$(printf '%s' "$key" | sha256sum | cut -c1-12)"
  local cache="$(_quota_dir)/$p.$fp"
  if [ -f "$cache" ]; then
    local age=$(( $(date +%s) - $(stat -c %Y "$cache" 2>/dev/null || echo 0) ))
    [ "$age" -lt "$_QUOTA_TTL" ] && { cat "$cache"; return 0; }
  fi
  local resp; resp="$(printf 'Authorization: Bearer %s\n' "$key" |
    curl -sf -m 10 "$url" -H @- 2>/dev/null || true)"
  [ -n "$resp" ] || { printf unknown; return 0; }

  local n
  n="$(printf '%s' "$resp" | jq -r "$jqx" 2>/dev/null || true)"
  # a provider that says "not available" outright is exhausted whatever the
  # number reads - report the floor-breaking value so callers need one rule
  if [ -n "$avail" ] && [ "$(printf '%s' "$resp" | jq -r "$avail" 2>/dev/null || echo true)" = "false" ]; then
    case "$n" in ''|null) n=0;; esac
  fi
  case "$n" in
    ''|null) printf unknown; return 0;;
    *[!0-9.eE+-]*) printf unknown; return 0;;
  esac
  mkdir -p "$(_quota_dir)"; printf '%s' "$n" > "$cache"
  printf '%s' "$n"
}

# --- SUBSCRIPTIONS ----------------------------------------------------------
#
# A key with credit on it is only half of what the fleet spends. The other
# half is SIGNED-IN SUBSCRIPTIONS - Claude (Max, through Claude Code and
# through pi's OAuth) and Codex (ChatGPT, through omp). A five hour window at
# 100% stops every worker on that account just as hard as an empty balance
# does, and it does it without a single error message anywhere the operator
# looks.
#
# A TOKEN IS NEVER PRINTED, ANYWHERE. These are live bearer credentials for
# the owner's own accounts, and this file is read by `cel quota`, by the
# steward's mail and by a dashboard served over
# a tailnet.
#
# AN ACCOUNT IS WHERE IT IS SIGNED IN, NOT WHICH TOKEN IT HOLDS. Tokens are
# refreshed at will, so an identity derived from one would mint a new
# "account" on every refresh. The identity is the credential's HOME -
# `claude/pi`, `claude/claude-code`, `codex/<account_id>`,
# `gateway/<provider>/<short id>` - which survives a refresh, and the cache
# file keyed by it is OVERWRITTEN rather than joined by a sibling. Files that
# match no current identity are swept on the next list.
_sub_cache_dir() { printf '%s' "${CEL_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/cel}"; }
_SUB_TTL="${CEL_SUB_TTL:-60}"
# A reading older than this starts a background read when `cel quota` is asked.
_QUOTA_REFRESH_SECS="${CEL_QUOTA_REFRESH_SECS:-$_SUB_TTL}"

# THE FILE NAME IS A HASH, NEVER THE ACCOUNT ID. Account ids come out of
# credential and provider documents - a `/` or `..` in one is not a path the
# cache may follow - so the name is derived from provider+account and the
# identity itself travels inside the JSON. The provider prefix is cosmetic and
# kept only when it is plain.
#
# A VAULT SIGN-IN IS ITS OWN FILE (b256). Two vault sign-ins can share an account
# value: one person in two organisations has one email, and a file with no uuid has
# no other field to tell them apart. So a vault sign-in's name also takes the name of
# its sign-in file - the one CLIProxyAPI gave it, which carries its organisation's
# hash and its email and survives a token refresh - and the caller passes that as the
# third argument. Every other account is named by provider and account alone, as it
# always was.
_sub_cache_file() { # <provider> <account> [<vault sign-in file name>]
  local p="$1" h
  # the first 16 hex digits by expansion, not a cut: the same characters
  if [ -n "${3:-}" ]; then h="$(printf '%s\t%s\t%s' "$1" "$2" "$3" | sha256sum)"
  else h="$(printf '%s\t%s' "$1" "$2" | sha256sum)"; fi
  h="${h:0:16}"
  case "$p" in ''|*[!a-z0-9]*) p=x ;; esac
  printf '%s/subscription-%s-%s.json' "$(_sub_cache_dir)" "$p" "$h"
}

# ONE FILE IS PUBLISHED WHOLE: a 0600 temp sibling (mktemp's mode), renamed
# over the target, so a reader sees the old answer or the new one and never a
# truncated half. The dot-prefixed temp never matches a reader's glob.
_sub_cache_put() { # <file> <doc>
  local dir tmp
  # the parent by expansion (a cache file is always a path with a directory in it): no dirname process
  case "$1" in */*) dir="${1%/*}" ;; *) dir=. ;; esac
  mkdir -p "$dir"; chmod 700 "$dir" 2>/dev/null || true
  tmp="$(mktemp "$dir/.subscription.XXXXXX")" || return 1
  if printf '%s' "$2" > "$tmp" && mv -f -- "$tmp" "$1"; then return 0; fi
  rm -f -- "$tmp"; return 1
}

# ONE WRITER OF THE CACHE SET AT A TIME: a list's publish-and-sweep and a
# single account's write serialise on one flock, so one run cannot sweep a file
# another is publishing. Held for the writes only - never across a network
# read - and a lock that cannot be had in ten seconds is not a reason to leave
# the cache stale, so the write then goes ahead (each file is still atomic).
_sub_cache_locked() { # <cmd...>
  local dir fd="" rc=0; dir="$(_sub_cache_dir)"
  mkdir -p "$dir"; chmod 700 "$dir" 2>/dev/null || true
  # braced: a bare `exec ... 2>/dev/null` silences every later stderr write
  if command -v flock >/dev/null 2>&1 && { exec {fd}>"$dir/.subscription.lock"; } 2>/dev/null; then
    flock -w 10 "$fd" || true
  else fd=""; fi
  "$@" || rc=$?
  [ -z "$fd" ] || exec {fd}>&-
  return "$rc"
}

# A WINDOW WHOSE RESET HAS PASSED HAS NO NUMBER (AH-261116). A reading is
# about one window, and once that window's `resets_at` is behind us the
# reading describes a window that is over: the new one started at nothing and
# nobody has read it. So the window keeps its name and scope, loses its number
# and its reset, and carries `reset: true` - "reset, no fresh reading" - until
# a fresh read replaces it. For anything that alerts it is 0%: never over a
# threshold, never at risk, never a veto. For anything that draws it, it is
# unknown, never the old number.
#
# THIS IS THE ONE RULE. `cel quota`, `cel fleet`, the steward and the
# dashboard's feed all read subscription rows through `sub_row_now`, and the
# pace projection reads resets through `sub_epoch`. The steward once quoted
# "97% now, ~97% at reset 02:09:59Z" four hours after that reset because its
# own copy of the check could read `...T02:09:59Z` and not Anthropic's
# `...T02:09:59.995970+00:00`; one reader of the timestamp means one answer.
#
# `sub_epoch`: an ISO-8601 time - fraction and offset optional, `Z` or
# `+hh:mm` - or epoch seconds or milliseconds, as epoch seconds; null when it
# is none of those (no reset known, which is not a reset).
#
# A LAST-KNOWN NUMBER HAS A SHELF LIFE (AH-261118). A window the reads keep
# failing on keeps its last number (_sub_carry_last), and for a few minutes
# that is the best answer there is. Hours on it is a floor, not a reading - a
# week only climbs until it resets - and an account whose refresh token was
# refused stays unread until a human signs it in again. So a last-known window
# read more than CEL_SUB_UNREAD_AFTER_H hours ago (default 2) is also
# `unread: true`: it is still drawn and still vetoes at 100%, but nothing
# forecasts from it - the steward says the account has not been read since
# then, why, and what to do instead (quota_unread).
_SUB_UNREAD_SECS="${CEL_SUB_UNREAD_AFTER_H:-2}"
case "$_SUB_UNREAD_SECS" in ''|*[!0-9]*) _SUB_UNREAD_SECS=2 ;; esac
_SUB_UNREAD_SECS=$(( _SUB_UNREAD_SECS * 3600 ))
_SUB_RESET_JQ='
def sub_epoch:
  if type == "number" then (if . > 100000000000 then . / 1000 else . end)
  elif type == "string" then
    ((capture("^(?<d>[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2})(\\.[0-9]+)?(?<z>Z|[+-][0-9]{2}:?[0-9]{2})?$")
      | ((.d | sub(" "; "T")) + "Z" | fromdateiso8601)
        - (if (.z // "Z") == "Z" then 0
           else (.z | capture("^(?<s>[+-])(?<h>[0-9]{2}):?(?<m>[0-9]{2})$")
                 | ((.h | tonumber) * 3600 + (.m | tonumber) * 60) * (if .s == "-" then -1 else 1 end)) end))? // null)
  else null end;
def sub_window_now:
  if type == "object" and .reset != true
     and (((.resets_at // null) | sub_epoch) as $r | $r != null and $r <= now)
  then del(.stale, .read_at, .unread) + {used_pct: null, resets_at: null, reset: true}
  elif type == "object" and .stale == true
     and (((.read_at // null) | sub_epoch) as $t | $t != null and $t <= now - '"$_SUB_UNREAD_SECS"')
  then . + {unread: true}
  else . end;
def sub_row_now:
  if type == "object" and ((.windows // null) | type) == "array"
  then .windows |= map(sub_window_now) else . end;
'

# A FAILED READ DOES NOT ERASE THE LAST ONE. When a fresh read answers nothing
# - the provider is down, rate-limited, the token stale - the row it writes has
# no windows, and the reading it replaces is the only record of them. So every
# window of that reading stays on the row:
#
#   - one that has reset since is reset, with no number ("reset, no fresh
#     reading");
#   - one still running keeps its number as the LAST KNOWN one - `stale: true`
#     and `read_at`, when that reading was taken (the old file's time, or the
#     time it already carried). A week spent to 100% that has not reset is
#     still spent: dropping it made an exhausted account look fine until the
#     next read that worked. Everything that alerts or vetoes reads it as the
#     number it is; everything that says it says it is the last known one.
#
# NOR DOES IT MAKE A WORKING ACCOUNT LOOK BROKEN (b267). A row whose read failed
# (_cpa_unreadable_row) carries `extra.failed`: why, since when its reads have
# failed, and read_at, the last one that worked. An account that worked at that
# last reading keeps the state it had until its reads have failed for
# CEL_SUB_FAILING_AFTER_MIN minutes (default 30); from then on it is
# `unreadable`. A row that was not asked for (`held`: the provider said when it
# may be asked again) is no new failure, so it keeps the state it has. A sign-in
# the provider refused, and an account never read, are what they are at once.
#
# Reads the new row on stdin.
_SUB_FAILING_SECS="${CEL_SUB_FAILING_AFTER_MIN:-30}"
case "$_SUB_FAILING_SECS" in ''|*[!0-9]*) _SUB_FAILING_SECS=30 ;; esac
_SUB_FAILING_SECS=$(( _SUB_FAILING_SECS * 60 ))
_sub_carry_last() { # <cache-file>
  local doc read; doc="$(cat)"
  if [ -f "$1" ]; then
    read="$(date -u -d "@$(stat -c %Y "$1" 2>/dev/null || echo 0)" +%Y-%m-%dT%H:%M:%SZ)"
    jq -c --slurpfile o "$1" --arg read "$read" --argjson after "$_SUB_FAILING_SECS" "$_SUB_RESET_JQ"'
      if type == "object" and ((.windows // []) | length) == 0
      then .windows = [($o[0].windows // [])[]? | select(type == "object") | sub_window_now
                       | if .reset == true then . else . + {stale: true, read_at: (.read_at // $read)} end]
        | if (.extra.failed | type) != "object" then . else
            ($o[0].extra // {}) as $was
            | (if ($was.failed | type) == "object" then $was.failed else null end) as $f
            | (($f.since // null) as $s | if ($s | sub_epoch) != null then $s else (now | floor | todate) end) as $since
            | (if $f != null then $f.read_at elif $was.state == "enabled" or $was.state == "disabled" then $read else null end) as $good
            | .extra.failed += {since: $since, read_at: $good}
            | if ($was.state == "enabled" or $was.state == "disabled")
                 and (.extra.failed.held == true or (now - ($since | sub_epoch)) < $after)
              then .extra += {state: $was.state, reason: ($was.reason // "")} else . end
            | del(.extra.failed.held)
          end
      else . end' <<< "$doc" 2>/dev/null && return 0
  fi
  printf '%s\n' "$doc"
}

# One row as it stands now (see _SUB_RESET_JQ); a document jq cannot read is
# passed through untouched, as the cache always handed it on.
sub_row_now() {
  local doc; doc="$(cat)"
  jq -c "$_SUB_RESET_JQ"'sub_row_now' <<< "$doc" 2>/dev/null || printf '%s\n' "$doc"
}

# pi's stored OAuth token answers Anthropic's usage endpoint with both windows.
_SUB_ANTHROPIC_URL="${CEL_SUB_ANTHROPIC_URL:-https://api.anthropic.com/api/oauth/usage}"
# Read out of the Codex binary (0.153.2) rather than guessed: the CLI's own
# rate-limit display is served by `<chatgpt base>/wham/usage`, which answers a
# `RateLimitSnapshot` - `primary` and `secondary` RateLimitWindows of
# used_percent / window_minutes / resets_at. It is a GET and it changes
# nothing, so no inference has to be bought to read it.
_SUB_CODEX_URL="${CEL_SUB_CODEX_URL:-https://chatgpt.com/backend-api/wham/usage}"

# opencode's own usage endpoint. CLIProxyAPI does not hold this credential, so
# celestial reads the source directly.
_SUB_OPENCODE_URL="${CEL_SUB_OPENCODE_URL:-https://opencode.ai/zen/go/v1/usage}"

# `omp usage --json` holds REFRESHED OAUTH PER ACCOUNT and answers for all of
# them in one call, where a credential file on disk may hold a token long
# expired (`401 token_expired`) - and no amount of parsing fixes a stale
# token. So omp is a source when it is there; a box without it must degrade
# to the per-provider reads below, never to an error.
_sub_omp_usage() {
  command -v omp >/dev/null 2>&1 || return 0
  omp usage --json 2>/dev/null || true
}

# The rows omp's document becomes. `omp usage --json` answers
#
#   {generatedAt, reports: [...], accountsWithoutUsage, disabledCredentials,
#    capacity}
#
# and each report is {provider, fetchedAt, metadata:{accountId, email,
# planType, ...}, limits:[...]}. THE EMAIL AND THE ACCOUNT ID LIVE UNDER
# `.metadata`, not at the top of the report.
#
# `.limits[]` is the authoritative window list - reading a named subset
# (`.five_hour`/`.seven_day`) loses every scoped window - and each limit is
# {id, label, scope:{windowId,tier,modelId,...}, window:{id,label,durationMs,
# resetsAt}, amount:{used,limit,remaining,usedFraction,unit}, status}, which
# is exactly the shape a bar needs.
#
# tests/fixtures/omp-usage.json is a real answer with the identities
# replaced: a stub that disagrees with the tool tests nothing.
_sub_omp_rows() {
  local raw; raw="$(_sub_omp_usage)"
  [ -n "$raw" ] || return 0
  printf '%s' "$raw" | jq -c '
    def iso: if . == null then null
             elif type == "number"
             then ((if . > 100000000000 then . / 1000 else . end) | floor | todate)
             else . end;
    def wname($id; $ms): if $id != null and $id != "" then ($id | tostring)
                         elif $ms == null or $ms == 0 then "window"
                         elif $ms >= 604800000 then "7d"
                         elif $ms >= 86400000 then "1d"
                         else "5h" end;
    (.reports // .accounts // .usage // [])
    | if type == "array" then . else [.] end
    | .[]
    | select(type == "object")
    | . as $a
    | (.metadata // {}) as $m
    | ((.provider // "unknown") | ascii_downcase) as $p
    | {provider: (if $p == "anthropic" or $p == "claude" then "claude"
                  elif $p == "openai-codex" or $p == "codex" or $p == "chatgpt" then "codex"
                  elif ($p | startswith("opencode")) then "opencode"
                  else $p end),
       account: (($m.accountId // $m.account_id // $m.orgId // $m.email // $p) | tostring),
       label: (($m.email // $m.accountId // $m.account_id // $m.planType // $p) | tostring),
       source: "omp",
       windows: [ (.limits // .windows // [])[]
                  | select(type == "object")
                  | . as $w
                  | (($w.amount.usedFraction // $w.amount.used_fraction
                      // (if (($w.amount.limit // 0) > 0) and ($w.amount.used != null)
                          then ($w.amount.used / $w.amount.limit) else null end))) as $f
                  | select($f != null)
                  | {name: wname(($w.window.id // $w.scope.windowId);
                                 ($w.window.durationMs // $w.window.duration_ms)),
                     # A SCOPE IS A LABEL, NOT A SPECIAL CASE. A scoped window
                     # is per-tier or per-model - Claude 7 Day (Fable) and
                     # 7 days (gpt-reserve) are both this - and without the
                     # label it reads as a duplicate of the window beside it.
                     # The parenthetical in omp own label is preferred because
                     # it is already capitalised the way the provider says it.
                     scope: (($w.label // "" | capture("\\((?<s>[^)]+)\\)") | .s)?
                             // $w.scope.tier // $w.scope.modelId
                             // $w.scope.model.display_name // null),
                     used_pct: ($f * 100),
                     resets_at: (($w.window.resetsAt // $w.window.resets_at // $w.resetsAt // null) | iso)} ],
       extra: (($m.extra_usage.disabled_reason // $m.extraUsage.disabledReason
                // $a.extra_usage.disabled_reason // null) as $dr
               | if $dr != null
                 then {state: "disabled",
                       reason: (if ((($m.spend.enabled // $a.spend.enabled) // false) == false)
                                then "top-up is off" else ($dr | gsub("_"; " ")) end)}
                 elif ($a.ok // true) == false or (($a.limits // []) | length) == 0
                 then {state: "unreadable",
                       reason: ($a.error // "omp holds this credential but reported no usage for it")}
                 else {state: "enabled", reason: ""} end)}' 2>/dev/null || true
  # A CREDENTIAL OMP DISABLED IS OMP'S TO RE-LOGIN. The orchestrators run on
  # omp's own pool, so a refresh token omp lost leaves them short an account
  # even while the gateway's copy of the same login is fine: the hint is
  # `omp login`, not `cel gateway login`. An account omp still reports usage
  # for is not dead, so it is not repeated.
  printf '%s' "$raw" | jq -c '
    ([(.reports // [])[]? | (.metadata.email // .metadata.accountId // empty)]) as $live
    | (.disabledCredentials // [])[]?
    | select(type == "object")
    | ((.provider // "unknown") | ascii_downcase) as $p
    | ((.email // .accountId // $p) | tostring) as $who
    | select(($live | index($who)) == null)
    | {provider: (if $p == "anthropic" or $p == "claude" then "claude"
                  elif $p == "openai-codex" or $p == "codex" or $p == "chatgpt" then "codex"
                  elif ($p | startswith("opencode")) then "opencode"
                  else $p end),
       account: ((.accountId // .email // $p) | tostring),
       label: $who,
       source: "omp",
       windows: [],
       extra: {state: "needs_login", reason: ("needs login: omp login " + $p)}}' 2>/dev/null || true
  return 0
}

# --- THE ONE VAULT ----------------------------------------------------------
#
# CLIProxyAPI is the only credential store on this box, and it cannot report
# usage: it removed usage statistics in v6.10.0 and keeps only a snapshot of
# the LAST response's rate-limit headers - empty for an idle account,
# overwritten rather than accumulated, and only for three providers. What it
# does keep is each account's OAuth token, one file per account, and celestial
# already knows how to turn a live token into windows. So the vault is the
# account list and the provider is the source of truth for the numbers.
#
# `gateway_auth_dir` (lib/gateway.sh) is the one place that knows where the
# vault lives, so this asks rather than knows. gateway.sh is sourced HERE
# rather than at the top of the file because it pulls in the service
# registry, and every caller of quota.sh does not need it. This reads the
# vault and never writes to it.
#
# `CEL_CPA_AUTH_DIR` is the test seam; the last line is gateway.sh's own
# default, for a caller that has quota.sh without gateway.sh beside it.
_cpa_auth_dir() {
  local d="${CEL_CPA_AUTH_DIR:-}"
  if [ -z "$d" ] && [ -f "${BASH_SOURCE[0]%/*}/gateway.sh" ]; then
    # shellcheck source=lib/gateway.sh
    . "${BASH_SOURCE[0]%/*}/gateway.sh"
    d="$(gateway_auth_dir 2>/dev/null || true)"
  fi
  [ -n "$d" ] || d="${CEL_GATEWAY_STATE:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/gateway}/auth"
  expand "$d"
}

# THE VAULT LISTINGS, READ ONCE WHILE THE VAULT STANDS (b281). The sign-in listing (_cpa_accounts) and the gateway's
# account list (gateway_accounts_json) each read every sign-in file, several processes a file, and a steward pass asks
# them six and seven times, each through a command substitution. A reading is kept under the STAMP it was read under,
# in the cache directory (a file, so a read in one subshell serves the next): the name and the change time to the
# nanosecond of each sign-in file, of the config file the pools are read from, and of the library files that make the
# text, so an update of cel starts afresh. An edit, an add, a removal or a rename changes the stamp, so a reading under
# another stamp is never served. A reading that failed, or of which a process did not run to its end (the readers' status
# 3), is never kept: the next ask reads again. The uncached readers (_cpa_accounts_read, _gateway_accounts_read) stay
# callable: the test compares each memo with its reader after each such change.
_vault_stamp() { # <vault dir> [<config file>] -> the stamp, one line
  # -L: an edit behind a linked sign-in file or config changes the file's time, not the link's
  local lib="${BASH_SOURCE[0]%/*}"
  stat -L --printf='%n %z;' -- "$1"/*.json "${2:-}" "$lib/quota.sh" "$lib/gateway.sh" "$lib/config.sh" 2>/dev/null || true
}

# The reading kept under <name> when <stamp> is the one it was read under: REPLY holds it, status 0; else status 1.
_vault_memo_get() { # <name> <stamp>
  local f s=""
  REPLY=""
  [ -n "$2" ] || return 1
  f="$(_sub_cache_dir)/vault-$1.memo"
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  { IFS= read -r s; IFS= read -r -d '' REPLY; } < "$f" || true
  [ "$s" = "$2" ] && return 0
  REPLY=""; return 1
}

# Keeps <text> under <name> for <stamp>, when there is a stamp to keep it under. A cache that cannot be written is no word to anyone:
# the next ask reads the vault again.
_vault_memo_put() { # <name> <stamp> <text>
  [ -n "$2" ] || return 0
  _sub_cache_put "$(_sub_cache_dir)/vault-$1.memo" "$2"$'\n'"$3" 2>/dev/null || true
}

# THE GATEWAY'S ACCOUNT LIST, from its memo while its vault and the config its pools are read from stand (gateway.sh
# gateway_accounts_json). A failed read answers its failure, a partial one its text, and neither is kept.
_gateway_accounts_memo() {
  local d stamp out text rc
  d="$(gateway_auth_dir)"
  stamp="$(_vault_stamp "$d" "$(cel_config_file)")"
  if _vault_memo_get gateway-accounts "$stamp"; then printf '%s' "$REPLY"; return 0; fi
  # the reader's text with its final newline, and its status after a final x that the text cannot reach (the last x is ours)
  out="$(s=0; _gateway_accounts_read || s=$?; printf 'x%s' "$s")"
  rc="${out##*x}"; text="${out%x*}"
  case "$rc" in 0) _vault_memo_put gateway-accounts "$stamp" "$text" ;; 3) ;; *) return "$rc" ;; esac
  printf '%s' "$text"
}

# The sign-in listing, from its memo while the vault stands (see above). Its text keeps its final newline: callers read it
# line by line.
_cpa_accounts() {
  local d stamp out text
  d="$(_cpa_auth_dir)"
  stamp="$(_vault_stamp "$d")"
  if _vault_memo_get cpa-accounts "$stamp"; then printf '%s' "$REPLY"; return 0; fi
  out="$(s=0; _cpa_accounts_read || s=$?; printf 'x%s' "$s")"; text="${out%x*}"
  [ "${out##*x}" != 0 ] || _vault_memo_put cpa-accounts "$stamp" "$text"
  printf '%s' "$text"
}

# provider<TAB>account<TAB>label<TAB>file, one line per credential file in the
# vault. The identity comes out of the FILE (`account.uuid`,
# `account.email_address`), never the filename: CLIProxyAPI names the file
# `claude-<hash>-<email>.json` and the hash is not an account. Status 3 when a process of the look did not run to its end:
# the lines are then what could be read, and not the vault's own.
_cpa_accounts_read() {
  local d; d="$(_cpa_auth_dir)"
  [ -d "$d" ] || return 0
  local f base p acct label part=0
  for f in "$d"/*.json; do
    [ -f "$f" ] || continue
    base="${f##*/}"
    p="$(_cpa_file_word '.type // .provider // empty' "$f")" || part=3
    if [ -z "$p" ]; then
      case "$base" in claude-*) p=claude ;; codex-*) p=codex ;; *) p="" ;; esac
    fi
    case "$p" in
      claude|anthropic) p=claude ;;
      codex|openai-codex|chatgpt) p=codex ;;
      # gemini and the rest live in the same vault and have no usage endpoint
      # celestial can ask; they are not rows, and saying nothing about them is
      # correct - `cel gateway status` is where the whole vault is listed.
      *) continue ;;
    esac
    acct="$(_cpa_file_word '.account.uuid // .account_id // .tokens.account_id // .account.email_address // .email // empty' "$f")" || part=3
    label="$(_cpa_file_word '.account.email_address // .email // .tokens.email // .account.uuid // empty' "$f")" || part=3
    [ -n "$acct" ] || acct="$(_sub_fp "$base")" || part=3
    [ -n "$label" ] || label="$acct"
    printf '%s\t%s\t%s\t%s\n' "$p" "$acct" "$label" "$f"
  done
  return "$part"
}

# What <filter> gives for a sign-in file, or nothing; status 3 when jq did not run to its end. Its own 2 and 5 are its answer for a
# file that is no JSON or has another shape.
_cpa_file_word() { # <filter> <file>
  local rc=0
  jq -r "$1" "$2" 2>/dev/null || rc=$?
  case "$rc" in 0|2|5) return 0 ;; *) return 3 ;; esac
}

# THE LABEL A VAULT ROW SHOWS (b256). The email, unless another sign-in in the vault has the same provider and
# email: then what tells them apart follows it, `(org <hash>, <plan>)`. Both come from the file's name, which is
# <provider>-<hash>-<email>-<plan>.json: the hash is the one `cel gateway status` prints as the organisation, and a
# name with none (an older file, a plan with no organisation) says `no org`. Names that still agree, as with a file
# copied by hand, are told apart by the file. Same rows and columns as _cpa_accounts.
_cpa_labels() {
  _cpa_accounts | awk -F'\t' 'BEGIN { OFS = "\t" }
    function tag(i,    name, at, org, plan) {
      name = file[i]; sub(/\.json$/, "", name)
      at = index(tolower(name), tolower(label[i]))
      if (!at) return "no org"
      org = substr(name, 1, at - 1); plan = substr(name, at + length(label[i]))
      sub(/^[^-]*-/, "", org); sub(/-$/, "", org); sub(/^-/, "", plan)
      return (org ~ /^[0-9a-f]+$/ && length(org) >= 6 ? "org " org : "no org") (plan == "" ? "" : ", " plan)
    }
    { n++; prov[n] = $1; acct[n] = $2; label[n] = $3; path[n] = $4
      m = split($4, s, "/"); file[n] = s[m]; key[n] = tolower($1 "\t" $3); same[key[n]]++ }
    END {
      for (i = 1; i <= n; i++) if (same[key[i]] > 1) { t[i] = tag(i); used[key[i] "\t" t[i]]++ }
      for (i = 1; i <= n; i++) {
        if (same[key[i]] > 1) label[i] = label[i] " (" t[i] (used[key[i] "\t" t[i]] > 1 ? ", file " file[i] : "") ")"
        print prov[i], acct[i], label[i], path[i]
      }
    }'
}

# 0 when every sign-in file in the vault is one whole JSON object. A file cut short, being written or not readable
# has no email of its own to compare with the others'.
_cpa_vault_whole() {
  local d f out; d="$(_cpa_auth_dir)"
  local -a files=()
  for f in "$d"/*.json; do [ -f "$f" ] && files+=("$f"); done
  [ ${#files[@]} -gt 0 ] || return 0
  out="$(jq -r 'select(type == "object") | input_filename' "${files[@]}" 2>/dev/null)" || return 1
  [ "$(sort -u <<<"$out" | grep -c .)" -eq ${#files[@]} ]
}

_cpa_field() { # <file> <jq-path>
  jq -r "$2 // empty" "$1" 2>/dev/null || true
}

# Has the token in this file already expired? An unparseable or absent expiry
# is NOT an expiry - it means "ask and find out", and a 401 from the endpoint
# is the other half of the answer.
_cpa_expired() { # <file>
  local e; e="$(_cpa_field "$1" '.expire // .expired // .expires_at // .expire_at // .tokens.expire')"
  [ -n "$e" ] || return 1
  local t; t="$(date -d "$e" +%s 2>/dev/null || true)"
  [ -n "$t" ] || return 1
  [ "$t" -le "$(( $(date +%s) + 60 ))" ]
}

# CELESTIAL DOES NOT REFRESH THESE CREDENTIALS. NOTHING HERE POSTS TO A TOKEN
# ENDPOINT, AND NOTHING HERE WRITES TO THE AUTH-DIR.
#
# The damage of a refresh is done AT THE PROVIDER, NOT ON DISK: both providers
# rotate the refresh token when it is used - Anthropic's own client keeps the
# stored one only `if tokenResp.RefreshToken == ""`
# (`internal/auth/claude/anthropic_auth.go:579-580`), and CLIProxyAPI's Codex
# path carries a `refresh_token_reused` branch
# (`internal/auth/codex/openai_auth.go:336`) because auth.openai.com enforces
# rotation. Spend the vault's refresh token to draw a usage bar and the file
# is left holding a token the provider has already retired: CLIProxyAPI fails
# at its NEXT refresh and the owner is sent to a browser to log in again.
#
# Writing the rotation back does not fix it either. CLIProxyAPI refreshes
# these credentials itself on a fifteen-minute loop
# (`sdk/cliproxy/service_lifecycle.go:91-93`), serialising per auth id with
# locks that live INSIDE its process (`sdk/cliproxy/auth/conductor.go:196-201`);
# a second writer can only race it and write back a retired token.
#
# So the vault's owner is the only refresher, and celestial presents whatever
# token the file currently holds. A token that is stale ANYWAY is news in
# itself - the gateway is not running, or that account is signed out - and a
# stale row that says so is honest where a broken login is not.
_cpa_access_token() { # <file>
  _cpa_field "$1" '.access_token // .tokens.access_token'
}

# The window mapping, shared by every provider read here so one account's
# windows cannot be shaped differently from another's. It is the shape
# `_sub_omp_rows` produces - `{name, scope, used_pct, resets_at}` - because the
# dash card renders that.
#
# A SCOPE IS READ, NEVER NAMED. `seven_day_fable` is one scoped window among
# however many the provider invents next; the duration prefix gives the name
# and whatever is left is the scope, so the next one appears without a code
# change.
_CPA_WINDOW_JQ='
def iso: if . == null then null
         elif type == "number"
         then ((if . > 100000000000 then . / 1000 else . end) | floor | todate)
         else . end;
def titlecase: [splits("[_ ]+")] | map(select(. != "") | (.[0:1] | ascii_upcase) + .[1:]) | join(" ");
def wname($k): if ($k | test("^five_hour|^5h")) then "5h"
               elif ($k | test("^seven_day|^7d")) then "7d"
               elif ($k | test("^one_day|^daily|^1d")) then "1d"
               else $k end;
def wscope($k): ($k | sub("^(five_hour|seven_day|one_day|daily|5h|7d|1d)_?"; ""))
                | if . == "" then null else titlecase end;
def keywindows: to_entries
  | map(select((.key | test("^(five_hour|seven_day|one_day|daily|5h|7d|1d)"))
               and (.value | type) == "object" and (.value.utilization // .value.used_percent) != null)
        | {name: wname(.key), scope: wscope(.key),
           used_pct: (.value.utilization // .value.used_percent),
           resets_at: ((.value.resets_at // .value.resetsAt) | iso)});
# THE AUTHORITATIVE LIST, WHEN THE PROVIDER SENDS ONE. Anthropic answers a
# dozen top-level codename keys (`nimbus_quill`, `amber_gauge`, ...) - most
# null, some real objects with a null reset - AND `.limits[]` of {kind,
# percent, resets_at, scope.model.display_name}. The keys print codenames as
# windows and miss scoped ones, so when `.limits[]` carries kinds it is the
# only source.
def kindname($k): if ($k | test("session|five_hour|5h")) then "5h"
                  elif ($k | test("weekly|seven_day|7d")) then "7d"
                  elif ($k | test("daily|one_day|1d")) then "1d"
                  elif ($k | test("monthly")) then "monthly"
                  else $k end;
def haskinds: ((.limits // []) | type) == "array"
              and ([(.limits // [])[] | select(type == "object" and .kind != null)] | length) > 0;
def kindwindows: [(.limits // [])[]
  | select(type == "object" and .kind != null and .percent != null)
  | {name: kindname(.kind),
     scope: (.scope.model.display_name // .scope.surface // null),
     used_pct: .percent,
     resets_at: (.resets_at | iso)}];
# opencode Go: `{usage: {rolling, weekly, monthly: {status, percent, resetsAt}}}`.
def usagewindows: [((.usage // {}) | if type == "object" then to_entries[] else empty end)
  | select((.value | type) == "object" and .value.percent != null)
  | {name: (if .key == "rolling" then "5h" else kindname(.key) end), scope: null,
     used_pct: .value.percent, resets_at: ((.value.resetsAt // .value.resets_at) | iso)}];
def limitwindows: (.limits // [])
  | map(select(type == "object" and .kind == null)
        | . as $w
        | (($w.amount.usedFraction // $w.amount.used_fraction
            // (if (($w.amount.limit // 0) > 0) and ($w.amount.used != null)
                then ($w.amount.used / $w.amount.limit) else null end))) as $f
        | select($f != null)
        | {name: (($w.window.id // $w.scope.windowId // "window") | tostring | wname(.)),
           scope: ((($w.label // "") | capture("\\((?<s>[^)]+)\\)") | .s)?
                   // $w.scope.tier // $w.scope.modelId // null),
           used_pct: ($f * 100),
           resets_at: (($w.window.resetsAt // $w.window.resets_at // $w.resetsAt) | iso)});
'

# The body on stdout, and WHICH failure in the status: 0 a 2xx answer, 2 the
# provider rejected the token (401/403), 1 anything else - no connection, a
# timeout, a 5xx. Only the second is a login; the rest is the endpoint.
# On 1 and 2 stdout is what happened, in words, and on a rate limit that says
# when it may be asked again, a tab and that time in epoch seconds.
_SUB_ASK_SECS="${CEL_SUB_ASK_SECS:-10}"
_cpa_usage_fetch() { # <provider> <token> <account>
  local url out code after rc=0 at=""
  local -a hdr=()
  case "$1" in
    claude) url="$_SUB_ANTHROPIC_URL"; hdr=(-H 'anthropic-beta: oauth-2025-04-20') ;;
    codex) url="$_SUB_CODEX_URL"; hdr=(-H "chatgpt-account-id: $3" -H 'originator: codex_cli_rs') ;;
    opencode) url="$_SUB_OPENCODE_URL" ;;
    *) return 1 ;;
  esac
  out="$(printf 'authorization: Bearer %s\n' "$2" |
    curl -s -m "$_SUB_ASK_SECS" "$url" -H @- "${hdr[@]}" -w '\n%{http_code} %header{retry-after}' 2>/dev/null)" || rc=$?
  case "$rc" in
    0) ;;
    28) printf 'no answer within %s seconds' "$_SUB_ASK_SECS"; return 1 ;;
    *) printf 'no connection (curl exit %s)' "$rc"; return 1 ;;
  esac
  read -r code after <<<"${out##*$'\n'}"
  case "$code" in
    2??) printf '%s' "${out%$'\n'*}"; return 0 ;;
    401|403) printf 'the sign-in was refused (HTTP %s)' "$code"; return 2 ;;
    429)
      # seconds from now, or a date (RFC 9110); anything else, or a time already past, is no time.
      # Kept to for a week at most, so no answer can leave an account unasked for good.
      case "$after" in
        '') ;;
        *[!0-9]*) at="$(date -d "$after" +%s 2>/dev/null)" || at="" ;;
        *) [ "${#after}" -le 9 ] || after=999999999; at=$(( $(date +%s) + 10#$after )) ;;
      esac
      [ -n "$at" ] && [ "$at" -gt "$(date +%s)" ] || at=""
      [ -z "$at" ] || [ $(( at - $(date +%s) )) -le 604800 ] || at=$(( $(date +%s) + 604800 ))
      printf 'rate limited (HTTP 429)%s' "${at:+$'\t'$at}"; return 1 ;;
    *) printf 'it answered HTTP %s' "$code"; return 1 ;;
  esac
}

# WHEN AN ACCOUNT MAY BE ASKED AGAIN, where its rate limit said (b267): a file
# beside its cache file with that time in epoch seconds, kept whichever source
# answers for the account meanwhile. No read of any kind asks before it.
_sub_hold_until() { # <cache-file> -> the time, when it is still ahead
  local at=""
  read -r at 2>/dev/null <"${1%.json}.hold" || true
  case "$at" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$at" -gt "$(date +%s)" ]; then printf '%s' "$at"; else rm -f -- "${1%.json}.hold"; fi
}
_sub_hold_words() { # <epoch seconds>
  local f=%H:%M; [ $(( $1 - $(date +%s) )) -lt 86400 ] || f='%a %-d %b %H:%M'
  printf 'rate limited (HTTP 429), not asked again before %s' "$(date -d "@$1" "+$f")"
}

_cpa_map_usage() { # <provider> <account> <label> <source>  (body on stdin)
  case "$1" in
    codex)
      jq -c --arg a "$2" --arg l "$3" --arg s "$4" "$_CPA_WINDOW_JQ"'
        ((.rate_limits // .) as $r
         | {provider: "codex", account: $a, label: $l, source: $s,
            windows: ([$r | to_entries[]
                       | select((.value | type) == "object" and .value.used_percent != null)
                       | {name: (if (.value.window_minutes // 0) >= 10080 then "7d"
                                 elif (.value.window_minutes // 0) >= 1440 then "1d"
                                 else "5h" end),
                          # primary and secondary are Codex own words for
                          # "the short one" and "the long one", not scopes -
                          # anything else it names IS one.
                          scope: (if (.key | test("^(primary|secondary)$")) then null
                                  else (.key | titlecase) end),
                          used_pct: .value.used_percent,
                          resets_at: (.value.resets_at
                                      // (if .value.resets_in_seconds
                                          then (now + .value.resets_in_seconds | todate)
                                          else null end))}]),
            extra: {state: (if ($r.credits.has_credits // true) then "enabled" else "disabled" end),
                    reason: ($r.rate_limit_reached_type // "")}})' 2>/dev/null || true ;;
    *)
      jq -c --arg p "$1" --arg a "$2" --arg l "$3" --arg s "$4" "$_CPA_WINDOW_JQ"'
        {provider: $p, account: $a, label: $l, source: $s,
         windows: ((if haskinds then kindwindows else (keywindows + limitwindows) end)
                   + usagewindows | map(select(.used_pct != null))),
         extra: ((.extra_usage.disabled_reason // null) as $dr
                 | if $dr == null then {state: "enabled", reason: ""}
                   # `out_of_credits` with `spend.enabled: false` means TOP-UP
                   # IS SWITCHED OFF, not "this account is spent".
                   else {state: "disabled",
                         reason: (if ((.spend.enabled // false) == false)
                                  then "top-up is off" else ($dr | gsub("_"; " ")) end)} end)}' \
        2>/dev/null || true ;;
  esac
  return 0
}

# THREE DIFFERENT PIECES OF NEWS, THREE STATES. One word for a transient
# fault, an expired token and a signed-out account gets acted on as the first.
#
#   stale        the vault's token has expired and CLIProxyAPI - the only
#                thing that may refresh it - has not. Nothing is broken: it
#                refreshes when the gateway next runs this account.
#   needs_login  the provider REJECTED a token the vault calls live, or the
#                gateway's own refresh of an expired one was refused (an
#                invalid grant: the refresh token is dead). That credential is
#                finished and only a human can replace it.
#   unreadable   the endpoint itself could not be read.
_cpa_needs_login_row() { # <provider> <account> <label> [why]
  jq -nc --arg p "$1" --arg a "$2" --arg l "$3" --arg w "${4:-}" \
    '{provider: $p, account: $a, label: $l, source: "cliproxy", windows: [],
      extra: {state: "needs_login",
              reason: ("needs login: cel gateway login " + $p + (if $w == "" then "" else " - " + $w end))}}'
}

# NOT A FAULT, AND NOT A LOGIN. An idle account whose access token has aged out
# is waiting for the refresher that owns it, and telling the owner to log in
# again would send them to a browser to fix nothing - while breaking the
# credential is exactly what this reader refuses to do.
_cpa_stale_row() { # <provider> <account> <label> [reason]
  jq -nc --arg p "$1" --arg a "$2" --arg l "$3" \
    --arg r "${4:-token stale - refreshed next time this account serves traffic}" \
    '{provider: $p, account: $a, label: $l, source: "cliproxy", windows: [],
      extra: {state: "stale", reason: $r}}'
}

_cpa_unreadable_row() { # <provider> <account> <label> <what happened> [held] [source]
  jq -nc --arg p "$1" --arg a "$2" --arg l "$3" --arg w "${4:-}" --arg held "${5:-}" --arg s "${6:-cliproxy}" \
    '{provider: $p, account: $a, label: $l, source: $s, windows: [],
      extra: {state: "unreadable",
              reason: ("the usage endpoint could not be read" + (if $w == "" then "" else ": " + $w end)),
              failed: ({why: $w} + (if $held == "" then {} else {held: true} end))}}'
}

# WHY A TOKEN IS STALE IS THE GATEWAY'S TO SAY (AH-261118). An expired token
# is usually a refresh the gateway has not got to yet - but CLIProxyAPI keeps
# the outcome of its last refresh of each credential (`status`,
# `status_message` on GET /v0/management/auth-files), and `error` with an
# `invalid grant` there is a refresh token the provider refused. No amount of
# waiting brings that account back; only a human signing in again does. An
# account whose refresh token had expired read "token stale - refreshed next
# time this account serves traffic" for fifteen hours while its last known
# week sat in the pace alert as if it were current.
#
# ONE read-only GET, loopback, with the management secret that already exists
# - never minted here, never in argv, and only a 0600-style file the caller
# owns. Any failure is no answer, and the row stays plain `stale`. Prints
# {"<file name>": {status, message, unavailable, next_retry_after}}; only the
# fields named, the message cut to printable text. `unavailable` is the
# gateway's own word that the credential is cooling down now, and
# `next_retry_after` (null when it named none) when it tries it again - the
# gateway reconciles both before it answers, so a passed retry time is never
# sent (CLIProxyAPI 8.0.29, internal/api/handlers/management/auth_files.go).
# The pools read them (quota_pools).
#
# THE SECRET GOES TO LOOPBACK ONLY: a URL whose host is not 127.0.0.1, ::1 or
# localhost is refused before the key is read - the management secret opens
# every credential in the vault.
#
# CACHED FOR _SUB_TTL, the answer and the failure alike (gateway-states.json
# in the subscription cache dir, 0600, published whole): a gateway that is
# down costs one five-second timeout a minute, not one per steward tick and
# per `cel quota`. The URL travels with the answer, so a cache another gateway
# wrote is never read as this one's.
#
# CEL_CPA_GATEWAY_URL is the test seam. A vault named by CEL_CPA_AUTH_DIR is
# not known to be the gateway's own, so it is asked about only when the seam
# names a gateway too.
_cpa_gateway_states() {
  local url="${CEL_CPA_GATEWAY_URL:-}" kf="" key mode out cache age
  if [ -z "$url" ]; then
    [ -z "${CEL_CPA_AUTH_DIR:-}" ] && [ -f "${BASH_SOURCE[0]%/*}/gateway.sh" ] || { printf '{}'; return 0; }
    # shellcheck source=lib/gateway.sh
    command -v gateway_url >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/gateway.sh"
    url="$(gateway_url 2>/dev/null || true)"
  fi
  url_is_loopback "$url" || { printf '{}'; return 0; }
  cache="$(_sub_cache_dir)/gateway-states.json"
  if [ -f "$cache" ] && [ ! -L "$cache" ]; then
    age=$(( $(date +%s) - $(stat -c %Y "$cache" 2>/dev/null || echo 0) ))
    # a file from the future (a clock step, a touch) is not fresh forever
    if [ "$age" -ge 0 ] && [ "$age" -lt "$_SUB_TTL" ] \
       && out="$(jq -ce --arg u "$url" 'select(.url == $u and (.states | type) == "object") | .states' "$cache" 2>/dev/null)"; then
      printf '%s' "$out"; return 0
    fi
  fi
  if command -v _gateway_mgmt_key_file >/dev/null 2>&1; then kf="$(_gateway_mgmt_key_file)"
  else kf="${CEL_GATEWAY_STATE:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/gateway}/management-key"; fi
  [ -f "$kf" ] && [ ! -L "$kf" ] && [ -r "$kf" ] \
    && [ "$(stat -c %u "$kf" 2>/dev/null)" = "$(id -u)" ] || { printf '{}'; return 0; }
  mode="$(stat -c %a "$kf" 2>/dev/null)"
  case "$mode" in *00) ;; *) printf '{}'; return 0 ;; esac
  key="$(tr -d '\r\n' < "$kf" 2>/dev/null || true)"
  [ -n "$key" ] || { printf '{}'; return 0; }
  out="$(printf 'Authorization: Bearer %s\n' "$key" \
    | curl_direct -sf -m 5 "$url/v0/management/auth-files" -H @- 2>/dev/null \
    | jq -c '[(.files // [])[]? | select(type == "object" and (.name | type) == "string")
              | {key: .name,
                 value: {status: ((.status // "") | tostring),
                         message: ((.status_message // "") | tostring | gsub("[^ -~]"; " ") | .[0:120]),
                         unavailable: (.unavailable == true),
                         next_retry_after: (.next_retry_after | strings // null)}}]
             | from_entries' 2>/dev/null || true)"
  [ -n "$out" ] || out='{}'
  _sub_cache_put "$cache" "$(jq -nc --arg u "$url" --argjson s "$out" '{url: $u, states: $s}')" || true
  printf '%s' "$out"
}

# What the gateway's last refresh of one expired file says: `login<TAB>why`
# when the provider refused the refresh token, `stale<TAB>reason` when the
# refresh failed some other way, nothing when the gateway reported no error.
_cpa_stale_verdict() { # <states-json> <file-name>
  jq -r --arg n "$2" '.[$n] // empty | select(.status == "error")
    | (if .message == "" then "error" else .message end) as $m
    | if ($m | test("invalid.?grant|unauthori[sz]ed|revoked|refresh token"; "i"))
      then "login\tthe gateway cannot refresh it (\($m))"
      else "stale\ttoken stale - the gateway refresh is failing (\($m)); see cel gateway status" end' \
    <<< "$1" 2>/dev/null || true
}

# One row per account in the vault, and NOTHING HERE REFRESHES ANYTHING.
# CLIProxyAPI is the only refresher on this box - both providers rotate the
# refresh token when it is used, so a second refresher retires the one the
# gateway has stored (see the note above _cpa_access_token, which carries the
# file:line evidence). A 401 is the second place an expiry shows up, because a
# file can claim a live token and be wrong; the answer to that is a
# `needs_login` row, never a retry through a token endpoint.
_sub_cliproxy_rows() { # one row a line: its sign-in's file name, \x1f, the row
  local p a label f tok states="" v
  while IFS=$'\t' read -r p a label f; do
    [ -n "$p" ] || continue
    printf '%s\x1f' "${f##*/}"
    tok="$(_cpa_access_token "$f")"
    # A file that says its token has already expired is not worth a call: the
    # only thing that could refresh it is CLIProxyAPI, and it has not - so it
    # is asked (once per list) whether it tried and was refused.
    if [ -z "$tok" ] || _cpa_expired "$f"; then
      [ -n "$states" ] || states="$(_cpa_gateway_states)"
      v="$(_cpa_stale_verdict "$states" "${f##*/}")"
      case "$v" in
        login$'\t'*) _cpa_needs_login_row "$p" "$a" "$label" "${v#*$'\t'}" ;;
        stale$'\t'*) _cpa_stale_row "$p" "$a" "$label" "${v#*$'\t'}" ;;
        *) _cpa_stale_row "$p" "$a" "$label" ;;
      esac
      continue
    fi
    # A REJECTED TOKEN IS NOT MET WITH A REFRESH: see the note above
    # _cpa_access_token. The vault called this token live and the provider
    # disagreed, which is a credential only a human can replace - and the one
    # thing that must not happen on the way to saying so is a token endpoint
    # call that retires the vault's refresh token.
    _cpa_usage_row "$p" "$tok" "$a" "$label" "${f##*/}"
  done < <(_cpa_labels)
  return 0
}

# One usage read of an account, unless its rate limit said to wait: the body on
# stdout with 0; else what happened, in words, with 2 for a refused sign-in, 3
# for a read that was not made, and 1 for any other failure.
_sub_usage_ask() { # <provider> <token> <account> <cache-file>
  local out rc=0 at
  at="$(_sub_hold_until "$4")"
  [ -z "$at" ] || { _sub_hold_words "$at"; return 3; }
  out="$(_cpa_usage_fetch "$1" "$2" "$3")" || rc=$?
  if [ "$rc" = 1 ] && [[ "$out" == *$'\t'* ]]; then
    at="${out##*$'\t'}"
    _sub_cache_put "${4%.json}.hold" "$at" || true
    out="$(_sub_hold_words "$at")"
  fi
  printf '%s' "$out"
  return "$rc"
}

# One account's row from one usage read: needs_login ONLY when the provider
# answered 401/403; no answer, a 5xx or a body that is not usage is unreadable.
_cpa_usage_row() { # <provider> <token> <account> <label> [<vault sign-in file name>]
  local resp doc rc=0
  resp="$(_sub_usage_ask "$1" "$2" "$3" "$(_sub_cache_file "$1" "$3" "${5:-}")")" || rc=$?
  case "$rc" in
    0) ;;
    2) _cpa_needs_login_row "$1" "$3" "$4"; return 0 ;;
    3) _cpa_unreadable_row "$1" "$3" "$4" "$resp" held; return 0 ;;
    *) _cpa_unreadable_row "$1" "$3" "$4" "$resp"; return 0 ;;
  esac
  doc="$(printf '%s' "$resp" | _cpa_map_usage "$1" "$3" "$4" cliproxy)"
  if [ -n "$doc" ]; then printf '%s\n' "$doc"
  else _cpa_unreadable_row "$1" "$3" "$4" "it answered, but not with usage"; fi
  return 0
}

# OPENCODE IS NOT IN THE VAULT AND MUST NOT FALL OUT OF THE LIST: CLIProxyAPI
# has never held it. The credential is opencode's own auth file, read exactly
# where opencode keeps it.
_sub_opencode_rows() {
  local f="${CEL_OPENCODE_AUTH:-$HOME/.local/share/opencode/auth.json}"
  [ -f "$f" ] || return 0
  # The live file is keyed `opencode-go` and holds a `key`; the older
  # `.opencode.*` spellings are still read. The account and label are the
  # ones omp gives this credential, so the two sources join on it.
  local tok; tok="$(jq -r '."opencode-go".key // ."opencode-go".access
                           // .opencode.access // .opencode.key // .opencode.token
                           // .access // .key // empty' "$f" 2>/dev/null || true)"
  [ -n "$tok" ] || return 0
  local a=opencode-go l="OpenCode Go"
  _cpa_usage_row opencode "$tok" "$a" "$l"
  return 0
}

_sub_fp() { printf '%s' "$1" | sha256sum | cut -c1-6; }

# A DISPLAY LABEL IS NOT AN IDENTITY. The identity is where the credential
# lives; the label is whatever stable account field the file itself carries -
# an email, an account id, an org - because `pi` tells an operator which
# runtime holds the token and `someone@example.invalid` tells them which
# subscription it is. Absent, the identity is the label.
_sub_label_from() { # <file> <jq-path> <fallback>
  local v; v="$(jq -r "$2 // empty" "$1" 2>/dev/null || true)"
  printf '%s' "${v:-$3}"
}

# provider<TAB>account<TAB>token<TAB>label, one line per credential FILE on
# this box. INTERNAL, and frozen at three columns for `_subscription_accounts`
# below, which the steward reads.
_sub_direct_accounts() {
  local pi_f="$HOME/.pi/agent/auth.json" cc_f="$HOME/.claude/.credentials.json" cx_f="$HOME/.codex/auth.json"
  local pi_tok cc_tok cx_tok cx_acct
  pi_tok="$(jq -r '.anthropic.access // empty' "$pi_f" 2>/dev/null || true)"
  cc_tok="$(jq -r '.claudeAiOauth.accessToken // empty' "$cc_f" 2>/dev/null || true)"
  cx_tok="$(jq -r '.tokens.access_token // empty' "$cx_f" 2>/dev/null || true)"
  cx_acct="$(jq -r '.tokens.account_id // empty' "$cx_f" 2>/dev/null || true)"

  if [ -n "$pi_tok" ]; then
    printf 'claude\tpi\t%s\t%s\n' "$pi_tok" \
      "$(_sub_label_from "$pi_f" '.anthropic.account.email_address // .anthropic.account.email // .anthropic.email' pi)"
  fi
  if [ -n "$cc_tok" ]; then
    printf 'claude\tclaude-code\t%s\t%s\n' "$cc_tok" \
      "$(_sub_label_from "$cc_f" '.claudeAiOauth.account.email_address // .claudeAiOauth.account.email // .claudeAiOauth.email' claude-code)"
  fi
  if [ -n "$cx_tok" ]; then
    local cx_id="${cx_acct:-cli}"
    printf 'codex\t%s\t%s\t%s\n' "$cx_id" "$cx_tok" \
      "$(_sub_label_from "$cx_f" '.tokens.email // .tokens.account_email' "$cx_id")"
  fi
  return 0
}

# provider<TAB>account<TAB>token. FROZEN: the steward's subscriptions step
# (rust/crates/cel-steward/src/steps/subs.rs) reads exactly this.
_subscription_accounts() {
  _sub_direct_accounts | cut -f1,2,3
}

# {provider, account, label, source, windows: [{name, used_pct, resets_at}],
#  extra: {state, reason}} for one account, cached 60 s, and read as it stands
#  now: a window whose reset has passed is `reset: true` with no number
#  (_SUB_RESET_JQ), whether it came out of the cache or a read.
#
# A FAILURE TO ASK IS A ROW, NOT A SILENCE. An account missing from the cache
# is missing from `cel fleet` while the dashboard may still
# show it. An empty windows list with `state: unreadable` and the reason is
# something an operator can act on, and it is cached like any other answer so
# every surface shows the same row.
subscription_usage() { # <provider> <token> [account] [label]
  local p="$1" tok="$2" acct="${3:-}" label="${4:-}"
  [ -n "$acct" ] || acct="$(_sub_fp "$tok")"
  [ -n "$label" ] || label="$acct"
  local cache; cache="$(_sub_cache_file "$p" "$acct")"
  if [ -f "$cache" ]; then
    # EPOCHSECONDS is date +%s, read without a process
    local age=$(( EPOCHSECONDS - $(stat -c %Y "$cache" 2>/dev/null || echo 0) ))
    if [ "$age" -lt "$_SUB_TTL" ]; then sub_row_now < "$cache"; return 0; fi
  fi

  # The token goes in on STDIN, never on the command line (_cpa_usage_fetch): an
  # argv is world-readable in /proc for as long as the process lives.
  local resp doc="" rc=0
  resp="$(_sub_usage_ask "$p" "$tok" "$acct" "$cache")" || rc=$?
  [ "$rc" != 0 ] || case "$p" in
    claude)
      [ -n "$resp" ] && doc="$(printf '%s' "$resp" | jq -c --arg a "$acct" --arg l "$label" '
        {provider: "claude", account: $a, label: $l, source: "direct",
         windows: ([{name: "5h", used_pct: (.five_hour.utilization // null),
                     resets_at: (.five_hour.resets_at // null)},
                    {name: "7d", used_pct: (.seven_day.utilization // null),
                     resets_at: (.seven_day.resets_at // null)}]
                   | map(select(.used_pct != null))),
         extra: ((.extra_usage.disabled_reason // null) as $dr
                 | if $dr == null then {state: "enabled", reason: ""}
                   # `disabled_reason: out_of_credits` with `spend.enabled:
                   # false` means TOP-UP IS SWITCHED OFF, not "this account is
                   # spent". Saying the second about a healthy account is
                   # worse than saying nothing.
                   else {state: "disabled",
                         reason: (if ((.spend.enabled // false) == false)
                                  then "top-up is off"
                                  else ($dr | gsub("_"; " ")) end)} end)}' 2>/dev/null || true)"
      ;;
    codex)
      # `window_minutes` names the window, not the order of the fields: Codex
      # calls them primary and secondary, and which of those is the five hour
      # one is a decision nobody should have to remember.
      [ -n "$resp" ] && doc="$(printf '%s' "$resp" | jq -c --arg a "$acct" --arg l "$label" '
        ((.rate_limits // .) as $r
         | {provider: "codex", account: $a, label: $l, source: "direct",
            windows: ([$r.primary, $r.secondary] | map(select(. != null))
                      | map({name: (if (.window_minutes // 0) >= 10080 then "7d"
                                    elif (.window_minutes // 0) >= 1440 then "1d"
                                    else "5h" end),
                             used_pct: (.used_percent // null),
                             resets_at: (.resets_at
                                         // (if .resets_in_seconds
                                             then (now + .resets_in_seconds | todate)
                                             else null end))})
                      | map(select(.used_pct != null))),
            extra: {state: (if ($r.credits.has_credits // true) then "enabled"
                            else "disabled" end),
                    reason: ($r.rate_limit_reached_type // "")}})' 2>/dev/null || true)"
      ;;
  esac

  if [ -z "$doc" ]; then
    # CACHED, deliberately. A cached failure holds for sixty seconds, which is
    # the price of the row being THERE at all - in `cel fleet`
    # and the steward - instead of an account whose wall arrives as a mystery.
    # The reason travels with it. A refused sign-in is said at once: it is no
    # failed read, so the account does not go on looking as if it worked.
    [ "$rc" != 0 ] || resp="it answered, but not with usage"
    doc="$(_cpa_unreadable_row "$p" "$acct" "$label" "$resp" "$([ "$rc" != 3 ] || echo held)" direct \
      | if [ "$rc" = 2 ]; then jq -c 'del(.extra.failed)'; else cat; fi | _sub_carry_last "$cache")"
  fi
  # 0700 ON THE DIRECTORY, 0600 ON THE FILE. These answers are derived from a
  # credentialed request against the owner's own accounts: they carry no token,
  # but they do carry when each account is spent, which is exactly the thing
  # you would want to know before deciding whether a box is worth attacking.
  # A normal umask of 022 would leave them world-readable, so the mode is set
  # (by _sub_cache_put) rather than inherited.
  _sub_cache_locked _sub_cache_put "$cache" "$doc" || true
  printf '%s' "$doc" | sub_row_now
}

# THE LIST. One JSON array of subscription rows, and the only answer anything
# on this box gives to "which subscriptions does it have": `cel quota --json
# .subscriptions`, `cel fleet --json .subscriptions`
# and the dashboard's card are all this function, so two surfaces cannot
# disagree about how many accounts are signed in.
#
# `--cached` reads the cache directory and asks nobody: that is the fleet
# path, which is on the dashboard's poll, where
# a provider having a bad afternoon must not put its latency in front of a
# draw.
subscription_list() { # [--cached]
  _sub_migrate_vault
  local dir; dir="$(_sub_cache_dir)"
  if [ "${1:-}" = --cached ]; then
    # each file on its own: one unparseable file is one missing row, never the
    # whole list folded to `[]`. Each file's rows go straight down the pipe to the
    # fold: no subshell per file to hold them.
    local f
    for f in "$dir"/subscription-*.json; do
      [ -f "$f" ] || continue
      jq -c 'select(type == "object")' "$f" 2>/dev/null || true
    done | _sub_fold
    return 0
  fi

  local p a t label rows="" keep="" f
  local -a pub_f=() pub_d=()

  # PER ACCOUNT, NOT PER SOURCE. CLIProxyAPI's vault is the one credential
  # store on this box and celestial reads usage out of those credentials
  # itself; omp's report stays underneath until tools/quota-compare.sh --gate
  # passes on the live box. An account is provider + email: the vault's row
  # answers for it when the vault holds it and could read it, omp's row
  # otherwise, and an account either source knows appears exactly once. An
  # empty or absent vault leaves the omp and direct reads exactly as they are.
  # omp names an account by its email alone, so where two of the vault's sign-ins
  # share one it cannot say which it read: it gives way when either was read, and
  # stands as a row of its own beside both when neither was.
  local vrow vk cpa_rows="" cpa_usable=" " cpa_held=" "
  local -a cpa_row=() cpa_file=() # one of each a vault row: the row, and its sign-in's file name ("" for a key)
  if [ -n "$(_cpa_accounts)" ]; then
    while IFS= read -r vrow; do
      [ -n "$vrow" ] || continue
      case "$vrow" in
        *$'\x1f'*) cpa_file+=("${vrow%%$'\x1f'*}"); vrow="${vrow#*$'\x1f'}" ;;
        *) cpa_file+=("") ;;
      esac
      cpa_row+=("$vrow")
      cpa_rows="$cpa_rows$vrow
"
      vk="$(_sub_email_key "$vrow")"
      cpa_held="$cpa_held$vk "
      if [ "$(printf '%s' "$vrow" | jq -r '(.windows | length) > 0')" = true ]; then
        cpa_usable="$cpa_usable$vk "
      fi
    done < <( _sub_cliproxy_rows; _sub_opencode_rows )
  fi
  local omp_keys=" " cpa_providers
  cpa_providers=" $(printf '%s' "$cpa_rows" | jq -r '.provider' 2>/dev/null | sort -u | tr '\n' ' ')"
  # OMP NEXT. It holds its own refreshed OAuth per account and covers every
  # provider it knows in one call, so for those providers the per-file token
  # reads below are not a second opinion - they are a worse one: a stale token
  # read beside a fresh one makes a healthy account read `unreadable`.
  local orow op oa omp_providers="" omp_seen=0
  while IFS= read -r orow; do
    [ -n "$orow" ] || continue
    omp_seen=1
    vk="$(_sub_key "$orow")"
    op="$(printf '%s' "$orow" | jq -r '.provider')"
    case " $omp_providers " in *" $op "*) ;; *) omp_providers="$omp_providers $op" ;; esac
    case "$cpa_usable" in *" $vk "*) continue ;; esac
    # omp's own copy losing its login says nothing about the vault's copy of
    # the same account: when the vault could not be read this once, its own row
    # (and last windows) stands, never `needs login: omp login`.
    case "$cpa_held" in *" $vk "*)
      case "$orow" in *'"state":"needs_login"'*) continue ;; esac ;;
    esac
    omp_keys="$omp_keys$vk "
    oa="$(printf '%s' "$orow" | jq -r '.account')"
    f="$(_sub_cache_file "$op" "$oa")"
    # a row with nothing read keeps the last reading's windows (_sub_carry_last)
    case "$orow" in *'"windows":[]'*) orow="$(printf '%s' "$orow" | _sub_carry_last "$f")" ;; esac
    pub_f+=("$f"); pub_d+=("$orow")
    rows="$rows$orow
"
    keep="$keep ${f##*/}"
  done < <(_sub_omp_rows)

  # TWO SILENCES THAT ARE NOT THE SAME NEWS. A box with no omp on it falls
  # back to the per-provider reads and says nothing: that is not a fault. But
  # omp ON PATH that answers nothing usable - a shape drift, a truncated
  # response, an error document - falls back to the same stale reads and
  # would be invisible. One line on stderr, and only in that case - stdout is
  # a JSON document that callers parse, and the fallback still produces the
  # best answer available.
  if [ "$omp_seen" -eq 0 ] && [ -z "$cpa_rows" ] && command -v omp >/dev/null 2>&1; then
    printf 'cel quota: omp is on PATH but produced no usable subscription rows (%s); falling back to the per-provider reads, which may be stale\n' \
      "try: omp usage --json" >&2
  fi

  while IFS=$'\t' read -r p a t label; do
    [ -n "$p" ] || continue
    # a provider omp answered for is answered; anything else still reads its
    # own credential file, so a box where omp knows Claude and not Codex
    # still sees Codex.
    case " $omp_providers " in *" $p "*) continue ;; esac
    # nor one the vault holds: its credential files are the fresher copy
    case "$cpa_providers" in *" $p "*) continue ;; esac
    rows="$rows$(subscription_usage "$p" "$t" "$a" "$label")
"
    f="$(_sub_cache_file "$p" "$a")"
    keep="$keep ${f##*/}"
  done < <(_sub_direct_accounts)

  # The vault's rows: every usable one, and an unusable one only for an
  # account omp could not answer for either - a stale row is still news.
  local vp va vi
  for vi in ${cpa_row[@]+"${!cpa_row[@]}"}; do
    vrow="${cpa_row[vi]}"
    vk="$(_sub_key "$vrow")"
    case "$omp_keys" in *" $vk "*) continue ;; esac
    vp="$(printf '%s' "$vrow" | jq -r '.provider')"
    va="$(printf '%s' "$vrow" | jq -r '.account')"
    f="$(_sub_cache_file "$vp" "$va" "${cpa_file[vi]}")"
    case "$vrow" in *'"windows":[]'*) vrow="$(printf '%s' "$vrow" | _sub_carry_last "$f")" ;; esac
    pub_f+=("$f"); pub_d+=("$vrow")
    rows="$rows$vrow
"
    keep="$keep ${f##*/}"
  done

  # PUBLISH, THEN THE SWEEP, under the cache lock and after every network read
  # is done: each file is renamed into place whole, and every file that is not
  # one of this run's identities is a stale identity or a signed-out account -
  # a row on the dashboard for a subscription that does not exist.
  _sub_cache_locked _sub_publish_set "$dir" "$keep" || true

  printf '%s' "$rows" | _sub_fold
}

# THE OLD NAMES OF THE VAULT SIGN-INS (b256). A vault sign-in's reading was kept under its provider and its account
# value: the account uuid, the codex account id, or the email when the file has no uuid. Sign-ins that shared that
# value shared one reading, so a dead login could pass as good. Now a vault sign-in's name also takes its file name
# (_sub_cache_file), and each old name is settled once, here, before any read or list:
#   - when exactly one sign-in has its provider and email, and no other has its account value, the old reading is
#     that login's own: it moves to the new name, read time kept;
#   - otherwise two sign-ins share it, and neither may use it: it is removed, and both read afresh. The dashboard
#     reading drawn from it is dropped with it.
# ONCE A BOX, and the file .sign-in-names in the cache says it is done: a later file with such a name is not an old
# one but omp's or this box's own login's, whose names did not change, and a call after the first pays one test for a
# file. A reading of theirs found here the first time is left too. The cached list runs this as well: a fleet or
# steward read must not fold a shared reading in before the first live read.
# NOTHING IS SETTLED WHILE A SIGN-IN FILE CANNOT BE READ, nor while the vault is changing: the file that says nothing
# may be the other half of a shared email, and the reading would go to the wrong one for good. The next call looks again.
# Both looks are at the files themselves (_cpa_accounts_read): a kept listing would confirm itself.
_sub_migrate_vault() {
  local raw done_file; done_file="$(_sub_cache_dir)/.sign-in-names"
  [ ! -e "$done_file" ] || return 0
  raw="$(_cpa_accounts_read)" || return 0
  [ -n "$raw" ] || return 0
  _cpa_vault_whole && [ "$(_cpa_accounts_read)" = "$raw" ] || return 0
  _sub_cache_locked _sub_migrate_apply "$raw" "$done_file"
}

_sub_migrate_apply() { # <vault listing, as _cpa_accounts prints it> <the file that says it is done>
  local raw="$1" p a label f legacy new ek ak dropped=0
  local -A by_email=() by_acct=()
  [ ! -e "$2" ] || return 0 # another call did it while this one waited for the lock
  while IFS=$'\t' read -r p a label f; do
    [ -n "$p" ] || continue
    ek="$p"$'\t'"${label,,}"; ak="$p"$'\t'"$a"
    by_email[$ek]=$(( ${by_email[$ek]:-0} + 1 ))
    by_acct[$ak]=$(( ${by_acct[$ak]:-0} + 1 ))
  done <<< "$raw"
  while IFS=$'\t' read -r p a label f; do
    [ -n "$p" ] || continue
    legacy="$(_sub_cache_file "$p" "$a")"
    [ -e "$legacy" ] || continue
    case "$(jq -r '.source? // empty' "$legacy" 2>/dev/null)" in omp|direct) continue ;; esac
    new="$(_sub_cache_file "$p" "$a" "${f##*/}")"
    ek="$p"$'\t'"${label,,}"; ak="$p"$'\t'"$a"
    if [ "${by_email[$ek]}" -eq 1 ] && [ "${by_acct[$ak]}" -eq 1 ] && [ ! -e "$new" ]; then
      mv -f -- "$legacy" "$new"
    else
      rm -f -- "$legacy"; dropped=1
    fi
  done <<< "$raw"
  [ "$dropped" = 0 ] || rm -f -- "$(_quota_reading_file)"
  { : > "$2"; } 2>/dev/null || true
}

# subscription_list's write half, run under _sub_cache_locked. The files and
# documents are the caller's `pub_f`/`pub_d` arrays (bash cannot pass an
# array); <keep> is the space-separated set of file names this run owns.
_sub_publish_set() { # <dir> <keep>
  local i f
  for i in "${!pub_f[@]}"; do _sub_cache_put "${pub_f[$i]}" "${pub_d[$i]}" || true; done
  for f in "$1"/subscription-*.json; do
    [ -f "$f" ] || continue
    case " $2 " in *" ${f##*/} "*) continue ;; esac
    rm -f -- "$f"
  done
  return 0
}

# ONE SUBSCRIPTION READ TWICE IS ONE ROW. pi keeps its own copy of the owner's
# Claude OAuth and Claude Code keeps another; two rows for it double every
# window on the display and halve nobody's trust in it. Identical window
# numbers are the evidence that it is one subscription - different numbers are
# two logins, and stay two rows.
#
# Reads JSON objects on stdin, one per line; prints the array, ordered direct
# before gateway so the cached path and the live path draw the same list, and
# every row as it stands now (_SUB_RESET_JQ) - the list is the one door every
# surface reads rows through.
# provider|email - the identity both readers share. omp names a Claude
# account by its uuid and the vault (whose files carry no uuid on this box)
# by its email, so the email is the only field both have. No spaces, so the
# key can live in a space-separated set. The pools read rows by it too.
_SUB_KEY_JQ='def sub_key: (.provider + "|" + ((.label // .account) | ascii_downcase)) | gsub("\\s"; "_");'
_sub_key() { # <row-json>
  printf '%s' "$1" | jq -r "$_SUB_KEY_JQ"'sub_key'
}
# The same key by the email alone, without what _cpa_labels adds to tell two sign-ins of it apart.
_sub_email_key() { # <row-json>
  local k; k="$(_sub_key "$1")"
  k="${k%%"_(org_"*}"; printf '%s' "${k%%"_(no_org"*}"
}

_sub_fold() {
  jq -sc "$_SUB_RESET_JQ"'
    [.[] | select(type == "object") | sub_row_now]
    | sort_by((if .source == "gateway" then 1 else 0 end), .provider, .account)
    | (map(select(.source != "gateway" and .provider == "claude"
                  and (.account == "pi" or .account == "claude-code")))) as $c
    | def wk: [.windows[]? | {name, used_pct}] | sort_by(.name);
      if ($c | length) == 2 and (($c[0] | wk) == ($c[1] | wk)) and (($c[0].windows | length) > 0)
      then map(select(((.source != "gateway") and (.provider == "claude")
                       and (.account == "claude-code")) | not))
           | map(if (.source != "gateway" and .provider == "claude" and .account == "pi")
                 then .account = "pi+claude-code" | .label = "pi + claude-code"
                 else . end)
      else . end' 2>/dev/null || printf '[]'
}

# Which subscription, if any, a cel provider spends. `anthropic` is the OAuth
# route (pi's `claude-*` models and the `claude` runtime both sign in as the
# owner); `openai-codex` is omp's ChatGPT login. Everything else is an API key
# and has a balance instead.
_sub_provider_for() { # <cel-provider>
  case "$1" in
    anthropic) printf claude ;;
    openai-codex) printf codex ;;
    *) : ;;
  esac
}

# THE TIME WORDS, IN ONE PLACE. Every clock-dependent word the human answer
# prints - a reset's clock time or day, the time left until it, a reading's age -
# is a jq definition here, and a timestamp is read by sub_epoch (_SUB_RESET_JQ),
# the one reader of a timestamp. A reset within a day of now, ahead or behind,
# is a clock time; one further away carries its day. Local time, always:
# "resets 19:00" is a decision about this evening. The clock comes in as $now,
# so one answer, however many words it has, reads one clock.
# A BAR IS A FILLED PREFIX OF A FIXED-WIDTH TRACK: 100% alone fills it, so "the next
# delegation refuses" never looks like "there is room for one more", and it is never
# wider than the track, because a bar that wraps is worse than no bar. A track too
# narrow to be honest draws nothing and the text stands alone.
_QUOTA_JQ_DEFS="$_SUB_RESET_JQ"'
def fmt_age:
  (if . < 0 then 0 else . end) as $s
  | if $s < 60 then "\($s) s"
    elif $s < 3600 then "\($s / 60 | floor) min"
    elif $s < 86400 then "\($s / 3600 | floor) h"
    else "\($s / 86400 | floor) d" end;
def local_clock($at):
  if (($at - $now) | fabs) < 86400 then $at | strflocaltime("%H:%M")
  else $at | strflocaltime("%a %H:%M") end;
def reset_human:
  if . == null or . == "" then ""
  else (sub_epoch) as $at | if $at == null then . else local_clock($at) end end;
def left_human:
  if . == null or . == "" then ""
  else (sub_epoch) as $at
    | if $at == null then ""
      else ($at - $now) as $d
        | if $d <= 0 then "now"
          elif $d < 60 then "in under a minute"
          elif $d < 3600 then "in \($d / 60 | floor) min"
          elif $d < 86400 then "in \($d / 3600 | floor)h \(($d % 3600) / 60 | floor)m"
          else "in \($d / 86400 | floor)d \(($d % 86400) / 3600 | floor)h" end
      end
  end;
def times: if . == 1 then "once" else "\(.) times" end;
def dash: if . == null or . == "" then "-" else tostring end;
def rhe:
  floor as $f | (. - $f) as $r
  | if $r > 0.5 then $f + 1 elif $r < 0.5 then $f
    elif ($f % 2) == 0 then $f else $f + 1 end;
def pct_text: if . < 0 and . >= -0.5 then "-0" else (rhe | tostring) end;
def bar($p; $w):
  if $w < 6 then ""
  else
    (if $p < 0 then 0 else $p end) as $q
    | (if $q >= 100 then $w else (($q / 100) * $w | floor) end) as $f0
    | (if $q < 100 and $f0 > $w - 1 then $w - 1 else $f0 end) as $f
    | (if $f > 0 then ("\u2588" * $f) else "" end)
      + (if $w - $f > 0 then ("\u2591" * ($w - $f)) else "" end)
  end;
def window_text($bw):
  ( [ .windows[]? | objects | select((.name // "") != "")
      | (.name) as $n0
      | (if (.scope // "") == "" then $n0 else "\($n0) \(.scope)" end) as $n
      | if .reset == true then "\($n) reset, no fresh reading   "
        else
          (.used_pct // 0) as $p
          | (if .stale == true then (.read_at // "") else "" end) as $k
          | (.resets_at // "") as $r
          | (if $k == "" then "" else "last known, read \($k | reset_human)" end) as $k2
          | (if $r == "" then $k2
             else (if $k2 == "" then "" else $k2 + "; " end) + "resets \($r | reset_human), \($r | left_human)"
             end) as $note
          | "\($n)\(if $bw >= 6 then " " + bar($p; $bw) else "" end) \($p | pct_text)%\(if $note == "" then "" else " (\($note))" end)   "
        end ]
    | add // "" )
  + ( (.extra.state // "") as $st | (.extra.reason // "") as $why
      | if $st == "disabled" then "extra: \($why | gsub("_"; " "))"
        elif $st == "unreadable" then "unreadable: \($why)"
        elif $st == "needs_login" or $st == "stale" then $why
        else "" end );
';

# A reset as cel quota draws it: its clock time within a day, else its day and time.
sub_reset_human() { # <iso8601>
  [ -n "${1:-}" ] || return 0
  jq -rjn --argjson now "$(date +%s)" --arg t "$1" "$_QUOTA_JQ_DEFS"'$t | reset_human'
}

# The time left until a reset, as cel quota words it: `in 2h 14m`.
sub_left_human() { # <iso8601>
  [ -n "${1:-}" ] || return 0
  jq -rjn --argjson now "$(date +%s)" --arg t "$1" "$_QUOTA_JQ_DEFS"'$t | left_human'
}

# Is this provider's subscription spent? Prints the refusal, with the reset
# time in it, and returns 0 when it is - so a caller can `if
# subscription_veto anthropic; then` and have the sentence to say.
#
# The rule is the FIVE HOUR window at 100%, because that is the one that stops
# work now; a seven day window at 100% is the same wall but the reset an
# operator can act on is the short one. Extra usage that is the only remaining
# path and is disabled counts as spent for the same reason. A LAST-KNOWN
# window (the read failed; see _sub_carry_last) at 100% is spent: nothing has
# said otherwise, and the refusal says it is the last known reading.
subscription_veto() { # <cel-provider>
  local sub; sub="$(_sub_provider_for "$1")"
  [ -n "$sub" ] || return 1
  local p a t line pct stale resets state read
  while IFS=$'\t' read -r p a t; do
    [ "$p" = "$sub" ] || continue
    line="$(subscription_usage "$p" "$t" "$a")"
    IFS=$'\t' read -r pct stale resets state read <<< "$(printf '%s' "$line" | jq -r '
      [((.windows[] | select(.name == "5h") | .used_pct) // -1),
       ((.windows[] | select(.name == "5h") | .stale) // false),
       ((.windows[] | select(.name == "5h") | .resets_at) // "-"),
       (.extra.state // "unknown"),
       ((.windows[] | select(.name == "5h") | .read_at) // "-")] | @tsv' 2>/dev/null || true)"
    case "$pct" in ''|-1) continue ;; esac
    if awk -v p="$pct" 'BEGIN { exit !(p+0 >= 100) }'; then
      printf '%s subscription %s has spent its 5h window (100%%%s)%s - it resets at %s.' \
        "$1" "$a" \
        "$([ "$stale" = true ] && printf ', last known reading at %s' "$(sub_reset_human "${read#-}")" || true)" \
        "$([ "$state" = disabled ] && printf ' and extra usage is disabled' || true)" \
        "$(sub_reset_human "${resets#-}")"
      return 0
    fi
  done < <(_subscription_accounts)
  return 1
}

# Is this provider out of road? 0 = vetoed.
#
# TWO KINDS OF EMPTY, ONE ANSWER. A key below its floor and a subscription
# window at 100% both mean "a worker sent here dies mid-flight", and every
# caller of this function already knows what to do with a veto. The
# subscription check goes first because a provider can have both (an API key
# with credit AND an OAuth login) and the window is what actually stops work.
# SUBSCRIPTION_VETO carries the sentence, with the reset time, for a caller
# that has something to say to a human.
quota_vetoed() { # <provider> <remaining>
  SUBSCRIPTION_VETO=""
  local msg=""
  if msg="$(subscription_veto "$1")" && [ -n "$msg" ]; then
    SUBSCRIPTION_VETO="$msg"
    return 0
  fi
  local floor; floor="$(provider_balance "$1" floor)"
  [ -n "$floor" ] || return 1
  [ "$2" = unknown ] && return 1
  awk -v r="$2" -v f="$floor" 'BEGIN { exit !(r+0 < f+0) }'
}

# `5h 16% (resets 19:00)   7d 41% (resets Sat 05:00)   7d Fable 75%`; a
# window whose reset has passed with no reading since: `5h reset, no fresh
# reading` - never its old number; and one the last read could not refresh:
# `7d 100% (last known, read 13:06; resets Fri 05:59)`.
_sub_line() { # <usage-json> [bar-width]
  local bw=0
  case "${2:-0}" in ''|*[!0-9]*) ;; *) bw="${2:-0}" ;; esac
  printf '%s' "$1" | jq -rj --argjson now "$(date +%s)" --argjson bw "$bw" "$_QUOTA_JQ_DEFS"'sub_row_now | window_text($bw)'
}

# --- POOLS ------------------------------------------------------------------
#
# `gateway.pools` (lib/gateway.sh gateway_pools_json) groups the vault's
# claude accounts into named pools. NO PROVIDER WINDOW IS PER POOL: a pool is
# its member accounts' windows, read here like every other row, plus the
# gateway's own per-credential cooling (`unavailable`, `next_retry_after`,
# _cpa_gateway_states). With no `gateway.pools` set, none of this runs and
# every surface reads exactly as it did before pools existed. SET IS NOT
# APPLIED: until `cel gateway pools --apply` (gateway_pools_applied) the
# gateway serves every account to every agent, so no pool refuses anyone -
# `cel quota` shows the pools as a preview and says they are not applied,
# and the steward says nothing about a pool (quota_pools answers null).
#
# AN ACCOUNT IS OUT when the gateway says it is cooling down, or when one of
# its account-wide windows (no model scope) is at 100%. A scoped window at
# 100% (`7d Fable`) refuses that one model and leaves the account serving
# every other, so it is the account's tightest window, never "out". An
# account the gateway says is not cooling, or whose account-wide windows all
# have room, is free. With neither said, it is unknown.
#
# A POOL IS FULL when every usable account in it is out - or it has no usable
# account at all (each disabled or unreadable: nothing can serve). It is free
# when one usable account is free, and unknown otherwise. A full pool resets
# when its first out account is back: the later of its cooling time and its
# spent windows' resets, unknown when either is.
#
# OVERFLOW is counted from `overflow.jsonl` in the gateway's state directory,
# which only the pool door writes (one row per overflow episode, `{at,
# session, model, from, to, reason, from_reset_seconds}`). A row counts as one
# overflow when its `reason` is a refusal - `model_cooldown` or `unusable` -
# and its `at` is today (local time). No file: nothing is said about overflow
# at all, not even a zero.

# {"<vault file name>": "<row key>"}: the key (_SUB_KEY_JQ) of the row each
# vault file produces - the omp row that may stand in for it has the same one.
_quota_vault_keys() {
  _cpa_labels | jq -Rsc "$_SUB_KEY_JQ"'[split("\n")[] | select(length > 0) | split("\t")
    | {key: (.[3] | split("/") | last), value: ({provider: .[0], label: .[2]} | sub_key)}] | from_entries' \
    2>/dev/null || printf '{}'
}

# The instant the overflow count's "today" is read at: CEL_QUOTA_NOW (epoch seconds) under a live suite only, so a test
# pins the day its records and the read share; otherwise the wall clock.
_quota_now() { if [ -n "${CEL_QUOTA_NOW:-}" ] && cel_under_suite; then printf '%s' "$CEL_QUOTA_NOW"; else date +%s; fi; }

# Today's overflow episodes, [{from, to}], or `null` when there is no
# overflow log. A line that is not JSON is skipped.
_quota_overflow_today() {
  local f day; f="$(gateway_state_dir)/overflow.jsonl"
  [ -f "$f" ] || { printf null; return 0; }
  day="$(date -d "$(date -d "@$(_quota_now)" +%F) 00:00" +%s)"
  jq -Rsc --argjson day "$day" "$_SUB_RESET_JQ"'
    [split("\n")[] | fromjson? | select(type == "object")
     | select(.reason == "model_cooldown" or .reason == "unusable")
     | select((.from | type) == "string" and (.to | type) == "string")
     | select(((.at // null) | sub_epoch) as $t | $t != null and $t >= $day)
     | {from, to}]' "$f" 2>/dev/null || printf '[]'
}

# The subscription list (a JSON array on stdin, or the cached list with
# --cached) grouped by pool: {applied, pools: [...], keys: {"<row key>":
# <pool|null>}, faults: <n>} - `applied` whether `cel gateway pools --apply`
# has run, `keys` the pool of each vault row, null for a vault account in no
# pool. `null` when gateway.pools is not set.
_quota_pool_view() { # [--cached] [--pools-only: the pools and their applied state, not the workspace checks (faults then not counted)]
  local p subs pj applied=false cached=0 only="" a
  for a in "$@"; do
    case "$a" in --cached) cached=1 ;; --pools-only) only=--pools-only ;; esac
  done
  p="$(cel_config_get_json gateway pools 2>/dev/null)" || p=""
  case "$p" in ''|null) printf null; return 0 ;; esac
  if [ "$cached" = 1 ]; then subs="$(subscription_list --cached)"; else subs="$(cat)"; fi
  command -v gateway_pools_json >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/gateway.sh"
  pj="$(gateway_pools_json $only 2>/dev/null)" || { printf null; return 0; }
  ! gateway_pools_applied || applied=true
  jq -nc --argjson subs "${subs:-[]}" --argjson pj "$pj" --argjson acc "$(gateway_accounts_json)" \
    --argjson applied "$applied" \
    --argjson keys "$(_quota_vault_keys)" --argjson st "$(_cpa_gateway_states)" \
    --argjson ov "$(_quota_overflow_today)" "$_SUB_RESET_JQ$_SUB_KEY_JQ"'
    def ep: sub_epoch | if . == null then null else floor end;
    (reduce ($subs | arrays | .[] | objects | select(.provider != null and (.label // .account) != null) | sub_row_now) as $r ({};
       ($r | sub_key) as $k | if has($k) then . else .[$k] = $r end)) as $row
    | (reduce ($acc[] | select(.provider == "claude")) as $a ({}; .[$a.id] = $a)) as $byid
    | (reduce ($pj.pools[] as $q | $q.accounts[] | {id, pool: $q.name}) as $m ({}; .[$m.id] = $m.pool)) as $poolof
    | { applied: $applied, faults: ($pj.faults | length),
        keys: (reduce ($acc[] | select($keys[.file] != null)) as $a ({};
                 .[$keys[$a.file]] = (if $a.provider == "claude" then ($poolof[$a.id] // null) else null end))),
        pools: [ $pj.pools[] | .name as $n
          | [ .accounts[] | . as $m
              | ($byid[$m.id] // {}) as $a
              | ($keys[$a.file // ""] // null) as $k
              | (if $k == null then null else ($row[$k] // null) end) as $r
              | ($st[$a.file // ""] // null) as $s
              | [($r.windows // [])[]? | objects | select(.reset != true and .used_pct != null)] as $w
              | [$w[] | select(.scope == null and .used_pct >= 100)] as $sp
              | (if $s == null or ($s | has("unavailable") | not) then null else ($s.unavailable == true) end) as $cool
              | (($sp | length) > 0 or $cool == true) as $out
              | ([(if $cool == true then (($s.next_retry_after // null) | ep) else empty end),
                  ($sp[] | (.resets_at // null) | ep)]) as $bs
              | ($w | sort_by(-.used_pct) | first) as $t
              | {id: $m.id, usable: ($m.usable == true), disabled: ($a.disabled == true), sig: ($m.sign_in.state // null),
                 cooling: $cool, cooling_until: (if $cool == true then ($s.next_retry_after // null) else null end),
                 spent: ([$sp[] | .name] | unique),
                 tightest: (if $t == null then null
                            else {name: $t.name, scope: ($t.scope // null), used_pct: $t.used_pct,
                                  resets_at: ($t.resets_at // null), last_known: ($t.stale == true)} end),
                 out: $out,
                 free: (($out | not) and ($cool == false or ([$w[] | select(.scope == null)] | length) > 0)),
                 back: (if ($out | not) or ($bs | any(. == null)) then null else ($bs | max) end)} ] as $acs
          | [$acs[] | select(.usable)] as $u
          | (if ($u | length) == 0 then "full"
             elif any($u[]; .free) then "free"
             elif all($u[]; .out) then "full"
             else "unknown" end) as $state
          | ([$u[] | select(.out) | .back | numbers] | min) as $re
          | { name: $n, default: ($n == $pj.default_pool),
              overflow: (if $n == $pj.default_pool then $pj.default_overflow else null end),
              total: ($acs | length), usable: ($u | length),
              state: $state, full: ($state == "full"),
              resets_at: (if $state == "full" and ($u | length) > 0 and $re != null then ($re | todate) else null end),
              tightest: ([$u[] | select(.tightest != null) | .tightest + {account: .id}] | sort_by(-.used_pct) | first),
              cooling: [$u[] | select(.cooling == true) | {account: .id, until: .cooling_until}],
              cooling_unknown: [$u[] | select(.cooling == null) | .id],
              unusable: [$acs[] | select(.usable | not) | {account: .id, why: (if .disabled then "disabled" elif .sig == "unknown" then "sign-in could not be read" else "needs login" end)}],
              out: [$u[] | select(.out) | {account: .id,
                     why: ([(.spent[] | . + " 100%"), (if .cooling == true then "cooling" else empty end)] | join(", "))}],
              accounts: [$acs[] | del(.out, .free, .back, .sig)] }
            + (if $ov == null then {} else
                {overflow_today: {
                   served: (reduce ($ov[] | select(.to == $n) | .from) as $x
                              ((if $n == $pj.default_overflow and $pj.default_pool != null
                                then {($pj.default_pool): 0} else {} end); .[$x] += 1)),
                   sent: (reduce ($ov[] | select(.from == $n) | .to) as $x
                            ((if $n == $pj.default_pool and $pj.default_overflow != null
                              then {($pj.default_overflow): 0} else {} end); .[$x] += 1))}} end) ] }' \
    2>/dev/null || printf null
}

# THE SIGN-IN READING, per claude account: what the last reading says about each login, and where it cannot say.
# Answers {readable, why, accounts}, `accounts` keyed by the gateway account id of every account that could be used (a
# credential that loads and is not disabled; any other account is not checked, and the gateway already says it is not
# usable). Each state is `read` by the same rule everywhere:
#   ok           its last reading is there and is not a rejected login
#   needs_login  its last reading says the provider REJECTED the login; `read` says how old that reading is ("3 h ago")
#   not_read     it has no reading of its own: a new box, a new account, or one omp answers for (that reading is kept
#                under omp's key, and omp's own lost login says nothing about the vault's copy). Not a failure: the account is
#                usable as its credential says, and nothing is said about it
#   unknown      the reading FAILED for it: its reading file is there but cannot be read or parsed, or its credential is
#                not a claude account in the vault listing, or the reading as a whole could not be made (`readable`
#                false, `why` says where). Unknown is not usable: nothing shows the login is dead, and nothing shows it works.
# Every step that could fail answers unknown or says what it proves; none answers "no one needs a login".
# WHETHER A PATH IS THERE. Only "No such file or directory" is absence; any other failure to look (a closed parent, an
# I/O error) is not proof that nothing is there, so the answer is `unknown`. Prints absent, dir, file, other or unknown.
_sign_path_state() { # <path>
  local out
  if out="$(LC_ALL=C stat -L -c %F -- "$1" 2>&1)"; then
    case "$out" in
      directory) printf dir ;;
      "regular file"|"regular empty file") printf file ;;
      *) printf other ;;
    esac
  else
    case "$out" in
      *"No such file or directory"*) printf absent ;;
      *) printf unknown ;;
    esac
  fi
}

quota_sign_in() {
  command -v _gateway_accounts_read >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/gateway.sh"
  local accts cdir cstate vp va vf id file acct f fs rs mt since state why line lines=""
  local -A vacct=()
  accts="$(_gateway_accounts_memo)" \
    || { jq -nc '{readable: false, why: "the gateway account list cannot be read", accounts: {}}'; return 0; }
  cdir="$(_sub_cache_dir)"
  cstate="$(_sign_path_state "$cdir")"
  case "$cstate" in
    absent|dir) ;;
    *) jq -nc --arg w "the sign-in cache $cdir cannot be looked at ($cstate)" '{readable: false, why: $w, accounts: {}}'; return 0 ;;
  esac
  if [ "$cstate" = dir ] && { [ ! -r "$cdir" ] || [ ! -x "$cdir" ]; }; then
    jq -nc --arg w "the sign-in cache $cdir is a folder this box cannot read" '{readable: false, why: $w, accounts: {}}'
    return 0
  fi
  while IFS=$'\t' read -r vp va _ vf; do
    [ "$vp" = claude ] && vacct["${vf##*/}"]="$va"
  done < <(_cpa_accounts)
  while IFS=$'\t' read -r id file; do
    [ -n "$id" ] || continue
    acct="${vacct[$file]:-}"; since=""; why=""; state=ok
    if [ -z "$acct" ]; then
      state=unknown; why="its credential is not a claude account in the vault listing"
    else
      f="$(_sub_cache_file claude "$acct" "$file")"
      fs="$(_sign_path_state "$f")"
      case "$fs" in
        absent)
          # no reading of its own: a new account, or one omp answers for, whose reading is kept under omp's key
          state=not_read ;;
        file)
          if ! rs="$(jq -r 'if type != "object" then error("not a reading")
              elif (.extra == null or (.extra | type) == "object") then (.extra.state // "")
              else error("extra is not a map") end' "$f" 2>/dev/null)"; then
            state=unknown; why="its last reading cannot be read"
          elif [ "$rs" = needs_login ]; then
            state=needs_login; since="at an unknown time"
            # a file whose age cannot be read still says the login is dead: only its age is unknown
            mt="$(stat -c %Y "$f" 2>/dev/null)" || mt=""
            if [ -n "$mt" ]; then
              since="$(jq -nr --argjson s "$(( $(date +%s) - mt ))" "$_QUOTA_JQ_DEFS"' ($s | fmt_age) + " ago"' 2>/dev/null)" \
                || since="at an unknown time"
            fi
          fi ;;
        *) state=unknown; why="its last reading cannot be looked at ($fs)" ;;
      esac
    fi
    # one row a line, its cells tab-separated (the fields are the account id, a state and fixed words: no tab in any)
    lines="$lines$id"$'\t'"$state"$'\t'"$since"$'\t'"$why"$'\n'
  done < <(jq -r '.[] | select(.provider == "claude" and .ok != false and .disabled != true) | [.id, .file] | @tsv' <<<"$accts")
  if [ -z "$lines" ]; then printf '%s' '{"readable": true, "why": null, "accounts": {}}'; return 0; fi
  # the readings fold into one map, the last of an id winning as it always did
  printf '%s' "$lines" | jq -Rsc '[split("\n")[] | select(length > 0) | split("\t")
      | {key: .[0], value: ({state: .[1]} + (if .[2] == "" then {} else {read: .[2]} end)
                            + (if .[3] == "" then {} else {why: .[3]} end))}]
    | {readable: true, why: null, accounts: (map({(.key): .value}) | add)}' 2>/dev/null \
    || jq -nc '{readable: false, why: "the sign-in readings cannot be put together", accounts: {}}'
}

# A LOGIN THAT SUCCEEDS SETTLES THE READING IT ANSWERS. A needs_login reading is the last read's answer and only a read
# changes it, so the login that fixed an account left the pools and the doctor line calling it dead until the next read.
# The credentials a login writes since <marker> are the accounts it signed in: each one's needs_login reading becomes
# `stale` - signed in again, not read since - which the pools count as usable, until `cel quota --refresh` replaces it
# with a real read. Any other reading is left as it was.
quota_login_recorded() { # <marker: a file made just before the login ran>
  local written p a label path f doc
  written="$(find "$(_cpa_auth_dir)" -maxdepth 1 -name '*.json' -newer "$1" -printf '%f\n' 2>/dev/null)"
  [ -n "$written" ] || return 0
  while IFS=$'\t' read -r p a label path; do
    grep -qxF -- "${path##*/}" <<<"$written" || continue
    f="$(_sub_cache_file "$p" "$a" "${path##*/}")"
    [ -f "$f" ] && jq -e '.extra.state == "needs_login"' "$f" >/dev/null 2>&1 || continue
    doc="$(jq -c '.extra = {state: "stale", reason: "signed in again, not read since - cel quota --refresh re-reads it"}' "$f")" || continue
    _sub_cache_locked _sub_cache_put "$f" "$doc" || true
  done < <(_cpa_accounts)
  return 0
}

# The pools alone, a JSON array; `null` when gateway.pools is not set or not
# applied - a pool the gateway does not enforce refuses nobody. A PURE READ:
# it starts no read of the providers. The steward's subscriptions step asks
# `quota_refresh_behind` once a tick for that, and then reads this.
quota_pools() { # [--cached]   (the subscription list on stdin otherwise)
  # the steward's answer is the pools and whether they are applied: the pools-only read (gateway_pools_json)
  local v; v="$(_quota_pool_view --pools-only "$@")"
  if [ "$v" = null ]; then printf null; else jq -c 'if .applied then .pools else null end' <<<"$v"; fi
}

# Partition one live roster by where each Claude Code agent's requests go (lib/claude-route.sh): direct (its own login),
# gateway (the door or the gateway itself, with the model it asks for and its pool), and other (an address that is neither,
# or a route that cannot be read, said with why). An agent whose process cannot be read is other, never direct.
_quota_claude_agents() {
  local roster
  command -v cel_agent_list >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/rex.sh"
  roster="$(cel_agent_list 2>/dev/null)" || { printf null; return 0; }
  _quota_claude_routes "$roster" 2>/dev/null || printf null
}
_quota_claude_routes() { # <roster json> -> {rows, direct, gateway, other}; fails when the roster cannot be read
  # The steward asks on every pass, so a whole roster that names no claude is answered by the shell alone. Any other is listed
  # by one jq and answered by one, and an agent costs only the read of its route.
  local rows row pid cwd rd routes="" none='{"rows":[],"direct":[],"gateway":[],"other":[]}'
  if [[ "$1" == *'"agents"'*'}' && "$1" != *claude* ]]; then printf '%s\n' "$none"; return 0; fi
  rows="$(jq -r '.result.agents[]? | objects | select(.agent == "claude" and (.sandbox // "") == "")
    | {name: (.name // .pane_id // "?"), pid, cwd, gateway_model}
    | "\(.pid // "")\u001f\(.cwd // "")\u001f\(tojson)"' <<<"$1")" || return 1
  [ -n "$rows" ] || { printf '%s\n' "$none"; return 0; }
  declare -F gateway_door_url >/dev/null || . "${BASH_SOURCE[0]%/*}/gateway.sh"
  declare -F claude_route_of_pid >/dev/null || . "${BASH_SOURCE[0]%/*}/claude-route.sh"
  while IFS=$'\x1f' read -r pid cwd row; do
    rd=""
    [ -z "$pid" ] || rd="$(claude_route_of_pid "$pid" "$cwd")"
    [ -n "$rd" ] || rd='{"route":"unknown","model":null,"blocked_by":"its process is not known"}'
    routes+="{\"a\":$row,\"r\":$rd}"$'\n'
  done <<<"$rows"
  # a pool is named by the id asked for; omp/ is the gateway's omp route, which is no pool
  jq -sc --arg omp "$GATEWAY_OMP_PREFIX" '
    map({name: .a.name, route: .r.route, model: (.r.model // (if (.a.gateway_model // "") == "" then null else .a.gateway_model end)),
         blocked_by: .r.blocked_by, provider: .r.provider}
      | .pool = ((.model // "") | if contains("/") then split("/")[0] else null end | if . == $omp then null else . end)) as $r | {
    rows: $r,
    direct: ($r | map(select(.route == "own") | {name, runtime: "claude"}) | unique_by(.name)),
    gateway: ($r | map(select(.route == "door" or .route == "gateway")
      | {name, model, pool}) | unique_by(.name)),
    other: ($r | map(select(.route == "elsewhere" or .route == "unknown") | {name, route, blocked_by, provider}))}' <<<"$routes"
}

# --- THE ANSWER -------------------------------------------------------------
#
# A READING IS THE ANSWER, TAKEN ONCE. quota_refresh_now reads every provider the
# way the live path always has - the subscriptions, the balances, omp's
# orchestrator pool, the vault's list and the pools - and publishes the whole
# document to quota-reading.json in the cache directory, stamped with when it was
# taken. `cel quota` reads that one file and nothing else: no provider, no omp,
# no gateway, no yq. So the answer comes back at once, and says how old it is.
#
# ONE REFRESHER, ONE AT A TIME. quota_refresh_now is the only read of the
# providers behind the answer, and it runs under the refresh lock (_quota_locked),
# so two reads never run at once. A plain `cel quota` starts one behind its
# answer when the reading is older than _QUOTA_REFRESH_SECS; that run checks the
# age again once it holds the lock, so an ask that lands behind another finds the
# reading fresh and starts nothing. `--refresh` waits for a read and answers with
# it; `--cached` starts none.
#
# A FAILED READ KEEPS THE LAST GOOD ONE, AND SAYS SO. A row whose provider could
# not be read keeps its last windows (_sub_carry_last) and the answer says the
# refresh failed, in cel's words; a read that cannot be assembled at all keeps
# the document and records why.
_quota_reading_file() { printf '%s/quota-reading.json' "$(_sub_cache_dir)"; }

# THE REFRESH LOCK: flock on a file in the cache directory. <wait> blocks up to
# two minutes for a read in progress; <now> gives up at once (75). Without flock
# the read runs unlocked, as _sub_cache_locked's writes do.
_quota_locked() { # <wait|now> <cmd...>
  local mode="$1" dir lock fd="" rc=0
  shift
  dir="$(_sub_cache_dir)"
  mkdir -p "$dir"; chmod 700 "$dir" 2>/dev/null || true
  lock="$dir/quota-refresh.lock"
  # braced: a bare `exec ... 2>/dev/null` silences every later stderr write
  if command -v flock >/dev/null 2>&1 && { exec {fd}>>"$lock"; } 2>/dev/null; then
    if [ "$mode" = wait ]; then flock -w 120 "$fd" || { exec {fd}>&-; return 75; }
    else flock -n "$fd" || { exec {fd}>&-; return 75; }; fi
  else fd=""; fi
  "$@" || rc=$?
  [ -z "$fd" ] || exec {fd}>&-
  return "$rc"
}

# Is a read holding the refresh lock right now? Asked, never waited for.
_quota_refreshing() {
  local fd lock
  lock="$(_sub_cache_dir)/quota-refresh.lock"
  [ -e "$lock" ] && command -v flock >/dev/null 2>&1 || return 1
  { exec {fd}>>"$lock"; } 2>/dev/null || return 1
  if flock -n "$fd"; then exec {fd}>&-; return 1; fi
  exec {fd}>&-
  return 0
}

# Is the stored reading older than the refresh interval, or absent?
_quota_due() {
  local at
  at="$(jq -r '.at // 0' "$(_quota_reading_file)" 2>/dev/null || true)"
  [ $(( $(date +%s) - ${at:-0} )) -ge "$_QUOTA_REFRESH_SECS" ]
}

# The stored reading as it stands now: its document with every subscription row
# aged to this moment (sub_row_now), and its time. null when none was taken.
_quota_reading_now() {
  local out
  out="$(jq -c "$_SUB_RESET_JQ"'
    select(type == "object" and (.doc | type) == "object")
    | .doc.subscriptions |= map(select(type == "object") | sub_row_now)' \
    "$(_quota_reading_file)" 2>/dev/null || true)"
  printf '%s' "${out:-null}"
}

# THE DOCUMENT A READ TAKES: every subscription, balance, pool and gateway fact
# as the live path reads them, and the pool view the human answer draws from.
# Only quota_refresh_now calls this.
quota_read_doc() {
  local wsdir subs view="null" agents=null bal="[]" p wn wd acct vet k r st floor unit pool gw
  wsdir="$(ws_current 2>/dev/null || true)"
  # SUBSCRIPTIONS FIRST, because they are what the fleet actually runs on: the
  # API balances underneath are the fallback routes.
  subs="$(subscription_list)"
  # POOLS, only when gateway.pools is set: each vault row names its pool, and the
  # agents no pool can hold are named. Unset, nothing here changes.
  view="$(printf '%s' "$subs" | _quota_pool_view)"
  if [ "$view" != null ]; then
    subs="$(jq -c --argjson v "$view" "$_SUB_KEY_JQ"'
      map(if type == "object" and ((sub_key) as $k | $v.keys | has($k)) then . + {pool: $v.keys[sub_key]} else . end)' <<< "$subs")"
    agents="$(_quota_claude_agents)"
  fi
  for p in $(_quota_providers ""); do
    while IFS=$'\t' read -r wn wd; do
      r="$(quota_remaining "$p" "$wd")"
      acct="" vet=false
      k="$(_quota_key "$p" "$wd")"
      [ -n "$k" ] && acct="$(printf '%s' "$k" | sha256sum | cut -c1-12)"
      if quota_vetoed "$p" "$r"; then vet=true; fi
      st="$(quota_state "$p" "$wd" "$r")"
      floor="$(provider_balance "$p" floor)"
      unit="$(provider_balance "$p" unit)"
      bal="$(printf '%s' "$bal" | jq -c --arg p "$p" --arg r "$r" --arg w "$wn" --arg a "$acct" \
        --argjson v "$vet" --arg st "$st" --arg f "$floor" --arg u "$unit" \
        '. + [{provider: $p, workspace: $w, remaining: $r, state: $st, floor: $f, unit: $u, account: $a, vetoed: $v}]')"
    done < <(_quota_owners "$p" "$wsdir")
  done
  pool="$(quota_orch_pool)"
  gw="$(_cpa_labels | awk -F'\t' '{print tolower($1 "|" $3)}' | jq -Rsc 'split("\n") | map(select(length > 0))')"
  jq -nc --argjson s "$subs" --argjson b "$bal" --argjson o "$pool" --argjson g "$gw" \
    --argjson v "$view" --argjson a "$agents" \
    '{doc: ({subscriptions: $s, balances: $b, orch_pool: $o, gateway: $g}
            + (if $v == null then {} else {pools: $v.pools, pools_applied: $v.applied, agents_not_in_a_pool: $a.direct, gateway_claude_agents: $a.gateway} end)
            + (if (($a.other // []) | length) == 0 then {} else {claude_other: $a.other} end)),
      pool_view: $v}'
}

# THE ONE REFRESHER. Reads the providers as quota_read_doc does and publishes the
# reading. Runs under the refresh lock only. Its subscription reads are never
# served from the per-account cache (_SUB_TTL 0): a refresh is a read.
quota_refresh_now() {
  local _SUB_TTL=0 doc now file old=""
  now="$(date +%s)"
  file="$(_quota_reading_file)"
  # what it reads again for each provider and workspace, parsed once in this shell
  cel_config_warm
  local f ws
  for ws in $(registry_names); do
    ws="$(registry_path "$ws")" || continue
    for f in "$ws/workspace.yaml" "$ws/workspace.local.yaml"; do [ ! -f "$f" ] || _yaml_json "$f" >/dev/null || true; done
  done
  doc="$(quota_read_doc 2>/dev/null || true)"
  if printf '%s' "$doc" | jq -e 'type == "object"' >/dev/null 2>&1; then
    _sub_cache_put "$file" "$(jq -nc --argjson at "$now" --argjson r "$doc" \
      '{at: $at, doc: $r.doc, pool_view: $r.pool_view, failed: null}')" || true
  else
    old="$(jq -c --argjson at "$now" \
      --arg why "the providers could not be read - the last good reading is kept" \
      '.failed = {at: $at, why: $why}' "$file" 2>/dev/null || true)"
    [ -z "$old" ] || _sub_cache_put "$file" "$old" || true
  fi
}

# What `cel quota` starts behind an answer: a read, when the reading is due and
# none is running. The read it starts re-checks under the lock (see above).
quota_refresh_if_due() {
  _quota_due || return 0
  quota_refresh_now
}

# THE STEWARD'S REFRESH, ONCE A TICK. Starts `cel quota --refresh-if-due` behind
# the caller's answer when the stored reading is missing or due and no read is
# running. Its output goes nowhere: the answer is already given. Returns at once.
quota_refresh_behind() {
  _quota_due || return 0
  _quota_refreshing && return 0
  ( "$CEL_ROOT/bin/cel" quota --refresh-if-due </dev/null >/dev/null 2>&1 & )
}

# THE --json ANSWER: the reading's document, its balances narrowed to one provider
# when one is named, and its time. `reading.at` is null when nothing was read.
_quota_json() { # <reading> <provider>
  local refreshing=false
  _quota_refreshing && refreshing=true
  jq -c --arg only "$2" --argjson refreshing "$refreshing" --argjson now "$(date +%s)" '
    if . == null then
      {subscriptions: [], balances: [], orch_pool: null, gateway: [],
       reading: {at: null, age_s: null, refreshing: $refreshing, failed: null}}
    else
      (.doc | .balances |= map(select($only == "" or .provider == $only)))
      + {reading: {at: (.at | todate), age_s: (($now - .at) | if . < 0 then 0 else . end),
                   refreshing: $refreshing, failed: (.failed // null)}}
    end' <<< "$1"
}

# THE HUMAN ANSWER: how old the reading is and whether a read is running, the
# subscriptions with each window's reset, the renewal, the pools when set, and
# the balances. ONE jq program reads the reading and emits every line's words
# as a record (fields joined by the unit separator, which no word carries);
# bash prints each record with the layout it always had. Two things stay in
# bash: column padding, and the fixed-point numbers (a remaining balance to two
# places, which printf rounds from the exact binary value as C does and jq
# cannot). So the answer starts two processes however many accounts it draws:
# this jq, and the clock.
_QUOTA_HUMAN_JQ="$_QUOTA_JQ_DEFS"'
def refresh_line:
  ((.extra.state // "") as $st | $st == "unreadable" or $st == "needs_login") as $bad
  | (.extra.failed // null) as $failed
  | if ($bad | not) and $failed == null then ""
    else ([.windows[]? | select(.stale == true) | (.read_at // empty)] | sort | last // $failed.read_at // "") as $since
      # a working account whose newest read failed says why here; a bad one says it on its own line
      | (if $bad or ($failed.why // "") == "" then "" else ", \($failed.why)" end) as $why
      | if $since == "" then "               refresh failed\($why) - there is no good reading to keep"
        else (($since | sub_epoch) // 0) as $e
          | "               refresh failed\($why) - the windows above are the last good reading, read \($since | reset_human) (\(($now - $e) | fmt_age) ago)"
        end
    end;
def pool_parts:
  . as $q
  | ([$q.unusable[]? | .account + " " + .why] | join(", ") | dash) as $unusable
  | (if $q.tightest == null then "-"
     else ($q.tightest.name + (if $q.tightest.scope then " " + $q.tightest.scope else "" end)
           + " " + ($q.tightest.used_pct | round | tostring)
           + "% (" + $q.tightest.account + (if $q.tightest.last_known then ", last known" else "" end) + ")")
     end) as $tight
  | ([$q.cooling[]? | .account + "=" + (.until // "-")] | join(" ") | dash) as $cooling
  | (($q.cooling_unknown // []) | join(" ") | dash) as $unknown
  | ($q.resets_at | dash) as $re
  | ($q.overflow | dash) as $ovf
  | [ (if $q.state == "full" then
         (if $q.usable == 0 then (if ([$q.unusable[]? | select(.why == "sign-in could not be read")] | length) > 0
            then "SIGN-IN UNKNOWN - the sign-in could not be read, so no account is known to be usable"
            else "FULL - no usable account" end)
          elif $re != "-" then "FULL until \($q.resets_at | reset_human)"
          else "FULL - no reset known" end)
       else empty end),
      "\($q.usable) of \($q.total) usable" + (if $unusable == "-" then "" else " (\($unusable))" end),
      (if $tight == "-" then "no window read" else "tightest \($tight)" end),
      (if $cooling == "-" and $unknown == "-" then "cooling none"
       elif $cooling == "-" then "cooling unknown - the gateway did not say"
       else "cooling " + ([$q.cooling[]? | .account + (if (.until // "-") == "-" then "" else " until \(.until | reset_human)" end)] | join(", "))
            + (if $unknown == "-" then "" else " (others unknown)" end)
       end),
      (if $ovf == "-" then empty else "overflow -> \($ovf)" end),
      (($q.overflow_today.served // {}) | to_entries[] | "served \(.key)\u0027s overflow \(.value | times) today"),
      (($q.overflow_today.sent // {}) | to_entries[] | "overflowed to \(.key) \(.value | times) today")
    ];
def unpooled_text($a):
  if $a == null then "  not in a pool: unknown - the agent list could not be read"
  elif ($a | length) == 0 then "  not in a pool: no agent - none runs Claude Code on this box\u0027s own login"
  else "  not in a pool: \([$a[].name] | join(", ")) - Claude Code on this box\u0027s own Claude login, outside the gateway" end;
if (type == "object") and ((.doc | type) == "object") then
  . as $R
  | ($R.doc.subscriptions // []) as $subs
  | $R.pool_view as $v
  | (["AGE", (($now - (.at // 0)) | fmt_age)] | join("\u001f")),
    (if ($R.failed.why // "") == "" then empty else (["FAIL", $R.failed.why] | join("\u001f")) end),
    (["HDR", (if $v == null then "0" else "1" end)] | join("\u001f")),
    (if ($subs | length) == 0 then (["NONE"] | join("\u001f")) else empty end),
    ($subs[] | select(type == "object")
      | (["ROW", (.provider | tostring), ((.label // .account) | tostring),
          (if has("pool") then ((.pool // "-") | tostring) else "" end),
          window_text($bw), refresh_line] | join("\u001f"))),
    (["BLANK"] | join("\u001f")),
    (if $v == null then empty else
       (["PHDR"] | join("\u001f")),
       ($v.pools[]? | (["PROW", (.name | tostring), ([.accounts[]?.id] | join(" ") | dash), (pool_parts | join(" · "))] | join("\u001f"))),
       (if ($v.faults | tostring) == "0" then empty
        else (["NOTE", "  gateway.pools has \($v.faults) fault(s) - accounts it could not place are left out: cel gateway pools --check"] | join("\u001f")) end),
       (if ($v.applied | tostring) == "true" then empty
        else (["NOTE", "  pools are set but not applied - the gateway still serves every account to every agent (cel gateway pools --apply)"] | join("\u001f")) end),
       (($R.doc.gateway_claude_agents // []) | group_by(.pool)[]
        | ["NOTE", "  Claude Code (\(.[0].pool // "gateway without a pool")): \(map(.name) | join(", "))"] | join("\u001f")),
       (["UNPOOL", unpooled_text($R.doc.agents_not_in_a_pool)] | join("\u001f")),
       (($R.doc.claude_other // [])[] | ["NOTE", "  not in a pool: \(.name) - " + (if .route == "elsewhere" then (if .provider then "its requests go to another provider (" + .provider + ")" else "its requests go to an address that is neither the gateway nor its door" end) else "its route is not known (\(.blocked_by // "unread"))" end)] | join("\u001f")),
       (["BLANK"] | join("\u001f"))
     end),
    (["BHDR"] | join("\u001f")),
    ($R.doc.balances[]? | select((.provider // "") != "") | select($only == "" or .provider == $only)
      | (["BAL", (.provider | tostring), (.workspace | dash), (.remaining | dash), (.unit | dash), (.floor | dash), (.state | dash), (.vetoed | tostring)] | join("\u001f")))
else empty end
';

# A ROW'S LABEL IN ITS COLUMN (b256). A label wider than its column loses its email first: the tag that follows a
# shared email is what tells two rows apart. A tag that leaves the email no room loses its plan.
_quota_label_fit() { # <label> <width>
  local l="$1" w="$2" tag email
  [ "${#l}" -le "$w" ] && { printf '%s' "$l"; return 0; }
  case "$l" in
    *" (org "*|*" (no org"*)
      email="${l%% (*}"; tag="${l#"$email"}"
      if [ $(( w - ${#tag} )) -lt 6 ]; then case "$tag" in *" (org "*,*) tag="${tag%%,*})" ;; esac; fi
      if [ "${#tag}" -lt "$w" ]; then printf '%s%s' "${email:0:w-${#tag}}" "$tag"
      else printf '%s' "${tag:1:w}"; fi ;;
    *) printf '%s' "${l:0:w}" ;;
  esac
}

_quota_human() { # <reading> <provider>
  local reading="$1" only="$2" now bw cols recs kind a b c d e f g view=0 st refreshing=false
  if [ "$reading" = null ]; then
    printf '  no reading yet - the providers have not been read on this box%s\n\n' \
      "$(_quota_refreshing && printf ' - a read is running now' || true)"
    return 0
  fi
  _quota_refreshing && refreshing=true
  # The track is sized to the terminal, and a terminal too narrow for one is
  # given the text it had before.
  cols="${COLUMNS:-0}"; [ "$cols" -gt 0 ] 2>/dev/null || cols="$(tput cols 2>/dev/null || echo 80)"
  bw=0; [ "$cols" -ge 100 ] 2>/dev/null && bw=10
  now="$(date +%s)"
  recs="$(jq -r --argjson now "$now" --argjson bw "$bw" --arg only "$only" "$_QUOTA_HUMAN_JQ" <<< "$reading")"
  while IFS=$'\037' read -r kind a b c d e f g; do
    case "$kind" in
      AGE) if [ "$refreshing" = true ]; then printf '  read %s ago - a read is running now\n' "$a"
           else printf '  read %s ago\n' "$a"; fi ;;
      FAIL) printf '  the last read failed: %s - the readings below are the last good ones\n' "$a" ;;
      HDR) view="$a"
           if [ "$view" = 1 ]; then printf '  %-12s %-24s %-10s %s\n' SUBSCRIPTION ACCOUNT POOL WINDOWS
           else printf '  %-12s %-24s %s\n' SUBSCRIPTION ACCOUNT WINDOWS; fi ;;
      NONE) printf '  none - no signed-in Claude or Codex credential on this box\n' ;;
      ROW) if [ "$view" = 1 ]; then printf '  %-12s %-24s %-10s %s\n' "$a" "$(_quota_label_fit "$b" 24)" "$c" "$d"
           else printf '  %-12s %-24s %s\n' "$a" "$(_quota_label_fit "$b" 24)" "$d"; fi
           [ -z "$e" ] || printf '%s\n' "$e"
           printf '               plan renewal not known\n' ;;
      BLANK) printf '\n' ;;
      PHDR) printf '  %-10s %-22s %s\n' POOL ACCOUNTS STATE ;;
      PROW) printf '  %-10s %-22s %s\n' "$a" "$b" "$c" ;;
      NOTE|UNPOOL) printf '%s\n' "$a" ;;
      BHDR) printf '  %-12s %-12s %-14s %-8s %s\n' PROVIDER WORKSPACE REMAINING FLOOR STATE ;;
      BAL) if [ "$c" = unknown ]; then st="$(quota_state_human "$f")"
           elif [ "$g" = true ]; then st="VETOED - below floor; workers will not be sent here"
           else st=ok; fi
           [ "$c" = unknown ] || printf -v c '%.2f' "$c"
           printf '  %-12s %-12s %-14s %-8s %s\n' "$a" "$b" "$c $d" "$e" "$st" ;;
    esac
  done <<< "$recs"
}

cmd_quota() { # [provider] [--json] [--cached] [--refresh]
  local json=0 only="" cached=0 refresh=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      --cached) cached=1; shift ;;
      --refresh) refresh=1; shift ;;
      --refresh-if-due) refresh=2; shift ;;
      -h|--help) printf 'usage: cel quota [provider] [--json] [--cached] [--refresh]\n'; return 0 ;;
      *) only="$1"; shift ;;
    esac
  done
  _sub_migrate_vault
  # The answer is the reading as it stands. A read happens only where asked for
  # one: --refresh waits for it; a plain ask starts one behind the answer when the
  # reading is due; --cached starts nothing.
  if [ "$refresh" -eq 1 ]; then _quota_locked wait quota_refresh_now || true
  elif [ "$refresh" -eq 2 ]; then _quota_locked wait quota_refresh_if_due || true; return 0
  elif [ "$cached" -eq 0 ]; then quota_refresh_behind
  fi
  local reading; reading="$(_quota_reading_now)"
  if [ "$json" -eq 1 ]; then _quota_json "$reading" "$only"
  else _quota_human "$reading" "$only"; fi
}

# WHO THE ORCHESTRATORS RUN ON. Root and every orchestrator use omp's own
# Anthropic credentials, so the usage card tags an account `orch` from the
# same document the steward's pool check reads, and `not orch` for one omp
# has disabled - a Claude account can be healthy in the gateway's vault and
# still be out of the orchestrators' pool. {live, disabled}, emails
# lowercased; both empty when omp is absent or answers nothing usable.
quota_orch_pool() {
  local raw; raw="$(_sub_omp_usage)"
  printf '%s' "${raw:-null}" | jq -c '
    def anth: ((.provider // "") | ascii_downcase) as $p | $p == "anthropic" or $p == "claude";
    def who: ((.email // .metadata.email // .accountId // .metadata.accountId // "") | tostring | ascii_downcase);
    {live: [(.reports // [])[]? | select(type == "object") | select(anth) | who | select(. != "")],
     disabled: [(.disabledCredentials // [])[]? | select(type == "object") | select(anth) | who | select(. != "")]}' \
    2>/dev/null || printf '{"live":[],"disabled":[]}'
}

# ON PACE FOR THE CAP. Reads a subscription list (the JSON array
# subscription_list prints) on stdin and prints the windows at risk: projected
# to reach 100% before they reset at the pace so far, or already at 95%. The
# projection is used / fraction-of-window-elapsed, and only once 5% of the
# window has passed - earlier than that it is a guess about one burst. The
# dashboard's usage card draws the same rule (tools/dash/v2.mjs).
#
# A WINDOW WHOSE RESET HAS PASSED IS NOT AT RISK. The list is usually the
# cached one, and a cache file is only rewritten when someone asks the
# providers again, so its number can describe a window that is already over.
# Every row goes through sub_row_now first (the one rule, _SUB_RESET_JQ), so
# such a window has no number and is never quoted, and the reset each entry
# names comes with its epoch (`reset_epoch`) for the steward to keep. A
# last-known window (the read failed, it is still running) counts at its last
# number and says so: `last_known`, `read_at` - until it is `unread` (read
# longer ago than CEL_SUB_UNREAD_AFTER_H), when it is not projected at all:
# quota_unread says that account instead. EXCEPT A SPENT ONE: a week only
# climbs until it resets, so an unread window at 100% is still spent - at
# risk, never projected, and its entry carries what to say about it
# (`say`: "100% spent (last known, not read since <time>)").
quota_at_risk() {
  jq -c "$_SUB_RESET_JQ"'
    def len: if . == "5h" then 18000 elif . == "1d" or . == "daily" then 86400
             elif . == "7d" or . == "weekly" then 604800 elif . == "monthly" or . == "30d" then 2592000
             else (capture("^(?<n>[0-9]+)(?<u>[hd])$") | (.n | tonumber) * (if .u == "h" then 3600 else 86400 end))? // null end;
    now as $now
    | [ .[]? | select(type == "object") | sub_row_now | . as $s
        | (.windows // [])[] | select(type == "object" and .reset != true)
        | select(.unread != true or (.used_pct // 0) >= 100)
        | (.used_pct // 0) as $u
        | ((.name // "") | len) as $l
        | ((.resets_at // null) | sub_epoch) as $r
        | (if $l != null and $r != null then (($l - ($r - $now)) / $l) else null end) as $f
        | (if .unread == true then ($u | round)
           elif $f != null and $f > 0.05 and $f <= 1 then ([999, ($u / $f)] | min | round) else ($u | round) end) as $p
        | select($p >= 100 or $u >= 95)
        | {provider: $s.provider, who: ($s.label // $s.account), window: .name, scope: .scope,
           used_pct: ($u | round), projected_pct: $p, resets: .resets_at, reset_epoch: ($r | if . == null then null else floor end),
           last_known: (.stale == true), read_at: (if .stale == true then .read_at else null end)}
          + (if .unread == true
             then {unread: true, say: "\($u | round)% spent (last known, not read since \(.read_at // "unknown time"))"}
             else {} end) ]' 2>/dev/null || printf '[]'
}

# NOT READ, AND WHY. Reads a subscription list on stdin and prints one entry
# per account with a window nobody has managed to read for longer than
# CEL_SUB_UNREAD_AFTER_H: {provider, who, read_at (the oldest such reading),
# state, why (the row's reason, ending in what to do), last (its last known
# windows, for context only)}. A pace alert built from a number that old is a
# forecast from a floor, so the steward says this instead. A spent window is
# `7d 100% spent` here and nothing more: quota_at_risk already says it with
# when it was read, and one account is not told twice.
quota_unread() {
  jq -c "$_SUB_RESET_JQ"'
    [ .[]? | select(type == "object") | sub_row_now | . as $s
      | [(.windows // [])[] | select(type == "object" and .unread == true)] as $u
      | select(($u | length) > 0)
      | (.extra.state // "") as $st
      # a working account keeps its own reason (its top-up is off, say): what matters here is why its read failed
      | (((if $st == "enabled" or $st == "disabled" then .extra.failed.why else null end) // .extra.reason // "")
         | if . == "" then "the read failed" else . end) as $r
      | {provider: $s.provider, who: ($s.label // $s.account), state: $st,
         read_at: ($u | map(.read_at) | sort | first),
         why: (if $st == "needs_login" then $r
               elif $st == "stale" then $r + " - stale for hours, so the gateway is not refreshing it: see cel gateway status, and sign in again (cel gateway login " + $s.provider + ") if it shows an error"
               elif $st == "unreadable" then "unreadable: " + $r + " - see cel quota"
               else $r + " - see cel quota" end),
         last: ($u | map(.name + (if .scope then " " + .scope else "" end) + " " + ((.used_pct // 0) | round | tostring) + "%"
                         + (if (.used_pct // 0) >= 100 then " spent" else " not forecast" end)))} ]' \
    2>/dev/null || printf '[]'
}

# The providers `cel quota` reports a balance for: one named, or every
# provider that declares one.
_quota_providers() { # [provider]
  if [ -n "${1:-}" ]; then printf '%s' "$1"; return 0; fi
  _mq -r '.providers | to_entries[] | select(.value.balance != null) | .key'
}

# name<TAB>wsdir for every registered workspace whose OWN env (workspace.yaml
# `env:` or env.local) sets this provider's key - or, when none does, one line
# for the workspace you are standing in. A balance belongs to the workspace
# that owns the key, wherever `cel quota` is run from.
_quota_owners() { # <provider> [wsdir]
  local p="$1" cur="${2:-}" keyenv n d found=0
  keyenv="$(provider_get "$p" key_env)"
  if [ -n "$keyenv" ]; then
    for n in $(registry_names 2>/dev/null || true); do
      d="$(registry_path "$n" 2>/dev/null || true)"
      [ -n "$d" ] && [ -f "$d/workspace.yaml" ] || continue
      # the caller's own environment is NOT this workspace's key: unset it
      # first, so only what the workspace itself declares counts.
      if [ -n "$( ( set +u; unset "$keyenv"
                    eval "$(ws_env_exports "$d" 2>/dev/null)" >/dev/null 2>&1
                    printf '%s' "${!keyenv:-}" ) )" ]; then
        printf '%s\t%s\n' "$n" "$d"; found=1
      fi
    done
  fi
  [ "$found" -eq 1 ] && return 0
  local cn=""; [ -n "$cur" ] && cn="$(ws_name "$cur" 2>/dev/null || true)"
  printf '%s\t%s\n' "$cn" "$cur"
}

