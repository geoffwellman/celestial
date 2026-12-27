# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/rt.sh"   # cmd_inbox: what the steward left in the mailbox
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"
# The last commit whose mail and small steps were bash.
SP_BASE=d383f8c413a572f579c14df49537b038cf7a1429

# THE MAIL AND SMALL STEPS (rust/crates/cel-steward/src/steps/mailbox.rs,
# subs.rs, small.rs), run as `cel steward --step <name>` against a fixture
# box and compared with the bash step functions they replaced
# (tests/lib/steward-parity.sh): exit status, stdout, stderr, every mailbox
# and the state files. What other bash decides is a fixture here, through the
# bridge's suite seam (CEL_BRIDGE_TEST_STUBS); the herdr, git and setsid the
# steps run are the test's own on PATH.
_m_box() {
  sp_setup || return 1
  unset CEL_UPDATE_DIR CEL_SAMPLES_FILE CEL_SAMPLES_KEEP CEL_FLEET_CACHE_SECS CEL_STEWARD_BOX_WINDOW \
    CEL_ROOT_UNREAD_SECS CEL_SUB_WARN_PCT CEL_MANIFEST
  export CEL_AFK_STATE="$SP_FX/afk" CEL_ORCH_SESSIONS="$SP_FX/orch-sessions.json"
  mkdir -p "$SP_FX/alpha" "$SP_FX/beta"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$SP_FX" "$SP_FX" > "$CEL_REGISTRY"
  printf 'name: alpha\n' > "$SP_FX/alpha/workspace.yaml"
  printf 'name: beta\n' > "$SP_FX/beta/workspace.yaml"
  # the stored quota reading's refresh is other bash (lib/quota.sh): it starts a
  # read of the providers, so here it is a no-op. Its own test is in steward.test.sh.
  printf 'quota_refresh_behind() { :; }\n' >> "$SP_STUBS"
  # herdr: the roster as the parity box answers it; workspaces and panes
  # from $SP_FX/herdr-ws.json and herdr-panes.<id>.json, failing without them
  cat > "$T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "agent list") if [ -f "$SP_ROSTER" ]; then cat "$SP_ROSTER"; else echo '{"result":{"agents":[]}}'; fi ;;
  "workspace list") cat "$SP_FX/herdr-ws.json" 2>/dev/null || exit 1 ;;
  "pane list") cat "$SP_FX/herdr-panes.$4.json" 2>/dev/null || exit 1 ;;
  *) echo '{}' ;;
