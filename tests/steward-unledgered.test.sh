# shellcheck shell=bash
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/steward-parity.sh"
source "$CEL_ROOT/tests/lib/serve-fixture.sh"

# THE UNLEDGERED REPORT (rust/crates/cel-steward/src/steps/unledgered.rs), run
# as `cel steward --step unledgered_report` against a fixture box: unledgered
# preview/dev servers are reported once per change of the SET. A server is
# known by its unit, or a bare pid by its directory, command name and port
# (else script) - never the pid, memory or age - so a restarted dev server in
# the same directory on the same port is the same server. The summary goes to
# root (the first workspace's, as the orphan line does); each new server's
# line also goes to the agent whose directory it runs in.
#
# The servers a tick sees are serve_adopt_json's (lib/serve.sh), fed through
# its CEL_SERVE_ADOPT_DATA seam; owners are _serve_dir_owner's, from the
# fixture registry. What was sent is read back from the mailboxes.
_ul_box() {
  sp_setup || return 1
  local X="$SP_FX"
  # the age floor is its own tests' (below); these are about identity and routing
  export CEL_SERVE_SYSTEMCTL="$T/bin/systemctl-stub" CEL_SERVE_PROC_DATA='' CEL_SERVE_PROC_ROOT="$X/proc" \
    CEL_SERVE_CGROUP_ROOT="$X/cgroup" CEL_UNLEDGERED_MIN_AGE_MIN=0
  mkdir -p "$CEL_SERVE_STATE" "$X/proc" "$X/cgroup" "$X/alpha/repos/widget/web" "$X/alpha/products/bundle" \
    "$X/alpha/.cel/solo/bundle" "$X/alpha/notes" "$X/elsewhere"
  # every fixture server pid is a live process in the fake /proc
  serve_fixture_alive $(seq 3900001 3900099)
  printf '#!/usr/bin/env bash\nexit 0\n' > "$CEL_SERVE_SYSTEMCTL"; chmod +x "$CEL_SERVE_SYSTEMCTL"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n' "$X" > "$CEL_REGISTRY"
  printf 'name: alpha\nrepos: [{name: widget}, {name: slots, lane: builder}]\nproducts:\n  - {name: bundle, repos: [widget, slots]}\n' \
    > "$X/alpha/workspace.yaml"
  # the lane-owned repo is a checkout elsewhere, symlinked into repos/, with a
  # solo worktree of it and a review checkout beside it
  git init -q "$X/elsewhere/slots" && git -C "$X/elsewhere/slots" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  ln -s "$X/elsewhere/slots" "$X/alpha/repos/slots"
  git -C "$X/alpha/repos/slots" worktree add -q -b solo-x "$X/alpha/.cel/solo/bundle/CEL-x" 2>/dev/null
  git -C "$X/alpha/repos/slots" worktree add -q -b review-x "$X/elsewhere/slots-worktrees/review" 2>/dev/null
  mkdir -p "$X/alpha/.cel/solo/bundle/CEL-x/app" "$X/elsewhere/slots/web" "$X/elsewhere/slots-worktrees/review/web"
}
_ul_down() {
  chmod -R u+w "$SP_FX" 2>/dev/null
  unset CEL_SERVE_SYSTEMCTL CEL_SERVE_PROC_DATA CEL_SERVE_PROC_ROOT CEL_SERVE_CGROUP_ROOT CEL_SERVE_ADOPT_DATA CEL_UNLEDGERED_MIN_AGE_MIN
  sp_teardown
}
_ul_pid() { # <pid> <dir> [mb] [age] -> one bare-pid row
  printf '{"pid":%s,"port":5173,"memory_mb":%s,"age_seconds":%s,"worktree":"%s","command":"/usr/bin/node /x/vite --port 5173"}' \
    "$1" "${3:-240}" "${4:-4000}" "$2"
}
_ul_step() { CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" steward --step unledgered_report; }
_ul_tick() { # <row,...> - the servers this tick sees, then the report
  export CEL_SERVE_ADOPT_DATA="[$1]"
  _ul_step >/dev/null 2>&1
}
# Every message the steward left, one line each, mailbox by mailbox in the
# order written: "<to> <workspace>\t<message>".
_ul_sent() {
  local f w
  for f in "$CEL_INBOX_DIR"/*.jsonl; do
    [ -f "$f" ] || continue
    w="${f##*/}"; w="${w%.jsonl}"
    jq -r --arg w "$w" 'select(.from == "steward") | "\(.to) \($w)\t\(.message)"' "$f"
  done
}
_ul_count() { _ul_sent | grep -c . || true; }
_ul_sent_to() { _ul_sent | grep -c "^$1 " || true; }
_ul_forget() { local f; for f in "$CEL_INBOX_DIR"/*.jsonl; do [ -f "$f" ] && : > "$f"; done; return 0; }
_ul_down_box() { # <ws> - its mailbox refuses every send
  [ -e "$CEL_INBOX_DIR/$1.jsonl" ] || : > "$CEL_INBOX_DIR/$1.jsonl"
  chmod 444 "$CEL_INBOX_DIR/$1.jsonl"
}
_ul_up_box() { chmod 644 "$CEL_INBOX_DIR/$1.jsonl"; }
_ul_state() { cat "$CEL_SERVE_STATE/unledgered-reported.json" 2>/dev/null; }

test_unledgered_report_is_sent_once_while_the_set_is_unchanged() {
  _ul_box || { _ul_down; return 1; }
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 4000)"
  # memory and age drift every tick; the set does not
  _ul_tick "$(_ul_pid 3900001 /srv/demo 251 4300)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo 262 4600)"
  local sent; sent="$(_ul_sent)"
  assert_eq "$(_ul_count)" 1 || { printf '%s\n' "$sent"; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to root)" 1 || { _ul_down; return 1; }
  assert_contains "$sent" "root alpha" || { _ul_down; return 1; }
  assert_contains "$sent" "New: node on port 5173 in /srv/demo (pid 3900001, 240MB, 4000s)" || { _ul_down; return 1; }
  assert_contains "$sent" "Now 1, biggest first:" || { _ul_down; return 1; }
  assert_contains "$sent" "nothing unledgered was stopped" || { _ul_down; return 1; }
  _ul_down
}

test_unledgered_new_server_line_goes_to_the_agent_whose_directory_it_runs_in() {
  _ul_box || { _ul_down; return 1; }
  local X="$SP_FX"
  _ul_tick "$(_ul_pid 3900001 /srv/demo)"
  _ul_forget
  # a repo checkout's server is its product agent's; a solo worktree of a repo
  # a lane owns is the lane's (ws_repo_pr_owner)
  _ul_tick "$(_ul_pid 3900001 /srv/demo),$(_ul_pid 3900002 "$X/alpha/repos/widget/web" 300),$(_ul_pid 3900003 "$X/alpha/.cel/solo/bundle/CEL-x/app" 100)"
  assert_eq "$(_ul_sent_to root)" 1 || { _ul_sent; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to bundle-orch)" 1 || { _ul_sent; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to bundle-builder)" 1 || { _ul_sent; _ul_down; return 1; }
  local orch lane root
  orch="$(_ul_sent | grep '^bundle-orch ')"; lane="$(_ul_sent | grep '^bundle-builder ')"; root="$(_ul_sent | grep '^root ')"
  assert_contains "$orch" "bundle-orch alpha" || { _ul_down; return 1; }
  assert_contains "$orch" "node on port 5173 in $X/alpha/repos/widget/web (pid 3900002, 300MB" || { _ul_down; return 1; }
  case "$orch" in *CEL-x*|*/srv/demo*) echo "owner got another's line: $orch"; _ul_down; return 1 ;; esac
  assert_contains "$lane" "node on port 5173 in $X/alpha/.cel/solo/bundle/CEL-x/app" || { _ul_down; return 1; }
  case "$lane" in *repos/widget*) echo "lane got another's line: $lane"; _ul_down; return 1 ;; esac
  assert_contains "$root" "New: node on port 5173 in $X/alpha/repos/widget/web" || { _ul_down; return 1; }
  case "$root" in *"New: "*"/srv/demo"*"Now"*) echo "root was told an old server is new: $root"; _ul_down; return 1 ;; esac
  assert_contains "$root" "Now 3, biggest first: node on port 5173 in $X/alpha/repos/widget/web" || { _ul_down; return 1; }
  assert_contains "$root" "node on port 5173 in /srv/demo (pid 3900001" || { _ul_down; return 1; }
  # delivered: not sent again
  _ul_tick "$(_ul_pid 3900001 /srv/demo),$(_ul_pid 3900002 "$X/alpha/repos/widget/web" 310),$(_ul_pid 3900003 "$X/alpha/.cel/solo/bundle/CEL-x/app" 90)"
  assert_eq "$(_ul_count)" 3 || { _ul_sent; _ul_down; return 1; }
  _ul_down
}

