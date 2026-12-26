# shellcheck shell=bash
# `cel update` is the one command that rewrites the plane under a running box,
# so every test here works on a throwaway git repo standing in for CEL_ROOT -
# never the live checkout. The fixture carries an origin with three release
# tags AND a main tip that is ahead of the newest tag, because "update lands
# on the tag, not on main" is the whole point of the command.
source "$CEL_ROOT/lib/common.sh"

_UPD_REPO="$CEL_ROOT" # the real plane, captured before CEL_ROOT is moved
source "$_UPD_REPO/lib/update.sh"
source "$_UPD_REPO/tests/lib/dash-boot.sh"

_upd_fixture() { # -> sets T, ROOT, ORIGIN, LOG and points CEL_ROOT at the fake
  T="$(mktemp -d)"
  ORIGIN="$T/origin.git"
  ROOT="$T/root"
  LOG="$T/log"
  : >"$LOG"
  git init -q --bare "$ORIGIN"
  git init -q -b main "$ROOT"
  git -C "$ROOT" config user.email t@example.com
  git -C "$ROOT" config user.name tester
  cat >"$ROOT/CHANGELOG.md" <<'EOS'
# Changelog

## [0.3.0] - 2026-01-03

### Added
- gadget mode arrives

## [0.2.0] - 2026-01-02

### Added
- widget mode arrives

## [0.1.0] - 2026-01-01

### Added
- alpha groundwork
EOS
  printf '0.1.0\n' >"$ROOT/VERSION"
  git -C "$ROOT" add -A
  git -C "$ROOT" commit -qm 'release 0.1.0'
  git -C "$ROOT" tag v0.1.0
  printf '0.2.0\n' >"$ROOT/VERSION"
  git -C "$ROOT" commit -qam 'release 0.2.0'
  git -C "$ROOT" tag v0.2.0
  printf '0.3.0\n' >"$ROOT/VERSION"
  git -C "$ROOT" commit -qam 'release 0.3.0'
  git -C "$ROOT" tag v0.3.0
  # unreleased work on main, ahead of the newest tag - with the CHANGELOG
  # note that goes with it, because "what is new on main" is the question the
  # commit subjects alone only half answer
  printf 'later\n' >"$ROOT/UNRELEASED"
  awk 'NR==2{print "\n## [Unreleased]\n\n### Added\n- sanding the gadget"} {print}' \
    "$ROOT/CHANGELOG.md" >"$ROOT/CHANGELOG.new"
  mv "$ROOT/CHANGELOG.new" "$ROOT/CHANGELOG.md"
  git -C "$ROOT" add -A
  git -C "$ROOT" commit -qm 'after the release'
  git -C "$ROOT" remote add origin "$ORIGIN"
  git -C "$ROOT" push -q origin main --tags
  git -C "$ROOT" reset -q --hard v0.1.0 # the installed box sits at v0.1.0
  export CEL_ROOT="$ROOT"
  export CEL_UPDATE_DIR="$T/updatestate"
  # EVERY box-level path is isolated here, in the base fixture, not only in
  # the channel one: a box running this suite may itself be on the main
  # channel, and a release-channel test that reads the real config reports
  # main's commits instead. An absent config file is the release channel; an
  # absent registry has no workspaces to post to.
  export CEL_CONFIG_FILE="$T/config.yaml" CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  # Nor the box's live agent roster (update lists the long-lived agents): an
  # empty herdr, behind any stub a test puts first.
  mkdir -p "$T/roster-bin"
  printf '#!/bin/sh\n[ "$1 $2" = "agent list" ] || exit 1\necho %s\n' "'{\"result\":{\"agents\":[]}}'" > "$T/roster-bin/herdr"
  chmod +x "$T/roster-bin/herdr"; PATH="$T/roster-bin:$PATH"
  # The two side effects are what the tests watch; the real ones re-link the
  # box and shell out to doctor, neither of which belongs in a unit test.
  _update_reapply() { printf 'reapply\n' >>"$LOG"; }
  # Agent updaters and gateway registration have their own suite
  # (update-agents.test.sh); this one must never run a real `claude update`,
  # nor write this box's codex and claude settings (npm-tools.test.sh).
  _update_components() { return 0; }
  _update_safety_settings() { return 0; }
  _update_stale_gateway_env() { :; }
  _update_verify() {
    printf 'verify\n' >>"$LOG"
    _UPDATE_AFTER="$LOG.doctor"
    if [ "${VERIFY_RC:-0}" = 0 ]; then printf 'doctor: OK\n'; else printf 'doctor: problems found\n'; fi >"$_UPDATE_AFTER"
    return "${VERIFY_RC:-0}"
  }
}
_upd_cleanup() {
  CEL_ROOT="$_UPD_REPO"
  unset CEL_CONFIG_FILE CEL_REGISTRY CEL_INBOX_DIR CEL_INBOX_ME
  rm -rf "$T"
}

# A developer's checkout is mutated with git, by hand. `cel update` refusing to
# touch it is what keeps the two audiences from destroying each other's work.
test_update_refuses_a_dirty_tree_and_a_branch_that_is_not_main() {
  _upd_fixture
  local out rc

  printf 'wip\n' >"$ROOT/scratch"
  rc=0
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 1 || {
    _upd_cleanup
    return 1
  }
  assert_contains "$out" 'uncommitted' || {
    _upd_cleanup
    return 1
  }

  # --check is read-only, so it works on exactly the tree that update refuses
  rc=0
  out="$(cmd_update --check 2>&1)" || rc=$?
  assert_contains "$out" 'available v0.3.0' || {
    _upd_cleanup
    return 1
  }

  rm -f "$ROOT/scratch"
  git -C "$ROOT" checkout -q -b side
  rc=0
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 1 || {
    _upd_cleanup
    return 1
  }
  assert_contains "$out" 'side' || {
    _upd_cleanup
    return 1
  }
  rc=0
  out="$(cmd_update --check 2>&1)" || rc=$?
  assert_contains "$out" 'installed v0.1.0' || {
    _upd_cleanup
    return 1
  }

  _upd_cleanup
}

# --check is the thing a script tests and a human reads: exit 1 means behind,
# and the changelog it prints is only what you have not got yet.
test_update_check_prints_only_the_newer_changelog_sections() {
  _upd_fixture
  local out rc

  rc=0
  out="$(cmd_update --check 2>&1)" || rc=$?
  assert_eq "$rc" 1 || {
    _upd_cleanup
    return 1
  }
  assert_contains "$out" 'installed v0.1.0, available v0.3.0' || {
    _upd_cleanup
    return 1
  }
  assert_contains "$out" 'gadget mode arrives' || {
    _upd_cleanup
    return 1
  }
  assert_contains "$out" 'widget mode arrives' || {
    _upd_cleanup
    return 1
  }
  case "$out" in *'alpha groundwork'*)
    echo "printed the installed version's own section"
    _upd_cleanup
    return 1
    ;;
  esac

  git -C "$ROOT" reset -q --hard v0.3.0
  rc=0
  out="$(cmd_update --check 2>&1)" || rc=$?
  assert_eq "$rc" 0 || {
    _upd_cleanup
    return 1
  }
  assert_contains "$out" 'up to date at v0.3.0' || {
    _upd_cleanup
    return 1
  }
  case "$out" in *'run: cel update'* | *'run cel update'*)
    echo "told a current box to update"
    _upd_cleanup
    return 1
    ;;
  esac

  _upd_cleanup
}

# Users track RELEASES. main's tip is where the plane's developer is working
# and is not a build anyone else should be running.
test_update_lands_on_the_release_tag_not_on_main_tip() {
  _upd_fixture
  local out rc before
  before="$(git -C "$ROOT" rev-parse HEAD)"

  rc=0
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || {
    _upd_cleanup
    return 1
  }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse 'v0.3.0^{commit}')" || {
    _upd_cleanup
    return 1
  }
  [ -f "$ROOT/UNRELEASED" ] && {
    echo "landed on main's tip, not the tag"
    _upd_cleanup
    return 1
  }
  assert_eq "$(tr -d '[:space:]' <"$CEL_UPDATE_DIR/previous")" "$before" || {
    _upd_cleanup
    return 1
  }
  assert_eq "$(tr '\n' ' ' <"$LOG")" 'reapply verify ' || {
    _upd_cleanup
    return 1
  }

  _upd_cleanup
}

