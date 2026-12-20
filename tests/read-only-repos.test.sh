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

# ---- b171 review (#716): the guard's writes and reads, and the commands ----
# The fixture: alpha with widget (writable, the checkout OK_DIR) and client-infra (read only, the checkout RO_DIR); CEL_WORKSPACE is alpha.
_ro_guard_fixture() { # [client url] -> RO_DIR, OK_DIR
  _ro_setup
  printf 'name: alpha\nrepos:\n  - {name: widget, url: git@github.com:alpha-org/widget.git}\n  - {name: client-infra, url: %s, read_only: true}\n' "${1:-git@github.com:alpha-org/client-infra.git}" > "$T/alpha/workspace.yaml"
  git init -q "$T/alpha/repos/client-infra"
  git -C "$T/alpha/repos/widget" remote add origin git@github.com:alpha-org/widget.git
  export CEL_WORKSPACE="$T/alpha"
  RO_DIR="$T/alpha/repos/client-infra"; OK_DIR="$T/alpha/repos/widget"
}
# <deny|allow> <cwd> <command>: the guard's verdict. A deny must be the read-only rule's (naming the setting)
_ro_guard_expect() {
  local out
  _GUARD_CWD="$2"; out="$(guard_classify solo "$3")"
  case "$1:$out" in
    deny:*"is read_only in workspace.yaml"*|deny:*"a repo it only reads"*) return 0 ;;
    deny:*) printf 'not refused by the read-only rule (%s): %s\n' "$3" "$out"; return 1 ;;
    allow:deny*) printf 'refused, but it is a read or a writable repo (%s): %s\n' "$3" "$out"; return 1 ;;
  esac
  return 0
}
# <deny|allow> <cwd> <command>...: every command gets that verdict
_ro_guard_all() {
  local want="$1" cwd="$2" c
  shift 2
  for c in "$@"; do _ro_guard_expect "$want" "$cwd" "$c" || return 1; done
}
# <cwd> <command>: refused by some rule (here the verdict rule, which refuses an unreadable graphql query in every repo)
_ro_guard_refused() {
  local out
  _GUARD_CWD="$1"; out="$(guard_classify solo "$2")"
  case "$out" in deny*) return 0 ;; esac
  printf 'not refused (%s): %s\n' "$2" "$out"
  return 1
}
# <cwd> <reason>: each command is refused, and its refusal names <reason> (a refusal by another rule does not count)
_ro_guard_reason() {
  local cwd="$1" want="$2" c out
  shift 2
  for c in "$@"; do
    _GUARD_CWD="$cwd"; out="$(guard_classify solo "$c")"
    case "$out" in *"$want"*) ;; *) printf 'not refused for "%s" (%s): %s\n' "$want" "$c" "$out"; return 1 ;; esac
  done
}