test_unledgered_gone_server_is_reported_once_and_counts_as_new_when_back() {
  _ul_box || { _ul_down; return 1; }
  _ul_tick "$(_ul_pid 3900001 /srv/demo),$(_ul_pid 3900002 /srv/shop 120)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo)"
  assert_eq "$(_ul_sent_to root)" 2 || { _ul_sent; _ul_down; return 1; }
  local gone; gone="$(_ul_sent | sed -n 2p)"
  assert_contains "$gone" "Gone: node on port 5173 in /srv/shop." || { _ul_down; return 1; }
  case "$gone" in *"New:"*) echo "a gone-only change listed something new: $gone"; _ul_down; return 1 ;; esac
  assert_contains "$gone" "Now 1, biggest first: node on port 5173 in /srv/demo" || { _ul_down; return 1; }
  # back (a new pid): new again, once
  _ul_tick "$(_ul_pid 3900001 /srv/demo),$(_ul_pid 3900007 /srv/shop 120)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo),$(_ul_pid 3900007 /srv/shop 125)"
  assert_eq "$(_ul_sent_to root)" 3 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent | sed -n 3p)" "New: node on port 5173 in /srv/shop (pid 3900007" || { _ul_down; return 1; }
  # all gone: said once
  _ul_tick ""
  _ul_tick ""
  assert_eq "$(_ul_sent_to root)" 4 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent | sed -n 4p)" "Now 0." || { _ul_down; return 1; }
  _ul_down
}

