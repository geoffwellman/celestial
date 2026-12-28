# shellcheck shell=bash
# `cel update` - the one command that rewrites the plane under a running box.
#
# Two audiences share one checkout layout and must not destroy each other's
# work: the plane's developer moves with git by hand, everyone else moves with
# this command. So update refuses outright to touch a tree that is dirty or
# off `main`, lands on the newest RELEASE TAG rather than main's tip (main is
# where the developer is working and is not a build anyone else should run),
# records where it came from so `--rollback` is real, re-applies everything
# installation touched, and finally runs doctor - an update that leaves the
# box red must say so, with the way back, rather than exit 0.
[ -n "${_CEL_UPDATE:-}" ] && return 0
_CEL_UPDATE=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/version.sh
. "${BASH_SOURCE[0]%/*}/version.sh"
# shellcheck source=lib/config.sh
. "${BASH_SOURCE[0]%/*}/config.sh"
# shellcheck source=lib/link.sh
. "${BASH_SOURCE[0]%/*}/link.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/run.sh
. "${BASH_SOURCE[0]%/*}/run.sh"
# shellcheck source=lib/install.sh
. "${BASH_SOURCE[0]%/*}/install.sh"   # extension_names
# shellcheck source=lib/gateway.sh
. "${BASH_SOURCE[0]%/*}/gateway.sh"   # gateway_refresh
# shellcheck source=lib/rt.sh
. "${BASH_SOURCE[0]%/*}/rt.sh"         # rt_build, rt_install_folder, rt_switch_hold, rt_ensure
# shellcheck source=lib/boxguard.sh
. "${BASH_SOURCE[0]%/*}/boxguard.sh"   # boxguard_wd_update_note
# shellcheck source=lib/update-hold.sh
. "${BASH_SOURCE[0]%/*}/update-hold.sh" # the hold: _uh_gate, the verbs, _update_dir

# THE BOX MOVES IN ONE STEP (docs/runtime.md). <target>'s runtime is built
# first, from a copy of that commit (lib/rt.sh rt_build), and installed in its
# own folder, while the checkout and `current` stay where they are: the
# steward and every other command keep running on them however long the
# build takes. Then, under the switch lock (rt_switch_hold, which first stops new
# ticks from running and waits for a tick in flight), the checkout moves to
# <target> and `current` to its folder, together. A build that fails moves
# nothing and says so; a switch
# that fails puts the checkout back. A folder kept from before (a rollback,
# or an update whose switch was refused) is switched to without building. A
# <target> with no Rust runtime moves the checkout alone. What follows a
# switch is the reconcile pass below, run by the code just installed.
# THE WAY BACK is `previous`, the commit a rollback returns to. An update writes it under the switch lock when nothing can refuse the
# move any more, and before the move: one killed right after moving rolls back to the commit it left. A move that then fails puts the
# old one back, so an update that changed nothing never costs the way back from the last one that did.
_update_previous_put() { # <commit, or nothing to take the record away>
  local f; f="$(_update_dir)/previous"
  if [ -z "$1" ]; then rm -f "$f"; return; fi
  mkdir -p "$(_update_dir)" && printf '%s\n' "$1" >"$f.new" && mv -f "$f.new" "$f"
}
_update_move() { # <target commit> <ff|reset> [the version it moves to, for the record of an update in spite of a hold]
  local target="$1" before here short rc=0 was=""
  local -a move=(merge --ff-only -q "$target")
  [ "$2" = ff ] || move=(reset --hard -q "$target")
  before="$(git -C "$CEL_ROOT" rev-parse HEAD)"
  here="$(git -C "$CEL_ROOT" rev-parse --short HEAD)"
  short="$(git -C "$CEL_ROOT" rev-parse --short "$target")"
  [ "$2" != ff ] || _update_before
  if [ ! -x "$(rt_bin_base)/$target/cel" ]; then
    rt_build "$target" || rc=$?
    [ "$rc" -ne 0 ] || rt_install_folder "$target" || rc=1
    if [ "$rc" -eq 1 ]; then
      _update_before_wait
      c_err "the runtime for $short did not build, so nothing moved: the plane stays at $here and the installed runtime keeps running everything, the steward included - fix the cause above and rerun cel update"
      return 1
    fi
  fi
  _update_before_wait
  rt_switch_hold || return 1
  # THE LAST LOOK (update-hold.sh _uh_move_refusal): a hold placed while this update ran stops it here, before the plane moves.
  # A rollback is a repair and does not come here.
  if [ "$2" = ff ] && ! _uh_move_refusal; then rt_switch_release; return 1; fi
  if [ "$(git -C "$CEL_ROOT" rev-parse HEAD)" != "$before" ] || [ -n "$(git -C "$CEL_ROOT" status --porcelain 2>/dev/null)" ]; then
    rt_switch_release
    c_err "the plane changed while the runtime for $short was built, so nothing moved - rerun cel update (the build is kept)"
    return 1
  fi
  if [ "$2" = ff ]; then
    was="$(cat "$(_update_dir)/previous" 2>/dev/null)" || was=""
    if ! _update_previous_put "$before"; then
      rt_switch_release
      c_err "the way back could not be written to $(_update_dir)/previous, so nothing moved"
      return 1
    fi
    _uh_despite_record "${3:-$short}"
  fi
  # a rollback: opened before the older build is in place, so one killed from here on leaves that build files it can read
  [ "$2" != reset ] || _update_mail_reopen_for_rollback
  if ! ( exec {_RT_SWITCH_FD}>&-; git -C "$CEL_ROOT" "${move[@]}" ); then
    [ "$2" != ff ] || _update_previous_put "$was"
    rt_switch_release
    c_err "could not move the plane to $short, so nothing moved - inspect above"
    return 1
  fi
  if [ "$rc" -ne 2 ] && ! ( exec {_RT_SWITCH_FD}>&-; rt_switch "$target" ); then
    ( exec {_RT_SWITCH_FD}>&-; git -C "$CEL_ROOT" reset --hard -q "$before" ) \
      || die "the runtime could not be switched to $short, and the plane could not be put back at $here - inspect above"
    [ "$2" != ff ] || _update_previous_put "$was"
    rt_switch_release
    c_err "the runtime could not be switched to $short, so the plane is back at $here and the runtime is unchanged"
    return 1
  fi
  rt_switch_release
  [ "$rc" -eq 2 ] || c_ok "runtime $short installed ($(rt_bin_dir)) and switched in with the checkout"
}

# THE RECONCILE PASS (docs/runtime.md): every `cel update` ends its runtime
# work here - after a pull, with nothing to pull, and after a rollback - so a
# setup step a commit adds runs on the update that brings it, and a box that
# missed one catches up on the next run. Each step converges on what the
# checkout wants, judged from the box's state, and is a no-op when the box
# already has it: the runtime (built only when `current` is not the
# checkout's); the sandbox units (rewritten only when they or their key file
# differ) and beside them core's A2A unit (setup_a2a_unit: running exactly
# while the owner has it on) - or, on a runtime without their jobs, both
# stopped and nothing written; the persistent Rust units (each restarted at
# most once, only when the runtime they were last started for is not
# `current`, or its files changed); the watchdog note;
# the disk timers' drop-ins (rewritten only when they differ); the decide
# bridge's timer (written and enabled only when its units differ -
# install_decide_bridge_units); the local-docker image (built only when
# missing or from another Dockerfile, skipped without Docker -
# sandbox_image_ensure); the kept product images no record names, swept once
# (_update_image_sweep); the Daytona snapshot, whose refresh is started
# detached when the default is not the installed image recipe's and never
# waited for (sandbox_snapshot_follow); the config sections renamed since the box was
# configured (_update_config_sections); and the retired delegation ledgers,
# archived (_update_archive_ledgers). Every step runs even when one before it
# failed; any failure fails the pass.
_update_reconcile() {
  local rc=0
  _update_config_sections
  if ! rt_ensure; then
    c_err "the runtime for $(git -C "$CEL_ROOT" rev-parse --short HEAD) did not build - see above; ported commands refuse until it does"
    rc=1
  fi
  RT_UNITS_STARTED=" " RT_UNITS_STALE=" "
  if rt_runtime_has_sandbox "$(rt_bin_dir)/cel"; then
    setup_sandbox_units --defer-restart || rc=1
    setup_a2a_unit --defer-restart || rc=1
    rt_units_follow_current || rc=1
  else
    sandbox_units_park || rc=1
    a2a_unit_park "runtime $(rt_runtime_commit 2>/dev/null | cut -c1-12) has no sandbox jobs" || rc=1
  fi
  boxguard_wd_update_note "$(rt_bin_dir)/cel-watchdog" "$(rt_checkout_commit 2>/dev/null || true)"
  _update_disk_units || rc=1
  # The Rex unit's log level (lib/rex.sh rex_log_level_units): written once, and
  # only when it differs; a unit cel cannot read is named and left as it is.
  . "${BASH_SOURCE[0]%/*}/rex.sh"
  rex_log_level_units || c_warn "the Rex unit's log level was left as it was - see above"
  install_decide_bridge_units || rc=1
  sandbox_image_ensure || rc=1
  _update_image_sweep
  sandbox_snapshot_follow
  _update_archive_ledgers
  return "$rc"
}

# THE KEPT PRODUCT IMAGES NO RECORD NAMES (lib/image.sh image_sweep_all): one
# sweep of every product's and variant's record per pass, so the kept images
# earlier promotions left behind go. Best effort: what the sweep cannot finish
# it says itself, and the pass goes on.
_update_image_sweep() { ( . "${BASH_SOURCE[0]%/*}/image.sh" && image_sweep_all ) || true; }

