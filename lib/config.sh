# shellcheck shell=bash
# The box-level config file: `~/.local/share/cel/config.yaml`, one section per
# subject (`classifier:`, `update:`), a section then indented keys.
#
# The file can hold a provider key (`classifier.key`), so anything that
# CREATES it creates it 0600. A config file holding `key:` that is
# world-readable is an API key readable by every process on a box that runs
# other people's agents.
[ -n "${_CEL_CONFIG:-}" ] && return 0
_CEL_CONFIG=1

cel_config_file() { printf '%s' "${CEL_CONFIG_FILE:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/config.yaml}"; }

# The awk both section writers below read the file with: one definition, so they cannot disagree. key_of is the key a line
# names, quoted or bare; indent_of is its leading whitespace. A key is compared with == as text, never as a pattern, so a
# dotted key is one key: planeXscout is not plane.scout.
_CFG_AWK_KEYS='
function indent_of(line,   s) { s = line; sub(/[^ \t].*$/, "", s); return s }
function key_of(line,   rest, q, end) {
  rest = line; sub(/^[ \t]+/, "", rest)
  q = substr(rest, 1, 1)
  if (q == "\"" || q == sprintf("%c", 39)) {
    rest = substr(rest, 2); end = index(rest, q)
    return end ? substr(rest, 1, end - 1) : ""
  }
  end = index(rest, ":")
  return end ? substr(rest, 1, end - 1) : ""
}
'

# PARSED ONCE, KEPT IN MEMORY ONLY (b263). `yq` is a Python start, and one
# steward pass read this file some fifty times. A long-lived caller (the
# steward's tick, a quota read) warms it in its own shell, and every subshell
# started from there inherits the parse. It answers only while the file's text
# is the one that was parsed; else, or unwarmed, a read asks yq as before. The
# parse is never written to disk: the file can hold a provider key, and a copy
# would outlive the key's removal.
_CEL_CONFIG_AT="" _CEL_CONFIG_TEXT="" _CEL_CONFIG_JSON=""
_cel_config_text() { # <file> <var>: the whole text, by builtins; fails on a NUL
  local -n _cct="$2"
  _cct=""
  { if IFS= read -r -d '' _cct; then return 1; fi; } <"$1" 2>/dev/null
}
cel_config_warm() {
  local f before="" after="" json
  f="$(cel_config_file)"
  _CEL_CONFIG_AT=""
  [ -f "$f" ] && _cel_config_text "$f" before && json="$(yq -c . "$f" 2>/dev/null)" || return 0
  _cel_config_text "$f" after && [ "$after" = "$before" ] || return 0
  _CEL_CONFIG_AT="$f" _CEL_CONFIG_TEXT="$before" _CEL_CONFIG_JSON="$json"
}
# A failed read of a file that is there is noted for a launch (b302, lib/common.sh cel_read_failed): a file that is
# not there is no failure, and every reader here takes its answer with no -e, so any status but 0 is one.
cel_config_yq() { # <flag> <program> <the config file>: what `yq` prints for it
  local now="" rc=0
  if [ -n "$_CEL_CONFIG_AT" ] && [ "$3" = "$_CEL_CONFIG_AT" ] && _cel_config_text "$3" now && [ "$now" = "$_CEL_CONFIG_TEXT" ]; then
    printf '%s\n' "$_CEL_CONFIG_JSON" | jq "$1" "$2" || rc=$?
  else
    yq "$1" "$2" "$3" || rc=$?
  fi
  [ "$rc" -eq 0 ] || { [ ! -e "$3" ] || cel_read_failed "$3" "$(cel_read_why "$rc")"; }
  return "$rc"
}

# Empty when the file, the section or the key is absent - callers pick their
# own default rather than being handed the word "null".
cel_config_get() { # <section> <key>
  local f v
  f="$(cel_config_file)"
  [ -f "$f" ] || return 0
  v="$(cel_config_yq -r ".$1.$2 // \"\"" "$f" 2>/dev/null || true)"
  [ "$v" = null ] && v=""
  printf '%s' "$v"
  return 0
}

# The key's value as compact JSON, for a key that holds a list or a map:
# empty when the file, the section or the key is absent; rc 1 when the file
# is there but yq cannot read it.
cel_config_get_json() { # <section> <key>
  local f
  f="$(cel_config_file)"
  [ -f "$f" ] || return 0
  cel_config_yq -c ".$1.$2 // empty" "$f" 2>/dev/null
}