test_unledgered_same_directory_with_a_new_pid_is_not_new() {
  _ul_box || { _ul_down; return 1; }
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 4000)"
  # restarted: a new pid, same dir and port
  _ul_tick "$(_ul_pid 3900042 /srv/demo 90 20)"
  _ul_tick "$(_ul_pid 3900042 /srv/demo 95 320)"
  assert_eq "$(_ul_count)" 1 || { _ul_sent; _ul_down; return 1; }
  # another command in that directory is another server
  _ul_tick "$(_ul_pid 3900042 /srv/demo 95 320),$(printf '{"pid":3900050,"memory_mb":60,"age_seconds":5,"worktree":"/srv/demo","command":"python3 -m http.server 8000"}')"
  assert_eq "$(_ul_sent_to root)" 2 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent | sed -n 2p)" "New: python3 http.server in /srv/demo (pid 3900050" || { _ul_down; return 1; }
  _ul_down
}

# vite and next are both node: in one directory, on different ports, they are
# two servers - each new on its own, and one leaving is reported. With no port
# known the script tells them apart.
test_unledgered_two_node_servers_in_one_directory_are_two() {
  _ul_box || { _ul_down; return 1; }
  local vite next
  vite='{"pid":3900001,"port":5173,"memory_mb":240,"age_seconds":400,"worktree":"/srv/app","command":"node /srv/app/node_modules/.bin/vite --port 5173"}'
  next='{"pid":3900002,"port":3000,"memory_mb":500,"age_seconds":300,"worktree":"/srv/app","command":"node /srv/app/node_modules/.bin/next dev -p 3000"}'
  _ul_tick "$vite"
  _ul_tick "$vite,$next"
  assert_eq "$(_ul_sent_to root)" 2 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent | sed -n 2p)" "New: node on port 3000 in /srv/app (pid 3900002" || { _ul_down; return 1; }
  assert_contains "$(_ul_sent | sed -n 2p)" "Now 2" || { _ul_down; return 1; }
  # next restarts on its port: the same server
  _ul_tick "$vite,${next/3900002/3900099}"
  assert_eq "$(_ul_sent_to root)" 2 || { _ul_sent; _ul_down; return 1; }
  # vite leaves: said
  _ul_tick "${next/3900002/3900099}"
  assert_eq "$(_ul_sent_to root)" 3 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent | sed -n 3p)" "Gone: node on port 5173 in /srv/app." || { _ul_down; return 1; }
  # no port: told apart by script, kept across a restart
  _ul_tick ""; _ul_forget
  _ul_tick '{"pid":3900010,"memory_mb":90,"age_seconds":9,"worktree":"/srv/app","command":"node --inspect a.js"},{"pid":3900011,"memory_mb":80,"age_seconds":9,"worktree":"/srv/app","command":"node b.js"}'
  _ul_tick '{"pid":3900020,"memory_mb":90,"age_seconds":2,"worktree":"/srv/app","command":"node --inspect a.js"},{"pid":3900011,"memory_mb":80,"age_seconds":19,"worktree":"/srv/app","command":"node b.js"}'
  assert_eq "$(_ul_sent_to root)" 1 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent)" "New: node a.js in /srv/app (pid 3900010, 90MB, 9s); node b.js in /srv/app" || { _ul_down; return 1; }
  _ul_down
}

# Owner by git identity: a repo symlinked into repos/ from a checkout elsewhere
# and a review worktree beside that checkout are both the repo's - here its
# declared lane - one message to it with both lines.
test_unledgered_symlinked_repo_and_sibling_worktree_route_to_the_repo_owner() {
  _ul_box || { _ul_down; return 1; }
  local X="$SP_FX" lane
  _ul_tick "$(_ul_pid 3900001 "$X/elsewhere/slots/web" 300),$(_ul_pid 3900002 "$X/elsewhere/slots-worktrees/review/web" 200)"
  assert_eq "$(_ul_sent_to root)" 1 || { _ul_sent; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to bundle-builder)" 1 || { _ul_sent; _ul_down; return 1; }
  lane="$(_ul_sent | grep '^bundle-builder ')"
  assert_contains "$lane" "bundle-builder alpha" || { _ul_down; return 1; }
  assert_contains "$lane" "node on port 5173 in $X/elsewhere/slots/web (pid 3900001" || { _ul_down; return 1; }
  assert_contains "$lane" "in $X/elsewhere/slots-worktrees/review/web (pid 3900002" || { _ul_down; return 1; }
  _ul_down
}

