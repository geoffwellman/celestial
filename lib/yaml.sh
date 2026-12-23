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
_yaml_cache_put() { # <out> <fresh> <converter...> - converter's stdout becomes <out>
  local out="$1" fresh="$2" tmp; shift 2
  tmp="$(mktemp "$out.tmp.XXXXXX" 2>/dev/null)" || return 1
  if ! "$@" > "$tmp" 2>/dev/null; then rm -f "$tmp"; return 1; fi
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
_yaml_json() { # <file> -> path of the cached JSON
  local f="$1" dir key sum fresh="" before="" after=""
  if [ -n "$f" ] && [ -n "${_YAML_MEMO_OUT[$f]+x}" ] && _yaml_text "$f" before \
    && [ "$before" = "${_YAML_MEMO_TEXT[$f]}" ] && [ -s "${_YAML_MEMO_OUT[$f]}" ]; then
    printf '%s' "${_YAML_MEMO_OUT[$f]}"; return 0
  fi
  _yaml_text "$f" before || before=""
  dir="${CEL_YAML_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/cel/yaml-json}"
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
  if [ -n "$fresh" ] || [ ! -s "$out" ]; then
    mkdir -p "$dir"
    _yaml_cache_put "$out" "$fresh" yq -c . "$f" || return 1
  fi
  # remembered only when the text read the same on both sides of the hash
  if [ -z "$fresh" ] && [ -n "$f" ] && _yaml_text "$f" after && [ "$after" = "$before" ]; then
    _YAML_MEMO_TEXT["$f"]="$after" _YAML_MEMO_OUT["$f"]="$out"
  fi
  printf '%s' "$out"
}
_yqr() { # <jq args...> <file>   - the shape every read call here already has
  local -a args=("$@"); local file="${args[-1]}"; unset 'args[-1]'
  local j; j="$(_yaml_json "$file")" || return 1
  jq "${args[@]}" "$j"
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
  local dir key out fresh="" deflt=""
  dir="${CEL_YAML_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/cel/yaml-json}"
  key="merged-v5-$(basename "$basej" .json)-$(basename "$localj" .json)"
  # The built-in orchestrator default (lib/workspace.sh), when loaded: the
  # guard below needs the committed answer from every level.
  command -v ws_orchestrators_default >/dev/null 2>&1 && deflt="$(ws_orchestrators_default)"
  out="$dir/$key.json"
  [[ "$key" == *nohash-* ]] && fresh=1
  if [ ! -s "$out" ] || [ -n "$fresh" ]; then
    mkdir -p "$dir"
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
    ' "$basej" "$localj" || {
      # Valid YAML of the wrong shape (`role_profiles: []`) fails the merge;
      # like a parse error, it costs the override, not the box's routing.
      c_warn "$wsdir/workspace.local.yaml does not merge (a key has the wrong type) - ignoring it, using workspace.yaml alone" >&2
      printf '%s' "$basej"; return 0
    }
  fi
  printf '%s' "$out"
}
# SET ONE KEY OF ONE ITEM, IN PLACE. workspace.yaml is hand-written and commented, and a round-trip through a
# YAML writer loses every comment and the flow style. So one key is edited in the text: the `- name: <item>`
# line inside the top-level <section> is found, the item's own block is its lines down to the next line at or
# left of its dash, and only that key's lines inside it are replaced (or one is inserted after the name line).
# A list value is written as a block list; an empty list removes the key. A flow-style item (`- { ... }`) is
# refused rather than rewritten. The result must equal the original as data with exactly that one key changed,
# and every line outside the key's own lines must be byte for byte the same, or nothing is written.
# The file is replaced through a temp beside it; a symlink is followed, never replaced. Returns 0 written,
# 3 when the item is not found or is a flow-style item, 1 when the write is refused.
_yaml_set_item_key() { # <file> <section> <item name> <key> <json value> -> 0 written, 3 not found, 1 refused
  local f="$1" sect="$2" name="$3" key="$4" value="$5" tmp snap rc=0
  # an empty item name edits a TOP-LEVEL key of <section>'s own document (the workspace's skills_off)
  [ -n "$name" ] || { _yaml_set_top_key "$f" "$key" "$value"; return; }
  f="$(readlink -f -- "$f")" || return 1
  snap="$(mktemp)" || return 1
  tmp="$(mktemp "$f.cel-set.XXXXXX")" || { rm -f -- "$snap"; return 1; }
  cat -- "$f" > "$snap" || { rm -f -- "$snap" "$tmp"; return 1; }
  local lines
  lines="$(jq -rn --argjson v "$value" '
    if $v == null or $v == [] then "" 
    elif ($v | type) == "array" then ($v | map("- " + tojson) | join("\n"))
    else ($v | tojson) end')" || { rm -f -- "$snap" "$tmp"; return 1; }
  if awk -v sect="$sect" -v name="$name" -v key="$key" -v value="$lines" '
    function ind(s) { match(s, /^ */); return RLENGTH }
    function noise(s) { return s ~ /^[ \t]*$/ || s ~ /^[ \t]*#/ }
    function strip(v) { sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v)
                        if (v ~ /^".*"$/ || v ~ /^\x27.*\x27$/) v = substr(v, 2, length(v) - 2)
                        return v }
    { L[NR] = $0 }
    END {
      insect = 0; s = 0
      for (i = 1; i <= NR; i++) {
        if (!noise(L[i]) && ind(L[i]) == 0 && L[i] !~ /^-/) insect = (L[i] ~ ("^" sect ":[ \t]*(#.*)?$"))
        if (!insect) continue
        if (L[i] ~ /^[ \t]*-[ \t]*\{/ && L[i] ~ ("name:[ \t]*[\"\x27]?" name "[\"\x27]?[ \t]*[,}]")) exit 3
        if (L[i] ~ /^[ \t]*-[ \t]+name:/) {
          v = L[i]; sub(/^[ \t]*-[ \t]+name:[ \t]*/, "", v)
          if (strip(v) == name) { s = i; break }
        }
      }
      if (!s) exit 3
      # the dash prefix first: ind() runs its own match and would reset RLENGTH
      match(L[s], /^[ \t]*-[ \t]+/); pad = sprintf("%" RLENGTH "s", ""); dash = ind(L[s])
      e = NR + 1
      for (i = s + 1; i <= NR; i++) if (!noise(L[i]) && ind(L[i]) <= dash) { e = i; break }
      # the key line, and the block lines under it (a list is its dash lines, deeper than the key)
      m = 0; mend = 0
      for (i = s + 1; i < e; i++) if (L[i] ~ ("^" pad "" key ":")) { m = i; break }
      if (m) {
        mend = m
        for (i = m + 1; i < e; i++) {
          if (noise(L[i])) { if (ind(L[i]) > 0 || L[i] ~ /^[ \t]*$/) { } ; continue }
          if (ind(L[i]) > ind(L[m]) || L[i] ~ ("^" pad "[ \t]*-")) mend = i; else break
        }
      }
      n = split(value, vl, "\n"); if (value == "") n = 0
      for (i = 1; i <= NR; i++) {
        if (m && i == m) {
          if (n) {
            c = ""; if (match(L[m], /[ \t]+#.*$/)) c = substr(L[m], RSTART)
            if (vl[1] ~ /^- /) print pad key ":" c
            else print pad key ": " value c
            if (vl[1] ~ /^- /) for (k = 1; k <= n; k++) print pad "  " vl[k]
          }
          continue
        }
        if (m && i > m && i <= mend) continue
        print L[i]
        if (i == s && !m && n) {
          if (vl[1] ~ /^- /) { print pad key ":"; for (k = 1; k <= n; k++) print pad "  " vl[k] }
          else print pad key ": " value
        }
      }
    }' "$snap" > "$tmp"; then :; else rc=3; fi
  if [ "$rc" = 3 ]; then rm -f -- "$snap" "$tmp"; return 3; fi
  # the file must end as it began, and the data must be the old data with exactly this key changed
  [ -z "$(tail -c1 "$snap")" ] || truncate -s -1 "$tmp" 2>/dev/null || true
  if ! _yaml_only_key_changed "$snap" "$tmp" "$sect" "$name" "$key" "$value"; then
    rm -f -- "$snap" "$tmp"; return 1
  fi
  chmod --reference="$f" "$tmp" 2>/dev/null || true
  if cmp -s -- "$snap" "$f"; then mv -f -- "$tmp" "$f" || rc=1
  else rc=1; fi
  rm -f -- "$tmp" "$snap"
  return "$rc"
}

# SET ONE TOP-LEVEL KEY, IN PLACE: the same edit as _yaml_set_item_key, for a key that sits directly in the
# document (workspace.yaml's own skills_off). The key's line and its own deeper lines are replaced, or the key
# is inserted at the end of the document. The proof compares the data with only that key changed, and the rest
# of the text byte for byte.
_yaml_set_top_key() { # <file> <key> <json value> -> 0 written, 1 refused
  local f="$1" key="$2" value="$3" tmp snap rc=0 lines
  f="$(readlink -f -- "$f")" || return 1
  # the key with its name in quotes is one this edit does not see: a second copy beside it is never written
  ! grep -qE "^[\"']$key[\"'][[:space:]]*:" "$f" || return 1
  snap="$(mktemp)" || return 1
  tmp="$(mktemp "$f.cel-set.XXXXXX")" || { rm -f -- "$snap"; return 1; }
  cat -- "$f" > "$snap" || { rm -f -- "$snap" "$tmp"; return 1; }
  lines="$(jq -rn --argjson v "$value" '
    if $v == null or $v == [] then ""
    elif ($v | type) == "array" then ($v | map("  - " + tojson) | join("\n"))
    else ($v | tojson) end')" || { rm -f -- "$snap" "$tmp"; return 1; }
  awk -v key="$key" -v value="$lines" '
    function ind(s) { match(s, /^ */); return RLENGTH }
    function noise(s) { return s ~ /^[ \t]*$/ || s ~ /^[ \t]*#/ }
    { L[NR] = $0 }
    END {
      m = 0
      for (i = 1; i <= NR; i++) if (!noise(L[i]) && ind(L[i]) == 0 && L[i] ~ ("^" key ":")) { m = i; break }
      mend = m
      if (m) {
        for (j = m + 1; j <= NR; j++) {
          if (noise(L[j])) continue
          if (ind(L[j]) > 0 || L[j] ~ /^-/) mend = j; else break
        }
      }
      n = split(value, vl, "\n"); if (value == "") n = 0
      for (i = 1; i <= NR; i++) {
        if (m && i == m) {
          if (n) {
            c = ""; if (match(L[m], /[ \t]+#.*$/)) c = substr(L[m], RSTART)
            if (vl[1] ~ /^  - /) { print key ":" c; for (k = 1; k <= n; k++) print vl[k] }
            else print key ": " value c
          }
          continue
        }
        if (m && i > m && i <= mend) continue
        print L[i]
      }
      if (!m && n) {
        if (vl[1] ~ /^  - /) { print key ":"; for (k = 1; k <= n; k++) print vl[k] }
        else print key ": " value
      }
    }' "$snap" > "$tmp" || { rm -f -- "$snap" "$tmp"; return 1; }
  [ -z "$(tail -c1 "$snap")" ] || truncate -s -1 "$tmp" 2>/dev/null || true
  if ! _yaml_top_only_key_changed "$snap" "$tmp" "$key" "$value"; then rm -f -- "$snap" "$tmp"; return 1; fi
  chmod --reference="$f" "$tmp" 2>/dev/null || true
  if cmp -s -- "$snap" "$f"; then mv -f -- "$tmp" "$f" || rc=1; else rc=1; fi
  rm -f -- "$tmp" "$snap"
  return "$rc"
}

# The proof for _yaml_set_top_key: the data with <key> removed is the same, and the text with that key's block
# removed is the same, byte for byte - and the key now reads as the value written (an empty list as no key).
_yaml_top_only_key_changed() { # <old> <new> <key> <value>
  local a b so sn
  a="$(yq -cS --arg k "$3" 'del(.[$k])' "$1" 2>/dev/null)" || return 1
  b="$(yq -cS --arg k "$3" 'del(.[$k])' "$2" 2>/dev/null)" || return 1
  [ -n "$a" ] && [ "$a" = "$b" ] || return 1
  yq -e --arg k "$3" --argjson v "$4" '(.[$k] // []) == ($v // [])' "$2" >/dev/null 2>&1 || return 1
  so="$(_yaml_drop_top_block "$1" "$3")" || return 1
  sn="$(_yaml_drop_top_block "$2" "$3")" || return 1
  [ "$so" = "$sn" ]
}
_yaml_drop_top_block() { # <file> <key> -> the text without the top-level key's own lines
  awk -v key="$2" '
    function ind(s) { match(s, /^ */); return RLENGTH }
    function noise(s) { return s ~ /^[ \t]*$/ || s ~ /^[ \t]*#/ }
    { L[NR] = $0; p[NR] = 1 }
    END {
      m = 0
      for (i = 1; i <= NR; i++) if (!noise(L[i]) && ind(L[i]) == 0 && L[i] ~ ("^" key ":")) { m = i; break }
      if (m) { mend = m
        for (j = m + 1; j <= NR; j++) { if (noise(L[j])) continue
          if (ind(L[j]) > 0 || L[j] ~ /^-/) mend = j; else break }
        for (j = m; j <= mend; j++) p[j] = 0 }
      for (i = 1; i <= NR; i++) if (p[i]) print L[i]
    }' "$1"
}

# THE PROOF FOR _yaml_set_item_key: the new file must equal the old one as data with ONLY <key> of <item>
# changed, that key must now read as the value written (an empty list as no key), and its lines must be the
# old lines with that key's own block swapped out. A failing proof
# returns 1, and the caller writes nothing.
_yaml_only_key_changed() { # <old> <new> <section> <item> <key> <value>
  local old="$1" new="$2" sect="$3" name="$4" key="$5" a b
  a="$(yq -cS --arg s "$sect" --arg n "$name" --arg k "$key" \
        'del(.[$s][]? | select(.name == $n) | .[$k])' "$old" 2>/dev/null)" || return 1
  b="$(yq -cS --arg s "$sect" --arg n "$name" --arg k "$key" \
        'del(.[$s][]? | select(.name == $n) | .[$k])' "$new" 2>/dev/null)" || return 1
  [ -n "$a" ] && [ "$a" = "$b" ] || return 1
  yq -e --arg s "$sect" --arg n "$name" --arg k "$key" --argjson v "$6" \
    '([.[$s][]? | select(.name == $n)][0][$k] // []) == ($v // [])' "$new" >/dev/null 2>&1 || return 1
  # Outside the key's own lines the text is unchanged: drop the key's block from each file and the two must match
  # byte for byte. The block is found as the same awk-free rule the writer uses: the key line and the lines
  # deeper than it (or its block-list dashes), up to the next line at or left of the key.
  # The key's block is removed from BOTH files (it may be absent from the old one, present in the new one after an
  # insert), and what is left must be the same text, byte for byte.
  local so sn
  so="$(_yaml_drop_key_block "$old" "$sect" "$name" "$key")" || return 1
  sn="$(_yaml_drop_key_block "$new" "$sect" "$name" "$key")" || return 1
  [ "$so" = "$sn" ]
}

# The file's text with one item's key block removed (the key line and its own deeper lines), so two files can be
# compared outside that block. Prints the rest.
_yaml_drop_key_block() { # <file> <section> <item> <key>
  awk -v sect="$2" -v name="$3" -v key="$4" '
    function ind(s) { match(s, /^ */); return RLENGTH }
    function noise(s) { return s ~ /^[ \t]*$/ || s ~ /^[ \t]*#/ }
    function strip(v) { sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v)
                        if (v ~ /^".*"$/ || v ~ /^\x27.*\x27$/) v = substr(v, 2, length(v) - 2)
                        return v }
    { L[NR] = $0 }
    END {
      insect = 0; s = 0
      for (i = 1; i <= NR; i++) {
        if (!noise(L[i]) && ind(L[i]) == 0 && L[i] !~ /^-/) insect = (L[i] ~ ("^" sect ":[ \t]*(#.*)?$"))
        if (!insect) continue
        if (L[i] ~ /^[ \t]*-[ \t]+name:/) { v = L[i]; sub(/^[ \t]*-[ \t]+name:[ \t]*/, "", v)
          if (strip(v) == name) { s = i; break } }
      }
      for (i = 1; i <= NR; i++) print_it[i] = 1
      if (s) {
        # the dash prefix first: ind() runs its own match and would reset RLENGTH
        match(L[s], /^[ \t]*-[ \t]+/); pad = sprintf("%" RLENGTH "s", ""); dash = ind(L[s])
        e = NR + 1
        for (i = s + 1; i <= NR; i++) if (!noise(L[i]) && ind(L[i]) <= dash) { e = i; break }
        for (i = s + 1; i < e; i++) if (L[i] ~ ("^" pad key ":")) {
          m = i; mend = m
          for (j = m + 1; j < e; j++) {
            if (noise(L[j])) continue
            if (ind(L[j]) > ind(L[m]) || L[j] ~ ("^" pad "[ \t]*-")) mend = j; else break
          }
          for (j = m; j <= mend; j++) print_it[j] = 0
          break
        }
      }
      for (i = 1; i <= NR; i++) if (print_it[i]) print L[i]
    }' "$1"
}
_yqr_ws() { # <jq args...> <wsdir>   - _yqr, but over the merged local view
  local -a args=("$@"); local wsdir="${args[-1]}"; unset 'args[-1]'
  local j; j="$(_ws_effective_json "$wsdir")" || return 1
  jq "${args[@]}" "$j"
}
