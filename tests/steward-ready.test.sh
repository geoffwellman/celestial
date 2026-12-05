# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/workspace.sh"   # ws_repo_pr_owner: who a lane is
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"

# THE READY-TICKET STEP (rust/crates/cel-steward/src/steps/ready.rs), run as
# `cel steward --step ready_tickets` against a fixture box. Linear is a curl
# on PATH answering $SP_FX/nodes (or nodes.<team>) and recording every
# request in $SP_FX/requests; the remote's branches are a git on PATH whose
# `ls-remote` answers $SP_FX/heads.<repo>, counts its calls in $SP_FX/lsr and
# fails the n-th when $SP_FX/lsr.fail.<n> exists. The workspace is
# _orch_fixture's (tests/steward.test.sh): bundle (auto) owns widget (WG),
# lone (manual) owns gadget (OT).
_ready_box() {
  sp_setup || return 1
  local real_git; real_git="$(type -P git)"
  mkdir -p "$SP_FX/alpha/repos/widget" "$SP_FX/alpha/repos/gadget" "$SP_FX/alpha/products/bundle"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$SP_FX" > "$CEL_REGISTRY"
  cat > "$SP_FX/alpha/workspace.yaml" <<YAML
name: alpha
tickets: {system: linear, trigger_state: Ready}
products:
  - {name: bundle, repos: [widget], orchestrator: auto}
  - {name: lone, repos: [gadget], orchestrator: manual}
repos:
  - {name: widget, url: "git@github.com:someone/widget.git", prefix: WG, linear_team: ALPHA}
  - {name: gadget, url: "git@github.com:someone/gadget.git", prefix: OT, linear_team: ALPHA}
YAML
  printf 'LINEAR_API_KEY=fixture-alpha\n' > "$SP_FX/alpha/env.local"
  _nodes '[{"identifier":"WG-1","title":"a thing"}]'
  cat > "$T/bin/curl" <<SH
#!/usr/bin/env bash
fx="$SP_FX" argv="\$*" url="" body=""
while [ \$# -gt 0 ]; do
  case "\$1" in -d) body="\$2"; shift 2 ;; https://*) url="\$1"; shift ;; *) shift ;; esac
done
headers="\$(cat)"
jq -nc --arg url "\$url" --arg argv "\$argv" --arg headers "\$headers" --arg marker "\${CEL_ISOLATION_MARKER-}" \
  --argjson body "\$body" '{url:\$url, argv:\$argv, headers:\$headers, marker:\$marker, body:\$body}' >> "\$fx/requests"
[ ! -f "\$fx/curl.fail" ] || exit 22
team="\$(jq -r .variables.k <<< "\$body")"
n='[]'
if [ -f "\$fx/nodes.\$team" ]; then n="\$(cat "\$fx/nodes.\$team")"; elif [ -f "\$fx/nodes" ]; then n="\$(cat "\$fx/nodes")"; fi
jq -nc --argjson n "\$n" '{data:{issues:{nodes:\$n}}}'
SH
  cat > "$T/bin/git" <<SH
#!/usr/bin/env bash
fx="$SP_FX"
case " \$* " in
  *" ls-remote "*)
    dir=""; [ "\$1" != -C ] || dir="\$2"
    n=\$(( \$(cat "\$fx/lsr" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "\$fx/lsr"; echo "\${dir##*/}" >> "\$fx/lsr.log"
    [ ! -f "\$fx/lsr.fail.\$n" ] || exit 128
    [ ! -f "\$fx/heads.\${dir##*/}" ] || cat "\$fx/heads.\${dir##*/}"
    exit 0 ;;
esac
exec "$real_git" "\$@"
SH
  chmod +x "$T/bin/curl" "$T/bin/git"
  _dead
}
_nodes() { printf '%s\n' "$1" > "$SP_FX/nodes"; }
# The roster: nobody's agent running, or bundle-orch running.
_dead() { printf '%s\n' '{"result":{"agents":[{"name":"core","agent_status":"idle","pane_id":"w:p1"}]}}' > "$SP_ROSTER"; }
_live() { printf '%s\n' '{"result":{"agents":[{"name":"bundle-orch","agent_status":"idle","pane_id":"w:p2"}]}}' > "$SP_ROSTER"; }
_ready() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step ready_tickets 2>/dev/null; }
_mbox() { printf '%s' "$CEL_INBOX_DIR/alpha.jsonl"; }
# Who the steward wrote to, and what, in order (resolutions aside).
_sent() { jq -r 'select(.from == "steward" and .kind != "resolution") | .to' "$(_mbox)" 2>/dev/null; }
_msgs() { jq -r 'select(.from == "steward" and .kind != "resolution") | .message' "$(_mbox)" 2>/dev/null; }
_forget() { sed -i "/^$1 /d" "$CEL_STEWARD_STATE" 2>/dev/null || true; }
_owner_card() { # <ws> <id> <title> <blocks>
  jq -nc --arg id "$2" --arg t "$3" --arg b "$4" \
    '{id: $id, ts: "2026-11-01T00:00:00+00:00", to: "owner", from: "root", kind: "decision", title: $t, message: $t, blocks: $b, asker: "root", options: [], context: "fixture"}' \
    >> "$CEL_INBOX_DIR/$1.jsonl"
}
_root_count() { jq -s '[.[] | select(.from == "steward" and .to == "root")] | length' "$(_mbox)"; }
_root_mail() { jq -r 'select(.to == "root") | .message' "$(_mbox)" 2>/dev/null; }
_fail() { echo "$1"; sp_teardown; return 1; }

# --- credentials: each workspace's own, never another's ---------------------
_ready_two() {
  _ready_box || return 1
  mkdir -p "$SP_FX/beta"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$SP_FX" "$SP_FX" > "$CEL_REGISTRY"
  printf 'name: alpha\ntickets: {system: linear}\nrepos: [{name: widget, linear_team: ALPHA}]\n' > "$SP_FX/alpha/workspace.yaml"
  printf 'name: beta\ntickets: {system: linear}\nrepos: [{name: widget, linear_team: BETA}]\n' > "$SP_FX/beta/workspace.yaml"
  printf 'LINEAR_API_KEY=fixture-alpha\nCEL_ISOLATION_MARKER=alpha\n' > "$SP_FX/alpha/env.local"
  rm -f "$SP_FX/nodes"
  : > "$SP_FX/requests"
}

# alpha's env.local reaches alpha's request and nobody else's: beta's request
# carries the caller's environment, the key rides stdin and never argv.
test_ready_workspaces_do_not_share_credentials() {
  _ready_two || { sp_teardown; return 1; }
  ( unset LINEAR_API_KEY; export CEL_ISOLATION_MARKER=parent; _ready >/dev/null )
  assert_eq "$(jq -sc '[.[] | [.url, .body.variables.k, .headers, .marker]]' "$SP_FX/requests")" \
    '[["https://api.linear.app/graphql","ALPHA","Authorization: fixture-alpha","alpha"]]' || { sp_teardown; return 1; }
  assert_eq "$(jq -s '[.[] | .argv | contains("fixture-alpha")] | any' "$SP_FX/requests")" false || { sp_teardown; return 1; }
  assert_eq "$(jq -r '.body.variables.st' "$SP_FX/requests")" Ready || { sp_teardown; return 1; }
  assert_contains "$(jq -r '.argv' "$SP_FX/requests")" "-sf -m 15 -X POST https://api.linear.app/graphql -H @- -H Content-Type: application/json -d" || { sp_teardown; return 1; }
  # giving beta its own key enables beta, without changing alpha's identity
  printf 'LINEAR_API_KEY=fixture-beta\n' > "$SP_FX/beta/env.local"
  : > "$SP_FX/requests"
  ( unset LINEAR_API_KEY; export CEL_ISOLATION_MARKER=parent; _ready >/dev/null )
  assert_eq "$(jq -sc '[.[] | [.body.variables.k, .headers, .marker]]' "$SP_FX/requests")" \
    '[["ALPHA","Authorization: fixture-alpha","alpha"],["BETA","Authorization: fixture-beta","parent"]]' || { sp_teardown; return 1; }
  assert_eq "$(jq -s '[.[] | .argv | test("fixture-alpha|fixture-beta")] | any' "$SP_FX/requests")" false || { sp_teardown; return 1; }
  sp_teardown
}

test_ready_workspaces_preserve_explicit_caller_credential_fallback() {
  _ready_two || { sp_teardown; return 1; }
  ( export LINEAR_API_KEY=fixture-parent CEL_ISOLATION_MARKER=parent; _ready >/dev/null )
  assert_eq "$(jq -sc '[.[] | [.body.variables.k, .headers, .marker]]' "$SP_FX/requests")" \
    '[["ALPHA","Authorization: fixture-alpha","alpha"],["BETA","Authorization: fixture-parent","parent"]]' || { sp_teardown; return 1; }
  sp_teardown
}

# --- routing --------------------------------------------------------------
test_ready_ticket_goes_to_the_product_orchestrator_that_owns_its_prefix() {
  _ready_box || { sp_teardown; return 1; }
  _live
  local out; out="$(_ready)"
  assert_eq "$(_sent)" "bundle-orch" || { sp_teardown; return 1; }
  assert_contains "$out" "ready ticket WG-1 handed to bundle-orch's inbox" || { sp_teardown; return 1; }
  sp_teardown
}

test_ready_ticket_falls_back_to_root_without_a_live_orchestrator() {
  _ready_box || { sp_teardown; return 1; }
  _ready >/dev/null
  assert_eq "$(_sent)" "root" || { sp_teardown; return 1; }
  sp_teardown
}

test_ready_ticket_with_an_unknown_prefix_goes_to_root() {
  _ready_box || { sp_teardown; return 1; }
  _live; _nodes '[{"identifier":"ABCD-9","title":"a thing"}]'
  _ready >/dev/null
  assert_eq "$(_sent)" "root" || { sp_teardown; return 1; }
  sp_teardown
}

_ready_owner_box() {
  _ready_box || return 1
  sed -i 's/trigger_state: Ready/trigger_state: Todo/' "$SP_FX/alpha/workspace.yaml"
  _nodes '[{"identifier":"WG-1","title":"widget work","assignee":null,"state":{"name":"Todo","type":"unstarted"},"labels":{"nodes":[]}}]'
}

test_ready_owner_card_holds_and_rearms_without_waiting_for_window() {
  _ready_owner_box || { sp_teardown; return 1; }
  _owner_card alpha 1700000000000000001 "Restore Bundle solo agent through the gateway" "Main Bundle solo agent taking turns"
  _ready >/dev/null; _ready >/dev/null
  assert_eq "$(_root_count)" 0 || { sp_teardown; return 1; }
  printf '{"id":"1700000000000000002","kind":"resolution","ref":"1700000000000000001","by":"owner","to":"root"}\n' >> "$(_mbox)"
  _ready >/dev/null
  assert_eq "$(_root_count)" 1 || { sp_teardown; return 1; }
  assert_contains "$(_root_mail)" 'WG-1' || { sp_teardown; return 1; }
  _owner_card alpha 1700000000000000003 "Restore bundle-orch" "bundle-orch is blocked"
  _ready >/dev/null
  assert_eq "$(_root_count)" 1 || { sp_teardown; return 1; }
  printf '{"id":"1700000000000000004","kind":"resolution","ref":"1700000000000000003","by":"owner","to":"root"}\n' >> "$(_mbox)"
  _ready >/dev/null
  assert_eq "$(_root_count)" 2 || { sp_teardown; return 1; }
  _ready >/dev/null
  assert_eq "$(_root_count)" 2 || { sp_teardown; return 1; }
  sp_teardown
}

test_ready_owner_card_does_not_hide_other_products_or_workspaces() {
  _ready_owner_box || { sp_teardown; return 1; }
  _nodes '[{"identifier":"WG-1","title":"widget"},{"identifier":"OT-2","title":"other product"}]'
  sed -i 's/{name: lone, repos: \[gadget\], orchestrator: manual}/{name: lone, repos: [gadget], orchestrator: auto}/' "$SP_FX/alpha/workspace.yaml"
  _owner_card alpha 1700000000000000001 "Restore Bundle solo agent" "bundle-orch taking turns"
  _owner_card beta 1700000000000000002 "Restore lone-orch" "lone-orch taking turns"
  _ready >/dev/null
  assert_eq "$(_root_count)" 1 || { sp_teardown; return 1; }
  local mail; mail="$(_root_mail)"
  assert_contains "$mail" 'OT-2' || { sp_teardown; return 1; }
  [[ "$mail" != *WG-1* ]] || _fail 'covered product was nudged' || return 1
  sp_teardown
}

test_ready_owner_card_keeps_ambiguous_and_unknown_ownership_actionable() {
  _ready_owner_box || { sp_teardown; return 1; }
  sed -i 's/prefix: OT/prefix: WG/' "$SP_FX/alpha/workspace.yaml"
  _nodes '[{"identifier":"WG-1","title":"ambiguous owner"},{"identifier":"ABCD-9","title":"unknown owner"}]'
  _owner_card alpha 1700000000000000001 "Restore Bundle solo agent" "bundle-orch taking turns"
  _ready >/dev/null
  assert_eq "$(_root_count)" 2 || { sp_teardown; return 1; }
  local mail; mail="$(_root_mail)"
  assert_contains "$mail" 'WG-1' || { sp_teardown; return 1; }
  assert_contains "$mail" 'ABCD-9' || { sp_teardown; return 1; }
  sp_teardown
}

# --- who owns a Todo ticket ------------------------------------------------
test_ready_ticket_of_a_manual_product_is_not_nudged_and_an_old_nudge_clears_once() {
  _ready_owner_box || { sp_teardown; return 1; }
  _nodes '[{"identifier":"OT-1","title":"gadget work"}]'
  sed -i 's/{name: lone, repos: \[gadget\], orchestrator: manual}/{name: lone, repos: [gadget], orchestrator: auto}/' "$SP_FX/alpha/workspace.yaml"
  _ready >/dev/null
  local f; f="$(_mbox)"
  local id; id="$(jq -r 'select(.fp == "ready-OT-1") | .id' "$f")"
  [ -n "$id" ] || _fail 'no open nudge to start from' || return 1
  printf 'products:\n  - {name: lone, orchestrator: manual}\n' > "$SP_FX/alpha/workspace.local.yaml"
  local j; for j in 1 2 3; do _forget ready-OT-1; _ready >/dev/null; done
  assert_eq "$(jq -s '[.[] | select((.message // "") | startswith("steward: OT-1"))] | length' "$f")" 1 || { sp_teardown; return 1; }
  assert_eq "$(jq -s --arg i "$id" '[.[] | select(.kind == "resolution" and .ref == $i)] | length' "$f")" 1 || { sp_teardown; return 1; }
  assert_eq "$(jq -rs '[.[] | select((.message // "") | startswith("cleared:")) | .message] | join("|")' "$f")" \
    "cleared: OT-1: lone is set to manual here; no agent owns its Todo tickets" || { sp_teardown; return 1; }
  sp_teardown
}

test_ready_ticket_of_a_manual_product_follows_workspace_local_manual() {
  _ready_box || { sp_teardown; return 1; }
  _live
  printf 'products:\n  - {name: bundle, orchestrator: manual}\n' > "$SP_FX/alpha/workspace.local.yaml"
  _ready >/dev/null
  assert_eq "$(_sent)" "" || { sp_teardown; return 1; }
  sp_teardown
}

test_ready_ticket_of_a_lane_owned_repo_goes_to_the_lane() {
  _ready_box || { sp_teardown; return 1; }
  _nodes '[{"identifier":"OT-1","title":"a thing"}]'
  sed -i 's/prefix: OT,/prefix: OT, lane: ui,/' "$SP_FX/alpha/workspace.yaml"
  assert_eq "$(ws_repo_pr_owner "$SP_FX/alpha" gadget)" "lone-ui" || { sp_teardown; return 1; }
  # the lane is not running: its mailbox keeps the nudge, and root (lone is
  # manual) is told once per ticket, naming the lane and how to start it
  _ready >/dev/null
  _forget ready-OT-1
  _ready >/dev/null
  assert_eq "$(_sent | tr '\n' ' ')" "lone-ui root lone-ui " || { sp_teardown; return 1; }
  assert_contains "$(_msgs)" "cel agent start solo --product lone --lane ui" || { sp_teardown; return 1; }
  sp_teardown
}

test_ready_ticket_of_a_manual_product_clears_legacy_fpless_nudges_to_anyone() {
  _ready_owner_box || { sp_teardown; return 1; }
  _nodes '[{"identifier":"OT-1","title":"gadget work"}]'
  local f; f="$(_mbox)"
  {
    printf '%s\n' '{"id":"1690000000000000001","to":"root","from":"steward","kind":"status","message":"steward: OT-1 is in '"'"'Todo'"'"' with no branch anywhere - gadget work"}'
    printf '%s\n' '{"id":"1690000000000000002","to":"lone-orch","from":"steward","kind":"status","message":"steward: OT-1 is in '"'"'Todo'"'"' with no branch anywhere - gadget work"}'
    printf '%s\n' '{"id":"1690000000000000003","to":"root","from":"steward","kind":"status","message":"steward: OT-10 is in '"'"'Todo'"'"' with no branch anywhere - other"}'
    printf '%s\n' '{"id":"1690000000000000004","to":"root","from":"someone","kind":"status","message":"steward: OT-1 is in '"'"'Todo'"'"' quoted"}'
  } >> "$f"
  local j; for j in 1 2 3; do _ready >/dev/null; done
  assert_eq "$(jq -rs '[.[] | select(.kind == "resolution") | .ref] | sort | join(" ")' "$f")" \
    "1690000000000000001 1690000000000000002" || { sp_teardown; return 1; }
  assert_eq "$(jq -s '[.[] | select((.message // "") | startswith("cleared:")) | select(.kind != "resolution")] | length' "$f")" 1 || { sp_teardown; return 1; }
  assert_eq "$(jq -s '[.[] | select((.message // "") | startswith("steward: OT-1 "))] | length' "$f")" 3 || { sp_teardown; return 1; }
  sp_teardown
}

# Ticket nags are for the fleet's own open work: not ben's ticket, not a Done
# ticket, not one the owner has marked blocked.
_filtered_nodes() {
  _nodes '[
    {"identifier":"WG-1","title":"mine","assignee":{"isMe":true},"state":{"name":"Ready","type":"unstarted"},"labels":{"nodes":[]}},
    {"identifier":"WG-2","title":"bens","assignee":{"isMe":false},"state":{"name":"Ready","type":"unstarted"},"labels":{"nodes":[]}},
    {"identifier":"WG-3","title":"done","assignee":{"isMe":true},"state":{"name":"Done","type":"completed"},"labels":{"nodes":[]}},
    {"identifier":"WG-4","title":"cancelled","assignee":null,"state":{"name":"Cancelled","type":"canceled"},"labels":{"nodes":[]}},
    {"identifier":"WG-5","title":"held","assignee":{"isMe":true},"state":{"name":"Ready","type":"unstarted"},"labels":{"nodes":[{"name":"Blocked"}]}},
    {"identifier":"WG-6","title":"stated","assignee":{"isMe":true},"state":{"name":"Blocked","type":"started"},"labels":{"nodes":[]}}]'
}
test_ready_ticket_nags_skip_others_done_and_blocked_tickets() {
  _ready_box || { sp_teardown; return 1; }
  _live; _filtered_nodes
  _ready >/dev/null
  local sent; sent="$(_msgs)"
  assert_contains "$sent" "WG-1 " || { sp_teardown; return 1; }
  local id; for id in WG-2 WG-3 WG-4 WG-5 WG-6; do
    assert_eq "$(printf '%s' "$sent" | grep -c "$id " || true)" "0" || { sp_teardown; return 1; }
  done
  sp_teardown
}

