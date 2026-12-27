# shellcheck shell=bash
# PARITY OF A NATIVE STEWARD STEP WITH THE BASH STEP FUNCTION IT REPLACED.
# The last commit whose steps were bash (SP_BASE) is checked out beside this
# one; a test builds a fixture box in $SP_FX, saves it (sp_save), and runs the
# same step on each side from that same saved box:
#   old   the bash function, as the tick ran it: in one bash with lib/common.sh
#         and lib/steward.sh (and the libraries the steward's bridge sources)
#         sourced, the test's stubs over them, the roster and the PR-listing
#         loads first where the tick did them;
#   new   `cel steward --step <name>` through bin/cel and the built runtime,
#         its bridge sourcing the same stubs (lib/bridge.sh's suite seam).
# Each run keeps stdout, stderr (less the new side's own `steward step` line),
# the exit status, every mailbox (ids and clocks numbered by first sight) and
# the steward's state files (clocks as <clock>); sp_same says where they
# differ. The inbox command is the built runtime on both sides: it is not
# what is compared.
# Retire a step's parity test when its rules change on purpose: it pins the
# port, not the rules.
# SP_BASE is the commit the R1b steps were last bash at; a test file whose
# steps were ported later sets it, after sourcing this, to the commit before
# its own port (each test runs in a shell of its own).
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
SP_BASE=fe250f4ff62a278dbf789e74dd5e4d8da96029f5

# The fixture box: everything a step reads or writes, under $SP_FX. Sets T.
sp_setup() {
  T="$(mktemp -d)"
  export SP_FX="$T/fx"
  export HOME="$SP_FX/home" XDG_DATA_HOME="$SP_FX/data" XDG_STATE_HOME="$SP_FX/state" XDG_CACHE_HOME="$SP_FX/cache"
  export CEL_REGISTRY="$SP_FX/registry.yaml" CEL_INBOX_DIR="$SP_FX/inbox" CEL_STEWARD_STATE="$SP_FX/steward/state"
  export CEL_STEWARD_LOCK="$T/tick.lock" CEL_CACHE="$SP_FX/cache/cel" CEL_SERVE_STATE="$SP_FX/serve"
  export CEL_STEWARD_HERDR="$T/bin/herdr" CEL_CONFIG_FILE="$SP_FX/config.yaml" CEL_REX_STATE="$SP_FX/rex"
  export SP_STUBS="$T/stubs.sh" CEL_RT_ALLOW_SKEW=1
  mkdir -p "$HOME" "$CEL_INBOX_DIR" "$SP_FX/steward" "$T/bin" "$CEL_CACHE"
  : > "$SP_STUBS"
  rt_fixture_install || return 1
  # herdr, gh and jq must be on PATH for a tick; herdr answers an empty roster
  # unless the test writes $T/roster.json
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "agent list") if [ -f "$SP_ROSTER" ]; then cat "$SP_ROSTER"; else echo '{"result":{"agents":[]}}'; fi ;;
  "workspace list") echo '{"result":{"workspaces":[]}}' ;;
  *) echo '{}' ;;
esac
SH
  # GitHub, from one fixture both ways: a repo's open PRs are
  # $SP_FX/gh/<owner>__<name>.json (gh `pr list --json` objects) and its
  # branches $SP_FX/heads.<name> (`ls-remote` lines). `gh pr list --repo
  # o/n --author a` filters the file by author (`@me` is $SP_GH_ME, default
  # "me"); `gh api graphql` answers the steward's one query per account
  # (crate::forge: a branch listing per repo, a PR search per repo and
  # author) from the same files - a repo with no file has no PRs or
  # branches, and one whose listing fails is left out of the answer, as
  # GitHub leaves out a repo it cannot read. Every
  # call is logged to $SP_FX/gh.log; $SP_FX/gh.fail fails them all, and
  # $SP_FX/gh/<owner>__<name>.fail that repo. A test with a gh stub of its
  # own hands `api graphql` to this one, kept as $T/gh-fixture.
  cat > "$T/gh-fixture" <<'SH'
