# shellcheck shell=bash
# OLD COMMAND NAMES KEEP WORKING FOR ONE RELEASE, WITH A WARNING.
#
# One row per old spelling, "<old words>=<new words>": the first one, two or
# three words of a `cel` command line as they were, and what they are now. bin/cel
# looks the line up before it dispatches; on a hit it says, once on stderr,
#   cel budget is now cel box budget (old name works until v0.7)
# and runs the new command with the rest of the arguments - same output, same
# exit code. An agent sees the warning in its tool output and learns the new
# word; one still running on old instructions keeps working.
#
# THE SAME TABLE IS THE GUARD'S (lib/guard.sh _guard_normalise): it rewrites
# an old spelling to the new one before any rule reads the command, so every
# rule names only the new words and still judges the old spelling - exactly
# the command bin/cel will run. tests/lib/docs_commands.py reads it too: the
# docs show the new names, and an old one only on a line that says "renamed".
#
# The longest row wins: `cel forge pr create` is `cel pr open`, `cel forge pr
# view` is `cel pr view`, `cel forge` alone is `cel pr`. A row's new words
# never start with an old spelling: the rewrite happens once - which is why
# `cel spike <name>` (now `cel spike new <name>`) is not a row: bin/cel's spike
# arm says the same warning itself when the word after spike is not a verb.
#
# Next release the rows flip from "warn and run" to "refuse with the new
# name"; the release after that deletes them.
#
# Pure data and two small functions, sourced by the guard hook: no other
# library, nothing slow.
[ -n "${_CEL_RENAMES:-}" ] && return 0
_CEL_RENAMES=1

CEL_RENAMES_UNTIL=v0.7
CEL_RENAMES=(
  "host=box"
  "build-slot=box build-slot"
  "budget=box budget"
  "watchdog=steward guard"
  "forge pr create=pr open"
  "forge pr=pr"
  "forge run=ci"
  "forge repo=repo info"
  "forge whoami=repo whoami"
  "forge=pr"
  "solo review=pr review"
  "solo land=pr land"
  "solo approvals=pr approvals"
  "solo=pr"
  "run=agent start"
  "core=agent start core"
  "sessions note=agent note"
  "sessions retire-reviewer=agent stop reviewer"
  "sessions rex-upgrade=agent rex-upgrade"
  "sessions owed=agent owed"
  "sessions=agent list"
  "agents=agent runtimes"
  "drive list=agent list --orchestrators"
  "drive tail=agent tail"
  "drive send=agent send"
  "drive receipt=inbox receipt"
  "drive=agent"
  "preview=serve preview"
  "promote=spike promote"
)

# Is `cel <w1> [<w2> [<w3>]]` an old spelling? On a hit sets _CEL_RENAME_N
# (how many words it replaces), _CEL_RENAME_OLD and _CEL_RENAME_NEW, and
# returns 0. Three words are tried first, then two, then one.
cel_rename_lookup() { # <w1> [<w2> [<w3>]]
  local e n key
  for n in 3 2 1; do
    case $n in
      3) key="${1-} ${2-} ${3-}" ;;
      2) key="${1-} ${2-}" ;;
      1) key="${1-}" ;;
    esac
    for e in "${CEL_RENAMES[@]}"; do
      [ "${e%%=*}" = "$key" ] || continue
      _CEL_RENAME_N=$n _CEL_RENAME_OLD="${e%%=*}" _CEL_RENAME_NEW="${e#*=}"
      return 0
    done
  done
  return 1
}

# CEL_BOX_<NAME>, else CEL_HOST_<NAME> (the one-day-old `host` spelling, read
# until CEL_RENAMES_UNTIL): its value, and 0 when either is set (even to the
# empty string); 1 when neither is.
cel_box_env() { # <NAME>
  local n="CEL_BOX_$1" o="CEL_HOST_$1"
  if [ -n "${!n+x}" ]; then printf '%s' "${!n}"; return 0; fi
  if [ -n "${!o+x}" ]; then printf '%s' "${!o}"; return 0; fi
  return 1
}