# The remote's branches are listed once per repo per sweep - but only a
# listing that succeeded is kept. One that failed is asked again for the next
# ticket, so that ticket still sees the branch someone is on.
test_ready_tickets_failed_ls_remote_is_not_kept() {
  _ready_box || { sp_teardown; return 1; }
  _nodes '[{"identifier":"WG-1","title":"one"},{"identifier":"WG-2","title":"two"}]'
  printf '0000000000000000000000000000000000000000\trefs/heads/WG-2-someone\n' > "$SP_FX/heads.widget"
  : > "$SP_FX/lsr.fail.1"
  _ready >/dev/null
  # widget's failed listing is asked again for WG-2; gadget's good one is kept
  assert_eq "$(sort "$SP_FX/lsr.log" | uniq -c | tr -s ' ' | paste -sd, -)" " 1 gadget, 2 widget" \
    || _fail "the failed listing was not asked again" || return 1
  ! _msgs | grep -q 'WG-2 is in' || _fail "WG-2 has a branch but was handed off" || return 1
  _msgs | grep -q 'WG-1 is in' || _fail "WG-1 has no branch and was not handed off" || return 1
  sp_teardown
}

# The one branch query per account (gh api graphql through _forge_gh) stands
# in for `git ls-remote`, which the bash ran inside the workspace's
# environment. Of env.local it gets GH_TOKEN alone, and only when the
# workspace declares no github.user. Nothing that points gh at another host
# or account store (GH_HOST, GH_CONFIG_DIR, GH_ENTERPRISE_TOKEN, ...), no
# GIT_* (gh's graphql runs no git), no FORGEJO_* (the query is GitHub's), and
# none of env.local's other names. Every gh call logs what it saw.
_ready_env_box() { # <env.local lines>
  _ready_box || return 1
  rm -rf "$SP_FX/alpha/repos/widget"
  git init -q "$SP_FX/alpha/repos/widget" && git -C "$SP_FX/alpha/repos/widget" remote add origin git@github.com:someone/widget.git
  printf '%s' "$1" > "$SP_FX/alpha/env.local"
  printf 'a\trefs/heads/WG-1-someone\n' > "$SP_FX/heads.widget"
  local v vars=""
  for v in GH_TOKEN GH_HOST GH_CONFIG_DIR GH_ENTERPRISE_TOKEN GH_REPO GIT_ASKPASS GIT_SSH_COMMAND GIT_EXEC_PATH FORGEJO_TOKEN FORGEJO_URL CEL_ISOLATION_MARKER LINEAR_API_KEY; do
    vars+=" $v=\${$v-<unset>}"
  done
  cat > "$T/bin/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2$vars" >> "$SP_FX/gh.env"
if [ "\$1 \$2" = "auth token" ]; then [ "\${4:-}" = acct-b ] && { echo tok-declared; exit 0; }; exit 1; fi
exec "$T/gh-fixture" "\$@"
SH
  chmod +x "$T/bin/gh"
}
_ready_clean() {
  ( unset GH_TOKEN GH_HOST GH_CONFIG_DIR GH_ENTERPRISE_TOKEN GH_REPO GIT_ASKPASS GIT_SSH_COMMAND GIT_EXEC_PATH FORGEJO_TOKEN FORGEJO_URL LINEAR_API_KEY
    export CEL_ISOLATION_MARKER=parent; _ready >/dev/null )
}
_gh_saw() { grep "^$1 " "$SP_FX/gh.env" 2>/dev/null; }
_unset_but() { # <name=value...>: the expected log tail, every other name unset
  local v out="" kv
  for v in GH_TOKEN GH_HOST GH_CONFIG_DIR GH_ENTERPRISE_TOKEN GH_REPO GIT_ASKPASS GIT_SSH_COMMAND GIT_EXEC_PATH FORGEJO_TOKEN FORGEJO_URL CEL_ISOLATION_MARKER LINEAR_API_KEY; do
    kv="$v=<unset>"
    local a; for a; do [ "${a%%=*}" != "$v" ] || kv="$a"; done
    out+=" $kv"
  done
  printf '%s' "$out"
}