esac
SH
}
_m_send() { # <ws> <to> <kind> <fp> <message> [from]
  cmd_inbox send "$2" "$5" --from "${6:-steward}" --workspace "$1" --kind "$3" ${4:+--fp "$4"} >/dev/null 2>&1
}
_m_iso() { date -u -d "@$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ; } # <seconds from now>
_m_same() { local c; for c in "$@"; do sp_same "$c" || return 1; done; }

# --- clear_dead_panes ----------------------------------------------------------
test_clear_dead_panes_rust_matches_the_bash() {
  _m_box || { sp_teardown; return 1; }
  printf '{"result":{"workspaces":[{"workspace_id":"w"},{"workspace_id":null},{"workspace_id":"v"}]}}\n' > "$SP_FX/herdr-ws.json"
  printf '{"result":{"panes":[{"pane_id":"w:alive"}]}}\n' > "$SP_FX/herdr-panes.w.json"
  printf '{"result":{"panes":[{"pane_id":"v:1"},{"pane_id":""}]}}\n' > "$SP_FX/herdr-panes.v.json"
  _m_send alpha root blocked stall-1 "STALLED WORKER WG-1 (w:alive): nothing written for 40m"
  _m_send alpha root blocked stall-2 "STALLED WORKER WG-2 (w:gone): nothing written for 40m"
  _m_send alpha root blocked stall-3 "STALLED WORKER WG-3 (rex/widget-orch): nothing written for 40m"
  _m_send alpha root blocked stall-4 "STALLED WORKER WG-4 (w:gone): said by someone else" widget-orch
  _m_send alpha root blocked stall-5 "STALLED WORKER WG-5 without a pane"
  _m_send alpha root status "" "STALLED WORKER WG-6 (w:gone): a status line is not open"
  _m_send beta root blocked stall-7 "STALLED WORKER WG-7 (v:2): gone too"
  _m_send beta root blocked stall-8 "STALLED WORKER WG-8 (v:1): alive"
  sp_save; sp_case dead clear_dead_panes
  sp_save; sp_case again clear_dead_panes
  sp_restore; rm -f "$SP_FX/herdr-ws.json"
  _m_send alpha root blocked stall-9 "STALLED WORKER WG-9 (w:gone): herdr is down"
  sp_save; sp_case unreachable clear_dead_panes
  _m_same dead again unreachable || { sp_teardown; return 1; }
  assert_contains "$(sp_got dead out)" "alpha: cleared - pane gone" || { sp_teardown; return 1; }
  assert_contains "$(sp_got dead out)" "beta: cleared - pane gone" || { sp_teardown; return 1; }
  assert_eq "$(grep -c '"kind":"resolution"' <<<"$(sp_got dead mail)")" 2 || { sp_teardown; return 1; }
  assert_eq "$(grep -c 'cleared: pane gone' <<<"$(sp_got unreachable mail)")" 2 || { sp_teardown; return 1; }
  sp_teardown
}

# --- root_unread ---------------------------------------------------------------
test_root_unread_rust_matches_the_bash() {
  _m_box || { sp_teardown; return 1; }
  local old; old="$(date -Is -d '2 hours ago')"
  printf '%s\n' \
    "$(jq -nc --arg ts "$old" '{id:"100", ts:$ts, to:"root", from:"widget-orch", kind:"escalation", message:"the reviewer pane has been dead for two days"}')" \
    "$(jq -nc --arg ts "$old" '{id:"101", ts:$ts, to:"root", from:"widget-orch", kind:"status", message:"ABC-9 gate green"}')" \
    "$(jq -nc --arg ts "$(date -Is -d '3 hours ago')" '{id:"102", ts:$ts, to:"root", from:"gadget-orch", kind:"decision", message:"which way"}')" \
    > "$CEL_INBOX_DIR/alpha.jsonl"
  # beta: an escalation inside the hour - waiting, but not yet news
  jq -nc --arg ts "$(date -Is -d '10 minutes ago')" '{id:"200", ts:$ts, to:"root", from:"x-orch", kind:"blocked", message:"new"}' \
    > "$CEL_INBOX_DIR/beta.jsonl"
  sp_save; sp_case nobody root_unread
  sp_save; sp_case nobody_again root_unread
  sp_restore; printf '{"result":{"agents":[{"name":"core"}]}}\n' > "$SP_ROSTER"
  sp_save; sp_case reader root_unread
  sp_restore; rm -f "$SP_ROSTER"
  printf '9999999999999999999' > "$CEL_INBOX_DIR/alpha.root.cursor"
  sp_save; sp_case read root_unread
  sp_restore; rm -f "$CEL_INBOX_DIR/alpha.root.cursor"; printf 'not json\n' >> "$CEL_INBOX_DIR/alpha.jsonl"
  sp_save; sp_case corrupt root_unread
  sp_restore; sed -i '$d' "$CEL_INBOX_DIR/alpha.jsonl"; printf 'not json\n' > "$SP_ROSTER"
  sp_save; sp_case no_roster root_unread
  _m_same nobody nobody_again reader read corrupt || { sp_teardown; return 1; }
  # THE ONE INTENDED DIFFERENCE: a roster that cannot be read says nothing
  # about that workspace this tick. The bash meant to skip it, but its
  # `reader="$(...)"; rc=$?` under errexit ended the tick with exit 2.
  assert_eq "$(cat "$T/old.r/no_roster/rc")" 2 || { sp_teardown; return 1; }
  assert_eq "$(sp_got no_roster rc)" 0 || { sp_teardown; return 1; }
  assert_eq "$(sp_got no_roster mail)" "$(cat "$T/old.r/no_roster/mail")" || { sp_teardown; return 1; }
  assert_contains "$(sp_got nobody mail)" "2 unread escalation(s)/decision(s) in alpha addressed to root and nobody is reading that mailbox - oldest is 120m old, from gadget-orch" || { sp_teardown; return 1; }
  assert_contains "$(sp_got reader out)" "core is reading root's mail in alpha again" || { sp_teardown; return 1; }
  assert_contains "$(sp_got read out)" "root's mail in alpha has been read" || { sp_teardown; return 1; }
  assert_contains "$(sp_got corrupt out)" "root's mailbox $CEL_INBOX_DIR/alpha.jsonl is corrupt" || { sp_teardown; return 1; }
  sp_teardown
}

# --- afk_sweep -----------------------------------------------------------------
test_afk_sweep_rust_matches_the_bash() {
  _m_box || { sp_teardown; return 1; }
  mkdir -p "$CEL_AFK_STATE"
  printf '{"on":true,"reason":"asleep","until":"2020-01-01T00:00:00Z","until_epoch":1577836800}\n' > "$CEL_AFK_STATE/state.json"
  sp_save; sp_case expired afk_sweep
  sp_save; sp_case expired_again afk_sweep
  sp_restore; printf '{"on":true,"until_text":"+8h","until_epoch":1577836800}\n' > "$CEL_AFK_STATE/state.json"
  sp_save; sp_case text afk_sweep
  sp_restore; printf '{"on":false,"until":"2020-01-01T00:00:00Z","until_epoch":1577836800}\n' > "$CEL_AFK_STATE/state.json"
  sp_save; sp_case off afk_sweep
  sp_restore; printf '{"on":true,"until_epoch":"soon"}\n' > "$CEL_AFK_STATE/state.json"
  sp_save; sp_case odd afk_sweep
  _m_same expired expired_again text off odd || { sp_teardown; return 1; }
  assert_contains "$(sp_got expired out)" "AFK expired at 2020-01-01T00:00:00Z and is still on" || { sp_teardown; return 1; }
  assert_eq "$(grep -c '"fp":"afk-expired"' <<<"$(sp_got expired mail)")" 2 || { sp_teardown; return 1; }
  assert_contains "$(sp_got text out)" "AFK expired at +8h" || { sp_teardown; return 1; }
  assert_contains "$(sp_got off out)" "cleared - AFK is no longer expired-and-on" || { sp_teardown; return 1; }
  sp_teardown
}

# --- subscriptions -------------------------------------------------------------
_m_usage() { # <account> <used-pct|null> <seconds-to-reset> [extra window fields]
  jq -nc --arg a "$1" --argjson u "$2" --arg r "$(_m_iso "$3")" --argjson x "${4:-{\}}" \
    '{provider: "claude", account: $a, label: ($a + "@alpha.test"), source: "direct",
      windows: [({name: "5h", scope: null, used_pct: $u, resets_at: $r} + $x)],
      extra: {state: "enabled", reason: ""}}' > "$SP_FX/usage.$1.json"
}
test_subscriptions_rust_matches_the_bash() {
  _m_box || { sp_teardown; return 1; }
  cat >> "$SP_STUBS" <<'EOF'
_subscription_accounts() { cat "$SP_FX/accounts.tsv" 2>/dev/null; }
subscription_usage() { cat "$SP_FX/usage.$3.json" 2>/dev/null; }
EOF
  printf 'claude\ta1\tt1\nclaude\ta2\tt2\nclaude\ta3\tt3\nclaude\ta4\tt4\nclaude\ta5\tt5\n\nclaude\tnone\tt6\n' > "$SP_FX/accounts.tsv"
  _m_usage a1 85 7200
  _m_usage a2 100 90000
  _m_usage a3 100 7200 "{\"stale\":true,\"read_at\":\"$(_m_iso -600)\"}"
  _m_usage a4 null 7200
  _m_usage a5 40 7200
  sp_save; sp_case first subscriptions
  sp_save; sp_case again subscriptions
  sp_restore; _m_usage a1 40 7200; _m_usage a2 62.5 90000
  sp_save; sp_case drop subscriptions
  # a4's open item quoted a reset now past: it comes down with no number
  sp_restore; _m_send alpha root status sub-claude-a4 "steward: the claude subscription a4 is at 90%"
  printf 'cite-sub-claude-a4 %s 5h\nsub-claude-a4 %s\n' "$(( $(date +%s) - 60 ))" "$(date +%s)" >> "$CEL_STEWARD_STATE"
  sp_save; sp_case passed subscriptions
  sp_restore; export CEL_SUB_WARN_PCT=30
  sp_save; sp_case lower_line subscriptions
  _m_same first again drop passed lower_line || { sp_teardown; return 1; }
  assert_contains "$(sp_got first mail)" "steward: the claude subscription a1 is at 85% of its 5h window, resetting at" || { sp_teardown; return 1; }
  assert_contains "$(sp_got first mail)" "steward: the claude subscription a2 has spent its 5h window (100%). Delegations routed there will refuse" || { sp_teardown; return 1; }
  assert_contains "$(sp_got first mail)" "a3 has spent its 5h window (100%, last known reading at" || { sp_teardown; return 1; }
  assert_contains "$(sp_got first state)" "cite-sub-claude-a2" || { sp_teardown; return 1; }
  assert_contains "$(sp_got drop out)" "claude a1 is back to 40% of its 5h window" || { sp_teardown; return 1; }
  assert_contains "$(sp_got passed out)" "claude a4: 5h reset, no fresh reading - the window it warned about is over" || { sp_teardown; return 1; }
  # THE ONE INTENDED DIFFERENCE: with gateway.pools set, a full pool is
  # an item of its own on the native side only. Every account's item, line
  # and state is still exactly the bash step's; with no pools set (every case
  # above, quota_pools answering null) nothing differs at all.
  sp_restore
  printf 'quota_pools() { cat "$SP_FX/pools.json"; }\n' >> "$SP_STUBS"
  jq -nc --arg r "$(date -u -d "@$(( $(date +%s) + 7200 ))" +%Y-%m-%dT%H:%M:%SZ)" \
    '[{name: "work", state: "full", usable: 2, resets_at: $r,
       out: [{account: "a1b2c3", why: "5h 100%"}, {account: "d4e5f6", why: "cooling"}], unusable: []},
      {name: "personal", state: "free", usable: 1, resets_at: null, out: [], unusable: []}]' > "$SP_FX/pools.json"
  sp_save; sp_case pools subscriptions
  local s
  for s in rc out err mail state; do
    assert_eq "$s: $(grep -v 'pool work\|pool-work' "$T/new.r/pools/$s")" "$s: $(cat "$T/old.r/pools/$s")" || { sp_teardown; return 1; }
  done
  assert_contains "$(sp_got pools mail)" '"fp":"pool-work"' || { sp_teardown; return 1; }
  assert_contains "$(sp_got pools mail)" "steward: pool work is full - every usable account in it is spent or cooling (a1b2c3 5h 100%, d4e5f6 cooling). Agents on it are refused until it resets at" || { sp_teardown; return 1; }
  assert_contains "$(sp_got pools state)" "cite-pool-work" || { sp_teardown; return 1; }
  case "$(sp_got pools mail)" in *pool-personal*) echo "a pool with room raised an item"; sp_teardown; return 1 ;; esac
  sp_teardown
}

