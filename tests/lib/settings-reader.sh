# shellcheck shell=bash
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
# The settings test's plumbing. It runs a registry row's reader the way cel runs it, and adapts the answer to the feed's
# shape. It reads nothing itself: every answer comes from a function of cel's own libraries. The adapter only turns a
# status into true or false, lines into set or nothing, a member check into the name, and a tail of lines into a list.

# Loads cel's libraries the way the settings screen does, so every reader the registry names is defined.
_st_load_libs() {
  local lib
  for lib in common config yaml workspace registry decide gateway boxguard budget fleet rex update dash triage checkpoint run \
      profiles backlog review-policy offload daytona-keys services; do
    [ -f "$CEL_ROOT/lib/$lib.sh" ] && . "$CEL_ROOT/lib/$lib.sh"
  done
}

# <kind> <reader words> <wsdir> <product> <repo> -> the answer as the feed shows it. The reader's placeholders are filled
# first. Kinds: value (the reader's text), status (its exit status: true or false), lines (set when it prints anything),
# member (the place's own name when the reader lists it), lines_tail (every line after the first, joined as the feed
# joins a list). A reader the libraries do not define is an error, named on stderr.
_st_read_row() {
  local kind="$1" rdr="$2" ws="$3" p="$4" r="$5" out i name
  local -a w=()
  read -r -a w <<<"$rdr"
  [ "${#w[@]}" -gt 0 ] || return 1
  for i in "${!w[@]}"; do
    w[i]="${w[i]//\{ws\}/$ws}"
    w[i]="${w[i]//\{product\}/$p}"
    w[i]="${w[i]//\{repo\}/$r}"
  done
  declare -F "${w[0]}" >/dev/null || { printf 'no reader %s\n' "${w[0]}" >&2; return 127; }
  case "$kind" in
    status)
      if "${w[@]}" >/dev/null 2>&1; then printf true; else printf false; fi ;;
    value)
      # a reader may answer `value<TAB>source`; the feed's value is the part before the tab
      out="$("${w[@]}" 2>/dev/null)"
      # a reader refuses a value it cannot take with a ✗ message: the feed shows that value as invalid
      # the reader names the value it refused: "(got: <value>)"; the feed shows that text with the value in force
      case "$out" in *✗*) raw="$(sed -n 's/.*(got: \(.*\))[[:space:]]*$/\1/p' <<<"$out")"; printf 'INVALID:%s' "$raw"; return 0 ;; esac
      printf '%s' "${out%%$'\t'*}" ;;
    lines)
      out="$("${w[@]}" 2>/dev/null)" && [ -n "$out" ] && printf set ;;
    member)
      name="${p:-$r}"
      out="$("${w[@]}" 2>/dev/null)" && grep -qxF -- "$name" <<<"$out" && printf '%s' "$name" ;;
    names)
      "${w[@]}" 2>/dev/null ;;
    lines_tail)
      out="$("${w[@]}" 2>/dev/null)" && tail -n +2 <<<"$out" | awk 'NF { printf "%s%s", (n++ ? ", " : ""), $0 }' ;;
    *) printf 'no kind %s\n' "$kind" >&2; return 1 ;;
  esac
}
