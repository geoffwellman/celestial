# shellcheck shell=bash
# Work at risk in a worktree: what would be lost if it went away now.
[ -n "${_CEL_STALL:-}" ] && return 0
_CEL_STALL=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"

# What would be LOST if this worktree went away right now.
#   ""                     nothing - everything is pushed and clean
#   "unpushed=K dirty=M"   K commits the remote has never seen, M dirty files
# Shared on purpose: the number that decides
# whether losing this worktree costs work should be computed the same way by
# whoever is asking.
# `.agent/` is excluded: result.md and verdict.json are the worker's REPORT,
# written at the end and never committed, so counting them would make every
# finished worker look like one holding work at risk. Untracked code still counts.
stall_work_at_risk() { # <worktree>
  local wt="$1" br dirty unpushed base
  [ -d "$wt" ] || return 0
  dirty="$(git -C "$wt" status --porcelain 2>/dev/null | grep -v ' \.agent/' | grep -c . || true)"
  br="$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  unpushed=0
  if [ -n "$br" ] && [ "$br" != HEAD ]; then
    if git -C "$wt" rev-parse --verify -q "origin/$br" >/dev/null 2>&1; then
      unpushed="$(git -C "$wt" rev-list --count "origin/$br..HEAD" 2>/dev/null || printf 0)"
    else
      # No remote branch AT ALL: everything this worktree has ever committed
      # is unpushed.
      base="$(git -C "$wt" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || printf 'origin/main')"
      git -C "$wt" rev-parse --verify -q "$base" >/dev/null 2>&1 \
        && unpushed="$(git -C "$wt" rev-list --count "$base..HEAD" 2>/dev/null || printf 0)" \
        || unpushed=0
    fi
  fi
  [ "${dirty:-0}" -gt 0 ] || [ "${unpushed:-0}" -gt 0 ] \
    && printf 'unpushed=%s dirty=%s' "${unpushed:-0}" "${dirty:-0}"
  return 0
}
