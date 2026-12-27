# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rt.sh"   # cmd_inbox: what the steward left in the mailbox
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"

# THE PROCESSES OF A QUIET PASS (b281). One WARM pass: a whole tick, `cel steward
# --no-gc`, in one process, so the YAML memo and everything else the steps keep
# in memory is warm as it is in a real tick. The made-up box has QP_WS
# workspaces of two solo products and two repos a product, every repo with two
# open PRs that are approved and green, fifteen agents on the roster, and three
# subscription accounts with a fresh usage reading each (the credential files
# HOME holds are the only accounts the steward can see), and, as the box has them
# (b281), four Claude and four Codex sign-ins in the vault, two Claude seats in each of
# two applied pools, and each product bound to a profile through the gateway. The tick runs twice:
# the first sends every nudge the box is owed, the second is the pass counted.
#
# THE COUNT IS OF PROCESS STARTS, every one: a fork (bash subshells and pipes
# included), a posix_spawn, and each program exec'd. A small LD_PRELOAD shim
# (built here with the image's cc) logs each start to $QP_LOG, and the tick's
# `steward step <name>` lines go to the same log in order, so each start is
# charged to the step whose line follows it. A start that is a fork without an
# exec is a bare fork; forks less execs is that count.
#
# Steps that can signal a process, restart an agent or stop a server are not run
# here: CEL_STEWARD_TEST_SKIP names them (QP_SKIP).
#
# The bound is QP_BOUND: the count this pass made at the head that last set it. The
# made-up box declares merge: self and a changes verdict on each repo's second PR (as
# a box's solo reviews hold), so the solo sweep does its real work: the count rose from
# 3172 to 5440 with that. Before that, qa_record came in (2507 -> 3332), and its
# checked-mark cut brought it to 3172. Held exact: a step that starts one more process
# per PR is 40 more here, and fails. The state check's builtin read (no awk per verdict)
# brought it from 5440 to 5420, and a climb to the workspace with no dirname per level to
# 5406 - and to the same count wherever the checkout is (CI's is deeper than a sandbox's).
# The review memo (b281: review_extra_entries answers a repo's entries from its kept read
# while workspace.yaml reads the same) brought it from 5406 to 5166.
# The forge kept answer (b281: a repo's provider and slug are kept for the tick beside
# forge_repo's JSON, and a forge call reads them there) and the here-string jq answers (b281:
# forge's checks and PR list read theirs from here-strings, so no printf pipe starts per call)
# together brought it from 5166 to 4746, and reading the provider and slug without jq to 4666.
# THE READY PATH DOES ITS WORK (b281): the fake gh answered no check, protection or rule, so no approved PR
# reached land_ci_gate and the solo sweep's ready path stopped at forge_pr_checks. Now a PR's checks read
# as its head and base do (`pr view`), and the base's protection and rules name the one check, ci. The
# bound rose from 4666 to 8746 with that: a fixture gap, not a cut.
# THE SUBSCRIPTIONS STEP DOES ITS WORK (b281): the made-up box had no vault and no pools, so the step read no pool view
# and its gateway checks had nothing to check (139 starts). Now the vault holds six sign-ins as the box's does (four
# Claude and two Codex, three of them switched off), two applied pools of two Claude seats each, and every product is
# bound to a profile through the gateway. The counted tick also gets a stub of its own: the stub answers for 60 s from
# when it starts, and a tick that ran past that could be counted with the provider gone (one traced run counted 10319
# starts where the same fixture counted 11119). The bound rose from
# 8746 to 10735 with that (the subscriptions step: 139 to 1948), a fixture gap, not a cut. The box has four workspaces
# and about three products to our five and ten, so this step is heavier here than on the box.
# THE VAULT LISTINGS ARE READ ONCE PER VAULT (b281): the sign-in listing (_cpa_accounts) and the gateway's account list
# (gateway_accounts_json) read every sign-in file, and a pass asked them six and seven times. Each reading is kept under
# the stamp of the vault (every file's change time, size and inode, the directory's, and the config the pools are read
# from), so an edit, a pool change or a failed read is never answered from the kept one. The bound fell from 10735 to
# 10056 with that (the subscriptions step: 1948 to 1244): a cut, and the uncached readers are the test's reference.
# THE INBOX STEP DOES ITS WORK (b281): the roster's agents had no runtime, so an empty runtime cell collapsed into the
# cwd (hooks.rs read_fields) and the step asked for a hook of a directory: no pane was ever looked up, so herdr's
# process-info was never asked and no process was found. Now each product orchestrator is an omp under its pane's shell
# (pid 4242, the process-info the fake herdr answers), with its inbox hook on the command line, in a fake process root
# the tick reads (CEL_PROC_ROOT). The inbox step's starts rose from 337 to 487, and the orchestrators' from 193 to 209
# (their panes answer process-info now too). The bound rose from 10056 to 10102 with that: a fixture gap, not a cut.
# THE YAML READS ARE TAKEN ACROSS PROCESSES, AND A PANE LOOKUP STARTS NO SUBSHELL FOR THE PROC ROOT (b281): the detached
# quota refresh reads each workspace's YAML in a process with an empty memo, and made 70 of the pass's 77 misses. A memo
# file beside the cache now answers a read in another process for the same text, with builtins; the total fell from 10102
# to 9652 with that, and the proc root read inline in the pane lookup (run.sh) took it to 9632. A cut, not a fixture gap.
# The rebase of this stack onto origin/main took it from 9632 to 9552 (three runs, the same each time): a measured
# count at the rebased head, not a new cut.
# THE REVIEW SWEEP SKIPS A REPO AS IT WAS (b281 part 5a): a repo's stamp (rust steps/review.rs: its workspace files,
# its checkout's origin, its listing, its nudge records, the window, the installed build) holds from the pass that
# sent nothing until the earliest time it read, so the steady state's counted pass asks no bridge question for it.
# The third tick is counted (see the test): the second does the full work its stamps then record. A stamp holds an hour
# at most (review.rs STAMP_MAX_SECS).
# THE SOLO SWEEP'S LOOK (b281 part 5b, lib/steward-legacy.sh _steward_solo_owes): a solo repo's pass is not run when
# nothing in it can send a nudge or write a state record - every approved PR's ready key recorded, every changes
# verdict's key recorded or its idle set-aside inside its day. This same test on origin/main's code (7d009a4ba) and on this
# head: solo_sweep 5796 -> 707 starts (most of the 707 are the look's own bash subshells, about 35 per repo over this
# fixture's 20 repos), review_sweep 754 -> 574, everything else 3002 -> 3001. The bound fell from 9552 to 4282: a cut.
# THE FEATURE TEAMS AND THE RUNS FOLDER (b281, fixture gap, not a cut): workspaces w1 and w2 hold an idle team and a team with a
# stale verdict, and every workspace an empty .cel/runs. The team step went from 26 to 74 starts and the pipeline step from 54 to
# 144 (`cel pipeline tick` per workspace). The bound rose from 4282 to 4420 with that.
# THE SOLO LOOK READS EACH WORKSPACE FILE ONCE, AND A TEAM'S ANSWER IS KEPT (b281 part 6): the look was one question per repo
# to the shell (its extra reviewers: 599 of the step's 706 starts) and one per product (107); it is native now and reads
# workspace.yaml once per workspace (rust steps/solo.rs, steps/wsyaml.rs). The registry is read once per pass, which the
# orchestrators' step gains from too. solo_sweep 706 -> 9, team_sweep 75 -> 23, pipeline_runs 144 -> 35, orchestrators
# 205 -> 153. The bound fell from 4420 to 3481: a cut.
# THE LOOK FOR AN AGENT THAT RUNS TWICE starts no process per agent (b281 part 7): 3481 to 3476. The rest of that part is
# about agents on Rex, and this box has none: a box with four of them went from 4957 to 4607.
# THE REVIEW SWEEP, THE MAIL HOOKS AND THE SIGN-IN CHECKS (b281 part 8): the sweep reads repo settings from the workspace file
# once per pass and cuts the listing in Rust (review_sweep 557 -> 175), the hooks read Rex receipts natively, the providers are
# listed once per pass (quota 203 -> 104) and the pool answer leaves out checks the steward never read. The bound fell from
# 3476 to 2659: a cut. The sign-ins' refresh runs beside the pass, so its starts land in other rows; the total is the same each run.
QP_BOUND=2659
QP_WS="w1 w2 w3 w4 w5"
QP_SKIP="orphans orphan_servers memory mem_restart old_watchers suite_lock build_daemons services servers serve_sweep preview_sweep gateway_catalog tailnet_binds rex_upgrade images update_check ci_runners checkpoint_labels"

