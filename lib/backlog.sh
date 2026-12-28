# shellcheck shell=bash
# cel backlog - what a product builds next, behind one seam (docs/backlog.md).
#
# TWO LAYERS, like the forge seam (lib/forge.sh):
#   - the VERBS (cmd_backlog): who may ask, the lifecycle rules, refusals and
#     the cache. The same code whichever backend keeps the items.
#   - the BACKEND OPS: store and fetch items in one canonical JSON shape. A
#     built-in backend is the set of functions _backlog_<backend>_<op>, called
#     through backlog_op. A backend that is not built in (a tracker, or an
#     adapter command) is one more such set, never a change to the verbs.
#
# THE OP CONTRACT. Every op takes <wsdir> <product> <request-json> (the
# request also carries `product`) and prints ONE JSON value on stdout. Exit 0
# ok, 2 not found, 3 conflict (the `rev` sent is not the item's), 4 refused;
# anything else is a failure. A reason goes on stderr; stdout is empty on
# failure.
#   caps   {}                                  -> {version: 1, cas: native|check|none,
#                                                  rank: native|field|none, links: native|stored,
#                                                  acceptance: structured|markdown}
#   list   {status?: [..], limit?}             -> [item]  (rank order, unranked last)
#   get    {id}                                -> item
#   create {item: {title, why, acceptance, rank?, status}, by, note} -> item
#   update {id, rev, set: {...}, by, note}     -> item  (`by` and `note` are the audit line)
#   link   {id, pr: {repo, number, url}, by}   -> item
#   archive {cutoff, dry_run, by}              -> {dry_run, items}   (optional: a backend with no archive leaves it out)
#   restore {id, by}                           -> item               (optional)
#   archived {id?}                             -> [item]             (optional: the archive's items)
# The canonical item:
#   {id, url, rev, title, why, acceptance: [{id, text, evidence}], rank,
#    status, ready: {by, at}|null, assignee, builder, prs: [{repo, number, url}],
#    verdict: {result, by, at, heads, note, evidence}|null, created_at, updated_at}
# `status` is always this vocabulary (BACKLOG_STATUSES); a tracker maps its own.
#
# WHICH BACKEND: `products[].backlog.backend`, else a workspace-level
# `backlog.backend`, else `file` - read from the committed workspace.yaml
# only, never the workspace.local.yaml overlay (lib/yaml.sh), so one login
# cannot move a product's backlog. A backend this cel does not have is
# refused by name; nothing is read or written.
#
# THE FILE BACKEND keeps a product's items at
# <ws>/.cel/products/<p>/backlog.yaml, box-local (.cel/ is gitignored). Every
# write holds backlog.lock, reads the file afresh, checks it is a backlog
# before and after the change, and replaces it whole by temp + rename, so two
# writers never drop each other's item and a reader never sees half a file. A
# file that is not a backlog - a hand edit that broke it - is refused, never
# overwritten. Each write appends one line to backlog.log.jsonl.
#
# THE ARCHIVE (backlog.archive.yaml, beside the working file). A done item
# (accepted or dropped) last changed at or before the cutoff moves there whole,
# with its verdict, links and history; nothing is deleted. The cutoff comes from
# the product's archive_after_days (workspace.yaml, 7 by default), in `cel
# backlog archive`, and after each accept or drop. Every reader reads the
# working file; the archive is read when asked for (--archived, search, show).
#
# THE CACHE: every list a verb reads is kept at
# <ws>/.cel/products/<p>/backlog.cache.json. A read whose backend fails shows
# the cache and its age instead; a write never queues - it is refused with
# nothing recorded. An empty answer for a product with no cache leaves no file
# behind, so a workspace without a backlog has no new files.
#
# WHO MAY WRITE (spec A.4). The lead SEAT adds, edits, ranks, assigns, drops,
# signs off (`ready`) and judges (`accept`/`reject`): the product's lead agent
# (CEL_ROLE=lead, launched for that product), or a person - with no people:
# in workspace.yaml a person's own shell is the owner; with people: it is the
# person this login names (me:) when they hold product-lead for the product or
# owner. The BUILDER takes, links, marks built and releases: the product's own
# solo agent, <p>-orch or one of its lanes. Core and every other agent role
# are refused every write. Reads are anyone's. Acceptance is recorded on the
# item; it does not gate `cel pr land` (products[].acceptance: gate is later
# work).
[ -n "${_CEL_BACKLOG:-}" ] && return 0
_CEL_BACKLOG=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/identity.sh
. "${BASH_SOURCE[0]%/*}/identity.sh"   # cel_launch_identity, cel_agent_role: who is asking
# shellcheck source=lib/forge.sh
. "${BASH_SOURCE[0]%/*}/forge.sh"      # forge_pr_view: accept/reject read the PR's current head

BACKLOG_STATUSES="proposed ready building built accepted rejected landed dropped"
BACKLOG_BACKENDS="file"
# archive, restore and archived are optional: a backend without them has no
# archive, and its verbs refuse that by name.
BACKLOG_OPS="caps list get create update link archive restore archived"
BACKLOG_OPEN_STATUSES="proposed ready building built rejected"
BACKLOG_DONE_STATUSES="accepted landed dropped"

_backlog_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
_backlog_dir() { printf '%s/.cel/products/%s' "$1" "$2"; }               # <wsdir> <product>
_backlog_cache_file() { printf '%s/backlog.cache.json' "$(_backlog_dir "$1" "$2")"; }
_backlog_fail() { c_err "$*" >&2; exit 1; }

# --- configuration -----------------------------------------------------------

# The product's backend, from the committed workspace.yaml. Status 1, with
# the reason on stderr, for a value that is not a mapping or a backend this
# cel does not have.
backlog_backend() { # <wsdir> <product> -> the backend's name
  local out b src
  out="$(_yqr -r --arg p "$2" '
    ((.products // []) | if type == "array" then (map(select(type == "object" and .name == $p))[0].backlog) else null end) as $pb
    | (if $pb != null then ["products[\($p)].backlog", $pb]
       elif .backlog != null then ["backlog", .backlog]
       else ["the default", {}] end) as [$src, $v]
    | if ($v | type) != "object" then "!\($src) is not a mapping (want: backend: file)"
      elif (($v.backend // "file") | type) != "string" then "!\($src).backend is not a word"
      else "\($v.backend // "file")\t\($src)" end' "$1/workspace.yaml" 2>/dev/null)" \
    || { printf "cel backlog: %s/workspace.yaml does not parse - nothing read or written\n" "$1" >&2; return 1; }
  case "$out" in
    '!'*) printf "cel backlog: %s's %s in workspace.yaml - nothing read or written\n" "$2" "${out#!}" >&2; return 1 ;;
  esac
  b="${out%%$'\t'*}" src="${out#*$'\t'}"
  case " $BACKLOG_BACKENDS " in *" $b "*) printf '%s' "$b"; return 0 ;; esac
  printf "cel backlog: %s's backlog backend is '%s' (%s.backend in workspace.yaml), and this cel has only: %s - nothing read or written\n" \
    "$2" "$b" "$src" "$BACKLOG_BACKENDS" >&2
  return 1
}

# Every backend op goes through here: the request gains `product`, and the
# backend's functions do the rest. An optional op a backend leaves out answers
# 5 and prints nothing.
backlog_op() { # <op> <wsdir> <product> [request-json]
  local op="$1" wsdir="$2" p="$3" req="${4:-}" b
  [ -n "$req" ] || req='{}'
  case " $BACKLOG_OPS " in *" $op "*) ;; *) printf 'cel backlog: no backend op %s\n' "$op" >&2; return 1 ;; esac
  b="$(backlog_backend "$wsdir" "$p")" || return 1
  declare -F "_backlog_${b}_$op" >/dev/null || return 5
  req="$(jq -c --arg p "$p" '. + {product: $p}' <<<"$req")" || { printf 'cel backlog: the %s request is not JSON\n' "$op" >&2; return 1; }
  "_backlog_${b}_$op" "$wsdir" "$p" "$req"
}

