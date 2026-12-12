# shellcheck shell=bash
# MAIL IS RECORDED, A LOOK IS THE INBOX'S OWN. A fixture that watches what a
# library sends (a steward nudge, a sweep's note) has cmd_inbox's send and
# resolve write their arguments as one line to <file> instead; every look -
# where a mailbox is, the open items of a condition, the counts - is the real
# `cel inbox`'s answer, so a library that reads a mailbox (decide's open
# cards, the steward's open conditions) reads the fixture's. The runtime it
# needs is installed for it (tests/lib/rt-fixture.sh).
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
mail_record_to() { # <file>
  rt_fixture_install || return 1
  declare -F _real_cmd_inbox >/dev/null || eval "$(declare -f cmd_inbox | sed '1s/^cmd_inbox /_real_cmd_inbox /')"
  _MAIL_RECORD="$1"
  cmd_inbox() { case "$1" in send|resolve) printf '%s\n' "$*" >> "$_MAIL_RECORD" ;; *) _real_cmd_inbox "$@" ;; esac; }
}
