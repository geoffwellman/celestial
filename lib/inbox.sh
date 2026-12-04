# shellcheck shell=bash
# The mailbox helpers other bash libraries still call. The `cel inbox`
# command itself is Rust (rust/crates/cel-inbox, reached through lib/rt.sh);
# both follow docs/mailbox-contract.md, and tests/inbox-conformance.test.sh
# holds them to it. Kept for: lib/decide.sh, lib/drive.sh, lib/fleet.sh,
# lib/steward.sh, lib/team.sh, lib/triage.sh and the Rust command's roster
# bridge (_inbox_roster). Each goes when its last caller is ported.
#
# `herdr agent prompt` types into the target pane's composer, where it would
# concatenate with a human's half-typed draft. Routine traffic goes to a FILE
# instead: one JSONL per workspace, one read cursor per recipient. Nothing
# here types into a pane, escalations included.
[ -n "${_CEL_INBOX:-}" ] && return 0
_CEL_INBOX=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/rex.sh
. "${BASH_SOURCE[0]%/*}/rex.sh"
# shellcheck source=lib/manifest.sh
. "${BASH_SOURCE[0]%/*}/manifest.sh"

_inbox_dir() { printf '%s' "${CEL_INBOX_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/inbox}"; }

# Which mailbox: the current workspace, or --workspace. Box state, not repo
# content, so it lives beside the registry rather than in the workspace repo.
_inbox_ws() { # [name]
  if [ -n "${1:-}" ]; then printf '%s' "$1"; return 0; fi
  # The launch names the workspace (run.sh exports CEL_INBOX_WS), so a reviewer
  # standing outside every workspace still sends to its product's.
  if [ -n "${CEL_INBOX_WS:-}" ]; then printf '%s' "$CEL_INBOX_WS"; return 0; fi
  local d; d="$(ws_current 2>/dev/null)" || { printf 'default'; return 0; }
  local n; n="$(ws_name "$d")"; printf '%s' "${n:-default}"
}

# WHO AM I? Every pane drains its OWN mailbox: draining another's advances
# that reader's cursor and it silently loses mail. Identity comes from where
# the agent is standing, which needs no env plumbing through herdr:
#   <ws>                        -> root
#   <ws>/products/<product>     -> <product>-orch
#   <ws>/repos/<repo>           -> <repo>-orch
#   the console directory       -> console   (also CEL_ROLE=console)
#   the core directory          -> root      (also CEL_ROLE=core): core IS the
#                                  reader of root's mailbox in every workspace
# The console stands outside every workspace, so it has its own rule rather
# than falling through to root. No workspace.yaml lookup on purpose: the path
# IS the answer.
_inbox_me() {
  # An explicit identity goes through the same rule as every other name: a
  # canonical alias is unchanged (the rule is idempotent), and one that was
  # typed rather than derived still lands in the mailbox mail is sent to.
  [ -n "${CEL_INBOX_ME:-}" ] && { _inbox_sanitise "$CEL_INBOX_ME"; return 0; }
  local p rest repo d c
  p="$PWD"
  [ "${CEL_ROLE:-}" = core ] && { printf 'root'; return 0; }
  [ "${CEL_ROLE:-}" = console ] && { printf 'console'; return 0; }
  c="${CEL_CORE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/core}"
  { [ "$p" = "$c" ] || [ "${p#"$c/"}" != "$p" ]; } && { printf 'root'; return 0; }
  c="${CEL_CONSOLE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/console}"
  { [ "$p" = "$c" ] || [ "${p#"$c/"}" != "$p" ]; } && { printf 'console'; return 0; }
  d="$(ws_current 2>/dev/null)" || { _inbox_pane_name; return 0; }
  if [ "${p#"$d/products/"}" != "$p" ]; then
    rest="${p#"$d/products/"}"
    repo="${rest%%/*}"
    if [ -n "$repo" ]; then _inbox_sanitise "$repo-orch"; return 0; fi
  fi
  if [ "${p#"$d/repos/"}" != "$p" ]; then
    rest="${p#"$d/repos/"}"
    repo="${rest%%/*}"
    if [ -n "$repo" ]; then _inbox_sanitise "$repo-orch"; return 0; fi
  fi
  printf 'root'
}

# Outside any workspace there is no role to infer, and defaulting to "root"
# would have a stray pane impersonate the root orchestrator. Fall back to the
# name a HUMAN sees in herdr's sidebar - a label, not a coordinate - because
# these strings end up in front of people.
_inbox_pane_name() {
  local id="${HERDR_WORKSPACE_ID:-}" label=""
  if [ -n "$id" ] && have herdr && have jq; then
    label="$(herdr workspace list 2>/dev/null \
      | jq -r --arg w "$id" '.result.workspaces[]? | select(.workspace_id == $w) | .label // empty' \
      | sed -n 1p)"
  fi
  [ -n "$label" ] || label="${HERDR_PANE_ID:-unknown}"
  _inbox_sanitise "$label"
}