# A report with an empty path goes to root alone - even from inside a repo
# (git -C '' would answer for the steward's own cwd).
test_unledgered_server_with_an_empty_path_goes_to_root_alone() {
  _ul_box || { _ul_down; return 1; }
  ( cd "$SP_FX/elsewhere/slots" && _ul_tick '{"pid":3900001,"port":5173,"memory_mb":9,"age_seconds":9,"worktree":"","command":"node x"}' )
  assert_eq "$(_ul_sent_to bundle-builder)" 0 || { _ul_sent; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to root)" 1 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent)" "New: node on port 5173 in ? (pid 3900001, 9MB, 9s)" || { _ul_down; return 1; }
  _ul_down
}

# A non-git data dir beside a repo's real root is the repo's: its owner is
# told, and root's summary does not call it outside.
test_unledgered_non_git_dir_beside_a_repo_routes_to_the_repo_owner() {
  _ul_box || { _ul_down; return 1; }
  mkdir -p "$SP_FX/elsewhere/slots-local-cf-data/config"
  _ul_tick "$(_ul_pid 3900001 "$SP_FX/elsewhere/slots-local-cf-data/config" 300)"
  assert_eq "$(_ul_sent_to bundle-builder)" 1 || { _ul_sent; _ul_down; return 1; }
  case "$(_ul_sent)" in *"Outside every workspace"*) echo "said outside: $(_ul_sent)"; _ul_down; return 1 ;; esac
  _ul_down
}

# Each repo's common dir is asked of git once per tick, however many servers.
test_unledgered_repo_common_dirs_are_read_once_per_tick() {
  _ul_box || { _ul_down; return 1; }
  local X="$SP_FX"
  mkdir -p "$T/gitlog"; : > "$T/git.log"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/git.log"\nexec %s "$@"\n' "$T" "$(command -v git)" > "$T/gitlog/git"; chmod +x "$T/gitlog/git"
  export CEL_SERVE_ADOPT_DATA="[$(_ul_pid 3900001 "$X/elsewhere/slots/web"),$(_ul_pid 3900002 "$X/elsewhere/slots-worktrees/review/web" 100 50),$(_ul_pid 3900003 "$X/alpha/.cel/solo/bundle/CEL-x/app" 100 60)]"
  PATH="$T/gitlog:$PATH" _ul_step >/dev/null 2>&1
  assert_eq "$(grep -c "$X/alpha/repos/slots " "$T/git.log")" 1 || { cat "$T/git.log"; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to bundle-builder)" 1 || { _ul_sent; _ul_down; return 1; }
  _ul_down
}

# The one-time re-key: state written under the old dir+command keys gives one
# message - those keys gone, the same servers new - and an owner line still
# owed under an old key is dropped (intended: the new key's owner is owed it).
test_unledgered_old_keys_rekey_in_one_message() {
  _ul_box || { _ul_down; return 1; }
  local X="$SP_FX"
  printf '{"dir:/srv/app node":{"name":"node in /srv/app"},"dir:%s/alpha/products/bundle node":{"name":"node in %s/alpha/products/bundle","owed":"alpha bundle-orch"}}\n' "$X" "$X" \
    > "$CEL_SERVE_STATE/unledgered-reported.json"
  _ul_tick "$(_ul_pid 3900001 /srv/app)"
  _ul_tick "$(_ul_pid 3900001 /srv/app)"
  assert_eq "$(_ul_count)" 1 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent)" "New: node on port 5173 in /srv/app (pid 3900001" || { _ul_down; return 1; }
  assert_contains "$(_ul_sent)" "Gone: node in /srv/app; node in $X/alpha/products/bundle." || { _ul_down; return 1; }
  assert_eq "$(jq -c 'keys' "$CEL_SERVE_STATE/unledgered-reported.json")" '["dir:/srv/app node port 5173"]' || { _ul_down; return 1; }
  _ul_down
}

# A server in no workspace goes to the root of the box's first workspace in
# registry ORDER (not by name), and the message says which.
test_unledgered_server_outside_every_workspace_names_the_root_told() {
  _ul_box || { _ul_down; return 1; }
  local X="$SP_FX"
  _ul_tick "$(_ul_pid 3900001 /srv/demo)"
  assert_contains "$(_ul_sent)" "Outside every workspace, so reported to workspace alpha's root (the first in the registry): node on port 5173 in /srv/demo." || { _ul_down; return 1; }
  mkdir -p "$X/zeta"; printf 'name: zeta\nrepos: []\n' > "$X/zeta/workspace.yaml"
  printf 'workspaces:\n  zeta: {path: "%s/zeta"}\n  alpha: {path: "%s/alpha"}\n' "$X" "$X" > "$CEL_REGISTRY"
  _ul_forget
  _ul_tick "$(_ul_pid 3900001 /srv/demo),$(_ul_pid 3900002 /srv/shop 100)"
  assert_eq "$(_ul_sent_to root)" 1 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent)" "root zeta" || { _ul_down; return 1; }
  assert_contains "$(_ul_sent)" "Outside every workspace, so reported to workspace zeta's root (the first in the registry): node on port 5173 in /srv/shop." || { _ul_down; return 1; }
  _ul_down
}