# CONFIG SECTIONS THAT WERE RENAMED. The triage classifier reads
# `classifier:`; a box configured before the rename holds the same keys under
# `console:`. That section is COPIED to `classifier:` - its keys and comments as
# they are, the file still 0600 - and then its provider key is MOVED: one copy
# of the secret, in the section the classifier reads. `console:` keeps its other
# keys, so a rollback to code that reads `console:` still finds them (its key
# has moved; set it again there for that rollback). Once: a box that already
# holds `classifier:` is left alone, and told only when the two differ - which
# also means the copy is skipped, so a second pass changes nothing. Never a
# failure of the pass: an uncopied section only leaves the classifier on its
# defaults.
_update_config_sections() {
  local rc=0 mrc=0
  cel_config_copy_section console classifier || rc=$?
  case "$rc" in
    0) cel_config_move_key console classifier key || mrc=$? ;;
    1) c_warn "$(cel_config_file) has console: and classifier: with different values - the classifier reads classifier: only; reconcile them by hand" ;;
    2) c_warn "could not copy console: to classifier: in $(cel_config_file) - the classifier stays on its defaults until the next cel update" ;;
  esac
  case "$mrc" in
    1) c_warn "$(cel_config_file) has console: and classifier: with different provider keys - the classifier reads classifier.key only; both are left as they are: reconcile them by hand" ;;
    2) c_warn "could not move the provider key from console: to classifier: in $(cel_config_file) - both copies stay until the next cel update" ;;
  esac
  return 0
}

# THE RETIRED FAN-OUT LEDGER, ARCHIVED. Nothing reads a workspace's
# .cel/delegations.json since fan-out was retired, but every workspace that
# ran workers still holds it, its backups and its lock files. Each is moved,
# under its own name, into .cel/archive/ - never deleted, never written over:
# a name already taken in the archive leaves the source where it is, with a
# warning. Two `cel update`s at once take turns on <ws>/.cel/archive.lock,
# and the move itself is no-clobber (`mv -n -T`: no overwrite, and a
# directory is never moved INTO a directory of the same name), judged by
# whether the source is gone - so a name taken between the check and the
# move still overwrites nothing. A second pass finds nothing to move. Never
# a failure of the pass: a ledger left in place is only clutter.
_update_archive_ledgers() {
  local ws wsdir cel f name n lk
  while IFS= read -r ws; do
    [ -n "$ws" ] || continue
    wsdir="$(registry_path "$ws" 2>/dev/null)" || continue
    cel="$wsdir/.cel"
    [ -n "$wsdir" ] && [ -d "$cel" ] || continue
    if ! { exec {lk}>>"$cel/archive.lock"; } 2>/dev/null; then
      c_warn "$ws: cannot open $cel/archive.lock - its delegation ledger is left where it is"; continue
    fi
    if ! flock -w 10 "$lk"; then
      exec {lk}>&-
      c_warn "$ws: another cel update holds $cel/archive.lock - its delegation ledger is left for the next pass"; continue
    fi
    n=0
    for f in "$cel/delegations.json" "$cel"/delegations.json.bak* "$cel/delegations.json.lock" "$cel/delegations.lock"; do
      [ -e "$f" ] || [ -L "$f" ] || continue
      name="${f##*/}"
      if [ -e "$cel/archive/$name" ] || [ -L "$cel/archive/$name" ]; then
        c_warn "$ws: $cel/archive/$name already exists - $f is left where it is; move it by hand"
        continue
      fi
      mkdir -p "$cel/archive" && mv -n -T -- "$f" "$cel/archive/$name" 2>/dev/null
      if [ -e "$f" ] || [ -L "$f" ]; then
        c_warn "$ws: $f was not moved into $cel/archive/ (the name was taken, or the move failed) - left where it is; move it by hand"
      else
        n=$((n + 1))
      fi
    done
    exec {lk}>&-
    [ "$n" -eq 0 ] || c_ok "$ws: archived the retired delegation ledger ($n file(s)) in $cel/archive/"
  done < <(registry_names 2>/dev/null)
  return 0
}

# The pass as the code JUST PULLED defines it: the process running this holds
# the code from before the pull, whose pass would miss any step the pull
# added. A child `cel update --reconcile` loads the new lib/; it exits 3 when
# its pass ran but did not complete. Any other failure means the pulled code
# could not run the pass at all (broken, or without --reconcile): this
# process's own pass runs instead, so the box is never left unreconciled.
_update_reconcile_fresh() {
  local rc=0
  if [ -x "$CEL_ROOT/bin/cel" ] && [ -z "${CEL_UPDATE_INPROC:-}" ]; then
    # the pass this update was admitted under (cmd_update): the child reads it and takes it off its environment
    CEL_UPDATE_ADMITTED=1 "$CEL_ROOT/bin/cel" update --reconcile || rc=$?
    case "$rc" in
      0) return 0 ;;
      3) return 1 ;;
    esac
    c_warn "the pulled bin/cel could not run the reconcile pass (exit $rc) - running this update's own pass instead"
  fi
  _update_reconcile
}

# THE DISK TIMERS FOLLOW `current` (docs/disk-headroom.md): after every
# switch, their drop-ins point at `cel disk <mode>`, or back at the installed
# Python controller when `current` predates `cel disk` (a rollback). A
# refusal leaves the drop-ins as they were - each still runs something -
# says how to finish, and fails the pass, so the update reports incomplete.
_update_disk_units() {
  install_disk_units && return 0
  c_warn "the disk timers were not switched (see above); they keep running their current command - finish later with: cel setup"
  return 1
}

# BEFORE A ROLLBACK SWITCHES `current`: when the runtime it switches to has no
# `cel disk` and the timers run `current`'s, the timers are first pointed back
# at the Python controller. If that is refused, the rollback stops here with
# `current` untouched - switching would leave all four timers failing.
# A forward switch has no such window: the new runtime has `cel disk`, and a
# drop-in still on Python keeps running Python until the writer moves it.
_update_disk_before_rollback() { # <commit>
  local bin has=1
  bin="$(rt_bin_base)/$1/cel"
  if [ -x "$bin" ]; then _disk_runtime_has_disk "$bin" || has=0
  elif ! git -C "$CEL_ROOT" cat-file -e "$1:rust/crates/cel-disk/src/controller.rs" 2>/dev/null; then has=0; fi
  [ "$has" = 0 ] && disk_dropins_name_current || return 0
  install_disk_units --python && return 0
  c_err "rollback stopped: the runtime at ${1:0:12} has no cel disk, and the disk timers could not be pointed back at the Python controller (see above) - switching now would break all four timers. Fix the cause and rerun cel update --rollback, or run cel setup"
  return 1
}

# A build of an older mailbox protocol reads a workspace's files alone. Those of a workspace whose mail is in its store
# are sealed, as they were at the switch: that build would show their old mail as new, and lose what is sent. So its mail
# comes back to the files first (docs/mailbox-contract.md). A switch that stopped can leave the files sealed too, and the
# same command unseals them. This box's own folder is looked at as well as the one a caller names.
_update_mail_before_rollback() { # <commit>
  local own to d f ws sealed=()
  own="$(rt_checkout_mailbox_protocol)" || own=""
  to="$(rt_checkout_mailbox_protocol "$1")" || to=0
  [ -z "$own" ] || [ "$to" -lt "$own" ] || return 0
  for d in "${XDG_DATA_HOME:-$HOME/.local/share}/cel/inbox" ${CEL_INBOX_DIR:+"$CEL_INBOX_DIR"}; do
    for f in "$d"/*.jsonl; do
      ws="${f##*/}"; ws="${ws%.jsonl}"
      [[ "$ws" == *.* || " ${sealed[*]} " == *" $ws "* ]] || [ ! -f "$f" ] || (( 8#$(stat -Lc %a "$f") & 0200 )) || sealed+=("$ws")
    done
  done
  [ "${#sealed[@]}" -gt 0 ] || return 0
  c_err "rollback stopped, and nothing was changed: the mail files of ${sealed[*]} are sealed: the mail is in a store, or a switch to one stopped. The build at ${1:0:12} cannot read a store (mailbox protocol $to, this build's is ${own:-not known}). Bring it back to the files first: $(printf 'cel store back %s; ' "${sealed[@]}")then roll back"
  return 1
}

# A ROLLBACK OPENS THE CLOSED MAIL FILES of the folders _update_mail_before_rollback looks at: a mailbox, archive or cursor
# closed by a switch is mode 000, and is given 0444 back. A build from before closed files opens its files with a plain
# open, which a closed file refuses. It runs twice. Just before the plane moves (_update_move): the older build has no
# code to do it, so a rollback killed after the move would leave the files closed for good. And again after the move, since
# a tick of this build's steward that was already running can close them in between. A build that closes files closes them
# again at its own next look, so a move that failed needs nothing undone. The store (.db) and folders are not touched. A
# file that cannot be changed is named, with the command to run by hand, and the rollback goes on.
_update_mail_reopen_for_rollback() {
  local d f name ws names=()
  for d in "${XDG_DATA_HOME:-$HOME/.local/share}/cel/inbox" ${CEL_INBOX_DIR:+"$CEL_INBOX_DIR"}; do
    for f in "$d"/*.jsonl "$d"/*.cursor; do
      [ -f "$f" ] && [ ! -L "$f" ] || continue
      [ "$(stat -c %a "$f")" = 0 ] || continue
      # under the folder's lock, as every mode change is: a reader's moment (cel-store's modes.rs) puts back the mode it found
      if flock -w 5 "$d" chmod 0444 "$f"; then
        name="${f##*/}"; ws="${name%%.*}"
        names+=("$ws")
      else
        c_warn "rollback: $f is closed and could not be given its 0444 mode back, so an older build cannot read it: run chmod 0444 '$f' by hand"
      fi
    done
  done
  [ "${#names[@]}" -gt 0 ] || return 0
  local list
  list="$(printf '%s\n' "${names[@]}" | sort -u | paste -sd, - | sed 's/,/, /g')"
  c_ok "opened the closed mail files of $list: 0444 again, as an older build reads them"
}

# WHICH STREAM THIS BOX FOLLOWS. A box on the `main` channel is told about
# COMMITS, because a release tag alone hides how far past it main has moved; a
# box on `release` compares against the newest release tag, which is the
# default because releases are what users should run.
# The dashboard's "main +N: run cel update" line is this file (tools/dash/server.mjs). The steward writes it, and looks
# again only once a day, so an update that left the box level drops it: it asked for what has just been done.
_update_notice_answered() { rm -f "$(_update_dir)/available" || true; }