#!/usr/bin/env bash
fx="$SP_FX" me="${SP_GH_ME:-${GH_ME:-me}}"
printf '%s\n' "$1 $2" >> "$fx/gh.log"
[ ! -f "$fx/gh.fail" ] || exit 1
case "$1 $2" in
  "pr list")
    repo="" author=""
    while [ $# -gt 0 ]; do
      case "$1" in --repo) repo="$2"; shift 2 ;; --author) author="$2"; shift 2 ;; *) shift ;; esac
    done
    [ "$author" != @me ] || author="$me"
    f="$fx/gh/${repo%%/*}__${repo#*/}.json"
    [ ! -e "${f%.json}.fail" ] || exit 1
    if [ -f "$f" ]; then jq -c --arg a "$author" '[.[] | select(.author.login == $a)]' "$f"; else echo '[]'; fi ;;
  "api graphql")
    q=""
    for a; do case "$a" in query=*) q="${a#query=}" ;; esac; done
    out="$(jq -nc --arg me "$me" '{data: {viewer: {login: $me}}}')"
    node() { # gh `pr list --json` objects on stdin -> GraphQL PullRequest nodes
      jq -c '[.[] |
          . + {author: (if (.author.login // "") | startswith("app/") then {__typename: "Bot", login: (.author.login | ltrimstr("app/"))}
                        else {__typename: "User", login: .author.login} end),
               reviewDecision: (if (.reviewDecision // "") == "" then null else .reviewDecision end),
               labels: {nodes: (.labels // [])}, reviews: {nodes: (.reviews // [])},
               commits: {nodes: [{commit: {statusCheckRollup: {contexts: {nodes: [(.statusCheckRollup // [])[] |
                 if .__typename == "StatusContext" then {__typename, context, state, targetUrl, createdAt: .startedAt}
                 else {__typename: "CheckRun", name, status, conclusion, startedAt, completedAt, detailsUrl,
                       checkSuite: {workflowRun: {workflow: {name: .workflowName}}}} end]}}}}]}}
          | del(.statusCheckRollup)]'
    }
    # branches: rN: repository(owner: "o", name: "n") { refs(...) }
    while read -r alias owner name; do
      h="$fx/heads.$name"; [ -f "$h" ] || h=/dev/null
      v="$(jq -Rn '{refs: {pageInfo: {hasNextPage: false, endCursor: null},
        nodes: [inputs | select(length > 0) | split("\t") | {name: (.[1] | ltrimstr("refs/heads/")), target: {oid: .[0]}}]}}' < "$h")"
      out="$(jq -c --arg k "$alias" --argjson v "$v" '.data[$k] = $v' <<<"$out")"
    done < <(grep -oE 'r[0-9]+: repository\(owner: "[^"]*", name: "[^"]*"\) \{ refs' <<<"$q" \
      | sed -E 's/^(r[0-9]+): repository\(owner: "([^"]*)", name: "([^"]*)"\) \{ refs$/\1 \2 \3/')
    # open PRs: sI_J: search(query: "repo:o/n is:pr is:open author:a ...")
    while read -r alias owner name author; do
      [ ! -e "$fx/gh/${owner}__${name}.fail" ] || continue
      [ "$author" != @me ] || author="$me"
      f="$fx/gh/${owner}__${name}.json"
      if [ -f "$f" ]; then v="$(jq -c --arg a "$author" '[.[] | select(.author.login == $a)]' "$f" | node)"; else v='[]'; fi
      out="$(jq -c --arg k "$alias" --argjson v "$v" '.data[$k] = {nodes: $v}' <<<"$out")"
    done < <(grep -oE 's[0-9]+_[0-9]+: search\(query: \\?"repo:[^/]*/[^ ]* is:pr is:open author:[^ ]* ' <<<"$q" \
      | sed -E 's/^(s[0-9]+_[0-9]+): search\(query: \\?"repo:([^/]*)\/([^ ]*) is:pr is:open author:([^ ]*) $/\1 \2 \3 \4/')
    printf '%s\n' "$out" ;;
  *) echo '[]' ;;
esac
SH
  cp "$T/gh-fixture" "$T/bin/gh"
  chmod +x "$T/bin/herdr" "$T/bin/gh" "$T/gh-fixture"
  export SP_ROSTER="$T/roster.json" PATH="$T/bin:$PATH"
  # The bash steps, as they last were, beside this checkout. A commit of
  # their own so lib/rt.sh can name it (the suite allows the skew); its
  # tests/run.sh is this runner, so its seams trust the stubs as ours do.
  git -C "$CEL_ROOT" cat-file -e "$SP_BASE^{commit}" 2>/dev/null \
    || git -C "$CEL_ROOT" fetch -q origin "$SP_BASE" 2>/dev/null || true
  mkdir -p "$T/old"
  git -C "$CEL_ROOT" archive "$SP_BASE" | tar -x -C "$T/old" || return 1
  ln -sf "$CEL_ROOT/tests/run.sh" "$T/old/tests/run.sh"
  # THE BASE'S OWN SUITE TEST IS ITS ANCESTRY WALK, which a fenced test cannot satisfy: this checkout's live
  # cel_under_suite is appended after it (the later definition runs), so the old side's runtime-skew check
  # sees the suite as this run does. The eval in the old side could not do it: an eval has no source file.
  sed -n '/^cel_under_suite() {/,/^}/p; /^suite_token_locked() {/,/^}/p' "$CEL_ROOT/lib/common.sh" >> "$T/old/lib/common.sh"
  git -C "$T/old" init -q && git -C "$T/old" add -A \
    && git -C "$T/old" -c user.email=t@t -c user.name=t commit -qm base || return 1
}

sp_teardown() { rm -rf "$T"; }

# The box as it is now is what both sides start from.
sp_save() { tar -C "$T" -cf "$T/fx.tar" fx; }
sp_restore() { rm -rf "$SP_FX" && tar -C "$T" -xf "$T/fx.tar"; }

# The old side: the bash step function <fn>, run as the tick ran it.
sp_old() { # <out dir> <step>
  local o="$1" step="$2" rc=0
  mkdir -p "$o"
  CEL_ROOT="$T/old" SP_STEP="$step" /bin/bash -c '
    set -euo pipefail
    . "$CEL_ROOT/lib/common.sh"
    for l in steward solo decide quota profiles; do . "$CEL_ROOT/lib/$l.sh"; done
    . "$SP_STUBS"
    agents=""
    roster() {
      if ! agents="$(cel_agent_list 2>/dev/null)"; then
        agents=""
        c_warn "agent discovery unavailable - liveness observations skipped"
      fi
    }
    case "$SP_STEP" in
      review_sweep) roster; solo_owned_prs_reset; _steward_held_prs_load
        _SOLO_OWNED_REUSE=1 _STEWARD_HELD_REUSE=1 _steward_review_sweep "$agents" ;;
      mail_sweep) roster; _steward_mail_sweep "$agents" ;;
      ready_tickets) roster; _STEWARD_HYGIENE_SECS="${CEL_STEWARD_READY_SECS:-900}" _steward_ready_tickets "$agents" ;;
      quota) _steward_quota ;;
      inbox_hooks) _steward_inbox_hooks ;;
      unledgered_report) _serve_unledgered_report ;;
      rex_generation) _steward_rex_generation ;;
      rex_upgrade) _steward_rex_upgrade ;;
      rex_agents_down) _steward_rex_agents_down ;;
      orch_pool) _steward_orch_pool ;;
      orchestrators) roster; _steward_orchestrators "$agents" ;;
      # the lead step the orchestrators step asked through the bridge
      leads) roster; _steward_leads "$agents" ;;
      stale_orchestrators) _steward_stale_orchestrators ;;
      memory) _steward_memory ;;
      orphans) _steward_orphans ;;
      services) _steward_services ;;
      suite_lock) _steward_suite_lock ;;
      servers) _steward_servers ;;
      orphan_servers) roster; _steward_orphan_servers "$agents" ;;
      serve_sweep) serve_sweep ;;
      preview_sweep) _steward_preview_sweep ;;
      build_daemons) _steward_build_daemons ;;
      yaml_warm) _steward_yaml_warm ;;
      box) _steward_box ;;
      sample) roster; _steward_sample "$agents" ;;
      clear_dead_panes) _steward_clear_dead_panes ;;
      root_unread) _steward_root_unread ;;
      afk_sweep) _steward_afk_sweep ;;
      # the step sources version.sh and config.sh itself: sourced first (they
      # are guarded), the stubs stand over them as they do in the bridge
      update_check) . "$CEL_ROOT/lib/version.sh"; . "$CEL_ROOT/lib/config.sh"; . "$SP_STUBS"
        _steward_update_check ;;
      subscriptions) _steward_subscriptions ;;
      usage_pace) _steward_usage_pace ;;
      sessions_note_roster) roster; run_sessions_note_roster "$agents" ;;
      fleet_cache_warm) _steward_fleet_cache_warm ;;
      *) echo "sp_old: no step $SP_STEP" >&2; exit 2 ;;
    esac' >"$o/out" 2>"$o/err" || rc=$?
  printf '%s\n' "$rc" > "$o/rc"
  sp_snapshot "$o"
}