# --- usage_pace ----------------------------------------------------------------
_m_subs() { # <ana-pct> <seconds-to-reset> [unread]
  jq -nc --argjson u "$1" --arg r "$(_m_iso "$2")" --arg o "$(_m_iso -54000)" --arg unread "${3:-}" \
    '[{provider: "claude", account: "ant-ana", label: "ana@alpha.test", source: "omp",
       windows: [{name: "7d", scope: null, used_pct: $u, resets_at: $r},
                 {name: "5h", scope: null, used_pct: 3, resets_at: $r}]},
      {provider: "claude", account: "ant-ben", label: "ben@alpha.test", source: "omp",
       windows: [{name: "7d", scope: null, used_pct: 10, resets_at: $r}]}]
     | if $unread == "" then . else
         .[1] |= (.windows = [{name: "7d", scope: null, used_pct: 73, resets_at: $r, stale: true, read_at: $o}]
                  | .extra = {state: "needs_login", reason: "needs login: cel gateway login claude"}) end' > "$SP_FX/subs.json"
}
test_usage_pace_rust_matches_the_bash() {
  _m_box || { sp_teardown; return 1; }
  printf 'subscription_list() { cat "$SP_FX/subs.json" 2>/dev/null; }\n' > "$SP_STUBS"
  _m_subs 80 172800
  sp_save; sp_case risk usage_pace
  sp_save; sp_case risk_again usage_pace
  sp_restore; _m_subs 20 172800 unread
  sp_save; sp_case unread usage_pace
  sp_restore; _m_subs 20 172800
  sp_save; sp_case calm usage_pace
  sp_restore; _m_subs 97 600; export CEL_STEWARD_WINDOW=0
  sp_save; sp_case raised usage_pace
  sp_restore; printf '[]\n' > "$SP_FX/subs.json"
  printf 'cite-usage-pace %s -\n' "$(( $(date +%s) - 60 ))" >> "$CEL_STEWARD_STATE"
  sp_save; sp_case empty_passed usage_pace
  _m_same risk risk_again unread calm raised empty_passed || { sp_teardown; return 1; }
  assert_contains "$(sp_got risk mail)" "on this week's pace an account hits its cap before it resets - ana@alpha.test (claude 7d" || { sp_teardown; return 1; }
  assert_contains "$(sp_got unread out)" "usage not read: ben@alpha.test (claude) not read since" || { sp_teardown; return 1; }
  assert_contains "$(sp_got calm out)" "no account is on pace to hit its cap" || { sp_teardown; return 1; }
  assert_contains "$(sp_got raised state)" "cite-usage-pace" || { sp_teardown; return 1; }
  assert_contains "$(sp_got empty_passed out)" "the window it named has reset, with no fresh reading since" || { sp_teardown; return 1; }
  sp_teardown
}