# The archive's age in days: products[].backlog.archive_after_days, else
# backlog.archive_after_days, else 7. Read from the committed workspace.yaml
# only, as the backend is. Status 1 with the reason for a value that is not a
# whole number of days from 1 to 3650.
backlog_archive_days() { # <wsdir> <product> -> the days
  local out
  out="$(_yqr -r --arg p "$2" '
    ((.products // []) | if type == "array" then (map(select(type == "object" and .name == $p))[0].backlog) else null end) as $pb
    | (if ($pb | type) == "object" and $pb.archive_after_days != null then ["products[\($p)].backlog", $pb.archive_after_days]
       elif (.backlog | type) == "object" and .backlog.archive_after_days != null then ["backlog", .backlog.archive_after_days]
       else ["the default", 7] end) as [$src, $v]
    | if ($v | type) == "number" and $v == ($v | floor) and $v >= 1 and $v <= 3650 then "\($v)"
      else "!\($src).archive_after_days is not a whole number of days from 1 to 3650" end' "$1/workspace.yaml" 2>/dev/null)" \
    || { printf "cel backlog: %s/workspace.yaml does not parse - nothing read or written\n" "$1" >&2; return 1; }
  case "$out" in
    '!'*) printf 'cel backlog: %s - nothing archived\n' "${out#!}" >&2; return 1 ;;
  esac
  printf '%s' "$out"
}

# --- the file backend --------------------------------------------------------

_backlog_file_path() { printf '%s/backlog.yaml' "$(_backlog_dir "$1" "$2")"; }
_backlog_archive_path() { printf '%s/backlog.archive.yaml' "$(_backlog_dir "$1" "$2")"; }

# IS IT A BACKLOG: the first problem, or "" when there is none. Shared by the
# read before every op and the check of every document a write would leave.
_BACKLOG_JQ_CHECK='
def text_or_null: . == null or type == "string";
def whole($min): type == "number" and . == floor and . >= $min;
def item_problem($next; $statuses):
  if type != "object" then "an item is not a mapping"
  elif (.id | type) != "string" then "an item id is not b<n>"
  elif (.id | test("^b[1-9][0-9]*$") | not) then "the id \(.id) is not b<n>"
  elif (.id[1:] | tonumber) >= $next then "\(.id) is not below next: \($next)"
  elif (.title | type) != "string" or (.title | length) == 0 then "\(.id): title is empty or not text"
  elif (.why | text_or_null | not) then "\(.id): why is not text"
  elif (.acceptance | type) != "array" then "\(.id): acceptance is not a list"
  elif any(.acceptance[]; type != "object" or (.id | type) != "string" or (.text | type) != "string" or (.evidence | text_or_null | not))
    then "\(.id): an acceptance criterion is not {id, text, evidence}"
  elif ([.acceptance[].id] | length) != ([.acceptance[].id] | unique | length) then "\(.id): two criteria share an id"
  elif ((.status | type) != "string") or ((.status as $s | $statuses | index($s)) == null) then "\(.id): status \(.status | tojson) is not one of \($statuses | join(" "))"
  elif .rank != null and (.rank | whole(1) | not) then "\(.id): rank is not a whole number from 1"
  elif .ready != null and ((.ready | type) != "object" or (.ready.by | type) != "string" or (.ready.at | type) != "string") then "\(.id): ready is not {by, at}"
  elif (.assignee | text_or_null | not) or (.builder | text_or_null | not) then "\(.id): assignee or builder is not text"
  elif (.prs | type) != "array" or any(.prs[]; type != "object" or (.repo | type) != "string" or (.number | whole(1) | not) or (.url | text_or_null | not))
    then "\(.id): prs is not a list of {repo, number, url}"
  elif .verdict != null and ((.verdict | type) != "object" or ((.verdict.result as $r | ["accepted", "rejected"] | index($r)) == null) or (.verdict.heads | type) != "object")
    then "\(.id): verdict is not {result: accepted|rejected, by, at, heads, note}"
  elif (.rev | whole(1) | not) then "\(.id): rev is not a whole number from 1"
  elif (.created_at | type) != "string" or (.updated_at | type) != "string" then "\(.id): created_at or updated_at is missing"
  else empty end;
def problem($p; $statuses):
  if type != "object" then "the top level is not a mapping"
  elif .product != $p then "product: is \(.product | tojson), not \($p | tojson)"
  elif (.next | whole(1) | not) then "next: is not a whole number from 1"
  elif (.items | type) != "array" then "items: is not a list"
  else .next as $next
    | (first(.items[] | item_problem($next; $statuses))
       // ([.items[].id] | group_by(.) | map(select(length > 1))[0][0] // null | if . != null then "the id \(.) appears twice" else empty end)
       // ([.items[].rank | select(. != null)] | if length != (unique | length) then "two items share a rank" else empty end)
       // "")
  end;'

# A document file as compact JSON. A missing file is an empty backlog of
# <product>; anything that is not exactly one backlog document is refused
# (status 4) with what is wrong with it. The working file and the archive are
# both read this way.
_backlog_doc_read() { # <file> <product>
  local f="$1" p="$2" doc why
  if [ ! -e "$f" ] && [ ! -L "$f" ]; then
    jq -nc --arg p "$p" '{product: $p, next: 1, items: []}'; return 0
  fi
  [ -f "$f" ] && [ -r "$f" ] || { printf 'file backend: %s is not a readable file - nothing read or written\n' "$f" >&2; return 4; }
  doc="$(yq -c . "$f" 2>/dev/null | jq -sc 'if length == 1 then .[0] else error("documents") end' 2>/dev/null)" || {
    printf 'file backend: %s is not one YAML document - nothing read or written; fix it by hand or move it aside (cel backlog never overwrites it)\n' "$f" >&2
    return 4
  }
  why="$(_backlog_doc_problem "$p" "$doc")"
  [ -z "$why" ] || {
    printf 'file backend: %s is not a backlog (%s) - nothing read or written; fix it by hand or move it aside (cel backlog never overwrites it)\n' "$f" "$why" >&2
    return 4
  }
  printf '%s' "$doc"
}
_backlog_file_load() { _backlog_doc_read "$(_backlog_file_path "$1" "$2")" "$2"; }
_backlog_archive_load() { _backlog_doc_read "$(_backlog_archive_path "$1" "$2")" "$2"; }

# The first problem with a document, or "" when there is none. Shared by every
# read and every check of a document a write would leave.
_backlog_doc_problem() { # <product> <doc> -> the problem
  jq -r --arg p "$1" --arg st "$BACKLOG_STATUSES" "$_BACKLOG_JQ_CHECK"' problem($p; $st | split(" "))' <<<"$2" 2>/dev/null \
    || printf 'it could not be checked'
}

# Runs <fn> <args...> under the product's backlog.lock, in a subshell: its
# stdout is the answer, and an exit inside it ends only the subshell.
_backlog_locked() { # <wsdir> <product> <fn> [args...]
  local dir fn
  dir="$(_backlog_dir "$1" "$2")"; fn="$3"; shift 3
  mkdir -p "$dir" || { printf 'file backend: cannot make %s - nothing recorded\n' "$dir" >&2; return 1; }
  (
    flock -w "${CEL_BACKLOG_LOCK_WAIT:-30}" 9 \
      || { printf 'file backend: %s/backlog.lock is held by another writer - nothing recorded; run it again\n' "$dir" >&2; exit 1; }
    "$fn" "$@"
  ) 9>"$dir/backlog.lock"
}

# One document, replaced whole: a temporary file beside it, then a rename. The
# header names which document it is (backlog or archive).
_backlog_doc_put() { # <file> <product> <what> <json-doc> -> status 1 when not written
  local f="$1" p="$2" what="$3" tmp
  tmp="$(mktemp "$f.tmp.XXXXXX")" || return 1
  if { printf '# %s %s - written by cel backlog only (cel backlog help).\n# A hand edit that breaks it is refused, never overwritten.\n' "$p" "$what"
       jq '.' <<<"$4" | yq -y .; } > "$tmp" && [ -s "$tmp" ]; then
    mv -f -- "$tmp" "$f" || { rm -f -- "$tmp"; return 1; }
  else
    rm -f -- "$tmp"; printf 'file backend: could not write %s - nothing recorded\n' "$f" >&2; return 1
  fi
}

_BACKLOG_JQ_CANON='def canon: . + {url: null};'
# The archive's next id is a floor for every write: no id a write allocates is
# one the archive already holds, even when the working file's counter was lost.
_BACKLOG_JQ_FLOOR='.next |= ([., $floor] | max) |'
# Ranks run 1..k without gaps over the items that have one; landed and
# dropped items have none.
_BACKLOG_JQ_RANK='
def order: sort_by(.rank, (.id[1:] | tonumber)) | map(.id);
def place($id; $n):
  ([.items[] | select(.rank != null and .id != $id)] | order) as $others
  | (if $n == null or $n > ($others | length) + 1 then ($others | length) + 1 else $n end) as $pos
  | ($others[:$pos - 1] + [$id] + $others[$pos - 1:]) as $o
  | .items |= map(.id as $i | ($o | index($i)) as $x | if $x == null then . else .rank = $x + 1 end);
def unrank($id):
  .items |= map(if .id == $id then .rank = null else . end)
  | ([.items[] | select(.rank != null)] | order) as $o
  | .items |= map(.id as $i | ($o | index($i)) as $x | if $x == null then . else .rank = $x + 1 end);'

_backlog_file_caps() { printf '{"version":1,"cas":"native","rank":"native","links":"stored","acceptance":"structured"}\n'; }

_backlog_file_list() { # <wsdir> <product> <request>
  local doc
  doc="$(_backlog_file_load "$1" "$2")" || return
  jq -c --argjson r "$3" "$_BACKLOG_JQ_CANON"'
    [.items[] | select(($r.status // null) == null or (.status as $s | $r.status | index($s)) != null)]
    | sort_by((.rank == null), .rank, (.id[1:] | tonumber))
    | (if ($r.limit // null) != null then .[:$r.limit] else . end)
    | map(canon)' <<<"$doc"
}

_backlog_file_get() { # <wsdir> <product> <request>
  local doc out
  doc="$(_backlog_file_load "$1" "$2")" || return
  out="$(jq -c --argjson r "$3" "$_BACKLOG_JQ_CANON"'first(.items[] | select(.id == $r.id) | canon) // empty' <<<"$doc")" || return 1
  [ -n "$out" ] || { printf 'file backend: no item %s\n' "$(jq -r '.id' <<<"$3")" >&2; return 2; }
  printf '%s\n' "$out"
}

# One write: under the lock, read the file afresh, apply <jq-program> to it
# (it answers {doc, item} or {error: notfound|conflict|refused, why}), check
# the document it leaves, replace the file whole and append the audit line.
_backlog_file_write() { # <wsdir> <product> <op> <request> <jq-program>
  _backlog_locked "$1" "$2" _backlog_file_write_now "$1" "$2" "$3" "$4" "$5"
}
_backlog_file_write_now() { # <wsdir> <product> <op> <request> <jq-program>
  local wsdir="$1" p="$2" op="$3" req="$4" prog="$5" dir doc arc floor res err why item
  dir="$(_backlog_dir "$wsdir" "$p")"
  doc="$(_backlog_file_load "$wsdir" "$p")" || exit
  arc="$(_backlog_archive_load "$wsdir" "$p")" || exit
  floor="$(jq -r .next <<<"$arc")"
  res="$(jq -c --argjson req "$req" --arg now "$(_backlog_now)" --argjson floor "$floor" \
    "$_BACKLOG_JQ_RANK$_BACKLOG_JQ_CANON$_BACKLOG_JQ_FLOOR$prog" <<<"$doc")" \
    || { printf 'file backend: the %s could not be applied - nothing recorded\n' "$op" >&2; exit 1; }
  err="$(jq -r '.error // ""' <<<"$res")"
  case "$err" in
    notfound) printf 'file backend: no item %s\n' "$(jq -r '.id' <<<"$req")" >&2; exit 2 ;;
    conflict) printf 'file backend: %s\n' "$(jq -r '.why' <<<"$res")" >&2; exit 3 ;;
    refused) printf 'file backend: %s\n' "$(jq -r '.why' <<<"$res")" >&2; exit 4 ;;
    "") ;;
    *) printf 'file backend: %s\n' "$err" >&2; exit 1 ;;
  esac
  why="$(_backlog_doc_problem "$p" "$(jq -c '.doc' <<<"$res")")"
  [ -z "$why" ] || { printf 'file backend: the %s would leave something that is not a backlog (%s) - nothing recorded\n' "$op" "$why" >&2; exit 4; }
  _backlog_doc_put "$(_backlog_file_path "$wsdir" "$p")" "$p" backlog "$(jq -c '.doc' <<<"$res")" || exit 1
  item="$(jq -c '.item + {url: null}' <<<"$res")"
  jq -nc --arg at "$(_backlog_now)" --arg op "$op" --argjson req "$req" --argjson item "$item" \
    '{at: $at, op: $op, id: $item.id, rev: $item.rev, by: ($req.by // null), note: ($req.note // null),
      set: (if $op == "update" then ($req.set | keys) elif $op == "link" then {pr: $req.pr} else null end)}' \
    >> "$dir/backlog.log.jsonl" 2>/dev/null || true
  printf '%s\n' "$item"
}

_backlog_file_create() { # <wsdir> <product> <request>
  _backlog_file_write "$1" "$2" create "$3" '
    ($req.item // {}) as $it | "b\(.next)" as $id
    | if ($it.title | type) != "string" or ($it.title | length) == 0 then {error: "refused", why: "an item needs a title"}
      else .next += 1
        | .items += [{id: $id, title: $it.title, why: ($it.why // null), acceptance: ($it.acceptance // []),
                      rank: null, status: ($it.status // "proposed"), ready: null, assignee: null, builder: null,
                      prs: [], verdict: null, rev: 1, created_at: $now, updated_at: $now}]
        | place($id; $it.rank // null)
        | {doc: ., item: (.items[] | select(.id == $id))} end'
}

_backlog_file_update() { # <wsdir> <product> <request>
  _backlog_file_write "$1" "$2" update "$3" '
    ["title", "why", "acceptance", "rank", "status", "ready", "assignee", "builder", "prs", "verdict"] as $settable
    | ($req.set // {}) as $s
    | (.items | map(.id) | index($req.id)) as $ix
    | if $ix == null then {error: "notfound"}
      elif ($req.rev | type) != "number" then {error: "refused", why: "an update must send the rev it read"}
      elif .items[$ix].rev != $req.rev then {error: "conflict", why: "\($req.id) changed since it was read (rev \($req.rev), now \(.items[$ix].rev))"}
      elif ($s | type) != "object" or ($s | keys - $settable | length) > 0 then {error: "refused", why: "an update sets only \($settable | join(", "))"}
      else .items[$ix] |= (. + ($s | del(.rank)) | .rev += 1 | .updated_at = $now)
        | if (.items[$ix].status == "landed" or .items[$ix].status == "dropped") then unrank($req.id)
          elif ($s | has("rank")) then place($req.id; $s.rank)
          elif .items[$ix].rank == null then place($req.id; null)
          else . end
        | {doc: ., item: .items[$ix]} end'
}

_backlog_file_link() { # <wsdir> <product> <request>
  _backlog_file_write "$1" "$2" link "$3" '
    (.items | map(.id) | index($req.id)) as $ix
    | if $ix == null then {error: "notfound"}
      elif ($req.pr | type) != "object" or ($req.pr.repo | type) != "string" or ($req.pr.number | type) != "number"
        then {error: "refused", why: "a link is {repo, number, url}"}
      else ($req.pr | {repo, number, url: (.url // null)}) as $pr
        | .items[$ix] |= (if any(.prs[]; .repo == $pr.repo and .number == $pr.number) then .
                          else .prs += [$pr] | .rev += 1 | .updated_at = $now end)
        | {doc: ., item: .items[$ix]} end'
}

# THE ARCHIVE. A done item (accepted or dropped) last changed at or before the
# cutoff moves to backlog.archive.yaml. The archive is written first and the
# working file second, each by a rename, under the lock: a crash between them
# leaves the item in both files, never in neither. The next archive settles it -
# the working copy is the record, and an archive copy newer than it is refused
# for a hand fix. A dry run writes nothing.
_backlog_file_archive() { # <wsdir> <product> <request> -> {dry_run, items}
  _backlog_locked "$1" "$2" _backlog_file_archive_now "$1" "$2" "$3"
}
# A step of an archive or restore move that failed or answered nothing stops
# it, before either file is written.
_bl_arc_step() { # <what it could not do> <its answer>
  [ -n "$2" ] || { printf 'file backend: the archive move could not %s - nothing recorded\n' "$1" >&2; exit 4; }
}
# A whole document never goes to jq as an argument: one argument is capped at
# 128 KiB (MAX_ARG_STRLEN), which a real backlog passes. It goes by a file
# (`--slurpfile`, read as `$x[0]`).
_backlog_file_archive_now() { # <wsdir> <product> <request>
  local wsdir="$1" p="$2" req="$3" f af doc arc dupes moving ids new_arc new_doc why cut by next
  f="$(_backlog_file_path "$wsdir" "$p")"; af="$(_backlog_archive_path "$wsdir" "$p")"
  doc="$(_backlog_file_load "$wsdir" "$p")" || exit
  arc="$(_backlog_archive_load "$wsdir" "$p")" || exit
  cut="$(jq -r .cutoff <<<"$req")"; by="$(jq -r '.by // ""' <<<"$req")"
  dupes="$(jq -c --slurpfile d <(printf '%s' "$doc") '[.items[] as $a | $d[0].items[] | select(.id == $a.id) | {id: $a.id, working: .rev, archive: $a.rev}]' <<<"$arc")" || dupes=""
  _bl_arc_step "compare the two files" "$dupes"
  if jq -e 'any(.[]; .archive > .working)' <<<"$dupes" >/dev/null; then
    printf 'file backend: %s is in both files and its archive copy is newer - fix it by hand; nothing recorded\n' \
      "$(jq -r '[.[] | select(.archive > .working)][0].id' <<<"$dupes")" >&2
    exit 4
  fi
  arc="$(jq -c --slurpfile d <(printf '%s' "$dupes") '.items |= map(select(.id as $i | ($d[0] | map(.id) | index($i)) == null))' <<<"$arc")" || arc=""
  _bl_arc_step "read the archive" "$arc"
  moving="$(jq -c --arg cut "$cut" '[.items[] | select((.status == "accepted" or .status == "dropped") and .updated_at <= $cut)] | sort_by(.id[1:] | tonumber)' <<<"$doc")" || moving=""
  _bl_arc_step "choose the done items" "$moving"
  if [ "$(jq -r .dry_run <<<"$req")" = true ]; then
    jq -c '{dry_run: true, items: map(. + {url: null})}' <<<"$moving"; exit 0
  fi
  if [ "$(jq length <<<"$moving")" = 0 ] && [ "$(jq length <<<"$dupes")" = 0 ]; then
    jq -nc '{dry_run: false, items: []}'; exit 0
  fi
  new_arc="$arc"; new_doc="$doc"
  if [ "$(jq length <<<"$moving")" != 0 ]; then
    ids="$(jq -c '[.[].id]' <<<"$moving")" || ids=""
    _bl_arc_step "name the done items" "$ids"
    next="$(jq .next <<<"$doc")" || next=""
    _bl_arc_step "read the next id" "$next"
    new_arc="$(jq -c --slurpfile m <(printf '%s' "$moving") --argjson n "$next" \
      '.items += ($m[0] | map(.rank = null)) | .items |= sort_by(.id[1:] | tonumber) | .next = ([.next, $n] | max)' <<<"$arc")" || new_arc=""
    _bl_arc_step "build the archive" "$new_arc"
    new_doc="$(jq -c --argjson ids "$ids" "$_BACKLOG_JQ_RANK"' reduce $ids[] as $id (.; unrank($id))
      | .items |= map(select(.id as $i | ($ids | index($i)) == null))' <<<"$doc")" || new_doc=""
    _bl_arc_step "build the working file" "$new_doc"
  fi
  why="$(_backlog_doc_problem "$p" "$new_arc")"
  [ -z "$why" ] || { printf 'file backend: the archive would leave something that is not a backlog (%s) - nothing recorded\n' "$why" >&2; exit 4; }
  why="$(_backlog_doc_problem "$p" "$new_doc")"
  [ -z "$why" ] || { printf 'file backend: the working file would be left something that is not a backlog (%s) - nothing recorded\n' "$why" >&2; exit 4; }
  _backlog_doc_put "$af" "$p" archive "$new_arc" || exit 1
  _backlog_doc_put "$f" "$p" backlog "$new_doc" || exit 1
  jq -c --arg at "$(_backlog_now)" --arg by "$by" --arg cut "$cut" \
    '.[] | {at: $at, op: "archive", id: .id, rev: .rev, by: $by, note: ("archived: done, last changed at or before " + $cut), set: null}' \
    <<<"$moving" >> "$(_backlog_dir "$wsdir" "$p")/backlog.log.jsonl" 2>/dev/null || true
  jq -c '{dry_run: false, items: map(. + {url: null})}' <<<"$moving"
}

# RESTORE: an archived item comes back to the working file, open - ready if its
# criteria were signed off, else proposed - unbuilt, ranked last, with its
# verdict, links and history kept. Its rev goes up.
_backlog_file_restore() { # <wsdir> <product> <request> -> the item
  _backlog_locked "$1" "$2" _backlog_file_restore_now "$1" "$2" "$3"
}
_backlog_file_restore_now() { # <wsdir> <product> <request>
  local wsdir="$1" p="$2" req="$3" f af doc arc id by item restored new_doc new_arc why
  f="$(_backlog_file_path "$wsdir" "$p")"; af="$(_backlog_archive_path "$wsdir" "$p")"
  doc="$(_backlog_file_load "$wsdir" "$p")" || exit
  arc="$(_backlog_archive_load "$wsdir" "$p")" || exit
  id="$(jq -r .id <<<"$req")"; by="$(jq -r '.by // ""' <<<"$req")"
  jq -e --arg id "$id" 'any(.items[]; .id == $id)' <<<"$doc" >/dev/null && exit 2
  item="$(jq -c --arg id "$id" 'first(.items[] | select(.id == $id)) // empty' <<<"$arc")"
  [ -n "$item" ] || exit 2
  restored="$(jq -c --arg now "$(_backlog_now)" '.rev += 1 | .updated_at = $now | .rank = null | .builder = null
    | .status = (if .ready != null then "ready" else "proposed" end)' <<<"$item")" || restored=""
  _bl_arc_step "reopen the item" "$restored"
  new_doc="$(jq -c --argjson it "$restored" "$_BACKLOG_JQ_RANK"' .items += [$it] | place($it.id; null)' <<<"$doc")" || new_doc=""
  _bl_arc_step "build the working file" "$new_doc"
  new_arc="$(jq -c --arg id "$id" '.items |= map(select(.id != $id))' <<<"$arc")" || new_arc=""
  _bl_arc_step "build the archive" "$new_arc"
  why="$(_backlog_doc_problem "$p" "$new_doc")"
  [ -z "$why" ] || { printf 'file backend: the restore would leave something that is not a backlog (%s) - nothing recorded\n' "$why" >&2; exit 4; }
  why="$(_backlog_doc_problem "$p" "$new_arc")"
  [ -z "$why" ] || { printf 'file backend: the archive would be left something that is not a backlog (%s) - nothing recorded\n' "$why" >&2; exit 4; }
  _backlog_doc_put "$f" "$p" backlog "$new_doc" || exit 1
  _backlog_doc_put "$af" "$p" archive "$new_arc" || exit 1
  jq -nc --arg at "$(_backlog_now)" --arg by "$by" --argjson it "$restored" \
    '{at: $at, op: "restore", id: $it.id, rev: $it.rev, by: $by, note: "restored: work on it reopens", set: null}' \
    >> "$(_backlog_dir "$wsdir" "$p")/backlog.log.jsonl" 2>/dev/null || true
  jq -c --arg id "$id" 'first(.items[] | select(.id == $id)) | . + {url: null}' <<<"$new_doc"
}

# THE ARCHIVED ITEMS, those the working file does not also hold: by id when one
# is named. Read only.
_backlog_file_archived() { # <wsdir> <product> <request> -> [item]
  local doc arc
  doc="$(_backlog_file_load "$1" "$2")" || return
  arc="$(_backlog_archive_load "$1" "$2")" || return
  jq -c --argjson r "$3" --slurpfile d <(printf '%s' "$doc") "$_BACKLOG_JQ_CANON"'
    [.items[] | select(.id as $i | ([$d[0].items[].id] | index($i)) == null)
      | select(($r.id // null) == null or .id == $r.id) | canon]
    | sort_by(.id[1:] | tonumber)' <<<"$arc"
}

# --- the cache ---------------------------------------------------------------

_backlog_cache_put() { # <wsdir> <product> <backend> <items-json>
  local f tmp
  f="$(_backlog_cache_file "$1" "$2")"
  [ -e "$f" ] || [ "$(jq -c . <<<"$4")" != "[]" ] || return 0
  mkdir -p "${f%/*}" 2>/dev/null || return 0
  tmp="$(mktemp "$f.tmp.XXXXXX" 2>/dev/null)" || return 0
  # The items on stdin, never as an argument (128 KiB cap, MAX_ARG_STRLEN).
  if printf '%s' "$4" | jq -c --arg b "$3" --arg at "$(_backlog_now)" '{backend: $b, at: $at, items: .}' > "$tmp" 2>/dev/null; then
    mv -f -- "$tmp" "$f" 2>/dev/null || rm -f -- "$tmp"
  else
    rm -f -- "$tmp"
  fi
}

_backlog_age() { # <iso-utc> -> "12m", "3h", "2d"
  local then now s
  then="$(date -u -d "$1" +%s 2>/dev/null)" || { printf 'an unknown time'; return 0; }
  now="$(date -u +%s)"; s=$((now - then)); [ "$s" -ge 0 ] || s=0
  if [ "$s" -lt 120 ]; then printf '%ss' "$s"
  elif [ "$s" -lt 7200 ]; then printf '%sm' "$((s / 60))"
  elif [ "$s" -lt 172800 ]; then printf '%sh' "$((s / 3600))"
  else printf '%sd' "$((s / 86400))"; fi
}

# THE ITEMS A READ SHOWS: the backend's answer (and the cache refreshed), or,
# when the backend cannot answer, the cache with its age said on stderr. A
# backend this cel does not have is refused outright - that is configuration,
# not an outage.
# THE NAMING LINE of a list --all that cannot read one product's file or backend (b237): plain text, on stderr, the product and the
# file that cannot be read - or the backend, where it keeps no file. A partial answer is status 1 (cel decide list's convention).
_backlog_unread_say() { # <backlog|archive> <product> <file-or-"the X backend">
  printf "cel backlog list: %s's %s (%s) cannot be read\n" "$2" "$1" "$3" >&2
}

_backlog_items() { # <wsdir> <product> <verb> -> items JSON; status 3 when `list --all` shows the cache of a product it cannot read
  local b out cached at where
  b="$(backlog_backend "$1" "$2")" || { [ "$3" != list ] || [ "${BL_ALL:-0}" != 1 ] || _backlog_unread_say backlog "$2" "its backlog backend in workspace.yaml"; return 1; }
  if out="$(backlog_op list "$1" "$2" '{}')"; then
    _backlog_cache_put "$1" "$2" "$b" "$out"
    printf '%s\n' "$out"; return 0
  fi
  # the naming line of a list --all (BL_ALL): only the list verb reads so, and the status says the answer is partial
  where="the $b backend"; [ "$b" != file ] || where="$(_backlog_file_path "$1" "$2")"
  cached="$(jq -c 'select(type == "object" and (.items | type) == "array")' "$(_backlog_cache_file "$1" "$2")" 2>/dev/null)" || cached=""
  if [ -z "$cached" ]; then
    printf "cel backlog %s: the %s backend did not answer for %s and there is no cache - nothing to show\n" "$3" "$b" "$2" >&2
    [ "$3" != list ] || [ "${BL_ALL:-0}" != 1 ] || _backlog_unread_say backlog "$2" "$where"
    return 1
  fi
  at="$(jq -r '.at // ""' <<<"$cached")"
  printf "cel backlog %s: the %s backend did not answer for %s - showing the cache from %s ago (%s)\n" "$3" "$b" "$2" "$(_backlog_age "$at")" "$at" >&2
  jq -c '.items' <<<"$cached"
  if [ "$3" = list ] && [ "${BL_ALL:-0}" = 1 ]; then _backlog_unread_say backlog "$2" "$where"; return 3; fi
}

_backlog_refresh_cache() { # <wsdir> <product> - after a write; best-effort
  local b out
  b="$(backlog_backend "$1" "$2" 2>/dev/null)" || return 0
  out="$(backlog_op list "$1" "$2" '{}' 2>/dev/null)" || return 0
  _backlog_cache_put "$1" "$2" "$b" "$out"
}

# --- where, and who is asking ------------------------------------------------

# The workspace: --workspace, else the one this cwd stands in, else the
# launch's CEL_WORKSPACE / CEL_INBOX_WS. Called inside $(...): each refusal is said on
# stderr (registry_require's own, or the line below), and the caller checks the status.
# <who> names the command in that line (talk reply passes its own).
_backlog_wsdir() { # <workspace-or-empty> [who]
  local d name="$1" who="${2:-cel backlog}"
  if [ -z "$name" ]; then
    if d="$(ws_current)"; then printf '%s' "$d"; return 0; fi
    if [ -n "${CEL_WORKSPACE:-}" ] && [ -f "$CEL_WORKSPACE/workspace.yaml" ]; then printf '%s' "$CEL_WORKSPACE"; return 0; fi
    name="${CEL_INBOX_WS:-}"
    [ -n "$name" ] || { printf '%s: not inside a workspace (cd into one, or pass --workspace <name>)\n' "$who" >&2; return 1; }
  fi
  d="$(registry_require "$name")" || return 1
  printf '%s' "$d"
}

# The product an agent was launched for: CEL_PRODUCT (lanes carry it), else
# its <p>-orch or <p>-lead mailbox. Nothing for a person's shell.
_backlog_agent_product() {
  [ -z "${CEL_PRODUCT:-}" ] || { printf '%s' "$CEL_PRODUCT"; return 0; }
  case "${CEL_INBOX_ME:-}" in
    *-orch) printf '%s' "${CEL_INBOX_ME%-orch}" ;;
    *-lead) printf '%s' "${CEL_INBOX_ME%-lead}" ;;
  esac
}

# The product: --product, else the agent's own, else the workspace's only
# one. It must be one of the workspace's products.
_backlog_product() { # <wsdir> <given>
  local p="$2" names
  names="$(ws_product_names "$1")"
  [ -n "$p" ] || p="$(_backlog_agent_product)"
  if [ -z "$p" ]; then
    [ "$(grep -c . <<<"$names")" = 1 ] || {
      printf 'cel backlog: name the product with --product <p> (this workspace has: %s)\n' "$(tr '\n' ' ' <<<"$names" | sed 's/ $//')" >&2
      return 1
    }
    p="$names"
  fi
  grep -qxF -- "$p" <<<"$names" || {
    printf "cel backlog: '%s' is not a product of workspace '%s' (it has: %s)\n" "$p" "$(ws_name "$1")" "$(tr '\n' ' ' <<<"$names" | sed 's/ $//')" >&2
    return 1
  }
  printf '%s' "$p"
}

# An agent role refuses here with its own words; core gets the spec's.
_backlog_refuse_role() { # <product> <verb> <who-may> <role>
  [ "$4" != core ] || _backlog_fail "cel backlog: core does not edit a product's backlog - ask $1-lead (or the owner)"
  _backlog_fail "cel backlog $2: only $3 does this - this process is CEL_ROLE=$4"
}

# An agent's write must be the agent its launch made it, for this product in
# this workspace. A process whose launch carries a role it no longer says
# (env -u CEL_ROLE) is refused here: the launch check below passes a process
# with no identity, so the role it shed is checked first.
_backlog_agent_checks() { # <wsdir> <product> <verb> <who-may> <launch role>
  [ "${CEL_ROLE:-}" = "$5" ] \
    || _backlog_fail "cel backlog $3: this process says CEL_ROLE=${CEL_ROLE:-<unset>} but its launch says CEL_ROLE=$5 - an agent acts as the one it was launched as; nothing recorded"
  cel_launch_identity "cel backlog $3"
  local mine; mine="$(_backlog_agent_product)"
  [ "$mine" = "$2" ] \
    || _backlog_fail "cel backlog $3: only $4 does this - this agent belongs to product '${mine:-unknown}', not '$2'"
  [ -z "${CEL_INBOX_WS:-}" ] || [ "$CEL_INBOX_WS" = "$(ws_name "$1")" ] \
    || _backlog_fail "cel backlog $3: this agent belongs to workspace '$CEL_INBOX_WS', not '$(ws_name "$1")'"
}

# THE LEAD SEAT. Sets _BL_BY to the name its writes record, or refuses.
_backlog_seat() { # <wsdir> <product> <verb>
  local wsdir="$1" p="$2" verb="$3" role me who="$2's lead seat ($2-lead, or a person holding product-lead for $2, or an owner)"
  role="$(cel_agent_role)"
  case "$role" in
    lead)
      _backlog_agent_checks "$wsdir" "$p" "$verb" "$who" "$role"
      [ -z "${CEL_INBOX_ME:-}" ] || [ "$(cel_alias_norm "$CEL_INBOX_ME")" = "$p-lead" ] \
        || _backlog_fail "cel backlog $verb: only $who does this - this agent's mailbox is $CEL_INBOX_ME, not $p-lead"
      _BL_BY="$p-lead"; return 0 ;;
    "") ;;
    *) _backlog_refuse_role "$p" "$verb" "$who" "$role" ;;
  esac
  # A person's own shell. A process that still carries an agent's identity
  # but no role is an agent that shed it (env -u CEL_ROLE, detached from its
  # launch by setsid), not a person - nothing vouches for it. One that shed
  # everything cannot be told apart here; the guard refuses these verbs to
  # every agent but a lead, whatever wraps them (lib/guard.sh
  # _guard_backlog_verb), and no agent may write workspace.local.yaml.
  local v
  for v in CEL_PRODUCT CEL_INBOX_ME CEL_TEAM CEL_TEAM_ROLE CEL_TEAM_MEMBER; do
    [ -z "${!v:-}" ] || _backlog_fail "cel backlog $verb: this process carries $v=${!v} but no agent role - an agent acts as the one it was launched as, never as a person; nothing recorded"
  done
  if [ "$(ws_people_json "$wsdir")" = "[]" ]; then _BL_BY=owner; return 0; fi
  me="$(ws_me "$wsdir")"
  [ -n "$me" ] || _backlog_fail "cel backlog $verb: a process with no agent role is not the owner when people: is declared and this login has no me: (workspace.local.yaml) - nothing recorded"
  if ws_person_holds "$wsdir" "$me" "$p" product-lead; then _BL_BY="$me"; return 0; fi
  if ws_person_holds "$wsdir" "$me" "$p" owner; then _BL_BY="$me (owner)"; return 0; fi
  _backlog_fail "cel backlog $verb: only $who does this - $me holds neither product-lead for $p nor owner"
}

# THE BUILDER: the product's own solo agent, <p>-orch or a lane. Sets _BL_BY
# to its mailbox, or refuses. A person's shell is refused: the owner asks the
# builder.
_backlog_builder() { # <wsdir> <product> <verb>
  local wsdir="$1" p="$2" verb="$3" role who="$2's builder ($2-orch or one of its lanes)"
  role="$(cel_agent_role)"
  case "$role" in
    solo|orchestrator) ;;
    "") _backlog_fail "cel backlog $verb: only $who does this, and this process carries no agent role - ask the builder: cel inbox send $p-orch \"...\"" ;;
    *) _backlog_refuse_role "$p" "$verb" "$who" "$role" ;;
  esac
  _backlog_agent_checks "$wsdir" "$p" "$verb" "$who" "$role"
  if [ -n "${CEL_INBOX_ME:-}" ]; then _BL_BY="$(cel_alias_norm "$CEL_INBOX_ME")"; else _BL_BY="$p-orch"; fi
}

# --- verb helpers ------------------------------------------------------------

_backlog_id_ok() { [[ "$1" =~ ^b[1-9][0-9]*$ ]] || _backlog_fail "cel backlog: '$1' is not an item id (b<n>, as cel backlog list shows)"; }

_backlog_get() { # <wsdir> <product> <verb> <id> -> the item
  local out rc=0
  out="$(backlog_op get "$1" "$2" "$(jq -nc --arg id "$4" '{id: $id}')")" || rc=$?
  case "$rc" in
    0) printf '%s' "$out" ;;
    2) [ -z "$(_backlog_archived_item "$1" "$2" "$4")" ] \
         || _backlog_fail "cel backlog $3: $4 is archived - cel backlog restore $4 brings it back; nothing recorded"
       _backlog_fail "cel backlog $3: no item $4 in $2's backlog (cel backlog list --product $2)" ;;
    *) _backlog_fail "cel backlog $3: $2's backlog could not be read - nothing recorded" ;;
  esac
}

# An archived item by id, as JSON with archived: true, or nothing when there is
# none (a backend with no archive has none).
_backlog_archived_item() { # <wsdir> <product> <id> -> the item, or nothing
  local out rc=0
  out="$(backlog_op archived "$1" "$2" "$(jq -nc --arg id "$3" '{id: $id}')")" || rc=$?
  case "$rc" in
    0) ;;
    5) return 0 ;;
    *) _backlog_fail "cel backlog: $2's archive could not be read" ;;
  esac
  jq -c 'first(.[] | . + {archived: true}) // empty' <<<"$out"
}

