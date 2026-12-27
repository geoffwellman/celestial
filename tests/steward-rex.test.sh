# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rt.sh"   # cmd_inbox: what the steward left in the mailbox
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"
# The last commit whose Rex steps were bash.
SP_BASE=9a27ca3bb5edba464d4695367366921dc8eee17e

# THE REX STEPS (rust/crates/cel-steward/src/steps/rex.rs), run as `cel
# steward --step rex_generation|rex_upgrade|rex_agents_down` against a fixture
# box. What lib/rex.sh decided is a fixture here (tests/rex-generation.test.sh
# drives the real thing): $SP_FX/tick (and tick.rc) is rex_generation_tick's
# answer, $SP_FX/round rex_upgrade_round's, $SP_FX/policy apt's versions,
# $SP_FX/owed the resumes still owed and $SP_FX/now the clock.
_rx_box() {
  sp_setup || return 1
  local ws
  printf 'workspaces:\n' > "$CEL_REGISTRY"
  for ws in alpha beta; do
    mkdir -p "$SP_FX/$ws"
    printf 'name: %s\n' "$ws" > "$SP_FX/$ws/workspace.yaml"
    printf '  %s: {path: "%s/%s"}\n' "$ws" "$SP_FX" "$ws" >> "$CEL_REGISTRY"
  done
  printf '%s\n' 2000000000 > "$SP_FX/now"
  cat > "$SP_STUBS" <<'EOF'
rex_generation_tick() { cat "$SP_FX/tick" 2>/dev/null; return "$(cat "$SP_FX/tick.rc" 2>/dev/null || echo 0)"; }
rex_upgrade_round() { cat "$SP_FX/round" 2>/dev/null; return 0; }
_rex_policy_versions() { cat "$SP_FX/policy" 2>/dev/null; return 0; }
rex_resume_owed() { cat "$SP_FX/owed" 2>/dev/null; return 0; }
_rex_now() { cat "$SP_FX/now"; }
EOF
}
_rx() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step "$1"; }
_open() { cmd_inbox open --for root --workspace "${1:-alpha}" 2>/dev/null; }
_round() { printf '%s\n' "$@" > "$SP_FX/round"; }
_blocked() { # <version> <why> [code]: a blocked round, run
  _round "$(printf 'blocked\t%s\t%s%s' "$1" "$2" "${3:+$'\t'$3}")"
  _rx rex_upgrade >/dev/null 2>&1
}
# Every word root got about a blocked rex: items and their updates.
_alerts() {
  jq -s '[.[] | select(.from == "steward" and .to == "root" and (.kind == "blocked" or .kind == "update")
          and (.message | startswith("steward: rex")))] | length' "$CEL_INBOX_DIR/alpha.jsonl"
}
_age_block() { # the recorded block began a day and a bit ago
  sed -i -E "s/^(rex-upgrade-blocked [^ ]+) [0-9]+/\1 $(( $(date +%s) - 90000 ))/" "$CEL_STEWARD_STATE"
}

# --- a blocked rex upgrade is said once per version --------------------------
# The block's reason names what is in the way, and that list changes with
# every PR review that starts or ends: root hears a version once when it is
# first blocked and once more after a day of it - never because the list moved.
test_steward_says_a_blocked_rex_upgrade_once_per_version() {
  _rx_box || { sp_teardown; return 1; }
  _blocked 0.0.2-gbbb 'these Rex agents could not be resumed after a server restart: alpha-orch: x'
  _blocked 0.0.2-gbbb 'these Rex agents could not be resumed after a server restart: beta-orch: y'
  assert_eq "$(_alerts)" 1 || { sp_teardown; return 1; }
  assert_contains "$(_open)" "rex 0.0.2-gbbb is available" || { sp_teardown; return 1; }
  # a day of it: once more, as an update on the same item, with the list now
  _age_block
  _blocked 0.0.2-gbbb 'these Rex agents could not be resumed after a server restart: gamma-orch: z'
  _blocked 0.0.2-gbbb 'these Rex agents could not be resumed after a server restart: gamma-orch: z'
  assert_eq "$(_alerts)" 2 || { sp_teardown; return 1; }
  assert_contains "$(jq -rs '[.[] | select(.kind == "update")] | last | .message' "$CEL_INBOX_DIR/alpha.jsonl")" "gamma-orch" || { sp_teardown; return 1; }
  # a new version is news, and replaces every open item about older ones
  printf '{"id":"1690000000000000001","ts":"2026-10-01T00:00:00+00:00","to":"root","from":"steward","kind":"blocked","message":"steward: rex 0.0.1-gaaa is available, but the managed upgrade will not restart the Rex server: old","fp":"rex-upgrade-blocked"}\n' \
    >> "$CEL_INBOX_DIR/alpha.jsonl"
  _blocked 0.0.3-gccc 'the Rex server holds sessions Celestial does not manage, which a restart would end: notes (session:1)'
  assert_eq "$(_alerts)" 4 || { sp_teardown; return 1; }   # the planted legacy item, and the new word
  assert_eq "$(cmd_inbox open --for root --workspace alpha --json | jq -s 'length')" 1 || { sp_teardown; return 1; }
  assert_contains "$(_open)" "rex 0.0.3-gccc is available" || { sp_teardown; return 1; }
  sp_teardown
}