# The shim: counts fork and posix_spawn, and logs each exec by its program name.
_qp_shim_src() {
  cat <<'C'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <unistd.h>
static void put(const char *s) {
  const char *f = getenv("QP_LOG");
  if (!f) return;
  int fd = open(f, O_WRONLY | O_APPEND | O_CREAT, 0644);
  if (fd < 0) return;
  (void)!write(fd, s, strlen(s));
  close(fd);
}
static void exec_name(const char *path) {
  const char *b = strrchr(path, '/');
  char buf[512];
  snprintf(buf, sizeof buf, "X %s\n", b ? b + 1 : path);
  put(buf);
}
pid_t fork(void) {
  static pid_t (*real)(void);
  if (!real) real = (pid_t (*)(void))dlsym(RTLD_NEXT, "fork");
  put("F\n");
  return real();
}
int execve(const char *path, char *const argv[], char *const envp[]) {
  static int (*real)(const char *, char *const[], char *const[]);
  if (!real) real = (int (*)(const char *, char *const[], char *const[]))dlsym(RTLD_NEXT, "execve");
  exec_name(path);
  return real(path, argv, envp);
}
int posix_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *fa,
                const posix_spawnattr_t *at, char *const argv[], char *const envp[]) {
  static int (*real)(pid_t *, const char *, const posix_spawn_file_actions_t *,
                     const posix_spawnattr_t *, char *const[], char *const[]);
  if (!real) real = (int (*)(pid_t *, const char *, const posix_spawn_file_actions_t *,
                             const posix_spawnattr_t *, char *const[], char *const[]))dlsym(RTLD_NEXT, "posix_spawn");
  put("F\n");
  exec_name(path);
  return real(pid, path, fa, at, argv, envp);
}
int posix_spawnp(pid_t *pid, const char *file, const posix_spawn_file_actions_t *fa,
                 const posix_spawnattr_t *at, char *const argv[], char *const envp[]) {
  static int (*real)(pid_t *, const char *, const posix_spawn_file_actions_t *,
                     const posix_spawnattr_t *, char *const[], char *const[]);
  if (!real) real = (int (*)(pid_t *, const char *, const posix_spawn_file_actions_t *,
                             const posix_spawnattr_t *, char *const[], char *const[]))dlsym(RTLD_NEXT, "posix_spawnp");
  put("F\n");
  exec_name(file);
  return real(pid, file, fa, at, argv, envp);
}
C
}

# Builds the shim in $T; fails when the image has no C compiler.
_qp_shim() {
  _qp_shim_src > "$T/qp-shim.c"
  cc -shared -fPIC -O1 -o "$T/qp-shim.so" "$T/qp-shim.c" -ldl
}

# One PR as gh lists it: approved at its head, every check green.
_qp_pr() { # <number> <branch> <head>
  jq -nc --argjson n "$1" --arg b "$2" --arg h "$3" '
    {number: $n, state: "OPEN", headRefOid: $h, headRefName: $b, baseRefName: "main",
     author: {login: "me"}, isDraft: false, mergeable: "MERGEABLE", mergeStateStatus: "CLEAN",
     mergedAt: null, closedAt: null, url: "https://github.com/someone/x/pull/\($n)", labels: [],
     createdAt: "2020-01-01T00:00:00Z", reviewDecision: "APPROVED",
     statusCheckRollup: [{__typename: "CheckRun", name: "ci", status: "COMPLETED", conclusion: "SUCCESS",
                          workflowName: "ci", startedAt: "2020-01-01T00:00:00Z", completedAt: "2020-01-01T00:00:00Z", detailsUrl: ""}],
     reviews: [{state: "APPROVED", submittedAt: "2020-01-02T00:00:00Z", commit: {oid: $h}}]}'
}

