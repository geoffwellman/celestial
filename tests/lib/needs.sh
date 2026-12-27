# shellcheck shell=bash
# WHAT A MACHINE MAY NOT HAVE, AND NO PACKAGE ADDS: each says why the test skips and returns 1, or returns 0.
#   needs_x || return 0
# A program that is only not installed is no reason to skip: the sandbox image has them all (tests/lib/sandbox-image-needs.sh).

# Closing a shell and retiring a reviewer go by the children the kernel lists for each thread. A kernel built without that list (Daytona's
# sandboxes) proves nothing about a process, so cel closes nothing there, and a test that it does close cannot hold.
needs_proc_children() {
  [ ! -e "/proc/$BASHPID/task/$BASHPID/children" ] || return 0
  echo "SKIP: this kernel lists no process's children (/proc/<pid>/task/<tid>/children), which cel closes and retires by"
  return 1
}

# The sandbox image has no browser, by choice: 300 MB on every sandbox for the few that touch the dashboard. There, and only there
# (/cel is the image's), a test that drives one skips, and CI runs it. Anywhere else the test goes on and fails for want of one, so that
# no browser test goes unrun unseen.
needs_chrome() {
  [ -d /cel ] || return 0
  [ -z "$(node --input-type=module -e "import {findChrome} from '$CEL_ROOT/tools/qa-record/chrome.mjs'; console.log(findChrome())")" ] || return 0
  echo "SKIP: the sandbox image has no browser - CI runs this test"
  return 1
}

# worktree.useRelativePaths came with git 2.48; an older git writes the entry absolute whatever the setting says.
needs_git_relative_worktrees() {
  case "$(git worktree add -h 2>&1)" in *relative-paths*) return 0 ;; esac
  echo "SKIP: $(git --version) writes no relative worktree entry (git 2.48 does)"
  return 1
}