# Every archived item of a product: [] for a backend with no archive.
_backlog_archive_items() { # <wsdir> <product> -> [item]
  local out rc=0
  out="$(backlog_op archived "$1" "$2" '{}')" || rc=$?
  case "$rc" in
    0) printf '%s' "$out" ;;
    5) printf '[]' ;;
    *) _backlog_fail "cel backlog: $2's archive could not be read" ;;
  esac
}

# A backend write's outcome, in the verb's words.
_backlog_write_failed() { # <rc> <verb> <product> <id>
  local b; b="$(backlog_backend "$BL_WS" "$3" 2>/dev/null)" || b=backend
  case "$1" in
    2) _backlog_fail "cel backlog $2: no item $4 in $3's backlog - nothing recorded" ;;
    3) _backlog_fail "cel backlog $2: $4 changed while this one wrote - nothing recorded; run it again" ;;
    4) _backlog_fail "cel backlog $2: the $b backend refused it (the reason is above) - nothing recorded" ;;
    *) _backlog_fail "cel backlog $2: $b unreachable - nothing recorded; run it again" ;;
  esac
}

# Update one item from the state this verb read: the backend refuses it if
# the item changed in between (its rev), so a check made on the read holds.
_backlog_set() { # <verb> <item> <set-json> [note] -> the updated item
  local out rc=0 req
  req="$(jq -nc --argjson item "$2" --argjson set "$3" --arg by "$_BL_BY" --arg note "${4:-}" \
    '{id: $item.id, rev: $item.rev, set: $set, by: $by, note: (if $note == "" then null else $note end)}')"
  out="$(backlog_op update "$BL_WS" "$BL_P" "$req")" || rc=$?
  [ "$rc" -eq 0 ] || _backlog_write_failed "$rc" "$1" "$BL_P" "$(jq -r .id <<<"$2")"
  _backlog_refresh_cache "$BL_WS" "$BL_P"
  printf '%s' "$out"
}

