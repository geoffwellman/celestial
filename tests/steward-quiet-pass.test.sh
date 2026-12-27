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
# HOME holds are the only accounts the steward can see). The tick runs twice:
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
# together brought it from 5166 to 4746, and reading the provider and slug without jq to 4706.
QP_BOUND=4706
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
     statusCheckRollup: [{conclusion: "SUCCESS"}],
     reviews: [{state: "APPROVED", submittedAt: "2020-01-02T00:00:00Z", commit: {oid: $h}}]}'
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
exec "${0%/*}/../gh-fixture" "$@"
SH
  chmod +x "$T/bin/gh"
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
    } > "$SP_FX/$w/workspace.yaml"
    for p in p1 p2; do
      pref="$w-$p"
      mkdir -p "$SP_FX/$w/products/$pref"
      roster="$roster${roster:+,}{\"name\":\"$pref-orch\",\"agent_status\":\"idle\",\"pane_id\":\"$w:$p\",\"cwd\":\"$SP_FX/$w/products/$pref\"}"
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
  done
  # fifteen agents: the ten product orchestrators above and five more, as a box
  # keeps (a core, and lanes the steward only counts)
  for i in 1 2 3 4 5; do
    roster="$roster,{\"name\":\"lane-$i\",\"agent_status\":\"idle\",\"pane_id\":\"x:$i\",\"cwd\":\"$SP_FX/w1/products/w1-p1\"}"
  done
  printf '{"result":{"agents":[%s]}}' "$roster" > "$T/roster.json"
  : > "$QP_LOG"
}

# One whole tick, with the steps in QP_SKIP not run. The shim and the tick's
# `steward step <name>` lines write to $QP_LOG in order.
_qp_tick() {
  env LD_PRELOAD="$T/qp-shim.so" QP_LOG="$QP_LOG" CEL_STEWARD_TEST_SKIP="$QP_SKIP" \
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
  _qp_tick
  : > "$QP_LOG"
  _qp_tick
  _qp_tally
  echo "warm pass, by step (forks = process starts; bare = forks that did not exec):" >&2
  cat "$T/per-step.txt" >&2
  # the steps' columns shift with the refresh that runs beside them; these totals do not
  echo "programs started, whole pass: $(awk '{ n[$3] += $2 } END { for (k in n) print k, n[k] }' "$T/names.txt" | sort | paste -sd, -)" >&2
  echo "programs most started, by step (count name):" >&2
  sort -k1,1 -k2,2rn "$T/names.txt" | awk '{ c[$1]++; if (c[$1] <= 5) print }' >&2
  echo "warm pass total: $QP_PASS process starts (bound $QP_BOUND)" >&2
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
