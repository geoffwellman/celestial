# shellcheck shell=bash
# What the guard's case files (tests/guard-*.test.sh, split by subject so no one
# file sets a CI shard's floor) share: the libraries, the claude hook, and the
# workspace, team and forge-verdict fixtures. A helper one file uses stays there.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/guard.sh"
HOOK="$CEL_ROOT/tools/hooks/orchestrator-guard.sh"

_gws() { # a workspace dir with one repo, returned in $T
  T="$(mktemp -d)"; cp "$CEL_ROOT/tests/fixtures/ws-alpha/workspace.yaml" "$T/"
  mkdir -p "$T/repos/widget/src" "$T/.cel"
}

_hook() { # <cwd> <tool> <input-json> -> exit code, stderr in $HOOK_ERR
  local out
  out="$(printf '{"tool_name":"%s","cwd":"%s","tool_input":%s}' "$2" "$1" "$3" \
        | bash "$HOOK" 2>&1 >/dev/null)"; local rc=$?
  HOOK_ERR="$out"; return $rc
}

_deny() { # <verdict> <what>
  case "$1" in deny*) return 0;; esac
  echo "allowed: $2"; return 1
}

_team_ws() { # $T workspace; team "login" in $TD; a builder worktree on team/login/builder in $WT
  _gws
  local g=(git -c user.email=t@t -c user.name=t)
  git -C "$T/repos/widget" init -q -b main; "${g[@]}" -C "$T/repos/widget" commit -q --allow-empty -m base
  TD="$T/.cel/teams/login"
  mkdir -p "$TD/launch" "$TD/members" "$TD/contracts" "$TD/notes" "$TD/artifacts"
  printf '0123456789abcdef0123456789abcdef\n' > "$TD/launch/widget-login-builder.token"
  printf '{}\n' > "$TD/team.json"; : > "$TD/events.jsonl"; printf '[]\n' > "$TD/verdicts.json"
  WT="$TD/wt/widget-login-builder"; mkdir -p "$TD/wt"
  git -C "$T/repos/widget" worktree add -q -b team/login/builder "$WT"
}

_builder() {
  CEL_ROLE=member CEL_WORKSPACE="$T" CEL_TEAM=login CEL_TEAM_ROLE=builder CEL_TEAM_MEMBER=widget-login-builder \
    CEL_TEAM_BRANCH=team/login/builder _GUARD_CWD="${CWD:-$WT}" "$@"
}

_ro() { # ROLE (default qa), standing in the team dir
  local r="${ROLE:-qa}"
  CEL_ROLE=member CEL_WORKSPACE="$T" CEL_TEAM=login CEL_TEAM_ROLE="$r" CEL_TEAM_MEMBER="widget-login-$r" \
    _GUARD_CWD="${CWD:-$TD}" "$@"
}

_FV_ROLES=( "core|repos/widget" "solo|repos/widget" "member|TD" "lane|.cel/solo/widget/x"
            "lead|.cel/products/widget/lead" "reviewer|/tmp" "|repos/widget" "|" "|/tmp" )

_fv() { # <CEL_ROLE> <cwd: relative to $T, TD, or absolute> <command> -> its verdict for that pane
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
