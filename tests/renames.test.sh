# shellcheck shell=bash
# OLD COMMAND NAMES RUN THE NEW COMMANDS (lib/renames.sh): `cel run`, `cel
# core`, `cel sessions`, `cel agents`, `cel drive`, `cel preview`, `cel spike
# <name>` and `cel promote` are `cel agent`, `cel inbox receipt`, `cel serve
# preview` and `cel spike new|promote` now. Each old spelling prints the same
# stdout and exits the same as its new one, and its stderr is the new one's
# with exactly one line in front naming the new command. The guard judges the
# two alike in every pane.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/guard.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)

_RN_PAIRS=(
  'run reviewer --repo widget --pr 3 --dry-run|agent start reviewer --repo widget --pr 3 --dry-run'
  'run nosuchrole --dry-run|agent start nosuchrole --dry-run'
  'core --dry-run|agent start core --dry-run'
  'sessions --json|agent list --json'
  'sessions|agent list'
  'sessions owed|agent owed'
  'sessions rex-upgrade --bogus|agent rex-upgrade --bogus'
  'sessions note 1 2|agent note 1 2'
  'sessions retire-reviewer|agent stop reviewer'
  'sessions retire-reviewer widget#3 --dry-run|agent stop reviewer widget#3 --dry-run'
  'agents|agent runtimes'
  'drive list --json|agent list --orchestrators --json'
  'drive send|agent send'
  'drive send nobody hello|agent send nobody hello'
  'drive tail|agent tail'
  'drive receipt nosuch-id --json|inbox receipt nosuch-id --json'
  'preview --list --json|serve preview --list --json'
  'preview|serve preview'
  'promote|spike promote'
  'promote nosuch-spike|spike promote nosuch-spike'
)

_rn_dir() { # $T, with a herdr that knows no agents (never the box's own)
  T="$(mktemp -d)"; mkdir -p "$T/bin"
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'agent list') printf '{"result":{"agents":[]}}\n' ;;
  'pane list') printf '{"result":{"panes":[]}}\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$T/bin/herdr"
  export PATH="$T/bin:$PATH"
}

