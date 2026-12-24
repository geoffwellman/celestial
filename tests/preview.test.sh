# shellcheck shell=bash
# cel serve preview: an open PR's head, run from the repo's preview: block with no
# provider keys, as a ledgered cel serve server. systemd, gh and the network
# are stubs; git is real (a bare origin carrying refs/pull/7/head).
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/lib/preview.sh"
source "$CEL_ROOT/tests/lib/forgejo-stub.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # the steward's preview sweep is the Rust runtime
source "$CEL_ROOT/tests/lib/ports.sh"

# THE SWEEP IS NATIVE (rust/crates/cel-steward/src/steps/servers.rs): `cel
# steward --step preview_sweep` with this test's environment; bash functions
# its bridge shell should answer differently go in the file PV_STUBS names.
# Prints what the step said, less its timing line.
_psweep() {
  local d b rc=0; d="$(mktemp -d)"
  if [ -n "${PV_STUBS:-}" ]; then cp "$PV_STUBS" "$d/stubs.sh"; else : > "$d/stubs.sh"; fi
  for b in herdr gh; do have "$b" || { printf '#!/usr/bin/env bash\necho "[]"\n' > "$d/$b"; chmod +x "$d/$b"; }; done
  env PATH="$d:$PATH" CEL_BRIDGE_TEST_STUBS="$d/stubs.sh" CEL_STEWARD_STATE="$d/state" CEL_INBOX_DIR="$d/inbox" \
    "$CEL_ROOT/bin/cel" steward --step preview_sweep > "$d/out" 2>&1 || rc=$?
  grep -v '^steward step ' "$d/out" || true
  rm -rf "$d"
  return "$rc"
}

_pv_setup() {
  T="$(mktemp -d)"
  local o="$T/origin.git" w="$T/seedrepo"
  git init -q --bare "$o"; git --git-dir="$o" symbolic-ref HEAD refs/heads/main
  git init -q "$w"; git -C "$w" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$w" push -q "$o" HEAD:refs/heads/main
  printf 'pr work\n' > "$w/app.txt"; git -C "$w" add app.txt
  git -C "$w" -c user.email=t@t -c user.name=t commit -q -m pr
  git -C "$w" push -q "$o" HEAD:refs/pull/7/head
  PV_HEAD="$(git -C "$w" rev-parse HEAD)"
  mkdir -p "$T/ws/repos"
  git clone -q "$o" "$T/ws/repos/widget"
  cat > "$T/ws/workspace.yaml" <<'YAML'
name: alpha
repos:
  - name: widget
    url: git@github.com:acme/widget.git
    preview:
      setup: "echo setup-ran > {data}/setup"
      seed: "echo seeded > {data}/seed"
      cmd: "env > {data}/env.txt; echo {port}/{host} > {data}/args"
      env: { MODE: mock, API: "http://{host}:{port+1}" }
      url: "http://{host}:{port}/app"
YAML
  export CEL_SERVE_STATE="$T/state" CEL_FORGE_GH="$T/gh" CEL_SERVE_SYSTEMD_RUN="$T/systemd-run" \
    CEL_SERVE_SYSTEMCTL="$T/systemctl" CEL_PREVIEW_HOST=127.0.0.1 CEL_PREVIEW_PORT_BASE=46100
  cat > "$T/gh" <<EOF
#!/usr/bin/env bash
st="\$(cat "$T/pr-state" 2>/dev/null || echo OPEN)"
case "\$*" in
  "api user --jq .login") echo geoff ;;
  *) printf '{"number":7,"title":"Widget","state":"%s","headRefOid":"%s","author":{"login":"%s"}}\n' "\$st" "\$(cat "$T/pr-head")" "\$(cat "$T/pr-author" 2>/dev/null || echo geoff)" ;;
esac
EOF
  printf '%s' "$PV_HEAD" > "$T/pr-head"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/systemd-calls"\n' "$T" > "$T/systemd-run"
  # is-active answers from $T/active (absent: inactive), like systemd
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/systemctl-calls"\ncase "$*" in *is-active*) [ -f "%s/active" ];; esac\n' "$T" "$T" > "$T/systemctl"
  chmod +x "$T/gh" "$T/systemd-run" "$T/systemctl"
}
_pv_down() {
  unset CEL_SERVE_STATE CEL_FORGE_GH CEL_SERVE_SYSTEMD_RUN CEL_SERVE_SYSTEMCTL CEL_PREVIEW_HOST CEL_PREVIEW_PORT_BASE
  rm -rf "$T"
}
_pv_wt() { printf '%s/ws/.cel/previews/preview-widget-pr7' "$T"; }

test_preview_checks_out_the_pr_head_and_runs_with_no_provider_keys() {
  _pv_setup
  local out
  out="$(cd "$T/ws" && OPENROUTER_API_KEY=sk-live GH_TOKEN=ghp-x cmd_preview widget#7 --no-wait 2>&1)" \
    || { printf '%s\n' "$out"; _pv_down; return 1; }
  local wt; wt="$(_pv_wt)"
  assert_eq "$(git -C "$wt" rev-parse HEAD)" "$PV_HEAD"
  assert_eq "$(printf '%s' "$out" | tail -1)" "http://127.0.0.1:46100/app"
  assert_contains "$(cat "$T/systemd-calls")" "--unit=cel-serve-preview-widget-pr7"
  assert_eq "$(jq -r .port "$CEL_SERVE_STATE/preview-widget-pr7.json")" "46100"
  # the unit's script, run as the unit would, under a caller full of keys
  OPENROUTER_API_KEY=sk-live GH_TOKEN=ghp-x OMP_GATEWAY_TOKEN=gw bash "$wt.state/run.sh"
  local d="$wt.state/data"
  assert_eq "$(cat "$d/setup")" "setup-ran"
  assert_eq "$(cat "$d/seed")" "seeded"
  assert_eq "$(cat "$d/args")" "46100/127.0.0.1"
  if grep -qE 'OPENROUTER_API_KEY|GH_TOKEN|OMP_GATEWAY_TOKEN' "$d/env.txt"; then
    echo "a caller key reached the preview"; cat "$d/env.txt"; _pv_down; return 1
  fi
  assert_contains "$(cat "$d/env.txt")" "MODE=mock"
  assert_contains "$(cat "$d/env.txt")" "API=http://127.0.0.1:46101"
  assert_contains "$(cat "$d/env.txt")" "PORT=46100"
  _pv_down
}