test_ready_tickets_branch_query_gets_only_env_locals_gh_token() {
  _ready_env_box 'LINEAR_API_KEY=fixture-alpha
GH_TOKEN=tok-envlocal
GH_HOST=ghe.example.com
GH_CONFIG_DIR=/tmp/other-accounts
GH_ENTERPRISE_TOKEN=tok-ghe
GH_REPO=other/repo
GIT_ASKPASS=/tmp/askpass
GIT_SSH_COMMAND="ssh -i /tmp/k"
GIT_EXEC_PATH=/tmp/git-core
FORGEJO_TOKEN=fj-envlocal
FORGEJO_URL=https://forgejo.example.com
CEL_ISOLATION_MARKER=alpha
' || { sp_teardown; return 1; }
  _ready_clean
  assert_eq "$(_gh_saw 'api graphql')" "api graphql$(_unset_but GH_TOKEN=tok-envlocal CEL_ISOLATION_MARKER=parent)" \
    || { cat "$SP_FX/gh.env" 2>/dev/null; sp_teardown; return 1; }
  ! grep -qx widget "$SP_FX/lsr.log" 2>/dev/null || _fail "widget fell back to ls-remote" || return 1
  ! _msgs | grep -q 'WG-1 is in' || _fail "WG-1 has a branch but was handed off" || return 1
  sp_teardown
}