_backlog_status_in() { # <item> <verb> <allowed statuses...>
  local item="$1" verb="$2" st id; shift 2
  st="$(jq -r .status <<<"$item")" id="$(jq -r .id <<<"$item")"
  case " $* " in *" $st "*) return 0 ;; esac
  _backlog_fail "cel backlog $verb: $id is $st - $verb takes an item that is $(printf '%s' "$*" | sed 's/ / or /g'); nothing recorded"
}

# An acceptance file: a list of criteria, or {criteria: [...]} (a team's
# acceptance.yaml shape). Each is {id?, text, evidence?}; a missing id is
# numbered a1, a2... JSON or YAML.
_backlog_read_acceptance() { # <file> -> JSON list
  [ -f "$1" ] && [ -r "$1" ] || _backlog_fail "cel backlog: acceptance file '$1' is not a readable file - nothing recorded"
  local out
  out="$(yq -c '
    (if type == "object" then .criteria else . end) as $c
    | if ($c | type) != "array" then error("not a list of criteria")
      elif any($c[]; type != "object" or (.text | type) != "string" or (.text | length) == 0) then error("every criterion needs text")
      else [$c | to_entries[] | .value + {id: (.value.id // "a\(.key + 1)" | tostring), evidence: (.value.evidence // null)}
            | {id, text, evidence: (if .evidence == null then null else (.evidence | tostring) end)}] end' "$1" 2>/dev/null)" \
    || _backlog_fail "cel backlog: $1 is not a list of criteria (want: - {id: a1, text: \"...\", evidence: \"...\"}, or criteria: [...]) - nothing recorded"
  printf '%s' "$out"
}

_backlog_pr_ref() { # <repo>#<n> -> "<repo>\t<n>", refused unless the repo is the product's
  [[ "$1" =~ ^([A-Za-z0-9._-]+)#([1-9][0-9]*)$ ]] || _backlog_fail "cel backlog: --pr takes <repo>#<number>, not '$1'"
  ws_product_repos "$BL_WS" "$BL_P" | grep -qxF -- "${BASH_REMATCH[1]}" \
    || _backlog_fail "cel backlog: ${BASH_REMATCH[1]} is not one of $BL_P's repos ($(ws_product_repos "$BL_WS" "$BL_P" | tr '\n' ' ' | sed 's/ $//'))"
  printf '%s\t%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
}

# --- printing ----------------------------------------------------------------

_BACKLOG_JQ_FMT='
def pad($n): tostring | . + ([range(0; ([$n - length, 0] | max))] | map(" ") | join(""));
def prs: [.prs[] | "\(.repo)#\(.number)"] | join(" ");
def line: "  \(.id | pad(5))\((.rank // "-") | pad(4))\(.status | pad(10))\(.title)"
  + (if .assignee then "  (for \(.assignee))" else "" end)
  + (if .builder then "  [\(.builder)]" else "" end)
  + (if (.prs | length) > 0 then "  " + prs else "" end)
  + (if .archived then "  archived" else "" end);
def show:
  "\(.id)  \(.title)",
  "  status      \(.status)" + (if .rank then " (rank \(.rank))" else "" end),
  (if .archived then "  archived    yes - cel backlog restore \(.id) brings it back" else empty end),
  "  ready       " + (if .ready then "signed off by \(.ready.by) at \(.ready.at)" else "not signed off" end),
  "  assignee    \(.assignee // "-")",
  "  builder     \(.builder // "-")",
  "  prs         " + (if (.prs | length) > 0 then prs else "-" end),
  "  verdict     " + (if .verdict then "\(.verdict.result) by \(.verdict.by) at \(.verdict.at) ("
      + ([.verdict.heads | to_entries[] | "\(.key) @ \(.value[0:12])"] | join(", ")) + ")"
      + (if .verdict.note then ": \(.verdict.note)" else "" end) else "-" end),
  "  why",
  (if (.why // "") == "" then "    -" else (.why | rtrimstr("\n") | split("\n")[] | "    \(.)") end),
  "  acceptance",
  (if (.acceptance | length) == 0 then "    - (none yet)"
   else (.acceptance[] | "    \(.id)  \(.text)" + (if .evidence then "  (evidence: \(.evidence))" else "" end)) end);'

# A write's answer: the item as JSON with --json, else one line.
_backlog_said() { # <item> <text>
  if [ "$BL_JSON" = 1 ]; then printf '%s\n' "$1"; else printf '%s\n' "$2"; fi
}

# --- the verbs ---------------------------------------------------------------

_backlog_usage() {
  cat <<'EOS'
cel backlog - a product's backlog: what to build, why, its acceptance
criteria, its rank and its state, kept by the product's backend
(products[].backlog.backend; default: file, <ws>/.cel/products/<p>/backlog.yaml)

Read (anyone):
  cel backlog list [--status s[,s]] [--done] [--archived] [--all] [--json]
                                                       the open items in rank order; --done the
                                                       done items still in the working list,
                                                       --archived the archive (--all: every product)
  cel backlog show <id> [--json]                       one item, whole (an archived one too)
  cel backlog search <words>... [--all] [--json]       find items by id or words, the archive too
  cel backlog next [--json]                            the top-ranked ready item for this
                                                       builder (assigned to it or nobody)
  cel backlog sync [--all]                             read the backend now and refresh the cache
The lead seat (<p>-lead, a person holding product-lead, or an owner):
  cel backlog add --title T [--why T | --why-file f] [--acceptance-file f] [--rank n]
  cel backlog edit <id> [--title T] [--why T | --why-file f] [--acceptance-file f]
  cel backlog rank <id> <n>                            move it to rank n (1 = first)
  cel backlog assign <id> --to <alias|none>            say which builder (or lane) takes it
  cel backlog drop <id> --why T
  cel backlog ready <id>                               sign off its criteria: proposed -> ready
  cel backlog accept <id> --pr <repo>#<n> --head <sha> [--pr ... --head ...] [--evidence f]... [--note T]
  cel backlog reject <id> --pr <repo>#<n> --head <sha> --note T [--evidence f]...
                                                       judge a built item at its PRs' current
                                                       heads (accept names every linked PR)
  cel backlog archive [--older-than Nd] [--dry-run] [--json]
                                                       move the done items last changed before
                                                       the age (backlog.archive_after_days, 7)
                                                       to the archive; nothing is deleted
  cel backlog restore <id>                             bring an archived item back, open
The builder (<p>-orch or one of its lanes):
  cel backlog take <id>                                ready -> building, as this builder
  cel backlog link <id> --pr <repo>#<n>                the PR that builds it
  cel backlog built <id>                               building -> built (needs a linked PR)
  cel backlog release <id> --why T                     building -> ready, for another builder

Every verb takes [--product p] [--workspace w] (an agent's product is its
own) and --json. Statuses: proposed ready building built accepted rejected
landed dropped. A backlog file that is not a backlog is refused, never
overwritten; a backend that cannot answer a read shows the cache and its age;
a write is never queued.
EOS
}

cmd_backlog() {
  local verb="${1:-help}"
  [ $# -eq 0 ] || shift
  case "$verb" in
    list)    _backlog_verb list "$@" ;;
    show)    _backlog_verb show "$@" ;;
    search)  _backlog_verb search "$@" ;;
    next)    _backlog_verb next "$@" ;;
    sync)    _backlog_verb sync "$@" ;;
    add)     _backlog_verb add "$@" ;;
    edit)    _backlog_verb edit "$@" ;;
    rank)    _backlog_verb rank "$@" ;;
    assign)  _backlog_verb assign "$@" ;;
    drop)    _backlog_verb drop "$@" ;;
    ready)   _backlog_verb ready "$@" ;;
    take)    _backlog_verb take "$@" ;;
    link)    _backlog_verb link "$@" ;;
    built)   _backlog_verb built "$@" ;;
    release) _backlog_verb release "$@" ;;
    accept)  _backlog_verb accept "$@" ;;
    reject)  _backlog_verb reject "$@" ;;
    archive) _backlog_verb archive "$@" ;;
    restore) _backlog_verb restore "$@" ;;
    help|-h|--help) _backlog_usage ;;
    *) c_err "cel backlog: unknown verb '$verb' (cel backlog help)" >&2; return 2 ;;
  esac
}