_update_channel() {
  local c
  c="$(cel_config_get update channel)"
  case "$c" in main) printf 'main' ;; *) printf 'release' ;; esac
}

_update_set_channel() { # <main|release>
  case "$1" in
    main | release) ;;
    *) die "cel update --channel: unknown channel '$1' (want main or release)" ;;
  esac
  cel_config_set update channel "$1"
  c_ok "update channel: $1 ($(cel_config_file))"
  return 0
}

# Both channels open with the same two lines, because "what am I running" is
# the first question every one of these surfaces answers.
_update_header() { # <newest-tag-or-empty>
  printf '  installed  v%s  %s  (%s)\n' "$(cel_build_version)" "$(cel_build_sha)" "$(cel_build_branch)"
  if [ -n "${1:-}" ]; then
    printf '  newest tag v%s\n' "$1"
  else
    printf '  newest tag none reachable\n'
  fi
}

# The `[Unreleased]` notes that exist on origin/main and not here: commit
# subjects say what was done, this says what it means for the person reading.
_update_unreleased_diff() {
  local here there
  here="$(_update_unreleased_section HEAD)"
  there="$(_update_unreleased_section origin/main)"
  [ -n "$there" ] || return 0
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$here" in *"$line"*) continue ;; esac
    printf '%s\n' "$line"
  done <<<"$there"
  return 0
}

_update_unreleased_section() { # <rev>
  git -C "$CEL_ROOT" show "$1:CHANGELOG.md" 2>/dev/null \
    | awk 'index($0, "## [Unreleased]") == 1 { p = 1; next } p && /^## \[/ { exit } p { print }' || true
}

# Read-only checks are allowed on any tree; anything that moves HEAD is not.
_update_require_pristine() {
  local branch
  if [ -n "$(git -C "$CEL_ROOT" status --porcelain 2>/dev/null)" ]; then
    die "the plane has uncommitted changes - cel update will not touch them (the plane's developer moves with git; users move with cel update)"
  fi
  branch="$(git -C "$CEL_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  if [ "$branch" != main ]; then
    die "the plane is on branch '$branch', not main - cel update will not touch it (the plane's developer moves with git; users move with cel update)"
  fi
  return 0
}

# Only what you have NOT got yet. The installed version's own section is
# history, and printing it makes the notice look like noise.
_update_changelog_since() { # <installed> <available>
  local inst="$1" avail="$2" f="$CEL_ROOT/CHANGELOG.md" v
  if [ ! -f "$f" ]; then return 0; fi
  while read -r v; do
    [ -n "$v" ] || continue
    cel_version_lt "$inst" "$v" || continue
    if cel_version_lt "$avail" "$v"; then continue; fi
    awk -v want="## [$v]" '
      index($0, want) == 1 { p = 1; print; next }
      p && /^## \[/ { exit }
      p { print }' "$f"
  done < <(grep -o '^## \[[0-9][^]]*\]' "$f" | sed 's/^## \[//; s/\]$//')
}

# The symlink layer is applied by the code the update just installed. This
# process sourced lib/link.sh before its pull, so a release that changes what
# linking does - fetching a vendored skill's npm inputs, retiring a skills
# directory - would otherwise take effect only on the update after it (the
# update to the vendored UI skills linked them all but fetched nothing). The
# workspace, dashboard and pages steps below already run the new bin/cel.
# The child runs under the same -euo pipefail as bin/cel, so a step that fails
# inside link_all fails the update exactly as it did in-process.
_update_link_fresh() {
  if [ -f "$CEL_ROOT/lib/link.sh" ] && [ -f "$CEL_ROOT/lib/install.sh" ] && [ -z "${CEL_UPDATE_INPROC:-}" ]; then
    CEL_ROOT="$CEL_ROOT" "${BASH:-bash}" -euo pipefail -c \
      '. "$CEL_ROOT/lib/link.sh"; . "$CEL_ROOT/lib/install.sh"; link_all'
  else
    link_all
  fi || { c_err "re-linking with the code at $(git -C "$CEL_ROOT" rev-parse --short HEAD 2>/dev/null) failed (see above)"; return 1; }
}

# Everything the installation touched, in one place: the symlink layer and the
# claude settings merge (link_all -> link_claude_prefs registers the hook block
# in ~/.claude/settings.json), every workspace's scoped links, and the box
# services whose running processes still carry the old code. An old steward
# timer is rewritten by the doctor run in _update_verify (lib/steward_timer.sh).
_update_reapply() {
  c_hd "Re-applying"
  _update_link_fresh || return 1
  local ws
  for ws in $(registry_names 2>/dev/null); do
    "$CEL_ROOT/bin/cel" ws sync "$ws" || c_warn "ws sync $ws failed"
  done
  # One dashboard for the box; its restart also stops any server a workspace
  # still runs of its own, so the old ports can redirect.
  _update_dash_restart
  "$CEL_ROOT/bin/cel" pages --restart || c_warn "pages did not restart"
  "$CEL_ROOT/bin/cel" pages --public --restart || c_warn "public pages did not restart"
}

# THE DASHBOARD SERVES WHAT WAS INSTALLED. `cel dash --restart` succeeds only
# when the restarted server's /api/version names the installed commit
# (lib/dash.sh); anything else leaves the page and its server apart, and a
# screen whose feed changed shape shows nothing. A warning here can scroll by
# unread, so root is told too - once, under one key, while it stays open - and
# the item is taken down by the next restart (or doctor) that finds the
# dashboard on the installed commit. Its output is read back from a file, not
# a command substitution: a server it forks would otherwise hold the read open.
_update_dash_restart() {
  local out f rc=0 sha why
  f="$(mktemp)"
  "$CEL_ROOT/bin/cel" dash --restart >"$f" 2>&1 || rc=$?
  out="$(cat "$f")"; rm -f "$f"
  [ -z "$out" ] || printf '%s\n' "$out"
  declare -F _steward_timer_resolve >/dev/null || . "${BASH_SOURCE[0]%/*}/steward_timer.sh"
  sha="$(git -C "$CEL_ROOT" rev-parse --short HEAD 2>/dev/null)"
  if [ "$rc" -eq 0 ]; then
    _steward_timer_resolve dash-not-current "the dashboard serves the installed commit $sha"
    return 0
  fi
  why="$(printf '%s\n' "$out" | sed 's/\x1b\[[0-9;]*m//g; s/^ *\(✗\|!\|✓\) //; s/^dash: //' | grep . | tail -n1 || true)"
  c_warn "the dashboard did not restart onto $sha - root is told"
  _steward_timer_notice dash-not-current \
    "cel update installed $sha, but the dashboard did not restart onto it (${why:-cel dash --restart failed}), so its pages can show old or broken screens. Restart it with: cel dash --restart - cel doctor names the commit it serves. The update's full output: $(_update_dir)/last.log"
}

# --- agents and gateway ------------------------------------------------------
# Celestial being current says nothing about the coding agents it launches,
# so the components below run on EVERY update, whether or not the plane's own
# git moved, each through the agent's OWN installer (agents.yaml `update:`),
# and report what actually happened per component: old version, new version,
# and - because an updater that exits 0 can still leave an agent behind - the
# published latest. A failed or still-behind component is a non-success exit
# with the way forward; the command is idempotent, so the way forward is "fix
# the cause, rerun".
# No live session is signalled or restarted by any of it.

_update_semver() { grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true; }

_update_agent_version() { # <agent> -> X.Y.Z, or fails when not installed/readable
  local bin cmd out
  bin="$(agent_get "$1" bin)"
  [ -n "$bin" ] && have "$bin" || return 1
  cmd="$(agent_get "$1" version_cmd)"; [ -n "$cmd" ] || cmd="$bin --version"
  out="$(bash -c "$cmd" 2>/dev/null)" || return 1
  out="$(printf '%s' "$out" | _update_semver)"
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

# The latest STABLE published version, or empty when none is declared or the
# lookup failed (never treated as "current" - the line says "latest unknown").
_update_agent_latest() { # <agent>
  local c out
  c="$(agent_update_get "$1" latest)"
  [ -n "$c" ] || return 0
  out="$(_update_timeout 60 bash -c "$c" 2>/dev/null)" || return 0
  printf '%s' "$out" | _update_semver
}

_update_timeout() { # <secs> <cmd...>
  local secs="$1"; shift
  if have timeout; then timeout "$secs" "$@"; else "$@"; fi
}

# A pin by name: `update.hold` in the box config (comma or space separated) or
# CEL_UPDATE_HOLD. Reported, never silently called current.
_update_held() { # <agent>
  local h; h="$(cel_config_get update hold) ${CEL_UPDATE_HOLD:-}"; h="${h//,/ }"
  case " $h " in *" $1 "*) return 0 ;; esac
  return 1
}

# A pin in the repo: an agent agents.yaml keeps at `version` on purpose
# (`update.pinned` says why; its updater reinstalls that release). Its pin, or
# empty for an agent that follows the newest release.
_update_agent_pin() { # <agent>
  [ -n "$(agent_update_get "$1" pinned)" ] || return 0
  agent_get "$1" version
}

# A third-party CLI that did not update, with the version it stayed on (? when
# it cannot be read): the update's last line names each (_update_finish).
_update_cli_behind() { # <agent> <version>
  _UPDATE_CLIS+="$1 $2"$'\n'
}

# read-only: installed vs latest per installed agent, a pinned one vs its pin;
# 1 when any is behind
_update_agents_check() {
  local a inst latest pin note rc=0 shown=0
  for a in $(agent_names); do
    [ -n "$(agent_update_get "$a" command)" ] || continue
    inst="$(_update_agent_version "$a")" || continue
    [ "$shown" -eq 1 ] || { c_hd "Agents"; shown=1; }
    latest="$(_update_agent_latest "$a")"
    pin="$(_update_agent_pin "$a")"
    if [ -n "$pin" ] && [ "$inst" != "$pin" ]; then
      printf '  %s %s (pin %s)\n' "$a" "$inst" "$pin"; rc=1
    elif [ -n "$pin" ]; then
      note=""; ! cel_version_lt "$pin" "$latest" || note="; $latest published"
      printf '  %s %s (pin %s: current%s)\n' "$a" "$inst" "$pin" "$note"
    elif [ -z "$latest" ]; then
      printf '  %s %s (latest unknown)\n' "$a" "$inst"
    elif cel_version_lt "$inst" "$latest"; then
      printf '  %s %s (latest %s)\n' "$a" "$inst" "$latest"; rc=1
    else
      printf '  %s %s (current)\n' "$a" "$inst"
    fi
  done
  return "$rc"
}