test_preview_on_the_tailnet_also_prints_localhost_and_forwards_it() {
  _pv_setup
  local out
  out="$(cd "$T/ws" && CEL_PREVIEW_HOST=100.64.0.9 cmd_preview widget#7 --no-wait 2>&1)" || { printf '%s\n' "$out"; _pv_down; return 1; }
  assert_contains "$out" "http://100.64.0.9:46100/app"
  assert_eq "$(printf '%s' "$out" | tail -1)" "http://localhost:46100"
  assert_contains "$(cat "$(_pv_wt).state/run.sh")" "tools/preview/forward.mjs"
  _pv_down
}

# the forwarder itself, against 127.0.0.2 standing in for the tailnet address;
# it listens on 127.0.0.1 at the app's own port, so that port is a reserved one
test_preview_forward_exits_visibly_when_the_app_never_answers() {
  command -v node >/dev/null || return 0
  local port err rc=0
  port_reserve port || return 1
  err="$(CEL_PREVIEW_FORWARD_TRIES=3 CEL_PREVIEW_FORWARD_DELAY_MS=20 \
    timeout 5 node "$CEL_ROOT/tools/preview/forward.mjs" "$port" 127.0.0.2 2>&1 >/dev/null)" || rc=$?
  # 124 would mean it took 127.0.0.1 anyway and sat there forwarding to nothing
  assert_eq "$rc" "1"
  assert_contains "$err" "127.0.0.2:$port never answered"
}

test_preview_forward_relays_once_the_app_answers() {
  command -v node >/dev/null || return 0
  local out port
  port_reserve port || return 1
  out="$(PORT="$port" FWD="$CEL_ROOT/tools/preview/forward.mjs" timeout 10 node -e '
const net = require("net"), { spawn } = require("child_process");
// the readiness probe of the forwarder connects and drops at once, resetting a
// socket this side already wrote to - that reset is expected, not a failure
const port = Number(process.env.PORT);
const up = net.createServer((c) => { c.on("error", () => {}); c.end("hello"); }).listen(port, "127.0.0.2", () => {
  // The forwarder must not inherit stdout: an orphan would hold the $(...)
  // pipe open past `timeout` and turn a 10 s failure into the 120 s test limit.
  const f = spawn(process.execPath, [process.env.FWD, String(port), "127.0.0.2"], { env: { ...process.env, CEL_PREVIEW_FORWARD_DELAY_MS: "20" }, stdio: ["ignore", "ignore", "inherit"] });
  const stop = setTimeout(() => done("no forward (8s)"), 8000);
  const done = (s) => { clearTimeout(stop); console.log(s); f.kill(); up.close(); };
  const attempt = (n) => {
    const c = net.connect(port, "127.0.0.1"); let b = "";
    c.on("data", (d) => (b += d)); c.on("end", () => done(b));
    c.on("error", () => (n ? setTimeout(() => attempt(n - 1), 50) : done("no forward")));
  };
  attempt(100);
});')"
  assert_eq "$out" "hello"
}