# --skip-agents SKIPS THE AGENTS, NOT THEIR SAFETY SETTINGS: codex's REA
# policy and Claude's guard matcher are settings files, set on every update -
# after a pull and when already current - with no agent updated or restarted.
test_update_skip_agents_still_sets_the_agents_safety_settings() {
  _upd_fixture
  _update_components() { printf 'components\n' >>"$T/agent-side"; }
  _update_safety_settings() { printf 'safety\n' >>"$T/agent-side"; }
  cmd_update --skip-agents >/dev/null 2>&1 || { echo "update --skip-agents failed"; _upd_cleanup; return 1; }
  assert_eq "$(cat "$T/agent-side")" safety || { _upd_cleanup; return 1; }
  : >"$T/agent-side"
  cmd_update --skip-agents >/dev/null 2>&1 || { echo "a current update --skip-agents failed"; _upd_cleanup; return 1; }
  assert_eq "$(cat "$T/agent-side")" safety || { _upd_cleanup; return 1; }
  : >"$T/agent-side"
  cmd_update >/dev/null 2>&1 || { _upd_cleanup; return 1; }
  assert_eq "$(tr '\n' ' ' <"$T/agent-side")" 'components safety ' || { _upd_cleanup; return 1; }
  _upd_cleanup
}

# The process running `cel update` sourced lib/link.sh BEFORE its pull. When
# the pull brings in vendored-skills.yaml and the link code that fetches a
# vendored skill's npm inputs, the re-apply must run THAT code, not the copy
# in memory: the update to #333 linked every skill but fetched nothing, and
# left the old ~/.omp/skills and ~/.pi/skills links behind.
test_update_links_with_the_code_its_pull_brought_in() {
  local real_reapply out rc dev
  real_reapply="$(declare -f _update_reapply)"
  _upd_fixture
  eval "$real_reapply"
  export HOME="$T/home" CEL_MANIFEST_CACHE="$T/manifest-cache"
  mkdir -p "$HOME"
  # what this box ran before the update: link code that fetches nothing
  link_all() { printf 'old link_all\n' >>"$LOG"; }
  # v0.4.0 brings the real link layer, a vendored skill and its manifest; the
  # fixture vendor.py stands in for the npm download
  dev="$T/dev"
  git clone -q "$ORIGIN" "$dev" 2>/dev/null
  git -C "$dev" config user.email t@example.com
  git -C "$dev" config user.name tester
  git -C "$dev" checkout -q v0.3.0 -b release
  cp -R "$_UPD_REPO/lib" "$dev/lib"
  # the fixture manifest without its generated skill (that would run herdr)
  awk '/^generated_skills:/{exit} {print}' "$_UPD_REPO/tests/fixtures/agents.yaml" >"$dev/agents.yaml"
  mkdir -p "$dev/bin" "$dev/tools/skills" "$dev/core/skills/demo"
  printf '#!/bin/sh\nexit 0\n' >"$dev/bin/cel"
  chmod +x "$dev/bin/cel"
  printf -- '---\nname: demo\ndescription: a vendored demo\n---\n' >"$dev/core/skills/demo/SKILL.md"
  printf 'skills: {}\n' >"$dev/vendored-skills.yaml"
  printf '%s\n' 'import pathlib, sys' \
    'root = pathlib.Path(__file__).resolve().parents[2]' \
    'assert sys.argv[1:] == ["fetch"], sys.argv' \
    '(root / "core/skills/demo/fetched.txt").write_text("fetched\n")' \
    'print("fetched demo: 1 file(s)")' >"$dev/tools/skills/vendor.py"
  printf 'core/skills/demo/fetched.txt\n' >"$dev/.gitignore"
  printf '0.4.0\n' >"$dev/VERSION"
  git -C "$dev" add -A
  git -C "$dev" commit -qm 'release 0.4.0: vendored skills'
  git -C "$dev" tag v0.4.0
  git -C "$dev" push -q origin v0.4.0

  rc=0
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _upd_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse 'v0.4.0^{commit}')" || { _upd_cleanup; return 1; }
  if grep -q 'old link_all' "$LOG"; then
    echo "re-apply ran the link code from before the pull"; _upd_cleanup; return 1
  fi
  [ -f "$ROOT/core/skills/demo/fetched.txt" ] || { echo "vendored inputs not fetched: $out"; _upd_cleanup; return 1; }
  [ -L "$HOME/.claude/skills/demo" ] || { echo "skill not linked by the new code"; _upd_cleanup; return 1; }
  _upd_cleanup
}

# _upd_release <version> <link_all body>: tag a release on origin whose
# lib/link.sh defines link_all with that body (it may write "$RELINK_LOG").
_upd_release() {
  local dev="$T/dev-$1"
  git clone -q "$ORIGIN" "$dev" 2>/dev/null
  git -C "$dev" config user.email t@example.com
  git -C "$dev" config user.name tester
  git -C "$dev" checkout -q "$(git -C "$dev" tag --sort=-v:refname | head -1)" -b "r$1"
  mkdir -p "$dev/lib" "$dev/bin"
  printf 'link_all() { %s; }\n' "$2" >"$dev/lib/link.sh"
  : >"$dev/lib/install.sh"
  printf '#!/bin/sh\nexit 0\n' >"$dev/bin/cel"
  chmod +x "$dev/bin/cel"
  printf '%s\n' "$1" >"$dev/VERSION"
  git -C "$dev" add -A
  git -C "$dev" commit -qm "release $1"
  git -C "$dev" tag "v$1"
  git -C "$dev" push -q origin "v$1"
}

# A rollback re-links with the build it restores, not the one it leaves.
test_update_rollback_relinks_with_the_restored_code() {
  local real_reapply out rc
  real_reapply="$(declare -f _update_reapply)"
  _upd_fixture
  eval "$real_reapply"
  export RELINK_LOG="$T/relink"
  _upd_release 0.4.0 'echo "linked by 0.4.0" >>"$RELINK_LOG"'
  _upd_release 0.5.0 'echo "linked by 0.5.0" >>"$RELINK_LOG"'
  git -C "$ROOT" fetch -q --tags origin
  git -C "$ROOT" reset -q --hard v0.4.0   # the box runs 0.4.0
  rc=0; out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _upd_cleanup; return 1; }
  assert_eq "$(cat "$RELINK_LOG")" "linked by 0.5.0" || { _upd_cleanup; return 1; }
  : >"$RELINK_LOG"
  rc=0; out="$(cmd_update --rollback 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _upd_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse 'v0.4.0^{commit}')" || { _upd_cleanup; return 1; }
  assert_eq "$(cat "$RELINK_LOG")" "linked by 0.4.0" || { _upd_cleanup; return 1; }
  _upd_cleanup
}

# A step that fails inside the installed link code fails the update, as it did
# in-process under bin/cel's -euo pipefail, and says what failed.
test_update_fails_when_the_installed_link_step_fails() {
  local real_reapply out rc
  real_reapply="$(declare -f _update_reapply)"
  _upd_fixture
  eval "$real_reapply"
  export RELINK_LOG="$T/relink"
  : >"$RELINK_LOG"
  _upd_release 0.4.0 'false; echo "ran past a failed step" >>"$RELINK_LOG"'
  rc=0; out="$(cmd_update 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "update succeeded past a failed link step"; _upd_cleanup; return 1; }
  assert_contains "$out" "re-linking with the code at" || { _upd_cleanup; return 1; }
  assert_contains "$out" "re-applying it failed" || { _upd_cleanup; return 1; }
  assert_eq "$(cat "$RELINK_LOG")" "" || { echo "the child did not stop at the failure"; _upd_cleanup; return 1; }
  if grep -q verify "$LOG"; then echo "verify ran after a failed re-apply"; _upd_cleanup; return 1; fi
  _upd_cleanup
}