# F1: LIVE REVIEWERS ALONE ARE SAID ONCE. Each is listed as what it is - it
# would be lost, and it retires when its PR merges - and while they are all
# that is in the way, neither a newer rex nor a day of it is news. A blocker
# a person must act on is, as before.
test_steward_says_a_reviewers_only_block_once_across_versions_and_days() {
  _rx_box || { sp_teardown; return 1; }
  local r='a restart would end these live reviewers: widget-pr-7-review (would be lost; retires when its PR merges)'
  _blocked 0.0.2-gbbb "$r" reviewers
  assert_eq "$(_alerts)" 1 || { sp_teardown; return 1; }
  assert_contains "$(_open)" "widget-pr-7-review (would be lost; retires when its PR merges)" || { sp_teardown; return 1; }
  _blocked 0.0.3-gccc "$r" reviewers
  _blocked 0.0.4-gddd "${r/7/8}" reviewers
  _age_block
  _blocked 0.0.4-gddd "${r/7/9}" reviewers
  assert_eq "$(_alerts)" 1 || { sp_teardown; return 1; }
  # still blocked for the version it said, and a later install clears it
  printf '0.0.4-gddd\t0.0.4-gddd\t1\n' > "$SP_FX/policy"; : > "$SP_FX/round"
  _rx rex_upgrade >/dev/null 2>&1
  assert_eq "$(_open)" "" || { sp_teardown; return 1; }
  # ...and a blocker a person must act on is news under a new version
  _blocked 0.0.5-geee 'these Rex agents could not be resumed after a server restart: alpha-orch: x'
  assert_eq "$(_alerts)" 2 || { sp_teardown; return 1; }
  # F38: WHEN THE BLOCKER CHANGES, THE ITEM DOES. That agent came back and
  # reviewers alone remain: the open item is refreshed once to say so (an
  # update on it), never left naming an agent that is no longer in the way.
  _blocked 0.0.6-gfff "$r" reviewers
  _blocked 0.0.6-gfff "${r/7/8}" reviewers
  assert_eq "$(_alerts)" 3 || { sp_teardown; return 1; }
  assert_eq "$(cmd_inbox open --for root --workspace alpha --json | jq -s 'length')" 1 || { sp_teardown; return 1; }
  local last; last="$(jq -rs '[.[] | select(.from == "steward" and .to == "root")] | last | .message' "$CEL_INBOX_DIR/alpha.jsonl")"
  assert_contains "$last" "rex 0.0.6-gfff is available" || { sp_teardown; return 1; }
  assert_contains "$last" "widget-pr-7-review (would be lost" || { sp_teardown; return 1; }
  # and a blocker a person must act on, where root was last told only of
  # reviewers, is news again: a new item in place of the old one
  _blocked 0.0.6-gfff 'the Rex server holds sessions Celestial does not manage, which a restart would end: notes (session:1)'
  assert_eq "$(_alerts)" 4 || { sp_teardown; return 1; }
  assert_eq "$(cmd_inbox open --for root --workspace alpha --json | jq -s 'length')" 1 || { sp_teardown; return 1; }
  assert_contains "$(_open)" "notes (session:1)" || { sp_teardown; return 1; }
  sp_teardown
}

# F38: A ROUND BY HAND THAT A RUNNING TICK REFUSED DID NOTHING, and says so in
# its status: `cel steward --step <name>` (what `cel agent rex-upgrade` runs)
# exits 75 with the refusal, where a timer's tick refused exits 0.
test_steward_step_refused_by_a_running_tick_exits_non_zero() {
  _rx_box || { sp_teardown; return 1; }
  local rc=0 out holder i=0
  ( exec 9>>"$CEL_STEWARD_LOCK"; flock 9; exec sleep 30 ) &
  holder=$!
  while flock -n "$CEL_STEWARD_LOCK" -c true >/dev/null 2>&1; do sleep 0.1; i=$((i+1)); [ "$i" -lt 50 ] || break; done
  out="$(_rx rex_upgrade 2>&1)" || rc=$?
  assert_eq "$rc" 75 || { kill "$holder"; sp_teardown; return 1; }
  assert_contains "$out" "this one exits" || { kill "$holder"; sp_teardown; return 1; }
  rc=0; "$CEL_ROOT/bin/cel" steward >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || { kill "$holder"; sp_teardown; return 1; }
  kill "$holder"; wait "$holder" 2>/dev/null || true
  sp_teardown
}