# Parse every flag into BL_*, then run the verb in this shell (a refusal
# exits; tests run it in a subshell).
_backlog_verb() {
  local verb="$1"; shift
  BL_JSON=0 BL_ALL=0 BL_WSNAME="" BL_PRODUCT="" BL_STATUS="" BL_TITLE="" BL_WHY="" BL_WHY_SET=0 BL_WHY_FILE=""
  BL_ACC_FILE="" BL_RANK="" BL_TO="" BL_TO_SET=0 BL_NOTE=""
  BL_POS=(); BL_PRS=(); BL_HEADS=(); BL_EVIDENCE=()
  BL_OLDER="" BL_DRY=0 BL_DONE=0 BL_ARCHIVED=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) BL_JSON=1; shift ;;
      --all) BL_ALL=1; shift ;;
      --dry-run) BL_DRY=1; shift ;;
      --done) BL_DONE=1; shift ;;
      --archived) BL_ARCHIVED=1; shift ;;
      --workspace|--product|--status|--title|--why|--why-file|--acceptance-file|--rank|--to|--pr|--head|--evidence|--note|--older-than)
        [ $# -ge 2 ] || _backlog_fail "cel backlog $verb: $1 needs a value"
        case "$1" in
          --workspace) BL_WSNAME="$2" ;;
          --product) BL_PRODUCT="$2" ;;
          --status) BL_STATUS="$2" ;;
          --title) BL_TITLE="$2" ;;
          --why) BL_WHY="$2"; BL_WHY_SET=1 ;;
          --why-file) BL_WHY_FILE="$2" ;;
          --acceptance-file) BL_ACC_FILE="$2" ;;
          --rank) BL_RANK="$2" ;;
          --to) BL_TO="$2"; BL_TO_SET=1 ;;
          --pr) BL_PRS+=("$2") ;;
          --head) BL_HEADS+=("$2") ;;
          --evidence) BL_EVIDENCE+=("$2") ;;
          --note) BL_NOTE="$2" ;;
          --older-than) BL_OLDER="$2" ;;
        esac
        shift 2 ;;
      -h|--help) _backlog_usage; return 0 ;;
      -*) _backlog_fail "cel backlog $verb: unknown option '$1' (cel backlog help)" ;;
      *) BL_POS+=("$1"); shift ;;
    esac
  done
  BL_WS="$(_backlog_wsdir "$BL_WSNAME")" || exit 1
  if [ "$BL_ALL" = 1 ]; then
    case "$verb" in list|sync|search) ;; *) _backlog_fail "cel backlog $verb: --all is for list, search and sync" ;; esac
    [ -z "$BL_PRODUCT" ] || _backlog_fail "cel backlog $verb: --all and --product name different things - pass one"
    BL_P=""
  else
    BL_P="$(_backlog_product "$BL_WS" "$BL_PRODUCT")" || exit 1
  fi
  "_backlog_do_$verb"
}

