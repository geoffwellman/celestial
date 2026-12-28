#!/usr/bin/env bash
# lib/yaml.sh - YAML read access, cached as JSON. Sourced by workspace.sh,
# registry.sh and profiles.sh; safe to source twice.

# YAML IS READ THROUGH A JSON CACHE. `yq` here is the Python wrapper and every
# call is a Python start, while callers read many fields per run. A file is
# converted once per (content, path) and every accessor then asks jq. The
# expressions are jq expressions already - the wrapper's language is jq's.
#
# A CACHE ENTRY IS PUBLISHED THROUGH A TEMP OF ITS OWN. Subshells and process
# substitutions share $$, so "$out.tmp.$$" is one file for concurrent first
# reads: one rename wins and the rest fail. mktemp beside the entry keeps the
# rename on one filesystem, so it stays atomic. A rename that loses to another
# reader is still a read when the key is the content hash and the entry that
# won is valid JSON: it is the parse of the same text. A `nohash-` key is one
# name for every content, so there the entry standing could be an older
# text's - a lost rename fails the read instead.
# mktemp makes entries 0600 where a redirect used the umask. The cache is
# per user ($XDG_CACHE_HOME, or a private mktemp -d from cel agent start), never
# shared, so owner-only is the right mode.
_yaml_cache_put() { # <out> <fresh> <converter...> - converter's stdout becomes <out>; its failure is this one's status
  local out="$1" fresh="$2" tmp rc=0; shift 2
  tmp="$(mktemp "$out.tmp.XXXXXX" 2>/dev/null)" || return 1
  "$@" > "$tmp" 2>/dev/null || rc=$?
  if [ "$rc" -ne 0 ]; then rm -f "$tmp"; return "$rc"; fi
  mv -f "$tmp" "$out" 2>/dev/null && return 0
  rm -f "$tmp"
  [ -z "$fresh" ] && [ -s "$out" ] && jq -e . "$out" >/dev/null 2>&1
}
# THE SAME TEXT, ONCE PER PROCESS. A path this shell (or the shell it was
# forked from) already converted, whose bytes read the same now, answers with
# the entry it got then - read with builtins, so no hash process is started.
# A different text is converted as below. A long-lived caller (the steward's
# tick) warms it in its own shell so every subshell it starts inherits it.
declare -gA _YAML_MEMO_TEXT=() _YAML_MEMO_OUT=()
_yaml_text() { # <file> <var>: the file's whole text, or fail
  local -n _yt="$2"
  [ -f "$1" ] && [ -r "$1" ] || return 1
  _yt=""
  # a NUL ends `read` early (status 0): such a text is never remembered
  { if IFS= read -r -d '' _yt; then return 1; fi; } < "$1" 2>/dev/null
}
# The memo's answer for a file, into _YAML_MEMO_PATH, with no process: the entry this
# shell remembers, when the text reads the same now and the entry is still there.
# Status 1 when there is none, and the caller converts the file.
_yaml_memo_path() { # <file>
  local before=""
  _YAML_MEMO_PATH=""
  [ -n "$1" ] && [ -n "${_YAML_MEMO_OUT[$1]+x}" ] && _yaml_text "$1" before \
    && [ "$before" = "${_YAML_MEMO_TEXT[$1]}" ] && _yaml_mark "${_YAML_MEMO_OUT[$1]}" \
    && _YAML_MEMO_PATH="${_YAML_MEMO_OUT[$1]}"
}
# _yaml_json <file>: the path of the cached JSON, printed, and left in _YAML_JSON_PATH too, so a caller
# in this shell takes the answer with no subshell (_yaml_pin does).
_yaml_json() { # <file> -> path of the cached JSON
  local f="$1" dir key sum fresh="" before="" after="" mm=""
  if _yaml_memo_path "$f"; then _YAML_JSON_PATH="$_YAML_MEMO_PATH"; printf '%s' "$_YAML_JSON_PATH"; return 0; fi
  _yaml_text "$f" before || before=""
  dir="${CEL_YAML_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/cel/yaml-json}"
  # ANOTHER PROCESS, THE SAME TEXT (b281): a read in a process with no memo of its own (the detached quota refresh, a
  # cel subcommand) takes the entry its text was made under, from a memo file beside the cache. The file holds the
  # entry's path, a newline, and the text; the whole text is compared with the one read now, with builtins only, so
  # an entry is never served for another text. A memo file is written only after a conversion whose text read the same
  # on both sides, and only for a whole path that fits a file name: `memo-%<path>`, which is how gc knows it.
  [[ "$f" == /* ]] && [ "${#f}" -le 200 ] && mm="$dir/memo-${f//\//%}"
  if [ -n "$mm" ] && [ -n "$before" ] && [ -f "$mm" ]; then
    local rec="" ent=""
    { IFS= read -r -d '' rec <"$mm"; } 2>/dev/null || true
    ent="${rec%%$'\n'*}"
    if [ -n "$ent" ] && [ "${rec#*$'\n'}" = "$before" ] && _yaml_mark "$ent"; then
      _YAML_MEMO_TEXT["$f"]="$before" _YAML_MEMO_OUT["$f"]="$ent" # this shell and those it starts need not read it again
      _YAML_JSON_PATH="$ent"; printf '%s' "$ent"; return 0
    fi
  fi
  # THE KEY IS THE TEXT. Inode, mtime and size do not identify it: an in-place
  # edit within one second, or a restored mtime, keeps all three. md5sum reads
  # through a symlink, so editing the target is a new key too.
  key="$(printf '%s' "$f" | cksum | cut -d' ' -f1)"
  if sum="$(md5sum -- "$f" 2>/dev/null)"; then
    key="${sum%% *}-$key"
  else
    # No content hash, no cache: a key that cannot see an edit would serve
    # the old parse forever, so the file is converted on every read.
    key="nohash-$key"; fresh=1
  fi
  local out="$dir/$key.json"
  if [ -n "$fresh" ] || ! _yaml_mark "$out"; then
    mkdir -p "$dir"
    _yaml_cache_put "$out" "$fresh" yq -c . "$f" || return 1
  fi
  # remembered only when the text read the same on both sides of the hash
  if [ -z "$fresh" ] && [ -n "$f" ] && _yaml_text "$f" after && [ "$after" = "$before" ]; then
    _YAML_MEMO_TEXT["$f"]="$after" _YAML_MEMO_OUT["$f"]="$out"
    # a cache that cannot be written costs the next process a hash, never this read
    if [ -n "$mm" ] && [ -n "$after" ]; then _yaml_cache_put "$mm" 1 printf '%s\n%s' "$out" "$after" || true; fi
  fi
  _YAML_JSON_PATH="$out"
  printf '%s' "$out"
}
# A USE WITHOUT A PROCESS. cel gc removes an entry no read has used for a week (rust/crates/cel-gc
# caches.rs). A hit's use is the shell's own read of the entry's first byte: a read of the file, which the
# kernel records as the access time under the mount's rule - relatime updates it once a day, when it is
# older than that; noatime never does, so there an entry is made again once a week, which is harmless.
# No process is started. It fails when the entry is gone (or empty), and the caller makes the entry again.
_yaml_mark() { { read -r -N 1 _yaml_byte <"$1"; } 2>/dev/null; }
# THE ENTRY IS OPENED BEFORE IT IS READ. gc may remove an entry as soon as its path is given out, and a
# reader that then opens the path finds nothing. _yaml_pin <producer> <file> opens the entry the producer
# gives for <file> on a descriptor (_YAML_PIN_FD; its path is _YAML_PIN_PATH): the open keeps the text
# whole, and the read goes on that descriptor. When the entry is gone by then, the producer makes it again
# and the open is tried once more; a second miss returns 1. The caller closes the descriptor.
_yaml_pin() { # <producer> <file>
  local try
  for try in 1 2; do
    # _yaml_json runs in this shell, so a memo hit or a miss starts no subshell; its answer is in
    # _YAML_JSON_PATH, emptied first so that a path left by another file's read is never opened for this one.
    # Any other producer is a command substitution, as before.
    if [ "$1" = _yaml_json ]; then
      _YAML_JSON_PATH=""
      "$1" "$2" >/dev/null || return 1
      _YAML_PIN_PATH="$_YAML_JSON_PATH"
    else
      _YAML_PIN_PATH="$("$1" "$2")" || return 1
    fi
    if { exec {_YAML_PIN_FD}< "$_YAML_PIN_PATH"; } 2>/dev/null; then return 0; fi
  done
  return 1
}
# A READ THAT FAILS IS NOTED (b302, lib/common.sh cel_read_failed). A file that is there and cannot be converted
# is a failed read; a file that is not there is not (an optional overlay). jq's -e statuses 1 and 4 mean "null,
# false or no output" and are answers, not failures; any other status is.
#
# A MISTAKE IN workspace.local.yaml IS NOT A FAILED READ. That file is one login's own, with no CI: a mistake in it
# costs its overrides, never a launch (_ws_effective_json, docs/gateway.md). So its text not being YAML, and jq's
# status 5 (a key of the wrong shape), are not noted; the same file failing for any other reason is.
_yaml_jq_ok() { # <jq status> <file>
  case "$1" in 0|1|4) return 0 ;; 5) [ "${2##*/}" != workspace.local.yaml ] || return 0 ;; esac
  cel_read_failed "$2" "$(cel_read_why "$1")"
}
_yaml_read_failed() { # <file>: a file that is there, and could not be converted
  [ -n "${CEL_READ_NOTE:-}" ] && [ -e "$1" ] || return 0
  if [ "${1##*/}" = workspace.local.yaml ] && _yaml_text_is_wrong "$1"; then return 0; fi
  cel_read_failed "$1" "could not be read or parsed"
}
# The files a merged view is made of, as a refusal names them: a key that is wrong in it may stand in either.
_yaml_ws_shown() { # <wsdir>
  printf '%s/workspace.yaml' "$1"
  [ ! -f "$1/workspace.local.yaml" ] || printf ' with workspace.local.yaml'
}
# yq's status is 1 for a text that is not YAML and for a jq it could not start, so its words are read: the YAML
# parser's own errors say where in the file they are, or that the text does not decode.
_yaml_text_is_wrong() { # <file>
  local said
  said="$(yq -c . "$1" 2>&1 >/dev/null)" && return 1
  case "$said" in *' in "'*'", line '[0-9]*|*' in "'*'", position '[0-9]*|*UnicodeDecodeError:*) return 0 ;; esac
  return 1
}
_yqr() { # <jq args...> <file>   - the shape every read call here already has
  local -a args=("$@"); local file="${args[-1]}"; unset 'args[-1]'
  _yaml_pin _yaml_json "$file" || { _yaml_read_failed "$file"; return 1; }
  local fd="$_YAML_PIN_FD" rc=0
  jq "${args[@]}" <&"$fd" || rc=$?
  exec {fd}<&-
  _yaml_jq_ok "$rc" "$file"
  return "$rc"
}
# THE ONE READER RULE. Every caller that reads a cache entry runs its command through _yaml_with: the entry
# is opened by _yaml_pin (so a removal from then on cannot take it), and the command reads it as /dev/fd/N,
# a descriptor that keeps the text. Where an argument is exactly %FILE% (jq --slurpfile x %FILE%) the path
# goes there; otherwise it is the command's last argument. <producer> is _yaml_json or _ws_effective_json.
# The command's stdout is its own. A command that cannot read its file makes this return non-zero.
_yaml_with() { # <producer> <file> <command...>
  local produce="$1" file="$2" fd rc=0 a placed=0
  local -a argv=()
  shift 2
  _yaml_pin "$produce" "$file" || { _yaml_read_failed "$file"; return 1; }
  fd="$_YAML_PIN_FD"
  for a in "$@"; do
    if [ "$a" = %FILE% ]; then argv+=("/dev/fd/$fd"); placed=1; else argv+=("$a"); fi
  done
  [ "$placed" = 1 ] || argv+=("/dev/fd/$fd")
  "${argv[@]}" || rc=$?
  exec {fd}<&-
  if [ "$rc" -ne 0 ] && [ "$produce" = _ws_effective_json ]; then file="$(_yaml_ws_shown "$file")"; fi
  _yaml_jq_ok "$rc" "$file"
  return "$rc"
}