# The item comes down when the block clears or the version is installed; the
# round's reason CODE decides, never its words: a skip that got past every
# blocking check clears it, any other code - or none - keeps it.
test_steward_maps_each_rex_waiting_code_to_clear_or_keep() {
  local code want
  _rx_box || { sp_teardown; return 1; }
  for code in busy:clear admission:clear record:clear precheck:keep rechecked:keep bogus:keep :keep; do
    want="${code#*:}"; code="${code%%:*}"
    rm -f "$CEL_INBOX_DIR"/alpha.* "$CEL_STEWARD_STATE"
    _blocked 0.0.2-gbbb 'these Rex agents could not be resumed after a server restart: alpha-orch: x'
    _round "$(printf 'waiting\t0.0.2-gbbb\tnot every Rex agent went idle within 120s: x%s' "${code:+$'\t'$code}")"
    _rx rex_upgrade >/dev/null 2>&1
    if [ "$want" = clear ]; then
      assert_eq "$(_open)" "" || { echo "code '$code' kept the item"; sp_teardown; return 1; }
    else
      assert_contains "$(_open)" "rex 0.0.2-gbbb" || { echo "code '$code' cleared the item"; sp_teardown; return 1; }
    fi
  done
  # a block that clears and comes back for the same version is not news
  _blocked 0.0.2-gbbb 'x'
  assert_eq "$(_alerts)" 1 || { sp_teardown; return 1; }
  # apt that cannot say what is installed takes nothing down; an older
  # installed version neither; the blocked one installed does
  : > "$SP_FX/round"
  _rx rex_upgrade >/dev/null 2>&1
  assert_contains "$(_open)" "rex 0.0.2-gbbb" || { sp_teardown; return 1; }
  printf '0.0.1-gaaa\t0.0.2-gbbb\t1\n' > "$SP_FX/policy"
  _rx rex_upgrade >/dev/null 2>&1
  assert_contains "$(_open)" "rex 0.0.2-gbbb" || { sp_teardown; return 1; }
  printf '0.0.2-gbbb\t0.0.2-gbbb\t1\n' > "$SP_FX/policy"
  _rx rex_upgrade >/dev/null 2>&1
  assert_eq "$(_open)" "" || { sp_teardown; return 1; }
  assert_eq "$(grep -c '^rex-upgrade-blocked ' "$CEL_STEWARD_STATE" || true)" 0 || { sp_teardown; return 1; }
  sp_teardown
}

# An alert that was not delivered is not recorded as said: the next round
# says it. (The mailbox is a folder for the failed round: nothing can append.)
test_steward_does_not_record_a_blocked_rex_alert_that_failed_to_send() {
  _rx_box || { sp_teardown; return 1; }
  local mb="$CEL_INBOX_DIR/alpha.jsonl" why='these Rex agents could not be resumed after a server restart: x'
  mkdir -p "$mb"
  _blocked 0.0.2-gbbb "$why"
  rmdir "$mb"
  assert_eq "$(cat "$CEL_STEWARD_STATE" 2>/dev/null | grep -c '^rex-upgrade-blocked ' || true)" 0 || { sp_teardown; return 1; }
  _blocked 0.0.2-gbbb "$why"
  assert_eq "$(_alerts)" 1 || { sp_teardown; return 1; }
  assert_eq "$(grep -c '^rex-upgrade-blocked 0.0.2-gbbb .* 0$' "$CEL_STEWARD_STATE")" 1 || { sp_teardown; return 1; }
  # the day-old reminder too: a failed send leaves stage 0 for the next round
  _age_block
  mv "$mb" "$mb.kept"; mkdir "$mb"
  _blocked 0.0.2-gbbb "$why"
  rmdir "$mb"; mv "$mb.kept" "$mb"
  assert_eq "$(grep -c '^rex-upgrade-blocked 0.0.2-gbbb .* 0$' "$CEL_STEWARD_STATE")" 1 || { sp_teardown; return 1; }
  _blocked 0.0.2-gbbb "$why"
  assert_eq "$(_alerts)" 2 || { sp_teardown; return 1; }
  assert_eq "$(grep -c '^rex-upgrade-blocked 0.0.2-gbbb .* 1$' "$CEL_STEWARD_STATE")" 1 || { sp_teardown; return 1; }
  sp_teardown
}

