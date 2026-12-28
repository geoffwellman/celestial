# shellcheck shell=bash
# cel talk - the answering side of a voice talk (docs/talk.md). The
# dashboard's Talk screen hands a talk to the agent the owner chose to talk
# to - <product>-lead, <product>-orch or core - and keeps its transcript in
# that agent's folder for the product,
# <ws>/.cel/products/<p>/<lead|orchestrator|core>/talks/
# <date>-<id>.md. That agent, and no other, answers it here. The answer is
# kept beside the transcript as <date>-<id>.reply.json, which the Talk screen
# shows for that talk, and the owner is told by one routine notice (kind
# talk, grouped per product), never a question. Every answer, and every word
# that the agent has started (--working), is also one line in
# <date>-<id>.replies.jsonl: while the talk is still open the dashboard puts
# those to its voice, in order, and the voice says them (docs/talk.md, "Live").
[ -n "${_CEL_TALK:-}" ] && return 0
_CEL_TALK=1
. "$CEL_ROOT/lib/backlog.sh"

_talk_usage() {
  cat <<'EOF'
cel talk - a voice talk with a product's lead, its orchestrator or core (the dashboard's Talk screen)

  cel talk reply <talk-id> (--text T | --file f | --working T) [--product p] [--workspace w]
      the answer to a talk, from the agent the owner talked to. A product's
      lead says what it added from the drafts, where they rank, what it left
      out and why; its orchestrator and core say what they did with what he
      asked, what they passed on and to whom, and what they left. Kept beside
      the talk's transcript, shown on the Talk screen for that talk, and told
      to the owner as one routine notice. While the talk is still open it is
      spoken to him there, so its first line is one fit to be said aloud. A
      request can reach you during the talk (REQUEST ... while he is still
      talking): answer it at once, and if it will take more than a minute say
      first that you have started, in one line, with --working - that is
      spoken too, and is no answer and no notice. Only the agent the talk
      was with answers it: the product's lead seat (as for cel backlog add) a
      talk with the lead, <product>-orch a talk with the orchestrator, core a
      talk with core (it names --workspace and --product, as its TALK
      message does). An answer given after the talk has ended replaces an
      earlier one given after it.
EOF
}

cmd_talk() {
  local verb="${1:-help}"
  [ $# -eq 0 ] || shift
  case "$verb" in
    reply) _talk_reply "$@" ;;
    help|-h|--help) _talk_usage ;;
    *) c_err "cel talk: unknown verb '$verb' (cel talk help)" >&2; return 2 ;;
  esac
}

# WHO A TALK WAS WITH is the folder its transcript is kept in: the dashboard
# writes it under the seat of the agent the owner chose (tools/dash/talk.mjs
# RECIPIENTS), for the product the server found. Only that agent answers.
_TALK_SEATS='lead orchestrator core'

# Core's seat: the box's coordinator, as its launch made it. Not a person's
# own shell, and not another agent - a product's lead or builder included.
_talk_core_seat() { # <talk id>
  local role who="this process carries no agent role"
  role="$(cel_agent_role)"
  [ -z "$role" ] || who="this process is CEL_ROLE=$role"
  [ "$role" = core ] || _backlog_fail "cel talk reply: talk $1 was with core, so only core answers it - $who"
  [ "${CEL_ROLE:-}" = core ] \
    || _backlog_fail "cel talk reply: this process says CEL_ROLE=${CEL_ROLE:-<unset>} but its launch says CEL_ROLE=core - an agent acts as the one it was launched as; nothing recorded"
  cel_launch_identity "cel talk reply"
  _BL_BY=core
}

# The orchestrator's seat: the product's own <product>-orch, as its launch
# made it. Not a lane of the product, not another product's orchestrator,
# not the lead or core, and not a person's own shell.
_talk_orch_seat() { # <wsdir> <product> <talk id>
  local role who="this process carries no agent role"
  role="$(cel_agent_role)"
  [ -z "$role" ] || who="this process is CEL_ROLE=$role"
  case "$role" in
    solo|orchestrator) ;;
    *) _backlog_fail "cel talk reply: talk $3 was with $2-orch, so only $2-orch answers it - $who" ;;
  esac
  _backlog_builder "$1" "$2" "talk reply"
  [ "$_BL_BY" = "$2-orch" ] \
    || _backlog_fail "cel talk reply: talk $3 was with $2-orch, so only $2-orch answers it - this agent is $_BL_BY"
}