test_preview_of_the_same_head_reuses_the_running_one() {
  _pv_setup
  (cd "$T/ws" && cmd_preview widget#7 --no-wait >/dev/null 2>&1)
  local out; out="$(cd "$T/ws" && cmd_preview widget#7 --no-wait 2>&1)"
  assert_contains "$out" "already previewing"
  assert_eq "$(grep -c -- '--unit=' "$T/systemd-calls")" "1"
  _pv_down
}

test_preview_refuses_a_closed_pr_a_repo_without_a_block_and_a_tracked_env_file() {
  _pv_setup
  echo MERGED > "$T/pr-state"
  local out rc=0
  out="$(cd "$T/ws" && cmd_preview widget#7 --no-wait 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "previewed a merged PR"; _pv_down; return 1; }
  assert_contains "$out" "is MERGED"
  echo OPEN > "$T/pr-state"
  printf 'name: alpha\nrepos:\n  - name: widget\n    url: git@github.com:acme/widget.git\n' > "$T/ws/workspace.yaml"
  rc=0; out="$(cd "$T/ws" && cmd_preview widget#7 --no-wait 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "previewed with no preview.cmd"; _pv_down; return 1; }
  assert_contains "$out" "declares no preview.cmd"
  _pv_down
  _pv_setup
  local w="$T/seedrepo"
  printf 'KEY=1\n' > "$w/.env"; git -C "$w" add .env
  git -C "$w" -c user.email=t@t -c user.name=t commit -q -m env
  git -C "$w" push -q -f "$T/origin.git" HEAD:refs/pull/7/head
  git -C "$w" rev-parse HEAD > "$T/pr-head"
  rc=0; out="$(cd "$T/ws" && cmd_preview widget#7 --no-wait 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "previewed a checkout that tracks .env"; _pv_down; return 1; }
  assert_contains "$out" "tracks .env"
  [ ! -d "$(_pv_wt)" ] || { echo "refused checkout left on disk"; _pv_down; return 1; }
  [ ! -f "$CEL_SERVE_STATE/preview-widget-pr7.json" ] || { echo "refused preview started a server"; _pv_down; return 1; }
  _pv_down
}

test_preview_stop_removes_server_checkout_and_ref() {
  _pv_setup
  (cd "$T/ws" && cmd_preview widget#7 --no-wait >/dev/null 2>&1)
  local out; out="$(cmd_preview widget#7 --stop 2>&1)"
  assert_contains "$out" "stopped the preview of widget#7"
  assert_contains "$(cat "$T/systemctl-calls")" "cel-serve-preview-widget-pr7"
  [ ! -f "$CEL_SERVE_STATE/preview-widget-pr7.json" ] || { echo "server record left"; _pv_down; return 1; }
  [ ! -d "$(_pv_wt)" ] || { echo "checkout left"; _pv_down; return 1; }
  ! git -C "$T/ws/repos/widget" rev-parse -q --verify refs/cel/preview/preview-widget-pr7 >/dev/null \
    || { echo "ref left"; _pv_down; return 1; }
  assert_eq "$(preview_list_json)" "[]"
  _pv_down
}

# On GitHub nothing changes: a colleague's PR, by another account with write access, still previews as it always has.
test_github_pr_by_another_account_with_write_access_still_previews() {
  _pv_setup
  printf 'colleague\n' > "$T/pr-author"
  local out
  out="$(cd "$T/ws" && cmd_preview widget#7 --no-wait 2>&1)" || { printf '%s\n' "$out"; _pv_down; return 1; }
  assert_eq "$(git -C "$(_pv_wt)" rev-parse HEAD)" "$(cat "$T/pr-head")" || { _pv_down; return 1; }
  _pv_down
}

# The steward's sweep reads a PR's state through _preview_pr_state (the forge seam): OPEN, CLOSED or MERGED for GitHub, and
# the same for a Forgejo PR, with nothing for a repo no forge names.
test_preview_pr_state_is_the_forges_state_for_github_and_forgejo() {
  _pv_setup
  assert_eq "$(_preview_pr_state "$T/ws" widget 7)" "OPEN" || { _pv_down; return 1; }
  echo MERGED > "$T/pr-state"
  assert_eq "$(_preview_pr_state "$T/ws" widget 7)" "MERGED" || { _pv_down; return 1; }
  _pv_down
  _pvf_setup
  assert_eq "$(_preview_pr_state "$T/ws" gizmo 31)" "OPEN" || { _pvf_down; return 1; }
  assert_eq "$(STUB_FJ_STATE=closed _preview_pr_state "$T/ws" gizmo 31)" "CLOSED" || { _pvf_down; return 1; }
  assert_eq "$(_preview_pr_state "$T/ws" nowhere 31)" "" || { _pvf_down; return 1; }
  _pvf_down
}

test_preview_sweep_stops_merged_prs_and_keeps_open_ones() {
  _pv_setup
  (cd "$T/ws" && cmd_preview widget#7 --no-wait >/dev/null 2>&1)
  _psweep >/dev/null 2>&1
  [ -d "$(_pv_wt)" ] || { echo "open PR's preview was removed"; _pv_down; return 1; }
  assert_eq "$(preview_list_json | jq -r '.[0].running')" "true"
  echo MERGED > "$T/pr-state"
  _psweep >/dev/null 2>&1
  [ ! -d "$(_pv_wt)" ] || { echo "merged PR's preview kept"; _pv_down; return 1; }
  [ ! -f "$CEL_SERVE_STATE/preview-widget-pr7.json" ] || { echo "merged PR's server kept"; _pv_down; return 1; }
  _pv_down
}

# A partial, empty or corrupt record removes nothing but itself: a missing
# key read as "null" or "" must never become a path relative to the caller.
test_preview_teardown_of_a_broken_record_touches_nothing_on_disk() {
  _pv_setup
  mkdir -p "$CEL_SERVE_STATE/previews" "$T/cwd/null.state" "$T/cwd/.state" "$T/cwd/null"
  local rec
  for rec in '{}' '' 'not json' '{"repodir":"relative","worktree":"/tmp/elsewhere"}'; do
    printf '%s' "$rec" > "$CEL_SERVE_STATE/previews/preview-widget-pr7.json"
    (cd "$T/cwd" && _preview_teardown preview-widget-pr7 >/dev/null 2>&1)
    [ -d "$T/cwd/null.state" ] && [ -d "$T/cwd/.state" ] && [ -d "$T/cwd/null" ] \
      || { echo "record '$rec' removed a cwd-relative path"; _pv_down; return 1; }
    [ ! -f "$CEL_SERVE_STATE/previews/preview-widget-pr7.json" ] || { echo "record '$rec' kept"; _pv_down; return 1; }
  done
  _pv_down
}

# The steward must not tear down a preview that is still starting: its record
# exists (so a refusal can clean up) before its server does.
test_preview_sweep_leaves_a_starting_preview_alone() {
  _pv_setup
  mkdir -p "$CEL_SERVE_STATE/previews" "$(_pv_wt)"
  jq -n --arg r "$T/ws/repos/widget" --arg w "$(_pv_wt)" \
    '{name:"preview-widget-pr7",repodir:$r,worktree:$w}' > "$CEL_SERVE_STATE/previews/preview-widget-pr7.json"
  _psweep >/dev/null 2>&1
  [ -d "$(_pv_wt)" ] || { echo "sweep removed a starting preview"; _pv_down; return 1; }
  touch -d '-20 minutes' "$CEL_SERVE_STATE/previews/preview-widget-pr7.json"
  _psweep >/dev/null 2>&1
  [ ! -d "$(_pv_wt)" ] || { echo "sweep kept a start that died"; _pv_down; return 1; }
  _pv_down
}

# A new head replaces the running preview: the old unit is stopped and its
# failed state cleared before the same unit name is started again
# (systemd-run refuses a name still loaded), and a start that fails leaves
# nothing recorded.
test_preview_restart_on_a_new_head_clears_the_unit_and_a_failed_start_rolls_back() {
  _pv_setup
  (cd "$T/ws" && cmd_preview widget#7 --no-wait >/dev/null 2>&1)
  local w="$T/seedrepo"
  printf 'v2\n' > "$w/app.txt"; git -C "$w" -c user.email=t@t -c user.name=t commit -qam v2
  git -C "$w" push -q -f "$T/origin.git" HEAD:refs/pull/7/head; git -C "$w" rev-parse HEAD > "$T/pr-head"
  : > "$T/systemctl-calls"
  (cd "$T/ws" && cmd_preview widget#7 --no-wait >/dev/null 2>&1) || { cat "$T/systemctl-calls"; _pv_down; return 1; }
  local calls; calls="$(cat "$T/systemctl-calls")"
  assert_contains "$calls" "stop cel-serve-preview-widget-pr7.service"
  assert_contains "$calls" "reset-failed cel-serve-preview-widget-pr7.service"
  assert_contains "$(cat "$T/systemd-calls")" "CollectMode=inactive-or-failed"
  assert_eq "$(git -C "$(_pv_wt)" rev-parse HEAD)" "$(cat "$T/pr-head")"
  # a unit that is somehow still running refuses the start, and rolls back
  touch "$T/active"
  printf 'v3\n' > "$w/app.txt"; git -C "$w" -c user.email=t@t -c user.name=t commit -qam v3
  git -C "$w" push -q -f "$T/origin.git" HEAD:refs/pull/7/head; git -C "$w" rev-parse HEAD > "$T/pr-head"
  rm -f "$CEL_SERVE_STATE/preview-widget-pr7.json"   # its record lost, the unit still up
  local out rc=0; out="$(cd "$T/ws" && cmd_preview widget#7 --no-wait 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "started over a running unit: $out"; _pv_down; return 1; }
  assert_contains "$out" "nothing is left running or recorded"
  [ ! -f "$CEL_SERVE_STATE/previews/preview-widget-pr7.json" ] || { echo "failed start left a preview record"; _pv_down; return 1; }
  [ ! -d "$(_pv_wt)" ] || { echo "failed start left its checkout"; _pv_down; return 1; }
  _pv_down
}

# A QA AGENT'S PREVIEW IS ITS OWN: `--qa <focus>` gives it a name, unit,
# checkout and record of its own beside anyone's plain preview of the PR,
# `--head` pins it to the head the agent was started for, and retirement
# (preview_qa_stop) removes that one and nothing else.
test_preview_for_a_qa_agent_is_its_own_and_pinned_to_its_head() {
  _pv_setup
  local out qa="$T/ws/.cel/previews/preview-widget-pr7-qa-browser"
  out="$(cd "$T/ws" && cmd_preview widget#7 --qa browser --head 0123456789abcdef0123456789abcdef01234567 --no-wait 2>&1)" \
    && { echo "a preview of another head started: $out"; _pv_down; return 1; }
  assert_contains "$out" "is at ${PV_HEAD:0:12}, not 0123456789ab" || { _pv_down; return 1; }
  [ ! -e "$qa" ] || { echo "a refused preview left a checkout"; _pv_down; return 1; }
  out="$(cd "$T/ws" && cmd_preview widget#7 --qa speed --no-wait 2>&1)" && { _pv_down; return 1; }
  assert_contains "$out" "no qa focus 'speed' - have: browser exploratory mobile-device" || { _pv_down; return 1; }
  (cd "$T/ws" && cmd_preview widget#7 --no-wait >/dev/null 2>&1) || { _pv_down; return 1; }
  out="$(cd "$T/ws" && CEL_INBOX_ME=widget-pr-7-qa-browser cmd_preview widget#7 --qa browser --head "$PV_HEAD" --no-wait 2>&1)" \
    || { printf '%s\n' "$out"; _pv_down; return 1; }
  assert_eq "$(git -C "$qa" rev-parse HEAD)" "$PV_HEAD" || { _pv_down; return 1; }
  assert_contains "$(cat "$T/systemd-calls")" "--unit=cel-serve-preview-widget-pr7-qa-browser" || { _pv_down; return 1; }
  assert_eq "$(jq -r .qa "$CEL_SERVE_STATE/previews/preview-widget-pr7-qa-browser.json")" browser || { _pv_down; return 1; }
  assert_eq "$(jq -r .owner "$CEL_SERVE_STATE/preview-widget-pr7-qa-browser.json")" widget-pr-7-qa-browser || { _pv_down; return 1; }
  # its app runs with a private, empty HOME of its own (the plain one keeps the real one)
  bash "$qa.state/run.sh" >/dev/null 2>&1; bash "$(_pv_wt).state/run.sh" >/dev/null 2>&1
  assert_contains "$(cat "$qa.state/data/env.txt")" "HOME=$qa.state/home" || { _pv_down; return 1; }
  [ -d "$qa.state/home" ] && [ -z "$(ls -A "$qa.state/home")" ] || { echo "the qa HOME is not private and empty"; _pv_down; return 1; }
  assert_contains "$(cat "$(_pv_wt).state/data/env.txt")" "HOME=$HOME" || { _pv_down; return 1; }
  preview_qa_stop widget 7 browser >/dev/null 2>&1
  [ ! -e "$qa" ] || { echo "the qa checkout outlived its retirement"; _pv_down; return 1; }
  [ ! -f "$CEL_SERVE_STATE/previews/preview-widget-pr7-qa-browser.json" ] || { echo "the qa preview record outlived it"; _pv_down; return 1; }
  [ -d "$(_pv_wt)" ] && [ -f "$CEL_SERVE_STATE/previews/preview-widget-pr7.json" ] || { echo "retiring the qa agent took the plain preview"; _pv_down; return 1; }
  # and --stop with --qa stops that one only
  (cd "$T/ws" && cmd_preview widget#7 --qa browser --no-wait >/dev/null 2>&1) || { _pv_down; return 1; }
  out="$(cmd_preview widget#7 --qa browser --stop 2>&1)"
  assert_contains "$out" "stopped the browser QA preview of widget#7" || { _pv_down; return 1; }
  [ ! -e "$qa" ] && [ -d "$(_pv_wt)" ] || { _pv_down; return 1; }
  _pv_down
}
# A QA PREVIEW THAT WILL NOT STOP IS NOT FORGOTTEN: retirement's stop fails
# loudly and keeps the record and checkout; the steward's sweep stops it once
# no live agent bears its owner's name, and leaves it while one does.
test_preview_qa_stop_failure_is_retried_by_the_sweep() {
  _pv_setup
  local qa="$T/ws/.cel/previews/preview-widget-pr7-qa-browser"
  (cd "$T/ws" && CEL_INBOX_ME=widget-pr-7-qa-browser cmd_preview widget#7 --qa browser --no-wait >/dev/null 2>&1) || { _pv_down; return 1; }
  local real_stop; real_stop="$(declare -f serve_stop)"
  serve_stop() { return 1; }
  preview_qa_stop widget 7 browser >/dev/null 2>&1 && { echo "a failed stop reported success"; _pv_down; return 1; }
  [ -d "$qa" ] && [ -f "$CEL_SERVE_STATE/previews/preview-widget-pr7-qa-browser.json" ] || { echo "a failed stop dropped the record"; _pv_down; return 1; }
  eval "$real_stop"
  printf '%s\n' "cel_agent_list() { printf '{\"result\":{\"agents\":[{\"name\":\"widget-pr-7-qa-browser\",\"pane_id\":\"w1:p1\"}]}}'; }" > "$T/live.sh"
  PV_STUBS="$T/live.sh" _psweep >/dev/null 2>&1
  [ -d "$qa" ] || { echo "the sweep stopped a live QA agent's preview"; _pv_down; return 1; }
  printf '%s\n' "cel_agent_list() { printf '{\"result\":{\"agents\":[]}}'; }" > "$T/none.sh"
  local out; out="$(PV_STUBS="$T/none.sh" _psweep 2>&1)"
  assert_contains "$out" "its QA agent widget-pr-7-qa-browser is gone" || { _pv_down; return 1; }
  [ ! -e "$qa" ] && [ ! -f "$CEL_SERVE_STATE/previews/preview-widget-pr7-qa-browser.json" ] || { echo "the sweep left the orphaned QA preview"; _pv_down; return 1; }
  _pv_down
}

# A permanent server is never a sweep's to stop - not even one whose name a
# preview record also carries.
test_preview_sweep_never_stops_a_permanent_server() {
  _pv_setup
  mkdir -p "$CEL_SERVE_STATE/previews"
  jq -n '{name:"preview-widget-pr7",unit:"preview-widget-pr7",kind:"unit",owner:"shop-orch",workspace:"alpha",permanent:true,ttl_seconds:null}' \
    > "$CEL_SERVE_STATE/preview-widget-pr7.json"
  jq -n --arg r "$T/ws/repos/widget" --arg w "$(_pv_wt)" \
    '{name:"preview-widget-pr7",repodir:$r,worktree:$w,head:"x",slug:"acme/widget",pr:7}' > "$CEL_SERVE_STATE/previews/preview-widget-pr7.json"
  echo MERGED > "$T/pr-state"
  local out; out="$(_psweep 2>&1)" || { echo "the sweep failed on a permanent name: $out"; _pv_down; return 1; }
  [ -z "$out" ] || { echo "the sweep spoke about a permanent server it skips: $out"; _pv_down; return 1; }
  [ -f "$CEL_SERVE_STATE/preview-widget-pr7.json" ] || { echo "the preview sweep dropped a permanent server"; _pv_down; return 1; }
  ! grep -q 'stop' "$T/systemctl-calls" 2>/dev/null || { echo "the preview sweep stopped a permanent server"; _pv_down; return 1; }
  _pv_down
}

# A PREVIEW'S TEARDOWN PRUNES NO ONE ELSE: stopping one preview removes its own checkout and record and leaves every
# other worktree's entry in the same repo, even a checkout that is out of view while the teardown runs.
test_preview_stop_keeps_another_checkouts_entry_while_its_folder_is_out_of_view() {
  _pv_setup
  (cd "$T/ws" && cmd_preview widget#7 --no-wait >/dev/null 2>&1)
  local other="$T/ws/reviews/widget-pr-9"
  mkdir -p "$T/ws/reviews"
  git -C "$T/ws/repos/widget" worktree add -q --detach "$other" HEAD
  mv "$other" "$other.out-of-view"
  cmd_preview widget#7 --stop >/dev/null 2>&1
  mv "$other.out-of-view" "$other"
  [ ! -d "$(_pv_wt)" ] || { echo "the preview's checkout was kept"; _pv_down; return 1; }
  git -C "$other" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "stopping a preview pruned another checkout's entry"; _pv_down; return 1; }
  _pv_down
}

# ---- a Forgejo repo, through the forge stub (tests/lib/forgejo-stub.sh) ----
# gizmo's PR 31 sits at a real commit, served as refs/pull/31/head the way Forgejo serves every PR's head. The stub
# answers the forge: the author is geoff, who is also GET /user (this workspace's account); STUB_FJ_HEAD, STUB_FJ_STATE
# and STUB_FJ_LOGIN move the PR. gh is a stub that logs and fails: no Forgejo call may reach GitHub.
_pvf_setup() { # [YAML lines appended to the repo's block]
  T="$(mktemp -d)"
  local o="$T/origin.git" w="$T/seedrepo"
  git init -q --bare "$o"; git --git-dir="$o" symbolic-ref HEAD refs/heads/main
  git init -q "$w"; git -C "$w" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$w" push -q "$o" HEAD:refs/heads/main
  printf 'pr work\n' > "$w/app.txt"; git -C "$w" add app.txt
  git -C "$w" -c user.email=t@t -c user.name=t commit -q -m pr
  git -C "$w" push -q "$o" HEAD:refs/pull/31/head
  PVF_HEAD="$(git -C "$w" rev-parse HEAD)"
  mkdir -p "$T/ws/repos"; git clone -q "$o" "$T/ws/repos/gizmo"
  cat > "$T/ws/workspace.yaml" <<YAML
name: alpha
repos:
  - name: gizmo
    url: git@forgejo-ct.internal:geoff/gizmo.git
    forge: forgejo
    host: http://forgejo.internal
    preview:
      setup: "echo setup-ran > {data}/setup"
      cmd: "env > {data}/env.txt; echo {port}/{host} > {data}/args"
      env: { MODE: mock }
      url: "http://{host}:{port}/app"
${1:-}
YAML
  _forgejo_stub "$T/fj"
  printf '#!/usr/bin/env bash\necho "gh was called: $*" >> "%s/gh.log"\nexit 9\n' "$T" > "$T/gh"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/systemd-calls"\n' "$T" > "$T/systemd-run"
  printf '#!/usr/bin/env bash\ncase "$*" in *is-active*) exit 3 ;; esac\nexit 0\n' > "$T/systemctl"
  chmod +x "$T/gh" "$T/systemd-run" "$T/systemctl"
  export CEL_FORGE_GH="$T/gh" CEL_SERVE_STATE="$T/state" CEL_SERVE_SYSTEMD_RUN="$T/systemd-run" \
    CEL_SERVE_SYSTEMCTL="$T/systemctl" CEL_PREVIEW_HOST=127.0.0.1 CEL_PREVIEW_PORT_BASE=46300
  export STUB_FJ_HEAD="$PVF_HEAD"
}
_pvf_down() {
  unset CEL_FORGE_GH CEL_SERVE_STATE CEL_SERVE_SYSTEMD_RUN CEL_SERVE_SYSTEMCTL CEL_PREVIEW_HOST CEL_PREVIEW_PORT_BASE
  unset STUB_FJ_HEAD STUB_FJ_STATE STUB_FJ_LOGIN CEL_FORGE_CURL CEL_TESTING FJ_TOKEN
  rm -rf "$T"
}

test_forgejo_pr_is_previewed_at_its_exact_head_and_its_token_stays_out_of_argv_logs_and_env() {
  _pvf_setup
  local out wt hit
  out="$(cd "$T/ws" && cmd_preview gizmo#31 --no-wait 2>&1)" || { printf '%s\n' "$out"; _pvf_down; return 1; }
  wt="$T/ws/.cel/previews/preview-gizmo-pr31"
  assert_eq "$(git -C "$wt" rev-parse HEAD)" "$PVF_HEAD" || { _pvf_down; return 1; }
  assert_eq "$(printf '%s' "$out" | tail -1)" "http://127.0.0.1:46300/app" || { _pvf_down; return 1; }
  assert_contains "$(cat "$FJ_LOG")" "GET http://forgejo.internal/api/v1/repos/geoff/gizmo/pulls/31" || { _pvf_down; return 1; }
  [ ! -s "$T/gh.log" ] || { echo "a Forgejo PR reached gh: $(cat "$T/gh.log")"; _pvf_down; return 1; }
  # the unit's script, run as the unit runs it, by a caller full of keys
  OPENROUTER_API_KEY=sk-live GH_TOKEN=ghp-x bash "$wt.state/run.sh" >/dev/null 2>&1 \
    || { echo "the preview's run script failed"; _pvf_down; return 1; }
  assert_eq "$(cat "$wt.state/data/args")" "46300/127.0.0.1" || { _pvf_down; return 1; }
  # THE TOKEN: in no argv, no log and no environment a preview ran in. It went to curl on stdin, and only there.
  printf '%s\n' "$out" > "$T/out.txt"
  hit="$(grep -rlF -- "$FJ_TOKEN" "$FJ_ARGV_LOG" "$T/systemd-calls" "$T/out.txt" "$wt.state" "$T/state" 2>/dev/null || true)"
  [ -z "$hit" ] || { echo "the forge token reached: $hit"; _pvf_down; return 1; }
  assert_contains "$(cat "$FJ_STDIN_LOG")" "$FJ_TOKEN" || { _pvf_down; return 1; }
  _pvf_down
}

test_forgejo_preview_refuses_a_closed_a_moved_and_a_strangers_pr_and_starts_nothing() {
  _pvf_setup
  local out
  out="$(cd "$T/ws" && STUB_FJ_STATE=closed cmd_preview gizmo#31 --no-wait 2>&1)" && { echo "previewed a closed PR"; _pvf_down; return 1; }
  assert_contains "$out" "only an open PR is previewed" || { _pvf_down; return 1; }
  out="$(cd "$T/ws" && STUB_FJ_LOGIN=stranger cmd_preview gizmo#31 --no-wait 2>&1)" && { echo "previewed a stranger's PR"; _pvf_down; return 1; }
  assert_contains "$out" "opened by 'stranger'" || { _pvf_down; return 1; }
  # the forge names a head the ref does not hold: the fetched head is checked against it, and refused
  out="$(cd "$T/ws" && STUB_FJ_HEAD=1111111111111111111111111111111111111111 cmd_preview gizmo#31 --no-wait 2>&1)" \
    && { echo "previewed a head the forge moved past"; _pvf_down; return 1; }
  assert_contains "$out" "the PR moved" || { _pvf_down; return 1; }
  # a caller started for an older head: refused, the new head not run
  out="$(cd "$T/ws" && cmd_preview gizmo#31 --no-wait --head 2222222222222222222222222222222222222222 2>&1)" \
    && { echo "ran a head other than the one asked for"; _pvf_down; return 1; }
  assert_contains "$out" "the PR moved since that head" || { _pvf_down; return 1; }
  [ ! -e "$T/systemd-calls" ] || { echo "a refused preview started a unit: $(cat "$T/systemd-calls")"; _pvf_down; return 1; }
  [ ! -e "$T/ws/.cel/previews/preview-gizmo-pr31" ] || { echo "a refused preview left a checkout"; _pvf_down; return 1; }
  _pvf_down
}

test_forgejo_preview_runs_a_pr_by_an_author_pr_authors_lists() {
  _pvf_setup "    pr_authors: [stranger]"
  local out
  out="$(cd "$T/ws" && STUB_FJ_LOGIN=stranger cmd_preview gizmo#31 --no-wait 2>&1)" || { printf '%s\n' "$out"; _pvf_down; return 1; }
  assert_eq "$(git -C "$T/ws/.cel/previews/preview-gizmo-pr31" rev-parse HEAD)" "$PVF_HEAD" || { _pvf_down; return 1; }
  _pvf_down
}

test_preview_block_key_cel_does_not_read_is_refused_by_name_before_any_forge_call() {
  _pvf_setup "      page: [{name: home, path: /}]"
  local out
  out="$(cd "$T/ws" && cmd_preview gizmo#31 --no-wait 2>&1)" && { echo "previewed with a key cel does not read"; _pvf_down; return 1; }
  assert_contains "$out" "preview.page" || { _pvf_down; return 1; }
  assert_contains "$out" "cel does not read" || { _pvf_down; return 1; }
  [ ! -s "$FJ_LOG" ] || { echo "the refusal came after a forge call: $(cat "$FJ_LOG")"; _pvf_down; return 1; }
  _pvf_down
}

test_preview_unknown_keys_are_named_per_block_and_per_page() {
  _pvf_setup "      pages:
        - {name: home, path: /, whn: [app.txt]}"
  assert_eq "$(ws_repo_preview_unknown "$T/ws" gizmo | paste -sd' ' -)" "preview.pages[].whn" || { _pvf_down; return 1; }
  assert_eq "$(ws_repo_preview_unknown "$T/ws" gizmo say)" "preview.pages[].whn (it may be: default, name, path, when)" || { _pvf_down; return 1; }
  _pvf_down
}

test_preview_unknown_keys_in_a_sign_in_are_named_with_the_keys_that_may_stand_there() {
  _pvf_setup "      signin: { sed: x, steps: [{ fil: '#p', with: '{secret}' }] }"
  assert_eq "$(ws_repo_preview_unknown "$T/ws" gizmo say)" "$(printf '%s\n' \
    'preview.signin.sed (it may be: done, env, path, seed, steps)' 'preview.signin.steps[].fil (it may be: click, fill, wait, with)')" || { _pvf_down; return 1; }
  _pvf_down
}

# A SIGN-IN THAT COULD NOT KEEP ITS LOGIN THE RECORDER'S OWN, or could reach real data, is refused by what is wrong with it.
test_preview_sign_in_faults_are_named() {
  T="$(mktemp -d)"; mkdir -p "$T/ws"
  local good='steps: [{ fill: "#p", with: "{secret}" }, { click: button }], done: nav, env: { PW: "{secret}" }' got fail=0 block want
  while IFS='|' read -r block want; do
    printf 'name: alpha\nrepos:\n  - name: widget\n    preview: %s\n' "$block" > "$T/ws/workspace.yaml"
    got="$(ws_repo_preview_signin_faults "$T/ws" widget)" || { echo "unreadable: $block"; fail=1; continue; }
    [ "$got" = "$want" ] || { printf 'block  %s\nwanted %s\ngot    %s\n' "$block" "$want" "$got"; fail=1; }
  done <<CASES
{ cmd: x }|
{ cmd: x, signin: { $good } }|
{ cmd: x, signin: { steps: [{ fill: "#p", with: "{secret}" }], done: nav, seed: 'add "\$CEL_SIGNIN_SECRET"' } }|
{ cmd: x, signin: [a] }|preview.signin must be a map of path, steps, done, env and seed
{ cmd: x, signin: { steps: [{ fill: "#p", with: hunter2 }], done: nav, env: { PW: "{secret}" } } }|preview.signin.steps never fill {secret} - a sign-in uses the login cel makes for that one recording, never a fixed one
{ cmd: x, signin: { steps: [{ fill: "#p", with: "{secret}" }], done: nav, env: { PW: hunter2 } } }|nothing gives the app the test login - put {secret} in preview.signin.env, or read \$CEL_SIGNIN_SECRET in preview.signin.seed
{ cmd: x, signin: { steps: [{ fill: "#p", with: "{secret}" }, { fill: "#q" }], done: nav, env: { PW: "{secret}" } } }|preview.signin.steps, step 2, must be one of { fill: <selector>, with: <text> }, { click: <selector> } or { wait: <selector> }
{ cmd: x, signin: { steps: [{ fill: "#p", with: "{secret}" }], env: { PW: "{secret}" } } }|preview.signin.done must name an element that only a signed-in page has
{ cmd: x, signin: { path: "//elsewhere", $good } }|preview.signin.path must be a path from /
{ cmd: x, seed: "cp -a $HOME/widget-data/. {data}/", signin: { $good } }|preview.seed names the home folder - a preview that signs in runs on test data only
{ cmd: "run --config ~/.widget", signin: { $good } }|preview.cmd names the home folder - a preview that signs in runs on test data only
{ cmd: x, env: { CONF: "\${HOME}/.widget" }, signin: { $good } }|the value of CONF names the home folder - a preview that signs in runs on test data only
{ cmd: x, env: { CONF: "$HOME" }, signin: { $good } }|the value of CONF names the home folder - a preview that signs in runs on test data only
{ cmd: x, env: { CONF: "$HOME-of-another/x" }, signin: { $good } }|
{ cmd: x, env: { HOME: /srv/widget }, signin: { $good } }|a preview that signs in may not set HOME - cel gives it an empty one
{ cmd: x, seed: "cp -a ~/widget-data {data}" }|
CASES
  rm -rf "$T"
  return "$fail"
}

# a2: another device can open a plain preview, so it never has a login - nothing of the block's sign-in runs in it.
test_a_plain_preview_never_has_a_sign_in() {
  _pv_setup
  python3 - "$T/ws/workspace.yaml" "$T" <<'PY'
import sys
p, t = sys.argv[1:]
s = open(p).read()
open(p, "w").write(s + f'''      signin:
        env: {{ APP_PASSWORD: "{{secret}}" }}
        seed: "touch {t}/signin-seeded"
        steps: [{{ fill: "#p", with: "{{secret}}" }}]
        done: nav
''')
PY
  (cd "$T/ws" && cmd_preview widget#7 --no-wait) >"$T/out" 2>&1 || { cat "$T/out"; _pv_down; return 1; }
  /bin/bash "$(_pv_wt).state/run.sh" || { echo "the run script failed"; _pv_down; return 1; }
  assert_eq "$(cat "$(_pv_wt).state/data/seed")" seeded || { _pv_down; return 1; }
  if grep -qE 'CEL_SIGNIN|APP_PASSWORD' "$(_pv_wt).state/data/env.txt" "$(_pv_wt).state/run.sh"; then echo "a plain preview has a sign-in"; _pv_down; return 1; fi
  [ ! -e "$T/signin-seeded" ] && [ ! -e "$(_pv_wt).state/signin.env" ] || { echo "a plain preview ran the sign-in's part"; _pv_down; return 1; }
  _pv_down
}

# A PREVIEW'S FIXED PATH IS CUT AGAIN AFTER ITS FOLDER WAS REMOVED BEHIND CEL'S BACK: a new head tears the old checkout down
# (its folder already gone, so its record is the one left) and checks the new head out at the same path. A checkout out of
# view meanwhile keeps its entry.
test_preview_new_head_after_its_folder_was_removed_checks_out_again_and_keeps_another_entry() {
  _pv_setup
  (cd "$T/ws" && cmd_preview widget#7 --no-wait >/dev/null 2>&1)
  local other="$T/ws/reviews/widget-pr-9"
  mkdir -p "$T/ws/reviews"
  git -C "$T/ws/repos/widget" worktree add -q --detach "$other" HEAD
  rm -rf "$(_pv_wt)"
  local w="$T/seedrepo"
  printf 'v2\n' > "$w/app.txt"; git -C "$w" -c user.email=t@t -c user.name=t commit -qam v2
  git -C "$w" push -q -f "$T/origin.git" HEAD:refs/pull/7/head; git -C "$w" rev-parse HEAD > "$T/pr-head"
  mv "$other" "$other.out-of-view"
  local out rc=0
  out="$(cd "$T/ws" && cmd_preview widget#7 --no-wait 2>&1)" || rc=$?
  mv "$other.out-of-view" "$other"
  [ "$rc" -eq 0 ] || { echo "the new head was not previewed: $out"; _pv_down; return 1; }
  assert_eq "$(git -C "$(_pv_wt)" rev-parse HEAD)" "$(cat "$T/pr-head")" || { _pv_down; return 1; }
  git -C "$other" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "the preview's fixed path pruned another checkout's entry"; _pv_down; return 1; }
  _pv_down
}