# The way back is recorded THE MOMENT a version moved - success, failure and
# still-behind alike (an updater can move the version and then fail) - and
# durably: every change to the record, adding an entry or dropping one that was
# rolled back, is merged under a lock, written to a unique temp file and
# renamed, so a kill mid-write leaves the previous record intact, never a torn
# file, and two writers never lose each other's entries.
_update_previous_edit() { # <jq-filter> [jq-args...]
  local filter="$1" f tmp; shift
  f="$(_update_dir)/agents-previous.json"
  mkdir -p "$(_update_dir)" || return 1
  (
    flock -x 9 || exit 1
    tmp="$(mktemp "$f.XXXXXX")" || exit 1
    { if [ -s "$f" ] && jq -e . "$f" >/dev/null 2>&1; then cat "$f"; else printf '{}'; fi; } \
      | jq -c "$@" "$filter" >"$tmp" || { rm -f "$tmp"; exit 1; }
    mv -f "$tmp" "$f"
  ) 9>"$f.lock"
}

_update_record_previous() { # <agent> <old version>
  _update_previous_edit '.[$a] = (.[$a] // $v)' --arg a "$1" --arg v "$2"
}

# 0; 2 when only third-party CLIs did not update (each recorded with the
# version it stayed on, _update_cli_behind); 1 when Celestial's own part of
# this step failed (the rollback record could not be written).
_update_agents() {
  local a bin cmd old new latest pin lead side out rc=0 shown=0 held="" pinned="" f why
  _UPDATE_CLIS=""
  c_hd "Agents"
  for a in $(agent_names); do
    cmd="$(agent_update_get "$a" command)"
    [ -n "$cmd" ] || continue
    bin="$(agent_get "$a" bin)"
    if ! have "$bin"; then
      printf '  %s not installed - cel setup installs it\n' "$a"; continue
    fi
    # A dead mise shim (its npm package under a node that is no longer
    # active) is put back under the active node first: its updater would only
    # run through the dead shim. Nothing else is installed here. One whose
    # check timed out (a hung mise) is skipped - its version read and updater
    # would only hang in the same mise - and the update ends non-zero: an
    # agent not updated is never reported as a finished update.
    local vrc=0
    install_agent_revive "$a" || vrc=$?
    case "$vrc" in
      0) ;;
      2) shown=1; _update_cli_behind "$a" "?"; c_err "$a NOT updated: mise did not settle whether $bin runs - rerun cel update once mise answers"; continue ;;
      *) shown=1; _update_cli_behind "$a" "?"; continue ;;
    esac
    shown=1
    old="$(_update_agent_version "$a")" || old="?"
    if _update_held "$a"; then
      printf '  %s %s held (update.hold: a pin of this agent in the box config, not the update hold) - not updated\n' "$a" "$old"
      held="$held $a"; continue
    fi
    local ok=1
    out="$(_update_timeout "${CEL_UPDATE_AGENT_TIMEOUT:-900}" bash -e -u -o pipefail -c "$cmd" 2>&1)" || ok=0
    new="$(_update_agent_version "$a")" || new="?"
    # a version that moved is recorded BEFORE any failure branch
    if [ "$old" != "?" ] && [ "$new" != "?" ] && [ "$old" != "$new" ]; then
      _update_record_previous "$a" "$old" || { c_err "$a: could not record previous version $old in $(_update_dir)"; rc=1; }
    fi
    if [ "$ok" -eq 0 ]; then
      c_err "$a $old: update FAILED${new:+ (now $new)} - $(printf '%s' "$out" | tail -1 | cut -c1-160)"
      if [ "$new" != "?" ]; then _update_cli_behind "$a" "$new"; else _update_cli_behind "$a" "$old"; fi
      continue
    fi
    if [ "$new" = "?" ]; then
      c_err "$a: the updater succeeded but the installed version cannot be read ($bin --version)"
      _update_cli_behind "$a" "?"; continue
    fi
    latest="$(_update_agent_latest "$a")"
    pin="$(_update_agent_pin "$a")"
    # A pinned agent is current AT its pin: a newer release upstream is named
    # under Pinned exceptions below, never a failure. Off its pin, it failed.
    if [ -n "$pin" ] && [ "$new" != "$pin" ]; then
      lead="$a still $new" side=below
      cel_version_lt "$new" "$pin" || { lead="$a $new" side=above; }
      c_err "$lead after its updater ran, $side its pin $pin - NOT current (an updater that exits 0 is not proof)"
      _update_cli_behind "$a" "$new"
    elif [ -n "$pin" ]; then
      if [ "$old" != "$new" ]; then printf '  %s %s -> %s (pin %s)\n' "$a" "$old" "$new" "$pin"
      else printf '  %s %s (pin %s: current)\n' "$a" "$new" "$pin"; fi
      pinned+="$a $pin $latest"$'\n'
    elif [ -n "$latest" ] && cel_version_lt "$new" "$latest"; then
      c_err "$a still $new after its updater ran, latest $latest - NOT current (an updater that exits 0 is not proof)"
      _update_cli_behind "$a" "$new"
    elif [ "$old" != "$new" ]; then
      printf '  %s %s -> %s%s\n' "$a" "$old" "$new" "${latest:+ (latest $latest)}"
    else
      if [ -n "$latest" ]; then printf '  %s %s (current)\n' "$a" "$new"
      else printf '  %s %s (updater reports nothing newer; published latest unknown)\n' "$a" "$new"; fi
    fi
  done
  [ "$shown" -eq 1 ] || printf '  no coding agent with an update command is installed\n'
  # Pins are reported by name, never folded into "current".
  f="$(agent_get pi extensions_file)"
  if [ -n "$held$pinned" ] || { have pi && [ -n "$f" ] && [ -s "$CEL_ROOT/$f" ]; }; then
    c_hd "Pinned exceptions"
    for a in $held; do printf '  %s held by update.hold (a pin in the box config; cel update hold is the box-wide hold) - remove it from the box config to update\n' "$a"; done
    while read -r a pin latest; do
      [ -n "$a" ] || continue
      why="$(agent_update_get "$a" pinned)"
      if cel_version_lt "$pin" "$latest"; then
        printf '  %s pinned at %s on purpose (%s); %s is published - to move it, bump agents.%s.version and its assets in agents.yaml\n' \
          "$a" "$pin" "$why" "$latest" "$a"
      else
        printf '  %s pinned at %s on purpose (%s) - the pin is agents.%s.version in agents.yaml\n' "$a" "$pin" "$why" "$a"
      fi
    done <<<"$pinned"
    if have pi && [ -n "$f" ] && [ -s "$CEL_ROOT/$f" ]; then
      printf '  pi extensions pinned by %s (%s) - raised to the pin, never downgraded, in the Pi extensions step; bump the pin in the repo\n' \
        "$f" "$(extension_names pi 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
    fi
  fi
  [ "$rc" -eq 0 ] || return 1
  [ -z "$_UPDATE_CLIS" ] || return 2
  return 0
}

# --- pi extensions and built-in MCP ------------------------------------------
# Two sources of pi startup warnings, both fixed by SUPPORTED means rather
# than patching node_modules or hiding the output:
#  1. an extension release that carries its own `typebox` dependency (older
#     pi-subagents, rpiv-todo) - fixed by upgrading to the pinned release that
#     declares it a peer, through `pi install`;
#  2. pi-mcp-adapter registering /mcp over pi's built-in MCP - fixed by moving
#     the adapter-effective server definitions into pi's own mcp.json and then
#     removing the adapter with `pi remove`.
# Upgrade-only (never downgrades an extension that is ahead of its pin),
# idempotent, and a failure leaves the previous state in place and is
# reported, not hidden.

_update_pi_dir() { gateway_pi_dir; }
# pi reads PI_CODING_AGENT_DIR; cel resolves the root it manages. Every
# pi call here pins the former to the latter so the directory written is the
# directory pi reads, whatever the caller's environment carries.
_update_pi() { PI_CODING_AGENT_DIR="$(_update_pi_dir)" pi "$@"; }

_update_pkg_version() { # <npm name> -> installed version or empty
  jq -r '.version // empty' "$(_update_pi_dir)/npm/node_modules/$1/package.json" 2>/dev/null || true
}