# The rule cel run names herdr agents by, so a mailbox name matches the pane:
# one function (cel_alias_norm, lib/common.sh), idempotent.
_inbox_sanitise() { cel_alias_norm "$1"; }

# The same question as _inbox_ws, asked by a reader that must not guess: the
# workspace named on the command line, or the one this cwd stands in, or rc 1
# because standing here names none. `default` is a fine fallback for a SEND
# (the message is kept somewhere and the sender is told where), and a terrible
# one for a READ: it opens a mailbox nothing writes to and calls it empty.
_inbox_ws_here() { # [name] -> <ws>, rc 1 when the cwd derives nothing
  if [ -n "${1:-}" ]; then printf '%s' "$1"; return 0; fi
  local d; d="$(ws_current 2>/dev/null)" || return 1
  local n; n="$(ws_name "$d")"
  [ -n "$n" ] || return 1
  printf '%s' "$n"
}

# A `die` inside `$( )` kills only the subshell and the caller carries on with
# an empty string. This prints and returns; the caller returns 2 from its own
# frame, where a non-zero status is visible.
_inbox_no_workspace() { # <subcommand>
  c_err "cel inbox $1: standing here names no workspace, so there is no mailbox to read - this is not 'no mail'" >&2
  c_err "  name one with --workspace <name>, or read them all with --all-workspaces (cel ws list)" >&2
}

_inbox_file()   { printf '%s/%s.jsonl' "$(_inbox_dir)" "$1"; }

# Is <ws> a workspace this box knows? Registered, or already holding a mailbox
# file (a workspace can take mail before it is registered, and a fixture has
# no registry at all). Anything else is a --workspace typo.
_inbox_ws_known() { # <ws>
  [ -f "$(_inbox_file "$1")" ] && return 0
  _inbox_all_ws | grep -qxF "$1"
}

# Has <who> EVER been a mailbox in <ws>? A `--for` typo names a recipient that
# is empty by construction, which must not read as "no mail". Evidence is a
# message ever addressed to the name, or a cursor left by a past read. `root`,
# `console` and `all` are addresses, not agents, and exist by definition.
_inbox_known() { # <ws> <who>
  # The workspace is checked before the reader: root/console/all exist by
  # definition, but only in a workspace that exists.
  _inbox_ws_known "$1" || return 1
  case "$2" in root|console|all) return 0 ;; esac
  local c; for c in "$(_inbox_dir)/$1.$2.cursor" "$(_inbox_dir)/$1.$2."*.cursor; do
    [ -f "$c" ] && return 0
  done
  local f; f="$(_inbox_file "$1")"
  [ -f "$f" ] || return 1
  jq -e --arg who "$2" 'select(.to == $who)' "$f" >/dev/null 2>&1
}

# MAIL YOU HAVE, ELSEWHERE. One `<ws>:<count>` line per other registered
# workspace holding unread mail for this reader. Counted through
# inbox_unread_json, which looks without touching a cursor: nobody asked to
# read those mailboxes and a cursor moved on their behalf is mail lost.
_inbox_elsewhere() { # <ws> <who>
  local n c
  for n in $(_inbox_all_ws); do
    [ "$n" = "$1" ] && continue
    c="$(inbox_unread_json "$n" "$2" | grep -c . || true)"
    [ "${c:-0}" -gt 0 ] && printf '%s:%s\n' "$n" "$c"
  done
  return 0
}

# WHAT NOTHING LOOKS LIKE, SAID OUT LOUD. The text goes to stderr on purpose:
# stdout is the drain hook's and the console's channel and carries MESSAGES,
# so a no-mail sentence there would be injected into every turn as if someone
# had said it. --json is asked for deliberately, so its state object is stdout.
#
# Returns 2 for a workspace that does not exist, matching the refusal for a
# cwd that names no workspace: both ask about a mailbox that cannot exist,
# and a shell caller sees only $?.
_inbox_empty_report() { # <ws> <who> <json> -> 2 when the workspace is unknown
  local ws="$1" who="$2" json="$3" state=empty lines="" where="" n c
  if ! _inbox_ws_known "$ws"; then state=no_workspace
  elif ! _inbox_known "$ws" "$who"; then state=no_mailbox
  fi
  lines="$(_inbox_elsewhere "$ws" "$who")"
  if [ "$json" -eq 1 ]; then
    jq -nc --arg state "$state" --arg reader "$who" --arg ws "$ws" \
      --argjson elsewhere "$(printf '%s' "$lines" | jq -R -s 'split("\n") | map(select(length > 0))
        | map(split(":") | {workspace: .[0], unread: (.[1] | tonumber)})')" \
      '{state: $state, reader: $reader, workspace: $ws, unread: 0, elsewhere: $elsewhere}'
    [ "$state" = no_workspace ] && return 2
    return 0
  fi
  if [ "$state" = no_workspace ]; then
    c_warn "$who: no workspace named '$ws' is registered here, so there is no mailbox to be empty (cel ws list)" >&2
  elif [ "$state" = no_mailbox ]; then
    c_warn "$who: no mailbox by that name in $ws - nothing has ever been addressed to it (a --for typo reads empty forever)" >&2
  else
    c_ok "$who: no unread mail in $ws" >&2
  fi
  if [ -n "$lines" ]; then
    while IFS=: read -r n c; do
      [ -n "$n" ] || continue
      where="${where:+$where, }$c in $n"
    done <<< "$lines"
    c_warn "  but $who has unread mail elsewhere: $where (cel inbox read --all-workspaces)" >&2
  fi
  [ "$state" = no_workspace ] && return 2
  return 0
}