# A PER-BOX ROLE ROUTE, WITHOUT A SHARED-FILE EDIT. workspace.yaml is shared by
# everyone who clones it, but the product agents only ever get a model
# from role_profiles - so a login without the credential the shared file names
# needs a local override that does not collide with every sync.
#
# workspace.local.yaml, gitignored, sits beside workspace.yaml and is allowed
# to do five things and nothing else: override role_profiles (workspace-level,
# and per products[]/repos[] entry, matched by name), add profiles (or the old worker_profiles),
# override env: keys, say which person this login is (`me: <people id>`,
# lib/workspace.sh ws_me), and turn one product's agent off on this box
# (`products[].orchestrator: manual` - honoured only in that direction, see
# ws_orchestrator_mode). The allowed top-level keys are _WS_LOCAL_KEYS below -
# the merge, doctor and the docs all read that one list.
# It cannot add a repo, change policy, or touch anything a teammate reading
# workspace.yaml would need to know to understand what ships. Local wins,
# nothing else is merged.
_WS_LOCAL_KEYS="role_profiles profiles worker_profiles env products repos me"
# The launch profiles: `profiles:`, and the old `worker_profiles:` key it was
# renamed from (lib/renames.sh), read for one release - `profiles:` wins a
# name both declare. Every reader takes them through this one jq expression.
_WS_PROFILES="((.worker_profiles // {}) + (.profiles // {}))"
_ws_effective_json() { # <wsdir> -> path of the cached, locally-overridden JSON
  local wsdir="$1" base="$1/workspace.yaml" localf="$1/workspace.local.yaml"
  [ -f "$localf" ] || { _yaml_json "$base"; return; }
  local basej localj
  basej="$(_yaml_json "$base")" || return 1
  # A hand-written per-box file with no schema and no CI: a parse error here
  # must not take the shared workspace.yaml down with it. Warn and fall back
  # to base alone, so a typo costs the override, not the whole box's routing.
  # _ws_effective_json's stdout IS its return value (a path), captured by
  # every caller via command substitution - c_warn must go to stderr here or
  # the warning text lands IN the path and every subsequent read breaks too.
  localj="$(_yaml_json "$localf")" || {
    _yaml_read_failed "$localf"
    c_warn "$wsdir/workspace.local.yaml is not valid YAML - ignoring it, using workspace.yaml alone" >&2
    printf '%s' "$basej"; return 0
  }
  # The merge's cache identity is borrowed from the two inputs' own cache
  # keys (already content+path, see _yaml_json) rather than restated here, so
  # it can't drift from that scheme - and, like them, an input converted
  # without a content hash is merged afresh on every read. The merge program
  # itself is part of the identity too (`v5`: profiles, read with the old
  # worker_profiles), so a box updated to a new merge never serves a
  # result the old one wrote for the same two files.
  local dir key out fresh="" deflt="" fb fl
  dir="${CEL_YAML_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/cel/yaml-json}"
  key="${localj##*/}" out="${basej##*/}"
  key="merged-v5-${out%.json}-${key%.json}"
  # The built-in orchestrator default (lib/workspace.sh), when loaded: the
  # guard below needs the committed answer from every level.
  command -v ws_orchestrators_default >/dev/null 2>&1 && deflt="$(ws_orchestrators_default)"
  out="$dir/$key.json"
  [[ "$key" == *nohash-* ]] && fresh=1
  if [ -n "$fresh" ] || ! _yaml_mark "$out"; then
    mkdir -p "$dir"
    # THE MERGE READS ITS TWO INPUTS THROUGH DESCRIPTORS (_yaml_pin): gc may remove either entry at any
    # moment, and an open descriptor keeps its text whole while the merge reads it.
    _yaml_pin _yaml_json "$base" || return 1
    fb="$_YAML_PIN_FD"
    _yaml_pin _yaml_json "$localf" || { exec {fb}<&-; _yaml_read_failed "$localf"; return 1; }
    fl="$_YAML_PIN_FD"
    _yaml_cache_put "$out" "$fresh" jq -s --arg deflt "$deflt" '
      .[0] as $b | .[1] as $l |
      ($b.layout | if type == "object" then (.orchestrators // "") else "" end) as $lay |
      ($l.role_profiles // {}) as $lrp |
      ($l.products // []) as $lprod |
      ($l.repos // []) as $lrepo |
      def local_role_profiles($name; $list):
        first($list[] | select(.name == $name) | .role_profiles // {}) // {};
      $b
      # role_profiles values are scalars (a role name -> a profile name), so
      # `*` degrades to right-wins per key: local overrides one role and
      # leaves the rest of the base binding untouched.
      | .role_profiles = (($b.role_profiles // {}) * $lrp)
      # profiles values are OBJECTS. `*` would field-merge a same-named
      # profile instead of replacing it, so a local override could inherit
      # the base profile'"'"'s `via: gateway`, `fallback:` or `thinking:` - the
      # exact shared-credential route this file exists to let a login avoid.
      # `+` replaces the whole profile body when the name collides.
      | .profiles = (($b | ((.worker_profiles // {}) + (.profiles // {}))) + ($l | ((.worker_profiles // {}) + (.profiles // {}))))
      | del(.worker_profiles)
      # env: is per-box (a TMPDIR on this disk, a proxy on that network), so
      # local keys win one by one. Secrets still belong in env.local.
      | .env = (($b.env // {}) + ($l.env // {}))
      | .products = (($b.products // []) | map(
          . as $p | local_role_profiles($p.name; $lprod) as $o |
          (if ($o | length) > 0 then $p + {role_profiles: (($p.role_profiles // {}) * $o)} else $p end)
          # ONE WAY ONLY: a local `orchestrator: manual` turns this box'"'"'s
          # agent off; nothing local can turn one ON (a local auto is dropped
          # here and named by cel doctor), and a committed `none` - from the
          # product, the layout or the default - is already stronger and is
          # never relabelled (the resolver is ws_orchestrator_mode).
          | (($p.orchestrator // "") as $own
             | if ($own | IN("auto", "manual", "none")) then $own
               elif ($lay | IN("auto", "manual", "none")) then $lay else $deflt end) as $committed
          | if (first($lprod[] | select(.name == $p.name) | .orchestrator) // null) == "manual"
               and $committed != "none"
            then .orchestrator = "manual" else . end))
      | .repos = (($b.repos // []) | map(
          . as $r | local_role_profiles($r.name; $lrepo) as $o |
          if ($o | length) > 0 then $r + {role_profiles: (($r.role_profiles // {}) * $o)} else $r end))
      # me: is per login by definition. A committed one would name the same
      # person on every teammate'"'"'s box, so only the local file'"'"'s counts.
      | (if $l.me != null then .me = $l.me else del(.me) end)
    ' /dev/fd/"$fb" /dev/fd/"$fl" || {
      # jq's 5 is the file's own mistake; any other status is a merge that could not be made (no -e here, so 1 is one)
      local mrc=$?; [ "$mrc" -eq 5 ] || cel_read_failed "$localf" "$(cel_read_why "$mrc")"
      exec {fb}<&- {fl}<&-
      # Valid YAML of the wrong shape (`role_profiles: []`) fails the merge;
      # like a parse error, it costs the override, not the box's routing.
      c_warn "$wsdir/workspace.local.yaml does not merge (a key has the wrong type) - ignoring it, using workspace.yaml alone" >&2
      printf '%s' "$basej"; return 0
    }
    exec {fb}<&- {fl}<&-
  fi
  printf '%s' "$out"
}
# THE LIST EDITORS (tools/yaml/listedit.py). workspace.yaml is hand-written and commented, so a key's list is
# changed on its lines, never through a YAML round-trip (which deletes every comment). The helper reads the
# list the file holds, refuses what it cannot prove (CRLF, multi-line flow, flow items, quoted keys), and
# writes only after it has proved the result: the data with only that key changed, every comment kept, every
# changed line inside the key. Exit 0 written or unchanged, 1 refused (the reason is on stderr), 3 not found.
_YAML_LISTEDIT="${BASH_SOURCE[0]%/*}/../tools/yaml/listedit.py"
_yaml_set_item_key() { # <file> <section> <item> <key> <json list>
  python3 "$_YAML_LISTEDIT" "$1" "$2" "$3" "$4" "$5"
}
_yaml_set_top_key() { # <file> <key> <json list>
  python3 "$_YAML_LISTEDIT" "$1" - - "$2" "$3"
}
_yqr_ws() { # <jq args...> <wsdir>   - _yqr, but over the merged local view
  local -a args=("$@"); local wsdir="${args[-1]}"; unset 'args[-1]'
  _yaml_pin _ws_effective_json "$wsdir" || { _yaml_read_failed "$wsdir/workspace.yaml"; return 1; }
  local fd="$_YAML_PIN_FD" rc=0
  jq "${args[@]}" <&"$fd" || rc=$?
  exec {fd}<&-
  [ "$rc" -eq 0 ] || _yaml_jq_ok "$rc" "$(_yaml_ws_shown "$wsdir")"
  return "$rc"
}