# THE AGENTS' PANES AND PROCESSES, AS THE BOX HAS THEM (b281). Each product orchestrator's pane shell is pid 4242,
# and its omp runs under that shell in its product directory with its inbox hook on the command line, so the inbox
# step finds each pane's process as the box does. The steward reads them through CEL_PROC_ROOT (set by the tick).
_qp_herdr() {
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "agent list") if [ -f "$SP_ROSTER" ]; then cat "$SP_ROSTER"; else echo '{"result":{"agents":[]}}'; fi ;;
  "workspace list") echo '{"result":{"workspaces":[]}}' ;;
  "pane process-info") printf '{"result":{"process_info":{"pane_id":"%s","shell_pid":4242,"foreground_process_group_id":4242,"foreground_processes":[{"pid":4242,"name":"zsh"}]}}}\n' "$4" ;;
  *) echo '{}' ;;
esac
SH
  chmod +x "$T/bin/herdr"
}

# One process of the fake /proc: <proc root> <pid> <ppid> <argv0> [<argument>...], the files the steward reads.
_qp_proc() {
  local d="$1/$2" zeros
  mkdir -p "$d/task/$2"
  zeros="$(printf '0 %.0s' $(seq 1 17))"
  printf '%s (x) S %s %s1000 0\n' "$2" "$3" "$zeros" > "$d/stat"
  printf 'Name:\tx\nPPid:\t%s\n' "$3" > "$d/status"
  printf '%s\0' "$4" "${@:5}" > "$d/cmdline"
  : > "$d/task/$2/children"
}

# One feature team in <wsdir>: <feature> <product> <verdict head> <candidate head>, the files the team sweep reads.
_qp_team() {
  local d="$1/.cel/teams/$2" p="$3" vh="$4" ch="$5"
  mkdir -p "$d"
  printf '{"feature":"%s","product":"%s","lead":"%s-orch","members":[{"alias":"%s-builder","role":"builder","state":"confirmed","created":"2020-01-01T00:00:00Z"}]}\n' \
    "$2" "$p" "$p" "$2" > "$d/team.json"
  printf '{"type":"candidate.updated","ts":"2020-01-01T00:00:00Z","data":{"repo":"%s-a","head":"%s"}}\n' "$p" "$ch" > "$d/events.jsonl"
  printf '[{"repo":"%s-a","head":"%s","role":"reviewer","focus":"fixture","verdict":"approved","at":"2020-01-02T00:00:00Z"}]\n' \
    "$p" "$vh" > "$d/verdicts.json"
}

_qp_procs() {
  local pr="$T/proc" i=0 w p hook="$CEL_ROOT/tools/hooks/inbox.omp.ts"
  rm -rf "$pr"; mkdir -p "$pr"; printf '100000.50 1.00\n' > "$pr/uptime"
  _qp_proc "$pr" 4242 1 zsh
  for w in $QP_WS; do
    for p in p1 p2; do
      i=$((i + 1))
      _qp_proc "$pr" "$((5000 + i))" 4242 omp "--extension=$hook"
      ln -s "$SP_FX/$w/products/$w-$p" "$pr/$((5000 + i))/cwd"
    done
  done
}