_talk_reply() {
  local id="" text="" file="" given=0 kind=reply wsname="" product="" wsdir p dir talk="" seat="" s role out tmp first title said entry
  while [ $# -gt 0 ]; do
    case "$1" in
      --text|--file|--working|--product|--workspace)
        [ $# -ge 2 ] || _backlog_fail "cel talk reply: $1 needs a value"
        case "$1" in
          --text) text="$2"; given=$((given + 1)) ;;
          --file) file="$2"; given=$((given + 1)) ;;
          --working) text="$2"; kind=working; given=$((given + 1)) ;;
          --product) product="$2" ;;
          --workspace) wsname="$2" ;;
        esac
        shift 2 ;;
      -h|--help) _talk_usage; return 0 ;;
      -*) _backlog_fail "cel talk reply: unknown option '$1' (cel talk help)" ;;
      *) [ -z "$id" ] || _backlog_fail "cel talk reply: one talk id, then --text or --file"; id="$1"; shift ;;
    esac
  done
  [[ "$id" =~ ^[0-9a-f]{8}$ ]] || _backlog_fail "cel talk reply: '$id' is not a talk id (eight hex characters, as the TALK message names it)"
  [ "$given" -eq 1 ] || _backlog_fail "cel talk reply: give the answer once, with --text or --file, or say you have started with --working"
  if [ -n "$file" ]; then
    [ -f "$file" ] || _backlog_fail "cel talk reply: no file $file"
    text="$(cat "$file")"
  fi
  text="$(printf '%s' "$text" | sed -e 's/[[:space:]]*$//')"
  [ -n "$text" ] || _backlog_fail "cel talk reply: the answer is empty - nothing was sent"
  [ "${#text}" -le 4000 ] || _backlog_fail "cel talk reply: the answer is ${#text} characters - keep it to 4000, plain English for the owner"
  if [ "$kind" = working ]; then
    [ "${#text}" -le 300 ] && [[ "$text" != *$'\n'* ]] \
      || _backlog_fail "cel talk reply: --working is one line of at most 300 characters, said aloud in the talk - the answer itself goes with --text or --file"
  fi
  wsdir="$(_backlog_wsdir "$wsname" "cel talk reply")" || exit 1
  p="$(_backlog_product "$wsdir" "$product")" || exit 1
  # a product no talk has reached yet has no talks folder: find would fail,
  # and under set -e that would end this without a word
  for s in $_TALK_SEATS; do
    dir="$(_backlog_dir "$wsdir" "$p")/$s/talks"
    [ -d "$dir" ] || continue
    talk="$(find "$dir" -maxdepth 1 -name "*-$id.md" -print -quit)"
    [ -z "$talk" ] || { seat="$s"; break; }
  done
  role="$(cel_agent_role)"
  case "$seat" in
    core) _talk_core_seat "$id" ;;
    orchestrator) _talk_orch_seat "$wsdir" "$p" "$id" ;;
    lead)
      case "$role" in
        core|solo|orchestrator) _backlog_fail "cel talk reply: talk $id was with $p-lead, so only $p's lead seat answers it - this process is CEL_ROLE=$role" ;;
      esac
      _backlog_seat "$wsdir" "$p" "talk reply" ;;
    # no such talk: said below, and only to a caller who holds a seat
    *)
      case "$role" in
        core) ;;
        solo|orchestrator) _backlog_builder "$wsdir" "$p" "talk reply" ;;
        *) _backlog_seat "$wsdir" "$p" "talk reply" ;;
      esac ;;
  esac
  [ -n "$talk" ] || _backlog_fail "cel talk reply: $p has no talk $id (its transcript would be under $(_backlog_dir "$wsdir" "$p"), in lead/talks, orchestrator/talks or core/talks)"
  dir="${talk%/*}"
  # one line per thing said into the talk, in order: what a talk still open speaks
  said="${talk%.md}.replies.jsonl"
  entry="$(jq -cn --arg talk "$id" --arg product "$p" --arg ws "$(ws_name "$wsdir")" --arg to "$seat" --arg by "$_BL_BY" \
    --arg at "$(_backlog_now)" --arg kind "$kind" --arg text "$text" \
    '{talk: $talk, product: $product, ws: $ws, to: $to, by: $by, at: $at, kind: $kind, text: $text}')" \
    || _backlog_fail "cel talk reply: nothing was kept"
  if [ "$kind" = working ]; then
    ( umask 077; printf '%s\n' "$entry" >> "$said" ) || _backlog_fail "cel talk reply: cannot write in $dir"
    c_ok "talk $id: he is told you have started, if the talk is still open; answer it with --text or --file when you have" >&2
    return 0
  fi
  out="${talk%.md}.reply.json"
  tmp="$(mktemp "$dir/.reply.XXXXXX")" || _backlog_fail "cel talk reply: cannot write in $dir"
  jq 'del(.kind)' <<<"$entry" > "$tmp" \
    && chmod 600 "$tmp" && mv -f "$tmp" "$out" || { rm -f "$tmp"; _backlog_fail "cel talk reply: the answer was not kept"; }
  ( umask 077; printf '%s\n' "$entry" >> "$said" ) || _backlog_fail "cel talk reply: the answer is kept and shows on the Talk screen, but could not be put to the talk's voice (cannot write $said)"
  first="$(printf '%s' "$text" | head -1 | cut -c1-120)"
  title="Talk $id ($p): $first"
  if ! "$CEL_ROOT/bin/cel" inbox notice talk --title "$title" --happened "$text" --group-key "talk:$p" \
      --workspace "$(ws_name "$wsdir")" >/dev/null; then
    c_warn "cel talk reply: the answer is kept and shows on the Talk screen, but the owner's notice was not filed (above)" >&2
    return 1
  fi
  c_ok "talk $id answered: it is spoken in the talk if that is still open, shows on the Talk screen, and the owner has a notice" >&2
}
