# shellcheck shell=bash
# Finishing a `cel inbox migrate --apply` that was killed half way, for the
# bash writers that remain (lib/inbox.sh `_inbox_with_lock`). The command
# itself - the plan, the refusals, the backup and the journal it writes - is
# Rust (rust/crates/cel-inbox), and the journal and its completion rule are
# docs/mailbox-contract.md "The migrate.pending journal". Whoever takes the
# mailbox lock next finishes the journal before touching the mailbox:
#   * the file rewrite is redone from the backed-up original unless the
#     journal says it finished (nobody can have written to a half-rewritten
#     file, because every writer finishes the journal first);
#   * each cursor is replaced by ONE atomic rename of a file that carries its
#     mark, its holes and a `#merged S` note, so a retry never folds S in twice
#     and a reader's already-delivered mail is never delivered again.
# The mailbox file is rewritten IN PLACE (never renamed: a sender waiting on
# the old inode would append to a file nobody reads) from the first changed
# byte; if the rewrite is SHORTER the file is truncated to the new size.

# one cursor file -> "<recipient>\t<reader>" ; reader is empty for the
# recipient's own cursor. Names never contain a dot, the workspace prefix is
# stripped, anything else is not a cursor this knows how to read.
_inbox_mig_coord() { # <ws> <file>
  local b="${2##*/}" r rd
  b="${b#"$1."}"; b="${b%.cursor}"
  case "$b" in
    *.*.*|'') return 1 ;;
    *.*) r="${b%%.*}"; rd="${b#*.}" ;;
    *) r="$b"; rd="" ;;
  esac
  [ "$rd" = "$r" ] && rd=""
  printf '%s\t%s\n' "$r" "$rd"
}

_inbox_mig_cursor_file() { # <ws> <recipient> <reader|"">
  if [ -n "$3" ]; then printf '%s/%s.%s.%s.cursor' "$(_inbox_dir)" "$1" "$2" "$3"
  else printf '%s/%s.%s.cursor' "$(_inbox_dir)" "$1" "$2"; fi
}

# TEST SEAM ONLY (CEL_TESTING): die here, as a kill -9 would.
_inbox_mig_fail() { [ -n "${CEL_TESTING:-}" ] && [ "${CEL_INBOX_MIGRATE_FAIL:-}" = "$1" ] && exit 99; return 0; }

# A REWRITE IN PLACE MOVES THE MAILBOX'S GENERATION (docs/mailbox-contract.md
# "The unread index"), before its first byte and after its last, so no unread
# index taken from the file as it was, or half way, is trusted again. The
# value rises past the old one and past the clock (date +%s%N), so a file
# removed by hand never brings an old value back. Under the mailbox lock.
_inbox_generation_move() { # <ws>
  local p g now
  p="$(_inbox_dir)/$1.generation"
  g="$(cat "$p" 2>/dev/null)" || g=0
  [[ "$g" =~ ^[0-9]+$ ]] || g=0
  now="$(date +%s%N)"
  [ "$now" -le "$g" ] || g="$now"
  printf '%s\n' "$(( g + 1 ))" > "$p.tmp" && mv -f "$p.tmp" "$p"
}

# Finish a journalled migration. The caller holds the mailbox lock. A
# generation that cannot move leaves the journal for the next lock holder.
_inbox_migrate_resume() { # <ws>
  local pend; pend="$(_inbox_dir)/$1.migrate.pending"
  [ -f "$pend" ] || return 0
  _inbox_migrate_run "$1" || return 1
  rm -f "$pend"
}

