# shellcheck shell=bash
# A day's risk-checkpoint card as tools/checkpoint/labels.py card reads it:
# 25 calls on bundle's widget repo from 2026-12-07, all merged unchanged - 6
# the check would have blocked, 10 it would have asked about, 9 it would have
# let through - each with its PR's title, the rules that fired and a head
# that looks like a real one. Shared by the labels tests and the dashboard's.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
_ck_card25() { # [day] -> labels.py card input
  jq -nc --arg day "${1:-2026-12-08}" '
    ["Steward moves its unit root to a slice of its own", "Dashboard shows the box load on the home screen",
     "Invoice export keeps the currency of every line it writes out to the file", "Deploy script waits for the health probe",
     "Agent rules say who may merge", "Settings page gets a dark scheme",
     "Suite runner frees its lock when the results cannot be written", "Inbox watcher starts again after a reboot",
     "Sandbox resumes only when its owner asks", "Reviewer reads the newest head",
     "Backlog shows the builder of an item", "Talk screen keeps the last answer on a reload of the page in the browser",
     "Quota read survives a stale token", "Pages server binds the tailnet address",
     "Update restarts the dashboard once", "Guard allows a read of the registry",
     "Doctor names the missing tool", "Changelog fragments keep their headings",
     "Readme screenshot is taken from fixtures", "Release notes list the fixes first",
     "Help text names the workspace flag", "Typo in the steward log line",
     "Docs explain the offload queue", "Colour of the idle badge", "Spelling of a heading in the pages index"] as $titles
    | [["ship-rules", "the risk map, the checkpoint'"'"'s rules, agent rules, role definitions"],
       ["ui-no-qa", "UI paths changed and no QA result"], ["money-invoices", "invoices, receipts, financial reports"],
       ["ship-infra", "pipeline, deploy scripts, infrastructure, DNS"], ["ship-tests", "tests removed, skipped or weakened"]] as $rules
    | {product: "bundle", day: $day, calls: [range(0; 25) as $i | (401 + $i) as $n
        | ("c0ffee\($n)d00d\($n * 7)beef\($n)feed\($n * 3)ace0123456789abcdef"[0:40]) as $head
        | (if $i < 6 then "block" elif $i < 16 then "ask" else "land" end) as $call
        | {id: "widget#\($n)@\($head)", repo: "widget", pr: $n, head: $head, call: $call,
           score: (if $call == "land" then 5 elif $call == "ask" then 30 else 65 end),
           floors: (if $call == "land" or $i % 4 == 3 then []
                    else [$rules[$i % 5], $rules[($i + 1) % 5]][0:(1 + $i % 2)] | map({case: .[0], title: .[1]}) end),
           signals: (if $call == "land" then [] else ["untested-area", "changed-lines"] end),
           title: $titles[$i], day: "2026-12-07", again: false, outcome: "land", happened: "landed unchanged"}]}'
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
