# shellcheck shell=bash
# cel talk - the lead's side of a voice talk (docs/talk.md). The dashboard's
# Talk screen hands a talk to <product>-lead and keeps its transcript in
# <ws>/.cel/products/<p>/lead/talks/<date>-<id>.md; the lead answers it here.
# The answer is kept beside the transcript as <date>-<id>.reply.json, which
# the Talk screen shows for that talk, and the owner is told by one routine
# notice (kind talk, grouped per product), never a question.
[ -n "${_CEL_TALK:-}" ] && return 0
_CEL_TALK=1
. "$CEL_ROOT/lib/backlog.sh"

_talk_usage() {
  cat <<'EOF'
cel talk - a voice talk with a product's lead (the dashboard's Talk screen)

  cel talk reply <talk-id> (--text T | --file f) [--product p] [--workspace w]
      the lead's answer to a talk: what it added from the drafts, where they
      rank, what it left out and why. Kept beside the talk's transcript, shown
      on the Talk screen for that talk, and told to the owner as one routine
      notice. The product's lead seat only, as for cel backlog add. A second
      reply to the same talk replaces the first.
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

_talk_reply() {
  local id="" text="" file="" given=0 wsname="" product="" wsdir p dir talk out tmp first title
  while [ $# -gt 0 ]; do
    case "$1" in
      --text|--file|--product|--workspace)
        [ $# -ge 2 ] || _backlog_fail "cel talk reply: $1 needs a value"
        case "$1" in
          --text) text="$2"; given=$((given + 1)) ;;
          --file) file="$2"; given=$((given + 1)) ;;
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
  [ "$given" -eq 1 ] || _backlog_fail "cel talk reply: give the answer once, with --text or --file"
  if [ -n "$file" ]; then
    [ -f "$file" ] || _backlog_fail "cel talk reply: no file $file"
    text="$(cat "$file")"
  fi
  text="$(printf '%s' "$text" | sed -e 's/[[:space:]]*$//')"
  [ -n "$text" ] || _backlog_fail "cel talk reply: the answer is empty"
  [ "${#text}" -le 4000 ] || _backlog_fail "cel talk reply: the answer is ${#text} characters - keep it to 4000, plain English for the owner"
  wsdir="$(_backlog_wsdir "$wsname")" || exit 1
  p="$(_backlog_product "$wsdir" "$product")" || exit 1
  _backlog_seat "$wsdir" "$p" "talk reply"
  dir="$(_backlog_dir "$wsdir" "$p")/lead/talks"
  # a product no talk has reached yet has no talks folder: find would fail,
  # and under set -e that would end this without a word
  talk=""
  [ ! -d "$dir" ] || talk="$(find "$dir" -maxdepth 1 -name "*-$id.md" -print -quit)"
  [ -n "$talk" ] || _backlog_fail "cel talk reply: $p has no talk $id (its transcript would be in $dir)"
  out="${talk%.md}.reply.json"
  tmp="$(mktemp "$dir/.reply.XXXXXX")" || _backlog_fail "cel talk reply: cannot write in $dir"
  jq -n --arg talk "$id" --arg product "$p" --arg ws "$(ws_name "$wsdir")" --arg by "$_BL_BY" \
    --arg at "$(_backlog_now)" --arg text "$text" \
    '{talk: $talk, product: $product, ws: $ws, by: $by, at: $at, text: $text}' > "$tmp" \
    && chmod 600 "$tmp" && mv -f "$tmp" "$out" || { rm -f "$tmp"; _backlog_fail "cel talk reply: the answer was not kept"; }
  first="$(printf '%s' "$text" | head -1 | cut -c1-120)"
  title="Talk $id ($p): $first"
  if ! "$CEL_ROOT/bin/cel" inbox notice talk --title "$title" --happened "$text" --group-key "talk:$p" \
      --workspace "$(ws_name "$wsdir")" >/dev/null; then
    c_warn "cel talk reply: the answer is kept and shows on the Talk screen, but the owner's notice was not filed (above)" >&2
    return 1
  fi
  c_ok "talk $id answered: it shows on the Talk screen, and the owner has a notice" >&2
}