# WHAT A RED DOCTOR MEANS AFTER AN UPDATE (b262). The update is run with the
# real _update_verify, and a cel whose doctor says <before> until the plane has
# moved and <after> from then on.
_upd_with_doctors() { # <before: red lines> <after: red lines> -> $out, $rc
  local real; real="$(declare -f _update_verify)"
  _upd_channel_fixture
  printf 'update:\n  channel: main\n' >"$CEL_CONFIG_FILE"
  eval "$real"
  _doctor_says() { # <red lines>
    printf '  \033[32m✓\033[0m git\n'
    [ -z "$1" ] || printf '%s\n' "$1" | while IFS= read -r l; do printf '  \033[31m✗\033[0m %s\n' "$l"; done
    [ -n "$1" ] && printf '\033[31mdoctor: problems found\033[0m\n' || printf '\033[32mdoctor: OK\033[0m\n'
  }
  _doctor_says "$1" >"$T/doctor.before"; _doctor_says "$2" >"$T/doctor.after"
  git clone -q -b main "$ORIGIN" "$T/dev"
  git -C "$T/dev" config user.email t@example.com; git -C "$T/dev" config user.name tester
  mkdir -p "$T/dev/bin"
  printf '#!/bin/sh\n[ "$1" = doctor ] || exit 0\ncat "%s/doctor.before"; grep -q "problems" "%s/doctor.before" && exit 1; exit 0\n' "$T" "$T" >"$T/dev/bin/cel"
  chmod +x "$T/dev/bin/cel"
  git -C "$T/dev" add -A; git -C "$T/dev" commit -qm 'the cel before'; git -C "$T/dev" push -q origin main
  git -C "$ROOT" fetch -q origin main; git -C "$ROOT" reset -q --hard origin/main
  sed -i 's/doctor\.before/doctor.after/g' "$T/dev/bin/cel"
  git -C "$T/dev" commit -qam 'the cel after'; git -C "$T/dev" push -q origin main
  rc=0; out="$(cmd_update 2>&1)" || rc=$?
}
test_update_offers_no_rollback_for_box_load() {
  local out rc
  _upd_with_doctors "" "processes started: 426/sec over the last 28 min (bound 200) - most now from cel-steward 520"
  assert_eq "$rc" 0 || { echo "$out"; _upd_cleanup; return 1; }
  assert_contains "$out" "the box is busy, which this update did not cause: processes started: 426/sec" || { echo "$out"; _upd_cleanup; return 1; }
  [[ "$out" != *--rollback* ]] || { echo "offered a rollback: $out"; _upd_cleanup; return 1; }
  _upd_cleanup
}
test_update_offers_no_rollback_for_what_was_red_before_it() {
  local out rc
  # the same check, at another time and with another commit in it
  _upd_with_doctors "steward: last ran 12 min ago at 0f31bd77, 2026-12-24 19:22" "steward: last ran 14 min ago at ac48eb52, 2026-12-24 19:27"
  assert_eq "$rc" 0 || { echo "$out"; _upd_cleanup; return 1; }
  assert_contains "$out" "red before this update too: steward: last ran 14 min ago" || { echo "$out"; _upd_cleanup; return 1; }
  [[ "$out" != *--rollback* ]] || { echo "offered a rollback: $out"; _upd_cleanup; return 1; }
  _upd_cleanup
}
test_update_offers_the_rollback_for_what_is_newly_red_and_names_it() {
  local out rc
  _upd_with_doctors "steward: last ran 12 min ago" $'steward: last ran 14 min ago\nprocesses started: 426/sec over the last 28 min (bound 200)\ngateway: the door does not answer'
  assert_eq "$rc" 1 || { echo "$out"; _upd_cleanup; return 1; }
  assert_contains "$out" $'newly red:\n  gateway: the door does not answer\n' || { echo "$out"; _upd_cleanup; return 1; }
  assert_contains "$out" "cel update --rollback" || { echo "$out"; _upd_cleanup; return 1; }
  _upd_cleanup
}
# WHAT MAKES TWO RED LINES THE SAME CHECK: only what moves by itself may differ.
# A number in a name, a count or a status is another fault, and one old line
# excuses one new one.
_upd_judged() { # <before: red lines> <after: red lines> -> its words; its status
  _UPDATE_BEFORE="$(mktemp)"; _UPDATE_AFTER="$(mktemp)"
  { sed 's/^/  ✗ /' <<<"$1"; echo 'doctor: problems found'; } >"$_UPDATE_BEFORE"
  { sed 's/^/  ✗ /' <<<"$2"; echo 'doctor: problems found'; } >"$_UPDATE_AFTER"
  local rc=0; _update_judge 2>&1 || rc=$?
  rm -f "$_UPDATE_BEFORE" "$_UPDATE_AFTER"; return "$rc"
}
test_update_takes_no_new_fault_for_one_that_was_there() {
  local out was now
  while IFS='|' read -r was now; do
    ! out="$(_upd_judged "$was" "$now")" || { echo "passed over '$now' for '$was': $out"; return 1; }
    assert_contains "$out" $'newly red:\n  '"$now" || return 1
  done <<'E'
widget-pr-863-review (alpha) is running without its inbox hook|widget-pr-864-review (alpha) is running without its inbox hook
inbox watchers: 61 (bound 60)|inbox watchers: 900 (bound 60)
gateway: HTTP 401 from the door|gateway: HTTP 500 from the door
sandbox sbx-1797760367-0d1db5c6: no relay|sandbox sbx-1796374849-ab7dba2f: no relay
dashboard: nothing answers on 127.0.0.1:7770|dashboard: nothing answers on 127.0.0.1:7780
E
  # two now for one then
  ! out="$(_upd_judged 'an agent is deaf' $'an agent is deaf\nan agent is deaf')" || { echo "one line excused two: $out"; return 1; }
  assert_contains "$out" "red before this update too: an agent is deaf" || return 1
}
test_update_knows_an_old_fault_by_all_but_its_age_and_commit() {
  local out was now
  while IFS='|' read -r was now; do
    out="$(_upd_judged "$was" "$now")" || { echo "'$now' is not '$was': $out"; return 1; }
  done <<'E'
steward: last ran 12 min ago|steward: last ran 1h5m ago
steward: runs 0f31bd77, not ac48eb52312d|steward: runs 1f2e3d4c, not 183bba6d8808
card filed 2026-12-24T19:22:01+11:00, 95 s ago|card filed 2026-12-24T19:27:44+11:00, 3 minutes ago
lock held since 19:22|lock held since 9:05:10
E
}
# The doctor before the install cannot hold the update up: one that hangs is cut
# short, and what it had said by then excuses nothing.
test_update_offers_the_rollback_when_the_doctor_before_it_hung() {
  local out rc=0 t0 T; T="$(mktemp -d)"; mkdir -p "$T/bin"
  printf '#!/bin/sh\necho "  ✗ gateway: no answer"\nexec sleep 60\n' >"$T/bin/cel"; chmod +x "$T/bin/cel"
  t0=$SECONDS
  CEL_ROOT="$T" CEL_UPDATE_BEFORE_S=1 _update_before; _update_before_wait
  [ $((SECONDS - t0)) -lt 30 ] || { echo "waited $((SECONDS - t0)) s for it"; rm -rf "$T"; return 1; }
  _UPDATE_AFTER="$(mktemp)"; printf '  ✗ gateway: no answer\ndoctor: problems found\n' >"$_UPDATE_AFTER"
  out="$(_update_judge 2>&1)" || rc=$?
  rm -rf "$T"
  assert_eq "$rc" 1 && assert_contains "$out" $'newly red:\n  gateway: no answer' || { echo "$out"; return 1; }
}
# A doctor from before that did not end says nothing of what was red, and one
# from after that did not end is no clean bill: both offer the way back.
test_update_offers_the_rollback_when_a_doctor_did_not_end() {
  local out rc=0
  _UPDATE_BEFORE="$(mktemp)"; _UPDATE_AFTER="$(mktemp)"
  printf '  ✗ gateway: no answer\n' >"$_UPDATE_BEFORE"; printf '  ✗ gateway: no answer\ndoctor: problems found\n' >"$_UPDATE_AFTER"
  out="$(_update_judge 2>&1)" || rc=$?
  assert_eq "$rc" 1 && assert_contains "$out" "--rollback" || { echo "$out"; return 1; }
  _UPDATE_BEFORE="$(mktemp)"; _UPDATE_AFTER="$(mktemp)"; rc=0
  printf '  ✗ gateway: no answer\ndoctor: problems found\n' | tee "$_UPDATE_BEFORE" >/dev/null; printf '  ✗ gateway: no answer\n' >"$_UPDATE_AFTER"
  out="$(_update_judge 2>&1)" || rc=$?
  assert_eq "$rc" 1 && assert_contains "$out" "--rollback" || { echo "$out"; return 1; }
  # it is not called red: there is nothing above to inspect
  assert_contains "$out" "cel doctor stopped before its verdict" || return 1
  ! grep -q 'doctor is red' <<<"$out" || { echo "$out"; return 1; }
}