# A declared github.user's token wins: env.local's GH_TOKEN reaches neither
# the token lookup (`gh auth token --user` answers GH_TOKEN when it is set)
# nor the query.
test_ready_tickets_branch_query_uses_the_declared_users_token() {
  _ready_env_box 'LINEAR_API_KEY=fixture-alpha
GH_TOKEN=tok-envlocal
' || { sp_teardown; return 1; }
  printf 'github:\n  user: acct-b\n' >> "$SP_FX/alpha/workspace.yaml"
  _ready_clean
  assert_eq "$(_gh_saw 'auth token')" "auth token$(_unset_but CEL_ISOLATION_MARKER=parent)" \
    || { cat "$SP_FX/gh.env" 2>/dev/null; sp_teardown; return 1; }
  assert_eq "$(_gh_saw 'api graphql')" "api graphql$(_unset_but GH_TOKEN=tok-declared CEL_ISOLATION_MARKER=parent)" \
    || { cat "$SP_FX/gh.env" 2>/dev/null; sp_teardown; return 1; }
  ! grep -qx widget "$SP_FX/lsr.log" 2>/dev/null || _fail "widget fell back to ls-remote" || return 1
  sp_teardown
}

# The same box through the bash `_steward_ready_tickets` and the native step:
# what each said, mailed and recorded is the same, case by case.
test_ready_tickets_rust_matches_the_bash() {
  _ready_box || { sp_teardown; return 1; }
  # orch: the owning product's orchestrator is live
  _live; sp_save; sp_case orch ready_tickets
  # root: nobody running; unknown: a prefix no repo carries
  sp_restore; _dead; sp_save; sp_case root ready_tickets
  sp_restore; _nodes '[{"identifier":"ABCD-9","title":"x"}]'; sp_save; sp_case unknown ready_tickets
  # started: WG-2 has a remote head (under a folder), WG-3 a herdr worktree,
  # WG-4 a branch cut under the repo's old prefix; WG-1 sits beside wg-18-x
  # and WG-5 beside a head wg-50, which name other tickets
  sp_restore
  sed -i 's/prefix: WG,/prefix: WG, prefix_aliases: [ABC],/' "$SP_FX/alpha/workspace.yaml"
  _nodes '[{"identifier":"WG-1","title":"one"},{"identifier":"WG-2","title":"two"},{"identifier":"WG-3","title":"three"},{"identifier":"WG-4","title":"four"},{"identifier":"WG-5","title":"five"}]'
  mkdir -p "$HOME/.herdr/worktrees/widget/wg-18-x" "$HOME/.herdr/worktrees/widget/WG-3_y"
  printf 'a\trefs/heads/someone/wg-2.fix\nb\trefs/heads/ABC-4\nc\trefs/heads/wg-50\n' > "$SP_FX/heads.widget"
  sp_save; sp_case started ready_tickets
  # card: an open owner card holds WG-1 and drops its stamp; rearm: closed
  sp_restore; rm -rf "$HOME/.herdr" "$SP_FX/heads.widget"
  _nodes '[{"identifier":"WG-1","title":"one"}]'
  printf 'ready-WG-1 %s\n' "$(date +%s)" > "$CEL_STEWARD_STATE"
  _owner_card alpha 1700000000000000001 "Restore bundle-orch" "bundle-orch is blocked"
  sp_save; sp_case card ready_tickets
  printf '{"id":"1700000000000000002","kind":"resolution","ref":"1700000000000000001","by":"owner","to":"root"}\n' >> "$(_mbox)"
  : > "$CEL_STEWARD_STATE"
  sp_save; sp_case rearm ready_tickets
  # manual: lone is manual; its old nudges (keyed, and fp-less to anyone) go
  sp_restore; rm -f "$(_mbox)"; : > "$CEL_STEWARD_STATE"
  _nodes '[{"identifier":"OT-1","title":"gadget work"}]'
  {
    printf '%s\n' '{"id":"1690000000000000001","to":"root","from":"steward","kind":"status","message":"steward: OT-1 is in '"'"'Ready'"'"' with no branch anywhere - gadget work"}'
    printf '%s\n' '{"id":"1690000000000000002","to":"lone-orch","from":"steward","kind":"status","message":"steward: OT-1 is in '"'"'Ready'"'"' with no branch anywhere - gadget work"}'
    printf '%s\n' '{"id":"1690000000000000003","to":"root","from":"steward","kind":"status","message":"steward: OT-10 is in '"'"'Ready'"'"' with no branch anywhere - other"}'
    printf '%s\n' '{"id":"1690000000000000005","to":"root","from":"steward","kind":"status","message":"steward: OT-1 nudge","fp":"ready-OT-1"}'
  } >> "$(_mbox)"
  sp_save; sp_case manual ready_tickets
  _ready >/dev/null; sp_save; sp_case manual_again ready_tickets
  # lane: gadget's lane owns it, the lane is down - root told once
  sp_restore; rm -f "$(_mbox)"; : > "$CEL_STEWARD_STATE"
  sed -i 's/prefix: OT,/prefix: OT, lane: ui,/' "$SP_FX/alpha/workspace.yaml"
  sp_save; sp_case lane ready_tickets
  _ready >/dev/null; _forget ready-OT-1; sp_save; sp_case lane_again ready_tickets
  # filtered: others', done and blocked tickets are not the fleet's
  sp_restore; rm -f "$(_mbox)"; : > "$CEL_STEWARD_STATE"
  sed -i 's/prefix: OT, lane: ui,/prefix: OT,/' "$SP_FX/alpha/workspace.yaml"
  _filtered_nodes; sp_save; sp_case filtered ready_tickets
  # nokey: no LINEAR_API_KEY asks nothing; curlfail: Linear did not answer
  sp_restore; rm -f "$SP_FX/alpha/env.local"; sp_save
  ( unset LINEAR_API_KEY; sp_case nokey ready_tickets )
  sp_restore; printf 'LINEAR_API_KEY=k\n' > "$SP_FX/alpha/env.local"; : > "$SP_FX/curl.fail"
  sp_save; sp_case curlfail ready_tickets
  # lsfail: the first listing fails and is asked again for the next ticket
  sp_restore; rm -f "$SP_FX/curl.fail"
  _nodes '[{"identifier":"WG-1","title":"one"},{"identifier":"WG-2","title":"two"}]'
  printf 'a\trefs/heads/WG-2-someone\n' > "$SP_FX/heads.widget"; : > "$SP_FX/lsr.fail.1"
  sp_save; sp_case lsfail ready_tickets
  # graphql: widget's checkout has GitHub's someone/widget as its origin, so
  # the new side reads its branches from the one query per account (gh api
  # graphql) where the bash asked `git ls-remote` - same branches, same
  # decisions; gadget (no checkout) is still listed with ls-remote
  sp_restore; rm -f "$SP_FX/lsr.fail.1" "$SP_FX/lsr" "$SP_FX/lsr.log"
  sed -i 's/prefix: WG,/prefix: WG, prefix_aliases: [ABC],/' "$SP_FX/alpha/workspace.yaml"
  _nodes '[{"identifier":"WG-1","title":"one"},{"identifier":"WG-2","title":"two"},{"identifier":"WG-4","title":"four"},{"identifier":"WG-5","title":"five"},{"identifier":"OT-7","title":"seven"}]'
  rm -rf "$SP_FX/alpha/repos/widget"
  git init -q "$SP_FX/alpha/repos/widget" && git -C "$SP_FX/alpha/repos/widget" remote add origin git@github.com:someone/widget.git
  printf 'a\trefs/heads/someone/wg-2.fix\nb\trefs/heads/ABC-4\nc\trefs/heads/wg-50\n' > "$SP_FX/heads.widget"
  sp_save; sp_case graphql ready_tickets
  grep -qx 'api graphql' "$SP_FX/gh.log" || _fail "the new side did not ask the one query" || return 1
  ! grep -qx widget "$SP_FX/lsr.log" || _fail "widget was still listed with ls-remote" || return 1
  grep -qx gadget "$SP_FX/lsr.log" || _fail "gadget (no checkout) lost its ls-remote" || return 1
  local c
  for c in orch root unknown started card rearm manual manual_again lane lane_again filtered nokey curlfail lsfail graphql; do
    sp_same "$c" || { sp_teardown; return 1; }
  done
  local o; o="$(sp_got graphql out)"
  assert_contains "$o" "ready ticket WG-1 handed" || { sp_teardown; return 1; }
  [[ "$o" != *WG-2* && "$o" != *WG-4* ]] || _fail "a started ticket was handed: $o" || return 1
  assert_contains "$(sp_got orch out)" "ready ticket WG-1 handed to bundle-orch's inbox" || { sp_teardown; return 1; }
  assert_contains "$(sp_got orch mail)" '"to":"bundle-orch"' || { sp_teardown; return 1; }
  assert_contains "$(sp_got root out)" "ready ticket WG-1 handed to root's inbox" || { sp_teardown; return 1; }
  assert_contains "$(sp_got unknown out)" "ready ticket ABCD-9 handed to root's inbox" || { sp_teardown; return 1; }
  o="$(sp_got started out)"
  assert_contains "$o" "ready ticket WG-1 handed" || { sp_teardown; return 1; }
  assert_contains "$o" "ready ticket WG-5 handed" || { sp_teardown; return 1; }
  [[ "$o" != *WG-2* && "$o" != *WG-3* && "$o" != *WG-4* ]] || _fail "a started ticket was handed: $o" || return 1
  ! grep -q '"from":"steward"' "$T/new.r/card/mail" || _fail "a held ticket was nudged" || return 1
  [[ "$(sp_got card state)" != *ready-WG-1* ]] || _fail "the card did not drop the stamp" || return 1
  assert_contains "$(sp_got rearm out)" "ready ticket WG-1 handed to root's inbox" || { sp_teardown; return 1; }
  assert_contains "$(sp_got manual out)" "cleared - OT-1: lone is set to manual here" || { sp_teardown; return 1; }
  assert_eq "$(grep -c '"kind":"resolution"' "$T/new.r/manual/mail")" 3 || { sp_teardown; return 1; }
  assert_eq "$(sp_got manual_again out)" "" || { sp_teardown; return 1; }
  assert_contains "$(sp_got lane out)" "ready ticket OT-1 handed to lone-ui's inbox" || { sp_teardown; return 1; }
  assert_contains "$(sp_got lane mail)" "and lone-ui is not running" || { sp_teardown; return 1; }
  assert_contains "$(sp_got lane state)" "ready-lane-down-alpha-OT-1" || { sp_teardown; return 1; }
  assert_eq "$(grep -c 'is not running' "$T/new.r/lane_again/mail")" 1 || { sp_teardown; return 1; }
  assert_eq "$(grep -c 'OT-1 is in' "$T/new.r/lane_again/mail")" 2 || { sp_teardown; return 1; }
  o="$(sp_got filtered out)"
  assert_contains "$o" "WG-1" || { sp_teardown; return 1; }
  [[ "$o" != *WG-[2-6]* ]] || _fail "a filtered ticket was handed: $o" || return 1
  local x; for x in nokey curlfail; do
    assert_eq "$(sp_got "$x" out)$(sp_got "$x" mail)" "" || { sp_teardown; return 1; }
  done
  assert_contains "$(sp_got lsfail out)" "ready ticket WG-1 handed" || { sp_teardown; return 1; }
  [[ "$(sp_got lsfail out)" != *WG-2* ]] || _fail "WG-2 has a branch but was handed off" || return 1
  sp_teardown
}