_backlog_pos() { # <verb> <count> <usage>
  [ "${#BL_POS[@]}" -eq "$2" ] || _backlog_fail "cel backlog $1: usage: cel backlog $3"
}

_backlog_do_list() {
  _backlog_pos list 0 "list [--status s[,s]] [--done] [--archived] [--all] [--json]"
  local st='null' s p items all='[]' products shown=0 done_n what lrc unread=0
  if [ -n "$BL_STATUS" ] && [ "$BL_DONE" = 1 ]; then _backlog_fail "cel backlog list: --done and --status both choose statuses - pass one"; fi
  if [ -n "$BL_STATUS" ]; then
    for s in ${BL_STATUS//,/ }; do
      case " $BACKLOG_STATUSES " in *" $s "*) ;; *) _backlog_fail "cel backlog list: '$s' is not a status ($BACKLOG_STATUSES)" ;; esac
    done
    st="$(jq -nc --arg s "$BL_STATUS" '$s | split(",") | map(select(length > 0))')"
  elif [ "$BL_DONE" = 1 ]; then st="$(jq -nc --arg s "$BACKLOG_DONE_STATUSES" '$s | split(" ")')"
  elif [ "$BL_ARCHIVED" = 0 ]; then st="$(jq -nc --arg s "$BACKLOG_OPEN_STATUSES" '$s | split(" ")')"
  fi
  what=backlog; [ "$BL_ARCHIVED" = 1 ] && what=archive
  if [ "$BL_ALL" = 1 ]; then products="$(ws_product_names "$BL_WS")"; else products="$BL_P"; fi
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    # One product's refusal is said and the rest are still listed. A product whose file cannot be read is named on stderr
    # (--all); its cache, when it has one, is listed too, and the answer is partial: status 1.
    # (errexit: a failing substitution in an assignment would end the whole command, so the status is taken with ||)
    lrc=0; items="$(_backlog_read_list "$BL_WS" "$p" "$BL_ARCHIVED")" || lrc=$?
    case "$lrc" in
      0) ;;
      3) [ "$BL_ALL" = 1 ] && unread=1 ;;
      *) if [ "$BL_ALL" = 1 ]; then unread=1; continue; fi; exit 1 ;;
    esac
    done_n=0
    if [ -z "$BL_STATUS" ] && [ "$BL_DONE" = 0 ] && [ "$BL_ARCHIVED" = 0 ]; then
      done_n="$(jq '[.[] | select(.status == "accepted" or .status == "landed" or .status == "dropped")] | length' <<<"$items")"
    fi
    items="$(jq -c --argjson st "$st" --arg p "$p" --argjson all "$BL_ALL" --argjson arch "$BL_ARCHIVED" '
      map(select($st == null or (.status as $s | $st | index($s)) != null)
          | if $all == 1 then . + {product: $p} else . end
          | if $arch == 1 then . + {archived: true} else . end)' <<<"$items")"
    if [ "$BL_JSON" = 1 ]; then
      # On stdin, never as an argument: one argument is capped at 128 KiB
      # (MAX_ARG_STRLEN), and a long backlog passes that.
      all="$(printf '%s\n%s\n' "$all" "$items" | jq -sc 'add')"
    elif [ "$items" = "[]" ]; then
      [ "$BL_ALL" = 1 ] || printf "%s's %s has no items%s%s\n" "$p" "$what" "${BL_STATUS:+ that are $BL_STATUS}" "$([ "$BL_DONE" = 1 ] && echo ' that are done')"
    else
      printf '%s (%s backend)\n' "$p" "$(backlog_backend "$BL_WS" "$p")"
      jq -r "$_BACKLOG_JQ_FMT"'.[] | line' <<<"$items"
      shown=1
    fi
    if [ "$BL_JSON" = 0 ] && [ "$done_n" -gt 0 ]; then printf '  %s done item(s) not shown - cel backlog list --done\n' "$done_n"; fi
  done <<<"$products"
  [ "$BL_JSON" = 1 ] || [ "$BL_ALL" = 0 ] || [ "$shown" = 1 ] \
    || printf "no product in workspace '%s' has backlog items%s\n" "$(ws_name "$BL_WS")" "${BL_STATUS:+ that are $BL_STATUS}"
  [ "$BL_JSON" = 0 ] || printf '%s\n' "$all"
  [ "$unread" = 0 ] || return 1
}

_backlog_do_show() {
  _backlog_pos show 1 "show <id> [--json]"
  _backlog_id_ok "${BL_POS[0]}"
  local items item
  items="$(_backlog_items "$BL_WS" "$BL_P" show)" || exit 1
  item="$(jq -c --arg id "${BL_POS[0]}" 'first(.[] | select(.id == $id)) // empty' <<<"$items")"
  [ -n "$item" ] || item="$(_backlog_archived_item "$BL_WS" "$BL_P" "${BL_POS[0]}")"
  [ -n "$item" ] || _backlog_fail "cel backlog show: no item ${BL_POS[0]} in $BL_P's backlog"
  if [ "$BL_JSON" = 1 ]; then printf '%s\n' "$item"; else jq -r "$_BACKLOG_JQ_FMT"'show' <<<"$item"; fi
}

_backlog_do_next() {
  _backlog_pos next 0 "next [--json]"
  local me="" items item role
  role="$(cel_agent_role)"
  case "$role" in
    solo|orchestrator) me="$(cel_alias_norm "${CEL_INBOX_ME:-$BL_P-orch}")" ;;
  esac
  items="$(_backlog_items "$BL_WS" "$BL_P" next)" || exit 1
  item="$(jq -c --arg me "$me" 'first(.[] | select(.status == "ready" and (.assignee == null or ($me != "" and .assignee == $me)))) // empty' <<<"$items")"
  if [ "$BL_JSON" = 1 ]; then printf '%s\n' "${item:-null}"; return 0; fi
  [ -n "$item" ] || { printf 'nothing in %s'"'"'s backlog is ready%s\n' "$BL_P" "${me:+ for $me}"; return 0; }
  jq -r "$_BACKLOG_JQ_FMT"'show' <<<"$item"
  printf '\ntake it with: cel backlog take %s\n' "$(jq -r .id <<<"$item")"
}

_backlog_do_sync() {
  _backlog_pos sync 0 "sync [--all]"
  local p products b out n failed=0
  if [ "$BL_ALL" = 1 ]; then products="$(ws_product_names "$BL_WS")"; else products="$BL_P"; fi
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if ! b="$(backlog_backend "$BL_WS" "$p")"; then failed=1; continue; fi
    if ! out="$(backlog_op list "$BL_WS" "$p" '{}')"; then
      c_err "cel backlog sync: the $b backend did not answer for $p - the cache is unchanged" >&2; failed=1; continue
    fi
    _backlog_cache_put "$BL_WS" "$p" "$b" "$out"
    n="$(jq length <<<"$out")"
    [ "$BL_JSON" = 1 ] || printf '%s: %s item(s) from the %s backend\n' "$p" "$n" "$b"
  done <<<"$products"
  [ "$failed" = 0 ] || exit 1
  [ "$BL_JSON" = 0 ] || printf '{"synced":true}\n'
}

# THE LIST OF ITEMS. A list reads the working file, or with --archived the
# archive, which a backend without one refuses by name.
_backlog_read_list() { # <wsdir> <product> <archived 0|1> -> items JSON; status 1 when it cannot be read, 3 when --all shows its cache
  local out rc=0 b what file
  if [ "$3" = 0 ]; then _backlog_items "$1" "$2" list; return; fi
  out="$(backlog_op archived "$1" "$2" '{}')" || rc=$?
  case "$rc" in
    0) printf '%s' "$out" ;;
    5) b="$(backlog_backend "$1" "$2" 2>/dev/null)" || b=backend
       printf 'cel backlog list: the %s backend keeps no archive\n' "$b" >&2; return 1 ;;
    *) if [ "${BL_ALL:-0}" != 1 ]; then printf "cel backlog list: %s's archive could not be read\n" "$2" >&2; return 1; fi
       # the archive is read after the working file, and cannot be read while that is broken: then the working file is the one named
       b="$(backlog_backend "$1" "$2" 2>/dev/null)" || { _backlog_unread_say backlog "$2" "its backlog backend in workspace.yaml"; return 1; }
       what=archive; file="the $b backend"
       if [ "$b" = file ]; then
         file="$(_backlog_archive_path "$1" "$2")"
         if ! _backlog_doc_read "$(_backlog_file_path "$1" "$2")" "$2" >/dev/null 2>&1; then what=backlog; file="$(_backlog_file_path "$1" "$2")"; fi
       fi
       _backlog_unread_say "$what" "$2" "$file"; return 1 ;;
  esac
}

# FIND AN ITEM by id, or by words, the archive included. An id names one item;
# words match every item whose title, why, criteria, evidence or verdict note
# holds each of them, ignoring case. A working item is listed before an
# archived one, and an archived one is marked.
_backlog_do_search() {
  [ "${#BL_POS[@]}" -ge 1 ] || _backlog_fail "cel backlog search: give the words or an item id to find (cel backlog search <words> [--all] [--json])"
  local ws p items arch hits all='[]' products shown=0
  ws="$(printf '%s\n' "${BL_POS[@]}" | jq -Rsc 'split("\n") | map(ascii_downcase | split(" ")[] | select(length > 0))')"
  [ "$(jq length <<<"$ws")" -gt 0 ] || _backlog_fail "cel backlog search: give the words or an item id to find"
  if [ "$BL_ALL" = 1 ]; then products="$(ws_product_names "$BL_WS")"; else products="$BL_P"; fi
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    items="$(_backlog_items "$BL_WS" "$p" search)" || { [ "$BL_ALL" = 1 ] && continue; exit 1; }
    arch="$(_backlog_archive_items "$BL_WS" "$p")" || { [ "$BL_ALL" = 1 ] && continue; exit 1; }
    hits="$(jq -c --argjson ws "$ws" --slurpfile arch <(printf '%s' "$arch") '
      def text: [.id, .title, (.why // ""), (.acceptance[]? | .text, (.evidence // "")), (.verdict.note // "")] | join("\n") | ascii_downcase;
      def hit: if ($ws | length) == 1 and ($ws[0] | test("^b[1-9][0-9]*$")) then .id == $ws[0]
               else text as $t | all($ws[]; . as $w | $t | contains($w)) end;
      (. + ($arch[0] | map(. + {archived: true}))) | map(select(hit))' <<<"$items")"
    if [ "$BL_ALL" = 1 ]; then hits="$(jq -c --arg p "$p" 'map(. + {product: $p})' <<<"$hits")"; fi
    if [ "$BL_JSON" = 1 ]; then
      all="$(printf '%s\n%s\n' "$all" "$hits" | jq -sc 'add')"
    elif [ "$hits" != "[]" ]; then
      jq -r "$_BACKLOG_JQ_FMT"'.[] | line' <<<"$hits"
      shown=1
    fi
  done <<<"$products"
  [ "$BL_JSON" = 0 ] || printf '%s\n' "$all"
  [ "$BL_JSON" = 1 ] || [ "$shown" = 1 ] || printf "no item in %s matches: %s\n" "${BL_P:-$(ws_name "$BL_WS")}" "${BL_POS[*]}"
}

# The cutoff of an archive pass: a done item last changed at or before it moves.
_backlog_cutoff() { # <days> -> the UTC time that many days ago
  date -u -d "@$(( $(date +%s) - $1 * 86400 ))" +%Y-%m-%dT%H:%M:%SZ
}

# THE ARCHIVE PASS, through the backend's archive op: {dry_run, items}, the
# items moved (for a dry run, those that would move).
_backlog_archive_move() { # <verb> <days> <dry 0|1> <by> -> the answer
  local verb="$1" days="$2" dry="$3" by="$4" out rc=0 b
  out="$(backlog_op archive "$BL_WS" "$BL_P" "$(jq -nc --arg c "$(_backlog_cutoff "$days")" --argjson d "$dry" --arg by "$by" \
    '{cutoff: $c, dry_run: ($d == 1), by: $by}')")" || rc=$?
  case "$rc" in
    0) printf '%s' "$out" ;;
    5) b="$(backlog_backend "$BL_WS" "$BL_P" 2>/dev/null)" || b=backend
       _backlog_fail "cel backlog $verb: the $b backend keeps no archive - nothing moved" ;;
    *) _backlog_write_failed "$rc" "$verb" "$BL_P" "" ;;
  esac
}