# --- parity ------------------------------------------------------------------
# The same box through the bash step function and the native step: what each
# said, mailed and recorded is the same, case by case.
test_rex_generation_rust_matches_the_bash() {
  _rx_box || { sp_teardown; return 1; }
  local a="$SP_FX/alpha" b="$SP_FX/beta"
  # restart: one resumed (noted), one reviewer held, the server's facts
  printf 'generation\tinstance-A\tinstance-B\nserver\tversion\t\trex v1, API revision 0 -> rex v2, API revision 10\nresumed\talpha-orch\t%s\t/s/a.jsonl\nheld\twidget-pr-7-review\t%s\treviewers never resume\nresumed\tbeta-orch\t%s\t/s/b.jsonl\n' \
    "$a" "$a" "$b" > "$SP_FX/tick"
  sp_save; sp_case restart rex_generation
  # quiet: a restart under which no managed agent was live
  sp_restore; printf 'generation\tinstance-B\tinstance-C\nserver\ttailnet\t\tserves the tailnet again\n' > "$SP_FX/tick"
  sp_save; sp_case quiet rex_generation
  # noserver: none answered, every launch dead; boot: the box restarted
  sp_restore; printf 'generation\tinstance-C\t-\nserver\trex\t\tstarted a persistent Rex server\nresumed\tbeta-orch\t%s\t/s/b.jsonl\n' "$b" > "$SP_FX/tick"
  sp_save; sp_case noserver rex_generation
  sp_restore; printf 'generation\tinstance-C\t-\tboot\nfailed\talpha-orch\t%s\trefused\n' "$a" > "$SP_FX/tick"
  sp_save; sp_case boot rex_generation
  # owed: a later try brought one back, another is still owed
  sp_restore; printf 'owed\tinstance-D\t-\nresumed\talpha-orch\t%s\t/s/a.jsonl\nfailed\tbeta-orch\t%s\trefused again\nserver\tshells\t\tclosed dead restored sessions: x (1)\n' "$a" "$b" > "$SP_FX/tick"
  sp_save; sp_case owed rex_generation
  sp_restore; printf 'owed\tinstance-D\t-\nheld\tbeta-orch\t%s\tno Rex server answered\nskipped\talpha-orch\t%s\trunning again\n' "$b" "$a" > "$SP_FX/tick"
  sp_save; sp_case owed_only rex_generation
  # allback: a plain restart (a server answering) that brought every agent
  # back - the one INTENDED difference from the bash (P3): see _rx_notice_case
  sp_restore; printf 'generation\tinstance-A\tinstance-B\nserver\tversion\t\trex v1 -> rex v2\nresumed\talpha-orch\t%s\t/s/a.jsonl\nresumed\tbeta-orch\t%s\t/s/b.jsonl\n' "$a" "$b" > "$SP_FX/tick"
  sp_save; sp_case allback rex_generation
  # unreadable: a receipt that does not parse skips the check
  sp_restore; : > "$SP_FX/tick"; printf '2\n' > "$SP_FX/tick.rc"
  sp_save; sp_case unreadable rex_generation
  local c
  for c in restart quiet noserver boot owed_only unreadable; do sp_same "$c" || { sp_teardown; return 1; }; done
  _rx_owed_case || { sp_teardown; return 1; }
  _rx_notice_case allback || { sp_teardown; return 1; }
  assert_contains "$(sp_got restart mail)" 'Resumed in their saved sessions and alive: alpha-orch; beta-orch. Not resumed: widget-pr-7-review (reviewers never resume).' || { sp_teardown; return 1; }
  assert_contains "$(sp_got restart mail)" '"to":"beta-orch"' || { sp_teardown; return 1; }
  assert_contains "$(sp_got quiet out)" "no managed agent was live under it" || { sp_teardown; return 1; }
  # a server that had died (none running) is root's to hear, as in the bash
  assert_eq "$(sp_got noserver mail | grep '"to":"root"' | jq -r .kind)" escalation || { sp_teardown; return 1; }
  assert_contains "$(sp_got noserver mail)" "no Rex server was running" || { sp_teardown; return 1; }
  assert_contains "$(sp_got boot mail)" "the box restarted (booted " || { sp_teardown; return 1; }
  assert_contains "$(sp_got owed mail)" "retried the resumes still owed" || { sp_teardown; return 1; }
  assert_eq "$(sp_got owed_only mail)" "" || { sp_teardown; return 1; }
  assert_contains "$(sp_got unreadable out)" "a Rex receipt is unreadable" || { sp_teardown; return 1; }
  sp_teardown
}

# THE BOX ROW'S DETAIL (b292): `server<TAB>shells<TAB><TAB><detail>` has an empty workspace cell, and the bash reads
# it with tab IFS, which moves the detail into the workspace cell: the bash says `Rex server: ` with nothing after it.
# The steward reads the detail where the writer put it, as summary() does. That line is the one difference.
_rx_owed_case() {
  local f old="$T/old.r/owed" new="$T/new.r/owed"
  for f in rc err mail state; do
    diff -u "$old/$f" "$new/$f" > "$T/diff" || { echo "owed: bash and Rust differ in $f:"; cat "$T/diff"; return 1; }
  done
  diff -u <(grep -v 'Rex server: ' "$old/out") <(grep -v 'Rex server: ' "$new/out") > "$T/diff" \
    || { echo "owed: bash and Rust differ beyond the box row:"; cat "$T/diff"; return 1; }
  assert_eq "$(grep -c 'Rex server: $' "$old/out" || true)" 1 || return 1
  assert_contains "$(cat "$new/out")" 'Rex server: closed dead restored sessions: x (1)'
}

# THE ONE INTENDED DIFFERENCE (P3, routine notices at the source): where the
# bash mailed root an `escalation` for a plain restart that brought every
# agent back, the native step files a routine `restart` notice for the owner
# carrying that same summary. Everything else - stdout, stderr, status,
# state, and every other mail line, the notes to the resumed agents among
# them - must be identical; and the bash must have sent exactly that one
# escalation, the Rust exactly that one notice.
_rx_notice_case() { # <case>
  local c="$1" f old="$T/old.r/$1" new="$T/new.r/$1" esc note
  for f in rc out err state; do
    diff -u "$old/$f" "$new/$f" > "$T/diff" || { echo "$c: bash and Rust differ in $f:"; cat "$T/diff"; return 1; }
  done
  esc="$(grep '"to":"root"' "$old/mail")"
  note="$(grep '"to":"owner"' "$new/mail")"
  diff -u <(grep -v '"to":"root"' "$old/mail") <(grep -v '"to":"owner"' "$new/mail") > "$T/diff" \
    || { echo "$c: bash and Rust differ in mail beyond the notice:"; cat "$T/diff"; return 1; }
  assert_eq "$(jq -sc '[length, .[0].kind, .[0].from]' <<< "$esc")" '[1,"escalation","steward"]' || { echo "$esc"; return 1; }
  assert_eq "$(jq -sc '[length, .[0].kind, .[0].routine, .[0].notice, .[0].asker, .[0].group_key, (.[0].options | length), .[0].title]' <<< "$note")" \
    '[1,"decision",true,"restart","steward","rex-restart",0,"the Rex server restarted outside the managed upgrade (instance instance-A -> instance-B), ending every program in its sessions."]' \
    || { echo "$note"; return 1; }
  assert_eq "$(jq -r .happened <<< "$note")" "$(jq -r .message <<< "$esc")" || return 1
  assert_contains "$(jq -r .happened <<< "$note")" 'Resumed in their saved sessions and alive: alpha-orch; beta-orch.' || return 1
  assert_contains "$(cat "$new/mail")" '"to":"beta-orch"' || return 1
}