test_old_agent_names_run_the_new_commands_with_one_warning() {
  _rn_dir
  local pair old new o n orc nrc w
  for pair in "${_RN_PAIRS[@]}"; do
    old="${pair%%|*}" new="${pair#*|}"
    orc=0 nrc=0
    # shellcheck disable=SC2086
    o="$(cd "$T" && "$CEL_ROOT/bin/cel" $old 2>"$T/oerr")" || orc=$?
    # shellcheck disable=SC2086
    n="$(cd "$T" && "$CEL_ROOT/bin/cel" $new 2>"$T/nerr")" || nrc=$?
    assert_eq "$o" "$n" || { echo "stdout differs: $old"; rm -rf "$T"; return 1; }
    assert_eq "$orc" "$nrc" || { echo "exit differs: $old ($orc vs $nrc)"; rm -rf "$T"; return 1; }
    w="$(head -n1 "$T/oerr")"
    assert_contains "$w" " is now cel " || { echo "$old: no warning: $w"; rm -rf "$T"; return 1; }
    assert_contains "$w" "(old name works until v0.7)" || { rm -rf "$T"; return 1; }
    assert_eq "$(tail -n +2 "$T/oerr")" "$(cat "$T/nerr")" || { echo "stderr differs beyond the warning: $old"; rm -rf "$T"; return 1; }
    assert_eq "$(grep -c 'old name works until' "$T/nerr")" 0 || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

# The warning names the exact new words, once.
test_the_warning_names_the_new_command() {
  _rn_dir
  local e
  for e in 'run reviewer --dry-run|cel run is now cel agent start' \
           'core --dry-run|cel core is now cel agent start core' \
           'sessions retire-reviewer|cel sessions retire-reviewer is now cel agent stop reviewer' \
           'drive list --json|cel drive list is now cel agent list --orchestrators' \
           'drive receipt x|cel drive receipt is now cel inbox receipt' \
           'agents|cel agents is now cel agent runtimes' \
           'preview --list|cel preview is now cel serve preview' \
           'promote|cel promote is now cel spike promote'; do
    # shellcheck disable=SC2086
    (cd "$T" && "$CEL_ROOT/bin/cel" ${e%%|*} >/dev/null 2>"$T/err") || true
    assert_eq "$(grep -c 'old name works until' "$T/err")" 1 || { echo "${e%%|*}"; rm -rf "$T"; return 1; }
    assert_eq "$(head -n1 "$T/err")" "${e#*|} (old name works until v0.7)" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

# `cel drive` and `cel drive help` printed the drive usage, and still do
# (`cel agent` alone prints agent's): the same stdout as `cel drive --help`,
# exit 0, and the one warning.
test_old_bare_drive_prints_the_drive_usage() {
  _rn_dir
  local want got v
  want="$(. "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/drive.sh"; cmd_drive help)"
  assert_contains "$want" "cel agent list --orchestrators" || { rm -rf "$T"; return 1; }
  for v in '' help -h --help; do
    # shellcheck disable=SC2086
    got="$(cd "$T" && "$CEL_ROOT/bin/cel" drive $v 2>"$T/err")" || { echo "cel drive $v failed"; rm -rf "$T"; return 1; }
    assert_eq "$got" "$want" || { echo "cel drive $v"; rm -rf "$T"; return 1; }
    assert_eq "$(cat "$T/err")" "cel drive is now cel agent (old name works until v0.7)" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

# `cel spike <name>` is not a table row (its new words start with the old
# one): bin/cel's spike arm says the warning itself, and runs `spike new`.
test_old_spike_name_runs_spike_new_with_one_warning() {
  _rn_dir
  local o n orc=0 nrc=0
  o="$(cd "$T" && "$CEL_ROOT/bin/cel" spike demo 2>"$T/oerr")" || orc=$?
  n="$(cd "$T" && "$CEL_ROOT/bin/cel" spike new demo 2>"$T/nerr")" || nrc=$?
  assert_eq "$o" "$n" || { rm -rf "$T"; return 1; }
  assert_eq "$orc" "$nrc" || { rm -rf "$T"; return 1; }
  assert_eq "$(head -n1 "$T/oerr")" 'cel spike <name> is now cel spike new <name> (old name works until v0.7)' || { rm -rf "$T"; return 1; }
  assert_eq "$(tail -n +2 "$T/oerr")" "$(cat "$T/nerr")" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# THE GUARD: every pane reads the old spelling as the new one.
_RN_GUARD_PAIRS=(
  'cel run reviewer --repo widget --pr 3|cel agent start reviewer --repo widget --pr 3'
  'cel run orchestrator --product widget --restart|cel agent start orchestrator --product widget --restart'
  'cel run solo --product widget --lane x|cel agent start solo --product widget --lane x'
  'cel run root --restart|cel agent start root --restart'
  'cel run member --workspace w --team f --member a|cel agent start member --workspace w --team f --member a'
  'cel core --restart|cel agent start core --restart'
  'cel sessions|cel agent list'
  'cel sessions --json|cel agent list --json'
  'cel sessions retire-reviewer widget#3|cel agent stop reviewer widget#3'
  'cel agents|cel agent runtimes'
  'cel drive list --json|cel agent list --orchestrators --json'
  'cel drive tail widget-orch|cel agent tail widget-orch'
  'cel drive send widget-orch hi|cel agent send widget-orch hi'
  'cel drive receipt x|cel inbox receipt x'
  'cel preview widget#3 --qa browser|cel serve preview widget#3 --qa browser'
  'cel promote demo|cel spike promote demo'
)
_rn_ws() { # a workspace with a team dir, as tests/lib/guard-fixture.sh's _team_ws
  T="$(mktemp -d)"
  mkdir -p "$T/repos/widget/.git" "$T/.cel/teams/login" "$T/.cel/solo/widget/x" "$T/.cel/products/widget/lead"
  printf 'name: alpha\nrepos:\n  - name: widget\n' > "$T/workspace.yaml"
  TD="$T/.cel/teams/login"
}
_rn_fv() { # <CEL_ROLE> <cwd> <command>
  local r="$1" cwd="$2"
  case "$cwd" in TD) cwd="$TD" ;; /*) ;; "") cwd="$T" ;; *) cwd="$T/$cwd" ;; esac
  if [ "$r" = member ]; then
    CEL_ROLE=member CEL_WORKSPACE="$T" CEL_TEAM=login CEL_TEAM_ROLE=qa CEL_TEAM_MEMBER=widget-login-qa \
      _GUARD_CWD="$cwd" guard_classify member "$3"
  elif [ "$r" = lead ]; then
    # a lead launched for widget, with the scope its launch gives it
    CEL_ROLE=lead CEL_WORKSPACE="$T" CEL_PRODUCT=widget _GUARD_CWD="$cwd" guard_classify lead "$3"
  else
    CEL_ROLE="$r" _GUARD_CWD="$cwd" guard_classify "$(CEL_ROLE="$r" guard_role_of "$cwd")" "$3"
  fi
}
test_old_agent_spellings_get_the_new_ones_verdict_in_every_pane() {
  _rn_ws
  local e p old new vo vn seen=""
  for e in "core|repos/widget" "solo|repos/widget" "member|TD" "lane|.cel/solo/widget/x" \
           "lead|.cel/products/widget/lead" "reviewer|/tmp" "|repos/widget" "|" "|/tmp"; do
    for p in "${_RN_GUARD_PAIRS[@]}"; do
      old="${p%%|*}" new="${p#*|}"
      vo="$(_rn_fv "${e%%|*}" "${e#*|}" "$old")"
      vn="$(_rn_fv "${e%%|*}" "${e#*|}" "$new")"
      assert_eq "$vo" "$vn" || { echo "${e}: $old"; rm -rf "$T"; return 1; }
      case "$vn" in allow) seen+=a ;; deny*) seen+=d ;; esac
    done
  done
  # the pairs reach both verdicts, so the equality above is not vacuous
  assert_contains "$seen" a || { rm -rf "$T"; return 1; }
  assert_contains "$seen" d || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# `cel agent restart <role>` is `cel agent start <role> --restart` (lib/agent.sh),
# which is what the old `cel run <role> --restart` became: a rule written for
# one must hold the other, so every pane allows or refuses both alike (a
# refusal quotes the command it refused, so the verdicts compare by kind).
_RN_RESTART_PAIRS=(
  'cel agent start reviewer --repo widget --pr 3 --restart|cel agent restart reviewer --repo widget --pr 3'
  'cel agent start orchestrator --product widget --restart|cel agent restart orchestrator --product widget'
  'cel agent start solo --product widget --lane x --restart|cel agent restart solo --product widget --lane x'
  'cel agent start core --restart|cel agent restart core'
  'cel agent start member --workspace w --team f --member a --restart|cel agent restart member --workspace w --team f --member a'
)
test_agent_restart_gets_the_verdict_of_start_restart_in_every_pane() {
  _rn_ws
  local e p vo vn seen=""
  for e in "core|repos/widget" "solo|repos/widget" "member|TD" "lane|.cel/solo/widget/x" \
           "lead|.cel/products/widget/lead" "reviewer|/tmp" "|repos/widget" "|" "|/tmp"; do
    for p in "${_RN_RESTART_PAIRS[@]}"; do
      vo="$(_rn_fv "${e%%|*}" "${e#*|}" "${p%%|*}")"
      vn="$(_rn_fv "${e%%|*}" "${e#*|}" "${p#*|}")"
      assert_eq "${vn%% *}" "${vo%% *}" || { echo "${e}: ${p#*|}: $vn"; rm -rf "$T"; return 1; }
      seen+="${vn%% *}"
    done
  done
  assert_contains "$seen" allow || { rm -rf "$T"; return 1; }
  assert_contains "$seen" deny || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
