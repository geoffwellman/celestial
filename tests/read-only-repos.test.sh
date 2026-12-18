# shellcheck shell=bash
# A repo the workspace only reads (repos[].read_only): cel still clones and reads it, the value is a boolean (anything else
# fails closed and cel doctor says so), an agent's writes to it are refused by name in the commands and by the guard, and a
# person at their own shell is not refused by the commands.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/registry.sh"
source "$CEL_ROOT/lib/workspace.sh"
source "$CEL_ROOT/lib/doctor.sh"
source "$CEL_ROOT/lib/ws.sh"
source "$CEL_ROOT/lib/guard.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # `cel pr land` reads the runtime's commit (lib/rt.sh)

# A workspace "alpha": widget (a normal repo, checked out) and client-infra (read only, a local bare remote so a clone is real).
_ro_setup() {
  T="$(mktemp -d)"
  export CEL_REGISTRY="$T/registry.yaml" HOME="$T/home"
  mkdir -p "$T/alpha" "$T/home" "$T/bin" "$T/remotes"
  git init -q --bare "$T/remotes/client-infra.git"
  cat > "$T/alpha/workspace.yaml" <<EOF
name: alpha
repos:
  - name: widget
    url: git@github.com:alpha-org/widget.git
  - name: client-infra
    url: $T/remotes/client-infra.git
    read_only: true
EOF
  mkdir -p "$T/alpha/repos" && git init -q "$T/alpha/repos/widget"
  registry_add alpha "$T/alpha" ""
  # the forge's gh logs its argv and fails: a person's command reaches it and says so, never a read-only refusal
  printf '#!/bin/sh\necho "gh $*" >> "%s/gh.log"\nexit 1\n' "$T" > "$T/bin/gh"
  chmod +x "$T/bin/gh"
  export GH="$T/bin/gh"
}

# read-only is the key present and not false: true, a string, null are read-only; false and an absent key are not. A
# workspace.yaml that cannot be read is read-only (fail closed).
test_read_only_is_a_boolean_and_anything_else_fails_closed() {
  _ro_setup
  printf 'name: alpha\nrepos:\n  - {name: a, read_only: true}\n  - {name: b, read_only: false}\n  - {name: c}\n  - {name: d, read_only: "yes"}\n  - {name: e, read_only: }\n' > "$T/alpha/workspace.yaml"
  ws_repo_read_only "$T/alpha" a && ! ws_repo_read_only "$T/alpha" b && ! ws_repo_read_only "$T/alpha" c \
    && ws_repo_read_only "$T/alpha" d && ws_repo_read_only "$T/alpha" e && ! ws_repo_read_only "$T/alpha" nosuch
  local rc=0; ws_repo_read_only "$T/none" a || rc=$?
  assert_eq "$rc" "0"
  rm -rf "$T"
}

test_doctor_names_a_read_only_value_that_is_not_a_boolean() {
  _ro_setup
  printf 'name: alpha\nrepos:\n  - {name: widget, read_only: "yes"}\n  - {name: client-infra, read_only: true}\n' > "$T/alpha/workspace.yaml"
  local out; out="$(doctor_repo_read_only_lines "$T/alpha" alpha)"
  assert_contains "$out" 'alpha/widget: repos[].read_only is "yes", not true or false'
  case "$out" in *client-infra*) printf 'a boolean true was named as an error: %s\n' "$out"; rm -rf "$T"; return 1 ;; esac
  printf 'name: alpha\nrepos:\n  - {name: widget, read_only: false}\n  - {name: client-infra, read_only: true}\n' > "$T/alpha/workspace.yaml"
  assert_eq "$(doctor_repo_read_only_lines "$T/alpha" alpha)" ""
  rm -rf "$T"
}

# `ws sync` clones a read-only repo as it clones any other: the checkout is there and points at the client's remote
test_sync_still_clones_a_read_only_repo() {
  _ro_setup
  cmd_ws sync alpha >/dev/null 2>&1 || true
  [ -d "$T/alpha/repos/client-infra/.git" ] || { printf 'client-infra was not cloned\n'; rm -rf "$T"; return 1; }
  assert_eq "$(git -C "$T/alpha/repos/client-infra" remote get-url origin)" "$T/remotes/client-infra.git"
  rm -rf "$T"
}