_update_pi_extensions() {
  have pi || return 0
  local f line name want have_v rc=0 shown=0
  f="$(agent_get pi extensions_file)"
  [ -n "$f" ] && [ -s "$CEL_ROOT/$f" ] || return 0
  c_hd "Pi extensions"
  while IFS= read -r line; do
    case "$line" in ''|\#*) continue ;; esac
    name="${line%@*}"; want="${line##*@}"
    [[ "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    have_v="$(_update_pkg_version "$name")"
    if [ -n "$have_v" ] && ! cel_version_lt "$have_v" "$want"; then
      printf '  %s %s (pin %s: current)\n' "$name" "$have_v" "$want"; continue
    fi
    shown=1
    if ! _update_pi install "npm:$line" >/dev/null 2>&1; then
      c_err "$name ${have_v:-missing}: pi install npm:$line FAILED - previous version left in place"; rc=1; continue
    fi
    # (`pi install` replaces the existing spec of the same package: verified on pi
    # 1.2.0. A `pi remove` of the old spec would remove the NEW install too.)
    have_v="${have_v:-missing}"
    printf '  %s %s -> %s\n' "$name" "$have_v" "$(_update_pkg_version "$name")"
  done < "$CEL_ROOT/$f"
  [ "$shown" -eq 1 ] || true
  return "$rc"
}

# Servers the legacy adapter serves on this box, from the host config it
# imports (~/.claude.json user scope). Definitions are copied VERBATIM (command,
# args, env, headers, type, url): values are never printed, only names.
# Every user-level host config the adapter imports from (its IMPORT_PATHS and
# shared-global file, read from the installed adapter's config.ts for 2.34.0).
# Merged here; conflicting definitions of one name, an unreadable file, or a
# source we cannot convert (codex/opencode) are BLOCKERS, collected in
# UPD_MCP_BLOCK so the adapter is kept with the reason instead of losing a server.
_update_pi_mcp_files() {
  printf '%s\n' "$HOME/.config/mcp/mcp.json" "$HOME/.cursor/mcp.json" "$HOME/.claude/mcp.json" \
    "$HOME/.claude.json" "$HOME/.claude/claude_desktop_config.json" "$HOME/.windsurf/mcp.json"
}

_update_pi_mcp_sources() { # sets UPD_MCP_SRC (JSON object name -> definition) and UPD_MCP_BLOCK; NOT run in a subshell
  local f js out='{}' name a b
  for f in $(_update_pi_mcp_files); do
    [ -e "$f" ] || continue
    js="$(jq -c '(.mcpServers // {}) | with_entries(select(.value | type == "object"))' "$f" 2>/dev/null)" \
      || { UPD_MCP_BLOCK="$UPD_MCP_BLOCK; $f exists but is not readable JSON"; continue; }
    for name in $(jq -r 'keys[]' <<<"$js"); do
      a="$(jq -c --arg n "$name" '.[$n]' <<<"$out")"; b="$(jq -c --arg n "$name" '.[$n]' <<<"$js")"
      if [ "$a" != null ] && [ "$a" != "$b" ]; then
        UPD_MCP_BLOCK="$UPD_MCP_BLOCK; server $name is defined differently in two host configs ($f)"
      fi
    done
    out="$(jq -c --argjson js "$js" '$js + .' <<<"$out")"
  done
  # sources the adapter reads that this migration does not convert
  for f in "$HOME/.codex/config.toml" "$HOME/.codex/config.json"; do
    [ -e "$f" ] && grep -q 'mcp' "$f" 2>/dev/null && UPD_MCP_BLOCK="$UPD_MCP_BLOCK; $f carries MCP definitions that are not migrated"
  done
  f="$HOME/.config/opencode/opencode.json"
  if [ -e "$f" ] && jq -e '(.mcp // {}) | length > 0' "$f" >/dev/null 2>&1; then
    UPD_MCP_BLOCK="$UPD_MCP_BLOCK; $f carries MCP definitions that are not migrated"
  fi
  UPD_MCP_SRC="$out"
}

# The built-in client's server schema (pi 1.2.0 docs/mcp.md). Anything outside it
# (the adapter's directTools/toolPrefix/include/excludeTools/approveTools/lifecycle,
# top-level settings/imports/claudePlugins) has no proven built-in equivalent.
_update_pi_mcp_foreign_keys() { # <mcp.json content> -> JSON list of offending paths
  jq -c '
    ((keys - ["mcpServers", "autoEnableCodemode"]) | map("top-level " + .)) as $top
    | ([ (.mcpServers // {}) | to_entries[] | .key as $n
        | (.value | keys - ["command","args","env","cwd","url","headers","oauth","type","timeout","enabled","exposure","toolExposure","description"])[]
        | "server " + $n + " key " + . ]) as $srv
    | $top + $srv' <<<"$1"
}

_update_pi_mcp() {
  have pi || return 0
  local pkgs adapter settings mcp src cur merged tmp name missing="" pending="" rc=0
  settings="$(_update_pi_dir)/settings.json"
  adapter="$(jq -r '[.packages[]? | strings | select(startswith("npm:pi-mcp-adapter"))] | .[0] // empty' "$settings" 2>/dev/null || true)"
  [ -n "$adapter" ] || return 0
  c_hd "Pi MCP (built-in replaces pi-mcp-adapter)"
  mcp="$(_update_pi_dir)/mcp.json"
  UPD_MCP_BLOCK=""; UPD_MCP_SRC="{}"
  _update_pi_mcp_sources
  src="$UPD_MCP_SRC"
  cur='{}'; [ -s "$mcp" ] && cur="$(jq -c '.' "$mcp" 2>/dev/null)" || true
  [ -n "$cur" ] || { c_err "$mcp is not valid JSON - left untouched; adapter kept"; return 1; }
  # existing built-in entries win; only missing names are added. A migrated
  # entry without an `exposure` gets the built-in default stated explicitly
  # (codemode: reachable on demand, not declared to the model) - the closest
  # match to the adapter's single proxy tool, which also declared no per-server
  # tools.
  merged="$(jq -c --argjson src "$src" '.mcpServers = (($src | map_values(. + (if has("exposure") then {} else {exposure: "codemode"} end))) + (.mcpServers // {}))' <<<"$cur")" || { c_err "could not merge MCP definitions - adapter kept"; return 1; }
  local foreign; foreign="$(_update_pi_mcp_foreign_keys "$merged")"
  if [ "$foreign" != "[]" ]; then
    UPD_MCP_BLOCK="$UPD_MCP_BLOCK; settings with no proven built-in equivalent: $(jq -r 'join(", ")' <<<"$foreign")"
  fi
  if [ -n "$UPD_MCP_BLOCK" ]; then
    c_err "MCP migration blocked (nothing written, adapter kept):${UPD_MCP_BLOCK#;}"
    return 1
  fi
  if [ "$merged" != "$cur" ]; then
    mkdir -p "$(dirname "$mcp")"
    tmp="$(mktemp "$(dirname "$mcp")/.mcp.XXXXXX")"
    ( umask 077; printf '%s\n' "$(jq . <<<"$merged")" >"$tmp" ) && chmod 600 "$tmp" && mv "$tmp" "$mcp" \
      || { rm -f "$tmp"; c_err "could not write $mcp - adapter kept"; return 1; }
  fi
  # Proof against the OBSERVED contract (pi 1.2.0): `pi mcp list --json` prints
  # {servers:[{name,scope,source,enabled,exposure,transport,state,tools[]}],errors[]}
  # with state "connected" | "needs-auth" | ... and exits 1 when any server is
  # not connected. Presence in mcp.json is not proof: a stdio server must be
  # connected AND have discovered tools; an HTTP server that is "needs-auth" is
  # a pending sign-in (`pi mcp login <server>`), never assumed fine.
  local listed st nt; listed="$(_update_pi mcp list --json 2>/dev/null)" || true
  [ -n "$listed" ] && jq -e '.servers | type == "array"' <<<"$listed" >/dev/null 2>&1 || listed='{"servers":[]}'
  for name in $(jq -r 'keys[]' <<<"$src"); do
    jq -e --arg n "$name" '.mcpServers[$n] != null' "$mcp" >/dev/null 2>&1 || { missing="$missing $name"; continue; }
    st="$(jq -r --arg n "$name" '[.servers[] | select(.name == $n)][0].state // "absent"' <<<"$listed")"
    nt="$(jq -r --arg n "$name" '[.servers[] | select(.name == $n)][0].tools // [] | length' <<<"$listed")"
    if [ "$(jq -r --arg n "$name" '.[$n].url // empty' <<<"$src")" != "" ]; then
      [ "$st" = connected ] && [ "$nt" -gt 0 ] || pending="$pending $name($st)"
    else
      [ "$st" = connected ] && [ "$nt" -gt 0 ] || missing="$missing $name($st,$nt tools)"
    fi
  done
  if [ -n "$missing" ]; then c_err "MCP servers not migrated:$missing - adapter kept"; return 1; fi
  if [ -n "$pending" ]; then
    c_err "MCP server(s)$pending need the built-in client signed in (PI_CODING_AGENT_DIR=<root> pi mcp login <server>) - adapter kept so nothing loses access; rerun cel update afterwards"
    return 1
  fi
  if _update_pi remove "$adapter" >/dev/null 2>&1; then
    printf '  migrated: %s; removed %s\n' "$(jq -r 'keys | join(", ")' <<<"$src")" "$adapter"
    printf '  tool access changes path, not names: the adapter exposed one `mcp` proxy tool; the built-in client registers mcp__<server>__<tool> (exposure codemode) - project-level .mcp.json/.pi/mcp.json are not touched.\n'
  else
    c_err "pi remove $adapter FAILED - definitions are migrated, adapter still installed"; rc=1
  fi
  return "$rc"
}

# Restore what an update changed, where the agent DECLARES a way (agents.yaml
# update.rollback); one that does not is named with its old version, never
# guessed at. Entries are dropped as they succeed, so a rerun resumes.
_update_agents_rollback() {
  local f a old cmd now rc=0
  f="$(_update_dir)/agents-previous.json"
  [ -s "$f" ] || return 0
  c_hd "Rolling agents back"
  for a in $(jq -r 'keys[]' "$f"); do
    old="$(jq -r --arg a "$a" '.[$a]' "$f")"
    cmd="$(agent_update_get "$a" rollback)"
    if [ -z "$cmd" ]; then
      printf '  %s was %s - no declared rollback; reinstall it with its own installer\n' "$a" "$old"; continue
    fi
    if CEL_OLD_VERSION="$old" _update_timeout "${CEL_UPDATE_AGENT_TIMEOUT:-900}" bash -e -u -o pipefail -c "$cmd" >/dev/null 2>&1 \
        && now="$(_update_agent_version "$a")" && [ "$now" = "$old" ]; then
      printf '  %s -> %s\n' "$a" "$old"
      _update_previous_edit 'del(.[$a])' --arg a "$a" \
        || { c_err "$a: rolled back to $old, but its record could not be dropped - a rerun repeats it"; rc=1; }
    else
      c_err "$a: rollback to $old FAILED - rerun cel update --rollback"; rc=1
    fi
  done
  return "$rc"
}

# Everything the update owns beyond Celestial's own git. Never short-circuited
# by "already current". 0; 2 when the only misses are third-party CLIs (the
# coding agents); 1 when any other step - Celestial's own part - failed.
_update_components() {
  local rc=0 arc=0
  # one private shim-check record for the whole run (lib/common.sh)
  shim_record_open || true
  _update_agents || arc=$?
  [ "$arc" -ne 1 ] || rc=1
  _update_pi_extensions || rc=1
  _update_pi_mcp || rc=1
  # npm tools follow the active node, as cel setup installs them
  # (externals.yaml npm_tools): one missing from its global root is installed
  # at the verified pin, one at or above it is kept.
  install_npm_tools || rc=1
  c_hd "Gateway"
  if ! gateway_refresh; then
    c_err "gateway registration refresh FAILED - cel gateway status, then rerun cel update"
    rc=1
  fi
  [ "$rc" -ne 0 ] || [ "$arc" -eq 0 ] || rc=2
  return "$rc"
}

# THE AGENTS' SAFETY SETTINGS: what a runtime's own config must say for the
# guard to hold - codex's `disabled_tools` for REA's tools that run a program
# (codex has no guard hook: npm_tools_codex_policy) and Claude's PreToolUse
# guard entry with its matcher (link_claude_guard, which writes that entry and nothing else). They are settings files,
# not agents: nothing is installed, updated or restarted. So every update
# converges them - with --skip-agents, which skips the components above, and
# when the plane did not move, which skips the re-link.
_update_safety_settings() {
  local rc=0
  c_hd "Agent safety settings"
  npm_tools_codex_policy || rc=1
  link_claude_guard || rc=1
  return "$rc"
}

# The agent side of an update: the components unless --skip-agents, then the
# safety settings, always.
_update_agent_side() { # [--skip-agents]
  local rc=0
  [ "${1:-}" = --skip-agents ] || _update_components || rc=$?
  _update_safety_settings || rc=1
  return "$rc"
}

# A running omp/pi that carries a role but no gateway client key was launched
# without the gateway environment, and a process environment is fixed at exec:
# nothing here can hand it one. Reported with the supported recovery - the
# native session resume `cel agent start <role> --restart` performs when the session
# is idle - and never acted on.
_update_stale_gateway_env() {
  gateway_installed || return 0
  local pid comm env_ has_role has_tok item shown=0 cwd
  for pid in $(pgrep -u "$(id -u)" -x 'omp|pi' 2>/dev/null); do
    comm="$(cat "/proc/$pid/comm" 2>/dev/null)" || continue
    has_role=0; has_tok=0
    while IFS= read -r -d '' item; do
      case "$item" in CEL_ROLE=*) has_role=1 ;; OMP_GATEWAY_TOKEN=*) has_tok=1 ;; esac
    done < <({ cat "/proc/$pid/environ"; } 2>/dev/null)
    [ "$has_role" -eq 1 ] && [ "$has_tok" -eq 0 ] || continue
    cwd="$(readlink "/proc/$pid/cwd" 2>/dev/null || printf '?')"
    if [ "$shown" -eq 0 ]; then c_hd "Sessions launched without the gateway environment"; shown=1; fi
    printf '  %s (pid %s) %s\n' "$comm" "$pid" "$cwd"
  done
  [ "$shown" -eq 0 ] || printf '  their environment is fixed at launch: the new gateway key/session cannot reach them. Nothing was restarted; when one is idle, `cel agent start <role> --restart` resumes its own native session with the new launch.\n'
  return 0
}

# THE UPDATE'S LAST WORD, and its exit status. 0: complete. 2: Celestial
# itself completed and only third-party CLIs did not update - one plain line
# names each with the version it stayed on. 1: part of Celestial's own update
# did not complete (a CLI that also did not update is named the line before).
# Every non-zero status means "not done, rerun cel update"; 2 lets a caller
# tell a current plane with a CLI behind from a plane that is not current.
_update_finish() { # <status of the update's steps: 0, 1 or 2>
  [ "$1" -ne 0 ] || return 0
  local a v n=0 list="" what them
  while read -r a v; do
    [ -n "$a" ] || continue
    n=$((n + 1))
    if [ "$v" = "?" ]; then list+="${list:+, }$a (its version could not be read)"
    else list+="${list:+, }$a stayed on $v"; fi
  done <<<"${_UPDATE_CLIS:-}"
  if [ "$n" -gt 0 ]; then
    what="a third-party CLI that did not update" them=it
    [ "$n" -eq 1 ] || { what="third-party CLIs that did not update"; them=they; }
    if [ "$1" -eq 2 ]; then
      c_warn "$list - $what (see Agents above); Celestial itself completed. cel update is idempotent - rerun it once $them can update"
      return 2
    fi
    c_err "$list - $what (see Agents above)"
  fi
  c_err "update incomplete: a component above did not complete. cel update is idempotent - fix the cause and rerun it, or cel update --rollback"
  return 1
}

# Two steps' statuses as one: 1 when either is a Celestial failure (anything
# but 0 or 2), else 2 when either is 2, else 0.
_update_status_join() { # <status> <status>
  case "$1:$2" in
    0:0) printf 0 ;;
    0:2 | 2:0 | 2:2) printf 2 ;;
    *) printf 1 ;;
  esac
}