# The made-up box.
_qp_box() {
  sp_setup || return 1
  export CEL_AFK_STATE="$SP_FX/afk" CEL_ORCH_SESSIONS="$SP_FX/orch-sessions.json"
  export QP_LOG="$T/starts.log"
  # the orphan lister reads the real /proc; it lists nothing here
  printf 'orphans_list() { :; }\n' >> "$SP_STUBS"
  mkdir -p "$SP_FX/steward" "$SP_FX/gh"
  # THE PROVIDERS ANSWER FROM A LOOPBACK STUB with recorded usage (tests/lib/
  # quota-stub.sh): three accounts, one credential file each. A usage read is
  # made on every pass as on the real box: the subscription cache is stale at
  # once (CEL_SUB_TTL=0, the box's five-minute pass is older than its 60 s
  # TTL), and the quota reading is due at once (CEL_QUOTA_REFRESH_SECS=1).
  source "$CEL_ROOT/tests/lib/quota-stub.sh"
  mkdir -p "$HOME/.pi/agent" "$HOME/.claude" "$HOME/.codex"
  jq -nc --arg t "$PI_TOKEN" '{anthropic: {access: $t, refresh: "r"}}' > "$HOME/.pi/agent/auth.json"
  jq -nc --arg t "$CC_TOKEN" '{claudeAiOauth: {accessToken: $t, scopes: ["user:inference"]}}' > "$HOME/.claude/.credentials.json"
  jq -nc --arg t "$CX_TOKEN" --arg a "$CX_ACCOUNT" '{auth_mode: "chatgpt", tokens: {access_token: $t, account_id: $a}}' > "$HOME/.codex/auth.json"
  _quota_stub_server "$(_claude_body 16)" "$(_codex_body 9 62)" "$(_claude_body 30 45)"
  export CEL_SUB_TTL=0 CEL_QUOTA_REFRESH_SECS=1
  # THE QA RECORDING'S GATE (600 s on the box) is open for the counted pass: the box runs this step in
  # each pass that is due, so the pass counted is one that runs it.
  export CEL_STEWARD_QA_RECORD_SECS=0
  # THE OPEN PRS OF EVERY AUTHOR: qa_record lists a repo's open PRs with no --author, which the shared stub
  # answers with none; here it answers with the repo's file. Every other call goes to the shared stub.
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
author=0 repo="" prev=""
for a in "$@"; do
  [ "$prev" = --repo ] && repo="$a"
  [ "$a" = --author ] && author=1
  prev="$a"
done
if [ "$1 $2" = "pr list" ] && [ "$author" = 0 ]; then
  printf '%s\n' "pr list" >> "$SP_FX/gh.log"
  f="$SP_FX/gh/${repo%%/*}__${repo#*/}.json"
  if [ -f "$f" ]; then cat "$f"; else echo '[]'; fi
  exit 0
fi
if [ "$1 $2" = "pr view" ]; then
  # the PR as gh shows it, by number (forge_pr_checks reads its head, base and checks)
  n="$3" repo=""; shift 3
  while [ $# -gt 0 ]; do [ "$1" = --repo ] && repo="$2"; shift; done
  printf '%s\n' "pr view" >> "$SP_FX/gh.log"
  jq -c --argjson n "$n" '.[] | select(.number == $n)' "$SP_FX/gh/${repo%%/*}__${repo#*/}.json"
  exit 0
fi
if [ "$1" = api ]; then
  # the base's classic protection and its rules: the one required check, named ci, and no rule beside it
  case "$2" in
    repos/*/branches/*/protection) printf '%s\n' "api protection" >> "$SP_FX/gh.log"
      printf '%s\n' '{"required_status_checks":{"contexts":["ci"]}}'; exit 0 ;;
    repos/*/rules/branches/*) printf '%s\n' "api rules" >> "$SP_FX/gh.log"
      printf '%s\n' '[[]]'; exit 0 ;;
  esac
fi
exec "${0%/*}/../gh-fixture" "$@"
SH
  chmod +x "$T/bin/gh"
  # THE VAULT AND THE POOLS, AS THE BOX HAS THEM (b281): four Claude and four Codex sign-ins in the gateway's
  # auth dir, and two pools, work and personal, of two Claude seats each, applied (pools-applied.json). Every
  # workspace bills the pool its map names, so the steward's subscriptions step reads the pool view. Account
  # ids are as lib/gateway.sh names them: six hex of the sha256 of the account uuid. Made-up names only.
  export CEL_GATEWAY_STATE="$SP_FX/gateway"
  mkdir -p "$CEL_GATEWAY_STATE/auth"; chmod 700 "$CEL_GATEWAY_STATE/auth"
  # Claude 1 and 2 are usable and 3 and 4 are switched off; Codex 1 is usable and 2 is switched off: the box's own
  # split of its six sign-ins (disabled: true on three of them).
  local s u d
  for s in 1 2 3 4; do
    u="uuid-fixture-claude-$s"; d=false; [ "$s" -lt 3 ] || d=true
    jq -nc --arg u "$u" --arg e "seat$s@example.invalid" --arg t "fixture-vault-claude-$s" --argjson d "$d" \
      '{type: "claude", access_token: $t, refresh_token: "fixture-refresh", account_uuid: $u, email: $e, disabled: $d,
        expired: "2099-01-01T00:00:00Z", account: {uuid: $u, email_address: $e}}' \
      > "$CEL_GATEWAY_STATE/auth/claude-aa0000$s-seat$s@example.invalid.json"
  done
  for s in 1 2; do
    u="uuid-fixture-codex-$s"; d=false; [ "$s" != 2 ] || d=true
    jq -nc --arg u "$u" --arg e "codex$s@example.invalid" --arg t "fixture-vault-codex-$s" --argjson d "$d" \
      '{type: "codex", access_token: $t, refresh_token: "fixture-refresh", account_id: $u, email: $e, disabled: $d,
        expired: "2099-01-01T00:00:00Z", tokens: {account_id: $u, email: $e}}' \
      > "$CEL_GATEWAY_STATE/auth/codex-bb0000$s-codex$s@example.invalid-plus.json"
  done
  chmod 600 "$CEL_GATEWAY_STATE"/auth/*.json
  printf '{"applied": true}\n' > "$CEL_GATEWAY_STATE/pools-applied.json"
  local w p r n=0 roster="" pref i verd=""
  printf 'workspaces:\n' > "$CEL_REGISTRY"
  for w in $QP_WS; do
    mkdir -p "$SP_FX/$w"
    verd=""
    printf '  %s: {path: "%s/%s"}\n' "$w" "$SP_FX" "$w" >> "$CEL_REGISTRY"
    {
      printf 'name: %s\npolicy: {merge: self}\nproducts:\n' "$w"
      for p in p1 p2; do
        printf '  - {name: %s-%s, repos: [%s-%s-a, %s-%s-b], orchestrator: auto, mode: solo}\n' "$w" "$p" "$w" "$p" "$w" "$p"
      done
      printf 'repos:\n'
      for p in p1 p2; do
        for r in a b; do
          printf '  - {name: %s-%s-%s, url: "git@github.com:someone/%s-%s-%s.git", prefix: Q%s%s%s}\n' \
            "$w" "$p" "$r" "$w" "$p" "$r" "${w#w}" "${p#p}" "$r"
        done
      done
      printf 'worker_profiles:\n  gw-opus: { runtime: claude, model: claude-opus-5-5, via: gateway }\n  gw-sonnet: { runtime: claude, model: claude-sonnet-5-5, via: gateway }\nrole_profiles:\n  orchestrator: gw-opus\n  solo: gw-sonnet\n'
    } > "$SP_FX/$w/workspace.yaml"
    for p in p1 p2; do
      pref="$w-$p"
      mkdir -p "$SP_FX/$w/products/$pref"
      roster="$roster${roster:+,}{\"name\":\"$pref-orch\",\"agent\":\"omp\",\"agent_status\":\"idle\",\"pane_id\":\"$w:$p\",\"cwd\":\"$SP_FX/$w/products/$pref\"}"
      for r in a b; do
        mkdir -p "$SP_FX/$w/repos/$pref-$r"
        n=$((n + 1))
        {
          printf '['
          _qp_pr $((n * 10 + 1)) "b$n-1" "$(printf '%040d' "$((n * 10 + 1))")"
          printf ','
          _qp_pr $((n * 10 + 2)) "b$n-2" "$(printf '%040d' "$((n * 10 + 2))")"
          printf ']'
        } > "$SP_FX/gh/someone__$pref-$r.json"
        # steady state: each PR changes no UI and is checked at its head (qa_record marks that once, and
        # reads the mark each pass)
        mkdir -p "$SP_FX/$w/.cel/qa-record"
        for i in 1 2; do
          printf '%040d\n' "$((n * 10 + i))" > "$SP_FX/$w/.cel/qa-record/$pref-$r-pr-$((n * 10 + i)).checked"
        done
        # a changes verdict on each repo's second PR, at its head: the solo sweep nudges it once, then only checks it
        verd="$verd${verd:+,}\"$pref-$r#$((n * 10 + 2))\":{\"verdict\":\"changes\",\"head\":\"$(printf '%040d' "$((n * 10 + 2))")\",\"by\":\"fixture-reviewer\",\"note\":\"fixture\"}"
      done
    done
    printf '{%s}\n' "$verd" > "$SP_FX/$w/.cel/solo-reviews.json"
    # THE FEATURE TEAMS AND THE RUNS DIRECTORY (b281 fixture gap): workspaces w1 and w2 hold two teams, one idle (its
    # verdict at its candidate's head) and one with a stale verdict (at an older head: the sweep nudges its lead once).
    # The empty .cel/runs makes the pipeline step ask `cel pipeline tick` of the workspace, as a box with runs does.
    mkdir -p "$SP_FX/$w/.cel/runs"
    case "$w" in w1|w2) _qp_team "$SP_FX/$w" idle-team "$w-p1" "$(printf '%040d' 7001)" "$(printf '%040d' 7001)"
                        _qp_team "$SP_FX/$w" stale-team "$w-p2" "$(printf '%040d' 7002)" "$(printf '%040d' 7003)" ;; esac
  done
  # THE POOLS' CONFIG: work and personal, each with two of the Claude seats above; each workspace maps to one of them.
  local a1 a2 a3 a4 pool
  a1="$(printf '%s' "uuid-fixture-claude-1" | sha256sum | cut -c1-6)"
  a2="$(printf '%s' "uuid-fixture-claude-2" | sha256sum | cut -c1-6)"
  a3="$(printf '%s' "uuid-fixture-claude-3" | sha256sum | cut -c1-6)"
  a4="$(printf '%s' "uuid-fixture-claude-4" | sha256sum | cut -c1-6)"
  {
    printf 'gateway:\n  pools:\n    work: { accounts: ["%s", "%s"] }\n    personal: { accounts: ["%s", "%s"] }\n' "$a1" "$a3" "$a2" "$a4"
    printf '  default_pool: work\n  workspace_pools:\n'
    for w in $QP_WS; do
      pool=work; [ $(( ${w#w} % 2 )) -eq 0 ] && pool=personal
      printf '    %s: %s\n' "$w" "$pool"
    done
  } > "$CEL_CONFIG_FILE"
  # fifteen agents: the ten product orchestrators above and five more, as a box
  # keeps (a core, and lanes the steward only counts)
  for i in 1 2 3 4 5; do
    roster="$roster,{\"name\":\"lane-$i\",\"agent\":\"omp\",\"agent_status\":\"idle\",\"pane_id\":\"x:$i\",\"cwd\":\"$SP_FX/w1/products/w1-p1\"}"
  done
  printf '{"result":{"agents":[%s]}}' "$roster" > "$T/roster.json"
  _qp_herdr
  _qp_procs
  : > "$QP_LOG"
}

# One whole tick, with the steps in QP_SKIP not run. The shim and the tick's
# `steward step <name>` lines write to $QP_LOG in order.
_qp_tick() {
  env LD_PRELOAD="$T/qp-shim.so" QP_LOG="$QP_LOG" CEL_STEWARD_TEST_SKIP="$QP_SKIP" CEL_PROC_ROOT="$T/proc" \
    CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --no-gc 2>&1 |
    while IFS= read -r line; do
      case "$line" in "steward step "*)
        printf '@%s\n' "$(printf '%s' "$line" | awk '{ print $3 }')" >> "$QP_LOG" ;;
      esac
    done
  _qp_settle
}

# THE STEWARD'S QUOTA STEP STARTS ITS USAGE REFRESH DETACHED (lib/quota.sh
# quota_refresh_behind): it can outlive the tick, log its starts after the
# tick's last step line and write into the fixture while it is torn down. A
# tick is settled once no such refresh is left, so every start is counted and
# nothing is written during the teardown. Bounded: 60 seconds.
_qp_settle() {
  local i
  for i in $(seq 1 600); do
    pgrep -f 'cel quota --refresh-if-due' >/dev/null || return 0
    sleep 0.1
  done
}

# Per step: forks (starts that were forks), execs (programs), bare forks (forks
# less execs, floored at 0), and the programs most started, into
# $T/per-step.txt and $T/names.txt. QP_PASS is the pass's total forks.
_qp_tally() {
  : > "$T/names.txt"
  awk -v OUT="$T/per-step.txt" -v NAMES="$T/names.txt" '
    function flush(s,    k) {
      if (s == "") return
      printf "%s forks %d execs %d bare %d\n", s, f, e, (f > e ? f - e : 0) >> OUT
      for (k in p) printf "%s %d %s\n", s, p[k], k >> NAMES
      delete p; f = 0; e = 0
    }
    /^@/ { flush(substr($0, 2)); next }
    /^F$/ { f++; next }
    /^X / { e++; p[$2]++; next }
    END { flush("tail") }' "$QP_LOG"
  QP_PASS="$(awk '$2 == "forks" { t += $3 } END { print t + 0 }' "$T/per-step.txt")"
}

test_quiet_pass_on_a_made_up_box_starts_no_more_than_its_bound() {
  _qp_box || return 1
  _qp_shim || { echo "the image has no C compiler for the start counter" >&2; return 1; }
  # THE COUNTED PASS IS THE THIRD (b281 part 5a): the first sends every nudge the box is owed, and the second
  # does the full work its own repos' stamps then record (a stamp is kept only by a pass that sent nothing).
  # The third is the steady state a box's passes are in.
  _qp_tick
  _qp_tick
  : > "$QP_LOG"
  # THE STUB'S LIFE (b281): the stub answers for 60 s from when it starts (tests/lib/quota-stub.sh), so a counted
  # pass that began after the first tick took longer than that was read with the provider gone. The counted tick
  # gets a stub of its own, started here, so every read it makes is answered.
  _quota_stub_stop
  _quota_stub_server "$(_claude_body 16)" "$(_codex_body 9 62)" "$(_claude_body 30 45)" || return 1
  _qp_tick
  _qp_tally
  # note: lines show on a pass too (tests/run.sh), so the count is read from any run
  echo "note: warm pass, by step (forks = process starts; bare = forks that did not exec):" >&2
  sed 's/^/note: /' "$T/per-step.txt" >&2
  echo "note: programs started, whole pass: $(awk '{ n[$3] += $2 } END { for (k in n) print k, n[k] }' "$T/names.txt" | sort | paste -sd, -)" >&2
  sort -k1,1 -k2,2rn "$T/names.txt" | awk '{ c[$1]++; if (c[$1] <= 5) print "note: " $0 }' >&2
  echo "note: warm pass total: $QP_PASS process starts (bound $QP_BOUND)" >&2
  # the ready path's forge reads over both ticks: a PR's checks, and the base's protection and rules
  echo "note: forge reads over both ticks: $(grep -c '^pr view$' "$SP_FX/gh.log") pr view, $(grep -c '^api protection$' "$SP_FX/gh.log") protection, $(grep -c '^api rules$' "$SP_FX/gh.log") rules" >&2
  sp_teardown
  [ "$QP_PASS" -le "$QP_BOUND" ]
}

# THE MEMO AND THE READER, ONE TABLE (b281): review_extra_entries answers from its memo while workspace.yaml
# reads the same, and the uncached reader answers the same file. Each step runs both on the file as it reads
# then, and the status and the output must agree. A failed read is said and never kept (step 2).
_b281_memo_pair() { # <wsdir> <step> <status>: the uncached reader's answer and the memo's: that status, and the same words
  local a="$T/memo-reader.$2" b="$T/memo-memo.$2" ra rb
  _review_extra_entries_read "$1" r1 > "$a" 2>&1; ra=$?
  review_extra_entries "$1" r1 > "$b" 2>&1; rb=$?
  [ "$ra $rb" = "$3 $3" ] && cmp -s "$a" "$b" || { echo "review memo step $2: reader $ra $(cat "$a"), memo $rb $(cat "$b")" >&2; return 1; }
}
test_b281_review_entries_memo_answers_what_the_reader_answers() {
  # shellcheck source=lib/workspace.sh
  . "$CEL_ROOT/lib/workspace.sh"
  # shellcheck source=lib/review-policy.sh
  . "$CEL_ROOT/lib/review-policy.sh"
  sp_setup || return 1
  local d="$T/memo-ws" ok=1 valid changed bad none
  mkdir -p "$d"
  valid='name: w
review:
  extra:
    - kind: review
      focus: security
      paths: ["src/**"]
repos:
  - name: r1'
  changed="${valid/src\/\*\*/docs/**}"
  bad='name: w
review:
  bogus: 1
repos:
  - name: r1'
  none='name: w
repos:
  - name: r1'
  # 1: a policy read, read again (kept), then changed on disk
  printf '%s\n' "$valid" > "$d/workspace.yaml"; _b281_memo_pair "$d" 1a 0 || ok=0
  grep -q '"focus":"security"' "$T/memo-memo.1a" || { echo "the policy was not read: $(cat "$T/memo-memo.1a")" >&2; ok=0; }
  _b281_memo_pair "$d" 1b 0 || ok=0
  printf '%s\n' "$changed" > "$d/workspace.yaml"; _b281_memo_pair "$d" 1c 0 || ok=0
  # 2: a malformed policy is said and not kept; a fixed one is read at once
  printf '%s\n' "$bad" > "$d/workspace.yaml"; _b281_memo_pair "$d" 2a 1 || ok=0
  _b281_memo_pair "$d" 2b 1 || ok=0
  printf '%s\n' "$valid" > "$d/workspace.yaml"; _b281_memo_pair "$d" 2c 0 || ok=0
  # 3: no review policy at all answers []
  printf '%s\n' "$none" > "$d/workspace.yaml"; _b281_memo_pair "$d" 3a 0 || ok=0
  # 4: a kept answer, and the file goes: it is said as the reader says it, and the shell (the steward's is set -u) lives; an
  # empty file is an answer, and its going too
  printf '%s\n' "$valid" > "$d/workspace.yaml"; _b281_memo_pair "$d" 4a 0 || ok=0
  rm "$d/workspace.yaml"; (set -u; _b281_memo_pair "$d" 4b 1) || { echo "step 4b failed" >&2; ok=0; }
  : > "$d/workspace.yaml"; _b281_memo_pair "$d" 4c 0 || ok=0
  rm "$d/workspace.yaml"; (set -u; _b281_memo_pair "$d" 4d 1) || { echo "step 4d failed" >&2; ok=0; }
  # 5: the file changes while it is read, and back again: the answer of the text between is not kept as this one's
  printf '%s\n' "$valid" > "$d/workspace.yaml"
  eval "$(declare -f _review_extra_entries_read | sed '1s/.*/_b281_reader ()/')"
  _review_extra_entries_read() { printf '%s\n' "$changed" > "$d/workspace.yaml"; _b281_reader "$@"; }
  review_extra_entries "$d" r1 > /dev/null || ok=0
  _review_extra_entries_read() { _b281_reader "$@"; }
  printf '%s\n' "$valid" > "$d/workspace.yaml"; _b281_memo_pair "$d" 5a 0 || ok=0
  sp_teardown
  [ "$ok" = 1 ]
}