# An agent's forge writes to a read-only repo are refused before any forge call, naming the setting
test_agent_forge_writes_to_a_read_only_repo_are_refused_by_name() {
  _ro_setup
  printf 'body\n' > "$T/body.md"
  local out rc=0
  out="$(CEL_ROLE=solo "$CEL_ROOT/bin/cel" pr open client-infra --head feat --base main --title t --body-file "$T/body.md" --workspace alpha 2>&1)" || rc=$?
  assert_eq "$rc" "1"
  assert_contains "$out" "client-infra is read_only in workspace.yaml"
  rc=0; out="$(CEL_ROLE=solo "$CEL_ROOT/bin/cel" pr ready client-infra#3 --workspace alpha 2>&1)" || rc=$?
  assert_eq "$rc" "1"
  assert_contains "$out" "client-infra is read_only in workspace.yaml"
  rc=0; out="$(CEL_ROLE=solo "$CEL_ROOT/bin/cel" pr land client-infra#3 --workspace alpha 2>&1)" || rc=$?
  assert_eq "$rc" "1"
  assert_contains "$out" "client-infra is read_only in workspace.yaml"
  rc=0; out="$(CEL_ROLE=solo "$CEL_ROOT/bin/cel" pr close client-infra#3 --workspace alpha 2>&1)" || rc=$?
  assert_eq "$rc" "1"
  assert_contains "$out" "client-infra is read_only in workspace.yaml"
  [ ! -e "$T/gh.log" ] || { printf 'a refused write still reached gh: %s\n' "$(cat "$T/gh.log")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A person's own shell (no agent mark) is not refused by the commands on account of read_only: the command goes on to the forge
test_person_is_not_refused_by_the_commands_for_read_only() {
  _ro_setup
  local out
  out="$(env -u CEL_ROLE -u CEL_ROLE_FILE -u CEL_INBOX_ME "$CEL_ROOT/bin/cel" pr ready client-infra#3 --workspace alpha 2>&1)" || true
  case "$out" in *read_only*) printf 'a person was refused for read_only: %s\n' "$out"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}

# The forge write behind cel's PR verbs refuses a read-only repo before it posts, naming the setting
test_forge_pr_comment_is_refused_for_a_read_only_repo() {
  _ro_setup
  local out rc=0
  out="$(CEL_ROLE=solo bash -c '. "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/forge.sh"; forge_pr_comment "$1" client-infra 3 "hi"' _ "$T/alpha" 2>&1)" || rc=$?
  assert_eq "$rc" "1"
  assert_contains "$out" "client-infra is read_only in workspace.yaml"
  [ ! -e "$T/gh.log" ] || { printf 'a refused comment still reached gh: %s\n' "$(cat "$T/gh.log")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The guard refuses the git and forge writes it can see to a read-only repo, for an agent, naming the setting. The other repo
# and every read stay open. The repo carries its GitHub remote here: the guard matches owner/name, and nothing is cloned.
test_guard_refuses_git_and_forge_writes_to_a_read_only_repo_and_allows_reads() {
  _ro_setup
  printf 'name: alpha\nrepos:\n  - {name: widget, url: git@github.com:alpha-org/widget.git}\n  - {name: client-infra, url: git@github.com:alpha-org/client-infra.git, read_only: true}\n' > "$T/alpha/workspace.yaml"
  git init -q "$T/alpha/repos/client-infra"
  export CEL_WORKSPACE="$T/alpha"
  local ro="$T/alpha/repos/client-infra" ok="$T/alpha/repos/widget" out
  _GUARD_CWD="$ro"; out="$(guard_classify solo 'git push origin main')"
  assert_contains "$out" "deny client-infra is read_only in workspace.yaml"
  _GUARD_CWD="$ok"; out="$(guard_classify solo "git -C $ro push origin main")"
  assert_contains "$out" "deny client-infra is read_only in workspace.yaml"
  _GUARD_CWD="$ok"; out="$(guard_classify solo "cd $ro && git push origin main")"
  assert_contains "$out" "deny client-infra is read_only in workspace.yaml"
  _GUARD_CWD="$ok"; out="$(guard_classify solo 'GIT_DIR=x git push origin main')"
  assert_contains "$out" "deny"
  _GUARD_CWD="$ok"; out="$(guard_classify solo 'gh pr comment 3 --repo alpha-org/client-infra --body hi')"
  assert_contains "$out" "deny client-infra is read_only in workspace.yaml"
  _GUARD_CWD="$ok"; out="$(guard_classify solo 'curl -X POST https://forge.example/api/v1/repos/alpha-org/client-infra/issues')"
  assert_contains "$out" "deny client-infra is read_only in workspace.yaml"
  _GUARD_CWD="$ro"; out="$(guard_classify solo 'gh pr comment 3 --body hi')"
  assert_contains "$out" "deny client-infra is read_only in workspace.yaml"
  _GUARD_CWD="$ro"; out="$(guard_classify solo 'gh pr view 3 --repo alpha-org/client-infra')"
  case "$out" in deny*) printf 'a read was refused: %s\n' "$out"; rm -rf "$T"; return 1 ;; esac
  _GUARD_CWD="$ok"; out="$(guard_classify solo 'git push origin main')"
  case "$out" in deny*) printf 'a push to the writable repo was refused: %s\n' "$out"; rm -rf "$T"; return 1 ;; esac
  _GUARD_CWD="$ok"; out="$(guard_classify solo 'gh pr comment 3 --repo alpha-org/widget --body hi')"
  case "$out" in deny*) printf 'a comment on the writable repo was refused: %s\n' "$out"; rm -rf "$T"; return 1 ;; esac
  rm -rf "$T"
}