# A MAILBOX THAT DOES NOT PARSE IS UNKNOWN, NOT EMPTY. A torn append (a disk
# that filled mid-write) or a bad hand edit leaves a line jq cannot read, and a
# selector that swallowed the error would answer "no unread mail" - the false
# calm the report above exists to prevent. Said on stderr, naming the file and
# where it breaks; the caller returns non-zero and moves no cursor. Nothing
# here repairs the file: which lines to keep is a person's decision.
_inbox_corrupt() { # <file>
  local why
  why="$(jq -c . "$1" 2>&1 >/dev/null | tail -n 1)" || true
  c_err "inbox: $1 is corrupt (${why:-a line is not a JSON object}) - its mail is unknown, not empty; nothing was marked read" >&2
}

# --- WHO IS ALIVE TO READ THIS MAILBOX -------------------------------------
#
# `root` is a NAME - the top, whoever is listening - and may have no live
# reader at all. "Nobody is reading this" is a FACT the box states, rather
# than a silence every watcher mistakes for calm.

# Every managed agent, one name per line. Failure is not the same as nobody
# being alive: do not infer absence when either backend could not answer.
_inbox_roster() {
  # A caller that already holds the roster (cel fleet) passes it in; asking
  # herdr again per workspace costs seconds of each read under load.
  if [ -n "${_INBOX_ROSTER_OK:-}" ]; then
    [ "$_INBOX_ROSTER_OK" = 1 ] || return 1
    printf '%s\n' "${_INBOX_ROSTER_HELD:-}"; return 0
  fi
  have jq || return 1
  local out
  out="$(cel_agent_list 2>/dev/null)" || return 1
  printf '%s' "$out" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 || return 1
  printf '%s' "$out" | jq -r '.result.agents[]?.name // empty'
}

# The console stands outside every workspace and has no pane alias, so the
# roster cannot see it. Its CEL_ROLE=console marker can: `cel console` exports
# it, and /proc/<pid>/environ is fixed at exec, so it survives a
# runtime that rewrites its own argv (the reason lib/gc.sh reads environ too).
# CEL_PROC_DIR is the seam a test drives this through, honoured only under
# this checkout's own suite (cel_under_suite); nothing else moves it.
_inbox_console_live() {
  # One grep over every environ, not forks per process: per-pid forks cost
  # seconds on a loaded box. -z makes NUL the record separator, so -x still
  # matches a whole variable.
  local d=/proc
  if [ -n "${CEL_PROC_DIR:-}" ] && cel_under_suite; then d="$CEL_PROC_DIR"; fi
  grep -qszx 'CEL_ROLE=console' "$d"/[0-9]*/environ 2>/dev/null
}

# The herdr agent name that would be standing in a mailbox: the inverse of
# _inbox_me. Kept here beside the derivation it inverts, because the two
# drifting apart is how a live pane reads as nobody.
_inbox_agent_want() { # <mailbox> <ws>
  case "$1" in
    root) _inbox_sanitise "$2-root" ;;
    *) printf '%s' "$1" ;;    # an orchestrator's and a worker's mailbox IS its alias
  esac
}

# Who is alive to read <mailbox> in <ws>, or nothing. Returns 2 when herdr
# could not be asked: unknown is not the same as nobody, and a caller that
# raises an alarm on this must not raise it on a transport failure.
inbox_reader_of() { # <ws> <mailbox> -> reader name, or empty
  local ws="$1" box="$2" roster want
  roster="$(_inbox_roster)" || return 2
  if printf '%s\n' "$roster" | grep -qxF "$box"; then printf '%s' "$box"; return 0; fi
  # Core reads root's mail in every workspace, under its own pane name.
  if [ "$box" = root ] && printf '%s\n' "$roster" | grep -qxF core; then printf 'core'; return 0; fi
  want="$(_inbox_agent_want "$box" "$ws")"
  if [ -n "$want" ] && printf '%s\n' "$roster" | grep -qxF "$want"; then printf '%s' "$want"; return 0; fi
  # The console drains every workspace's ROOT mailbox and no other, so it is
  # a reader of root and is not evidence for anybody else's.
  if [ "$box" = root ] && _inbox_console_live; then printf 'console'; return 0; fi
  return 0
}