# A gh write with a flag before its verb: gh's --repo / -R may come before pr, and the verb is then not second
test_ro_w_refuses_a_gh_write_with_a_flag_before_the_verb() {
  _ro_guard_fixture
  _ro_guard_all deny "$OK_DIR" 'gh pr -R alpha-org/client-infra merge 3' 'gh pr --repo alpha-org/client-infra merge 3' 'gh --repo alpha-org/client-infra pr close 3' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Any gh write verb that names the repo is refused, not only the ones a list named
test_ro_w_refuses_a_gh_write_verb_the_list_did_not_name() {
  _ro_guard_fixture
  _ro_guard_all deny "$OK_DIR" 'gh label create bug -R alpha-org/client-infra' 'gh secret set NAME -R alpha-org/client-infra --body v' 'gh variable set NAME -R alpha-org/client-infra --body v' 'gh pr update-branch 3 -R alpha-org/client-infra' 'gh cache delete 1 -R alpha-org/client-infra' 'gh ruleset create -R alpha-org/client-infra' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The owner/name is compared in any case, on both sides: the workspace's url and the command's words and url
test_ro_w_matches_the_repo_slug_in_any_case() {
  _ro_guard_fixture 'git@github.com:Alpha-Org/Client-Infra.git'
  _ro_guard_all deny "$OK_DIR" 'gh pr comment 3 -R alpha-org/client-infra --body hi' 'git push git@github.com:alpha-org/client-infra.git main' 'gh api -X POST repos/alpha-org/client-infra/issues -f title=x' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
  _ro_guard_fixture
  _ro_guard_all deny "$OK_DIR" 'gh pr comment 3 -R Alpha-Org/Client-Infra --body hi' 'git push git@github.com:ALPHA-ORG/Client-Infra.git main' 'gh api -X POST repos/Alpha-Org/client-infra/issues -f title=x' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# tea's issue writes name the repo with -r
test_ro_w_refuses_tea_issue_writes_to_a_read_only_repo() {
  _ro_guard_fixture
  _ro_guard_all deny "$OK_DIR" 'tea issues create -r alpha-org/client-infra --title t' 'tea issues close 3 -r alpha-org/client-infra' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A repo named by an environment assignment on the line (GH_REPO), or a remote added on the same line and pushed to
test_ro_w_refuses_a_repo_named_by_an_assignment_or_a_remote_added_on_the_line() {
  _ro_guard_fixture
  _ro_guard_all deny "$OK_DIR" 'GH_REPO=alpha-org/client-infra gh pr comment 3 --body hi' 'git remote add x git@github.com:alpha-org/client-infra.git && git push x main' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A push to a remote by its NAME: the name's url in the push's own checkout or clone. A clone outside the workspace counts too
test_ro_w_refuses_a_push_to_a_remote_whose_url_is_read_only() {
  _ro_guard_fixture
  git -C "$OK_DIR" remote add ci git@github.com:alpha-org/client-infra.git
  _ro_guard_all deny "$OK_DIR" 'git push ci main' || { rm -rf "$T"; return 1; }
  local out="$T/outside"
  git init -q "$out"; git -C "$out" remote add origin git@github.com:alpha-org/client-infra.git
  _ro_guard_all deny "$out" 'git push origin main' || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" 'git push origin main' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A push whose remote is a variable: from a workspace with a read-only repo the guard cannot say which repo it reaches
test_ro_w_refuses_a_push_whose_remote_is_a_variable() {
  _ro_guard_fixture
  _ro_guard_all deny "$OK_DIR" 'git push $REMOTE main' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A quoted assignment before git push (a value with a space) does not hide the push
test_ro_w_sees_a_quoted_assignment_before_git_push() {
  _ro_guard_fixture
  _ro_guard_all deny "$RO_DIR" 'FOO="a b" git push origin main' 'GIT_SSH_COMMAND="ssh -i k" git push origin main' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Reads stay open: an explicit GET sends the fields as the query, and so does curl -G
test_ro_r_allows_a_gh_api_read_with_an_explicit_get() {
  _ro_guard_fixture
  _ro_guard_all allow "$OK_DIR" 'gh api -X GET repos/alpha-org/client-infra/issues -f state=open' 'gh api --method GET search/issues -f q=repo:alpha-org/client-infra' 'gh api -X GET repos/alpha-org/client-infra/pulls -F per_page=5' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A graphql call is a read unless its query has a mutation in it; a query read from a file cannot be seen, so it is refused
test_ro_r_allows_a_graphql_read_and_refuses_a_graphql_mutation() {
  _ro_guard_fixture
  local read='gh api graphql -f query={repository(owner:alpha-org,name:client-infra){name}}'
  local write='gh api graphql -f query=mutation{deleteRepository(input:{repositoryId:1}){clientMutationId}}'
  _ro_guard_all allow "$OK_DIR" "$read" || { rm -rf "$T"; return 1; }
  _ro_guard_all deny "$OK_DIR" "$write" || { rm -rf "$T"; return 1; }
  _ro_guard_refused "$OK_DIR" 'gh api graphql -F query=@client-infra.graphql' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_ro_r_allows_a_curl_get_with_its_data_in_the_query() {
  _ro_guard_fixture
  _ro_guard_all allow "$OK_DIR" 'curl -G https://api.github.com/repos/alpha-org/client-infra/issues -d state=open' || { rm -rf "$T"; return 1; }
  _ro_guard_all deny "$OK_DIR" 'curl -X POST https://api.github.com/repos/alpha-org/client-infra/issues -d title=x' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# cel ci rerun of a read-only repo's job is refused by name, before any forge call
test_ro_c_refuses_cel_ci_rerun_of_a_read_only_repo() {
  _ro_setup
  local out rc=0
  out="$(CEL_ROLE=solo "$CEL_ROOT/bin/cel" ci rerun client-infra 123 --workspace alpha 2>&1)" || rc=$?
  assert_eq "$rc" "1" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "client-infra is read_only in workspace.yaml" || { rm -rf "$T"; return 1; }
  [ ! -e "$T/gh.log" ] || { printf 'a refused rerun still reached gh: %s\n' "$(cat "$T/gh.log")"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# cel afk rebase-retry force-pushes; of a worktree of a read-only repo it is refused by name, before the fetch and the push
test_ro_c_refuses_afk_rebase_retry_of_a_read_only_repos_worktree() {
  _ro_setup
  local wt="$T/alpha/repos/client-infra" out rc=0
  git init -q -b feat "$wt"
  git -C "$wt" -c user.email=b@example.invalid -c user.name=b commit -q --allow-empty -m one
  out="$(CEL_ROLE=solo "$CEL_ROOT/bin/cel" afk rebase-retry "$wt" 2>&1)" || rc=$?
  assert_eq "$rc" "1" || { rm -rf "$T"; return 1; }
  assert_contains "$out" "client-infra is read_only in workspace.yaml" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A write reaches a read-only repo through what its line gives it, not only its own words - a variable the line sets, a
# quoted or variable GH_REPO, a command's output, or a find that runs the write. Each is judged spelt out, as the walk reads it.
# A repo or checkout held in a variable the line sets: gh's -R or --repo, braced and quoted uses, and a git -C path.
test_ro_w_refuses_a_write_whose_repo_or_checkout_is_a_variable() {
  _ro_guard_fixture
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    'r=alpha-org/client-infra; gh -R $r pr create --title t --body b' \
    'r=alpha-org/client-infra; gh pr create -R ${r} --title t' \
    'r=alpha-org/client-infra; gh --repo "$r" pr create --title t' \
    "d=$RO_DIR; git -C \"\$d\" push origin main" \
    "d=$RO_DIR; git -C \$d push origin main" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Reads through a variable stay open, and so does a write to the writable repo through one
test_ro_r_allows_reads_and_writes_to_the_writable_repo_through_variables() {
  _ro_guard_fixture
  _ro_guard_all allow "$OK_DIR" \
    'r=alpha-org/client-infra; gh -R $r pr view 3' \
    "d=$RO_DIR; git -C \"\$d\" fetch origin" \
    "d=$RO_DIR; git -C \"\$d\" log --oneline -3" || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" \
    'r=alpha-org/widget; gh -R $r pr create --title t' \
    "d=$OK_DIR; git -C \"\$d\" push origin main" \
    'r=alpha-org/widget; git push git@github.com:$r.git main' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# GH_REPO set on the line before a gh write - exported, quoted, built from a variable, or declared - names the repo it sets
test_ro_w_refuses_a_gh_repo_set_by_quotes_or_a_variable() {
  _ro_guard_fixture
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    'GH_REPO="alpha-org/client-infra" gh pr comment 3 --body x' \
    'export GH_REPO="alpha-org/client-infra"; gh pr comment 3 --body x' \
    "export GH_REPO='alpha-org/client-infra'; gh pr comment 3 --body x" \
    'o=alpha-org; export GH_REPO=$o/client-infra; gh pr comment 3 --body x' \
    'declare -x GH_REPO=alpha-org/client-infra; gh pr comment 3 --body x' || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" 'export GH_REPO="alpha-org/client-infra"; gh pr view 3' \
    'export GH_REPO="alpha-org/widget"; gh pr comment 3 --body x' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A repo, remote or checkout a command's output gives is refused when its text names the read-only repo: by owner and
# name, by a URL, or by its name as a path's last part (../client-infra). A git -C holding the repo is refused the same way
test_ro_w_refuses_a_repo_named_by_command_output() {
  _ro_guard_fixture
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    'git push $(printf %s git@github.com:alpha-org/client-infra.git) main' \
    'git push "$(printf %s git@github.com:alpha-org/client-infra.git)" main' \
    'gh -R "$(echo alpha-org/client-infra)" issue create --title t' \
    'gh -R $(echo alpha-org/client-infra) issue create --title t' \
    "git -C \"\$(realpath $RO_DIR)\" push" \
    'git -C "$(realpath ../client-infra)" push' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The same names in a read stay open, and so does a write whose command output names the writable repo
test_ro_r_allows_reads_and_writable_repos_named_by_command_output() {
  _ro_guard_fixture
  _ro_guard_all allow "$OK_DIR" \
    'gh -R "$(echo alpha-org/client-infra)" pr view 3' \
    "git -C \"\$(realpath $RO_DIR)\" fetch origin" || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" \
    'gh -R "$(echo alpha-org/widget)" issue create --title t' \
    "git -C \"\$(realpath $OK_DIR)\" push origin main" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A find that runs a write in the read-only checkout (-exec), or a write in any checkout it finds (-execdir, or xargs
# handing the found paths over), is refused; a find that runs a read there, or a write in the writable checkout, stays open
test_ro_w_refuses_a_write_a_find_runs_in_a_read_only_checkout() {
  _ro_guard_fixture
  local dir="$T/alpha/repos"
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    "find $dir -maxdepth 1 -name client-infra -exec git -C $RO_DIR push \\;" \
    "find $dir -maxdepth 1 -name client-infra -exec gh pr comment 3 -R alpha-org/client-infra --body x \\;" || { rm -rf "$T"; return 1; }
  _ro_guard_refused "$OK_DIR" "find $dir -maxdepth 1 -name client-infra -execdir git push \\;" || { rm -rf "$T"; return 1; }
  _ro_guard_refused "$OK_DIR" "find $dir -maxdepth 1 -name client-infra -print0 | xargs -0 -I{} git -C {} push" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A find's read of the read-only checkout, and a write it runs in the writable one, stay open
test_ro_r_allows_a_find_that_reads_the_read_only_checkout_or_writes_the_writable_one() {
  _ro_guard_fixture
  local dir="$T/alpha/repos"
  _ro_guard_all allow "$OK_DIR" "find $dir -maxdepth 1 -name client-infra -exec git -C $RO_DIR fetch \\;" || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" "find $dir -maxdepth 1 -name widget -exec git -C $OK_DIR push origin main \\;" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A push whose directory is a command's output that names no repo or path (git -C "$(pwd)") is one the guard cannot tell the
# repo of, as an unset variable's directory is: refused, from the read-only checkout too. A read through the same output stays open
test_ro_w_refuses_a_push_whose_directory_is_command_output_naming_no_repo() {
  _ro_guard_fixture
  _ro_guard_reason "$RO_DIR" "cannot tell which repo" 'git -C "$(pwd)" push origin main' || { rm -rf "$T"; return 1; }
  _ro_guard_reason "$OK_DIR" "cannot tell which repo" 'git -C "$(pwd)" push origin main' || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" 'git -C "$(pwd)" fetch origin' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A workspace.yaml that cannot be read is read-only (fail closed, as the rest of this file says): a write from its checkout is refused
# as one the guard cannot tell, with or without a variable in the line, and a read from the same checkout stays open
test_ro_w_refuses_a_write_when_the_workspace_file_cannot_be_read() {
  _ro_guard_fixture
  printf 'name: alpha\nrepos: [\n' > "$T/alpha/workspace.yaml"
  _ro_guard_reason "$OK_DIR" "cannot tell which repo" 'git push origin main' || { rm -rf "$T"; return 1; }
  _ro_guard_reason "$OK_DIR" "cannot tell which repo" 'd=$OK_DIR; git -C "$d" push origin main' || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" 'git fetch origin' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A push to the read-only repo whose directory is set by a substitution that follows a paren inside quotes or a backquote is
# refused by the read-only rule, which names the repo; the same shape aimed at the writable repo stays allowed. A # right
# after a $(...) is part of the word in bash (`echo $(true)#; x` runs x), not a comment, so a substitution after it is read;
# a # after a subshell's ) is a comment, so an apostrophe in it opens no quote.
test_ro_w_refuses_a_push_through_a_paren_inside_quotes_or_a_backquote() {
  _ro_guard_fixture
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    'a=$(echo `echo "("` ~/x); d=$(printf %s '"$RO_DIR"'); git -C "$d" push origin main' \
    'a=$(echo "(" ~/x); d=`printf %s '"$RO_DIR"'`; git -C "$d" push origin main' \
    'a=$(echo ")" ~/x); d=$(printf %s '"$RO_DIR"'); git -C "$d" push origin main' \
    'd=$(true)#$(printf %s '"$RO_DIR"'); git -C "${d:1}" push origin main' \
    'a=$(echo "$(echo "(")" ~/x); d=$(printf %s '"$RO_DIR"'); git -C "$d" push origin main; (true)# it'"'"'s' || { rm -rf "$T"; return 1; }
  # the same with nothing after the #: bash still reads it as part of the word, and the push's own substitution is seen
  local l
  for l in \
    'a=$(true)#; git -C "$(printf %s '"$RO_DIR"')" push origin main' \
    'a=$((1))#; git -C "$(printf %s '"$RO_DIR"')" push origin main' \
    'a=<(true)#; git -C "$(printf %s '"$RO_DIR"')" push origin main'; do
    _ro_guard_all deny "$OK_DIR" "$l" || { rm -rf "$T"; return 1; }
  done
  # a push between two heredocs whose bodies each hold one apostrophe: the apostrophes do not pair up and hide it
  _ro_guard_all deny "$OK_DIR" "$(printf 'cat > /tmp/a <<E\nit%ss\nE\ngit -C "$(printf %%s %s)" push origin main\ncat > /tmp/b <<E\nBob%ss\nE' "'" "$RO_DIR" "'")" || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" 'a=$(echo "(" ~/x); git -C "$(realpath '"$OK_DIR"')" push origin main' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A # straight after a process substitution is part of its word, as after $(...): bash prints /dev/fd/63# and runs the
# push after it, so that push is read and refused. A # after a space is a comment, and a push in one does not run.
test_ro_w_refuses_a_push_after_a_process_substitution_and_a_hash() {
  _ro_guard_fixture
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    "echo <(true)#; git -C $RO_DIR push origin main" \
    "diff <(true) <(true)#; git -C $RO_DIR push origin main" || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" "echo <(true) # git -C $RO_DIR push origin main" \
    "echo <(true)#; git -C $RO_DIR fetch origin" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A push inside a substitution is a write, however it is nested up to four deep and however its directory is spelled inside it: a
# substitution for the directory, quoted or not, after another substitution, a backquote, or a directory no name can tell.
test_ro_w_refuses_a_push_nested_in_a_substitution() {
  _ro_guard_fixture
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    'x=$(git -C $(printf %s '"$RO_DIR"') push origin main)' \
    'x=$(git -C "$(printf %s '"$RO_DIR"')" push origin main)' \
    'x=$(true)$(git -C $(printf %s '"$RO_DIR"') push origin main)' \
    'x=$(git -C $(printf %s $(printf %s '"$RO_DIR"')) push origin main)' \
    'x=$(git -C `printf %s '"$RO_DIR"'` push origin main)' || { rm -rf "$T"; return 1; }
  _ro_guard_reason "$OK_DIR" "cannot tell which repo" 'x=$(git -C $(echo $DIR) push origin main)' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The same nested shapes that read (fetch, log, status) stay open, and a push aimed at the writable repo through a
# resolvable path stays open at every depth
test_ro_r_allows_a_nested_read_and_a_nested_write_to_the_writable_repo() {
  _ro_guard_fixture
  _ro_guard_all allow "$OK_DIR" \
    'x=$(git -C $(printf %s '"$RO_DIR"') fetch origin)' \
    'x=$(git -C "$(printf %s '"$RO_DIR"')" log --oneline -3)' \
    'x=$(true)$(git -C $(printf %s '"$RO_DIR"') status)' || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" \
    'x=$(git -C $(realpath '"$OK_DIR"') push origin main)' \
    'x=$(git -C "$(realpath '"$OK_DIR"')" push origin main)' \
    'x=$(true)$(git -C $(realpath '"$OK_DIR"') push origin main)' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A push in a backquote whose directory comes from a backquote inside it: \` opens the inner one, since bash reads the
# outer body with \` and \\ unescaped. The same with a read stays open, and so does the writable repo's.
test_ro_w_refuses_a_push_in_a_backquote_whose_directory_is_an_escaped_backquote() {
  _ro_guard_fixture
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    'x=`d=\`printf %s '"$RO_DIR"'\`; git -C "$d" push origin main`' \
    'x=`git -C \`printf %s '"$RO_DIR"'\` push origin main`' || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" \
    'x=`d=\`printf %s '"$RO_DIR"'\`; git -C "$d" fetch origin`' \
    'x=`git -C \`printf %s '"$RO_DIR"'\` log -1`' \
    'x=`git -C \`realpath '"$OK_DIR"'\` push origin main`' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A # after a subshell's ) is a comment, as bash reads it: the apostrophe in it opens no quote, so the push on the next line is
# read and refused, and a read on that line stays allowed.
test_ro_w_refuses_a_push_on_the_line_after_a_subshells_hash_and_apostrophe() {
  _ro_guard_fixture
  _ro_guard_all deny "$OK_DIR" "$(printf "(true)# it's\ngit -C %s push origin main" "$RO_DIR")" \
    "$(printf "(true)# it's\nd=\$(printf %%s %s); git -C \"\$d\" push origin main" "$RO_DIR")" || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" "$(printf "(true)# it's\ngit -C %s fetch origin" "$RO_DIR")" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A push nested in substitutions is judged at depth four: refused for the read-only repo, allowed for the writable one through a
# resolvable path. Nested over four with a write in it, the line is refused when its directory cannot be told.
test_ro_w_judges_a_push_four_substitutions_deep_and_refuses_one_nested_past_that() {
  _ro_guard_fixture
  local i ro ok u
  ro='$(printf %s '"$RO_DIR"')'; ok='$(realpath '"$OK_DIR"')'; u='$(echo $DIR)'
  for i in 1 2 3; do ro="\$(git -C $ro push origin main)"; ok="\$(git -C $ok push origin main)"; u="\$(git -C $u push origin main)"; done
  _ro_guard_expect deny "$OK_DIR" "x=$ro" || { rm -rf "$T"; return 1; }
  _ro_guard_expect allow "$OK_DIR" "x=$ok" || { rm -rf "$T"; return 1; }
  ro="\$(git -C $ro push origin main)"; u="\$(git -C $u push origin main)"
  _ro_guard_expect deny "$OK_DIR" "x=$ro" || { rm -rf "$T"; return 1; }
  _ro_guard_reason "$OK_DIR" "cannot tell which repo" "x=$u" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# The worst shape to judge: a push four substitutions deep into the writable repo, every level a write the guard must judge. It is
# allowed, and judged inside the guard's time limit (10 s, as the folder timing test holds it to).
test_ro_w_judges_a_push_four_substitutions_deep_inside_the_time_limit() {
  _ro_guard_fixture
  local i s t0 ms
  s='$(printf %s '"$OK_DIR"')'
  for i in 1 2 3; do s="\$(git -C $s push origin main)"; done
  t0="$(date +%s%N)"
  _ro_guard_expect allow "$OK_DIR" "x=$s" || { rm -rf "$T"; return 1; }
  ms=$(( ($(date +%s%N) - t0) / 1000000 ))
  echo "note: a push four substitutions deep into the writable repo, judged in $ms ms"
  [ "$ms" -lt 10000 ] || { echo "took $ms ms (the guard's limit is 10 s)"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# <n> <command> <prefix>: the command nested n substitutions deep, each level `<prefix> $(...)`, or with b as the fourth
# argument a backquote, escaped as bash reads a backquote inside another
_ro_nest() {
  local s="$2" i
  for ((i = 0; i < $1; i++)); do
    if [ "${4-}" = b ]; then s="${s//\\/\\\\}"; s="${s//\`/\\\`}"; s="$3 \`$s\`"; else s="$3 \$($s)"; fi
  done
  printf '%s' "$s"
}

# A read nested six deep is never refused, whatever words it holds: high, teams, instead and pushd are words, not a gh, a tea
# or a push, in a $(...) or a backquote, and a gh in a path is a path
test_ro_r_allows_a_read_nested_six_deep_whatever_words_it_holds() {
  _ro_guard_fixture
  local w read="git -C $RO_DIR log --oneline -1 --grep high"
  for w in high teams instead pushd; do
    _ro_guard_all allow "$OK_DIR" "$(_ro_nest 6 "echo $w" echo)" "x=\$($(_ro_nest 5 "$read" "echo $w"))" || { rm -rf "$T"; return 1; }
  done
  _ro_guard_all allow "$OK_DIR" \
    'echo "$(echo $(echo $(echo $(echo $(echo high)))))"' \
    'v=$(echo $(echo $(echo $(echo $(echo $(cat ~/.config/gh/hosts.yml))))))' \
    "$(_ro_nest 6 "$read" 'echo high teams instead pushd')" \
    "$(_ro_nest 6 "$read" 'echo high teams instead pushd' b)" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A write nested six deep is refused, even into the writable repo, since the guard does not follow it: a git push, a gh write, a gh
# api write, a tea write and a curl write to a forge API, in a $(...) or a backquote, with a read on every level around it
test_ro_w_refuses_every_write_nested_six_deep() {
  _ro_guard_fixture
  local c
  for c in "git -C \$(realpath $OK_DIR) push origin main" 'gh issue comment 3 -R alpha-org/widget --body hi' \
    'gh api -X POST repos/alpha-org/widget/issues -f title=x' 'tea issues close 3 -r alpha-org/widget' \
    'curl -X POST https://api.github.com/repos/alpha-org/widget/issues -d x'; do
    _ro_guard_reason "$OK_DIR" "cannot tell which repo" "x=\$($(_ro_nest 5 "$c" 'echo high'))" "$(_ro_nest 6 "$c" echo b)" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

# EVAL RUNS ITS ARGUMENTS AS A COMMAND, and the guard reads them as that command: a write through eval to the read-only repo
# is refused by name - quoted or not, its directory spelt out or from a substitution, a cd inside eval's string moving it, at
# the top level, inside a substitution and inside a `bash -c` string
test_ro_w_refuses_a_write_through_eval() {
  _ro_guard_fixture
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    'eval "git -C '"$RO_DIR"' push origin main"' \
    'eval git -C $(printf %s '"$RO_DIR"') push origin main' \
    "eval 'git -C $RO_DIR push origin main'" \
    "eval git -C $RO_DIR push origin main" \
    "eval 'git -C \$(printf %s $RO_DIR) push origin main'" \
    'eval "cd '"$RO_DIR"'; git push origin main"' \
    'builtin eval -- "git -C '"$RO_DIR"' push origin main"' \
    'x=$(eval "git -C '"$RO_DIR"' push origin main")' \
    'x=$(eval git -C $(printf %s '"$RO_DIR"') push origin main)' \
    "bash -c 'eval \"git -C $RO_DIR push origin main\"'" \
    'eval "gh pr comment 3 -R alpha-org/client-infra --body hi"' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# An eval of a harmless command, and an eval that names the read-only repo only to read it, stay open; so does a push through
# eval to the writable repo
test_ro_r_allows_an_eval_that_reads_the_read_only_repo_or_writes_the_writable_one() {
  _ro_guard_fixture
  _ro_guard_all allow "$OK_DIR" 'eval "echo hi"' \
    'eval "git -C '"$RO_DIR"' fetch origin"' \
    "eval 'git -C $RO_DIR log --oneline -3'" \
    'eval git -C $(printf %s '"$RO_DIR"') status' \
    'x=$(eval "git -C '"$RO_DIR"' fetch origin")' \
    'eval "gh pr view 3 -R alpha-org/client-infra"' \
    'eval "git -C '"$OK_DIR"' push origin main"' \
    'x=$(eval git -C $(realpath '"$OK_DIR"') push origin main)' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# An eval whose whole argument is a name the line sets to a literal runs that literal: `c="git -C <ro> push"; eval "$c"` is the
# push, refused by name, quoted or not; an eval of such a name holding a read, or a harmless command, stays open
test_ro_w_refuses_a_push_through_eval_of_a_name_the_line_sets() {
  _ro_guard_fixture
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    "c=\"git -C $RO_DIR push origin main\"; eval \"\$c\"" \
    "c=\"git -C $RO_DIR push origin main\"; eval \$c" \
    "c='git -C $RO_DIR push origin main'; eval \"\${c}\"" || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" "c=\"git -C $RO_DIR log -1\"; eval \"\$c\"" 'c="echo hi"; eval $c' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A name the line sets to a literal is read as that literal wherever it stands in an eval's text, not only as its whole argument,
# and so is a name the line copies one into (d=$c, d="${c}"): `c="git -C <ro>"; eval "$c push origin main"` is the push, refused
# by name - after && in eval's string, split over two names, braced, single-quoted (eval expands it itself), with a redirect after.
# An eval of such a name holding a read or a harmless command, or a push to the writable repo, stays open
test_ro_w_refuses_a_push_through_a_line_set_name_anywhere_in_an_eval_string() {
  _ro_guard_fixture
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    "c=\"git -C $RO_DIR push origin main\"; eval \"\$c && true\"" \
    "c=\"git -C $RO_DIR\"; eval \"\$c push origin main\"" \
    "c=\"git -C $RO_DIR push origin main\"; d=\$c; eval \"\$d\"" \
    "c='git -C $RO_DIR push origin main'; d=\"\${c}\"; eval \"\$d\"" \
    "a='git -C $RO_DIR'; b='push origin main'; eval \"\$a \$b\"" \
    "c=\"git -C $RO_DIR\"; eval \"\${c} push origin main\" 2>/dev/null" \
    "c=\"git -C $RO_DIR\"; eval '\$c push origin main'" || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" "c='ls -la'; eval \"\$c && true\"" \
    "c=\"git -C $RO_DIR\"; eval \"\$c log -1 && true\"" \
    "c=\"git -C $OK_DIR\"; d=\$c; eval \"\$d push origin main\"" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Past the nesting the guard follows, a write through eval is a write all the same: refused where the workspace has a read-only
# repo, and a read through eval at that depth is not
test_ro_w_refuses_a_write_through_eval_nested_six_deep() {
  _ro_guard_fixture
  local c="eval \"git -C \$(realpath $OK_DIR) push origin main\""
  _ro_guard_reason "$OK_DIR" "cannot tell which repo" "x=\$($(_ro_nest 5 "$c" 'echo high'))" "$(_ro_nest 6 "$c" echo b)" || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" "$(_ro_nest 6 "eval \"git -C $RO_DIR log -1\"" echo)" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A PUSH IS JUDGED BY WHERE IT REALLY GOES. A remote the line itself points at the read-only repo, earlier on the same line,
# adds to where the push goes: added (git -C <checkout> remote add, remote's own -v before add too), re-pointed (set-url,
# --push too), given a pushurl or an insteadOf by git config, given by the push's own -c option, or made by a clone
test_ro_w_refuses_a_push_through_a_remote_the_line_points_at_the_read_only_repo() {
  _ro_guard_fixture
  local u=git@github.com:alpha-org/client-infra.git w=git@github.com:alpha-org/widget.git
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    "git -C $OK_DIR remote add ro $u && git -C $OK_DIR push ro main" \
    "git -C $OK_DIR remote -v add ro $u && git -C $OK_DIR push ro main" \
    "git -C $OK_DIR remote --verbose add ro $u && git -C $OK_DIR push ro main" \
    "git -C $OK_DIR remote set-url origin $u && git -C $OK_DIR push origin main" \
    "git -C $OK_DIR remote set-url --push origin $u && git -C $OK_DIR push origin main" \
    "git -C $OK_DIR config remote.origin.pushurl $u && git -C $OK_DIR push origin main" \
    "git -C $OK_DIR config url.$u.insteadOf $w && git -C $OK_DIR push origin main" \
    "git -C $OK_DIR -c url.$u.pushInsteadOf=$w push origin main" \
    "git clone $u $T/c && git -C $T/c push origin main" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_ro_git_alias_pushes_follow_config_without_running_aliases() {
  _ro_guard_fixture
  local c failed=0
  export GIT_CONFIG_GLOBAL="$T/global"
  git -C "$OK_DIR" remote add ci git@github.com:alpha-org/client-infra.git
  git -C "$OK_DIR" config alias.p push
  git -C "$OK_DIR" config alias.ship '!git push ci'
  git -C "$OK_DIR" config alias.look 'log -1'
  git config --global alias.publish 'p ci'
  git config --global alias.send '!git push "$@"'
  git -C "$OK_DIR" config alias.inspect "!touch $T/ran"
  for c in 'git p ci main' 'git ship main' 'git publish main' 'git send ci main' \
    'git -c alias.upload=push upload ci main' "git -c 'alias.upload=!git push ci' upload main" \
    "git -C $OK_DIR p ci main"; do
    _ro_guard_expect deny "$OK_DIR" "$c" || failed=1
  done
  _ro_guard_all allow "$OK_DIR" 'git look' 'git inspect' 'git p origin main' 'git send origin main' 'git -c alias.ship=status ship' || failed=1
  [ ! -e "$T/ran" ] || failed=1
  rm -rf "$T"
  return "$failed"
}

# Git follows an alias chain to any depth, so a chain longer than the guard follows may end in a push: it is a push from a
# place that cannot be told, refused where the workspace has a read-only repo. A short chain that ends in a read stays open
test_ro_w_an_alias_chain_longer_than_the_guard_follows_is_an_unknown_push() {
  _ro_guard_fixture
  local i
  git -C "$OK_DIR" remote add ci git@github.com:alpha-org/client-infra.git
  for i in $(seq 1 19); do git -C "$OK_DIR" config "alias.a$i" "a$((i + 1))"; done
  git -C "$OK_DIR" config alias.a20 push
  for i in $(seq 1 5); do git -C "$OK_DIR" config "alias.r$i" "r$((i + 1))"; done
  git -C "$OK_DIR" config alias.r6 'log -1'
  _ro_guard_reason "$OK_DIR" "cannot tell which repo" 'git a1 ci main' 'git a5 ci main' || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" 'git r1' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# An alias --config-env could give comes from the environment, which the guard's own git cannot read, so a git command whose
# verb is no builtin, with --config-env on it, is a push from a place that cannot be told; a builtin with one stays open
test_ro_w_an_alias_config_env_could_give_is_an_unknown_push() {
  _ro_guard_fixture
  git -C "$OK_DIR" remote add ci git@github.com:alpha-org/client-infra.git
  _ro_guard_reason "$OK_DIR" "cannot tell which repo" 'V=push git --config-env=alias.x=V x ci main' \
    'git --config-env alias.x=V x ci main' || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" 'P=cat git --config-env=core.pager=P log -1' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A line that sets git's config through the environment (GIT_CONFIG_PARAMETERS, GIT_CONFIG_COUNT and its KEY_n and VALUE_n),
# or HOME or XDG_CONFIG_HOME, can give git an alias the guard's own git cannot read: a git command whose verb is no builtin is
# then a push from a place that cannot be told, refused naming the variable. In a workspace with no read-only repo it is not
test_ro_w_a_git_command_beside_a_variable_that_can_give_an_alias_is_an_unknown_push() {
  _ro_guard_fixture
  local c v
  git -C "$OK_DIR" remote add ci git@github.com:alpha-org/client-infra.git
  local -a cases=(
    "GIT_CONFIG_PARAMETERS"$'\t'"GIT_CONFIG_PARAMETERS=\"'alias.x=push'\" git x ci main"
    "GIT_CONFIG_PARAMETERS"$'\t'"export GIT_CONFIG_PARAMETERS=\"'alias.x=push'\"; git x ci main"
    "GIT_CONFIG_COUNT"$'\t'"GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.x GIT_CONFIG_VALUE_0=push git x ci main"
    "HOME"$'\t'"HOME=$T/h git x ci main"
    "XDG_CONFIG_HOME"$'\t'"XDG_CONFIG_HOME=$T/x git x ci main"
  )
  for c in "${cases[@]}"; do
    v="${c%%$'\t'*}"
    _ro_guard_reason "$OK_DIR" "the line sets $v," "${c#*$'\t'}" || { rm -rf "$T"; return 1; }
  done
  printf 'name: alpha\nrepos:\n  - {name: widget}\n' > "$T/alpha/workspace.yaml"
  for c in "${cases[@]}"; do _ro_guard_expect allow "$OK_DIR" "${c#*$'\t'}" || { rm -rf "$T"; return 1; }; done
  rm -rf "$T"
}

# A remote already in the checkout's config, as git resolves it there: its url or pushurl, url.<base>.insteadOf and
# pushInsteadOf (for a url given in a remote's place too), a remote whose name has a slash, a push that names its remote
# after -o or by --repo, and one that names none (remote.pushDefault)
test_ro_w_refuses_a_push_through_a_remote_the_checkout_points_at_the_read_only_repo() {
  _ro_guard_fixture
  local u=git@github.com:alpha-org/client-infra.git
  git -C "$OK_DIR" -c user.name=x -c user.email=x@y commit -q --allow-empty -m x
  git -C "$OK_DIR" remote add ci "$u"
  git -C "$OK_DIR" remote add up/ro "$u"
  git -C "$OK_DIR" remote add pu git@github.com:alpha-org/widget.git && git -C "$OK_DIR" config remote.pu.pushurl "$u"
  git -C "$OK_DIR" remote add io zz:client && git -C "$OK_DIR" config "url.$u.insteadOf" zz:client
  git -C "$OK_DIR" remote add pio yy:client && git -C "$OK_DIR" config "url.$u.pushInsteadOf" yy:client
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" 'git push ci main' 'git push pu main' \
    'git push up/ro main' 'git push io main' 'git push pio main' 'git push zz:client main' 'git push -o ci.skip ci main' \
    'git push --repo=ci' || { rm -rf "$T"; return 1; }
  git -C "$OK_DIR" config remote.pushDefault ci
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" 'git push' "git -C $OK_DIR push" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A change the guard cannot follow - a remote renamed, a pushurl unset - or a line that moves the config git reads its remotes
# from (HOME, XDG_CONFIG_HOME, GIT_CONFIG_*, whatever -C says) leaves the push's repo unknown: refused, as any write whose repo
# the guard cannot tell is in a workspace with a read-only repo
test_ro_w_refuses_a_push_whose_remote_a_change_on_the_line_hides() {
  _ro_guard_fixture
  local u=git@github.com:alpha-org/client-infra.git
  git -C "$OK_DIR" remote add ci "$u"
  git -C "$OK_DIR" remote add pw "$u" && git -C "$OK_DIR" config remote.pw.pushurl git@github.com:alpha-org/widget.git
  _ro_guard_reason "$OK_DIR" "cannot tell which repo" \
    "git -C $OK_DIR remote rename ci x && git -C $OK_DIR push x main" \
    "git -C $OK_DIR config --unset remote.pw.pushurl && git -C $OK_DIR push pw main" \
    "HOME=/tmp/elsewhere git -C $OK_DIR push origin main" \
    "GIT_CONFIG_GLOBAL=/tmp/g git -C $OK_DIR push origin main" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_ro_push_config_spellings_require_a_separate_call_only_for_protected_workspaces() {
  _ro_guard_fixture
  local c failed=0
  local -a changes=( 'for HOME in /tmp; do :; done' 'printf -v HOME /tmp' 'read HOME' 'HOME+=/tmp'
    'export XDG_CONFIG_HOME' 'declare GIT_CONFIG_GLOBAL' 'GIT_AUTHOR_NAME=x' 'read GIT_DIR'
    'git config user.name reader' 'git -C . config remote.temp.url git@github.com:alpha-org/widget.git'
    'sed -i s/a/b/ .git/config' 'printf x >> .git/config' 'cat >> .git/config' 'tee .git/config.worktree'
    'cp x .git/worktrees/demo/config.worktree' 'cat >> ~/.gitconfig' 'printf x >> ~/.config/git/config' )
  for c in "${changes[@]}"; do
    _ro_guard_reason "$OK_DIR" 'push in a call of its own' "$c; git push origin main" || failed=1
    _ro_guard_expect allow "$OK_DIR" "$c" || failed=1
  done
  printf 'name: alpha\nrepos:\n  - {name: widget}\n' > "$T/alpha/workspace.yaml"
  for c in "${changes[@]}"; do
    _ro_guard_expect allow "$OK_DIR" "$c; git push origin main" || failed=1
  done
  rm -rf "$T"
  return "$failed"
}

# Quoted prose is data: a commit message that names HOME, GIT_DIR or .gitconfig beside a push to the writable repo is no
# change to git's config, and the push stays open. Code still counts: a shell's -c string, eval's, a $(...) in the message,
# and a quoted path to a config file are refused beside a push
test_ro_r_quoted_prose_beside_a_push_is_no_config_change() {
  _ro_guard_fixture
  _ro_guard_all allow "$OK_DIR" "git commit -m 'read HOME docs' && git push origin main" \
    "git commit -m 'Fix GIT_DIR handling for worktrees' && git push origin main" \
    "git commit -m 'fix for .gitconfig parsing' && git push origin main" || { rm -rf "$T"; return 1; }
  _ro_guard_reason "$OK_DIR" 'push in a call of its own' "bash -c 'read HOME'; git push origin main" \
    'eval "read HOME"; git push origin main' 'git commit -m "$(read HOME)" && git push origin main' \
    'printf x >> ".git/config"; git push origin main' 'cat >> "$HOME/.gitconfig"; git push origin main' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A bare config or config.worktree written in a .git folder, or in a worktree's folder under .git/worktrees, is git's config:
# refused beside a push. Reading it there is not
test_ro_w_a_bare_config_written_in_a_git_folder_is_a_config_change() {
  _ro_guard_fixture
  _ro_guard_reason "$OK_DIR" 'push in a call of its own' 'cd .git && printf x >> config; cd .. && git push origin main' \
    'cd .git/worktrees/w && printf x >> config.worktree; cd ../../.. && git push origin main' || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" 'cd .git && cat config; cd .. && git push origin main' || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A push refused because HOME, XDG_CONFIG_HOME or a GIT_* variable is set on the line - by its own leading assignments, env's,
# or a piece of the line that assigns or exports it - says so: the refusal names the variable, why it hides where the push
# goes, and what works instead (the push in a call of its own, without it), and names the variables that count: every GIT_*
test_ro_w_a_push_beside_a_git_or_home_variable_is_refused_naming_it_and_what_works() {
  _ro_guard_fixture
  local v c k
  for v in HOME XDG_CONFIG_HOME GIT_DIR GIT_CONFIG_GLOBAL GIT_SSH_COMMAND; do
    c="$v=/tmp/elsewhere git -C $OK_DIR push origin main"
    _ro_guard_reason "$OK_DIR" "the line sets $v, which can change the repository git pushes from, the config it reads its remotes and aliases from, or how it reaches them" "$c" \
      && _ro_guard_reason "$OK_DIR" "Run the push in a call of its own, without setting $v on that line" "$c" \
      && _ro_guard_reason "$OK_DIR" "The variables that count are HOME, XDG_CONFIG_HOME and every GIT_* variable, however the line sets them" "$c" \
      || { rm -rf "$T"; return 1; }
  done
  for k in "XDG_CONFIG_HOME"$'\t'"env XDG_CONFIG_HOME=/tmp/x git -C $OK_DIR push origin main" \
           "GIT_CONFIG_GLOBAL"$'\t'"export GIT_CONFIG_GLOBAL=/tmp/g; git -C $OK_DIR push origin main" \
           "HOME"$'\t'"HOME=/tmp/x; git -C $OK_DIR push origin main"; do
    _ro_guard_reason "$OK_DIR" "the line sets ${k%%$'\t'*}," "${k#*$'\t'}" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

# Every GIT_* assignment counts, even when it normally only affects transport.
test_ro_push_config_assignments_are_kept_apart_but_echoing_text_is_allowed() {
  _ro_guard_fixture
  _ro_guard_all deny "$OK_DIR" "GIT_SSH_COMMAND=\"ssh -i k\" git -C $OK_DIR push origin main" \
    "GIT_TERMINAL_PROMPT=0 git -C $OK_DIR push origin main" \
    "GIT_ASKPASS=true GIT_AUTHOR_NAME=x GIT_COMMITTER_EMAIL=y git -C $OK_DIR push origin main" \
    "HOME=/tmp/x npm test && git -C $OK_DIR push origin main" || { rm -rf "$T"; return 1; }
  local read_cmd failed=0
  for read_cmd in 'echo "HOME=x"' "printf 'HOME=x\\n'" "printf '%s' 'GIT_DIR=/tmp'" \
    'grep HOME README.md' 'grep "GIT_DIR=/tmp" README.md' 'cat .git/config' 'ls ~/.gitconfig' \
    'grep url .git/config' 'printf "%s" .git/config'; do
    _ro_guard_expect allow "$OK_DIR" "$read_cmd && git -C $OK_DIR push origin main" || failed=1
  done
  _ro_guard_all deny "$OK_DIR" 'printf -v HOME /tmp; git push origin main' \
    'printf x >> .git/config; git push origin main' 'cat x > ~/.gitconfig; git push origin main' || failed=1
  [ "$failed" = 0 ] || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A push after a change on the line to its remote that the guard does not follow - a remote renamed, a url unset or deleted, a
# config section removed, an include, an edit - is refused naming the change and saying it works as two calls; so is a push
# whose remote the line points away from the read-only repo (the guard also counts the url the checkout has)
test_ro_w_a_push_after_a_remote_change_is_refused_naming_it_and_the_two_calls_that_work() {
  _ro_guard_fixture
  local u=git@github.com:alpha-org/client-infra.git w=git@github.com:alpha-org/widget.git two="un the change and the push as two calls"
  git -C "$OK_DIR" remote add ci "$u"
  git -C "$OK_DIR" remote add pw "$u" && git -C "$OK_DIR" config remote.pw.pushurl "$w"
  local -a cases=(
    "renames a remote (git remote rename)"$'\t'"git -C $OK_DIR remote rename ci x && git -C $OK_DIR push x main"
    "unsets remote.pw.pushurl (git config --unset)"$'\t'"git -C $OK_DIR config --unset remote.pw.pushurl && git -C $OK_DIR push pw main"
    "removes the config section remote.ci"$'\t'"git -C $OK_DIR config --remove-section remote.ci && git -C $OK_DIR push origin main"
    "changes a config include (include.path)"$'\t'"git -C $OK_DIR config include.path /tmp/inc && git -C $OK_DIR push origin main"
    "opens git's config in an editor (git config --edit)"$'\t'"git -C $OK_DIR config --edit && git -C $OK_DIR push origin main"
    "deletes a remote's url (git remote set-url --delete)"$'\t'"git -C $OK_DIR remote set-url --delete ci $u && git -C $OK_DIR push ci main"
    "changes where pushes go, and the guard judges the push by its checkout"$'\t'"git -C $OK_DIR remote set-url ci $w && git -C $OK_DIR push ci main"
    "changes where pushes go, and the guard judges the push by its checkout"$'\t'"git -C $OK_DIR config remote.ci.pushurl $w && git -C $OK_DIR push ci main"
  )
  local k
  for k in "${cases[@]}"; do
    _ro_guard_reason "$OK_DIR" "${k%%$'\t'*}" "${k#*$'\t'}" && _ro_guard_reason "$OK_DIR" "$two" "${k#*$'\t'}" \
      || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}

# A CHANGE ON THE LINE ONLY ADDS TO WHERE A PUSH GOES. The guard cannot tell which checkout a change is to, or whether it runs,
# so it never takes the checkout's read-only url away: a pushurl or insteadOf set in another checkout, behind a short-circuit,
# through a cd or an eval, or a remote.pushDefault elsewhere, leaves a push through the read-only remote refused by name
test_ro_w_a_change_on_the_line_never_takes_a_read_only_remote_away() {
  _ro_guard_fixture
  local u=git@github.com:alpha-org/client-infra.git w=git@github.com:alpha-org/widget.git o="$T/other"
  git init -q "$o" && git -C "$o" remote add ci "$u"
  git -C "$OK_DIR" remote add ci "$u"
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    "git -C $o config remote.ci.pushurl $w; git -C $OK_DIR push ci main" \
    "git -C $o remote set-url --push ci $w; git -C $OK_DIR push ci main" \
    "false && git -C $OK_DIR config remote.ci.pushurl $w; git -C $OK_DIR push ci main" \
    "true || git -C $OK_DIR remote set-url --push ci $w; git -C $OK_DIR push ci main" \
    "git -C $o config url.$w.insteadOf $u; git -C $OK_DIR push ci main" \
    "cd $o && git config remote.ci.pushurl $w && cd $OK_DIR && git push ci main" \
    "eval \"git -C $o config remote.ci.pushurl $w\"; git -C $OK_DIR push ci main" || { rm -rf "$T"; return 1; }
  git -C "$OK_DIR" config remote.pushDefault ci
  _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" \
    "git -C $o config remote.pushDefault origin; git -C $OK_DIR push" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A push refused by name after a change on the line that points pushes away from the read-only repo says whether two calls
# would work. A change to the push's own checkout - a worktree of it shares its config, and --global reaches every checkout -
# says to run the change and the push as two calls; a change only to another checkout says the push reaches the read-only repo
# whatever that change does, and never offers two calls, which would be refused too
test_ro_w_a_push_after_a_change_offers_two_calls_only_when_the_change_is_to_its_own_checkout() {
  _ro_guard_fixture
  local u=git@github.com:alpha-org/client-infra.git w=git@github.com:alpha-org/widget.git o="$T/other" c out
  local two="un the change and the push as two calls" away="in another checkout, not the one this push runs in, so this push reaches client-infra whatever that change does"
  git init -q "$o" && git -C "$o" remote add ci "$u"
  git -C "$OK_DIR" remote add ci "$u"
  git -C "$OK_DIR" -c user.name=x -c user.email=x@y commit -q --allow-empty -m x
  git -C "$OK_DIR" worktree add -q "$T/wt" 2>/dev/null
  _ro_guard_reason "$OK_DIR" "$two" "git -C $OK_DIR config remote.ci.pushurl $w && git -C $OK_DIR push ci main" \
    "git -C $T/wt config remote.ci.pushurl $w; git -C $OK_DIR push ci main" \
    "git -C $o config --global remote.ci.pushurl $w; git -C $OK_DIR push ci main" || { rm -rf "$T"; return 1; }
  for c in "git -C $o config remote.ci.pushurl $w; git -C $OK_DIR push ci main" \
           "eval \"git -C $o remote set-url --push ci $w\"; git -C $OK_DIR push ci main" \
           "git -C $OK_DIR config remote.zz.url $w; git -C $o config remote.ci.pushurl $w; git -C $OK_DIR push ci main"; do
    _ro_guard_reason "$OK_DIR" "client-infra is read_only in workspace.yaml" "$c" && _ro_guard_reason "$OK_DIR" "$away" "$c" \
      || { rm -rf "$T"; return 1; }
    _GUARD_CWD="$OK_DIR"; out="$(guard_classify solo "$c")"
    case "$out" in *"$two"*) printf 'offered two calls for a change to another checkout (%s): %s\n' "$c" "$out"; rm -rf "$T"; return 1 ;; esac
  done
  rm -rf "$T"
}

# A PUSH FROM A CHECKOUT THE LINE MAKES OR MOVES - a worktree added (it shares its repository's config), a copy, a clone - or
# from one that does not exist, has remotes the guard cannot read: refused where the workspace has a read-only repo, saying to
# push from it in its own call. A copy into a checkout that already is one makes none.
test_ro_w_refuses_a_push_from_a_checkout_the_line_makes_and_says_to_push_on_its_own() {
  _ro_guard_fixture
  local w=git@github.com:alpha-org/widget.git c
  git -C "$OK_DIR" remote add ci git@github.com:alpha-org/client-infra.git
  for c in "git -C $OK_DIR worktree add $T/wt && git -C $T/wt push ci main" \
           "cp -r $OK_DIR $T/c2 && git -C $T/c2 push ci main" \
           "mv $OK_DIR $T/m2 && git -C $T/m2 push ci main" \
           "git -C $T/nowhere push ci main" \
           "git clone $w $T/d && git -C $T/d push origin main"; do
    _ro_guard_reason "$OK_DIR" "a checkout the line makes or moves (git worktree add, git clone, cp, mv) or one that does not exist yet" "$c" \
      && _ro_guard_reason "$OK_DIR" "Push from that checkout in a call of its own" "$c" || { rm -rf "$T"; return 1; }
  done
  _ro_guard_refused "$OK_DIR" "git -C $OK_DIR worktree add -b nb $T/wt2 && cd $T/wt2 && git push ci main" || { rm -rf "$T"; return 1; }
  _ro_guard_all allow "$OK_DIR" "cp $OK_DIR/README.md $T/r && git -C $OK_DIR push origin main" \
    "cp $T/x $OK_DIR && git -C $OK_DIR push origin main" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# Fetching through a remote that points at the read-only repo stays open, and so does a push whose url is a writable repo's: a
# remote whose url is the read-only repo's but whose pushurl is writable, the push's own -c pushurl, a remote added on the line
# for another repo, a push beside a remote added for the read-only repo, a name no remote has (git fails it), a push naming none
test_ro_r_allows_a_fetch_through_a_read_only_remote_and_a_push_whose_url_is_writable() {
  _ro_guard_fixture
  local u=git@github.com:alpha-org/client-infra.git w=git@github.com:alpha-org/widget.git
  git -C "$OK_DIR" -c user.name=x -c user.email=x@y commit -q --allow-empty -m x
  git -C "$OK_DIR" remote add ci "$u"
  git -C "$OK_DIR" remote add io zz:client && git -C "$OK_DIR" config "url.$u.insteadOf" zz:client
  git -C "$OK_DIR" remote add pw "$u" && git -C "$OK_DIR" config remote.pw.pushurl "$w"
  _ro_guard_all allow "$OK_DIR" 'git fetch ci' "git -C $OK_DIR fetch io" 'git push origin main' 'git push pw main' \
    'git push nope main' 'git push' "git -C $OK_DIR remote add up git@github.com:alpha-org/gadget.git && git -C $OK_DIR push up main" \
    "git -C $OK_DIR remote add ro $u && git -C $OK_DIR push origin main" "git -C $OK_DIR -c remote.ci.pushurl=$w push ci main" \
    || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