_backlog_do_archive() {
  _backlog_pos archive 0 "archive [--older-than Nd] [--dry-run] [--json]"
  local days out n ids
  if [ -n "$BL_OLDER" ]; then
    [[ "$BL_OLDER" =~ ^(0|[1-9][0-9]{0,3})d$ ]] || _backlog_fail "cel backlog archive: --older-than takes a number of days, as 7d (not '$BL_OLDER')"
    days="${BL_OLDER%d}"
  else
    days="$(backlog_archive_days "$BL_WS" "$BL_P")" || exit 1
  fi
  _backlog_seat "$BL_WS" "$BL_P" archive
  out="$(_backlog_archive_move archive "$days" "$BL_DRY" "$_BL_BY")" || exit 1
  [ "$BL_DRY" = 1 ] || _backlog_refresh_cache "$BL_WS" "$BL_P"
  if [ "$BL_JSON" = 1 ]; then printf '%s\n' "$out"; return 0; fi
  n="$(jq '.items | length' <<<"$out")"
  ids="$(jq -r '[.items[].id] | join(", ")' <<<"$out")"
  if [ "$BL_DRY" = 1 ] && [ "$n" -gt 0 ]; then printf 'would archive %s item(s) of %s: %s - nothing moved\n' "$n" "$BL_P" "$ids"
  elif [ "$BL_DRY" = 1 ]; then printf 'no done item of %s is older than %s day(s) - nothing to archive\n' "$BL_P" "$days"
  elif [ "$n" -gt 0 ]; then printf "moved %s item(s) to %s's archive: %s\n" "$n" "$BL_P" "$ids"
  else printf 'no done item of %s is older than %s day(s) - nothing moved\n' "$BL_P" "$days"
  fi
}

# After an accept or a drop, the done items past the age move to the archive
# under the same lock. The verdict is recorded before this runs: a pass that
# cannot run is said, and the verb's answer stands.
_backlog_auto_archive() { # <accept|drop>
  local days out n ids
  if ! days="$(backlog_archive_days "$BL_WS" "$BL_P")"; then
    printf 'cel backlog: the archive pass did not run for %s - this %s is recorded; cel backlog archive runs it once the setting is fixed\n' "$BL_P" "$1" >&2
    return 0
  fi
  if ! out="$(_backlog_archive_move "$1" "$days" 0 "$_BL_BY")"; then
    printf 'cel backlog: the archive pass did not run for %s - this %s is recorded; cel backlog archive runs it again\n' "$BL_P" "$1" >&2
    return 0
  fi
  n="$(jq '.items | length' <<<"$out")"
  if [ "$n" -gt 0 ]; then
    ids="$(jq -r '[.items[].id] | join(", ")' <<<"$out")"
    printf "cel backlog: moved %s item(s) to %s's archive: %s\n" "$n" "$BL_P" "$ids" >&2
  fi
  _backlog_refresh_cache "$BL_WS" "$BL_P"
}

_backlog_do_restore() {
  _backlog_pos restore 1 "restore <id> [--json]"
  _backlog_id_ok "${BL_POS[0]}"
  _backlog_seat "$BL_WS" "$BL_P" restore
  local out rc=0 b
  out="$(backlog_op restore "$BL_WS" "$BL_P" "$(jq -nc --arg id "${BL_POS[0]}" --arg by "$_BL_BY" '{id: $id, by: $by}')")" || rc=$?
  case "$rc" in
    0) ;;
    2) _backlog_fail "cel backlog restore: no archived item ${BL_POS[0]} in $BL_P's backlog - nothing recorded" ;;
    5) b="$(backlog_backend "$BL_WS" "$BL_P" 2>/dev/null)" || b=backend
       _backlog_fail "cel backlog restore: the $b backend keeps no archive - nothing moved" ;;
    *) _backlog_write_failed "$rc" restore "$BL_P" "${BL_POS[0]}" ;;
  esac
  _backlog_refresh_cache "$BL_WS" "$BL_P"
  _backlog_said "$out" "$(jq -r --arg p "$BL_P" '"\(.id) restored to \($p)'"'"'s backlog: \(.status), rank \(.rank)"' <<<"$out")"
}

# --why or --why-file: both, or a file that cannot be read, is refused before
# anything is read (a refusal inside $(...) would end only the subshell).
_backlog_why_check() {
  [ "$BL_WHY_SET" = 0 ] || [ -z "$BL_WHY_FILE" ] || _backlog_fail "cel backlog: pass --why or --why-file, not both"
  if [ -n "$BL_WHY_FILE" ] && { [ ! -f "$BL_WHY_FILE" ] || [ ! -r "$BL_WHY_FILE" ]; }; then
    _backlog_fail "cel backlog: '$BL_WHY_FILE' is not a readable file - nothing recorded"
  fi
}
_backlog_why_value() { # -> the why text from --why or --why-file; status 1 when neither was given
  if [ -n "$BL_WHY_FILE" ]; then cat -- "$BL_WHY_FILE"; return 0; fi
  [ "$BL_WHY_SET" = 1 ] || return 1
  printf '%s' "$BL_WHY"
}

_backlog_rank_ok() { [[ "$1" =~ ^[1-9][0-9]{0,5}$ ]] || _backlog_fail "cel backlog: a rank is a whole number from 1, not '$1'"; }

_backlog_do_add() {
  _backlog_pos add 0 "add --title T [--why T | --why-file f] [--acceptance-file f] [--rank n]"
  [ -n "$BL_TITLE" ] || _backlog_fail "cel backlog add: --title is required"
  _backlog_seat "$BL_WS" "$BL_P" add
  local why acc='[]' rank='null' req out rc=0
  _backlog_why_check
  why="$(_backlog_why_value)" || why=""
  [ -z "$BL_ACC_FILE" ] || acc="$(_backlog_read_acceptance "$BL_ACC_FILE")" || exit 1
  if [ -n "$BL_RANK" ]; then _backlog_rank_ok "$BL_RANK"; rank="$BL_RANK"; fi
  req="$(jq -nc --arg t "$BL_TITLE" --arg w "$why" --argjson a "$acc" --argjson r "$rank" --arg by "$_BL_BY" \
    '{item: {title: $t, why: (if $w == "" then null else $w end), acceptance: $a, rank: $r, status: "proposed"}, by: $by, note: null}')"
  out="$(backlog_op create "$BL_WS" "$BL_P" "$req")" || rc=$?
  [ "$rc" -eq 0 ] || _backlog_write_failed "$rc" add "$BL_P" "the new item"
  _backlog_refresh_cache "$BL_WS" "$BL_P"
  _backlog_said "$out" "$(jq -r --arg p "$BL_P" '"\(.id) added to \($p)'"'"'s backlog: proposed, rank \(.rank)" + (if (.acceptance | length) == 0
    then " - give it acceptance criteria (cel backlog edit \(.id) --acceptance-file f), then sign them off (cel backlog ready \(.id))"
    else " - sign off its criteria with cel backlog ready \(.id)" end)' <<<"$out")"
}

_backlog_do_edit() {
  _backlog_pos edit 1 "edit <id> [--title T] [--why T | --why-file f] [--acceptance-file f]"
  _backlog_id_ok "${BL_POS[0]}"
  _backlog_seat "$BL_WS" "$BL_P" edit
  local set='{}' why item out
  [ -z "$BL_TITLE" ] || set="$(jq -c --arg t "$BL_TITLE" '. + {title: $t}' <<<"$set")"
  _backlog_why_check
  if why="$(_backlog_why_value)"; then set="$(jq -c --arg w "$why" '. + {why: (if $w == "" then null else $w end)}' <<<"$set")"; fi
  if [ -n "$BL_ACC_FILE" ]; then
    local acc; acc="$(_backlog_read_acceptance "$BL_ACC_FILE")" || exit 1
    set="$(jq -c --argjson a "$acc" '. + {acceptance: $a}' <<<"$set")"
  fi
  [ "$set" != '{}' ] || _backlog_fail "cel backlog edit: nothing to change - pass --title, --why, --why-file or --acceptance-file"
  item="$(_backlog_get "$BL_WS" "$BL_P" edit "${BL_POS[0]}")" || exit 1
  _backlog_status_in "$item" edit proposed ready building built accepted rejected
  # New criteria are not the ones signed off: the item goes back to proposed,
  # its sign-off cleared, and the seat signs the new ones off with `ready`.
  local note="" was
  was="$(jq -r .status <<<"$item")"
  if [ "$was" != proposed ] && [ -n "$BL_ACC_FILE" ] \
     && ! jq -e --argjson s "$set" '.acceptance == $s.acceptance' <<<"$item" >/dev/null; then
    set="$(jq -c '. + {status: "proposed", ready: null}' <<<"$set")"
    note="acceptance changed: the sign-off is cleared (it was $was)"
  fi
  out="$(_backlog_set edit "$item" "$set" "$note")" || exit 1
  _backlog_said "$out" "$(jq -r --arg n "$note" '"\(.id) edited (\(.status))" + (if $n != "" then " - its acceptance changed, so its sign-off is cleared: sign the new criteria off with cel backlog ready \(.id)" else "" end)' <<<"$out")"
}

_backlog_do_rank() {
  _backlog_pos rank 2 "rank <id> <n>"
  _backlog_id_ok "${BL_POS[0]}"; _backlog_rank_ok "${BL_POS[1]}"
  _backlog_seat "$BL_WS" "$BL_P" rank
  local item out
  item="$(_backlog_get "$BL_WS" "$BL_P" rank "${BL_POS[0]}")" || exit 1
  _backlog_status_in "$item" rank proposed ready building built accepted rejected
  out="$(_backlog_set rank "$item" "$(jq -nc --argjson n "${BL_POS[1]}" '{rank: $n}')")" || exit 1
  _backlog_said "$out" "$(jq -r '"\(.id) is rank \(.rank)"' <<<"$out")"
}

_backlog_do_assign() {
  _backlog_pos assign 1 "assign <id> --to <alias|none>"
  _backlog_id_ok "${BL_POS[0]}"
  [ "$BL_TO_SET" = 1 ] && [ -n "$BL_TO" ] || _backlog_fail "cel backlog assign: --to <alias> (or --to none) is required"
  local to='null' item out
  if [ "$BL_TO" != none ]; then
    [ "$(cel_alias_norm "$BL_TO")" = "$BL_TO" ] || _backlog_fail "cel backlog assign: '$BL_TO' is not an agent alias (lowercase, like $BL_P-orch)"
    to="$(jq -nc --arg a "$BL_TO" '$a')"
  fi
  _backlog_seat "$BL_WS" "$BL_P" assign
  item="$(_backlog_get "$BL_WS" "$BL_P" assign "${BL_POS[0]}")" || exit 1
  _backlog_status_in "$item" assign proposed ready building built accepted rejected
  out="$(_backlog_set assign "$item" "$(jq -nc --argjson a "$to" '{assignee: $a}')")" || exit 1
  _backlog_said "$out" "$(jq -r '"\(.id) is " + (if .assignee then "for \(.assignee)" else "for any builder" end)' <<<"$out")"
}