# Root's summary lists every new server; one routed to another agent says who
# was told, so root does not read it as its own.
test_unledgered_summary_says_who_was_told_of_each_new_server() {
  _ul_box || { _ul_down; return 1; }
  _ul_tick "$(_ul_pid 3900001 "$SP_FX/elsewhere/slots/web" 300),$(_ul_pid 3900002 /srv/demo 200)"
  assert_contains "$(_ul_sent | grep '^root ')" "New: node on port 5173 in $SP_FX/elsewhere/slots/web (pid 3900001, 300MB, 4000s), told bundle-builder (alpha); node on port 5173 in /srv/demo (pid 3900002, 200MB, 4000s)." \
    || { _ul_sent; _ul_down; return 1; }
  _ul_down
}

# A send that failed was not a report: the change is offered again on the next
# tick, and once it is delivered it is not repeated. A unit is known by name.
test_unledgered_change_root_did_not_get_is_retried() {
  _ul_box || { _ul_down; return 1; }
  _ul_down_box alpha
  export CEL_SERVE_ADOPT_DATA='[{"unit":"vite-old","pid":3900001,"memory_mb":240,"age_seconds":4000,"worktree":"/srv/old","command":"vite"}]'
  local out; out="$(_ul_step 2>/dev/null)"
  assert_contains "$out" "unledgered-server change not delivered to root (alpha) - retried next tick" || { _ul_down; return 1; }
  [ ! -e "$CEL_SERVE_STATE/unledgered-reported.json" ] || { echo "a failed send was recorded: $(_ul_state)"; _ul_down; return 1; }
  _ul_up_box alpha
  _ul_tick '{"unit":"vite-old","pid":3900002,"memory_mb":200,"age_seconds":40,"worktree":"/srv/old","command":"vite"}'
  _ul_tick '{"unit":"vite-old","pid":3900003,"memory_mb":210,"age_seconds":340,"worktree":"/srv/old","command":"vite"}'
  assert_eq "$(_ul_sent_to root)" 1 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent)" "New: vite-old in /srv/old (pid 3900002, 200MB, 40s)" || { _ul_down; return 1; }
  _ul_down
}

# An owner that could not be told is tried again; root is not re-sent. (The
# owner here works in a second workspace, whose mailbox refuses the send.)
test_unledgered_owner_note_not_delivered_is_retried_alone() {
  _ul_box || { _ul_down; return 1; }
  local X="$SP_FX" out
  mkdir -p "$X/beta/products/bundle"
  printf 'name: beta\nproducts:\n  - {name: bundle}\n' > "$X/beta/workspace.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$X" "$X" > "$CEL_REGISTRY"
  _ul_down_box beta
  export CEL_SERVE_ADOPT_DATA="[$(_ul_pid 3900002 "$X/beta/products/bundle")]"
  out="$(_ul_step 2>/dev/null)"
  assert_contains "$out" "unledgered-server note not delivered to bundle-orch (beta) - retried next tick" || { _ul_down; return 1; }
  assert_contains "$(_ul_state)" '"owed":"beta bundle-orch"' || { _ul_down; return 1; }
  _ul_up_box beta
  _ul_tick "$(_ul_pid 3900002 "$X/beta/products/bundle")"
  _ul_tick "$(_ul_pid 3900002 "$X/beta/products/bundle")"
  assert_eq "$(_ul_sent_to root)" 1 || { _ul_sent; _ul_down; return 1; }
  assert_eq "$(_ul_sent_to bundle-orch)" 1 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent | grep '^bundle-orch ')" "bundle-orch beta" || { _ul_down; return 1; }
  case "$(_ul_state)" in *owed*) echo "still owed after delivery: $(_ul_state)"; _ul_down; return 1 ;; esac
  _ul_down
}

# --- the age floor: a server is New only once up 15 min (CEL_UNLEDGERED_MIN_AGE_MIN)
# A worker's dev server restarting every few minutes, a test server: never
# reported, and so never Gone either.
test_unledgered_server_gone_before_15_minutes_sends_nothing() {
  _ul_box || { _ul_down; return 1; }; unset CEL_UNLEDGERED_MIN_AGE_MIN
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 30)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 600)"
  _ul_tick ""
  _ul_tick ""
  assert_eq "$(_ul_count)" 0 || { _ul_sent; _ul_down; return 1; }
  assert_eq "$(jq -c . "$CEL_SERVE_STATE/unledgered-reported.json" 2>/dev/null || printf '{}')" '{}' || { _ul_down; return 1; }
  _ul_down
}