# The unread items for a recipient WITHOUT touching a cursor: looking is not
# reading. The steward, triage and inbox_mail_json share it so they agree on
# what unread means; _inbox_count_one also honours the caller's per-reader
# cursor.
inbox_unread_json() { # <ws> <who>
  local f cs out
  f="$(_inbox_file "$1")"
  [ -f "$f" ] || return 0
  cs="$(_inbox_cursors_json "$(_inbox_dir)/$1.$2.cursor" \
          $([ "$2" = root ] && printf '%s' "$(_inbox_dir)/$1.root.console.cursor"))"
  # Captured, not streamed: a line that does not parse makes the whole answer
  # unknown, not the prefix before it passed off as all the unread mail.
  out="$(jq -c --arg who "$2" --argjson cs "$cs" "$_INBOX_UNREAD_DEF"'
    select(.kind != "resolution") | select(.to == $who or .to == "all")
     | select(unread($cs))' "$f" 2>/dev/null)" || { _inbox_corrupt "$f"; return 1; }
  [ -z "$out" ] || printf '%s\n' "$out"
}

# A CURSOR IS A HIGH-WATER MARK PLUS HOLES. Ids are fixed-width digits, so a
# reader has read everything at or below its mark - except the few messages
# `cel inbox migrate` merged in from a split mailbox that sit BELOW the mark
# and were never read by that reader. The cursor FILE is one atomic unit:
#   line 1      the mark (all a plain cursor ever held, no trailing newline)
#   digit lines ids below the mark that are still unread (the holes)
#   #merged X   migration bookkeeping: legacy name X is already folded in
# so a mark and its holes can never be written apart. Without a migration
# the file is one line: the plain mark.
#
# One JSON array of {k, h} for the cursor files that exist; empty array means
# nothing was ever read. A message is unread when EVERY listed cursor says so
# (the furthest-along reader wins, hole-aware). Builtins only:
# `cel fleet` counts the processes it starts.
_inbox_cursors_json() { # <cursor-file>...
  local c out="" sep="" lines l h
  for c in "$@"; do
    [ -f "$c" ] || continue
    lines=(); mapfile -t lines < "$c"
    h=""
    for l in "${lines[@]:1}"; do
      [[ "$l" =~ ^[0-9]+$ ]] && h="$h${h:+,}\"$l\""
    done
    # the mark is digits (ids); anything else is escaped by jq, never trusted
    if [[ "${lines[0]:-}" =~ ^[0-9]*$ ]]; then
      out="$out$sep{\"k\":\"${lines[0]:-}\",\"h\":[$h]}"
    else
      out="$out$sep$(jq -nc --arg k "${lines[0]}" --argjson h "[$h]" '{k: $k, h: $h}')"
    fi
    sep=","
  done
  printf '[%s]' "$out"
}
_INBOX_UNREAD_DEF='def unread($cs): . as $m
  | ($cs | length) == 0
    or ([$cs[] | (($m.id > .k) or (.h | index($m.id) != null))] | all);'


# How long the OLDEST unread item has waited, in seconds; 0 when there is
# none. The age of the newest says how busy the senders are; the age of the
# oldest says how far behind the reader is, which is the question. Nothing and
# rc 1 when the mailbox does not parse: 0 would say nothing is waiting.
inbox_oldest_unread_secs() { # <ws> <who> [kinds-regex]
  local items ts
  items="$(inbox_unread_json "$1" "$2")" || return 1
  ts="$(printf '%s\n' "$items" \
    | jq -r --arg k "${3:-}" 'select($k == "" or (.kind | test($k))) | .ts' 2>/dev/null | sed -n 1p)"
  [ -n "$ts" ] || { printf '0'; return 0; }
  local then now
  then="$(date -d "$ts" +%s 2>/dev/null || printf 0)"
  now="$(date +%s)"
  [ "$then" -gt 0 ] || { printf '0'; return 0; }
  printf '%s' "$(( now - then ))"
}