# What a doctor said, kept beside the update's log: one file each for the last
# update's doctor before the install and the one after it.
_update_doctor_file() { # <before|after> -> its path, emptied
  local f; f="$(_update_dir)/doctor.$1"
  mkdir -p "$(_update_dir)" && ( umask 077; : >"$f" ) && printf '%s' "$f"
}
_update_doctor_text() { sed -E $'s/\x1b\\[[0-9;]*m//g' "${1:-/dev/null}" 2>/dev/null; } # <file>: without its colours
# Its own last word is its verdict; one that was cut short gave none.
_update_doctor_said() { _update_doctor_text "$1" | grep -xE "doctor: ($2)" >/dev/null; } # <file> <verdict|verdict>
# cel doctor on the box as it now is, shown as it runs and kept for
# _update_judge. A pipe's status would be tee's.
_update_verify() {
  c_hd "Verifying"
  _UPDATE_AFTER="$(_update_doctor_file after)" || return 1
  "$CEL_ROOT/bin/cel" doctor 2>&1 | tee -p "$_UPDATE_AFTER" || true
  _update_doctor_said "$_UPDATE_AFTER" OK
}
# WHAT WAS RED BEFORE THE INSTALL (b262): cel doctor, run while the new runtime
# builds and waited for before anything moves, for three minutes at the most:
# one cut short says nothing of what was red (_update_judge).
_update_before() {
  _UPDATE_BEFORE="$(_update_doctor_file before)" || { _UPDATE_BEFORE=""; return 0; }
  ( _update_timeout "${CEL_UPDATE_BEFORE_S:-180}" "$CEL_ROOT/bin/cel" doctor >"$_UPDATE_BEFORE" 2>&1 </dev/null || true ) &
  _UPDATE_BEFORE_PID=$!
}
_update_before_wait() {
  [ -n "${_UPDATE_BEFORE_PID:-}" ] || return 0
  wait "$_UPDATE_BEFORE_PID" || true
  _UPDATE_BEFORE_PID=""
}
# A doctor's red lines, one check a line, colour and mark taken off.
_update_reds() { _update_doctor_text "$1" | sed -nE 's/^ *✗ +//p'; }
# A red line as the same check reads a few minutes later: without what moves by
# itself - ages and spells of time, dates and clock times, commit ids. Every
# other number stays: it is part of a name (a PR's reviewer), or how bad it is.
_update_red_key() {
  sed -E 's/[0-9]{4}-[0-9]{2}-[0-9]{2}([T ][0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?(Z|[+-][0-9]{2}:?[0-9]{2})?)?/#/g
    s/(^|[^0-9.:])[0-9]{1,2}:[0-9]{2}(:[0-9]{2})?($|[^0-9:])/\1#\3/g
    s/\b([0-9]+(\.[0-9]+)? ?(ms|s|secs?|seconds?|m|mins?|minutes?|h|hrs?|hours?|d|days?))+\b/#/g' <<<"$1" \
  | awk '{ out = ""
      while (match($0, /[0-9A-Za-z_-]+/)) {
        w = substr($0, RSTART, RLENGTH)
        if (w ~ /^[0-9a-f]+$/ && w ~ /[0-9]/ && w ~ /[a-f]/ && length(w) >= 7 && length(w) <= 40) w = "#"
        out = out substr($0, 1, RSTART - 1) w; $0 = substr($0, RSTART + RLENGTH)
      }
      print out $0 }'
}
# A RED DOCTOR AFTER AN UPDATE offers the way back only for what the update can
# have broken (b262). 0: every red line was red before it - one then for one
# now - or is box load, which no version causes by being installed: each is a
# warning, and the update carries on. 1: something is newly red, or doctor did
# not end, or named nothing: the rollback is offered, with the new lines.
_update_judge() {
  local line key new="" n=0
  local -A old=()
  # one that did not end says nothing of what was red
  if _update_doctor_said "${_UPDATE_BEFORE:-}" 'OK|problems found'; then
    while IFS= read -r line; do key="$(_update_red_key "$line")"; old["$key"]=$(( ${old["$key"]:-0} + 1 )); done < <(_update_reds "$_UPDATE_BEFORE")
  fi
  if _update_doctor_said "${_UPDATE_AFTER:-}" 'problems found'; then
    while IFS= read -r line; do
      n=$((n + 1))
      case "$line" in "processes started:"*) c_warn "the box is busy, which this update did not cause: $line"; continue ;; esac
      key="$(_update_red_key "$line")"
      if [ "${old["$key"]:-0}" -gt 0 ]; then old["$key"]=$(( ${old["$key"]} - 1 )); c_warn "red before this update too: $line"
      else new+="  $line"$'\n'; fi
    done < <(_update_reds "$_UPDATE_AFTER")
  fi
  if [ "$n" -gt 0 ] && [ -z "$new" ]; then
    c_warn "doctor is red, but not from this update: there is nothing to roll back"
    return 0
  fi
  if ! _update_doctor_said "${_UPDATE_AFTER:-}" 'OK|problems found'; then
    c_err "update landed, but cel doctor stopped before its verdict, so the box is not checked - run: cel doctor. The way back is: cel update --rollback"
    return 1
  fi
  [ -z "$new" ] || printf 'newly red:\n%s' "$new"
  c_err "update landed but doctor is red - inspect above, or: cel update --rollback"
  return 1
}

