# shellcheck shell=bash
# A PR's risk-checkpoint question as tools/checkpoint/labels.py ask reads it:
# the check made a call on one PR of bundle's widget repo that merged unchanged
# under two money signals (a sensitive one, so the question is asked), with the
# PR's title and first line and where each signal tripped. Shared by the labels
# tests and the dashboard's and Focus Flow's.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
_ck_ask_input() { # [pr] [title] -> labels.py ask input
  jq -nc --argjson n "${1:-406}" --arg title "${2:-Settings page gets a dark scheme}" '
    ("c0ffee\($n)d00d\($n * 7)beef\($n)feed\($n * 3)ace0123456789abcdef"[0:40]) as $head
    | {call: {id: "widget#\($n)@\($head)", repo: "widget", pr: $n, head: $head, call: "block",
              happened: "landed unchanged", outcome: "land", final: true, t2_cases: [],
              floors: [{case: "money-charge", floor: "ask", evidence: [
                {file: "src/billing/refund.ts", what: "adds stripe: x", line: 41, match: "stripe"},
                {file: "src/log.ts", what: "adds email: x", line: 7, match: "email"}]}]},
       product: "bundle", url: "https://github.com/someone/widget/pull/\($n)", title: $title,
       summary: "Adds a dark colour scheme to the settings page.", why: "sensitive"}'
}
# The owner-facing fields of a card, one text: what must hold no internal word.
_ck_card_reads() { # <card fields JSON>
  jq -r '[.title, .happened, .choice, .if_ignored, (.options[] | .label, .effect)] | join("\n")' <<<"$1"
}
# A PR title written to do harm where the card is shown: a leading dash and
# heading mark, a markdown link, a mention, an escape sequence, code ticks, a
# right-to-left override (U+202E), an image tag, emphasis, a table bar, a
# character entity and a zero-width space (U+200B).
_ck_hostile_title() {
  printf -- '- # [click me](https://evil.example/x) @everyone \033[31mred `code` \xe2\x80\xaetxt.exe <img src=x onerror=alert(1)> **bold** _it_ a|b &#8238; \xe2\x80\x8bend'
}
# 0 when <text> shows none of what that title carries; else says what it shows.
_ck_no_markup() { # <text> <where>
  local bad
  for bad in $'\033' $'\xe2\x80\xae' $'\xe2\x80\x8b' '`' '](' '://' '<img' '@everyone' '**' '_it_' '&#' 'a|b' '[click'; do
    case "$1" in *"$bad"*) printf '%s shows %q from a PR title\n' "$2" "$bad"; return 1 ;; esac
  done
}