test_rex_upgrade_rust_matches_the_bash() {
  _rx_box || { sp_teardown; return 1; }
  local a="$SP_FX/alpha"
  _round "$(printf 'blocked\t0.0.2-gbbb\tthese Rex agents could not be resumed after a server restart: alpha-orch: x')"
  sp_save; sp_case blocked rex_upgrade
  sp_restore; _rx rex_upgrade >/dev/null 2>&1
  _round "$(printf 'blocked\t0.0.2-gbbb\tthese Rex agents could not be resumed after a server restart: beta-orch: y')"
  sp_save; sp_case same rex_upgrade
  sp_restore; _age_block
  sp_save; sp_case day_old rex_upgrade
  sp_restore; _round "$(printf 'blocked\t0.0.3-gccc\tthe Rex server holds sessions Celestial does not manage: n (s)')"
  sp_save; sp_case newer rex_upgrade
  sp_restore; _round "$(printf 'waiting\t0.0.2-gbbb\tnot every Rex agent went idle within 120s: x\tbusy')"
  sp_save; sp_case busy rex_upgrade
  sp_restore; _round "$(printf 'waiting\t0.0.2-gbbb\tanother Rex server change is in progress\tprecheck')"
  sp_save; sp_case precheck rex_upgrade
  sp_restore; _round "$(printf 'failed\t0.0.2-gbbb\tapt did not install it (exit 100, installed 0.0.1-gaaa): E: x')"
  sp_save; sp_case failed rex_upgrade
  sp_restore; _round "$(printf 'upgraded\t0.0.1-gaaa\t0.0.2-gbbb\tcel restarted the server\nserver\tversion\t\trex v1 -> rex v2\nresumed\talpha-orch\t%s\t/s/a.jsonl\nheld\twidget-pr-7-review\t%s\treviewers never resume' "$a" "$a")"
  sp_save; sp_case upgraded rex_upgrade
  sp_restore; : > "$SP_FX/round"; printf '0.0.2-gbbb\t0.0.2-gbbb\t1\n' > "$SP_FX/policy"
  sp_save; sp_case installed rex_upgrade
  sp_restore; : > "$SP_FX/round"; printf '0.0.1-gaaa\t0.0.2-gbbb\t1\n' > "$SP_FX/policy"
  sp_save; sp_case older rex_upgrade
  local c
  for c in blocked same day_old newer busy precheck failed upgraded installed older; do sp_same "$c" || { sp_teardown; return 1; }; done
  assert_contains "$(sp_got blocked mail)" '"fp":"rex-upgrade-blocked"' || { sp_teardown; return 1; }
  assert_contains "$(sp_got day_old mail)" "has been blocked for over a day" || { sp_teardown; return 1; }
  assert_contains "$(sp_got busy mail)" "cleared: the rex 0.0.2-gbbb upgrade is no longer blocked" || { sp_teardown; return 1; }
  assert_contains "$(sp_got failed mail)" '"fp":"rex-upgrade-failed"' || { sp_teardown; return 1; }
  assert_contains "$(sp_got upgraded mail)" "upgraded rex 0.0.1-gaaa -> 0.0.2-gbbb while every Rex agent was idle" || { sp_teardown; return 1; }
  assert_contains "$(sp_got installed mail)" "cleared: rex 0.0.2-gbbb is installed" || { sp_teardown; return 1; }
  sp_teardown
}