# An agent that was already running keeps the previous build's role prompt and
# guard hook in memory - the CLI it shells out to is new, the prompt it is
# obeying is not. Same recognition `cel gc` uses to avoid reaping them.
_update_stale_agents() {
  local out line pid cmd role cwd shown=0
  out="$(pgrep -af 'role-[a-z-]+\.md' 2>/dev/null)" || return 0
  if [ -z "$out" ]; then return 0; fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    pid="${line%% *}"
    cmd="${line#* }"
    role="$(printf '%s' "$cmd" | grep -oE 'role-[a-z-]+\.md' | head -1)"
    role="${role#role-}"; role="${role%.md}"
    [ -n "$role" ] || continue
    cwd="$(readlink "/proc/$pid/cwd" 2>/dev/null || printf '?')"
    if [ "$shown" -eq 0 ]; then c_hd "Agents still on the previous build"; shown=1; fi
    printf '  %-8s %s (pid %s)\n' "$role" "$cwd" "$pid"
  done <<<"$out"
  if [ "$shown" -eq 1 ]; then printf '  they run the new CLI on their next command; their role prompt and guard hook are from the previous build - restart when convenient.\n'; fi
  return 0
}

# Orchestrators on an older launch line (lib/run.sh). Report-only by
# default: an automatic restart could drop a draft in the owner's composer,
# which the plane cannot see. With 1, idle ones are restarted in place and
# resumed; working ones are skipped with the reason.
_update_stale_orchestrators() { # <restart 0|1>
  local rows name ws pane status since model launch detail cmd role product shown=0
  rows="$(run_orchestrator_rows)"
  [ -n "$rows" ] || return 0
  while IFS=$'\t' read -r name ws pane status since model launch detail cmd role product; do
    [ -n "$name" ] || continue
    case "$launch" in stale|unknown) ;; *) continue ;; esac
    if [ "$shown" -eq 0 ]; then c_hd "Orchestrator launch evidence"; shown=1; fi
    # An orchestrator whose process could not be read is UNKNOWN, with the
    # reason - never reported as missing every flag, and never restarted on a
    # guess.
    if [ "$launch" = unknown ]; then
      # b302: a read the launch line needs failed - it could not be judged, and why; nothing is restarted for it.
      case "$detail" in
        "could not be judged:"*) printf '  %s (%s) %s; nothing is restarted until its launch line can be read\n' "$name" "$ws" "$detail" ;;
        *) printf '  %s (%s) launch line unknown: %s\n' "$name" "$ws" "$detail" ;;
      esac
      continue
    fi
    printf '  %s (%s) runs an older launch line (%s) - %s\n' "$name" "$ws" "$detail" "$cmd"
    [ "$1" -eq 1 ] || continue
    if [ "$status" = working ]; then
      c_warn "$name skipped: it is working - restart it when idle: $cmd"
      continue
    fi
    local -a argv=("$role")
    [ "$product" = "-" ] || argv+=(--product "$product")
    argv+=(--workspace "$ws" --restart)
    ( cmd_run "${argv[@]}" ) || c_warn "$name did not restart - $cmd"
  done <<<"$rows"
  return 0
}

# `--check` shows what `--restart-orchestrators` would act on, too, so it can
# be seen before the restart.
_update_check() {
  local rc=0
  _uh_check_line
  _update_check_version || rc=$?
  local out; out="$(_update_stale_orchestrators 0)"
  if [ -n "$out" ]; then
    printf '%s\n' "$out"
    printf '  cel update --restart-orchestrators restarts the idle stale ones in place.\n'
  fi
  return "$rc"
}

_update_check_version() { # read-only; exit 1 when behind so scripts can test it
  local inst avail chan
  chan="$(_update_channel)"
  git -C "$CEL_ROOT" fetch --tags -q 2>/dev/null || true
  if [ "$chan" = main ]; then git -C "$CEL_ROOT" fetch -q origin main 2>/dev/null || true; fi
  inst="$(cel_version)"
  avail="$(cel_latest_remote_version)"
  _update_header "$avail"

  if [ "$chan" = main ]; then
    local n
    n="$(cel_commits_behind_main)"
    if [ "$n" -gt 0 ] 2>/dev/null; then
      c_warn "main is $n commits ahead:"
      # oldest first: these read as the story of what happened since your
      # build, and newest-first makes that story unreadable
      git -C "$CEL_ROOT" log --reverse --format='  %h %s' HEAD..origin/main 2>/dev/null | sed -n '1,15p'
      local notes
      notes="$(_update_unreleased_diff)"
      if [ -n "$notes" ]; then printf '%s\n' "$notes"; fi
      return 1
    fi
    c_ok "up to date with origin/main"
    return 0
  fi

  if [ -z "$avail" ]; then
    c_warn "no release tags reachable on origin (offline?) - installed v$inst"
    return 0
  fi
  if cel_version_lt "$inst" "$avail"; then
    c_warn "installed v$inst, available v$avail"
    _update_changelog_since "$inst" "$avail"
    return 1
  fi
  c_ok "up to date at v$inst"
  return 0
}

_update_rollback() {
  local prev stranded=0
  _uh_rollback_line
  prev="$(tr -d '[:space:]' <"$(_update_dir)/previous" 2>/dev/null)" || true
  if [ -z "$prev" ] && [ ! -s "$(_update_dir)/agents-previous.json" ]; then die "no previous build recorded in $(_update_dir)/previous - nothing to roll back to"; fi
  if [ -n "$prev" ]; then
    _update_require_pristine
    _update_mail_before_rollback "$prev" || return 1
    _update_disk_before_rollback "$prev" || return 1
    # A build that knows no hold would install over one that stands: it is said to each agent before the move, and last below
    if _uh_rollback_strands "$prev"; then stranded=1; _uh_rollback_strand_mail; fi
    # The kept folder for that commit is switched to with the checkout, in
    # one step: no network, no rebuild unless the folder was pruned (then it
    # is built first, and a failed build moves nothing). The pass runs in
    # THIS process: the code rolled back to may predate it, and it knows the
    # way back for the disk timers.
    _update_move "$prev" reset || return 1
    _update_mail_reopen_for_rollback
    _update_reconcile || c_warn "rolled back to $(git -C "$CEL_ROOT" rev-parse --short HEAD), but its reconcile pass did not complete (see above) - finish with: cel setup"
    _update_reapply || die "rolled back to $prev but re-applying it failed - inspect above"
    c_ok "rolled back to $(git -C "$CEL_ROOT" rev-parse --short HEAD) (v$(cel_version))"
  fi
  _update_agents_rollback || return 1
  if [ "$stranded" = 1 ]; then _uh_rollback_last_line; fi
  return 0
}

# The agent side run by the code that was JUST installed when the plane moved:
# the process running this function holds the OLD code, and an update that
# brought a new component list (or a new safety setting) would otherwise only
# take effect on the next run. A child `cel update --components` loads the new
# lib/. It says no last word of its own: it hands back its status and, in
# CEL_UPDATE_CLIS_FILE, the CLIs that did not update, and this update ends
# with one summary line (_update_finish).
_update_components_fresh() { # [--skip-agents]
  if [ -x "$CEL_ROOT/bin/cel" ] && [ -z "${CEL_UPDATE_INPROC:-}" ]; then
    local f rc=0
    f="$(mktemp -t cel-update-clis.XXXXXX)" || return 1
    CEL_UPDATE_ADMITTED=1 CEL_UPDATE_CLIS_FILE="$f" "$CEL_ROOT/bin/cel" update --components "$@" || rc=$?
    _UPDATE_CLIS="$(cat "$f")"
    rm -f "$f"
    return "$rc"
  fi
  _update_agent_side "$@"
}

# THE LINE, READ ONCE (b293). _update_parse reads a `cel update` line into _UPD_* before the hold's gate (update-hold.sh
# _uh_gate) and before anything is written, fetched or logged; the update runs from the same variables (_cmd_update). A line
# takes one mode - --check, --rollback, --components, --reconcile or --channel - and a line that names two is refused, hold
# or no hold. The modifiers are --agents (with --check), --skip-agents, --restart-orchestrators and --despite <id>. An unknown
# argument or a missing value is refused as it always was. _UPD_OTHER counts the words that are neither --check nor --agents,
# so a pure look is --check (or --check --agents) alone, and _UPD_NARGS 1 is a lone --rollback.
_update_parse() { # <cel update argv...> -> _UPD_*
  local -a modes=()
  local other=0 list
  _UPD_NARGS=$# _UPD_MODE=update _UPD_CHAN="" _UPD_CHECK_AGENTS=0 _UPD_SKIP_AGENTS=0 _UPD_RESTART=0
  _UPD_DESPITE="" _UPD_HAVE_DESPITE=0
  while [ $# -gt 0 ]; do
    case "$1" in --check | --agents) ;; *) other=$((other + 1)) ;; esac
    case "$1" in
      --check) modes+=(check); shift ;;
      --agents) _UPD_CHECK_AGENTS=1; shift ;;
      --components) modes+=(components); shift ;;
      --skip-agents) _UPD_SKIP_AGENTS=1; shift ;;
      --rollback) modes+=(rollback); shift ;;
      # Internal: the reconcile pass, run by the parent update with the code
      # it just pulled. 3 when the pass ran but did not complete.
      --reconcile) modes+=(reconcile); shift ;;
      --restart-orchestrators) _UPD_RESTART=1; shift ;;
      # the owner's update in spite of a hold: the gate checks the id; the update only records it
      --despite) [ $# -ge 2 ] || die "cel update --despite needs the id of the hold"; _UPD_DESPITE="$2" _UPD_HAVE_DESPITE=1; shift 2 ;;
      --channel) modes+=(channel); _UPD_CHAN="${2:-}"; [ -n "$_UPD_CHAN" ] || die "cel update --channel: want main or release"; shift 2 ;;
      *) die "cel update: unknown argument '$1' (want --check [--agents], --components, --skip-agents, --rollback, --channel, --restart-orchestrators or --despite <id>)" ;;
    esac
  done
  _UPD_OTHER=$other
  if [ "${#modes[@]}" -gt 1 ]; then
    list="$(printf -- '--%s, ' "${modes[@]}")"; list="${list%, }"
    c_err "cel update: one mode per line, got $list - a line takes one of --check, --rollback, --components, --reconcile or --channel; nothing changed"
    return 1
  fi
  _UPD_MODE="${modes[0]:-update}"
  return 0
}