# A red doctor after an update is the exact moment someone needs to be told
# there is a way back, and rollback has to actually re-apply the old build.
test_update_verify_failure_offers_rollback_and_rollback_restores() {
  _upd_fixture
  local out rc before
  before="$(git -C "$ROOT" rev-parse HEAD)"

  rc=0
  out="$(VERIFY_RC=1 cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 1 || {
    _upd_cleanup
    return 1
  }
  assert_contains "$out" 'cel update --rollback' || {
    _upd_cleanup
    return 1
  }

  : >"$LOG"
  rc=0
  out="$(cmd_update --rollback 2>&1)" || rc=$?
  assert_eq "$rc" 0 || {
    _upd_cleanup
    return 1
  }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$before" || {
    _upd_cleanup
    return 1
  }
  assert_contains "$(cat "$LOG")" 'reapply' || {
    _upd_cleanup
    return 1
  }

  rm -f "$CEL_UPDATE_DIR/previous"
  rc=0
  out="$(cmd_update --rollback 2>&1)" || rc=$?
  assert_eq "$rc" 1 || {
    _upd_cleanup
    return 1
  }
  _upd_cleanup
}

# An agent that was already running keeps its old role prompt and guard hook
# in memory. Saying so is the difference between a confusing afternoon and a
# restart, and saying nothing when there are none keeps the output honest.
test_update_lists_long_lived_agents_from_the_previous_build() {
  _upd_fixture
  local out rc
  mkdir -p "$T/bin"
  cat >"$T/bin/pgrep" <<EOS
#!/usr/bin/env bash
printf '%s pi --append-system-prompt /tmp/role-worker.md\n' "\$STALE_PID"
EOS
  chmod +x "$T/bin/pgrep"
  rc=0
  out="$(PATH="$T/bin:$PATH" STALE_PID=$$ cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || {
    _upd_cleanup
    return 1
  }
  assert_contains "$out" 'worker' || {
    _upd_cleanup
    return 1
  }
  assert_contains "$out" 'restart when convenient' || {
    _upd_cleanup
    return 1
  }

  # nothing long-lived: not a word
  git -C "$ROOT" reset -q --hard v0.1.0
  printf '#!/usr/bin/env bash\nexit 1\n' >"$T/bin/pgrep"
  rc=0
  out="$(PATH="$T/bin:$PATH" cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || {
    _upd_cleanup
    return 1
  }
  case "$out" in *'restart when convenient'*)
    echo "talked about agents that do not exist"
    _upd_cleanup
    return 1
    ;;
  esac
  _upd_cleanup
}

# The chip is read from disk per request: the steward writes that file hours
# after the dashboard booted, and a dashboard that only reads it at startup
# would never show an update at all.
test_dash_build_chip_reports_an_available_update() {
  local t port pid page
  t="$(mktemp -d)"
  mkdir -p "$t/update"
  printf '0.3.0\n' >"$t/update/available"
  CEL_UPDATE_DIR="$t/update" CEL_INBOX_DIR="$t/inbox" _dash_launch "$t/log" \
    '{"name":"alpha","wsdir":"'"$t"'","port":0,"host":"127.0.0.1","repos":[],"services":[],"build":"v0.1.0 abc1234"}' \
    "$PATH" "$_UPD_REPO/tools/dash/server.mjs" || { rm -rf "$t"; return 1; }
  port="$DASH_PORT"; pid="$DASH_PID"

  page="$(curl -s "http://127.0.0.1:$port/")"
  assert_contains "$page" 'update available v0.3.0' || {
    kill "$pid" 2>/dev/null
    rm -rf "$t"
    return 1
  }

  rm -f "$t/update/available"
  page="$(curl -s "http://127.0.0.1:$port/")"
  case "$page" in *'update available'*)
    echo "chip served from a startup snapshot"
    kill "$pid" 2>/dev/null
    rm -rf "$t"
    return 1
    ;;
  esac
  assert_contains "$page" 'v0.1.0 abc1234' || {
    kill "$pid" 2>/dev/null
    rm -rf "$t"
    return 1
  }
  kill "$pid" 2>/dev/null
  rm -rf "$t"
}

# --restart with nothing running must still leave a server up: the steward and
# the updater both call it, and "stop then ensure" has to survive the stop
# being a no-op.
test_dash_restart_is_idempotent_when_nothing_is_running() {
  source "$_UPD_REPO/lib/dash.sh"
  local log
  log="$(mktemp -d)"
  _dash_ensure() { printf 'ensure %s %s\n' "$1" "$2" >>"$log/calls"; }
  # the server ensure brought up serves the install
  dash_served_commit() { git -C "$CEL_ROOT" rev-parse HEAD; }
  # never the live registry: its legacy dash ports are the box's real servers
  export CEL_REGISTRY="$log/registry.yaml"; printf 'workspaces: {}\n' >"$CEL_REGISTRY"
  _dash_restart alpha 17999 127.0.0.1
  assert_contains "$(cat "$log/calls")" 'ensure alpha 17999'
  local rc=$?
  rm -rf "$log"
  return $rc
}

# The dashboard names the commit it was started from at /api/version, which is
# what cel update and cel doctor compare with the installed plane.
test_dash_version_names_the_commit_it_was_started_from() {
  source "$_UPD_REPO/lib/dash.sh"
  local t cfg want
  t="$(mktemp -d)"
  mkdir -p "$t/alpha"
  printf 'name: alpha\n' >"$t/alpha/workspace.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$t" >"$t/registry.yaml"
  want="$(git -C "$CEL_ROOT" rev-parse HEAD)"
  cfg="$(CEL_REGISTRY="$t/registry.yaml" _dash_config 0 127.0.0.1)"
  assert_eq "$(printf '%s' "$cfg" | jq -r .commit)" "$want" || { rm -rf "$t"; return 1; }
  CEL_UPDATE_DIR="$t/update" CEL_INBOX_DIR="$t/inbox" _dash_launch "$t/log" "$cfg" "$PATH" \
    "$_UPD_REPO/tools/dash/server.mjs" || { rm -rf "$t"; return 1; }
  local got
  got="$(dash_served_commit 127.0.0.1 "$DASH_PORT")"
  _dash_stop_group "$DASH_PID"
  rm -rf "$t"
  assert_eq "$got" "$want"
}

# A box whose origin/main carries a cel that fakes the box: it logs every call
# to $FAKE_CEL_LOG, `dash --restart` fails the way lib/dash.sh does when the
# restarted dashboard serves FAKE_DASH_SERVES instead of the install, and
# `pages --restart` with FAKE_STRAY set leaves a child running on the output
# it inherited (its pid in $FAKE_STRAY), as a careless installer daemon would.
_upd_fake_cel_fixture() {
  _upd_channel_fixture
  printf 'update:\n  channel: main\n' >"$CEL_CONFIG_FILE"
  local dev="$T/dev"
  git clone -q -b main "$ORIGIN" "$dev" 2>/dev/null
  git -C "$dev" config user.email t@example.com
  git -C "$dev" config user.name tester
  mkdir -p "$dev/bin"
  cat >"$dev/bin/cel" <<'C'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FAKE_CEL_LOG:?}"
case "$1 ${2:-}" in
  'dash --restart')
    if [ -n "${FAKE_DASH_SERVES:-}" ]; then
      printf '  \033[31m✗\033[0m dash: restarted, but it serves %s - the installed plane is %s\n' \
        "$FAKE_DASH_SERVES" "$(git -C "${0%/bin/cel}" rev-parse --short=12 HEAD)"
      exit 1
    fi
    printf '  \033[32m✓\033[0m dash serves the installed commit\n' ;;
  'inbox open')
    # `cel inbox open --fp <key>`: the open ids the test planted for that key
    # (FAKE_OPEN_FP="<key> <id>..."), none for any other key.
    read -r k ids <<<"${FAKE_OPEN_FP:-}"
    case " $* " in *" --fp $k "*) [ -z "$k" ] || printf '%s\n' $ids ;; esac ;;
  'pages --restart')
    if [ -n "${FAKE_STRAY:-}" ]; then sleep 30 & echo $! >"$FAKE_STRAY"; fi ;;