# --- update_check --------------------------------------------------------------
test_update_check_rust_matches_the_bash() {
  _m_box || { sp_teardown; return 1; }
  export SP_EXTRA="$XDG_DATA_HOME/cel/update/available $SP_FX/git.log"
  cat >> "$SP_STUBS" <<'EOF'
cel_version() { printf '0.5.0'; }
cel_latest_remote_version() { cat "$SP_FX/latest" 2>/dev/null; }
cel_commits_behind_main() { cat "$SP_FX/behind"; }
cel_build_sha() { printf 'abc1234'; }
cel_build_line() { printf 'v0.5.0 (abc1234, main)'; }
EOF
  # a fetch is recorded, never made
  cat > "$T/bin/git" <<'SH'
#!/usr/bin/env bash
case " $* " in *" fetch -q origin main "*) echo "fetch origin main" >> "$SP_FX/git.log"; exit 0 ;; esac
exec /usr/bin/git "$@"
SH
  chmod +x "$T/bin/git"
  printf '0.6.0\n' > "$SP_FX/latest"
  sp_save; sp_case newer update_check
  # origin could not be asked (an empty answer, lib/version.sh): the marker stays as it is. The bash step failed here,
  # as the read itself did, so this case is the Rust step's alone
  : > "$SP_FX/latest"
  sp_save; sp_new "$T/new.r/unread" update_check
  assert_contains "$(sp_got unread state)" "0.6.0" || { echo "an unread release took the marker down"; sp_teardown; return 1; }
  assert_eq "$(sp_got unread rc)" "$(sp_got newer rc)" || { sp_teardown; return 1; }
  # from where the newer release left the box: its marker comes down
  printf '0.5.0\n' > "$SP_FX/latest"
  sp_save; sp_case same update_check
  sp_restore; printf 'update:\n  channel: main\n' > "$CEL_CONFIG_FILE"; printf '3\n' > "$SP_FX/behind"
  sp_save; sp_case behind update_check
  printf '0\n' > "$SP_FX/behind"
  sp_save; sp_case level update_check
  _m_same newer same behind level || { sp_teardown; return 1; }
  assert_contains "$(sp_got newer out)" "celestial v0.6.0 is out (installed v0.5.0)" || { sp_teardown; return 1; }
  assert_contains "$(sp_got newer state)" "0.6.0" || { sp_teardown; return 1; }
  # the marker comes down once the box is current, on either channel
  if grep -q '^== available$' <<<"$(sp_got same state)"; then echo "marker survived a current box"; sp_teardown; return 1; fi
  if grep -q 'main+' <<<"$(sp_got level state)"; then echo "marker survived a box level with main"; sp_teardown; return 1; fi
  assert_contains "$(sp_got behind state)" "main+3 abc1234" || { sp_teardown; return 1; }
  assert_contains "$(sp_got behind state)" "fetch origin main" || { sp_teardown; return 1; }
  assert_contains "$(sp_got behind mail)" "3 new commits on celestial main since your build (abc1234)" || { sp_teardown; return 1; }
  # said once per workspace, as a status line: nobody has to answer it
  assert_eq "$(grep -F 'new commits on celestial main' <<<"$(sp_got behind mail)" | jq -r .kind | sort | uniq -c | tr -s ' ')" " 2 status" || { sp_teardown; return 1; }
  assert_contains "$(sp_got level out)" "celestial is level with main again" || { sp_teardown; return 1; }
  sp_teardown
}