# AN UPDATE OUTLIVES WHATEVER READS ITS OUTPUT. It moves the plane first and
# then re-links, restarts the box's services and runs doctor; a caller that
# stops reading half-way (`cel update | grep ... | head -2`) used to end it
# there - SIGPIPE, or EPIPE and set -e where SIGPIPE is ignored, as in an
# agent's shell - with the checkout moved and nothing after it done, so the
# dashboard and pages kept serving the old code through every install. Each
# stream goes through `tee -p`, which keeps copying into
# $(_update_dir)/last.log when its reader is gone, so the update itself never
# writes into a closed pipe; a `cat` after each tee takes up to a pipe buffer
# that a slow reader has not read yet. Only a CLOSED reader is handled: one
# that stays open and stops reading still blocks the update once that buffer
# fills, as it always has. Only the outermost run copies: the children it
# starts (--reconcile, --components) carry CEL_UPDATE_LOG and write into the
# same streams. Reads (--check) and --channel are left as they are.
# A CHILD LEFT RUNNING DOES NOT HOLD THE UPDATE OPEN. Every background child
# the plane starts sends its output elsewhere (the dash and pages forks to
# their logs, fleet's refill and mode's launch to /dev/null), but an installer's
# daemon may keep the stdout it inherited: then the tee never sees the end of
# its input. Once the update itself has finished, both tees share one
# CEL_UPDATE_DRAIN_S (default 5 s) to empty their pipes, and any still
# running then is stopped - whatever the update wrote is in the log by then.
cmd_update() {
  local log
  # THE HOLD (update-hold.sh): the hold's own verbs are not an update line.
  case "${1:-}" in
    hold) shift; _uh_hold_verb "$@"; return ;;
    lift) shift; _uh_lift_verb "$@"; return ;;
  esac
  # The pass the parent update gave this child (_update_reconcile_fresh, _update_components_fresh) is read here and taken
  # off the environment, so no program this update starts inherits it.
  _UPD_ADMITTED="${CEL_UPDATE_ADMITTED:-}"; unset CEL_UPDATE_ADMITTED
  _update_parse "$@" || return 1
  _uh_gate || return 1
  case "$_UPD_MODE" in check | channel | reconcile) _cmd_update; return ;; esac
  [ -z "${CEL_UPDATE_LOG:-}" ] || { _cmd_update; return; }
  log="$(_update_log_open)"
  (
    # Under these tees stdout and stderr are pipes, even in a terminal: nothing
    # inside cel update may decide anything by [ -t 1 ] or [ -t 2 ].
    exec > >(exec tee -p -a "$log" > >(exec cat))
    _UPDATE_TEES="$!"
    exec 2> >(exec tee -p -a "$log" > >(exec cat >&2))
    _UPDATE_TEES+=" $!"
    trap _update_log_close EXIT
    CEL_UPDATE_LOG="$log" _cmd_update "$@"
  )
}

# This run's log, created 0600 (it holds the whole update's output); the run
# before it is kept as last.log.1, so a --rollback after a bad update does not
# write over the log that says what went wrong.
_update_log_open() {
  local d log
  d="$(_update_dir)"; log="$d/last.log"
  ( umask 077; mkdir -p "$d" && { [ ! -e "$log" ] || mv -f "$log" "$log.1"; } && : >"$log" ) || true
  printf '%s' "$log"
}

# `builtin kill`: these signals are the update's own tees, never a session -
# a test that stubs `kill` to prove the update signals no live session must
# not see them.
_update_log_close() { # EXIT trap of cmd_update's subshell
  local pid left t0=$SECONDS
  exec 1>&- 2>&-
  while :; do
    left=""
    for pid in $_UPDATE_TEES; do
      builtin kill -0 "$pid" 2>/dev/null && left+=" $pid"
    done
    [ -n "$left" ] || return 0
    [ $((SECONDS - t0)) -lt "${CEL_UPDATE_DRAIN_S:-5}" ] || break
    sleep 0.05
  done
  for pid in $left; do builtin kill "$pid" 2>/dev/null || true; done
}

_cmd_update() { # the line _update_parse read (_UPD_*), and nothing else
  local mode="$_UPD_MODE" chan="$_UPD_CHAN" restart_orch="$_UPD_RESTART" check_agents="$_UPD_CHECK_AGENTS" crc=0
  local -a agents=()
  if [ "$_UPD_SKIP_AGENTS" = 1 ]; then agents=(--skip-agents); fi
  if [ "$mode" = check ]; then
    local crc=0
    _update_check || crc=$?
    if [ "$check_agents" -eq 1 ]; then _update_agents_check || crc=1; fi
    return "$crc"
  fi
  if [ "$mode" = rollback ]; then _update_rollback; return $?; fi
  if [ "$mode" = channel ]; then _update_set_channel "$chan"; return $?; fi
  if [ "$mode" = reconcile ]; then _update_reconcile || return 3; return 0; fi
  if [ "$mode" = components ]; then
    _update_agent_side ${agents[@]+"${agents[@]}"} || crc=$?
    _update_stale_agents
    _update_stale_gateway_env
    if [ -n "${CEL_UPDATE_CLIS_FILE:-}" ]; then # run by an update, which says the last word
      printf '%s' "${_UPDATE_CLIS:-}" >"$CEL_UPDATE_CLIS_FILE"
      return "$crc"
    fi
    _update_finish "$crc"; return $?
  fi

  _update_require_pristine

  # The main channel takes main's TIP: this box asked for what has landed, and
  # the same pristine check, previous-sha record, re-apply, doctor and rollback
  # path carry it.
  if [ "$(_update_channel)" = main ]; then
    git -C "$CEL_ROOT" fetch -q origin main 2>/dev/null || true
    local n before_main target
    n="$(cel_commits_behind_main)"
    if [ "$n" -eq 0 ] 2>/dev/null; then
      _uh_move_refusal || return 1 # nothing to move, but the agent programs are next: the same last look
      c_ok "up to date with origin/main at $(cel_build_line)"
      _uh_despite_record "$(cel_build_line)"
      _update_notice_answered
      # CURRENT GIT IS NOT A CURRENT BOX: agents, gateway registrations and
      # the agents' safety settings are still brought up to date.
      _update_agent_side ${agents[@]+"${agents[@]}"} || crc=$?
      _update_reconcile || crc=1
      _update_stale_gateway_env
      _update_stale_orchestrators "$restart_orch"
      _update_finish "$crc"; return $?
    fi
    before_main="$(git -C "$CEL_ROOT" rev-parse HEAD)"
    target="$(git -C "$CEL_ROOT" rev-parse -q --verify 'origin/main^{commit}')" \
      && git -C "$CEL_ROOT" merge-base --is-ancestor HEAD "$target" \
      || die "could not fast-forward to origin/main from $before_main - this checkout has diverged from main"
    _update_move "$target" ff "origin/main $(git -C "$CEL_ROOT" rev-parse --short "$target")" || return 1
    c_ok "$n commits applied - now $(cel_build_line)"
    _update_notice_answered
    _update_reconcile_fresh || crc=1
    _update_reapply || die "update landed but re-applying it failed - inspect above, or: cel update --rollback"
    _update_components_fresh ${agents[@]+"${agents[@]}"} || crc="$(_update_status_join "$crc" "$?")"
    if ! _update_verify && ! _update_judge; then
      [ "$crc" -eq 0 ] || _update_finish 1 || true
      return 1
    fi
    _update_stale_agents
    _update_stale_gateway_env
    _update_stale_orchestrators "$restart_orch"
    _update_finish "$crc"; return $?
  fi

  git -C "$CEL_ROOT" fetch --tags -q 2>/dev/null || true
  local inst avail before target
  inst="$(cel_version)"
  avail="$(cel_latest_remote_version)"
  if [ -z "$avail" ]; then die "no release tags reachable on origin - cannot tell what to update to"; fi
  if ! cel_version_lt "$inst" "$avail"; then
    _uh_move_refusal || return 1 # as above
    c_ok "Celestial is current at v$inst"
    _uh_despite_record "$(cel_build_line)"
    _update_notice_answered
    _update_agent_side ${agents[@]+"${agents[@]}"} || crc=$?
    _update_reconcile || crc=1
    _update_stale_gateway_env
    _update_stale_orchestrators "$restart_orch"
    _update_finish "$crc"; return $?
  fi

  before="$(git -C "$CEL_ROOT" rev-parse HEAD)"
  # The TAG, never origin/main: users track releases.
  target="$(git -C "$CEL_ROOT" rev-parse -q --verify "v$avail^{commit}")" \
    && git -C "$CEL_ROOT" merge-base --is-ancestor HEAD "$target" \
    || die "could not fast-forward to v$avail from $before - this checkout has diverged from the releases"
  _update_move "$target" ff "v$avail ($(git -C "$CEL_ROOT" rev-parse --short "$target"))" || return 1
  c_ok "v$inst -> v$avail ($(git -C "$CEL_ROOT" rev-parse --short HEAD))"
  _update_notice_answered
  _update_reconcile_fresh || crc=1

  _update_reapply || die "update landed but re-applying it failed - inspect above, or: cel update --rollback"
  _update_components_fresh ${agents[@]+"${agents[@]}"} || crc="$(_update_status_join "$crc" "$?")"
  if ! _update_verify && ! _update_judge; then
    [ "$crc" -eq 0 ] || _update_finish 1 || true
    return 1
  fi
  _update_stale_agents
  _update_stale_gateway_env
  _update_stale_orchestrators "$restart_orch"
  _update_finish "$crc"; return $?
}