esac
exit 0
C
  chmod +x "$dev/bin/cel"
  git -C "$dev" add -A
  git -C "$dev" commit -qm 'a cel that fakes the box'
  git -C "$dev" push -q origin main
  export FAKE_CEL_LOG="$T/cel.log"
  : >"$FAKE_CEL_LOG"
}

# THROUGH THE SWITCH (main channel: build first, then move under the switch
# lock): the update restarts the dashboard, and when it comes back on another
# commit the update still finishes, says so, and tells root in plain English.
test_update_tells_root_when_the_dashboard_serves_another_commit() {
  local real_reapply out rc=0 sha
  real_reapply="$(declare -f _update_reapply)"
  _upd_fake_cel_fixture
  eval "$real_reapply"
  link_all() { :; }
  out="$(FAKE_DASH_SERVES=685e4ed2a1b2 cmd_update --skip-agents 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _upd_cleanup; return 1; }
  sha="$(git -C "$ROOT" rev-parse --short HEAD)"
  assert_contains "$(cat "$FAKE_CEL_LOG")" 'dash --restart' || { _upd_cleanup; return 1; }
  assert_contains "$out" "the dashboard did not restart onto $sha - root is told" || { echo "$out"; _upd_cleanup; return 1; }
  assert_contains "$(cat "$FAKE_CEL_LOG")" "inbox send root cel update installed $sha, but the dashboard did not restart onto it (restarted, but it serves 685e4ed2a1b2 - the installed plane is $(git -C "$ROOT" rev-parse --short=12 HEAD)), so its pages can show old or broken screens. Restart it with: cel dash --restart" || { cat "$FAKE_CEL_LOG"; _upd_cleanup; return 1; }
  assert_contains "$(cat "$FAKE_CEL_LOG")" "--kind blocked --fp dash-not-current" || { _upd_cleanup; return 1; }
  _upd_cleanup
}

test_update_restarts_the_dashboard_and_tells_nobody_when_it_serves_the_install() {
  local real_reapply out rc=0
  real_reapply="$(declare -f _update_reapply)"
  _upd_fake_cel_fixture
  eval "$real_reapply"
  link_all() { :; }
  out="$(cmd_update --skip-agents 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _upd_cleanup; return 1; }
  assert_contains "$(cat "$FAKE_CEL_LOG")" 'dash --restart' || { _upd_cleanup; return 1; }
  assert_contains "$(cat "$FAKE_CEL_LOG")" 'pages --restart' || { _upd_cleanup; return 1; }
  ! grep -q '^inbox send' "$FAKE_CEL_LOG" || { echo "told root about a dashboard on the install"; _upd_cleanup; return 1; }
  _upd_cleanup
}

# A CHILD THE UPDATE LEAVES RUNNING DOES NOT HOLD IT OPEN: one that kept the
# update's stdout and stderr would keep the tees reading, and the update would
# end only when it did. Once the update is done the tees get their drain
# time and stop; the update's own output is all there.
test_update_does_not_wait_for_a_child_it_left_running() {
  local real_reapply out rc=0 t0 took
  real_reapply="$(declare -f _update_reapply)"
  _upd_fake_cel_fixture
  eval "$real_reapply"
  link_all() { :; }
  t0=$SECONDS
  out="$(FAKE_STRAY="$T/stray.pid" CEL_UPDATE_DRAIN_S=1 cmd_update --skip-agents 2>&1)" || rc=$?
  took=$((SECONDS - t0))
  kill "$(cat "$T/stray.pid" 2>/dev/null)" 2>/dev/null || true
  assert_eq "$rc" 0 || { echo "$out"; _upd_cleanup; return 1; }
  [ -s "$T/stray.pid" ] || { echo "the fake left no child running"; _upd_cleanup; return 1; }
  [ "$took" -lt 15 ] || { echo "the update waited ${took}s for the child it left running"; _upd_cleanup; return 1; }
  assert_contains "$out" 'dash serves the installed commit' || { echo "$out"; _upd_cleanup; return 1; }
  assert_contains "$(cat "$CEL_UPDATE_DIR/last.log")" 'dash serves the installed commit' || { _upd_cleanup; return 1; }
  _upd_cleanup
}

# THE NOTICE COMES DOWN BY ITSELF: an update that finds the dashboard on the
# install takes down the dash-not-current item a bad one left root, and says
# it is cleared.
test_update_resolves_the_dashboard_notice_once_it_serves_the_install() {
  local real_reapply out rc=0 sha
  real_reapply="$(declare -f _update_reapply)"
  _upd_fake_cel_fixture
  eval "$real_reapply"
  link_all() { :; }
  printf '%s\n' \
    '{"id":"1000000000000000111","ts":"2026-12-07T09:00:00Z","from":"steward","to":"root","kind":"blocked","fp":"dash-not-current","message":"cel update installed abc1234, but the dashboard did not restart onto it"}' \
    '{"id":"1000000000000000112","ts":"2026-12-07T09:00:00Z","from":"steward","to":"root","kind":"blocked","fp":"something-else","message":"other"}' \
    >"$CEL_INBOX_DIR/alpha.jsonl"
  out="$(FAKE_OPEN_FP='dash-not-current 1000000000000000111' cmd_update --skip-agents 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _upd_cleanup; return 1; }
  sha="$(git -C "$ROOT" rev-parse --short HEAD)"
  assert_contains "$(cat "$FAKE_CEL_LOG")" 'inbox resolve 1000000000000000111 --by steward --workspace alpha' || { cat "$FAKE_CEL_LOG"; _upd_cleanup; return 1; }
  ! grep -q 'inbox resolve 1000000000000000112' "$FAKE_CEL_LOG" || { echo "resolved another key's item"; _upd_cleanup; return 1; }
  assert_contains "$(cat "$FAKE_CEL_LOG")" "inbox send root cleared: the dashboard serves the installed commit $sha --from steward --workspace alpha --kind status" || { cat "$FAKE_CEL_LOG"; _upd_cleanup; return 1; }
  _upd_cleanup
}

# --- the channel ------------------------------------------------------------
# A box that tracks main is told about COMMITS, because a release tag alone
# hides how far past it main has moved; a box that tracks releases compares
# against the newest tag. Both have to say WHAT is new, which is why the
# fixture's origin carries both tags and extra commits on main.
# EVERY box-level path the code under test can reach goes into the fixture:
# a steward test with a live CEL_REGISTRY and CEL_INBOX_DIR posts into the
# real root mailbox of every workspace on the box. A test that can write to
# the live box is a test that will.
_upd_channel_fixture() { # _upd_fixture + box-level config, registry and mailbox
  _upd_fixture
  export CEL_CONFIG_FILE="$T/config.yaml"
  export CEL_REGISTRY="$T/registry.yaml" CEL_INBOX_DIR="$T/inbox" CEL_INBOX_ME=steward
  mkdir -p "$T/alpha" "$CEL_INBOX_DIR"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$T" >"$CEL_REGISTRY"
  printf 'name: alpha\n' >"$T/alpha/workspace.yaml"
}

test_update_check_prints_the_build_and_the_newest_tag_first() {
  _upd_channel_fixture
  local out rc=0
  out="$(cmd_update --check 2>&1)" || rc=$?
  assert_contains "$out" "installed  v0.1.0+0  $(git -C "$ROOT" rev-parse --short HEAD)  (main)" || { _upd_cleanup; return 1; }
  assert_contains "$out" 'newest tag v0.3.0' || { _upd_cleanup; return 1; }
  _upd_cleanup
}

# At the newest tag with main ahead: the RELEASE channel is content, and the
# header still shows how far past the tag this checkout is.
test_update_check_on_release_is_quiet_at_the_tag_while_main_runs_ahead() {
  _upd_channel_fixture
  git -C "$ROOT" fetch -q origin main
  git -C "$ROOT" reset -q --hard origin/main # a commit past v0.3.0
  local out rc=0
  out="$(cmd_update --check 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { _upd_cleanup; return 1; }
  assert_contains "$out" 'installed  v0.3.0+1' || { _upd_cleanup; return 1; }
  assert_contains "$out" 'up to date at v0.3.0' || { _upd_cleanup; return 1; }
  _upd_cleanup
}