test_unledgered_server_reaching_15_minutes_is_new_once_then_gone_once() {
  _ul_box || { _ul_down; return 1; }; unset CEL_UNLEDGERED_MIN_AGE_MIN
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 600)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 899)"
  assert_eq "$(_ul_count)" 0 || { _ul_sent; _ul_down; return 1; }
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 900)"
  _ul_tick "$(_ul_pid 3900001 /srv/demo 250 1200)"
  assert_eq "$(_ul_sent_to root)" 1 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent | sed -n 1p)" "New: node on port 5173 in /srv/demo (pid 3900001, 240MB, 900s)" || { _ul_down; return 1; }
  # a young server beside it is neither new nor in the list
  _ul_tick "$(_ul_pid 3900001 /srv/demo 250 1500),$(_ul_pid 3900002 /srv/shop 99 60)"
  _ul_tick ""
  _ul_tick ""
  assert_eq "$(_ul_sent_to root)" 2 || { _ul_sent; _ul_down; return 1; }
  assert_contains "$(_ul_sent | sed -n 2p)" "Gone: node on port 5173 in /srv/demo." || { _ul_down; return 1; }
  case "$(_ul_sent)" in *"/srv/shop"*) echo "a young server was reported: $(_ul_sent)"; _ul_down; return 1 ;; esac
  _ul_down
}

# Identity is the key, as before: a reported server restarted under its key
# (new pid, age reset) is still the one server - not Gone, not New again.
test_unledgered_reported_server_restarted_young_is_not_reported_again() {
  _ul_box || { _ul_down; return 1; }; unset CEL_UNLEDGERED_MIN_AGE_MIN
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 1000)"
  _ul_tick "$(_ul_pid 3900042 /srv/demo 90 5)"
  _ul_tick "$(_ul_pid 3900042 /srv/demo 95 1000)"
  assert_eq "$(_ul_count)" 1 || { _ul_sent; _ul_down; return 1; }
  assert_eq "$(jq -c 'keys' "$CEL_SERVE_STATE/unledgered-reported.json")" '["dir:/srv/demo node port 5173"]' || { _ul_down; return 1; }
  _ul_down
}

test_unledgered_min_age_env_override() {
  _ul_box || { _ul_down; return 1; }; export CEL_UNLEDGERED_MIN_AGE_MIN=2
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 119)"
  assert_eq "$(_ul_count)" 0 || { _ul_sent; _ul_down; return 1; }
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 120)"
  assert_eq "$(_ul_sent_to root)" 1 || { _ul_sent; _ul_down; return 1; }
  # junk falls back to the default 15
  _ul_tick ""; _ul_forget; export CEL_UNLEDGERED_MIN_AGE_MIN=abc
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 600)"
  assert_eq "$(_ul_count)" 0 || { _ul_sent; _ul_down; return 1; }
  _ul_tick "$(_ul_pid 3900001 /srv/demo 240 900)"
  assert_eq "$(_ul_sent_to root)" 1 || { _ul_sent; _ul_down; return 1; }
  _ul_down
}

# The steward reported it every tick as unledgered; registered as a permanent
# server, neither the unit nor a pid of it is - not even a new pid after the
# unit was recreated.
test_unledgered_report_skips_a_registered_permanent_unit() {
  _ul_box || { _ul_down; return 1; }
  local X="$SP_FX" cg=/user.slice/user-1000.slice/user@1000.service/app.slice/shop-server.service
  cat > "$CEL_SERVE_SYSTEMCTL" <<EOS
#!/usr/bin/env bash
case "\$*" in
  *list-units*) printf 'shop-server.service loaded active running shop live server\n' ;;
  *Description*) printf 'shop live server\n' ;;
  *ExecStart*) printf '{ path=/opt/shop/run ; argv[]=/opt/shop/run }\n' ;;
  *MainPID*) printf '3900002\n' ;;
  *ControlGroup*) printf '%s\n' "$cg" ;;
esac
exit 0
EOS
  mkdir -p "$X/proc/3900002" "$X/cgroup$cg"
  printf '0::%s\n' "$cg" > "$X/proc/3900002/cgroup"
  printf '%s\n' 123456789 > "$X/cgroup$cg/memory.current"
  export CEL_SERVE_PROC_DATA=$'3900002\t8090\t4096\t60\t/srv/shop\tnode server.js'
  # unregistered, it is reported
  assert_contains "$(CEL_BRIDGE_TEST_STUBS="$SP_STUBS" "$CEL_ROOT/bin/cel" serve adopt --json | jq -r '.[].unit // empty')" "shop-server" \
    || { _ul_down; return 1; }
  # registered (as `cel serve adopt shop-server --permanent` records it)
  printf '{"name":"shop-server","unit":"shop-server","kind":"unit","pid":null,"pid_start":"","owner":"shop-orch","workspace":"alpha","worktree":"/srv/shop","working_directory":"/srv/shop","command":"node server.js","started_at":1000,"initial_age_seconds":60,"ttl_seconds":null,"permanent":true,"port":8090,"last_request_at":1000}\n' \
    > "$CEL_SERVE_STATE/shop-server.json"
  _ul_step >/dev/null 2>&1
  assert_eq "$(_ul_count)" 0 || { echo "reported a registered unit: $(_ul_sent)"; _ul_down; return 1; }
  _ul_down
}