# The three facts every view of this box needs about one mailbox, as one JSON
# object so text and --json cannot drift apart. A mailbox that does not parse
# answers {to_root_unread: null, oldest_secs: null, corrupt: true} and rc 1:
# unknown, which a view must show as unknown and never as 0.
inbox_mail_json() { # <ws> [who]
  local ws="$1" who="${2:-root}" items n secs reader
  if ! items="$(inbox_unread_json "$ws" "$who")"; then
    reader="$(inbox_reader_of "$ws" "$who" 2>/dev/null || true)"
    jq -nc --arg reader "$reader" '{to_root_unread: null, oldest_secs: null, reader: $reader, corrupt: true}'
    return 1
  fi
  n="$(printf '%s' "$items" | grep -c . || true)"
  [ -n "$n" ] || n=0
  secs="$(inbox_oldest_unread_secs "$ws" "$who")" || secs=0
  reader="$(inbox_reader_of "$ws" "$who" 2>/dev/null || true)"
  jq -nc --argjson n "${n:-0}" --argjson secs "${secs:-0}" --arg reader "$reader" \
    '{to_root_unread: $n, oldest_secs: $secs, reader: $reader}'
}

# ONE CURSOR PER READER, NOT PER MAILBOX. A mailbox such as root can have
# several readers (a root pane, the console); a shared cursor would let
# whichever looked first consume the other's mail. When the reader IS the
# recipient the plain <ws>.<who>.cursor name is used.
_inbox_cursor() { # <ws> <recipient>
  local reader; reader="$(_inbox_me)"
  if [ -n "$reader" ] && [ "$reader" != "$2" ]; then
    printf '%s/%s.%s.%s.cursor' "$(_inbox_dir)" "$1" "$2" "$reader"
  else
    printf '%s/%s.%s.cursor' "$(_inbox_dir)" "$1" "$2"
  fi
}

# Every registered workspace, for the console: mailboxes are per workspace and
# the console belongs to none of them, so it drains them all. Output lines are
# prefixed [<ws>] because "a decision from games-orch" means nothing without
# knowing which box it came from.
_inbox_all_ws() { registry_names 2>/dev/null || true; }
# The sweep --all-workspaces makes, plus the mailbox --workspace named beside it
# when the registry does not list it: an orchestrator launched for a workspace
# the registry has not caught up with still reads its home mailbox.
_inbox_every_ws() { # [extra-ws]
  local all; all="$(_inbox_all_ws)"
  [ -n "$all" ] && printf '%s\n' "$all"
  [ -n "${1:-}" ] && ! printf '%s\n' "$all" | grep -qxF "$1" && printf '%s\n' "$1"
  return 0
}

# THE MAILBOX LOCK. Append is atomic enough for one line under O_APPEND, but
# two senders can still interleave partial writes on some filesystems, and a
# look-then-write (a fingerprint roll-up, a prune) must not interleave with
# anyone at all - so every writer runs under a flock on the mailbox file itself
# when flock is available. <cmd> runs with the mailbox open for append on fd 9.
# The lock is the file's INODE: a writer that replaced the mailbox would leave
# a waiting sender appending to the old, unlinked one, so nobody replaces it -
# a rewrite goes in place.
_inbox_with_lock() { # <file> <cmd...>
  local f="$1"; shift
  mkdir -p "$(dirname "$f")"
  # A MIGRATION THAT WAS KILLED HALF WAY (cel inbox migrate) leaves a pending
  # journal; whoever takes the lock next finishes it BEFORE touching the file,
  # so nothing is ever appended to a half-rewritten mailbox. One it cannot
  # finish refuses the operation (status 1), as the Rust lock does: the
  # journal stays for the next lock holder and nothing is written.
  local pend="${f%.jsonl}.migrate.pending"
  if have flock; then
    ( flock 9
      [ ! -f "$pend" ] || _inbox_migrate_resume "$(basename "${f%.jsonl}")" \
        || { printf 'inbox: %s: its unfinished migration could not be finished - nothing written\n' "$f" >&2; exit 1; }
      "$@" ) 9>>"$f"
  else
    [ ! -f "$pend" ] || _inbox_migrate_resume "$(basename "${f%.jsonl}")" \
      || { printf 'inbox: %s: its unfinished migration could not be finished - nothing written\n' "$f" >&2; return 1; }
    "$@" 9>>"$f"
  fi
}

_inbox_append() { # <file> <json-line>
  _inbox_with_lock "$1" _inbox_write_line "$2"
}
_inbox_write_line() { printf '%s\n' "$1" >&9; }  # under _inbox_with_lock

# The id of the OPEN item carrying this condition key, or nothing. Resolved
# items do not count: a condition that came back is news again.
# Any kind: a `status` with an fp rolls up too, though it stays out of
# `cel inbox open` (it asks nobody for anything). Nothing and rc 1 when the
# mailbox does not parse: whether the item is open is unknown.
_inbox_open_fp() { # <ws> <fp> [from] [to]
  local ids; ids="$(_inbox_open_fp_ids "$@")" || return 1
  [ -z "$ids" ] || printf '%s\n' "${ids##*$'\n'}"
}