# What the steward's update check and `cel doctor` read, on a real checkout:
# how many commits it is behind the main it last fetched, and the newest
# release tag on its origin; level with main reads 0.
test_version_reads_how_far_a_real_checkout_is_behind_main_and_the_newest_tag() {
  _upd_channel_fixture
  . "$_UPD_REPO/lib/version.sh"
  CEL_ROOT="$ROOT"
  git -C "$ROOT" fetch -q origin main
  assert_eq "$(cel_commits_behind_main)" 3 || { _upd_cleanup; return 1; }
  assert_eq "$(cel_latest_remote_version)" 0.3.0 || { _upd_cleanup; return 1; }
  git -C "$ROOT" reset -q --hard origin/main
  assert_eq "$(cel_commits_behind_main)" 0 || { _upd_cleanup; return 1; }
  _upd_cleanup
}

# An origin that cannot be asked is an empty answer, not a failure: under cel's
# own `set -euo pipefail` a failure here ended cel doctor at its first heading.
test_version_reads_no_tag_and_does_not_fail_when_origin_cannot_be_asked() {
  _upd_channel_fixture
  local out rc=0
  git -C "$ROOT" remote set-url origin "$ROOT/no-such-origin"
  out="$(CEL_ROOT="$ROOT" /bin/bash -c 'have() { command -v "$1" >/dev/null; }; set -euo pipefail; . "$1/lib/version.sh"; v="$(cel_latest_remote_version)"; printf "[%s] and on" "$v"' _ "$_UPD_REPO")" || rc=$?
  _upd_cleanup
  assert_eq "$rc" 0 && assert_eq "$out" "[] and on"
}

test_update_check_on_main_channel_lists_the_commits_and_the_unreleased_notes() {
  _upd_channel_fixture
  printf 'update:\n  channel: main\n' >"$CEL_CONFIG_FILE"
  git -C "$ROOT" reset -q --hard v0.3.0
  # CHANGELOG work that is on origin/main and not here yet
  git -C "$ROOT" fetch -q origin main
  local out rc=0
  out="$(cmd_update --check 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _upd_cleanup; return 1; }
  assert_contains "$out" 'main is 1 commits ahead:' || { _upd_cleanup; return 1; }
  assert_contains "$out" 'after the release' || { _upd_cleanup; return 1; }
  assert_contains "$out" 'sanding the gadget' || { _upd_cleanup; return 1; }

  # caught up: nothing to say and exit 0
  git -C "$ROOT" reset -q --hard origin/main
  rc=0
  out="$(cmd_update --check 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { _upd_cleanup; return 1; }
  assert_contains "$out" 'up to date with origin/main' || { _upd_cleanup; return 1; }
  _upd_cleanup
}

# The subjects are read oldest first: they are a story of what happened since
# your build, and newest-first makes it unreadable.
test_update_check_on_main_channel_lists_subjects_oldest_first() {
  _upd_channel_fixture
  printf 'update:\n  channel: main\n' >"$CEL_CONFIG_FILE"
  local out first
  out="$(cmd_update --check 2>&1)" || true
  first="$(printf '%s\n' "$out" | grep -n 'release 0.2.0' | cut -d: -f1)"
  local last; last="$(printf '%s\n' "$out" | grep -n 'after the release' | cut -d: -f1)"
  [ -n "$first" ] && [ -n "$last" ] && [ "$first" -lt "$last" ] || {
    echo "subjects are not oldest first: $out"
    _upd_cleanup
    return 1
  }
  _upd_cleanup
}

test_update_on_main_channel_pulls_the_tip_and_records_previous() {
  _upd_channel_fixture
  printf 'update:\n  channel: main\n' >"$CEL_CONFIG_FILE"
  local out rc=0 before
  before="$(git -C "$ROOT" rev-parse HEAD)"
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { _upd_cleanup; return 1; }
  git -C "$ROOT" fetch -q origin main
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse origin/main)" || { _upd_cleanup; return 1; }
  assert_eq "$(tr -d '[:space:]' <"$CEL_UPDATE_DIR/previous")" "$before" || { _upd_cleanup; return 1; }
  assert_eq "$(tr '\n' ' ' <"$LOG")" 'reapply verify ' || { _upd_cleanup; return 1; }

  # and the way back is the same way back
  : >"$LOG"
  rc=0
  out="$(cmd_update --rollback 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { _upd_cleanup; return 1; }
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$before" || { _upd_cleanup; return 1; }

  # a dirty tree is still refused on this channel
  printf 'wip\n' >"$ROOT/scratch"
  rc=0
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _upd_cleanup; return 1; }
  assert_contains "$out" 'uncommitted' || { _upd_cleanup; return 1; }
  _upd_cleanup
}

# The steward writes the dashboard's update line once a day, so the update that answers it must drop it: on either channel,
# whether it moved the plane or found it level. An update that is refused, and --check, leave it.
_upd_notice_after() { # <what> <gone|kept> <cel update args...>
  local what="$1" want="$2" f="$CEL_UPDATE_DIR/available" got=gone; shift 2
  mkdir -p "$CEL_UPDATE_DIR"; printf 'main+1 0ea9f06d\n' >"$f"
  cmd_update "$@" >"$T/notice.out" 2>&1 || true
  [ ! -e "$f" ] || got=kept
  [ "$got" = "$want" ] || { echo "$what: the notice is $got, want $want"; tail -5 "$T/notice.out"; return 1; }
}
test_an_update_drops_the_notice_that_asked_for_it() {
  local chan
  for chan in main release; do
    _upd_channel_fixture
    printf 'update:\n  channel: %s\n' "$chan" >"$CEL_CONFIG_FILE"
    _upd_notice_after "$chan: --check" kept --check || { _upd_cleanup; return 1; }
    printf 'wip\n' >"$ROOT/scratch"
    _upd_notice_after "$chan: a dirty tree is refused" kept || { _upd_cleanup; return 1; }
    rm -f "$ROOT/scratch"
    _upd_notice_after "$chan: an update that moved" gone || { _upd_cleanup; return 1; }
    _upd_notice_after "$chan: already level" gone || { _upd_cleanup; return 1; }
    _upd_cleanup
  done
}

# A PULLED UPDATE runs its agent step in a child (`cel update --components`,
# the code it just pulled). When that child's only failures are third-party
# CLIs, the update still ends with ONE line naming each with the version it
# stayed on and saying Celestial itself completed, and exits 2 - the child
# says no last word of its own. A red doctor is a Celestial failure: exit 1,
# "update incomplete", and nothing claims Celestial completed.
_upd_pull_brings_a_child() { # origin main gains a bin/cel whose agent step left widget on 1.0.0
  git clone -q -b main "$ORIGIN" "$T/dev"
  git -C "$T/dev" config user.email t@example.com; git -C "$T/dev" config user.name tester
  mkdir -p "$T/dev/bin"
  cat >"$T/dev/bin/cel" <<'EOS'
#!/bin/sh
case "$*" in
  "update --reconcile") exit 0 ;;
  "update --components")
    echo "  x widget still 1.0.0 after its updater ran, latest 1.1.0 - NOT current"
    [ -z "$CEL_UPDATE_CLIS_FILE" ] || echo "widget 1.0.0" >"$CEL_UPDATE_CLIS_FILE"
    exit 2 ;;
esac
exit 1
EOS
  chmod +x "$T/dev/bin/cel"
  git -C "$T/dev" add -A; git -C "$T/dev" commit -qm 'the pulled cel'; git -C "$T/dev" push -q origin main
}

test_update_after_a_pull_names_the_cli_its_agent_step_left_behind_once() {
  _upd_channel_fixture
  printf 'update:\n  channel: main\n' >"$CEL_CONFIG_FILE"
  _upd_pull_brings_a_child
  local out rc=0
  out="$(cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 2 || { echo "$out"; _upd_cleanup; return 1; }
  assert_eq "$(printf '%s\n' "$out" | grep -c 'Celestial itself completed')" 1 || { echo "$out"; _upd_cleanup; return 1; }
  assert_contains "$(printf '%s\n' "$out" | grep 'Celestial itself completed')" 'widget stayed on 1.0.0' || { echo "$out"; _upd_cleanup; return 1; }
  case "$out" in *'update incomplete'*) echo "called a CLI-only miss a Celestial failure"; echo "$out"; _upd_cleanup; return 1 ;; esac
  _upd_cleanup

  _upd_channel_fixture
  printf 'update:\n  channel: main\n' >"$CEL_CONFIG_FILE"
  _upd_pull_brings_a_child
  rc=0; out="$(VERIFY_RC=1 cmd_update 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "$out"; _upd_cleanup; return 1; }
  assert_contains "$out" 'doctor is red' || { echo "$out"; _upd_cleanup; return 1; }
  assert_contains "$out" 'widget stayed on 1.0.0' || { echo "$out"; _upd_cleanup; return 1; }
  case "$out" in *'Celestial itself completed'*) echo "claimed Celestial completed under a red doctor"; echo "$out"; _upd_cleanup; return 1 ;; esac
  _upd_cleanup
}