# The same box through the bash `_serve_unledgered_report` and the native
# step: what each said, mailed and recorded is the same, case by case.
test_unledgered_report_rust_matches_the_bash() {
  _ul_box || { _ul_down; return 1; }
  local X="$SP_FX" W O R Y L WK LK OK
  export CEL_UNLEDGERED_MIN_AGE_MIN=15
  W="$(_ul_pid 3900002 "$X/alpha/repos/widget/web" 300)"      # bundle-orch's repo
  O="$(_ul_pid 3900001 /srv/demo 240)"                         # outside every workspace
  R="$(_ul_pid 3900003 "$X/alpha/notes" 100)"                  # root's own directory
  Y="$(_ul_pid 3900004 /srv/young 50 60)"                      # young: not counted
  L="$(_ul_pid 3900005 "$X/alpha/.cel/solo/bundle/CEL-x/app" 70)"   # the lane's
  WK="dir:$X/alpha/repos/widget/web node port 5173"
  LK="dir:$X/alpha/.cel/solo/bundle/CEL-x/app node port 5173"
  OK="dir:/srv/demo node port 5173"
  # first: three new - told its owner, outside, root's own - and a young one
  export CEL_SERVE_ADOPT_DATA="[$W,$O,$R,$Y]"
  sp_save; sp_case first unledgered_report
  # unchanged: from what first left, the same set says nothing
  sp_restore; _ul_step >/dev/null 2>&1
  sp_save; sp_case unchanged unledgered_report
  # gone: root's own left; the widget server restarted young under its key is
  # still counted (in the list, not new), the young one still is not
  export CEL_SERVE_ADOPT_DATA="[$(_ul_pid 3900042 "$X/alpha/repos/widget/web" 90 5),$O,$Y]"
  sp_save; sp_case gone unledgered_report
  # units: by name, with and without a directory, one in a product's dir
  sp_restore; rm -f "$CEL_SERVE_STATE/unledgered-reported.json"; _ul_forget
  export CEL_SERVE_ADOPT_DATA='[{"unit":"vite-old","pid":3900006,"memory_mb":240,"age_seconds":4000,"worktree":"/srv/old","command":"vite"},{"unit":"api-dev","memory_mb":20,"age_seconds":4000,"worktree":"","command":"x"},{"unit":"bundle-preview","pid":3900007,"port":4000,"memory_mb":30,"age_seconds":4000,"worktree":"'"$X"'/alpha/products/bundle","command":"wrangler dev"}]'
  sp_save; sp_case units unledgered_report
  # identity: a port, else the script, tells node servers in one dir apart
  sp_restore; rm -f "$CEL_SERVE_STATE/unledgered-reported.json"; _ul_forget
  export CEL_SERVE_ADOPT_DATA='[{"pid":3900010,"port":5173,"memory_mb":240,"age_seconds":4000,"worktree":"/srv/app","command":"node /srv/app/node_modules/.bin/vite --port 5173"},{"pid":3900011,"memory_mb":90,"age_seconds":4000,"worktree":"/srv/app","command":"node --inspect /srv/app/a.js"},{"pid":3900012,"memory_mb":80,"age_seconds":4000,"worktree":"/srv/app","command":"node b.js"},{"pid":3900013,"memory_mb":60,"age_seconds":4000,"worktree":"/srv/app","command":"python3 -m http.server 8000"}]'
  sp_save; sp_case ident unledgered_report
  # rootfail: root's mailbox refuses - said, and the state is left as it was
  sp_restore; rm -f "$CEL_SERVE_STATE/unledgered-reported.json"; _ul_forget; _ul_down_box alpha
  export CEL_SERVE_ADOPT_DATA="[$W,$O]"
  sp_save; sp_case rootfail unledgered_report
  # owed: the set unchanged, two owners still owed their lines (sorted by owner)
  sp_restore; _ul_up_box alpha
  export CEL_SERVE_ADOPT_DATA="[$W,$O,$L]"
  printf '{"%s":{"name":"o"},"%s":{"name":"w","owed":"alpha bundle-orch"},"%s":{"name":"l","owed":"alpha bundle-builder"}}\n' "$OK" "$WK" "$LK" \
    > "$CEL_SERVE_STATE/unledgered-reported.json"
  sp_save; sp_case owed unledgered_report
  # owedfail: the same, the mailbox refusing: still owed, state untouched
  sp_restore; _ul_down_box alpha
  sp_save; sp_case owedfail unledgered_report
  # junk: a state file not an object, a min age not digits (the default 15)
  sp_restore; _ul_up_box alpha; _ul_forget
  printf '[1]\n' > "$CEL_SERVE_STATE/unledgered-reported.json"
  export CEL_UNLEDGERED_MIN_AGE_MIN=abc CEL_SERVE_ADOPT_DATA="[$O,$Y,$(_ul_pid 3900008 /srv/mid 10 899)]"
  sp_save; sp_case junk unledgered_report
  # noadopt: serve_adopt_json failing says nothing
  printf 'serve_adopt_json() { return 3; }\n' > "$SP_STUBS"
  sp_save; sp_case noadopt unledgered_report
  # noroot: a change, but no workspace to tell
  : > "$SP_STUBS"; printf 'workspaces: {}\n' > "$CEL_REGISTRY"; rm -f "$CEL_SERVE_STATE/unledgered-reported.json"
  sp_save; sp_case noroot unledgered_report
  local c
  for c in first unchanged gone units ident rootfail owed owedfail junk noadopt noroot; do sp_same "$c" || { _ul_down; return 1; }; done
  assert_contains "$(sp_got first mail)" "told bundle-orch (alpha)" || { _ul_down; return 1; }
  assert_contains "$(sp_got first mail)" "Outside every workspace, so reported to workspace alpha's root (the first in the registry): node on port 5173 in /srv/demo." || { _ul_down; return 1; }
  assert_contains "$(sp_got first mail)" "steward: new unledgered preview/dev server(s) in your directory: node on port 5173 in $X/alpha/repos/widget/web" || { _ul_down; return 1; }
  assert_contains "$(sp_got first mail)" "node on port 5173 in $X/alpha/notes (pid 3900003, 100MB, 4000s). Now 3, biggest first:" || { _ul_down; return 1; }
  case "$(sp_got first mail)" in *young*) echo "a young server was reported"; _ul_down; return 1 ;; esac
  assert_contains "$(sp_got first out)" "steward: unledgered preview/dev servers changed." || { _ul_down; return 1; }
  assert_eq "$(sp_got unchanged out)" "" || { _ul_down; return 1; }
  [ "$(grep -c '"from":"steward"' "$T/new.r/unchanged/mail")" = "$(grep -c '"from":"steward"' "$T/new.r/first/mail")" ] \
    || { echo "an unchanged set was reported"; _ul_down; return 1; }
  assert_contains "$(sp_got gone mail)" "Gone: node on port 5173 in $X/alpha/notes. Now 2, biggest first: node on port 5173 in /srv/demo (pid 3900001, 240MB, 4000s); node on port 5173 in $X/alpha/repos/widget/web (pid 3900042, 90MB, 5s)." || { _ul_down; return 1; }
  assert_contains "$(sp_got units mail)" "New: vite-old in /srv/old (pid 3900006, 240MB, 4000s); bundle-preview in $X/alpha/products/bundle (pid 3900007, 30MB, 4000s), told bundle-orch (alpha); api-dev (20MB, 4000s)." || { _ul_down; return 1; }
  assert_contains "$(sp_got ident mail)" "node on port 5173 in /srv/app (pid 3900010, 240MB, 4000s); node a.js in /srv/app (pid 3900011, 90MB, 4000s); node b.js in /srv/app (pid 3900012, 80MB, 4000s); python3 http.server in /srv/app" || { _ul_down; return 1; }
  assert_contains "$(sp_got rootfail out)" "unledgered-server change not delivered to root (alpha) - retried next tick" || { _ul_down; return 1; }
  case "$(sp_got rootfail state)" in *unledgered-reported*) echo "a failed send was recorded"; _ul_down; return 1 ;; esac
  assert_contains "$(sp_got owed mail)" "steward: new unledgered preview/dev server(s) in your directory: node on port 5173 in $X/alpha/.cel/solo/bundle/CEL-x/app" || { _ul_down; return 1; }
  case "$(sp_got owed state)" in *owed*) echo "owed lines delivered but still owed"; _ul_down; return 1 ;; esac
  [ "$(grep -n '"to":"bundle-builder"' "$T/new.r/owed/mail" | head -n1 | cut -d: -f1)" -lt "$(grep -n '"to":"bundle-orch"' "$T/new.r/owed/mail" | head -n1 | cut -d: -f1)" ] \
    || { echo "owners not told in owner order"; _ul_down; return 1; }
  assert_contains "$(sp_got owedfail out)" "unledgered-server note not delivered to bundle-builder (alpha) - retried next tick" || { _ul_down; return 1; }
  assert_contains "$(sp_got owedfail state)" '"owed":"alpha bundle-orch"' || { _ul_down; return 1; }
  assert_contains "$(sp_got junk mail)" "New: node on port 5173 in /srv/demo" || { _ul_down; return 1; }
  case "$(sp_got junk mail)" in *srv/mid*|*srv/young*) echo "the junk min age was not 15"; _ul_down; return 1 ;; esac
  assert_eq "$(sp_got noadopt out)" "" || { _ul_down; return 1; }
  assert_eq "$(sp_got noroot out)" "" || { _ul_down; return 1; }
  case "$(sp_got noroot state)" in *unledgered-reported*) echo "noroot recorded a report"; _ul_down; return 1 ;; esac
  _ul_down
}