# EVERY open item carrying the key, oldest first. Roll-up keeps it to one, but
# a mailbox written before roll-up can hold several; whoever takes a condition
# down must take all of them, or the next pass finds the next one.
_inbox_open_fp_ids() { # <ws> <fp> [from] [to]
  local f out; f="$(_inbox_file "$1")"
  [ -f "$f" ] || return 0
  [ -n "${2:-}" ] || return 0
  out="$(jq -r -s --arg fp "$2" --arg from "${3:-}" --arg to "${4:-}" '
    ([.[] | select(.kind == "resolution") | .ref]) as $done
    | .[]
    | select((.fp // "") == $fp)
    | select(.kind != "update" and .kind != "resolution")
    | select($from == "" or .from == $from)
    | select($to == "" or .to == $to)
    | select([.id] | inside($done) | not)
    | (.id // empty)' "$f" 2>/dev/null)" || { _inbox_corrupt "$f"; return 1; }
  [ -z "$out" ] || printf '%s\n' "$out"
}

_inbox_send() { # <to> <message> [--from x] [--workspace w] [--kind k] [--fp key]
  [ $# -ge 2 ] || die "usage: cel inbox send <to> <message> [--from x] [--kind status|escalation] [--fp key]"
  # THE RECIPIENT IS NORMALISED THE SAME WAY IT NORMALISES ITSELF
  # (_inbox_sanitise), so a sender careless about case or length still
  # reaches the mailbox the pane actually reads.
  local to="$1" message="$2"; shift 2
  case "$to" in
    all) ;;                       # the broadcast address, left alone
    # Core's pane is named core but its mailbox is root: a message to the
    # coordinator by its pane name reaches the mailbox it reads.
    core) to=root ;;
    *) to="$(_inbox_sanitise "$to")" ;;
  esac
  local from="" ws="" kind=status fp=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --from) from="$2"; shift 2 ;;
      --workspace) ws="$2"; shift 2 ;;
      --kind) kind="$2"; shift 2 ;;
      --fp) fp="$2"; shift 2 ;;
      *) die "cel inbox send: unknown argument '$1'" ;;
    esac
  done
  # `owner` is mail a person typed via `cel drive send`: the orchestrator
  # should know a person is waiting, not automation.
  case "$kind" in status|escalation|decision|blocked|owner) ;;
    *) die "cel inbox send: --kind must be status, escalation, decision, blocked or owner (got '$kind')";; esac
  # STATUS TO ROOT IS WRITE-ONLY TELEMETRY: progress already lives in durable
  # state (`cel fleet`, the PRs, the dashboard). Mail to root is
  # for something a person must answer, decide or unblock. Warned, not
  # refused, so role files that still do it keep working.
  if [ "$to" = root ] && [ "$kind" = status ]; then
    c_warn "status to root is not read by anyone; the PRs and cel fleet already carry it" >&2
  fi
  ws="$(_inbox_ws "$ws")"
  [ -n "$from" ] || from="$(_inbox_me)"
  # ONE OPEN ITEM PER CONDITION. While an item with this fp is still open, a
  # repeat becomes an update ON it: one new line for the reader (the bell
  # rings once), still one thing to resolve. The lookup and the append hold
  # one mailbox lock, so two senders of one condition cannot both find it
  # absent and open two items.
  _inbox_with_lock "$(_inbox_file "$ws")" _inbox_send_locked "$ws" "$to" "$from" "$kind" "$message" "$fp"
}

_inbox_send_locked() { # <ws> <to> <from> <kind> <message> <fp>  - under _inbox_with_lock
  local ws="$1" to="$2" from="$3" kind="$4" message="$5" fp="$6" id line ref=""
  id="$(date +%s%N)"
  # An unknown roll-up target (a corrupt mailbox, said on stderr) opens a new
  # item rather than dropping the message.
  if [ -n "$fp" ]; then ref="$(_inbox_open_fp "$ws" "$fp" "$from" "$to")" || ref=""; fi
  if [ -n "$ref" ]; then
    line="$(jq -nc --arg id "$id" --arg ts "$(date -Is)" --arg to "$to" --arg from "$from" \
      --arg ref "$ref" --arg msg "$message" \
      '{id: $id, ts: $ts, to: $to, from: $from, kind: "update", ref: $ref, message: $msg}')"
    _inbox_write_line "$line"
    c_ok "rolled up into $ref for $to in $ws" >&2
    printf '%s\n' "$ref"
    return 0
  fi
  line="$(jq -nc --arg id "$id" --arg ts "$(date -Is)" --arg to "$to" --arg from "$from" \
    --arg kind "$kind" --arg msg "$message" --arg cwd "$PWD" \
    --arg pane "${HERDR_PANE_ID:-}" --arg fp "$fp" \
    '{id: $id, ts: $ts, to: $to, from: $from, kind: $kind, message: $msg, cwd: $cwd, pane: $pane}
     | if $fp == "" then . else . + {fp: $fp} end')"
  _inbox_write_line "$line"
  c_ok "queued for $to in $ws" >&2
  printf '%s\n' "$id"
}