# THE CALLER STOPPING READING DOES NOT STOP THE UPDATE. A land helper ran
# `cel update | grep ... | head -2`; once head had its two lines every write
# failed (SIGPIPE, or EPIPE and set -e in an agent's shell, which ignores
# SIGPIPE) and the update ended with the checkout moved and nothing after it
# done: no re-link, no dashboard or pages restart, no doctor, through twenty
# installs. Run as bin/cel runs it (set -euo pipefail), into a reader that has
# already gone, the update finishes and keeps all of its output in last.log.
test_update_finishes_when_its_reader_stops_reading() {
  _upd_channel_fixture
  printf 'update:\n  channel: main\n' >"$CEL_CONFIG_FILE"
  local stubs
  stubs="$(declare -f _update_reapply _update_components _update_safety_settings _update_stale_gateway_env _update_verify)"
  LOG="$LOG" bash -c 'set -euo pipefail; . "$1/lib/update.sh"; eval "$2"; cmd_update --skip-agents' \
    _ "$_UPD_REPO" "$stubs" 2>&1 | true
  git -C "$ROOT" fetch -q origin main
  assert_eq "$(git -C "$ROOT" rev-parse HEAD)" "$(git -C "$ROOT" rev-parse origin/main)" || { _upd_cleanup; return 1; }
  assert_eq "$(tr '\n' ' ' <"$LOG")" 'reapply verify ' || { echo "the update stopped with its reader"; _upd_cleanup; return 1; }
  assert_contains "$(cat "$CEL_UPDATE_DIR/last.log")" 'commits applied - now' || { _upd_cleanup; return 1; }
  _upd_cleanup
}

# The log holds the whole update's output, so it is the owner's alone; and a
# --rollback after a bad update keeps that update's log as last.log.1.
test_update_log_is_private_and_a_rollback_keeps_the_last_one() {
  _upd_channel_fixture
  printf 'update:\n  channel: main\n' >"$CEL_CONFIG_FILE"
  local out rc=0
  out="$(umask 022; cmd_update --skip-agents 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _upd_cleanup; return 1; }
  assert_eq "$(stat -c %a "$CEL_UPDATE_DIR/last.log")" 600 || { _upd_cleanup; return 1; }
  rc=0; out="$(umask 022; cmd_update --rollback 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; _upd_cleanup; return 1; }
  assert_contains "$(cat "$CEL_UPDATE_DIR/last.log.1")" 'commits applied - now' || { _upd_cleanup; return 1; }
  assert_contains "$(cat "$CEL_UPDATE_DIR/last.log")" 'rolled back to' || { _upd_cleanup; return 1; }
  assert_eq "$(stat -c %a "$CEL_UPDATE_DIR/last.log")" 600 || { _upd_cleanup; return 1; }
  assert_eq "$(stat -c %a "$CEL_UPDATE_DIR/last.log.1")" 600 || { _upd_cleanup; return 1; }
  _upd_cleanup
}

# The config file holds the classifier's provider key in another section, so
# anything that creates it creates it unreadable by anyone else.
test_update_channel_flag_writes_the_config_file_0600() {
  _upd_channel_fixture
  local out rc=0
  out="$(cmd_update --channel main 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { _upd_cleanup; return 1; }
  assert_eq "$(stat -c '%a' "$CEL_CONFIG_FILE")" "600" || { _upd_cleanup; return 1; }
  assert_eq "$(cel_config_get update channel)" "main" || { _upd_cleanup; return 1; }

  # writing it again keeps neighbouring sections and flips the value
  printf 'classifier:\n  provider: widget\nupdate:\n  channel: main\n' >"$CEL_CONFIG_FILE"
  cmd_update --channel release >/dev/null 2>&1 || { _upd_cleanup; return 1; }
  assert_eq "$(cel_config_get update channel)" "release" || { _upd_cleanup; return 1; }
  assert_eq "$(cel_config_get classifier provider)" "widget" || { _upd_cleanup; return 1; }

  rc=0
  out="$(cmd_update --channel sideways 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { _upd_cleanup; return 1; }
  _upd_cleanup
}

# The classifiers' section was `console:` before it was `classifier:`. The
# reconcile pass copies it, once, and then leaves ONE copy of the provider key:
# the key moves from console: to classifier:, the section the classifier reads,
# so the secret lives in one place. The rest of console: stays (code rolled back
# by `cel update --rollback` reads it), every other section and the 0600 mode are
# untouched, and a second pass changes nothing. Two different keys are left as
# they are, with a warning; so is a box with neither section.
test_reconcile_moves_the_console_provider_key_to_classifier_once() {
  _upd_channel_fixture
  local legacy="console" before out
  printf '# box config\n%s:  # the router\n  key: sk-test\n  router:\n    model: a/b\nupdate:\n  channel: main\n' \
    "$legacy" >"$CEL_CONFIG_FILE"
  chmod 600 "$CEL_CONFIG_FILE"
  _update_config_sections >/dev/null 2>&1 || { _upd_cleanup; return 1; }
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$(printf '# box config\n%s:  # the router\n  router:\n    model: a/b\nupdate:\n  channel: main\nclassifier:  # the router\n  key: sk-test\n  router:\n    model: a/b' "$legacy")" \
    || { _upd_cleanup; return 1; }
  assert_eq "$(stat -c '%a' "$CEL_CONFIG_FILE")" "600" || { _upd_cleanup; return 1; }
  assert_eq "$(cel_config_get "$legacy" key)" "" || { _upd_cleanup; return 1; }
  assert_eq "$(cel_config_get classifier key)" "sk-test" || { _upd_cleanup; return 1; }
  assert_eq "$(cel_config_get classifier.router model)" "a/b" || { _upd_cleanup; return 1; }
  assert_eq "$(cel_config_get "$legacy.router" model)" "a/b" || { _upd_cleanup; return 1; }
  before="$(cat "$CEL_CONFIG_FILE")"
  out="$(_update_config_sections 2>&1)" || { _upd_cleanup; return 1; }
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || { _upd_cleanup; return 1; }
  assert_eq "$out" "" || { _upd_cleanup; return 1; }

  # classifier: exists without a key: the key moves into it, out of console:
  printf '%s:\n  key: sk-test\n  router:\n    model: a/b\nclassifier:\n  router:\n    model: a/b\n' "$legacy" >"$CEL_CONFIG_FILE"
  out="$(_update_config_sections 2>&1)" || { _upd_cleanup; return 1; }
  assert_eq "$out" "" || { _upd_cleanup; return 1; }
  assert_eq "$(cel_config_get classifier key)" "sk-test" || { _upd_cleanup; return 1; }
  assert_eq "$(cel_config_get "$legacy" key)" "" || { _upd_cleanup; return 1; }

  printf '%s:\n  key: old\nclassifier:\n  key: new\n' "$legacy" >"$CEL_CONFIG_FILE"
  before="$(cat "$CEL_CONFIG_FILE")"
  out="$(_update_config_sections 2>&1)" || { _upd_cleanup; return 1; }
  assert_eq "$(cat "$CEL_CONFIG_FILE")" "$before" || { _upd_cleanup; return 1; }
  assert_contains "$out" "different provider keys" || { _upd_cleanup; return 1; }

  rm -f "$CEL_CONFIG_FILE"
  _update_config_sections >/dev/null 2>&1 || { _upd_cleanup; return 1; }
  [ ! -e "$CEL_CONFIG_FILE" ] || { echo "the pass created a config file"; _upd_cleanup; return 1; }
  _upd_cleanup
}