# BEYOND THE BASH: an owner's forced upgrade (cel agent rex-upgrade --force)
# is said as forced and past whom - never "while every Rex agent was idle" -
# and the reviewers a restore started again for open PRs have their own line
# in the summary, with no "you were resumed" note: their brief came from
# their product agent.
test_rex_upgrade_says_a_forced_round_and_the_reviewers_it_started_again() {
  _rx_box || { sp_teardown; return 1; }
  local a="$SP_FX/alpha" all
  _round "$(printf 'upgraded\t0.0.1-gaaa\t0.0.2-gbbb\tcel restarted the server\tforced by the owner past busy agents: alpha-orch (working); live reviewers: widget-pr-7-review\nresumed\talpha-orch\t%s\t/s/a.jsonl\nrelaunched\twidget-pr-7-review\t%s\twidget#7 is open: started fresh, briefed by widget-orch to re-read the PR and continue at abcdef012345\nskipped\twidget-pr-8-review\t%s\twidget#8 is merged, so its review is over and it was not relaunched' "$a" "$a" "$a")"
  _rx rex_upgrade >/dev/null 2>&1
  all="$(jq -rs '[.[] | (.happened // .message // "")] | join("\n")' "$CEL_INBOX_DIR/alpha.jsonl")"
  assert_contains "$all" "steward: upgraded rex 0.0.1-gaaa -> 0.0.2-gbbb on the owner's order (cel agent rex-upgrade --force), forced by the owner past busy agents: alpha-orch (working); live reviewers: widget-pr-7-review; cel restarted the server." || { sp_teardown; return 1; }
  ! grep -q 'while every Rex agent was idle' <<<"$all" || { sp_teardown; return 1; }
  assert_contains "$all" 'Reviewers of open PRs started fresh and briefed: widget-pr-7-review (widget#7 is open: started fresh, briefed by widget-orch to re-read the PR and continue at abcdef012345).' || { sp_teardown; return 1; }
  assert_contains "$all" 'Left alone: widget-pr-8-review (widget#8 is merged, so its review is over and it was not relaunched).' || { sp_teardown; return 1; }
  assert_eq "$(jq -s '[.[] | select(.to == "alpha-orch")] | length' "$CEL_INBOX_DIR/alpha.jsonl")" 1 || { sp_teardown; return 1; }
  assert_eq "$(jq -s '[.[] | select(.to == "widget-pr-7-review")] | length' "$CEL_INBOX_DIR/alpha.jsonl")" 0 || { sp_teardown; return 1; }
  sp_teardown
}

test_rex_agents_down_rust_matches_the_bash() {
  _rx_box || { sp_teardown; return 1; }
  local now=2000000000
  # young: owed under ten minutes - nothing yet
  printf 'alpha-orch\t%s\t%s\t%s\t1\trefused\tagent start orchestrator --product alpha\n' "$SP_FX/alpha" $((now - 100)) $((now - 100)) > "$SP_FX/owed"
  sp_save; sp_case young rex_agents_down
  # down: two past ten minutes, one with no line to run by hand
  sp_restore
  printf 'alpha-orch\t%s\t%s\t%s\t3\trefused\tagent start orchestrator --product alpha\nbeta-orch\t%s\t%s\t%s\t2\tno saved session\t\n' \
    "$SP_FX/alpha" $((now - 900)) $((now - 60)) "$SP_FX/beta" $((now - 700)) $((now - 30)) > "$SP_FX/owed"
  sp_save; sp_case down rex_agents_down
  # unchanged, then a reason that changed: an update
  sp_restore; _rx rex_agents_down >/dev/null 2>&1
  sp_save; sp_case unchanged rex_agents_down
  sp_restore; sed -i 's/no saved session/refused again/' "$SP_FX/owed"
  sp_save; sp_case changed rex_agents_down
  # back: nothing owed any more - the item comes down
  sp_restore; : > "$SP_FX/owed"
  sp_save; sp_case back rex_agents_down
  local c
  for c in young down unchanged changed back; do sp_same "$c" || { sp_teardown; return 1; }; done
  assert_eq "$(sp_got young mail)" "" || { sp_teardown; return 1; }
  assert_contains "$(sp_got down mail)" "2 managed agent(s) have stayed down after a Rex restart" || { sp_teardown; return 1; }
  assert_contains "$(sp_got down mail)" "by hand: cel agent start orchestrator --product alpha" || { sp_teardown; return 1; }
  assert_contains "$(sp_got changed mail)" '"kind":"update"' || { sp_teardown; return 1; }
  assert_contains "$(sp_got back mail)" "cleared: every agent whose resume after a Rex restart was owed is back" || { sp_teardown; return 1; }
  sp_teardown
}