# THE KEPT FORGE ANSWER AND forge_repo, SIDE BY SIDE (b281). Each step starts a tick, keeps the answer, and holds it, its
# provider and its slug to what forge_repo itself says of the file (kept); an answer that failed is not kept (failed).
# That a tick keeps its one answer through an edit is solo.test.sh's.
_b281_forge_step() { # <wsdir> <repo> <repodir> <step> <kept|failed>
  local fresh parts rc=0 held=no _SOLO_OWNED_REUSE=1
  fresh="$(_SOLO_OWNED_REUSE=0 forge_repo "$1" "$2" "$3" 2>/dev/null)" || rc=$?
  parts="$(jq -r '.provider + "\t" + .owner + "/" + .repo' <<<"$fresh" 2>/dev/null)"
  solo_owned_prs_reset
  forge_repo_keep "$1" "$2" "$3" 2>/dev/null || true
  _forge_repo_held "$1" "$2" "$3" && held=yes
  case "$5" in
    kept) [ "$rc" = 0 ] && [ "$held" = yes ] && [ "$_FORGE_HELD_DESC" = "$fresh" ] && [ "$_FORGE_HELD_PARTS" = "$parts" ] \
      && _SOLO_OWNED_REUSE=0 && ! _forge_repo_held "$1" "$2" "$3" ;;
    failed) [ "$rc" != 0 ] && [ "$held" = no ] ;;
  esac || { echo "forge step $4 ($5): rc=$rc held=$held fresh=$fresh kept=${_FORGE_HELD_DESC:-} ${_FORGE_HELD_PARTS:-}" >&2; return 1; }
}
test_b281_kept_forge_answer_matches_forge_repo() {
  # shellcheck source=lib/workspace.sh
  . "$CEL_ROOT/lib/workspace.sh"
  # shellcheck source=lib/forge.sh
  . "$CEL_ROOT/lib/forge.sh"
  # shellcheck source=lib/solo.sh
  . "$CEL_ROOT/lib/solo.sh"
  sp_setup || return 1
  local d="$T/fwork" r="$T/fwork/origin-repo" ok=1 yaml yaml2 bogus undeclared
  mkdir -p "$d" "$r"
  git -C "$r" init -q && git -C "$r" remote add origin git@github.com:someone/origin-repo.git
  yaml='name: w
repos:
  - name: r1
    url: "git@github.com:someone/one.git"'
  yaml2="${yaml/someone\/one.git/someone\/two.git}"
  bogus='name: w
repos:
  - name: r1
    url: "git@github.com:someone/one.git"
    forge: bogus'
  undeclared='name: w
repos:
  - name: r1'
  printf '%s\n' "$yaml" > "$d/workspace.yaml"; _b281_forge_step "$d" r1 "$d/repos/r1" a kept || ok=0
  _b281_forge_step "$d" r1 "$d/repos/r1" b kept || ok=0
  printf '%s\n' "$yaml2" > "$d/workspace.yaml"; _b281_forge_step "$d" r1 "$d/repos/r1" c kept || ok=0
  printf '%s\n' "$bogus" > "$d/workspace.yaml"; _b281_forge_step "$d" r1 "$d/repos/r1" d failed || ok=0
  printf '%s\n' "$undeclared" > "$d/workspace.yaml"; _b281_forge_step "$d" r1 "$r" e kept || ok=0
  # an answer whose provider and slug cannot be read out is not kept: the tick asks again
  solo_owned_prs_reset
  (forge_repo() { printf '{"provider":"github"}\n'; }
   _SOLO_OWNED_REUSE=1; ! forge_repo_keep "$d" r1 "$r" && ! _forge_repo_held "$d" r1 "$r") || { echo "half an answer was kept" >&2; ok=0; }
  sp_teardown
  [ "$ok" = 1 ]
}