# --- sample --------------------------------------------------------------------
test_sample_rust_matches_the_bash() {
  _m_box || { sp_teardown; return 1; }
  local f="$XDG_DATA_HOME/cel/samples.jsonl"
  export SP_EXTRA="$f" CEL_SAMPLES_KEEP=3
  mkdir -p "${f%/*}"
  printf '{"ts":"a","load":1,"mem_pct":1,"swap_pct":1,"panes":[]}\n%.0s' 1 2 3 > "$f"
  printf '{"result":{"agents":[{"name":"w-orch","cwd":"/w","agent_status":"idle"},{"cwd":"/x y","agent_status":"working"},{"name":"n"}]}}\n' > "$SP_ROSTER"
  sp_save; sp_case ring sample
  sp_restore; rm -f "$SP_ROSTER"
  sp_save; sp_case empty_roster sample
  sp_restore; printf 'not json\n' > "$SP_ROSTER"
  sp_save; sp_case no_roster sample
  _m_same ring empty_roster no_roster || { sp_teardown; return 1; }
  assert_eq "$(sp_got ring state | grep -c '"ts":"string"')" 3 || { sp_teardown; return 1; }
  assert_contains "$(sp_got ring state)" '"panes":[{"cwd":"/w","status":"idle"},{"cwd":"/x y","status":"working"},{"cwd":null,"status":null}]' || { sp_teardown; return 1; }
  assert_contains "$(sp_got ring state)" '"load":"number","mem_pct":"number","swap_pct":"number"' || { sp_teardown; return 1; }
  sp_teardown
}