# Both phases are safe to repeat; see the header. The journal holds the map,
# the backup directory and, once the file is done, a `file-done` line.
_inbox_migrate_run() { # <ws>
  local ws="$1" dir f pend map bak tmp first old new
  dir="$(_inbox_dir)"; f="$(_inbox_file "$ws")"; pend="$dir/$ws.migrate.pending"
  map="$(sed -n 's/^map //p' "$pend")"; bak="$(sed -n 's/^bak //p' "$pend")"

  # ---- 1. the mailbox
  if ! grep -qx 'file-done' "$pend"; then
    _inbox_generation_move "$ws" || return 1
    # a killed rewrite left a mixture; no writer has touched it since (every
    # writer finishes this journal first), so the backup IS the original
    cmp -s "$bak/$ws.jsonl" "$f" || cat "$bak/$ws.jsonl" > "$f"
    tmp="$(mktemp)"
    jq -Rr --argjson map "$map" '
      . as $raw
      | (try fromjson catch null) as $m
      | if ($m | type) == "object" and ($m.to | type) == "string" and ($map | has($m.to))
        then ($m | .legacy_to = .to | .to = $map[.to] | tojson)
        else $raw end' "$f" > "$tmp"
    first="$(cmp "$f" "$tmp" 2>/dev/null | sed -n 's/.*byte \([0-9]*\),.*/\1/p')" || true
    old="$(wc -c < "$f")"; new="$(wc -c < "$tmp")"
    if [ -n "$first" ] || [ "$old" -ne "$new" ]; then
      [ -n "$first" ] || first=$(( old + 1 ))      # only a final newline was added
      # forward, in two halves, so the test seam can die in the middle
      local len=$(( new - first + 1 )) half
      half=$(( len / 2 ))
      tail -c +"$first" "$tmp" | head -c "$half" \
        | dd of="$f" bs=4096 seek=$(( first - 1 )) oflag=seek_bytes conv=notrunc status=none
      _inbox_mig_fail file-partial
      tail -c +"$(( first + half ))" "$tmp" \
        | dd of="$f" bs=4096 seek=$(( first - 1 + half )) oflag=seek_bytes conv=notrunc status=none
      # a SHORTER rewrite (escapes re-serialised) leaves the old tail behind
      [ "$new" -ge "$old" ] || truncate -s "$new" "$f"
    fi
    rm -f "$tmp"
    _inbox_generation_move "$ws" || return 1
    _inbox_mig_fail file
    echo file-done >> "$pend"
  fi

  # ---- 2. cursors: one atomic rename each, then the legacy files go
  local coords="" cf co r rd key tgts g first_group=1
  local -A groups=()
  for cf in "$dir/$ws".*.cursor; do
    [ -f "$cf" ] || continue
    co="$(_inbox_mig_coord "$ws" "$cf")" || continue
    coords="$coords$co"$'\n'
  done
  tgts="$(jq -r '[.[]] | unique[]' <<< "$map")"
  while IFS=$'\t' read -r r rd; do
    [ -n "$r" ] || continue
    key="$(jq -r --arg r "$r" '.[$r] // empty' <<< "$map")"
    [ -n "$key" ] || { printf '%s\n' "$tgts" | grep -qxF "$r" && key="$r"; }
    [ -n "$key" ] || continue          # not part of any migrated pair
    [ "$rd" = "$key" ] && rd=""        # reading its own mailbox
    groups["$key"$'\t'"$rd"]=1
  done <<< "$coords"
  local tname reader
  for g in "${!groups[@]}"; do
    tname="${g%%$'\t'*}"; reader="${g#*$'\t'}"
    _inbox_mig_group "$ws" "$f" "$map" "$tname" "$reader" "$first_group"
    first_group=0
  done
  _inbox_mig_fail cursors
}

# One (target, reader) cursor: fold in every legacy name not yet folded.
_inbox_mig_group() { # <ws> <file> <map> <target> <reader|""> <first>
  local ws="$1" f="$2" map="$3" t="$4" rd="$5" first="$6"
  local tfile k h merged="" members="" sep="" n cfile l line
  local -a lines=() todo=() srcs=()
  tfile="$(_inbox_mig_cursor_file "$ws" "$t" "$rd")"
  if [ -f "$tfile" ]; then
    mapfile -t lines < "$tfile"
    members="$(jq -nc --arg r "$t" --arg k "${lines[0]:-}" --argjson h "$(printf '%s\n' "${lines[@]:1}" | jq -Rn '[inputs | select(test("^[0-9]+$"))]')" \
      '{r: $r, k: $k, h: $h}')"
    sep=","
    for l in "${lines[@]:1}"; do case "$l" in '#merged '*) merged="$merged ${l#'#merged '} " ;; esac; done
  fi
  mapfile -t srcs < <(jq -r --arg t "$t" 'to_entries[] | select(.value == $t) | .key' <<< "$map")
  for n in "${srcs[@]}"; do
    case "$merged" in *" $n "*) continue ;; esac     # already folded in: never twice
    todo+=("$n")
    cfile="$(_inbox_mig_cursor_file "$ws" "$n" "$rd")"
    [ -f "$cfile" ] || continue
    mapfile -t lines < "$cfile"
    members="$members$sep$(jq -nc --arg r "$n" --arg k "${lines[0]:-}" --argjson h "$(printf '%s\n' "${lines[@]:1}" | jq -Rn '[inputs | select(test("^[0-9]+$"))]')" '{r: $r, k: $k, h: $h}')"
    sep=","
  done
  if [ "${#todo[@]}" -gt 0 ]; then
    members="[$members]"
    local newk holes out
    newk="$(jq -r 'map(.k) | max // ""' <<< "$members")"
    holes="$(jq -Rr --argjson mem "$members" --argjson srcs "$(printf '%s\n' "${todo[@]}" | jq -R . | jq -sc .)" \
        --arg t "$t" --arg k "$newk" '
      def un($m; $id): ($id > $m.k) or ($m.h | index($id) != null);
      (try fromjson catch null) | objects | select(.kind != "resolution")
      | select(.id <= $k)
      | . as $x
      | (if (($x.legacy_to // "") | IN($srcs[])) then $x.legacy_to else $x.to end) as $r
      | select(
          if $x.to == "all"
          then all($mem[]; un(.; $x.id))
          elif ($r == $t) or ($r | IN($srcs[]))
          then (([$mem[] | select(.r == $r)] | first) as $m | $m == null or un($m; $x.id))
          else false end)
      | .id' "$f")"
    out="$(mktemp "$tfile.XXXXXX")"
    { printf '%s\n' "$newk"
      [ -z "$holes" ] || printf '%s\n' "$holes"
      for l in $merged "${todo[@]}"; do printf '#merged %s\n' "$l"; done
    } > "$out"
    mv "$out" "$tfile"                                 # the one atomic step
    [ "$first" -ne 1 ] || _inbox_mig_fail cursor-1
  fi
  # the legacy cursors have been folded in (now, or on an earlier pass)
  for n in "${srcs[@]}"; do rm -f "$(_inbox_mig_cursor_file "$ws" "$n" "$rd")"; done
}