_inbox_count() { # [--for who] [--workspace w|--all-workspaces]
  local who="" ws="" every=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --for) who="$(_inbox_sanitise "$2")"; shift 2 ;;
      --workspace) ws="$2"; shift 2 ;;
      --all-workspaces) every=1; shift ;;
      *) die "cel inbox count: unknown argument '$1'" ;;
    esac
  done
  [ -n "$who" ] || who="$(_inbox_me)"
  if [ "$every" -eq 1 ]; then
    # a hook wants ONE number: the operator has one attention, not one per box.
    # A corrupt mailbox adds its floor and makes the status 1; the rest still count.
    local n c total=0 bad=0
    for n in $(_inbox_every_ws "$ws"); do
      c="$(_inbox_count_one "$n" "$who")" || bad=1
      total=$(( total + ${c:-0} ))
    done
    printf '%s\n' "$total"; return "$bad"
  fi
  local wsname
  wsname="$(_inbox_ws_here "$ws")" || { _inbox_no_workspace count; return 2; }
  # STDOUT STAYS A NUMBER. The steward and the hooks do arithmetic on this, so
  # the sentence that tells a human which of the three states they are in goes
  # to stderr beside it rather than into the sum.
  local n rc=0; n="$(_inbox_count_one "$wsname" "$who")" || rc=$?
  printf '%s\n' "$n"
  [ "$rc" -eq 0 ] || return 1
  [ "$n" -eq 0 ] || return 0
  _inbox_empty_report "$wsname" "$who" 0
}

# The unread count on stdout. A mailbox that does not parse still prints a
# NUMBER - the unread items before the first bad line, a floor and not the
# backlog, since callers do arithmetic on it - and returns 1 with the corrupt
# report on stderr: a 0 from a torn first line is not "no mail".
_inbox_count_one() { # <ws> <who>
  local ws="$1" who="$2"
  local f cs out rc=0
  f="$(_inbox_file "$ws")"
  [ -f "$f" ] || { printf '0\n'; return 0; }
  # THE RECIPIENT'S BACKLOG, NOT THE CALLER'S. Three cursors can each prove
  # the mail was read: the recipient's own, the caller's per-reader one (a
  # Monitor that read on the recipient's behalf), and for root the console's.
  # The furthest along wins - ids are fixed-width digits, so string order is
  # time order.
  cs="$(_inbox_cursors_json "$(_inbox_dir)/$ws.$who.cursor" "$(_inbox_cursor "$ws" "$who")" \
          $([ "$who" = root ] && printf '%s' "$(_inbox_dir)/$ws.root.console.cursor"))"
  out="$(jq -c --arg who "$who" --argjson cs "$cs" "$_INBOX_UNREAD_DEF"'
    select(.kind != "resolution") | select(.to == $who or .to == "all") | select(unread($cs))' "$f" 2>/dev/null)" || rc=$?
  if [ -n "$out" ]; then printf '%s\n' "$out" | wc -l | tr -d ' '; else printf '0\n'; fi
  [ "$rc" -eq 0 ] || { _inbox_corrupt "$f"; return 1; }
}

# DECISIONS ARE A LEDGER, NOT A QUEUE. `read` moves a cursor; that is right for
# status traffic and wrong for a question that needs an answer - a per-turn
# read of the latest mail buries an earlier still-open decision under later
# unrelated items, and the recipient never sees it again. So a decision or
# blocker stays OPEN, regardless of the cursor, until a `resolution` record
# names its id. Resolutions are appended (the file is append-only and has
# many writers), never edited in.
_inbox_open() { # [--for who] [--workspace w|--all-workspaces] [--json] [--ranked]
  local who="" ws="" json=0 every=0 ranked=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --for) who="$(_inbox_sanitise "$2")"; shift 2 ;;
      --workspace) ws="$2"; shift 2 ;;
      --all-workspaces) every=1; shift ;;
      --json) json=1; shift ;;
      --ranked) ranked=1; shift ;;
      *) die "cel inbox open: unknown argument '$1'" ;;
    esac
  done
  [ -n "$who" ] || who="$(_inbox_me)"
  # RANKED IS A DIFFERENT QUESTION ABOUT THE SAME MAILBOX: not "what is still
  # open" but "of what I have not read, what needs me now". It runs over the
  # UNREAD set and is a look - the cursor does not move.
  if [ "$ranked" -eq 1 ]; then
    # shellcheck source=lib/triage.sh
    . "${BASH_SOURCE[0]%/*}/triage.sh"
    # One corrupt mailbox does not hide the others' ranked mail; it has said
    # so on stderr, and the status says one could not be answered.
    if [ "$every" -eq 1 ]; then
      local m bad=0
      for m in $(_inbox_every_ws "$ws"); do
        ( triage_render "$m" "$who" "$json" | sed "s/^/[$m] /"; exit "${PIPESTATUS[0]}" ) || bad=1
      done
      return "$bad"
    fi
    triage_render "$(_inbox_ws "$ws")" "$who" "$json"
    return
  fi
  # Everything waiting on one reader, in ONE call: "what is waiting on me" is
  # not a per-workspace question.
  if [ "$every" -eq 1 ]; then
    # One corrupt mailbox does not hide the others' open items; it has said
    # so on stderr, and the status says one could not be answered.
    local n bad=0
    for n in $(_inbox_every_ws "$ws"); do
      ( _inbox_open_one "$n" "$who" "$json" | sed "s/^/[$n] /"; exit "${PIPESTATUS[0]}" ) || bad=1
    done
    return "$bad"
  fi
  _inbox_open_one "$(_inbox_ws "$ws")" "$who" "$json"
}

