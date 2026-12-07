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

# Empty when the file, the section or the key is absent - callers pick their
# own default rather than being handed the word "null".
cel_config_get() { # <section> <key>
  local f v
  f="$(cel_config_file)"
  [ -f "$f" ] || return 0
  v="$(yq -r ".$1.$2 // \"\"" "$f" 2>/dev/null || true)"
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
  yq -c ".$1.$2 // empty" "$f" 2>/dev/null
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
    awk -v want="$1" -v key="$2" -v val="$3" '
      function emit() { if (!done) { printf "  %s: %s\n", key, val; done = 1 } }
      /^[A-Za-z0-9_.-]+:/ {
        if (insec && !done) emit()
        insec = (index($0, want ":") == 1)
        if (insec) seen = 1
        print; next
      }
      insec && $0 ~ ("^[ \t]+" key ":") { emit(); next }
      { print }
      END {
        if (insec && !done) emit()
        else if (!seen) { printf "%s:\n  %s: %s\n", want, key, val }
      }' "$f" >"$tmp" && mv -f "$tmp" "$f" || { rm -f "$tmp"; exit 1; }
    chmod 600 "$f"
  ) 9>"$f.lock"
}

# Appends a copy of section <from> under the header <to> - its keys and
# comments as they are - and leaves <from> and every other section in place,
# so code that still reads <from> (a rollback to before a section rename)
# keeps working. Nothing when the file or <from> is absent, or when <to>
# already exists holding the same values. Returns 1, writing nothing, when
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
      [ "$(yq -c ".$1" "$f" 2>/dev/null)" = "$(yq -c ".$2" "$f" 2>/dev/null)" ] && exit 0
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