# The new side: `cel steward --step <step>`.
sp_new() { # <out dir> <step>
  local o="$1" rc=0
  mkdir -p "$o"
  CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step "$2" >"$o/out" 2>"$o/err.raw" || rc=$?
  grep -vE "^steward step $2 [0-9]+ms( failed \(exit [0-9]+\))?$" "$o/err.raw" > "$o/err" || true
  printf '%s\n' "$rc" > "$o/rc"
  sp_snapshot "$o"
}

# Every mailbox and state file, with each record id (and every id quoted in
# a message) numbered by first sight and each clock replaced. SP_EXTRA names
# more files a test compares; a samples ring keeps its shape, not the box's
# load and memory at the moment each side ran.
sp_snapshot() { # <out dir>
  local o="$1" f
  : > "$o/mail"
  for f in "$CEL_INBOX_DIR"/*.jsonl; do
    [ -f "$f" ] || continue
    printf '== %s\n' "${f##*/}" >> "$o/mail"
    # Older mawk treats {19} literally. Build the same 19-digit pattern
    # portably so only IDs (not the steward's words) are normalized.
    awk 'BEGIN { for (i = 0; i < 19; i++) digits = digits "[0-9]" }
    {
      line = $0; out = ""
      while (match(line, digits)) {
        id = substr(line, RSTART, RLENGTH)
        if (!(id in n)) n[id] = ++k
        out = out substr(line, 1, RSTART - 1) "<id" n[id] ">"
        line = substr(line, RSTART + RLENGTH)
      }
      out = out line
      gsub(/"ts":"[^"]*"/, "\"ts\":\"<ts>\"", out)
      print out
    }' "$f" >> "$o/mail"
  done
  : > "$o/state"
  for f in "${CEL_STEWARD_STATE%/*}"/* "$CEL_SERVE_STATE"/*.json "$CEL_SERVE_STATE"/previews/*.json \
      "$XDG_DATA_HOME"/cel/update/orch-stale-reported ${CEL_SUITE_LOCK:+"$CEL_SUITE_LOCK.holder"} ${SP_EXTRA:-}; do
    [ -f "$f" ] || continue
    case "$f" in *.lock) continue ;; esac
    printf '== %s\n' "${f##*/}" >> "$o/state"
    case "$f" in *samples.jsonl)
      # started and boot (b262) and watch (b268) are the runtime's own, with no bash before them: its unit tests have them
      jq -c 'del(.started, .boot, .watch) | .ts |= type | .load |= type | .mem_pct |= type | .swap_pct |= type' "$f" >> "$o/state"; continue ;;
    esac
    # review-stamp-* is the native review sweep's own record of a repo it passed over (b281 part 5a): the bash
    # sweep it was ported from never wrote one, so it is no rule and is left out of the comparison.
    awk -v now="$(date +%s)" '/^review-stamp-/ { next } {
      for (i = 1; i <= NF; i++) if (length($i) == 10 && $i ~ /^[0-9]+$/ && $i > now - 86400 && $i <= now + 60) $i = "<clock>"
      print
    }' "$f" >> "$o/state"
  done
}

# Both sides from the saved box: <name> labels the case.
# The bash side predates the P2 renames (lib/renames.sh): its `cel run` is
# the Rust side's `cel agent start` - a new name, not a new rule.
sp_case() { # <name> <step>
  sp_restore; sp_old "$T/old.r/$1" "$2"
  sed -i 's/cel run /cel agent start /g' "$T/old.r/$1"/*
  sp_restore; sp_new "$T/new.r/$1" "$2"
}

sp_same() { # <name>
  local f
  for f in rc out err mail state; do
    if ! diff -u "$T/old.r/$1/$f" "$T/new.r/$1/$f" > "$T/diff"; then
      echo "$1: bash and Rust differ in $f:"; cat "$T/diff"; return 1
    fi
  done
}

# A case's new-side file, for asserting the case reached what it is for.
sp_got() { cat "$T/new.r/$1/$2"; }