# The open items for one reader, each carrying how many times its condition has
# been reported (`count`, 1 when it was said once) and when it was last said.
_inbox_open_one() { # <ws> <who> <json>
  local ws="$1" who="$2" json="$3"
  local f; f="$(_inbox_file "$ws")"
  [ -f "$f" ] || return 0
  local items
  items="$(jq -cs --arg who "$who" '
      . as $all
      | ([.[] | select(.kind == "resolution") | .ref]) as $done
      | [ .[] | select(.kind == "decision" or .kind == "blocked")
          | select(.to == $who or .to == "all")
          | select([.id] | inside($done) | not) ]
      | map(.id as $i
            | ([$all[] | select(.kind == "update" and .ref == $i)]) as $u
            | . + {count: (1 + ($u | length)),
                   last_ts: (($u | map(.ts) | max) // .ts)})
      | .[]' "$f" 2>/dev/null)" || { _inbox_corrupt "$f"; return 1; }
  [ -n "$items" ] || return 0
  if [ "$json" -eq 1 ]; then printf '%s\n' "$items"
  else printf '%s\n' "$items" | jq -r 'if (.count // 1) > 1
    then "[\(.id)] \(.ts[0:16]) \(.kind) from \(.from) (\u00d7\(.count), last \(.last_ts[11:16])): \(.message)"
    else "[\(.id)] \(.ts[0:16]) \(.kind) from \(.from): \(.message)" end'; fi
}

# One resolution record, as the line to append. The file is append-only and
# has many writers, so a closed item is a later line naming it, never an edit
# in place.
_inbox_resolution_line() { # <ref> <to> <by>
  jq -nc --arg id "$(date +%s%N)" --arg ts "$(date -Is)" --arg ref "$1" \
    --arg by "$3" --arg to "$2" \
    '{id: $id, ts: $ts, kind: "resolution", ref: $ref, by: $by, to: $to, message: ("resolved by " + $by)}'
}
_inbox_append_resolution() { # <file> <ref> <to> <by>
  _inbox_append "$1" "$(_inbox_resolution_line "$2" "$3" "$4")"
}

# THE COMMAND IS RUST. A library that sends, resolves or looks (the steward,
# gc, serve, decide) calls `cmd_inbox <sub> ...` as it always did; it runs
# the Rust `cel inbox` in a child, so the output and status are the
# command's own and a stale or missing runtime is refused there, not here.
# Shell variables the command reads go along even when the caller set them
# without exporting, as an in-process call would have seen them. The runtime
# is the one built for the checkout this file belongs to, whatever CEL_ROOT
# the caller has moved.
cmd_inbox() {
  (
    local v
    for v in CEL_INBOX_DIR CEL_INBOX_ME CEL_INBOX_WS CEL_ROLE CEL_CORE_DIR CEL_CONSOLE_DIR \
      CEL_REGISTRY CEL_INBOX_NOTIFY CEL_INBOX_WATCH_LOCK_WAIT CEL_WATCH_PARENT_POLL \
      CEL_INBOX_WAIT_MAX CEL_INBOX_WAIT_POLL CEL_INBOX_MIGRATE_FAIL _INBOX_ROSTER_OK _INBOX_ROSTER_HELD; do
      [ -z "${!v+x}" ] || export "${v?}"
    done
    CEL_ROOT="$(cd "${BASH_SOURCE[0]%/*}/.." && pwd)"; export CEL_ROOT
    # shellcheck source=lib/rt.sh
    . "$CEL_ROOT/lib/rt.sh"
    rt_exec inbox "$@"
  )
}

# shellcheck source=lib/inbox-migrate.sh
. "${BASH_SOURCE[0]%/*}/inbox-migrate.sh"