# --- yaml_warm -----------------------------------------------------------------
test_yaml_warm_rust_matches_the_bash() {
  _m_box || { sp_teardown; return 1; }
  export CEL_MANIFEST="$SP_FX/manifest.yaml"
  printf 'agents: {}\n' > "$CEL_MANIFEST"
  printf 'products: []\n' > "$SP_FX/alpha/workspace.local.yaml"
  # every conversion is logged, the real one still made
  cat >> "$SP_STUBS" <<'EOF'
eval "$(declare -f _yaml_json | sed '1s/_yaml_json/_sp_yaml_json/')"
_yaml_json() { printf '%s\n' "${1#"$SP_FX"/}" >> "$SP_FX/steward/yaml.log"; _sp_yaml_json "$@"; }
EOF
  sp_save; sp_case warm yaml_warm
  sp_restore; rm -f "$CEL_MANIFEST"
  sp_save; sp_case no_manifest yaml_warm
  _m_same warm no_manifest || { sp_teardown; return 1; }
  assert_contains "$(sp_got warm state)" "alpha/workspace.local.yaml" || { sp_teardown; return 1; }
  assert_contains "$(sp_got warm state)" "manifest.yaml" || { sp_teardown; return 1; }
  sp_teardown
}

# --- box -----------------------------------------------------------------------
test_box_rust_matches_the_bash() {
  _m_box || { sp_teardown; return 1; }
  printf '%s\n' 'box_sweep() { BOX_FREED_DOCKER=1500 BOX_FREED_CACHES=2000000 BOX_FREED_OURS=7; c_ok "box: swept (fixture)"; return "$(cat "$SP_FX/box.rc" 2>/dev/null || echo 0)"; }' > "$SP_STUBS"
  sp_save; sp_case first box
  sp_save; sp_case inside box
  sp_restore; export CEL_STEWARD_BOX_WINDOW=0; echo 1 > "$SP_FX/box.rc"
  sp_save; sp_case again box
  _m_same first inside again || { sp_teardown; return 1; }
  assert_contains "$(sp_got first out)" "box: 2.0 MB freed this sweep, 2.0 MB since this state file began" || { sp_teardown; return 1; }
  assert_eq "$(sp_got inside out)" "" || { sp_teardown; return 1; }
  assert_contains "$(sp_got again state)" "box-freed-bytes 4003014" || { sp_teardown; return 1; }
  sp_teardown
}