_backlog_do_drop() {
  _backlog_pos drop 1 "drop <id> --why T"
  _backlog_id_ok "${BL_POS[0]}"
  [ "$BL_WHY_SET" = 1 ] && [ -n "$BL_WHY" ] || _backlog_fail "cel backlog drop: --why <text> is required - say why it is not being built"
  _backlog_seat "$BL_WS" "$BL_P" drop
  local item out
  item="$(_backlog_get "$BL_WS" "$BL_P" drop "${BL_POS[0]}")" || exit 1
  _backlog_status_in "$item" drop proposed ready building built accepted rejected
  out="$(_backlog_set drop "$item" '{"status":"dropped"}' "$BL_WHY")" || exit 1
  _backlog_said "$out" "$(jq -r '"\(.id) dropped"' <<<"$out")"
  _backlog_auto_archive drop
}

_backlog_do_ready() {
  _backlog_pos ready 1 "ready <id>"
  _backlog_id_ok "${BL_POS[0]}"
  _backlog_seat "$BL_WS" "$BL_P" ready
  local item out
  item="$(_backlog_get "$BL_WS" "$BL_P" ready "${BL_POS[0]}")" || exit 1
  _backlog_status_in "$item" ready proposed
  [ "$(jq '.acceptance | length' <<<"$item")" -gt 0 ] \
    || _backlog_fail "cel backlog ready: ${BL_POS[0]} has no acceptance criteria to sign off - add them with cel backlog edit ${BL_POS[0]} --acceptance-file f"
  out="$(_backlog_set ready "$item" "$(jq -nc --arg by "$_BL_BY" --arg at "$(_backlog_now)" '{status: "ready", ready: {by: $by, at: $at}}')")" || exit 1
  _backlog_said "$out" "$(jq -r '"\(.id) is ready to build (criteria signed off by \(.ready.by))"' <<<"$out")"
}

_backlog_do_take() {
  _backlog_pos take 1 "take <id>"
  _backlog_id_ok "${BL_POS[0]}"
  _backlog_builder "$BL_WS" "$BL_P" take
  local item out st asg
  item="$(_backlog_get "$BL_WS" "$BL_P" take "${BL_POS[0]}")" || exit 1
  st="$(jq -r .status <<<"$item")" asg="$(jq -r '.assignee // ""' <<<"$item")"
  [ "$st" != proposed ] || _backlog_fail "cel backlog take: ${BL_POS[0]} is proposed, not ready - $BL_P-lead has not signed off its criteria"
  _backlog_status_in "$item" take ready
  [ -z "$asg" ] || [ "$asg" = "$_BL_BY" ] || _backlog_fail "cel backlog take: ${BL_POS[0]} is assigned to $asg, not $_BL_BY"
  out="$(_backlog_set take "$item" "$(jq -nc --arg b "$_BL_BY" '{status: "building", builder: $b}')")" || exit 1
  _backlog_said "$out" "$(jq -r '"\(.id) is \(.builder)'"'"'s to build - link its PR with: cel backlog link \(.id) --pr <repo>#<n>"' <<<"$out")"
}

# The builder's own item: it took it.
_backlog_own() { # <verb> <item>
  local b whose; b="$(jq -r '.builder // ""' <<<"$2")"
  if [ -n "$b" ]; then whose="$b's"; else whose="nobody's"; fi
  [ "$b" = "$_BL_BY" ] || _backlog_fail "cel backlog $1: $(jq -r .id <<<"$2") is $whose to build, not $_BL_BY's (cel backlog take it first)"
}

_backlog_do_link() {
  _backlog_pos link 1 "link <id> --pr <repo>#<n>"
  _backlog_id_ok "${BL_POS[0]}"
  [ "${#BL_PRS[@]}" -eq 1 ] || _backlog_fail "cel backlog link: one --pr <repo>#<n> is required"
  _backlog_builder "$BL_WS" "$BL_P" link
  local ref repo n item out rc=0
  ref="$(_backlog_pr_ref "${BL_PRS[0]}")" || exit 1
  repo="${ref%%$'\t'*}" n="${ref#*$'\t'}"
  item="$(_backlog_get "$BL_WS" "$BL_P" link "${BL_POS[0]}")" || exit 1
  _backlog_status_in "$item" link building built accepted rejected
  _backlog_own link "$item"
  out="$(backlog_op link "$BL_WS" "$BL_P" "$(jq -nc --arg id "${BL_POS[0]}" --arg r "$repo" --argjson n "$n" --arg by "$_BL_BY" \
    '{id: $id, pr: {repo: $r, number: $n, url: null}, by: $by}')")" || rc=$?
  [ "$rc" -eq 0 ] || _backlog_write_failed "$rc" link "$BL_P" "${BL_POS[0]}"
  _backlog_refresh_cache "$BL_WS" "$BL_P"
  _backlog_said "$out" "$(jq -r '"\(.id) is built by " + ([.prs[] | "\(.repo)#\(.number)"] | join(", "))' <<<"$out")"
}

_backlog_do_built() {
  _backlog_pos built 1 "built <id>"
  _backlog_id_ok "${BL_POS[0]}"
  _backlog_builder "$BL_WS" "$BL_P" built
  local item out
  item="$(_backlog_get "$BL_WS" "$BL_P" built "${BL_POS[0]}")" || exit 1
  _backlog_status_in "$item" built building rejected accepted
  _backlog_own built "$item"
  [ "$(jq '.prs | length' <<<"$item")" -gt 0 ] \
    || _backlog_fail "cel backlog built: ${BL_POS[0]} has no linked PR - link it first (cel backlog link ${BL_POS[0]} --pr <repo>#<n>)"
  out="$(_backlog_set built "$item" '{"status":"built"}')" || exit 1
  _backlog_said "$out" "$(jq -r --arg p "$BL_P" '"\(.id) is built - ask \($p)-lead to judge it: cel inbox send \($p)-lead \"\(.id) built on " + ([.prs[] | "\(.repo)#\(.number)"] | join(", ")) + "\""' <<<"$out")"
}

_backlog_do_release() {
  _backlog_pos release 1 "release <id> --why T"
  _backlog_id_ok "${BL_POS[0]}"
  [ "$BL_WHY_SET" = 1 ] && [ -n "$BL_WHY" ] || _backlog_fail "cel backlog release: --why <text> is required - say why it goes back"
  _backlog_builder "$BL_WS" "$BL_P" release
  local item out
  item="$(_backlog_get "$BL_WS" "$BL_P" release "${BL_POS[0]}")" || exit 1
  _backlog_status_in "$item" release building
  _backlog_own release "$item"
  out="$(_backlog_set release "$item" '{"status":"ready","builder":null}' "$BL_WHY")" || exit 1
  _backlog_said "$out" "$(jq -r '"\(.id) is ready again, for any builder"' <<<"$out")"
}

_backlog_do_accept() { _backlog_judge accept; }
_backlog_do_reject() { _backlog_judge reject; }

# A VERDICT IS PER HEAD: each --pr is judged at the --head given with it, and
# that must be the PR's current head on its forge, as cel pr review binds a
# review. accept names every PR linked to the item; reject names at least
# one, and a note. The verdict is recorded on the item (acceptance: record).
_backlog_judge() { # <accept|reject>
  local verb="$1" item heads='{}' i ref repo n head cur ev='[]' f sha p out result
  _backlog_pos "$verb" 1 "$verb <id> --pr <repo>#<n> --head <sha> [--pr ... --head ...] [--evidence f]... [--note T]"
  _backlog_id_ok "${BL_POS[0]}"
  [ "${#BL_PRS[@]}" -gt 0 ] && [ "${#BL_PRS[@]}" -eq "${#BL_HEADS[@]}" ] \
    || _backlog_fail "cel backlog $verb: give each --pr <repo>#<n> with its --head <full-40-char-sha>"
  [ "$verb" = accept ] || [ -n "$BL_NOTE" ] || _backlog_fail "cel backlog reject: --note <text> is required - say which criterion is not met"
  _backlog_seat "$BL_WS" "$BL_P" "$verb"
  item="$(_backlog_get "$BL_WS" "$BL_P" "$verb" "${BL_POS[0]}")" || exit 1
  _backlog_status_in "$item" "$verb" built
  for i in "${!BL_PRS[@]}"; do
    ref="$(_backlog_pr_ref "${BL_PRS[i]}")" || exit 1
    repo="${ref%%$'\t'*}" n="${ref#*$'\t'}" head="${BL_HEADS[i]}"
    [[ "$head" =~ ^[0-9a-f]{40}$ ]] || _backlog_fail "cel backlog $verb: --head must be a full 40-character lowercase commit SHA (got: '$head')"
    jq -e --arg r "$repo" --argjson n "$n" 'any(.prs[]; .repo == $r and .number == $n)' <<<"$item" >/dev/null \
      || _backlog_fail "cel backlog $verb: $repo#$n is not linked to ${BL_POS[0]} (linked: $(jq -r '[.prs[] | "\(.repo)#\(.number)"] | join(", ")' <<<"$item"))"
    cur="$(forge_pr_view "$BL_WS" "$repo" "$n" | jq -r '.head_sha // ""')" || cur=""
    [ -n "$cur" ] || _backlog_fail "cel backlog $verb: could not read $repo#$n's head from its forge - nothing recorded"
    [ "$cur" = "$head" ] || _backlog_fail "cel backlog $verb: --head ${head:0:12} is not $repo#$n's current head (${cur:0:12}) - judge the current head. Nothing recorded"
    heads="$(jq -c --arg k "$repo#$n" --arg h "$head" '. + {($k): $h}' <<<"$heads")"
  done
  if [ "$verb" = accept ]; then
    jq -e --argjson h "$heads" 'all(.prs[]; ($h["\(.repo)#\(.number)"] // null) != null)' <<<"$item" >/dev/null \
      || _backlog_fail "cel backlog accept: accept judges the whole item - name every linked PR (${BL_POS[0]}: $(jq -r '[.prs[] | "\(.repo)#\(.number)"] | join(", ")' <<<"$item"))"
  fi
  for f in ${BL_EVIDENCE[@]+"${BL_EVIDENCE[@]}"}; do
    [ -f "$f" ] && [ -r "$f" ] || _backlog_fail "cel backlog $verb: evidence '$f' is not a readable file - nothing recorded"
    p="$(realpath -- "$f")"; sha="$(sha256sum -- "$p" | cut -d' ' -f1)"
    case "$p" in "$BL_WS"/*) p="${p#"$BL_WS"/}" ;; esac
    ev="$(jq -c --arg p "$p" --arg s "$sha" '. + [{path: $p, sha256: $s}]' <<<"$ev")"
  done
  if [ "$verb" = accept ]; then result=accepted; else result=rejected; fi
  out="$(_backlog_set "$verb" "$item" "$(jq -nc --arg r "$result" --arg by "$_BL_BY" --arg at "$(_backlog_now)" \
    --argjson h "$heads" --arg note "$BL_NOTE" --argjson ev "$ev" \
    '{status: $r, verdict: {result: $r, by: $by, at: $at, heads: $h, note: (if $note == "" then null else $note end), evidence: $ev}}')" "$BL_NOTE")" || exit 1
  _backlog_said "$out" "$(jq -r '"\(.id) \(.verdict.result) by \(.verdict.by) at " + ([.verdict.heads | to_entries[] | "\(.key) @ \(.value[0:12])"] | join(", "))' <<<"$out")"
  if [ "$verb" = accept ]; then _backlog_auto_archive accept; fi
}
