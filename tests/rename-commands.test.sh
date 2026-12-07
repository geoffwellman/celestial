# shellcheck shell=bash
# THE ONE-OFF SKILL REWRITE (tools/skills/rename-commands.py): old `cel`
# command names in a tree of skills become the new ones from lib/renames.sh,
# as a reviewed diff first (--dry-run) and in place only after (--apply).
# Only `cel <old words>` that is a command changes: prose words, paths and
# anything without `cel ` in front stay byte for byte, and an ambiguous match
# is skipped and listed for a human.
source "$CEL_ROOT/lib/renames.sh"

_RC="$CEL_ROOT/tools/skills/rename-commands.py"

_rc_skill() { # <dir> <name> <body> - one SKILL.md with frontmatter
  mkdir -p "$1/$2"
  printf -- '---\nname: %s\ndescription: test skill\n---\n%s\n' "$2" "$3" > "$1/$2/SKILL.md"
}
_rc() { python3 "$_RC" "$@"; }

test_rename_commands_rewrites_every_row_of_the_table() {
  local T body e old new got
  T="$(mktemp -d)"
  body=""
  for e in "${CEL_RENAMES[@]}"; do body+="- \`cel ${e%%=*} --flag\`"$'\n'; done
  _rc_skill "$T/s" every "$body"
  _rc --dry-run --skills "$T/s" --out "$T/o" >/dev/null || return 1
  _rc --apply --skills "$T/s" --out "$T/o" >/dev/null || return 1
  got="$(cat "$T/s/every/SKILL.md")"
  for e in "${CEL_RENAMES[@]}"; do
    old="${e%%=*}" new="${e#*=}"
    assert_contains "$got" "\`cel $new --flag\`" || return 1
  done
  # A row's old words survive only where they are part of a longer, new row
  # (`cel forge pr` is gone, but `cel pr` remains): no line still reads old.
  for e in "${CEL_RENAMES[@]}"; do
    if grep -qF -- "\`cel ${e%%=*} --flag\`" "$T/s/every/SKILL.md"; then
      echo "still old: cel ${e%%=*}"; return 1
    fi
  done
  assert_contains "$(cat "$T/o/summary.txt")" "replacements: ${#CEL_RENAMES[@]}"
}

test_rename_commands_leaves_prose_paths_and_other_commands_alone() {
  local T text
  T="$(mktemp -d)"
  text='The box is full; solo mode is the only mode; drive to the office and run the tests.
Paths: `lib/solo.sh`, `~/.cel/solo/celestial`, `.cel/run`, `lib/preview.sh`, `cel preview.sh`.
Not ours: `excel run`, `cel-fanout run x`, `cel runs`, `cel run-x`, `cel spike foo`, `cel team lead`, `Cel run`.
```sh
herdr pane run box
cel box space
```'
  _rc_skill "$T/s" prose "$text"
  _rc --dry-run --skills "$T/s" --out "$T/o" >/dev/null || return 1
  assert_eq "$(cat "$T/o/rename.diff")" "" || return 1
  assert_contains "$(cat "$T/o/summary.txt")" "files changed: 0" || return 1
  _rc --apply --skills "$T/s" --out "$T/o" >/dev/null || return 1
  assert_eq "$(sed -n '5,$p' "$T/s/prose/SKILL.md")" "$text"
}

test_rename_commands_rewrites_commands_in_code_and_inline_prose() {
  local T got
  T="$(mktemp -d)"
  _rc_skill "$T/s" mixed 'Start one with `cel run reviewer --repo r --pr 1`.
Use when cel run reviewer keeps reusing a pane, or cel solo land refuses.
Then cel sessions --json, and finally cel core --restart.
Through the install root: `sudo $CEL_ROOT/bin/cel run reviewer ...`.
```sh
cel forge pr create r --head b
cel build-slot -- cargo build
```'
  _rc --dry-run --skills "$T/s" --out "$T/o" >/dev/null || return 1
  _rc --apply --skills "$T/s" --out "$T/o" >/dev/null || return 1
  got="$(cat "$T/s/mixed/SKILL.md")"
  assert_contains "$got" 'Start one with `cel agent start reviewer --repo r --pr 1`.' || return 1
  assert_contains "$got" 'Use when cel agent start reviewer keeps reusing a pane, or cel pr land refuses.' || return 1
  assert_contains "$got" 'Then cel agent list --json, and finally cel agent start core --restart.' || return 1
  assert_contains "$got" '$CEL_ROOT/bin/cel agent start reviewer ...' || return 1
  assert_contains "$got" 'cel pr open r --head b' || return 1
  assert_contains "$got" 'cel box build-slot -- cargo build'
}