# --- sessions_note_roster ------------------------------------------------------
test_sessions_note_roster_rust_matches_the_bash() {
  _m_box || { sp_teardown; return 1; }
  export SP_EXTRA="$CEL_ORCH_SESSIONS"
  printf '{"/old":{"session":"s0","runtime":"omp"}}\n' > "$CEL_ORCH_SESSIONS"
  printf '%s\n' '{"result":{"agents":[
    {"name":"w-orch","cwd":"/w","agent_session":{"value":"s1"},"agent":"omp"},
    {"name":"w-lead","cwd":"/l","agent_session":{"value":""}},
    {"name":"core","cwd":"/c","agent_session":{"value":"s3"}},
    {"name":"g-lead","cwd":"/g","agent_session":{"value":"s4"},"agent":"pi"},
    {"name":"worker","cwd":"/x","agent_session":{"value":"s5"}}]}}' > "$SP_ROSTER"
  sp_save; sp_case note sessions_note_roster
  sp_restore; rm -f "$SP_ROSTER"
  sp_save; sp_case empty sessions_note_roster
  _m_same note empty || { sp_teardown; return 1; }
  assert_contains "$(sp_got note state)" '"/w":{"session":"s1","runtime":"omp"}' || { sp_teardown; return 1; }
  assert_contains "$(sp_got note state)" '"/g":{"session":"s4","runtime":"pi"}' || { sp_teardown; return 1; }
  sp_teardown
}

# A record that already holds the roster's rows is not written (b281): the held
# case is what the bash writes, byte for byte, and the step leaves the record's
# file as it is (a write replaces the file: its inode would change). Each other
# input, moved alone, is written as the bash writes it. A roster that cannot be
# read writes nothing and keeps the record.
test_sessions_note_roster_writes_only_the_rows_its_record_lacks() {
  _m_box || { sp_teardown; return 1; }
  export SP_EXTRA="$CEL_ORCH_SESSIONS"
  printf '%s\n' '{"result":{"agents":[
    {"name":"w-orch","cwd":"/w","agent_session":{"value":"s1"},"agent":"omp"},
    {"name":"g-lead","cwd":"/g","agent_session":{"value":"s4"},"agent":"pi"}]}}' > "$SP_ROSTER"
  jq -cn '{"/w":{session:"s1",runtime:"omp"},"/g":{session:"s4",runtime:"pi"}}' > "$CEL_ORCH_SESSIONS"
  sp_save; sp_case held sessions_note_roster
  sp_restore
  # the bridge asks the record through these stubs: every write and forget is logged, so "not written" is what the step did,
  # not what the file ended up holding (a rewrite of the same bytes leaves no trace in the file)
  local calls="$T/record-calls" stubs="$T/record-stubs.sh"
  { echo "_run_sessions_record() { echo \"record \$*\" >> '$calls'; }"; echo "_run_sessions_forget() { echo \"forget \$*\" >> '$calls'; }"; } > "$stubs"
  : > "$calls"
  CEL_BRIDGE_TEST_STUBS="$stubs" "$CEL_ROOT/bin/cel" steward --step sessions_note_roster >/dev/null 2>&1
  assert_eq "$(cat "$calls")" "" || { echo "a held record was asked to write: $(cat "$calls")"; sp_teardown; return 1; }
  jq -cn '{"/w":{session:"s0",runtime:"omp"},"/g":{session:"s4",runtime:"pi"}}' > "$CEL_ORCH_SESSIONS"
  sp_save; sp_case session_changed sessions_note_roster
  sp_restore; jq -cn '{"/w":{session:"s1",runtime:"claude"},"/g":{session:"s4",runtime:"pi"}}' > "$CEL_ORCH_SESSIONS"
  sp_save; sp_case runtime_changed sessions_note_roster
  sp_restore; printf 'not json\n' > "$CEL_ORCH_SESSIONS"
  sp_save; sp_case record_unreadable sessions_note_roster
  _m_same held session_changed runtime_changed record_unreadable || { sp_teardown; return 1; }
  assert_contains "$(sp_got session_changed state)" '"/w":{"session":"s1","runtime":"omp"}' || { sp_teardown; return 1; }
  assert_contains "$(sp_got runtime_changed state)" '"/w":{"session":"s1","runtime":"omp"}' || { sp_teardown; return 1; }
  assert_contains "$(sp_got record_unreadable state)" '"/w":{"session":"s1","runtime":"omp"}' || { sp_teardown; return 1; }
  sp_restore; printf '{' > "$SP_ROSTER"; jq -cn '{"/w":{session:"s0",runtime:"omp"}}' > "$CEL_ORCH_SESSIONS"
  : > "$calls"
  CEL_BRIDGE_TEST_STUBS="$stubs" "$CEL_ROOT/bin/cel" steward --step sessions_note_roster >/dev/null 2>&1
  assert_eq "$(cat "$calls")" "" || { echo "an unreadable roster was asked to write: $(cat "$calls")"; sp_teardown; return 1; }
  printf '%s\n' '{"result":{"agents":[
    {"name":"w-orch","cwd":"/w","agent_session":{"value":"s1"},"agent":"omp"},
    {"name":"g-lead","cwd":"/g","agent_session":{"value":"s4"},"agent":"pi"}]}}' > "$SP_ROSTER"
  jq -cn '{"/w":{session:"s0",runtime:"omp"},"/g":{session:"s4",runtime:"pi"}}' > "$CEL_ORCH_SESSIONS"
  : > "$calls"
  CEL_BRIDGE_TEST_STUBS="$stubs" "$CEL_ROOT/bin/cel" steward --step sessions_note_roster >/dev/null 2>&1
  assert_contains "$(cat "$calls")" "record /w s1 omp" || { echo "the changed row was not asked (positive control): $(cat "$calls")"; sp_teardown; return 1; }
  sp_teardown
}