# Rewrites one key in place and leaves every other section alone: the
# classifier's provider and key live in this file too, and a writer that
# rebuilt the whole document from yq would drop the comments and reorder the
# sections of a file a human maintains by hand. The read, the rewrite and the
# rename all happen under an flock on "<file>.lock", so two writers (a channel
# switch and the reconcile pass's section copy) never lose each other's edit.
# Non-zero when the write fails.
cel_config_set() { # <section> <key> <value>
  local f dir
  f="$(cel_config_file)"
  dir="$(dirname "$f")"
  mkdir -p "$dir" || return 1
  (
    flock -x 9 || exit 1
    if [ ! -f "$f" ]; then
      (umask 077; printf '%s:\n  %s: %s\n' "$1" "$2" "$3" >"$f") || exit 1
      chmod 600 "$f"
      exit 0
    fi
    tmp="$(mktemp "$dir/.config.XXXXXX")" || exit 1
    chmod 600 "$tmp"
    # A KEY IS A DIRECT CHILD OF ITS SECTION: a line indented like the section's first key. A deeper line
    # (classifier.router.key_env under classifier:) is another key that happens to end the same way.
    awk -v want="$1" -v key="$2" -v val="$3" "$_CFG_AWK_KEYS"'
      function emit() { if (!done) { printf "%s%s: %s\n", (ind == "" ? "  " : ind), key, val; done = 1 } }
      /^[A-Za-z0-9_.-]+:/ {
        if (insec && !done) emit()
        insec = (index($0, want ":") == 1)
        ind = ""
        if (insec) seen = 1
        print; next
      }
      insec && ind == "" && /^[ \t]+[^ \t#]/ { match($0, /^[ \t]+/); ind = substr($0, 1, RLENGTH) }
      insec && ind != "" && indent_of($0) == ind && key_of($0) == key { emit(); next }
      { print }
      END {
        if (insec && !done) emit()
        else if (!seen) { printf "%s:\n  %s: %s\n", want, key, val }
      }' "$f" >"$tmp" && mv -f "$tmp" "$f" || { rm -f "$tmp"; exit 1; }
    chmod 600 "$f"
  ) 9>"$f.lock"
}

# Removes one key from a section and leaves every other line alone, under the same lock as
# cel_config_set. Nothing when the file, the section or the key is absent. Non-zero when the write fails.
cel_config_unset() { # <section> <key>
  local f dir tmp
  f="$(cel_config_file)"
  [ -f "$f" ] || return 0
  dir="$(dirname "$f")"
  (
    flock -x 9 || exit 1
    tmp="$(mktemp "$dir/.config.XXXXXX")" || exit 1
    chmod 600 "$tmp"
    awk -v want="$1" -v key="$2" "$_CFG_AWK_KEYS"'
      /^[A-Za-z0-9_.-]+:/ { insec = (index($0, want ":") == 1); print; next }
      insec && indent_of($0) != "" && key_of($0) == key { next }
      { print }' "$f" >"$tmp" && mv -f "$tmp" "$f" || { rm -f "$tmp"; exit 1; }
    chmod 600 "$f"
  ) 9>"$f.lock"
}

# Appends a copy of section <from> under the header <to> - its keys and
# comments as they are - and leaves <from> and every other section in place,
# so code that still reads <from> (a rollback to before a section rename)
# keeps working. Nothing when the file or <from> is absent, or when <to>
# already exists holding the same values but for `key` (a provider key is
# settled by cel_config_move_key, not here). Returns 1, writing nothing, when
# both exist and differ (two sections are not merged by guessing which key
# wins); 2 when the write fails. Under the same lock as cel_config_set.
cel_config_copy_section() { # <from> <to>
  local f dir
  f="$(cel_config_file)"
  [ -f "$f" ] || return 0
  dir="$(dirname "$f")"
  (
    flock -x 9 || exit 2
    [ -f "$f" ] || exit 0
    grep -q "^$1:" "$f" || exit 0
    if grep -q "^$2:" "$f"; then
      [ "$(yq -c ".$1 | del(.key)" "$f" 2>/dev/null)" = "$(yq -c ".$2 | del(.key)" "$f" 2>/dev/null)" ] && exit 0
      exit 1
    fi
    tmp="$(mktemp "$dir/.config.XXXXXX")" || exit 2
    chmod 600 "$tmp"
    { cat "$f"
      awk -v from="$1:" -v to="$2:" '
        /^[A-Za-z0-9_.-]+:/ { insec = (index($0, from) == 1); if (insec) $0 = to substr($0, length(from) + 1) }
        insec { print }' "$f"
    } >"$tmp" && mv -f "$tmp" "$f" || { rm -f "$tmp"; exit 2; }
    chmod 600 "$f"
  ) 9>"$f.lock"
}

# THE ONE COPY OF A PROVIDER KEY. After cel_config_copy_section has copied
# <from> to <to>, <key> may sit in both sections. It is written into <to> when
# <to> has none, then removed from <from>, all under the lock cel_config_set
# takes, so the secret lives in one place. A <to> that already holds the same
# value is simply cleared from <from>; a different value is left alone in both
# (rc 1, and no value is printed). rc 0 when moved or nothing to move, 2 when a
# write fails. A crash between the two writes leaves two copies, never none.
cel_config_move_key() { # <from> <to> <key>
  local f dir fv tv tmp
  f="$(cel_config_file)"
  [ -f "$f" ] || return 0
  dir="$(dirname "$f")"
  (
    flock -x 9 || exit 2
    [ -f "$f" ] || exit 0
    fv="$(yq -r ".$1.$3 // \"\"" "$f" 2>/dev/null)" || exit 2
    [ -n "$fv" ] && [ "$fv" != null ] || exit 0
    tv="$(yq -r ".$2.$3 // \"\"" "$f" 2>/dev/null)" || exit 2
    [ "$tv" = null ] && tv=""
    [ -z "$tv" ] || [ "$tv" = "$fv" ] || exit 1
    if [ -z "$tv" ]; then
      tmp="$(mktemp "$dir/.config.XXXXXX")" || exit 2
      chmod 600 "$tmp"
      cel_config_section_rewrite "$2" "$(printf 'S\t%s\t%s' "$3" "$(yq -c ".$1.$3" "$f")")" >"$tmp" \
        && mv -f "$tmp" "$f" || { rm -f "$tmp"; exit 2; }
      chmod 600 "$f"
    fi
    tmp="$(mktemp "$dir/.config.XXXXXX")" || exit 2
    chmod 600 "$tmp"
    cel_config_section_rewrite "$1" "$(printf 'U\t%s' "$3")" >"$tmp" \
      && mv -f "$tmp" "$f" || { rm -f "$tmp"; exit 2; }
    chmod 600 "$f"
  ) 9>"$f.lock"
}

# THE BOX CONFIG WITH ONE SECTION'S KEYS SET OR REMOVED, printed and not
# written: the caller writes it, under the same lock cel_config_set takes, once
# its candidate has passed the check it needs (cel gateway pools set). Each op
# is "S<TAB><key><TAB><yaml value>" - the key is replaced by that value, a block
# value and the lines under the old key with it, or added to the section when
# absent - or "U<TAB><key>", which removes the key and the lines under it.
# Every other line is printed exactly as it was, so the other sections, their
# comments and their order are kept. cel_config_set cannot do either: it
# replaces one line and leaves a block's lines behind, and cannot remove a key.
cel_config_section_rewrite() { # <section> <op>... -> the rewritten file, on stdout
  local f in=/dev/null ops="" o
  f="$(cel_config_file)"
  [ ! -e "$f" ] || in="$f"
  for o in "${@:2}"; do ops="$ops$o"$'\n'; done
  CEL_CFG_SECTION="$1" CEL_CFG_OPS="$ops" awk '
    function ind(s) { match(s, /^[ \t]*/); return RLENGTH }
    function emit_missing(   i, k) {
      for (i = 1; i <= m; i++) { k = order[i]; if (!(k in done)) { printf "  %s: %s\n", k, want[k]; done[k] = 1 } }
    }
    BEGIN {
      sec = ENVIRON["CEL_CFG_SECTION"]
      n = split(ENVIRON["CEL_CFG_OPS"], ops, "\n")
      for (i = 1; i <= n; i++) {
        if (ops[i] == "") continue
        split(ops[i], f, "\t")
        if (f[1] == "S") { if (!(f[2] in want)) order[++m] = f[2]; want[f[2]] = f[3]; delete drop[f[2]] }
        else if (f[1] == "U") { drop[f[2]] = 1; delete want[f[2]] }
      }
      skip = -1
    }
    skip >= 0 && $0 ~ /[^ \t]/ && ind($0) > skip { next }
    { skip = -1 }
    /^[A-Za-z0-9_.-]+:/ {
      if (insec) emit_missing()
      insec = (index($0, sec ":") == 1)
      if (insec) seensec = 1
      print; next
    }
    insec && match($0, /^[ \t]+[A-Za-z0-9_.-]+:/) {
      line = $0; key = substr(line, RSTART, RLENGTH); sub(/^[ \t]+/, "", key); sub(/:$/, "", key)
      if (key in want) {
        lead = line; sub(/[^ \t].*$/, "", lead)
        printf "%s%s: %s\n", lead, key, want[key]; done[key] = 1; skip = ind(line); next
      }
      if (key in drop) { skip = ind(line); next }
      print; next
    }
    { print }
    END {
      if (insec) emit_missing()
      if (!seensec && m > 0) { printf "%s:\n", sec; emit_missing() }
    }' "$in" || return 1
}