# THE VAULT MEMOS AND THEIR READERS, SIDE BY SIDE (b281). Each step compares a memo with its uncached reader on the same
# vault, status and output, in order: a first read, a repeat (a memo hit), a sign-in edited in place (same size and inode,
# so only its change time says so), a changed pool, and a failed read after an edit, which the memo must not keep: the
# reader answers again after it.
_b281_vault_step() { # <step> <memo fn> <reader fn>: the same status and output as the reader, now
  local a="$T/vault-reader.$1" b="$T/vault-memo.$1" ra rb
  "$3" > "$a" 2>/dev/null; ra=$?
  "$2" > "$b" 2>/dev/null; rb=$?
  [ "$ra" = "$rb" ] && cmp -s "$a" "$b" || { echo "vault step $1: status $ra vs $rb, output differs: $(cmp "$a" "$b" 2>&1)" >&2; return 1; }
}
test_b281_vault_memos_answer_what_their_readers_answer() {
  sp_setup || return 1
  # the libraries are a copy of this checkout's lib, so a library step touches the copy and never the checkout
  cp -r "$CEL_ROOT/lib" "$T/lib" || { sp_teardown; return 1; }
  # shellcheck source=/dev/null
  . "$T/lib/gateway.sh"
  # shellcheck source=/dev/null
  . "$T/lib/quota.sh"
  local ok=1 sign body tgt
  export CEL_GATEWAY_STATE="$T/gw" CEL_CPA_AUTH_DIR="$T/gw/auth" CEL_CONFIG_FILE="$T/config.yaml"
  sign="$T/gw/auth/claude-aa000001-seat1@example.invalid.json"
  mkdir -p "$T/gw/auth"
  jq -nc '{type: "claude", access_token: "fixture", account_uuid: "uuid-a", email: "seat1@example.invalid", disabled: false, expired: "2099-01-01T00:00:00Z", account: {uuid: "uuid-a", email_address: "seat1@example.invalid"}}' > "$sign"
  printf 'gateway:\n  pools:\n    work: { accounts: ["%s"] }\n' "$(printf '%s' uuid-a | sha256sum | cut -c1-6)" > "$CEL_CONFIG_FILE"
  _b281_vault_step 1a _gateway_accounts_memo _gateway_accounts_read || ok=0
  _b281_vault_step 1b _gateway_accounts_memo _gateway_accounts_read || ok=0
  _b281_vault_step 1c _cpa_accounts _cpa_accounts_read || ok=0
  _b281_vault_step 1d _cpa_accounts _cpa_accounts_read || ok=0
  # 2: a sign-in edited in place: same size, same inode, a new change time
  sleep 0.05
  body="$(cat "$sign")"; printf '%s' "${body//seat1@/seat2@}" > "$sign"
  _b281_vault_step 2a _gateway_accounts_memo _gateway_accounts_read || ok=0
  _b281_vault_step 2b _cpa_accounts _cpa_accounts_read || ok=0
  # 3: the pools' config changed (its change time moves too)
  sleep 0.05
  printf 'gateway:\n  pools:\n    personal: { accounts: ["%s"] }\n' "$(printf '%s' uuid-a | sha256sum | cut -c1-6)" > "$CEL_CONFIG_FILE"
  _b281_vault_step 3a _gateway_accounts_memo _gateway_accounts_read || ok=0
  # 4: edited again, then the reader fails: the memo answers the failure and keeps nothing
  sleep 0.05
  body="$(cat "$sign")"; printf '%s' "${body//seat2@/seat3@}" > "$sign"
  ( _gateway_accounts_read() { return 1; }; _gateway_accounts_memo >/dev/null 2>&1 ) \
    && { echo "vault step 4a: the memo answered a failed read, and it had kept an answer" >&2; ok=0; }
  _b281_vault_step 4a _gateway_accounts_memo _gateway_accounts_read || ok=0
  # a look cut short: jq dies on the sign-in files once, or the pools cannot be read once. What it gave is not kept.
  sleep 0.05
  body="$(cat "$sign")"; printf '%s' "${body//seat3@/seat4@}" > "$sign"
  ( jq() { case "${!#}" in "$T"/gw/auth/*) return 137 ;; esac; command jq "$@"; }; _gateway_accounts_memo; _cpa_accounts ) >/dev/null 2>&1
  _b281_vault_step 4b _gateway_accounts_memo _gateway_accounts_read || ok=0
  _b281_vault_step 4c _cpa_accounts _cpa_accounts_read || ok=0
  sleep 0.05
  body="$(cat "$sign")"; printf '%s' "${body//seat4@/seat5@}" > "$sign"
  ( cel_config_get_json() { return 1; }; _gateway_accounts_memo ) >/dev/null 2>&1
  _b281_vault_step 4d _gateway_accounts_memo _gateway_accounts_read || ok=0
  # a file that is no JSON is an answer, and kept: the same again without reading it
  printf 'not json' > "$T/gw/auth/claude-aa000007-seat7@example.invalid.json"
  _b281_vault_step 4e _cpa_accounts _cpa_accounts_read || ok=0
  [ "$( _cpa_accounts_read() { echo "read again"; }; _cpa_accounts )" != "read again" ] || { echo "vault step 4f: a listing with a broken file is not kept" >&2; ok=0; }
  rm -f "$T/gw/auth/claude-aa000007-seat7@example.invalid.json"
  # a cache that is no folder: the same answer, and not a word
  [ -z "$( ( export CEL_CACHE="$CEL_CONFIG_FILE"; _cpa_accounts; _gateway_accounts_memo ) 2>&1 >/dev/null )" ] || { echo "vault step 4g: a cache that cannot be written is spoken of" >&2; ok=0; }
  # 5: a sign-in that is a link: the edit is made behind the link, to its target (only its own change time says so)
  mkdir -p "$T/elsewhere"
  tgt="$T/elsewhere/claude-aa000009-seat9@example.invalid.json"
  jq -nc '{type: "claude", access_token: "fixture", account_uuid: "uuid-9", email: "seat9@example.invalid", disabled: true, expired: "2099-01-01T00:00:00Z", account: {uuid: "uuid-9", email_address: "seat9@example.invalid"}}' > "$tgt"
  ln -s "$tgt" "$T/gw/auth/claude-aa000009-seat9@example.invalid.json"
  _b281_vault_step 5a _gateway_accounts_memo _gateway_accounts_read || ok=0
  sleep 0.05
  body="$(cat "$tgt")"; printf '%s' "${body//true/false}" > "$tgt"
  _b281_vault_step 5b _gateway_accounts_memo _gateway_accounts_read || ok=0
  # 6: a config that is a link: the pools are changed in its target, behind the link
  printf 'gateway:\n  pools:\n    work: { accounts: ["%s"] }\n' "$(printf '%s' uuid-a | sha256sum | cut -c1-6)" > "$T/elsewhere/config.yaml"
  ln -sf "$T/elsewhere/config.yaml" "$T/config-link.yaml"
  export CEL_CONFIG_FILE="$T/config-link.yaml"
  _b281_vault_step 6a _gateway_accounts_memo _gateway_accounts_read || ok=0
  sleep 0.05
  printf 'gateway:\n  pools:\n    personal: { accounts: ["%s"] }\n' "$(printf '%s' uuid-a | sha256sum | cut -c1-6)" > "$T/elsewhere/config.yaml"
  _b281_vault_step 6b _gateway_accounts_memo _gateway_accounts_read || ok=0
  # 7: a sign-in file added; 8: one removed
  jq -nc '{type: "claude", access_token: "fixture", account_uuid: "uuid-8", email: "seat8@example.invalid", disabled: false, expired: "2099-01-01T00:00:00Z", account: {uuid: "uuid-8", email_address: "seat8@example.invalid"}}' \
    > "$T/gw/auth/claude-aa000008-seat8@example.invalid.json"
  _b281_vault_step 7a _gateway_accounts_memo _gateway_accounts_read || ok=0
  rm -f "$T/gw/auth/claude-aa000008-seat8@example.invalid.json"
  _b281_vault_step 8a _gateway_accounts_memo _gateway_accounts_read || ok=0
  # 9: a library file touched (the copy): the reader it defines is the one the memo must answer with
  libtouch="_gateway_accounts_read() { printf '%s' '[{\"lib\":\"touched\"}]'; }"
  printf '%s\n' "$libtouch" >> "$T/lib/gateway.sh"
  # in a subshell: the override it defines must not outlive this step (gateway.sh is source-guarded)
  ( eval "$libtouch"; _b281_vault_step 9a _gateway_accounts_memo _gateway_accounts_read ) || ok=0
  sp_teardown
  [ "$ok" = 1 ]
}
