# shellcheck shell=bash
# WHAT A MACHINE MAY NOT HAVE, AND NO PACKAGE ADDS: each returns 0, or says why the test steps aside and returns 1. The run
# shows the reason under the test's name and counts it in its last line.
#   needs_x || return 0
# A program that is only not installed is no reason to skip: the sandbox image has them all (tests/fixtures/sandbox-image-needs.sh).

[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2

# Closing a shell and retiring a reviewer go by the children the kernel lists for each thread. A kernel built without that list (Daytona's
# sandboxes) proves nothing about a process, so cel closes nothing there, and a test that it does close cannot hold.
needs_proc_children() {
  [ ! -e "/proc/$BASHPID/task/$BASHPID/children" ] || return 0
  echo "note: stepped aside: this kernel lists no process's children (/proc/<pid>/task/<tid>/children), which cel closes and retires by"
  return 1
}

# The sandbox image has no browser, by choice: 300 MB on every sandbox for the few that touch the dashboard. There, and only there
# (/cel is the image's), a test that drives one skips, and CI runs it. Anywhere else the test goes on and fails for want of one, so that
# no browser test goes unrun unseen.
needs_chrome() {
  [ -d /cel ] || return 0
  [ -z "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tools/qa-record/chrome.mjs'; console.log(findChrome())")" ] || return 0
  echo "note: stepped aside: the sandbox image has no browser - CI runs this test"
  return 1
}

# A test of the real Docker engine: a sandbox has none, and nor does every box.
needs_docker() {
  ! docker info >/dev/null 2>&1 || return 0
  echo "note: stepped aside: Docker is not usable here (docker info failed)"
  return 1
}

# worktree.useRelativePaths came with git 2.48; an older git writes the entry absolute whatever the setting says. git gives its usage
# only inside a repo, and a test's folder need not be one.
needs_git_relative_worktrees() {
  case "$(git -C "$CEL_ROOT" worktree add -h 2>&1)" in *relative-paths*) return 0 ;; esac
  echo "note: stepped aside: $(git --version) writes no relative worktree entry (git 2.48 does)"
  return 1
}