test_rename_commands_skips_and_lists_ambiguous_matches() {
  local T sum
  T="$(mktemp -d)"
  _rc_skill "$T/s" amb 'Use `cel forge pr view r#1`; cel forge refuses Ghost PRs.
`cel build-slot` is the old name for this.
Rename `cel console` to `cel core`, keep `cel run console` as an alias of it.
`cel solo land` -> `cel pr land`
ps -eo args | grep '"'"'cel build-slot --'"'"'
`tools/cel run reviewer`
One checkout'"'"'s own build: `CEL_ROOT=$PWD ./bin/cel run reviewer ...`.'
  _rc --dry-run --skills "$T/s" --out "$T/o" >/dev/null || return 1
  sum="$(cat "$T/o/summary.txt")"
  assert_contains "$sum" "ambiguous matches skipped: 8" || return 1
  assert_contains "$sum" "amb/SKILL.md:5: prose: 'cel forge' followed by 'refuses'" || return 1
  assert_contains "$sum" "amb/SKILL.md:6: line is about the rename itself" || return 1
  assert_contains "$sum" "amb/SKILL.md:7: line is about the rename itself" || return 1
  assert_contains "$sum" "amb/SKILL.md:8: line is about the rename itself" || return 1
  assert_contains "$sum" "amb/SKILL.md:9: a search pattern for running processes" || return 1
  assert_contains "$sum" "amb/SKILL.md:10: cel reached through a path" || return 1
  assert_contains "$sum" "amb/SKILL.md:11: cel reached through a path other than \$CEL_ROOT/bin" || return 1
  # The unambiguous command on the same line as a skipped one still changes.
  assert_contains "$(cat "$T/o/rename.diff")" '+Use `cel pr view r#1`; cel forge refuses Ghost PRs.' || return 1
  assert_eq "$(grep -c '^+[^+]' "$T/o/rename.diff")" 1
}

test_rename_commands_skips_bare_names_split_families_alternations_and_process_trees() {
  local T sum got
  T="$(mktemp -d)"
  _rc_skill "$T/s" names '# Solo mode and `cel core`: owner rulings
Restart it with `cel core --restart`; cel mode, cel core / console coordinator.
Tell them to use `cel forge`; `cel forge --json` and `cel forge pr ready r#1` work.
Use `cel forge pr view|checks|create` instead of gh; `cel forge pr ready|close` too.
`cel watchdog install/uninstall` and `cel run orchestrator|solo --restart`.
```
opencode---bash(cel build-slot)---build.sh
PLAN="$(cel run orchestrator --dry-run)"
```'
  _rc --dry-run --skills "$T/s" --out "$T/o" >/dev/null || return 1
  sum="$(cat "$T/o/summary.txt")"
  assert_contains "$sum" "ambiguous matches skipped: 5" || return 1
  assert_contains "$sum" "names/SKILL.md:5: 'cel core' with no arguments" || return 1
  assert_contains "$sum" "names/SKILL.md:6: 'cel core' with no arguments" || return 1
  assert_contains "$sum" "names/SKILL.md:7: 'cel forge' alone names its whole family" || return 1
  assert_contains "$sum" "names/SKILL.md:8: 'cel forge pr' alternatives that are renamed differently" || return 1
  assert_contains "$sum" "names/SKILL.md:11: a process listing" || return 1
  _rc --apply --skills "$T/s" --out "$T/o" >/dev/null || return 1
  got="$(cat "$T/s/names/SKILL.md")"
  assert_contains "$got" '# Solo mode and `cel core`: owner rulings' || return 1
  assert_contains "$got" 'Restart it with `cel agent start core --restart`; cel mode, cel core / console coordinator.' || return 1
  assert_contains "$got" 'Tell them to use `cel forge`; `cel pr --json` and `cel pr ready r#1` work.' || return 1
  assert_contains "$got" 'Use `cel forge pr view|checks|create` instead of gh; `cel pr ready|close` too.' || return 1
  assert_contains "$got" '`cel steward guard install/uninstall` and `cel agent start orchestrator|solo --restart`.' || return 1
  assert_contains "$got" 'opencode---bash(cel build-slot)---build.sh' || return 1
  assert_contains "$got" 'PLAN="$(cel agent start orchestrator --dry-run)"'
}

