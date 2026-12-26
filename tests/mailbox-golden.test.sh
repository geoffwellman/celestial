# shellcheck shell=bash
# THE MAILBOX FORMAT IS PINNED TO ITS PROTOCOL NUMBER. During `cel update`'s
# window an older runtime serves mail for a newer checkout (lib/rt.sh) only
# while both report the same MAILBOX_PROTOCOL, so a change to what is written
# on disk without a new number would let an old reader misread new mail.
#
# tests/fixtures/mailbox-golden/protocol-<N>/ holds what this checkout's
# runtime writes for a fixed script of sends, an update, a resolution and two
# reads - the mailbox records and the cursor files, ids, times and paths
# replaced by placeholders - plus the file names the contract's Files table
# lists (docs/mailbox-contract.md: the generation, journal and archive files
# too; the names, not the prose describing them). Each golden is frozen by its
# hash below. So:
#   - a format change without a new MAILBOX_PROTOCOL fails here (the written
#     files differ from the frozen golden);
#   - a new MAILBOX_PROTOCOL without its golden and its hash fails here;
#   - editing an existing golden, rather than adding one, fails here.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install

_GOLD="$CEL_ROOT/tests/fixtures/mailbox-golden"
# protocol -> sha256 of its golden (_golden_hash). Add a line for a new
# protocol; never change an existing one.
_golden_pin() {
  case "$1" in
    1) printf '%s' '4dc4cf3df246714e2f31ba45ae60f5c5aadc5e8b812d4355bb839f16a28c176f' ;;
    2) printf '%s' 'aa13969b4e12a81e31160718a6a2d17cbe78f65787ddc07eb698428c5d1f482b' ;;
    *) return 1 ;;
  esac
}
_golden_hash() { # <dir> -> sha256 over every file's name and bytes, sorted
  (cd "$1" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do printf '%s\0' "$f"; cat "$f"; printf '\0'; done) | sha256sum | cut -d' ' -f1
}
_golden_protocol() { sed -n 's/^pub const MAILBOX_PROTOCOL: u32 = \([0-9][0-9]*\);$/\1/p' "$CEL_ROOT/rust/crates/cel-format/src/build.rs"; }
# The file names in the contract's Files table (its rows' first cells), from
# `## Files` up to the next heading. The prose beside them may be reworded.
_golden_files_table() { awk '/^## Files$/ {on = 1; next} on && /^## / {exit} on && /^\| `/ {split($0, c, "|"); gsub(/^ +| +$/, "", c[2]); print c[2]}' "$CEL_ROOT/docs/mailbox-contract.md"; }

