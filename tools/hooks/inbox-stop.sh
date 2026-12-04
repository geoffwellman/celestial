#!/usr/bin/env bash
# Claude Stop hook: mail arriving during a turn must not be stranded until
# somebody types again. Block completion once with the mail as the continuation
# reason; the turn can act on it, and the next Stop sees an empty mailbox.
set -uo pipefail
CEL_ROOT="${CEL_ROOT:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.." && pwd)}"
[ -x "$CEL_ROOT/bin/cel" ] || exit 0
# Read native input only for managed Rex sessions, and in a sandbox
# (CEL_IN_SANDBOX=1, docs/sandboxes.md "Mail"), where cel-agent wrote this
# file beside claude-idle-mail.py, which reports the state there. Standalone
# inbox behavior stays unchanged; no text is ever typed into an owner's
# pending draft.
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
native_input=""
if [ "${CEL_IN_SANDBOX:-}" = 1 ] || { [ -n "${CEL_REX_RECORD:-}" ] && [ -f "$CEL_REX_RECORD" ]; }; then native_input="$(cat)"; fi
note_state() {
  [ -n "$native_input" ] || return 0
  if [ "${CEL_IN_SANDBOX:-}" = 1 ]; then
    python3 "$here/claude-idle-mail.py" sandbox Stop "$1" <<<"$native_input" >/dev/null 2>&1 || true
  else
    bash "$CEL_ROOT/tools/hooks/claude-session.sh" "$1" <<<"$native_input" || true
  fi
}
args=(inbox read)
[ -z "${CEL_INBOX_ME:-}" ] || args+=(--for "$CEL_INBOX_ME")
[ -z "${CEL_INBOX_WS:-}" ] || args+=(--workspace "$CEL_INBOX_WS")
mail="$("$CEL_ROOT/bin/cel" "${args[@]}" 2>/dev/null)" || mail=""
if [ -z "$mail" ]; then note_state idle; exit 0; fi
note_state working
jq -nc --arg m "$mail" '{decision:"block",reason:("New messages arrived in your celestial inbox while you were working. Act on them before stopping:\n" + $m)}'