test_rename_commands_second_run_changes_nothing() {
  local T
  T="$(mktemp -d)"
  _rc_skill "$T/s" a '`cel run solo --lane x`, `cel solo review r#1`, `cel drive list`, cel preview <r>#<n>.'
  _rc_skill "$T/s" b '`cel host space`, `cel sessions retire-reviewer r#2`, `cel forge run list r`.'
  _rc --dry-run --skills "$T/s" --out "$T/o1" >/dev/null || return 1
  _rc --apply --skills "$T/s" --out "$T/o1" >/dev/null || return 1
  _rc --dry-run --skills "$T/s" --out "$T/o2" >/dev/null || return 1
  assert_eq "$(cat "$T/o2/rename.diff")" "" || return 1
  assert_contains "$(cat "$T/o2/summary.txt")" "files changed: 0" || return 1
  assert_contains "$(_rc --apply --skills "$T/s" --out "$T/o2")" "nothing to change"
}

test_rename_commands_apply_backs_up_then_writes_exactly_the_diff() {
  local T before backup
  T="$(mktemp -d)"
  _rc_skill "$T/s" one '`cel solo land r#3`'
  _rc_skill "$T/s" untouched 'nothing here'
  before="$(cat "$T/s/one/SKILL.md")"
  cp -r "$T/s" "$T/expected"
  _rc --dry-run --skills "$T/s" --out "$T/o" >/dev/null || return 1
  (cd "$T/expected" && patch -s -p1 < "$T/o/rename.diff") || return 1
  _rc --apply --skills "$T/s" --out "$T/o" >/dev/null || return 1
  diff -r "$T/expected" "$T/s" || return 1
  backup="$(ls -d "$T/o"/backup-*)"
  assert_eq "$(cat "$backup/one/SKILL.md")" "$before" || return 1
  [ ! -e "$backup/untouched" ] || { echo "backed up an unchanged file"; return 1; }
}

test_rename_commands_apply_refuses_a_skill_changed_since_the_dry_run() {
  local T out
  T="$(mktemp -d)"
  _rc_skill "$T/s" one '`cel solo land r#3`'
  _rc_skill "$T/s" two '`cel run reviewer`'
  _rc --dry-run --skills "$T/s" --out "$T/o" >/dev/null || return 1
  printf 'edited after the dry run\n' >> "$T/s/two/SKILL.md"
  out="$(_rc --apply --skills "$T/s" --out "$T/o" 2>&1)" && { echo "applied a stale plan"; return 1; }
  assert_contains "$out" "two/SKILL.md" || return 1
  assert_contains "$(cat "$T/s/one/SKILL.md")" '`cel solo land r#3`' || return 1
  if compgen -G "$T/o/backup-*" >/dev/null; then echo "wrote backups"; return 1; fi
  # A skill added since the dry run is a change too.
  _rc --dry-run --skills "$T/s" --out "$T/o" >/dev/null || return 1
  _rc_skill "$T/s" three '`cel core`'
  out="$(_rc --apply --skills "$T/s" --out "$T/o" 2>&1)" && { echo "applied over a new skill"; return 1; }
  assert_contains "$out" "three/SKILL.md"
}

test_rename_commands_apply_needs_a_dry_run_and_out_stays_outside_the_checkout() {
  local T out
  T="$(mktemp -d)"
  _rc_skill "$T/s" one '`cel solo land r#3`'
  out="$(_rc --apply --skills "$T/s" --out "$T/o" 2>&1)" && return 1
  assert_contains "$out" "run --dry-run first" || return 1
  out="$(_rc --dry-run --skills "$T/s" --out "$CEL_ROOT/.rename-out" 2>&1)" && { rm -rf "$CEL_ROOT/.rename-out"; return 1; }
  assert_contains "$out" "inside the checkout" || return 1
  [ ! -e "$CEL_ROOT/.rename-out" ]
}