# Writes the fixed script into a fresh inbox dir and prints it, normalised,
# as the golden's layout: one file per mailbox file, plus files-table.md.
# Protocol 1 keeps mail in the files. Protocol 2 keeps it in the store: the
# workspace is switched after its first two sends, the rest goes to the store,
# and the golden holds what the store gives back as cel reads it - its export,
# its cursors and its schema (the database file itself is binary, not the format).
_golden_normalise() { # <in> <out>
  sed -E -e 's/[0-9]{19}/<ID>/g' -e ':t' -e 's/("ts":"[^"]*)[0-8]/\19/' -e 'tt' \
    -e "s#\"cwd\":\"[^\"]*\"#\"cwd\":\"<CWD>\"#g" "$1" >"$2"
}
_golden_write() { # <out dir>
  local d out="$1" f p
  p="$(_golden_protocol)"
  d="$(mktemp -d)"
  ( cd "$d" || exit 1
    export CEL_INBOX_DIR="$d/inbox" CEL_INBOX_ME=widget-orch TZ=UTC
    unset HERDR_PANE_ID
    local cel="$CEL_ROOT/bin/cel" id
    "$cel" inbox send widget-orch "first status" --from widget-pr-7-review --workspace demo --kind status >/dev/null
    "$cel" inbox send widget-orch "a blocker" --from widget-pr-7-review --workspace demo --kind escalation --fp golden-key >/dev/null
    if [ "$p" -ge 2 ]; then CEL_ROLE=core "$cel" store switch demo >/dev/null || exit 1; fi
    "$cel" inbox send widget-orch "the same blocker again" --from widget-pr-7-review --workspace demo --kind escalation --fp golden-key >/dev/null
    "$cel" inbox send root "for root" --from widget-orch --workspace demo >/dev/null
    "$cel" inbox read --for widget-orch --workspace demo >/dev/null
    id="$("$cel" inbox export --workspace demo | sed -n 2p | jq -r .id)"
    "$cel" inbox resolve "$id" --by widget-orch --workspace demo >/dev/null
    CEL_INBOX_ME=console "$cel" inbox read --for root --workspace demo >/dev/null
    if [ "$p" -ge 2 ]; then
      "$cel" inbox export --workspace demo >"$d/export.jsonl" || exit 1
      "$cel" inbox cursors --workspace demo --json >"$d/cursors.jsonl" || exit 1
      python3 -c 'import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
for (sql,) in c.execute("SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY type, name"):
    print(sql + ";")' "$CEL_INBOX_DIR/demo.db" >"$d/schema.sql" || exit 1
    _golden_normalise "$d/export.jsonl" "$d/export.jsonl.n"
    _golden_normalise "$d/cursors.jsonl" "$d/cursors.jsonl.n"
    mkdir -p "$out"
    mv "$d/export.jsonl.n" "$out/demo.export.jsonl"
    mv "$d/cursors.jsonl.n" "$out/demo.cursors.jsonl"
    cp "$d/schema.sql" "$out/store-schema.sql"
    fi
  ) || { rm -rf "$d"; return 1; }
  if [ "$p" -lt 2 ]; then
    mkdir -p "$out"
    for f in "$d/inbox"/*; do
      [ -f "$f" ] || continue
      case "${f##*/}" in *.index*|*.lock) continue ;; esac   # the unread index is a cache, not the format
      _golden_normalise "$f" "$out/${f##*/}"
    done
  fi
  _golden_files_table >"$out/files-table.md"
  rm -rf "$d"
}

test_mailbox_golden_every_frozen_golden_matches_its_pin() {
  local dir p want
  for dir in "$_GOLD"/protocol-*; do
    p="${dir##*/protocol-}"
    want="$(_golden_pin "$p")" || { echo "tests/fixtures/mailbox-golden/protocol-$p has no pinned hash in _golden_pin"; return 1; }
    assert_eq "$(_golden_hash "$dir")" "$want" || { echo "the protocol-$p golden was edited: a format change needs a new MAILBOX_PROTOCOL and a new golden, never an edit of a frozen one"; return 1; }
  done
}

test_mailbox_golden_the_checkouts_protocol_has_its_golden() {
  local p; p="$(_golden_protocol)"
  [[ "$p" =~ ^[0-9]+$ ]] || { echo "cannot read MAILBOX_PROTOCOL"; return 1; }
  [ -d "$_GOLD/protocol-$p" ] || { echo "MAILBOX_PROTOCOL is $p but tests/fixtures/mailbox-golden/protocol-$p is missing: a new protocol needs its golden (and its pin)"; return 1; }
  _golden_pin "$p" >/dev/null || { echo "MAILBOX_PROTOCOL is $p with no pinned hash"; return 1; }
}

test_mailbox_golden_what_the_runtime_writes_is_the_protocols_golden() {
  local p T out
  p="$(_golden_protocol)"; T="$(mktemp -d)"
  _golden_write "$T/now" || { rm -rf "$T"; return 1; }
  out="$(diff -r "$_GOLD/protocol-$p" "$T/now")" || {
    echo "the mailbox files written now differ from the protocol-$p golden - a format change needs a new MAILBOX_PROTOCOL (docs/mailbox-contract.md):"
    printf '%s\n' "$out" | head -40
    rm -rf "$T"; return 1
  }
  rm -rf "$T"
}