# a4: an orchestrator, a PR reviewer and a team member, each a window of one
# product session, launched for real through fake Rex. The steward's duplicate
# and dead-agent checks over that session raise nothing, and the roster finds
# each agent by its own window.
test_steward_tick_over_one_product_session_raises_no_duplicate_or_dead_alert() {
  _rx_box || { sp_teardown; return 1; }
  local fx="$SP_FX/product-fixture" name f p
  mkdir -p "$fx/bin" "$SP_FX/alpha/repos/alpha"
  printf '#!/bin/bash\nexec sleep 300\n' > "$fx/bin/omp"; chmod +x "$fx/bin/omp"
  printf 'agents:\n  omp:\n    bin: "%s/bin/omp"\n    role_injection: { strategy: append_flag_file, flag: --append-system-prompt }\n    model_flag: --model\n' "$fx" > "$fx/agents.yaml"
  export CEL_MANIFEST="$fx/agents.yaml" CEL_MANIFEST_CACHE="$fx/cache"
  export CEL_REX_BIN="$CEL_ROOT/tests/lib/fake-rex" FAKE_REX_DIR="$SP_FX/fake-rex"
  source "$CEL_ROOT/lib/run.sh"
  ( env_role=solo wsdir="$SP_FX/alpha" _REX_PRODUCT=alpha \
      _rex_launch alpha-orch omp "$SP_FX/alpha/repos/alpha" alpha "env CEL_ROLE=solo" ) >"$SP_FX/launch.err" 2>&1 || { cat "$SP_FX/launch.err" >&2; echo 'the orchestrator did not launch' >&2; sp_teardown; return 1; }
  ( env_role=reviewer wsdir="$SP_FX/alpha" repo=alpha pr=7 _REX_PRODUCT=alpha \
      _rex_launch alpha-pr-7-review omp "$SP_FX/alpha/repos/alpha" "alpha PR 7" "env CEL_ROLE=reviewer" ) >/dev/null || { echo 'the reviewer did not launch'; sp_teardown; return 1; }
  ( env_role=member wsdir="$SP_FX/alpha" _REX_PRODUCT=alpha _REX_TEAM=login \
      _rex_launch alpha-login-qa omp "$SP_FX/alpha/repos/alpha" alpha-login-qa \
      "env CEL_ROLE=member CEL_WORKSPACE=$SP_FX/alpha CEL_TEAM=login CEL_TEAM_MEMBER=alpha-login-qa" ) >/dev/null || { echo 'the member did not launch'; sp_teardown; return 1; }
  assert_eq "$(jq '.sessions | length' "$FAKE_REX_DIR/state.json")" 1 || { sp_teardown; return 1; }
  local host; host="$(jq -r .rex_session "$CEL_REX_STATE/alpha-orch.json")"
  for name in alpha-pr-7-review alpha-login-qa; do
    assert_eq "$(jq -r .rex_session "$CEL_REX_STATE/$name.json")" "$host" || { sp_teardown; return 1; }
  done
  # the steward's own ticks over that session: duplicates and dead agents
  _rx lane_duplicates >/dev/null 2>&1 || true
  _rx dead_agents >/dev/null 2>&1 || true
  local raised=0
  [ ! -s "$CEL_INBOX_DIR/alpha.jsonl" ] || raised="$(jq -s '[.[] | select(.from == "steward")] | length' "$CEL_INBOX_DIR/alpha.jsonl")"
  if [ "$raised" != 0 ]; then echo "the steward raised an alert:"; cat "$CEL_INBOX_DIR/alpha.jsonl"; fi
  assert_eq "$raised" 0 || { sp_teardown; return 1; }
  # the roster: each agent by its own window, in the one session
  assert_eq "$(cel_agent_list | jq -r --arg h "$host" '[.result.agents[] | select(.rex_scope == "window" and .rex_host == "alpha" and (.pane_id | startswith("rex/" + $h + "/")))] | length')" 3 || { sp_teardown; return 1; }
  for f in "$CEL_REX_STATE"/*.json; do [ -f "$f" ] && kill "$(jq -r .pid "$f")" 2>/dev/null || true; done
  for p in $(jq -r '.pids[]?' "$FAKE_REX_DIR/state.json" 2>/dev/null); do kill "$p" 2>/dev/null || true; done
  sp_teardown
}

# A launch can stall before its receipt exists. The marker still names beta.
_rx_stale() {
  _rx_box || return 1
  source "$CEL_ROOT/lib/run.sh"
  mkdir -p "$(_rex_state)"
  marker="$(_rex_state)/widget-lead.json.pending"
  printf 'script\n%s\n' "$SP_FX/beta" > "$marker"
  touch -d '61 minutes ago' "$marker"
}

test_steward_stale_launch_retries_after_failed_send() {
  local marker mb
  _rx_stale || { sp_teardown; return 1; }
  mb="$CEL_INBOX_DIR/beta.jsonl"
  mkdir -p "$mb"
  _rx rex_sweep_notice || { sp_teardown; return 1; }
  [ ! -e "$marker.warned" ] || { echo 'stamped a warning that never arrived'; sp_teardown; return 1; }
  rmdir "$mb"
  _rx rex_sweep_notice && [ -s "$marker.warned" ] && _rx rex_sweep_notice &&
    assert_eq "$(grep -c widget-lead "$mb")" 1 || { sp_teardown; return 1; }
  sp_teardown
}

test_steward_stale_launch_unresolved_for_an_hour_releases_other_notices() {
  local marker mb
  _rx_stale || { sp_teardown; return 1; }
  mb="$CEL_INBOX_DIR/alpha.jsonl"
  rm "$SP_FX/beta/workspace.yaml"
  _rex_sweep_note alpha gadget S1
  _rx rex_sweep_notice || { sp_teardown; return 1; }
  printf '%s\n' 2000003599 > "$SP_FX/now"
  _rx rex_sweep_notice && [ -s "$(_rex_state)/.sweep-closed" ] && [ ! -e "$marker.warned" ] || { sp_teardown; return 1; }
  printf '%s\n' 2000003600 > "$SP_FX/now"
  _rx rex_sweep_notice && _rx rex_sweep_notice && [ -s "$marker.warned" ] &&
    jq -es --arg m "$marker" '([.[] | select(.to == "root" and .kind == "blocked" and
      (.message | contains($m) and contains("workspace") and contains("remove") and contains("launch widget-lead again")))] | length == 1)
      and ([.[] | select(.notice == "session" and (.happened | contains("S1")))] | length == 1)' "$mb" >/dev/null \
    || { echo 'the root escalation and the closed-session notice must each arrive once'; sp_teardown; return 1; }
  sp_teardown
}

test_steward_stale_launch_mails_second_workspace() {
  local marker
  _rx_stale || { sp_teardown; return 1; }
  _rx rex_sweep_notice || { sp_teardown; return 1; }
  grep -q 'widget-lead' "$CEL_INBOX_DIR/beta.jsonl" && ! grep -q widget-lead "$CEL_INBOX_DIR/alpha.jsonl" 2>/dev/null \
    || { sp_teardown; return 1; }
  sp_teardown
}

test_steward_stale_launch_retries_both_notices_after_lookup_failure() {
  local marker out
  _rx_stale || { sp_teardown; return 1; }
  _rex_sweep_note alpha gadget S1
  mv "$SP_FX/beta/workspace.yaml" "$SP_FX/saved"
  out="$(_rx rex_sweep_notice 2>&1)"
  [[ "$out" == *'workspace'*widget-lead* && -s "$(_rex_state)/.sweep-closed" && ! -e "$marker.warned" ]] || { echo "$out"; sp_teardown; return 1; }
  mv "$SP_FX/saved" "$SP_FX/beta/workspace.yaml"
  _rx rex_sweep_notice && grep -q 'widget-lead' "$CEL_INBOX_DIR/beta.jsonl" && grep -q S1 "$CEL_INBOX_DIR/alpha.jsonl" || { sp_teardown; return 1; }
  sp_teardown
}

# THE OWNER IS TOLD ONCE OF EACH EMPTY PRODUCT SESSION A TICK CLOSED, though his Rex app
# is connected to every session. The sweep closes alpha's empty widget session (a record
# names it, no window is in it) and keeps gadget's, which holds a terminal no receipt
# explains; the steward's rex_sweep_notice step then files one routine `session` notice
# naming widget's session, and its next run files nothing. A sweep that closes nothing
# leaves the step nothing to say.
test_steward_tells_the_owner_once_of_each_empty_product_session_the_sweep_closed() {
  _rx_box || { sp_teardown; return 1; }
  export CEL_REX_BIN="$CEL_ROOT/tests/lib/fake-rex" FAKE_REX_DIR="$SP_FX/fake-rex"
  source "$CEL_ROOT/lib/run.sh"
  local S K W lines note
  S="$("$CEL_REX_BIN" new widget --cwd "$SP_FX" --window w -- sleep 300 | jq -r .session_id)"
  W="$(jq -r --arg s "$S" '.sessions[] | select(.session_id == $s) | .windows[0].window_id' "$FAKE_REX_DIR/state.json")"
  "$CEL_REX_BIN" window close -s "$S" "$W" >/dev/null
  K="$("$CEL_REX_BIN" new gadget --cwd "$SP_FX" --window term -- sleep 300 | jq -r .session_id)"
  rex_product_session_write alpha widget "$S" widget created
  rex_product_session_write alpha gadget "$K" gadget created
  _rex_sweep_sessions >/dev/null 2>&1
  jq -e --arg s "$S" 'any(.sessions[]; .session_id == $s)' "$FAKE_REX_DIR/state.json" >/dev/null \
    && { echo 'fixture: the sweep kept the empty session'; sp_teardown; return 1; }
  jq -e --arg s "$K" 'any(.sessions[]; .session_id == $s)' "$FAKE_REX_DIR/state.json" >/dev/null \
    || { echo 'fixture: the sweep closed the session holding a terminal'; sp_teardown; return 1; }
  _rx rex_sweep_notice >/dev/null 2>&1 || { echo 'the notice step failed'; sp_teardown; return 1; }
  note="$(jq -sc '[.[] | select(.notice == "session")]' "$CEL_INBOX_DIR/alpha.jsonl" 2>/dev/null)"
  assert_eq "$(jq -c '[length, .[0].kind, .[0].routine, .[0].asker, .[0].group_key, (.[0].options | length), .[0].title]' <<<"$note")" \
    '[1,"decision",true,"steward","rex-sweep",0,"closed the empty Rex session of widget"]' || { echo "$note"; sp_teardown; return 1; }
  assert_contains "$(jq -r '.[0].happened' <<<"$note")" "$S (product widget)" || { echo "$note"; sp_teardown; return 1; }
  case "$(jq -r '.[0].happened' <<<"$note")" in *"$K"*) echo "the kept session was named: $note"; sp_teardown; return 1 ;; esac
  # told once: the next run, and a sweep that closes nothing, file nothing more
  lines="$(wc -l < "$CEL_INBOX_DIR/alpha.jsonl")"
  _rx rex_sweep_notice >/dev/null 2>&1 || { echo 'the second notice step failed'; sp_teardown; return 1; }
  _rex_sweep_sessions >/dev/null 2>&1
  _rx rex_sweep_notice >/dev/null 2>&1 || { echo 'the third notice step failed'; sp_teardown; return 1; }
  assert_eq "$(wc -l < "$CEL_INBOX_DIR/alpha.jsonl")" "$lines" || { echo 'a later tick said more:'; cat "$CEL_INBOX_DIR/alpha.jsonl"; sp_teardown; return 1; }
  for p in $(jq -r '.pids[]?' "$FAKE_REX_DIR/state.json" 2>/dev/null); do kill "$p" 2>/dev/null || true; done
  sp_teardown
}