# Both writers read the file, rewrite it and rename the result over it; under
# the shared lock neither loses the other's edit, however they interleave.
test_config_set_and_section_copy_racing_keep_both_edits() {
  _upd_channel_fixture
  local legacy="console" i
  for i in $(seq 1 15); do
    printf '%s:\n  key: sk-test\nupdate:\n  channel: main\n' "$legacy" >"$CEL_CONFIG_FILE"
    chmod 600 "$CEL_CONFIG_FILE"
    ( cel_config_set update channel "release$i" ) &
    ( _update_config_sections >/dev/null 2>&1 ) &
    ( cel_config_set update nudge "n$i" ) &
    wait
    assert_eq "$(cel_config_get update channel)" "release$i" || { _upd_cleanup; return 1; }
    assert_eq "$(cel_config_get update nudge)" "n$i" || { _upd_cleanup; return 1; }
    assert_eq "$(cel_config_get classifier key)" "sk-test" || { _upd_cleanup; return 1; }
    assert_eq "$(cel_config_get "$legacy" key)" "" || { _upd_cleanup; return 1; }
  done
  _upd_cleanup
}

# The retired delegation ledger is archived by the reconcile pass: the ledger,
# its backups and both lock files move under their own names into
# .cel/archive/ - a file or a directory alike - and nothing else in .cel moves.
# A name the archive already holds leaves its source in place with a warning;
# a second pass moves nothing; nothing ever fails the pass.
test_reconcile_archives_the_retired_delegation_ledger_once() {
  _upd_channel_fixture
  mkdir -p "$T/beta/.cel/archive" "$T/gamma"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n  gamma: {path: "%s/gamma"}\n  gone: {path: "%s/gone"}\n' \
    "$T" "$T" "$T" "$T" >"$CEL_REGISTRY"
  local a="$T/alpha/.cel" b="$T/beta/.cel" f out
  mkdir -p "$a/delegations.lock"
  printf '[{"id":"X-1"}]\n' >"$a/delegations.json"
  printf 'one\n' >"$a/delegations.json.bak-1"
  printf 'two\n' >"$a/delegations.json.bak-2"
  : >"$a/delegations.json.lock"
  printf 'keep\n' >"$a/role-orchestrator.md"
  # beta: a directory-shaped ledger whose name the archive already holds
  mkdir -p "$b/delegations.json"; printf 'rows\n' >"$b/delegations.json/rows.json"
  printf 'older\n' >"$b/archive/delegations.json"
  : >"$b/delegations.lock"

  out="$(_update_archive_ledgers 2>&1)" || { echo "$out"; _upd_cleanup; return 1; }
  for f in delegations.json delegations.json.bak-1 delegations.json.bak-2 delegations.json.lock delegations.lock; do
    [ ! -e "$a/$f" ] && [ -e "$a/archive/$f" ] || { echo "alpha: $f not archived"; _upd_cleanup; return 1; }
  done
  assert_eq "$(cat "$a/archive/delegations.json")" '[{"id":"X-1"}]' || { _upd_cleanup; return 1; }
  [ -d "$a/archive/delegations.lock" ] || { echo "the lock directory was not moved whole"; _upd_cleanup; return 1; }
  [ -f "$a/role-orchestrator.md" ] || { echo "a file that is not the ledger moved"; _upd_cleanup; return 1; }
  assert_eq "$(cat "$b/delegations.json/rows.json")" "rows" || { _upd_cleanup; return 1; }
  assert_eq "$(cat "$b/archive/delegations.json")" "older" || { _upd_cleanup; return 1; }
  [ -e "$b/archive/delegations.lock" ] && [ ! -e "$b/delegations.lock" ] || { echo "beta: lock not archived"; _upd_cleanup; return 1; }
  assert_contains "$out" "$b/archive/delegations.json already exists" || { _upd_cleanup; return 1; }
  [ ! -e "$T/gamma/.cel" ] || { echo "the pass created .cel in a workspace without one"; _upd_cleanup; return 1; }

  local before; before="$(cd "$T" && find alpha beta -print | sort)"
  out="$(_update_archive_ledgers 2>&1)" || { _upd_cleanup; return 1; }
  assert_eq "$(cd "$T" && find alpha beta -print | sort)" "$before" || { _upd_cleanup; return 1; }
  case "$out" in *archived*) echo "the second pass moved something: $out"; _upd_cleanup; return 1 ;; esac
  _upd_cleanup
}

# A name taken in the archive AFTER the existence check - by a writer that
# does not take the lock - is still never written over: the move is
# no-clobber, both copies survive, a directory is not moved into its
# namesake, and the source stays with a warning.
test_reconcile_archive_never_overwrites_a_name_taken_after_the_check() {
  _upd_channel_fixture
  local a="$T/alpha/.cel" out
  mkdir -p "$a/delegations.lock"; printf 'our lock\n' >"$a/delegations.lock/held"
  printf 'ours\n' >"$a/delegations.json"
  # the racing writer: it lands the destination just before each move
  mv() {
    local dest="${*: -1}"
    case "$dest" in
      */archive/delegations.json) printf 'theirs\n' >"$dest" ;;
      */archive/delegations.lock) mkdir -p "$dest"; printf 'their lock\n' >"$dest/held" ;;
    esac
    command mv "$@"
  }
  out="$(_update_archive_ledgers 2>&1)"; local rc=$?
  unset -f mv
  assert_eq "$rc" 0 || { _upd_cleanup; return 1; }
  assert_eq "$(cat "$a/delegations.json")" "ours" || { _upd_cleanup; return 1; }
  assert_eq "$(cat "$a/archive/delegations.json")" "theirs" || { _upd_cleanup; return 1; }
  assert_eq "$(cat "$a/delegations.lock/held")" "our lock" || { _upd_cleanup; return 1; }
  assert_eq "$(cat "$a/archive/delegations.lock/held")" "their lock" || { _upd_cleanup; return 1; }
  [ ! -e "$a/archive/delegations.lock/delegations.lock" ] || { echo "a directory was moved into its namesake"; _upd_cleanup; return 1; }
  assert_contains "$out" "$a/delegations.json was not moved" || { _upd_cleanup; return 1; }
  case "$out" in *archived*) echo "a skipped move was counted: $out"; _upd_cleanup; return 1 ;; esac
  _upd_cleanup
}

# Two passes at once take turns on the workspace's archive.lock: while one
# holds it the other moves nothing, and once it is let go the move happens.
test_reconcile_archive_waits_for_the_archive_lock() {
  _upd_channel_fixture
  local a="$T/alpha/.cel" pid holder
  mkdir -p "$a"; printf 'ours\n' >"$a/delegations.json"
  flock "$a/archive.lock" sleep 2 & holder=$!
  sleep 0.5
  _update_archive_ledgers >"$T/pass.out" 2>&1 & pid=$!
  sleep 0.5
  [ -e "$a/delegations.json" ] && [ ! -e "$a/archive/delegations.json" ] \
    || { echo "the pass moved the ledger while the lock was held"; wait "$holder" "$pid"; _upd_cleanup; return 1; }
  wait "$holder"; wait "$pid"
  [ ! -e "$a/delegations.json" ] || { cat "$T/pass.out"; _upd_cleanup; return 1; }
  assert_eq "$(cat "$a/archive/delegations.json")" "ours" || { _upd_cleanup; return 1; }
  _upd_cleanup
}

# The chip reads whatever is in that file: on main there is no version to show,
# only how far behind this box is and the command that fixes it.
test_dash_build_chip_reports_commits_on_the_main_channel() {
  local t port pid page
  t="$(mktemp -d)"
  mkdir -p "$t/update"
  printf 'main+7 d43910c\n' >"$t/update/available"
  CEL_UPDATE_DIR="$t/update" CEL_INBOX_DIR="$t/inbox" _dash_launch "$t/log" \
    '{"name":"alpha","wsdir":"'"$t"'","port":0,"host":"127.0.0.1","repos":[],"services":[],"build":"v0.1.0 abc1234"}' \
    "$PATH" "$_UPD_REPO/tools/dash/server.mjs" || { rm -rf "$t"; return 1; }
  port="$DASH_PORT"; pid="$DASH_PID"
  page="$(curl -s "http://127.0.0.1:$port/")"
  kill "$pid" 2>/dev/null
  assert_contains "$page" 'main +7' || { rm -rf "$t"; return 1; }
  assert_contains "$page" 'cel update' || { rm -rf "$t"; return 1; }
  rm -rf "$t"
}