# --- fleet_cache_warm ----------------------------------------------------------
test_fleet_cache_warm_rust_matches_the_bash() {
  _m_box || { sp_teardown; return 1; }
  # the detached refill is recorded, never started: outside the box, as
  # the detached child may write after a side's snapshot
  cat > "$T/bin/setsid" <<'SH'
#!/usr/bin/env bash
printf '%s|%s|%s|%s|<root>|%s|%s|%s\n' "$1" "$2" "$3" "$4" "${6#"$SP_FX"/}" "$7" "$8" >> "${SP_FX%/*}/setsid.log"
SH
  chmod +x "$T/bin/setsid"
  local c="$CEL_CACHE/fleet.json"
  sp_save; sp_case cold fleet_cache_warm
  sp_restore; printf '{"workspaces":[]}\n' > "$c"
  sp_save; sp_case young fleet_cache_warm
  sp_restore; touch -d '-5 minutes' "$c"
  sp_save; sp_case stale fleet_cache_warm
  sp_restore; printf '{"workspaces":{}}\n' > "$c"
  sp_save; sp_case not_a_board fleet_cache_warm
  sp_restore; rm -f "$c"; export CEL_FLEET_CACHE_SECS=0
  sp_save; sp_case off fleet_cache_warm
  sp_restore; printf 'fleet:\n  cache_secs: 600\n' > "$CEL_CONFIG_FILE"; unset CEL_FLEET_CACHE_SECS
  sp_save; sp_case configured fleet_cache_warm
  _m_same cold young stale not_a_board off configured || { sp_teardown; return 1; }
  sleep 1
  # cold, stale, not_a_board and configured spawn one refill a side; young and off none
  assert_eq "$(grep -c '|30$' "$T/setsid.log")" 6 || { sp_teardown; return 1; }
  assert_eq "$(grep -c '|600$' "$T/setsid.log")" 2 || { sp_teardown; return 1; }
  assert_contains "$(cat "$T/setsid.log")" 'bash|-c|. "$1/lib/common.sh"; . "$1/lib/fleet.sh"; _fleet_refill "$2" "$3" "$4"|_|<root>|cache/cel/fleet.json||30' || { sp_teardown; return 1; }
  sp_teardown
}
