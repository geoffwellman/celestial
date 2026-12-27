# shellcheck shell=bash
# Rex server restarts (the safety net) and the managed rex upgrade, against a
# fake Rex server, fake apt and a fake `cel` that plays the canonical launch.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/needs.sh"
source "$CEL_ROOT/lib/steward.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # the steward's alerts to root go through `cel inbox` (Rust)

_rg_setup() {
  RT="$(mktemp -d)"
  export CEL_REX_STATE="$RT/state" CEL_REX_BIN="$RT/bin/rex" CEL_ORCH_SESSIONS="$RT/sessions.json"
  export CEL_INBOX_DIR="$RT/inbox" CEL_REGISTRY="$RT/registry.yaml" CEL_STEWARD_STATE="$RT/steward-state"
  export CEL_REX_RESUME_SETTLE_SECS=0 CEL_REX_RESUME_RETRY_SECS=0 CEL_REX_ADMIT_POLLS=100 CEL_REX_SERVER_WAIT_TENTHS=20 REXT_LOG="$RT/relaunched" CEL_INBOX_NOTIFY=0
  export REXT_SRV="$RT/srv" REXT_CALLS="$RT/calls"
  # A restored terminal's shell is the user's login shell: zsh, as fake Rex says.
  export CEL_REX_LOGIN_SHELL=zsh
  # The reviewer registry and gc's retirement counts a restore reconciles.
  export CEL_REVIEWERS_STATE="$RT/reviewers.json" CEL_GC_RETIRE_STATE="$RT/retire.json"
  _STEWARD_STATE="$CEL_STEWARD_STATE"
  mkdir -p "$RT/bin" "$RT/celroot/bin" "$RT/ws" "$CEL_REX_STATE" "$CEL_INBOX_DIR" "$REXT_SRV/sess"
  # No Herdr agents: the roster a reviewer's reconcile reads is Rex's alone.
  printf '#!/bin/sh\n[ "$*" = "agent list" ] || exit 1\necho %s\n' "'{\"result\":{\"agents\":[]}}'" > "$RT/bin/herdr"
  chmod +x "$RT/bin/herdr"
  export PATH="$RT/bin:$PATH"
  # The plane as installed, except `cel` itself (below).
  local e
  for e in "$CEL_ROOT"/*; do [ "${e##*/}" = bin ] || ln -s "$e" "$RT/celroot/${e##*/}"; done
  printf 'name: alpha\nrepos: [{name: widget}]\n' > "$RT/ws/workspace.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/ws"}\n' "$RT" > "$CEL_REGISTRY"
  printf '{}' > "$CEL_ORCH_SESSIONS"
  # The old server: tailnet on, API revision 0, persistent.
  printf instance-A > "$REXT_SRV/instance"; printf running > "$REXT_SRV/tailscale"
  printf 0 > "$REXT_SRV/api"; printf v1 > "$REXT_SRV/version"; printf false > "$REXT_SRV/exit_empty"
  # The Rex server. Sessions are files <id>, one line per terminal:
  # "<label>\t<block>\t<pid|>\t<window|>\t<kind|>" - window "w" when empty;
  # kind "shell" a login shell Rex restored there (zsh, idle unless a real
  # child runs under it; $REXT_SRV/busy.<block> names a program in front of
  # it), else the program <pid> runs. The label is the first line's. A
  # session whose last terminal closes keeps a line with no block. Closes and
  # kills are recorded in $REXT_CALLS. An --exit-empty server exits when its
  # last session closes.
  cat > "$RT/bin/rex" <<'SH'
#!/bin/bash
[ "$1" = --autostart=false ] || { echo "autostart was not refused: $*" >&2; exit 9; }
shift
S="$REXT_SRV"
[ -s "$S/instance" ] || exit 1
opt() { local f="$1"; shift; while [ $# -gt 0 ]; do [ "$1" = "$f" ] && { printf '%s' "${2:-}"; return 0; }; shift; done; return 1; }
windows() { # <session-file> [window] -> the windows, as Rex lists them
  awk -F'\t' -v w="${2:-}" '$2 != "" { win = ($4 == "" ? "w" : $4); if (w == "" || w == win) print win "\t" $2 }' "$1" \
    | jq -Rsc 'split("\n") | map(select(length > 0) | split("\t")) | group_by(.[0])
        | map({window_id: .[0][0], layers: [{blocks: map({block_id: .[1]})}]})'
}
drop() { # <session-file> <awk condition on $2 (block) / $4 (window)>: closes those terminals
  local f="$1" l rest
  awk -F'\t' "$2"' { print $3 }' "$f" | while read -r p; do [ -z "$p" ] || { pkill -P "$p"; kill "$p"; } 2>/dev/null; done
  l="$(head -n 1 "$f" | cut -f1)"; rest="$(awk -F'\t' "!($2)" "$f" | awk -F'\t' '$2 != ""')"
  if [ -n "$rest" ]; then printf '%s\n' "$rest" > "$f"; else printf '%s\t\t\t\t\n' "$l" > "$f"; fi
}
case "$*" in
  'server status --json')
    jq -n --arg i "$(cat "$S/instance")" --arg t "$(cat "$S/tailscale")" --argjson a "$(cat "$S/api")" \
      --arg v "$(cat "$S/version")" --argjson e "$(cat "$S/exit_empty")" \
      '{instance_id:$i, rex_version:$v, api_revision:$a, exit_empty:$e, tailscale:{state:$t}}' ;;
  'server tailscale on') echo 'tailscale on' >> "$REXT_CALLS"; printf running > "$S/tailscale" ;;
  'ls --json')
    for f in "$S"/sess/*; do [ -f "$f" ] || continue
      jq -nc --arg s "${f##*/}" --arg l "$(head -n 1 "$f" | cut -f1)" '{session_id:$s,label:$l}'
    done | jq -sc '{sessions: .}' ;;
  'session inspect '*' --json')
    f="$S/sess/$3"; [ -f "$f" ] || exit 1
    jq -n --arg s "$3" --argjson w "$(windows "$f")" '{session_id:$s, windows:$w}' ;;
  'window inspect '*)
    f="$S/sess/$(opt -s "$@")"; [ -f "$f" ] || exit 1
    jq -ne --arg s "${f##*/}" --argjson w "$(windows "$f" "$3")" '$w[0] // empty | {session_id:$s} + .' ;;
  'window ls '*)
    f="$S/sess/$(opt -s "$@")"; [ -f "$f" ] || exit 1
    jq -n --arg s "${f##*/}" --argjson w "$(windows "$f")" '{session_id:$s, windows:($w | map({window_id}))}' ;;
  'window close '*)
    s="$(opt -s "$@")"; w="${*: -1}"; f="$S/sess/$s"
    [ -f "$f" ] && [ "$(windows "$f" "$w")" != '[]' ] || exit 1
    echo "window close $s $w" >> "$REXT_CALLS"
    drop "$f" "(\$4 == \"$w\" || (\$4 == \"\" && \"$w\" == \"w\"))" ;;
  'block call process {} '*)
    f="$S/sess/$(opt -s "$@")"; w="$(opt -w "$@")"; b="$(opt -b "$@")"; [ -f "$f" ] || exit 1
    # read through a separator that is not whitespace, so an empty field stays one
    IFS=$'\x1f' read -r l bb p win k < <(awk -F'\t' -v OFS=$'\x1f' -v b="$b" -v w="$w" '$2 == b && (w == "" || w == ($4 == "" ? "w" : $4)) { $1 = $1; print }' "$f")
    [ -n "$bb" ] || exit 1
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
      if [ "$k" = shell ]; then
        # as real Rex reports a restored shell: child and foreground the same process
        fg="$p" fn=zsh; if [ -s "$S/busy.$b" ]; then fg=$((p + 1)) fn="$(cat "$S/busy.$b")"; fi
        jq -n --argjson p "$p" --argjson f "$fg" --arg fn "$fn" --argjson u "$(id -u)" --arg user "$(id -un)" \
          'def proc($p; $n): {pid:$p, user_id:$u, user:$user, name:$n, path:("/usr/bin/" + $n), invoked_path:("/usr/bin/" + $n), argv0:("/usr/bin/" + $n), cwd:"/"};
           {last_exit:null, child:proc($p; "zsh"), foreground:proc($f; $fn), home:"/home/fixture"}'
      else jq -n --argjson p "$p" '{child:{pid:$p, name:"runtime"},foreground:{pid:$p, name:"runtime"},last_exit:null}'; fi
    else printf '{"last_exit":{"exit_code":0}}\n'; fi ;;
  'block close '*)
    s="$(opt -s "$@")"; b="${*: -1}"; f="$S/sess/$s"
    [ -f "$f" ] && awk -F'\t' -v b="$b" '$2 == b { found = 1 } END { exit !found }' "$f" || exit 1
    echo "block close $s $b" >> "$REXT_CALLS"
    drop "$f" "\$2 == \"$b\"" ;;
  # What the terminal last showed (an OpenCode launcher's refusal line).
  'capture -s '*) cat "$S/capture" 2>/dev/null ;;
  'kill '*)
    echo "kill $2" >> "$REXT_CALLS"; [ ! -e "$S/kill-fails" ] || exit 1
    [ ! -f "$S/sess/$2" ] || drop "$S/sess/$2" 1
    rm -f "$S/sess/$2"
    if [ "$(cat "$S/exit_empty")" = true ] && [ -z "$(ls "$S/sess")" ]; then : > "$S/instance"; fi ;;
  *) exit 1 ;;
esac
SH
  # `cel agent start ...`: the canonical launch, played: a NEW runtime in a new Rex
  # session under the same receipt, as _rex_launch would publish it. It needs a
  # running server (REX_AUTOSTART=false). Product "broken" is refused. A
  # product's attempts file scripts its next launches, one line each:
  #   refuse:<line>  the launch prints <line> and fails, starting nothing
  #   raced:<line>   it fails so, but the agent is up anyway (another launch)
  #   dies:<line>    an OpenCode launch: it returns, then its launcher refuses
  #                  with <line> (its terminal shows it) and the runtime exits
  cat > "$RT/celroot/bin/cel" <<'SH'
#!/bin/bash
# `cel pr view <repo>#<n> ...`: what the forge says, from $REXT_SRV/pr-<n>
# (none: unreadable). `cel inbox send ...`: recorded in $REXT_SRV/briefs, and
# refused while $REXT_SRV/inbox-fails exists. Neither is a launch. `cel gc
# retire-target ...`: the real one, the restore's reconcile.
case "$1 $2" in
  'pr view') n="${3#*#}"; [ -f "$REXT_SRV/pr-$n" ] || exit 1; cat "$REXT_SRV/pr-$n"; exit 0 ;;
  'inbox send') printf '%s\n' "$*" >> "$REXT_SRV/briefs"; [ ! -e "$REXT_SRV/inbox-fails" ] || { echo 'cel inbox: mailbox unavailable' >&2; exit 1; }; exit 0 ;;
  'sandbox status') cat "$XDG_DATA_HOME/cel/sandbox/receipts/$3.json"; exit $? ;;
  'gc retire-target') exec "$CEL_SUITE_RT_BIN" "$@" ;;
esac
printf '%s|%s\n' "${REX_AUTOSTART:-}" "$*" >> "$REXT_LOG"
# `cel agent start reviewer --repo r --pr n ...`: the canonical door, played.
# Off a Herdr pane only Rex can open it; a recorded row it cannot confirm live
# refuses it (that is what a restore reconciles first); $REXT_SRV/refuse-<n>
# refuses PR <n>. Otherwise a fresh runtime in a new Rex session, under the
# reviewer's own receipt.
if [ "$1 $2 $3" = 'agent start reviewer' ]; then
  repo="" pr="" backend=herdr
  while [ $# -gt 0 ]; do
    case "$1" in --repo) repo="$2"; shift 2 ;; --pr) pr="$2"; shift 2 ;; --session-backend) backend="$2"; shift 2 ;; *) shift ;; esac
  done
  [ "$backend" = rex ] || { echo 'cel agent start: not inside a herdr pane (no HERDR_WORKSPACE_ID)' >&2; exit 1; }
  [ -s "$REXT_SRV/instance" ] || { echo 'Error: no Rex server is running' >&2; exit 1; }
  [ ! -e "$REXT_SRV/refuse-$pr" ] || { echo "cel agent start reviewer: the box agent budget is full - no checkout changed" >&2; exit 1; }
  if jq -e --arg r "$repo" --arg p "$pr" 'any(.[]?; .repo == $r and (.pr | tostring) == $p)' "$CEL_REVIEWERS_STATE" >/dev/null 2>&1; then
    echo "cel agent start reviewer: recorded reviewer for $repo#$pr is not confirmed live; reconcile its canonical retirement before relaunching" >&2; exit 1
  fi
  name="$repo-pr-$pr-review"
  sleep 300 >/dev/null 2>&1 &
  pid=$!
  printf '%s\tblock:new\t%s\n' "$name" "$pid" > "$REXT_SRV/sess/session:new-$name"
  s="$(cat "/proc/$pid/stat")"; s="${s##*) }"; set -- $s
  jq --argjson p "$pid" --arg s "${20}" --arg n "$name" \
    '.pid=$p | .pid_start=$s | .agent_status="idle" | .rex_session=("session:new-" + $n) | .rex_block="block:new" | .pane_id=("rex/session:new-" + $n + "/block:new")' \
    "$CEL_REX_STATE/$name.json" > "$CEL_REX_STATE/$name.tmp" && mv "$CEL_REX_STATE/$name.tmp" "$CEL_REX_STATE/$name.json"
  exit 0
fi
product="" lane=""
while [ $# -gt 0 ]; do
  case "$1" in --product) product="$2"; shift 2 ;; --lane) lane="$2"; shift 2 ;; *) shift ;; esac
done
[ -s "$REXT_SRV/instance" ] || { echo 'Error: no Rex server is running' >&2; exit 1; }
[ "$product" != broken ] || { echo 'cel agent start: the launch was refused' >&2; exit 1; }
name="$product-${lane:-orch}"
attempt=""
if [ -s "$REXT_SRV/attempts-$product" ]; then
  attempt="$(head -n 1 "$REXT_SRV/attempts-$product")"; sed -i 1d "$REXT_SRV/attempts-$product"
fi
case "$attempt" in refuse:*) echo "${attempt#refuse:}" >&2; exit 1 ;; esac
# stopfail:<line>: the restart path - the dead launch's terminal is stopped
# through rex_agent_stop - and then the relaunch fails with <line>
case "$attempt" in stopfail:*)
  [ -f "$REXT_SRV/receipt-$name" ] || cp "$CEL_REX_STATE/$name.json" "$REXT_SRV/receipt-$name"
  . "$CEL_ROOT/lib/common.sh"; . "$CEL_ROOT/lib/run.sh"
  rex_agent_stop "$(jq -r .pane_id "$CEL_REX_STATE/$name.json")"
  echo "${attempt#stopfail:}" >&2; exit 1 ;;
esac
# A launch writes its whole receipt: the one it replaces may be gone.
[ -f "$REXT_SRV/receipt-$name" ] || cp "$CEL_REX_STATE/$name.json" "$REXT_SRV/receipt-$name"
agent=omp
case "$attempt" in
  dies:*|stuck:*) agent=opencode; printf '%s\n' "${attempt#*:}" > "$REXT_SRV/capture"
    case "$attempt" in stuck:*) : > "$REXT_SRV/kill-fails" ;; esac
    sleep 1 >/dev/null 2>&1 & ;;
  *) sleep 300 >/dev/null 2>&1 & ;;
esac
pid=$!
# An omp launch comes back in its own session, a new terminal beside its old
# one in that window (which the played launch leaves as it is); an OpenCode
# one, or one whose session is gone, in a new session.
s="$(jq -r '.rex_session // ""' "$REXT_SRV/receipt-$name")"; b="$(jq -r '.rex_block // ""' "$REXT_SRV/receipt-$name")"
if [ "$agent" = omp ] && [ -n "$s" ] && [ -f "$REXT_SRV/sess/$s" ]; then
  w="$(awk -F'\t' -v b="$b" '$2 == b { print $4 }' "$REXT_SRV/sess/$s")"
  printf '%s\tblock:new-%s\t%s\t%s\t\n' "$name" "$name" "$pid" "$w" >> "$REXT_SRV/sess/$s"
  b="block:new-$name"
else
  s="session:new-$name" b=block:new
  printf '%s\t%s\t%s\n' "$name" "$b" "$pid" > "$REXT_SRV/sess/$s"
fi
st="$(cat "/proc/$pid/stat")"; st="${st##*) }"; set -- $st
jq --argjson p "$pid" --arg st "${20}" --arg a "$agent" --arg s "$s" --arg b "$b" \
  '.pid=$p | .pid_start=$st | .agent_status="working" | .agent=$a | .rex_session=$s | .rex_block=$b | .pane_id=("rex/" + $s + "/" + $b)' \
  "$REXT_SRV/receipt-$name" > "$CEL_REX_STATE/$name.tmp" && mv "$CEL_REX_STATE/$name.tmp" "$CEL_REX_STATE/$name.json"
case "$attempt" in raced:*) echo "${attempt#raced:}" >&2; exit 1 ;; esac
SH
  chmod +x "$RT/bin/rex" "$RT/celroot/bin/cel"
  # A server cel starts: persistent, a new instance, the newer API, and (to
  # prove the fallback) without the tailnet. It restores what was saved.
  _rex_server_start() {
    echo "start ${1:-}" >> "$REXT_CALLS"
    printf off > "$REXT_SRV/tailscale"; printf 10 > "$REXT_SRV/api"; printf v2 > "$REXT_SRV/version"
    printf false > "$REXT_SRV/exit_empty"; printf 'instance-cel%s' "$RANDOM" > "$REXT_SRV/instance"
  }
}

_rg_down() {
  local f p
  for f in "$CEL_REX_STATE"/*.json; do
    if [ -f "$f" ] && _rex_live "$f"; then kill "$(jq -r .pid "$f")" 2>/dev/null || true; fi
  done
  [ -z "${RG_PIDS:-}" ] || kill $RG_PIDS 2>/dev/null || true
  for p in $(cat "$RT/shell-pids" 2>/dev/null); do { pkill -P "$p"; kill "$p"; } 2>/dev/null || true; done
  unset CEL_REX_STATE CEL_REX_BIN CEL_ORCH_SESSIONS CEL_INBOX_DIR CEL_REGISTRY CEL_STEWARD_STATE REXT_LOG REXT_SRV REXT_CALLS CEL_REX_LOGIN_SHELL
  rm -rf "$RT"
}

_rg_detached_sleep() { sleep 300 >/dev/null 2>&1 & printf '%s' "$!"; }
# A detached shell running a background job of its own (a real child).
_rg_detached_job() {
  local p i
  p="$(/bin/sh -c 'sleep 300 & wait' >/dev/null 2>&1 & printf '%s' "$!")"
  for ((i = 0; i < 100; i++)); do [ -z "$(cat /proc/"$p"/task/*/children 2>/dev/null)" ] || break; sleep 0.05; done
  printf '%s' "$p"
}

# A live managed launch in its own Rex session: a real process, its receipt
# and (when resumable) its relaunch line and saved session.
_rg_agent() { # <name> <role> <status> [relaunch-json]
  local name="$1" role="$2" status="$3" relaunch="${4:-null}" cwd="$RT/ws/products/${1%-*}" pid start
  mkdir -p "$cwd"
  # Detached (reparented), as a runtime under a Rex server is: nothing here
  # has to reap it, so a killed one is gone rather than a lingering zombie.
  pid="$(_rg_detached_sleep)"
  RG_PIDS="${RG_PIDS:-} $pid"
  start="$(_rex_pid_start "$pid")"
  printf '%s\tblock:%s\t%s\n' "$name" "$name" "$pid" > "$REXT_SRV/sess/session:$name"
  jq -n --arg n "$name" --arg role "$role" --arg st "$status" --arg cwd "$cwd" --arg ws "$RT/ws" \
    --argjson pid "$pid" --arg start "$start" --argjson relaunch "$relaunch" --arg sess "$RT/sessions/$name.jsonl" \
    '{name:$n,agent:"omp",cwd:$cwd,role:$role,workspace:$ws,repo:"widget",pr:"7",backend:"rex",
      rex_session:("session:" + $n),rex_block:("block:" + $n),pane_id:("rex/session:" + $n + "/block:" + $n),pid:$pid,pid_start:$start,
      agent_status:$st,agent_session:{value:$sess}}
     | if $relaunch != null then .relaunch=$relaunch else . end' > "$CEL_REX_STATE/$name.json"
  _run_sessions_record "$cwd" "$RT/sessions/$name.jsonl" omp
}
_rg_line() { printf '%s\0' run orchestrator --product "$1" --workspace alpha --session-backend rex --model m1 | jq -Rsc 'split("\u0000") | .[:-1]'; }
# A live Rex reviewer of widget#<n>, recorded in the reviewer registry as
# `cel agent start reviewer` records it; _rg_pr says what its forge answers.
RG_HEAD=abcdef0123456789abcdef0123456789abcdef01
_rg_reviewer() { # <n>
  local name="widget-pr-$1-review"
  _rg_agent "$name" reviewer idle
  jq --arg p "$1" '.pr=$p | .agent="pi"' "$CEL_REX_STATE/$name.json" > "$RT/r.json" && mv "$RT/r.json" "$CEL_REX_STATE/$name.json"
  reviewers_record "$RT/ws" widget "$1" "$(jq -r .pane_id "$CEL_REX_STATE/$name.json")" "$name"
  reviewers_write "$(reviewers_rows | jq 'map(.backend = "rex")')"
}
_rg_pr() { # <n> <open|merged|closed>
  jq -n --argjson n "$1" --arg s "$2" --arg h "$RG_HEAD" '{number: $n, state: $s, head_sha: $h, url: "https://forge.invalid/acme/widget/pull/\($n)"}' > "$REXT_SRV/pr-$1"
}

# Everything the server ran ends with it. The server that answers next is a
# client autostart: --exit-empty, no tailnet, API revision 10, and every saved
# session back under the same session, window and block ids, each terminal
# running a fresh login shell (a real idle process; one with a background job
# where $REXT_SRV/bgjob.<block> exists) - as a real Rex restart leaves them.
# "" = none answers.
_rg_server_restart() { # <new-instance|"">
  local f i l b p w k
  for f in "$CEL_REX_STATE"/*.json; do
    if [ -f "$f" ]; then kill "$(jq -r .pid "$f")" 2>/dev/null || true; fi
  done
  for f in "$CEL_REX_STATE"/*.json; do
    for ((i = 0; i < 100; i++)); do { [ -f "$f" ] && _rex_live "$f"; } || break; sleep 0.05; done
  done
  for f in "$REXT_SRV"/sess/*; do
    [ -f "$f" ] || continue
    while IFS=$'\x1f' read -r l b p w k; do
      if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then { pkill -P "$p"; kill "$p"; } 2>/dev/null || true; fi
      if [ -z "$b" ]; then printf '%s\t\t\t\t\n' "$l"; continue; fi
      if [ -e "$REXT_SRV/bgjob.$b" ]; then p="$(_rg_detached_job)"; else p="$(_rg_detached_sleep)"; fi
      printf '%s\n' "$p" >> "$RT/shell-pids"
      printf '%s\t%s\t%s\t%s\tshell\n' "$l" "$b" "$p" "$w"
    done < <(awk -F'\t' -v OFS=$'\x1f' '{ $1 = $1; print }' "$f") > "$f.new"
    mv "$f.new" "$f"
  done
  printf off > "$REXT_SRV/tailscale"; printf 10 > "$REXT_SRV/api"; printf v2 > "$REXT_SRV/version"
  printf true > "$REXT_SRV/exit_empty"; printf '%s' "$1" > "$REXT_SRV/instance"
}

test_rex_server_restart_resumes_each_previously_live_agent_exactly_once() {
  needs_proc_children || return 0
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_agent broken-orch orchestrator idle "$(_rg_line broken)"
  _rg_agent stopped-orch solo idle "$(_rg_line stopped)"
  _rg_agent retiring-orch solo idle "$(_rg_line retiring)"
  _rg_agent widget-pr-7-review reviewer idle
  local out
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$out" ""   # the first observation has nothing to compare with
  # Deliberate ends before the restart: a stop removes the receipt, a
  # retirement writes its prepared packet first.
  kill "$(jq -r .pid "$CEL_REX_STATE/stopped-orch.json")"; rm -f "$CEL_REX_STATE/stopped-orch.json"
  mkdir -p "$CEL_REX_STATE/retirements"
  : > "$CEL_REX_STATE/retirements/retiring-orch-$(jq -r .pid "$CEL_REX_STATE/retiring-orch.json")-$(jq -r .pid_start "$CEL_REX_STATE/retiring-orch.json")-u.json"
  _rg_server_restart instance-B

  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$(sed -n 1p <<<"$out")" "$(printf 'generation\tinstance-A\tinstance-B')"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s\t%s' "$RT/ws" "$RT/sessions/alpha-orch.jsonl")"
  assert_contains "$out" "$(printf 'failed\tbroken-orch\t%s\tcel agent start: the launch was refused' "$RT/ws")"
  assert_contains "$out" "$(printf 'skipped\tstopped-orch\t\tstopped or retired since')"
  assert_contains "$out" "$(printf 'skipped\tretiring-orch\t%s\tits retirement had begun' "$RT/ws")"
  # A reviewer never resumes: it is reconciled, then its PR asked of its
  # forge, which here does not answer - so it is held with the line by hand.
  assert_contains "$out" "$(printf 'held\twidget-pr-7-review\t%s\tits runtime ended with the server and its row was reconciled, but widget#7 could not be read from its forge, so it was not relaunched - if it is still open: cel agent start reviewer --repo widget --pr 7 --workspace alpha --session-backend rex' "$RT/ws")"
  # The server is described before and after; the API revision was 0.
  assert_contains "$out" "$(printf 'server\tversion\t\trex v1, API revision 0 -> rex v2, API revision 10')"
  # Only the two with a canonical line were run, through their own line,
  # and never allowed to start a Rex server inside the caller's cgroup.
  assert_eq "$(cat "$REXT_LOG")" "$(printf 'false|agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1\nfalse|agent start orchestrator --product broken --workspace alpha --session-backend rex --model m1')"
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'resumed agent is not alive'; _rg_down; return 1; }

  # ONCE for what came back: later ticks never resume alpha again. The failed
  # one is owed, and each later tick tries it through its own line again.
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"$'\n'"$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$(grep -c '^owed' <<<"$out")" 2
  assert_eq "$(grep -c "$(printf '^failed\tbroken-orch')" <<<"$out")" 2
  ! grep -q 'alpha-orch' <<<"$out" || { echo "a resumed agent was touched again: $out"; _rg_down; return 1; }
  assert_eq "$(grep -c 'product alpha' "$REXT_LOG")" 1
  assert_eq "$(grep -c 'product broken' "$REXT_LOG")" 3
  _rg_down
}

# ── a resume that ran out of time is retried once ───────────────────────────
# A restart that resumes <product>-orch, its launches scripted by the given
# attempts (see the fake cel). Prints the restore's rows.
_rg_resume_with_attempts() { # <product> <attempt>...
  local p="$1"; shift
  _rg_agent "$p-orch" solo idle "$(_rg_line "$p")"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  printf '%s\n' "$@" > "$REXT_SRV/attempts-$p"
  _rg_server_restart instance-B
  CEL_ROOT="$RT/celroot" rex_generation_tick
}
_RG_TIMEOUT='OpenCode guarded private launch refused (reason=plugin_request_timeout)'

test_rex_resume_that_timed_out_is_retried_once_and_resumed_without_a_failure() {
  _rg_setup
  local out
  out="$(_rg_resume_with_attempts alpha "refuse:$_RG_TIMEOUT")"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s\t%s' "$RT/ws" "$RT/sessions/alpha-orch.jsonl")"
  case "$out" in *failed*) echo "a resumed retry was reported as a failure: $out"; _rg_down; return 1 ;; esac
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 2
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'retried agent is not alive'; _rg_down; return 1; }
  _rg_down
}

# The real shape: `cel agent start` returns, then the OpenCode launcher refuses on
# its timeout. The restore waits for it, takes the refusal from its terminal
# (which it closes), and retries through the line recorded before.
test_rex_resume_retries_an_opencode_launcher_that_timed_out_after_cel_run_returned() {
  _rg_setup
  local out
  out="$(_rg_resume_with_attempts alpha "dies:OpenCode guarded private launch refused (reason=models_not_admitted)")"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s' "$RT/ws")"
  case "$out" in *failed*) echo "a resumed retry was reported as a failure: $out"; _rg_down; return 1 ;; esac
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 2
  assert_contains "$(cat "$REXT_CALLS")" 'kill session:new-alpha-orch'
  _rg_down
}

test_rex_resume_that_times_out_twice_is_reported_once_saying_it_was_retried() {
  _rg_setup
  local out
  out="$(_rg_resume_with_attempts alpha "refuse:$_RG_TIMEOUT" "refuse:$_RG_TIMEOUT")"
  assert_eq "$(grep -c '^failed' <<<"$out")" 1
  assert_contains "$out" "$(printf 'failed\talpha-orch\t%s\t%s - retried once, 0s after its first attempt also failed (%s)' "$RT/ws" "$_RG_TIMEOUT" "$_RG_TIMEOUT")"
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 2
  # Still owed: the next tick tries it a third time, through the same line,
  # and (the launcher answering now) it comes back; nothing is owed after.
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s' "$RT/ws")"
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 3
  assert_eq "$(rex_resume_owed)" ""
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  _rg_down
}

test_rex_resume_refused_for_a_reason_other_than_time_is_not_retried() {
  local out reason
  for reason in guard_inactive session_identity model_unscoped; do
    _rg_setup
    out="$(_rg_resume_with_attempts alpha "refuse:OpenCode guarded private launch refused (reason=$reason)")"
    assert_contains "$out" "$(printf 'failed\talpha-orch\t%s\tOpenCode guarded private launch refused (reason=%s)' "$RT/ws" "$reason")"
    case "$out" in *retried*) echo "a $reason refusal was retried: $out"; _rg_down; return 1 ;; esac
    assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 1
    _rg_down
  done
}

# Never a duplicate: an agent that is up again by the time of the retry
# (another launch brought it back) is left alone.
test_rex_resume_retry_never_relaunches_an_agent_live_by_then() {
  _rg_setup
  local out
  out="$(_rg_resume_with_attempts alpha "raced:$_RG_TIMEOUT")"
  assert_contains "$out" "$(printf 'skipped\talpha-orch\t%s\trunning again before its retry, so not relaunched' "$RT/ws")"
  case "$out" in *failed*) echo "a live agent was reported as failed: $out"; _rg_down; return 1 ;; esac
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 1
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'the live agent did not survive'; _rg_down; return 1; }
  _rg_down
}

# A first attempt whose dead terminal could not be closed is not retried (a
# retry would open a second terminal); the failure names the open one.
test_rex_resume_with_an_unclosed_dead_terminal_is_not_retried() {
  _rg_setup
  local out
  out="$(_rg_resume_with_attempts alpha "stuck:$_RG_TIMEOUT")"
  assert_contains "$out" "$(printf 'failed\talpha-orch\t%s\t%s; its Rex terminal rex/session:new-alpha-orch/block:new could not be closed' "$RT/ws" "$_RG_TIMEOUT")"
  case "$out" in *retried*) echo "retried with a terminal open: $out"; rm -f "$REXT_SRV/kill-fails"; _rg_down; return 1 ;; esac
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 1
  rm -f "$REXT_SRV/kill-fails"
  _rg_down
}

# A manual relaunch that lands during the wait (and has since exited) means
# no retry: the receipt is no longer the failed attempt's.
test_rex_resume_retry_skips_an_agent_relaunched_during_the_wait() {
  _rg_setup
  local out pid
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  printf '%s\n' "refuse:$_RG_TIMEOUT" > "$REXT_SRV/attempts-alpha"
  _rg_server_restart instance-B
  CEL_ROOT="$RT/celroot" CEL_REX_RESUME_RETRY_SECS=3 rex_generation_tick > "$RT/out" &
  local tick=$!
  for ((i = 0; i < 50; i++)); do [ "$(wc -l < "$REXT_LOG" 2>/dev/null | tr -d ' ')" = 1 ] && break; sleep 0.1; done
  sleep 0.5
  REX_AUTOSTART=false "$RT/celroot/bin/cel" agent start orchestrator --product alpha 2>/dev/null
  pid="$(jq -r .pid "$CEL_REX_STATE/alpha-orch.json")"; kill "$pid"
  wait "$tick"
  out="$(cat "$RT/out")"
  assert_contains "$out" "$(printf 'skipped\talpha-orch\t%s\trelaunched or stopped since its failed attempt, so not retried' "$RT/ws")"
  ! grep -q '^failed' <<<"$out" || { echo "reported as failed: $out"; _rg_down; return 1; }
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 2   # the first attempt and the manual one
  _rg_down
}

# The retries in one pass are capped; one past the cap is reported, not run.
test_rex_resume_retries_past_the_cap_are_reported_not_run() {
  _rg_setup
  local out
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_agent beta-orch solo idle "$(_rg_line beta)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  printf '%s\n' "refuse:$_RG_TIMEOUT" "refuse:$_RG_TIMEOUT" > "$REXT_SRV/attempts-alpha"
  printf '%s\n' "refuse:$_RG_TIMEOUT" "refuse:$_RG_TIMEOUT" > "$REXT_SRV/attempts-beta"
  _rg_server_restart instance-B
  out="$(CEL_ROOT="$RT/celroot" CEL_REX_RESUME_RETRY_MAX=1 rex_generation_tick)"
  assert_eq "$(grep -c 'retry skipped: restore time cap' <<<"$out")" 1
  assert_eq "$(grep -c 'retried once' <<<"$out")" 1
  assert_eq "$(grep -c '^failed' <<<"$out")" 2
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 3
  _rg_down
}

# The restarted server serves the tailnet again because the old one did; the
# agents resume beside their old terminals; then only the shells the restart
# left in those terminals - the ones the receipts name - are closed, each its
# own terminal, never a session. A session under the same label that no
# receipt names - a restored shell, or one somebody is running - is left as
# it is. The reviewer's restored shell goes last, with its reconcile.
test_rex_restart_restores_tailnet_and_closes_only_dead_restored_shells() {
  needs_proc_children || return 0
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_agent widget-pr-7-review reviewer idle
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  local other; other="$(_rg_detached_sleep)"; RG_PIDS="$RG_PIDS $other"
  printf 'alpha-orch\tblock:2\t%s\n' "$other" > "$REXT_SRV/sess/session:shell2"
  _rg_server_restart instance-B
  other="$(_rg_detached_sleep)"; RG_PIDS="$RG_PIDS $other"
  printf 'alpha-orch\tblock:3\t%s\n' "$other" > "$REXT_SRV/sess/session:busy"
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'server\ttailscale\t\ttailnet serving restored (the new server came up off)')" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'resumed\talpha-orch')" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'server\tshells\t\tclosed the shell a Rex restart left in the old terminal of: alpha-orch')" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'server\tshells\t\tclosed the old terminal a Rex restart left of the reviewers: widget-pr-7-review')" || { _rg_down; return 1; }
  assert_eq "$(cat "$REXT_CALLS")" "$(printf 'tailscale on\nblock close session:alpha-orch block:alpha-orch\nkill session:widget-pr-7-review')" || { _rg_down; return 1; }
  assert_eq "$(cat "$REXT_SRV/tailscale")" running || { _rg_down; return 1; }
  [ -f "$REXT_SRV/sess/session:shell2" ] && [ -f "$REXT_SRV/sess/session:busy" ] || { echo 'closed a session by its label'; _rg_down; return 1; }
  _rg_down
}

# Nothing is closed before the resumes, so the --exit-empty server a client
# autostart left keeps answering for them: no second server is started, the
# agent resumes into it, and only after that does its old terminal's shell
# close - beside the resumed agent, in the session that still holds it.
test_rex_restart_never_resumes_into_an_exited_exit_empty_server() {
  needs_proc_children || return 0
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$(cat "$REXT_CALLS")" "$(printf 'tailscale on\nblock close session:alpha-orch block:alpha-orch')" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'resumed\talpha-orch')" || { _rg_down; return 1; }
  assert_eq "$(cat "$REXT_SRV/instance")" instance-B || { _rg_down; return 1; }
  assert_eq "$(cut -f2 "$REXT_SRV/sess/session:alpha-orch")" block:new-alpha-orch || { _rg_down; return 1; }
  assert_eq "$(cat "$REXT_LOG")" 'false|agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1' || { _rg_down; return 1; }
  # The generation now is the server that answered: the next tick is quiet.
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_generation_tick)" "" || { _rg_down; return 1; }
  _rg_down
}

# THE SHELL A RESTART LEAVES (seen on the box after a managed upgrade: every
# session back with its agent's old terminal running a fresh idle zsh). Each
# agent resumes beside its old terminal in its own session, and that shell is
# closed - only that terminal: the session and its window stay, holding the
# resumed agent alone. The summary names whose shells closed.
test_rex_restart_closes_the_restored_shell_beside_each_resumed_agent() {
  needs_proc_children || return 0
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_agent beta-orch solo idle "$(_rg_line beta)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  local out name
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  for name in alpha-orch beta-orch; do
    assert_contains "$out" "$(printf 'resumed\t%s' "$name")" || { echo "$out"; _rg_down; return 1; }
    assert_contains "$(cat "$REXT_CALLS")" "block close session:$name block:$name" || { _rg_down; return 1; }
    assert_eq "$(cut -f2 "$REXT_SRV/sess/session:$name")" "block:new-$name" || { _rg_down; return 1; }
    _rex_live "$CEL_REX_STATE/$name.json" || { echo "$name is not alive"; _rg_down; return 1; }
  done
  assert_contains "$out" "$(printf 'server\tshells\t\tclosed the shell a Rex restart left in the old terminal of: alpha-orch, beta-orch')" || { _rg_down; return 1; }
  ! grep -E -q '^(kill|window close) ' "$REXT_CALLS" || { echo "closed more than a terminal: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  _rg_down
}

# NEVER AN OWNER'S OR A BUSY SHELL. The owner's own window in an agent's
# session and his split beside an agent's terminal are terminals no receipt
# names: the restart restores shells in them too, and they stay. An agent's
# old terminal whose shell has a program in front of it, or a background job,
# is not idle: it stays, and the summary says why.
test_rex_restart_never_closes_an_owner_shell_or_a_busy_shell() {
  needs_proc_children || return 0
  _rg_setup
  local name p
  for name in alpha-orch beta-orch gamma-orch delta-orch; do _rg_agent "$name" solo idle "$(_rg_line "${name%-orch}")"; done
  p="$(_rg_detached_sleep)"; RG_PIDS="$RG_PIDS $p"
  printf 'alpha-orch\tblock:owner-window\t%s\twindow:owner\t\n' "$p" >> "$REXT_SRV/sess/session:alpha-orch"
  p="$(_rg_detached_sleep)"; RG_PIDS="$RG_PIDS $p"
  printf 'beta-orch\tblock:owner-split\t%s\t\t\n' "$p" >> "$REXT_SRV/sess/session:beta-orch"
  printf vim > "$REXT_SRV/busy.block:gamma-orch"
  : > "$REXT_SRV/bgjob.block:delta-orch"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  for name in alpha-orch beta-orch gamma-orch delta-orch; do
    assert_contains "$out" "$(printf 'resumed\t%s' "$name")" || { echo "$out"; _rg_down; return 1; }
  done
  # the agents' own idle shells closed, the owner's beside them kept, alive
  assert_eq "$(grep '^block close ' "$REXT_CALLS" | sort)" "$(printf 'block close session:alpha-orch block:alpha-orch\nblock close session:beta-orch block:beta-orch')" || { cat "$REXT_CALLS"; _rg_down; return 1; }
  for p in alpha-orch:block:owner-window beta-orch:block:owner-split gamma-orch:block:gamma-orch delta-orch:block:delta-orch; do
    name="${p%%:*}"; p="${p#*:}"
    p="$(awk -F'\t' -v b="$p" '$2 == b { print $3 }' "$REXT_SRV/sess/session:$name")"
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null || { echo "a kept terminal of $name was ended"; _rg_down; return 1; }
  done
  assert_contains "$out" "$(printf 'server\tshells\t\tclosed the shell a Rex restart left in the old terminal of: alpha-orch, beta-orch')" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'server\tshells\t\tkept the old terminal of: delta-orch (its shell runs a background job), gamma-orch (it runs a program (vim))')" || { _rg_down; return 1; }
  ! grep -E -q '^(kill|window close) ' "$REXT_CALLS" || { echo "closed more than a terminal: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  _rg_down
}

# The agents the restore does not bring back leave restored shells too: a
# held agent's (no line to resume through), a team member's window in its
# product agent's session, and a dead reviewer's. Each is closed, by its own
# receipt; the reviewer's, proven a restored idle shell, lets it reconcile -
# its row dropped - and the reviewer of the open PR starts again.
test_rex_restart_closes_a_held_agents_and_a_dead_reviewers_restored_shell() {
  needs_proc_children || return 0
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_agent beta-orch solo idle
  _rg_reviewer 7; _rg_pr 7 open
  local name=alpha-login-qa pid
  pid="$(_rg_detached_sleep)"; RG_PIDS="$RG_PIDS $pid"
  jq -n --arg n "$name" --arg ws "$RT/ws" --argjson pid "$pid" --arg start "$(_rex_pid_start "$pid")" \
    '{name:$n,agent:"pi",cwd:$ws,role:"member",workspace:$ws,backend:"rex",team:"login",
      rex_scope:"window",rex_host:"alpha-orch",rex_window:("window:" + $n),
      rex_session:"session:alpha-orch",rex_block:("block:" + $n),pane_id:("rex/session:alpha-orch/block:" + $n),
      pid:$pid,pid_start:$start,agent_status:"idle"}' > "$CEL_REX_STATE/$name.json"
  printf 'alpha-orch\tblock:%s\t%s\twindow:%s\t\n' "$name" "$pid" "$name" >> "$REXT_SRV/sess/session:alpha-orch"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'held\tbeta-orch\t')" || { echo "$out"; _rg_down; return 1; }
  assert_contains "$out" "$(printf 'held\talpha-login-qa\t')" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'relaunched\twidget-pr-7-review\t%s\twidget#7 is open' "$RT/ws")" || { echo "$out"; _rg_down; return 1; }
  assert_eq "$(reviewers_rows | jq length)" 0 || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'server\tshells\t\tclosed the shell a Rex restart left in the old terminal of: alpha-login-qa, beta-orch, alpha-orch')" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'server\tshells\t\tclosed the old terminal a Rex restart left of the reviewers: widget-pr-7-review')" || { _rg_down; return 1; }
  assert_contains "$(cat "$REXT_CALLS")" 'block close session:alpha-orch block:alpha-login-qa' || { _rg_down; return 1; }
  assert_contains "$(cat "$REXT_CALLS")" 'block close session:beta-orch block:beta-orch' || { _rg_down; return 1; }
  assert_contains "$(cat "$REXT_CALLS")" 'kill session:widget-pr-7-review' || { _rg_down; return 1; }
  # the product agent's session keeps it; only its own old terminal went
  assert_eq "$(cut -f2 "$REXT_SRV/sess/session:alpha-orch")" block:new-alpha-orch || { _rg_down; return 1; }
  _rg_down
}

# A product's team is one session group: its reviewer and team member are
# windows in the product agent's session. After a restart the product agent
# resumes through its own line; the window-scoped guests are held with the
# door that brings them back (which opens them as windows in the resumed
# session), never relaunched from their receipts, and nothing closes a guest
# by name.
test_rex_restart_resumes_the_product_and_holds_its_window_guests() {
  needs_proc_children || return 0
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  local name role pid
  for name in alpha-pr-7-review alpha-login-qa; do
    role=reviewer; [ "$name" = alpha-login-qa ] && role=member
    pid="$(_rg_detached_sleep)"; RG_PIDS="$RG_PIDS $pid"
    jq -n --arg n "$name" --arg role "$role" --arg ws "$RT/ws" --argjson pid "$pid" --arg start "$(_rex_pid_start "$pid")" \
      '{name:$n,agent:"pi",cwd:$ws,role:$role,workspace:$ws,repo:"widget",pr:"7",backend:"rex",team:"login",
        rex_scope:"window",rex_host:"alpha-orch",rex_window:("window:" + $n),
        rex_session:"session:alpha-orch",rex_block:("block:" + $n),pane_id:("rex/session:alpha-orch/block:" + $n),
        pid:$pid,pid_start:$start,agent_status:"idle"}' > "$CEL_REX_STATE/$name.json"
  done
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'resumed\talpha-orch')"
  assert_contains "$out" "$(printf 'held\talpha-pr-7-review\t%s\treviewers never resume' "$RT/ws")"
  assert_contains "$out" "$(printf 'held\talpha-login-qa\t%s\tteam members never resume - its lead retires and adds it again: cel team retire login alpha-login-qa' "$RT/ws")"
  assert_eq "$(cat "$REXT_LOG")" 'false|agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1'
  # only the product agent's own old terminal was closed, never a session
  assert_eq "$(grep -E '^(kill|block close|window close) ' "$REXT_CALLS")" 'block close session:alpha-orch block:alpha-orch'
  _rg_down
}

# A receipt whose saved session disagrees, or that never reported one, is
# held rather than relaunched into a different or fresh conversation.
test_rex_restart_never_resumes_into_another_conversation() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_agent beta-orch solo idle "$(_rg_line beta)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _run_sessions_record "$RT/ws/products/alpha" "$RT/sessions/someone-else.jsonl" omp
  jq 'del(.agent_session)' "$CEL_REX_STATE/beta-orch.json" > "$RT/b" && mv "$RT/b" "$CEL_REX_STATE/beta-orch.json"
  _rg_server_restart instance-B
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'held\talpha-orch\t%s\tthe saved session' "$RT/ws")"
  assert_contains "$out" "$(printf 'held\tbeta-orch\t%s\tits runtime never reported a native session' "$RT/ws")"
  [ ! -e "$REXT_LOG" ] || { echo "relaunched: $(cat "$REXT_LOG")"; _rg_down; return 1; }
  _rg_down
}

# ONCE needs its record: if the new generation cannot be written, nothing is
# relaunched (a later tick would resume it a second time) and it is held.
test_rex_restart_resumes_nothing_when_the_generation_cannot_be_recorded() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  _rex_generation_commit() { return 1; }
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'held\talpha-orch\t%s\tthe new Rex server generation could not be recorded' "$RT/ws")"
  if grep -q '^resumed' <<<"$out"; then echo "resumed without a record: $out"; _rg_down; return 1; fi
  [ ! -e "$REXT_LOG" ] || { echo "relaunched: $(cat "$REXT_LOG")"; _rg_down; return 1; }
  _rg_down
}

# The steward's own step (`cel steward --step <name>`, native Rust) against
# this fake box: its bridge sources the seams _rg_setup replaced in this shell
# (CEL_BRIDGE_TEST_STUBS), resumes and a restore's reviewer launches, forge
# reads and briefs run through the fake `cel`, a managed upgrade through the
# fake apt (_rg_apt), and the tick finds a herdr and a gh of its own on PATH.
_rg_cel() { # <cel args...>: the real cel, on this fake box
  printf '#!/bin/sh\necho %s\n' "'{\"result\":{\"agents\":[]}}'" > "$RT/bin/herdr"
  printf '#!/bin/sh\nexit 0\n' > "$RT/bin/gh"
  chmod +x "$RT/bin/herdr" "$RT/bin/gh"
  { declare -f _rex_server_start _rg_server_restart _rg_detached_sleep _rg_detached_job
    declare -f _rex_apt_policy _rex_apt_upgrade _rex_server_stop 2>/dev/null || true
    declare -f _rex_relaunch _rex_cel | sed 's#"\$CEL_ROOT/bin/cel"#"$RT/celroot/bin/cel"#'; } > "$RT/stubs.sh"
  RT="$RT" CEL_STEWARD_LOCK="$RT/tick.lock" CEL_BRIDGE_TEST_STUBS="$RT/stubs.sh" PATH="$RT/bin:$PATH" \
    "$CEL_ROOT/bin/cel" "$@"
}
_rg_steward() { _rg_cel steward --step "$1"; } # <step>

# The steward says it once: one summary to root, one note per resumed agent.
# And the steward itself reconciles each reviewer that died with the server -
# its registry row gone, its receipt kept - and starts the one of an open PR
# again, once; one whose PR its forge does not answer for is held.
test_steward_reports_a_rex_restart_once_to_root_and_notes_resumed_agents() {
  needs_proc_children || return 0
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_reviewer 7; _rg_pr 7 open
  _rg_reviewer 9
  _rg_steward rex_generation >/dev/null 2>&1
  _rg_server_restart instance-B
  _rg_steward rex_generation >/dev/null 2>&1
  _rg_steward rex_generation >/dev/null 2>&1
  local f="$CEL_INBOX_DIR/alpha.jsonl" msg
  assert_eq "$(jq -s '[.[] | select(.to == "root")] | length' "$f")" 1 || { _rg_down; return 1; }
  assert_eq "$(jq -rs '.[] | select(.to == "root") | .kind' "$f")" blocked || { _rg_down; return 1; }
  msg="$(jq -rs '.[] | select(.to == "root") | .message' "$f")"
  assert_contains "$msg" 'Resumed in their saved sessions and alive: alpha-orch.' || { _rg_down; return 1; }
  assert_contains "$msg" "Reviewers of open PRs started fresh and briefed: widget-pr-7-review (widget#7 is open: started fresh, briefed by widget-orch to re-read the PR and continue at ${RG_HEAD:0:12})." || { _rg_down; return 1; }
  assert_contains "$msg" 'Not resumed: widget-pr-9-review (its runtime ended with the server and its row was reconciled, but widget#9 could not be read from its forge' || { _rg_down; return 1; }
  assert_contains "$msg" 'Rex server: ' || { _rg_down; return 1; }
  assert_contains "$msg" 'API revision 0 -> rex v2, API revision 10' || { _rg_down; return 1; }
  assert_eq "$(jq -s '[.[] | select(.to == "alpha-orch")] | length' "$f")" 1 || { _rg_down; return 1; }
  # the brief is the product agent's own mail, not the steward's note
  assert_eq "$(jq -s '[.[] | select(.to == "widget-pr-7-review")] | length' "$f")" 0 || { _rg_down; return 1; }
  assert_eq "$(grep -c '^inbox send widget-pr-7-review ' "$REXT_SRV/briefs")" 1 || { _rg_down; return 1; }
  assert_eq "$(reviewers_rows | jq length)" 0 || { _rg_down; return 1; }
  [ -f "$CEL_REX_STATE/widget-pr-9-review.json" ] || { echo 'a reconcile removed the receipt'; _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-pr-7-review.json" || { echo 'the open PR has no live reviewer'; _rg_down; return 1; }
  assert_eq "$(grep -c 'agent start reviewer' "$REXT_LOG")" 1 || { _rg_down; return 1; }
  _rg_down
}

# A restart that brought every agent back is news, not a question: one
# routine notice for the owner (restart, filed in-process by the steward's
# own step - no command line names the sender), none to root.
test_steward_files_a_clean_rex_restart_as_a_routine_notice_not_root_mail() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_steward rex_generation >/dev/null 2>&1
  _rg_server_restart instance-B
  _rg_steward rex_generation >/dev/null 2>&1
  _rg_steward rex_generation >/dev/null 2>&1
  local f="$CEL_INBOX_DIR/alpha.jsonl" n
  assert_eq "$(jq -s '[.[] | select(.to == "root")] | length' "$f")" 0 || { _rg_down; return 1; }
  n="$(jq -cs '[.[] | select(.to == "owner" and .kind == "decision")]' "$f")"
  assert_eq "$(jq -c '[length, .[0].routine, .[0].notice, .[0].asker, (.[0].options | length)]' <<< "$n")" '[1,true,"restart","steward",0]' || { echo "$n"; _rg_down; return 1; }
  assert_contains "$(jq -r '.[0].happened' <<< "$n")" 'Resumed in their saved sessions and alive: alpha-orch.' || { _rg_down; return 1; }
  assert_eq "$(jq -s '[.[] | select(.to == "alpha-orch")] | length' "$f")" 1 || { _rg_down; return 1; }
  _rg_down
}

# ── the managed upgrade ──────────────────────────────────────────────────────
_rg_apt() { # installed candidate [origin]
  printf '%s\t%s\t%s\n' "$1" "$2" "${3:-https://pkgs.superlogical.com/rex/apt}" > "$RT/apt"
  _rex_apt_policy() {
    local i c o; IFS=$'\t' read -r i c o < "$RT/apt"
    printf 'rex:\n  Installed: %s\n  Candidate: %s\n  Version table:\n' "$i" "$c"
    printf '     1.16.1-1 -1\n        500 http://archive.ubuntu.com/ubuntu resolute/universe amd64 Packages\n'
    printf '     %s 1001\n        500 %s snapshot/main amd64 Packages\n' "$c" "$o"
    printf ' *** %s 1001\n        100 /var/lib/dpkg/status\n' "$i"
  }
  _rex_apt_upgrade() {
    echo "apt $1" >> "$REXT_CALLS"
    local i c o; IFS=$'\t' read -r i c o < "$RT/apt"
    printf '%s\t%s\t%s\n' "$c" "$c" "$o" > "$RT/apt"
    [ -z "${RG_PACKAGE_RESTARTS:-}" ] || _rg_server_restart instance-pkg
  }
  # `rex server stop` ends everything; the saved sessions come back as shells.
  _rex_server_stop() { echo stop >> "$REXT_CALLS"; _rg_server_restart ""; }
}

test_rex_upgrade_waits_for_an_idle_stops_save_and_does_not_resume_it() {
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent alpha-orch solo unknown "$(_rg_line alpha)"
  export XDG_DATA_HOME="$RT/data"
  local dir="$XDG_DATA_HOME/cel/sandbox/receipts" f="$CEL_REX_STATE/alpha-orch.json" out
  mkdir -p "$dir"
  jq '.sandbox="lane"' "$f" > "$RT/new" && mv "$RT/new" "$f"
  printf '%s\n' '{"id":"lane","purpose":"agent","agent":"alpha-orch","state":"stopped","life":{"stopped_by":"host"},"note":"stopped while idle (by cel)"}' > "$dir/lane.json"
  out="$(CEL_REX_UPGRADE_IDLE_SECS=0 CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  [[ "$out" == waiting*alpha-orch*save*busy ]] && [ ! -e "$REXT_CALLS" ] || { echo "$out"; _rg_down; return 1; }
  jq '.life.saved.complete=true' "$dir/lane.json" > "$RT/new" && mv "$RT/new" "$dir/lane.json"
  out="$(CEL_REX_UPGRADE_IDLE_SECS=0 CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  [[ "$out" == upgraded*alpha-orch*'sandbox lane is stopped'* ]] && [ ! -s "$REXT_LOG" ] || { echo "$out"; _rg_down; return 1; }
  _rg_down
}

test_rex_upgrade_waits_for_idle_agents_then_upgrades_restarts_and_resumes_once() {
  needs_proc_children || return 0
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent alpha-orch solo working "$(_rg_line alpha)"
  local out
  # A busy agent: the round is skipped within its bound and nothing happens.
  out="$(CEL_REX_UPGRADE_IDLE_SECS=0 CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_contains "$out" "$(printf 'waiting\t0.0.2-gbbb\tnot every Rex agent went idle')"
  # the steward acts on the reason code, the 4th field, never on the words
  assert_eq "$(sed -n 1p <<<"$out" | cut -f1,4)" "$(printf 'waiting\tbusy')"
  [ ! -e "$REXT_CALLS" ] || { echo "changed the box with a busy agent: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'busy agent was stopped'; _rg_down; return 1; }

  jq '.agent_status="idle"' "$CEL_REX_STATE/alpha-orch.json" > "$RT/a" && mv "$RT/a" "$CEL_REX_STATE/alpha-orch.json"
  out="$(CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_eq "$(sed -n 1p <<<"$out")" "$(printf 'upgraded\t0.0.1-gaaa\t0.0.2-gbbb\tcel restarted the server')"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s' "$RT/ws")"
  assert_contains "$out" "$(printf 'server\tversion\t\trex v1, API revision 0 -> rex v2, API revision 10')"
  # stop, a persistent server asked to serve the tailnet, the tailnet verified
  # (and turned on when the flag did not take), then - the agent resumed -
  # the shell the restart left in its old terminal closed.
  assert_eq "$(cat "$REXT_CALLS")" "$(printf 'apt 0.0.2-gbbb\nstop\nstart running\ntailscale on\nblock close session:alpha-orch block:alpha-orch')"
  assert_eq "$(cat "$REXT_SRV/tailscale")" running
  assert_eq "$(cat "$REXT_LOG")" 'false|agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1'
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'resumed agent is not alive'; _rg_down; return 1; }
  # The safety net sees the planned restart as already handled, and the
  # next round finds nothing newer: one resume, one upgrade.
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)$(CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_eq "$out" ""
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 1
  assert_eq "$(wc -l < "$REXT_CALLS" | tr -d ' ')" 5
  _rg_down
}

# The package (or anything) restarted the server into a client autostart:
# not restarted again, and - nothing closed before the resume - that server
# stays up for it; the restored shell closes after.
test_rex_upgrade_after_a_package_restart_keeps_a_server_up_for_the_resume() {
  needs_proc_children || return 0
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  local out; out="$(RG_PACKAGE_RESTARTS=1 CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_eq "$(sed -n 1p <<<"$out")" "$(printf 'upgraded\t0.0.1-gaaa\t0.0.2-gbbb\tthe server had already restarted')"
  assert_eq "$(cat "$REXT_CALLS")" "$(printf 'apt 0.0.2-gbbb\ntailscale on\nblock close session:alpha-orch block:alpha-orch')"
  assert_contains "$out" "$(printf 'resumed\talpha-orch')"
  _rg_down
}

# An agent the restart could not bring back blocks the round before anything
# changes; so does a live reviewer, and any doubt about the candidate.
test_rex_upgrade_refuses_unresumable_agents_and_foreign_or_older_candidates() {
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent widget-pr-7-review reviewer idle
  local out; out="$(CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  # F1: a live reviewer is not an agent that failed to resume - it would be
  # lost, and it retires when its PR merges; the code says that is all
  assert_eq "$out" "$(printf 'blocked\t0.0.2-gbbb\ta restart would end these live reviewers: widget-pr-7-review (would be lost; retires when its PR merges)\treviewers')" \
    || { _rg_down; return 1; }
  # one that cannot be resumed is what blocks it then; the reviewer is still named
  _rg_agent alpha-orch solo idle
  out="$(CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_contains "$out" "$(printf 'blocked\t0.0.2-gbbb\tthese Rex agents could not be resumed after a server restart: alpha-orch: its launch predates recorded relaunch lines')" \
    || { _rg_down; return 1; }
  assert_contains "$out" '; and these live reviewers: widget-pr-7-review (would be lost; retires when its PR merges)' || { _rg_down; return 1; }
  assert_eq "$(sed -n 1p <<<"$out" | cut -f4)" "" || { _rg_down; return 1; }
  local check; check="$(cmd_sessions rex-upgrade --check)"
  assert_contains "$check" 'not resumable: alpha-orch: its launch predates recorded relaunch lines' || { _rg_down; return 1; }
  assert_contains "$check" 'live reviewers a restart would end: widget-pr-7-review (would be lost; retires when its PR merges)' || { _rg_down; return 1; }
  [ ! -e "$REXT_CALLS" ] || { echo "changed the box: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  local a
  for a in widget-pr-7-review alpha-orch; do
    kill "$(jq -r .pid "$CEL_REX_STATE/$a.json")"; rm -f "$CEL_REX_STATE/$a.json"
  done
  _rg_apt 0.0.1-gaaa 1.16.1-1 http://archive.ubuntu.com/ubuntu
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_upgrade_round)" ""
  # The origin is the exact https host, not a name that merely contains it.
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb https://pkgs.superlogical.com.lookalike.example/rex/apt
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_upgrade_round)" ""
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb http://pkgs.superlogical.com/rex/apt
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_upgrade_round)" ""
  _rg_apt 0.0.2-gbbb 0.0.1-gaaa
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_upgrade_round)" ""
  [ ! -e "$REXT_CALLS" ] || { echo "changed the box: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  _rg_down
}

# A server stop ends EVERY session. One the owner opened outside Celestial
# would not come back, so the round is skipped and says which.
test_rex_upgrade_refuses_while_the_server_holds_unmanaged_sessions() {
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  local owner; owner="$(_rg_detached_sleep)"; RG_PIDS="$RG_PIDS $owner"
  printf 'notes\tblock:n\t%s\n' "$owner" > "$REXT_SRV/sess/session:owner"
  local out; out="$(CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_eq "$out" "$(printf 'blocked\t0.0.2-gbbb\tthe Rex server holds sessions Celestial does not manage, which a restart would end: notes (session:owner)')"
  [ ! -e "$REXT_CALLS" ] || { echo "changed the box: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'managed agent was stopped'; _rg_down; return 1; }
  # Once it is gone, the same round goes ahead.
  rm -f "$REXT_SRV/sess/session:owner"
  assert_contains "$(CEL_ROOT="$RT/celroot" rex_upgrade_round)" "$(printf 'upgraded\t0.0.1-gaaa\t0.0.2-gbbb')"
  _rg_down
}

# A PRODUCT WHOSE AGENTS ARE ALL GONE still has its session on the server, with
# the finished terminals of its agents. Its record says it is the product's, so
# the upgrade counts it as managed rather than as a session Celestial does not
# manage: otherwise a product with no live agent would block every upgrade.
test_rex_upgrade_counts_a_recorded_product_session_as_managed() {
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  local dead
  sleep 300 & dead=$!; kill "$dead"; wait "$dead" 2>/dev/null || true
  printf 'widget\tblock:widget-orch\t%s\t\n' "$dead" > "$REXT_SRV/sess/session:widget"
  rex_product_session_write alpha widget session:widget widget adopted
  assert_contains "$(CEL_ROOT="$RT/celroot" rex_upgrade_round)" "$(printf 'upgraded\t0.0.1-gaaa\t0.0.2-gbbb')" \
    || { _rg_down; return 1; }
  _rg_down
}

# ── reviewers after a restart ────────────────────────────────────────────────
# A reviewer never resumes. Once the product agents are back, each reviewer
# that died with the server is reconciled (its row dropped, its receipt and
# evidence kept), its PR asked of its forge, and only one whose PR is still
# open started again - fresh, on Rex, briefed by its product agent to re-read
# the PR and continue at its head. Each says so in the summary, once.
test_rex_restart_relaunches_open_pr_reviewers_and_leaves_merged_or_closed_ones() {
  needs_proc_children || return 0
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_reviewer 7; _rg_pr 7 open
  _rg_reviewer 8; _rg_pr 8 merged
  _rg_reviewer 6; _rg_pr 6 closed
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  local out brief
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s' "$RT/ws")" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'relaunched\twidget-pr-7-review\t%s\twidget#7 is open: started fresh, briefed by widget-orch to re-read the PR and continue at %s' "$RT/ws" "${RG_HEAD:0:12}")" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'skipped\twidget-pr-8-review\t%s\twidget#8 is merged, so its review is over and it was not relaunched' "$RT/ws")" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'skipped\twidget-pr-6-review\t%s\twidget#6 is closed, so its review is over and it was not relaunched' "$RT/ws")" || { _rg_down; return 1; }
  # one fresh launch, after the product agent's resume, on Rex said outright
  assert_eq "$(cat "$REXT_LOG")" "$(printf 'false|agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1\nfalse|agent start reviewer --repo widget --pr 7 --workspace alpha --session-backend rex')" || { _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-pr-7-review.json" || { echo 'the open PR has no live reviewer'; _rg_down; return 1; }
  brief="$(cat "$REXT_SRV/briefs")"
  assert_eq "$(wc -l <<<"$brief" | tr -d ' ')" 1 || { _rg_down; return 1; }
  assert_contains "$brief" 'inbox send widget-pr-7-review widget-orch: the Rex server restarted and ended your earlier review of widget#7' || { _rg_down; return 1; }
  assert_contains "$brief" "continue the review at the current head, $RG_HEAD," || { _rg_down; return 1; }
  assert_contains "$brief" ' --from widget-orch --workspace alpha' || { _rg_down; return 1; }
  # every row reconciled; the receipts of the reviewers left alone stay
  assert_eq "$(reviewers_rows | jq length)" 0 || { _rg_down; return 1; }
  [ -f "$CEL_REX_STATE/widget-pr-8-review.json" ] && [ -f "$CEL_REX_STATE/widget-pr-6-review.json" ] || { echo 'a reconcile removed a receipt'; _rg_down; return 1; }
  # a reviewer has no line to resume through: none is owed, and a later tick
  # touches none of them again
  assert_eq "$(rex_resume_owed)" "" || { _rg_down; return 1; }
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  ! grep -q 'widget-pr-' <<<"$out" || { echo "a later tick touched a reviewer: $out"; _rg_down; return 1; }
  assert_eq "$(grep -c 'agent start reviewer' "$REXT_LOG")" 1 || { _rg_down; return 1; }
  _rg_down
}

# A reviewer whose end the restore cannot prove - here a program runs in the
# terminal restored in its place - is not reconciled: its row stays, its
# forge is not asked, nothing is started, and the summary says the two lines
# that finish it by hand.
test_rex_restart_holds_a_reviewer_it_cannot_prove_ended() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_reviewer 7; _rg_pr 7 open
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  local other out; other="$(_rg_detached_sleep)"; RG_PIDS="$RG_PIDS $other"
  printf 'widget-pr-7-review\tblock:widget-pr-7-review\t%s\n' "$other" > "$REXT_SRV/sess/session:widget-pr-7-review"
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'held\twidget-pr-7-review\t%s\tits runtime ended with the server, but it could not be reconciled (' "$RT/ws")" || { _rg_down; return 1; }
  assert_contains "$out" 'so it was not relaunched - by hand: cel agent stop reviewer widget#7 --workspace alpha, then cel agent start reviewer --repo widget --pr 7 --workspace alpha --session-backend rex' || { _rg_down; return 1; }
  assert_eq "$(reviewers_find "$RT/ws" widget 7 | jq -r .pane)" 'rex/session:widget-pr-7-review/block:widget-pr-7-review' || { _rg_down; return 1; }
  ! grep -q 'agent start reviewer' "$REXT_LOG" || { echo 'started a reviewer over an unreconciled one'; _rg_down; return 1; }
  [ ! -e "$REXT_SRV/briefs" ] || { _rg_down; return 1; }
  [ -f "$REXT_SRV/sess/session:widget-pr-7-review" ] || { echo 'closed a terminal running a program'; _rg_down; return 1; }
  _rg_down
}

# THE REAL SHAPE: a reviewer is a window in its product agent's session
# (rex_scope window). The product agent resumes beside its old terminal and
# the restart's shell there closes; the reviewer's window, holding only the
# shell the restart restored, closes by its receipt; the reviewer is then
# reconciled and started again - and no session is closed, none by label.
test_rex_restart_reconciles_a_window_scoped_reviewer() {
  needs_proc_children || return 0
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_reviewer 7; _rg_pr 7 open
  local f="$CEL_REX_STATE/widget-pr-7-review.json" out
  jq '.rex_scope="window" | .rex_host="alpha-orch" | .rex_session="session:alpha-orch" | .rex_window="window:widget-pr-7-review"
      | .pane_id=("rex/session:alpha-orch/" + .rex_block)' "$f" > "$RT/r.json" && mv "$RT/r.json" "$f"
  rm -f "$REXT_SRV/sess/session:widget-pr-7-review"
  printf 'alpha-orch\tblock:widget-pr-7-review\t%s\twindow:widget-pr-7-review\t\n' "$(jq -r .pid "$f")" >> "$REXT_SRV/sess/session:alpha-orch"
  reviewers_write "$(reviewers_rows | jq --arg p "$(jq -r .pane_id "$f")" 'map(.pane = $p)')"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'relaunched\twidget-pr-7-review\t%s\twidget#7 is open' "$RT/ws")" || { echo "$out"; _rg_down; return 1; }
  assert_eq "$(reviewers_rows | jq length)" 0 || { _rg_down; return 1; }
  assert_eq "$(grep -E '^(kill|block close|window close) ' "$REXT_CALLS")" \
    "$(printf 'block close session:alpha-orch block:alpha-orch\nwindow close session:alpha-orch window:widget-pr-7-review')" || { cat "$REXT_CALLS"; _rg_down; return 1; }
  assert_eq "$(cut -f2 "$REXT_SRV/sess/session:alpha-orch")" block:new-alpha-orch || { _rg_down; return 1; }
  _rg_down
}

# Never by label: a session that carries the reviewer's label but is not the
# one its receipt names stays open, dead or not; the receipt's own dead
# session is the one closed.
test_rex_restart_closes_only_the_reviewers_own_dead_session_never_a_same_label_one() {
  needs_proc_children || return 0
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_reviewer 7; _rg_pr 7 open
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  printf 'widget-pr-7-review\tblock:stray\t\n' > "$REXT_SRV/sess/session:stray"
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'relaunched\twidget-pr-7-review\t%s' "$RT/ws")" || { echo "$out"; _rg_down; return 1; }
  assert_contains "$(cat "$REXT_CALLS")" 'kill session:widget-pr-7-review' || { _rg_down; return 1; }
  ! grep -q 'kill session:stray' "$REXT_CALLS" || { echo 'closed a session by its label'; _rg_down; return 1; }
  [ -f "$REXT_SRV/sess/session:stray" ] || { _rg_down; return 1; }
  _rg_down
}

# A fresh launch the canonical door refused, and a brief that could not be
# sent, are each a `failed` row with what to do by hand - never silent, and
# never owed: a reviewer has no recorded line a later tick could retry.
test_rex_restart_says_a_reviewer_launch_or_brief_that_failed_and_owes_neither() {
  needs_proc_children || return 0
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  _rg_reviewer 7; _rg_pr 7 open; : > "$REXT_SRV/refuse-7"
  _rg_reviewer 8; _rg_pr 8 open
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  : > "$REXT_SRV/inbox-fails"
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'failed\twidget-pr-7-review\t%s\tthe fresh reviewer for open widget#7 did not start: cel agent start reviewer: the box agent budget is full - no checkout changed - by hand: cel agent start reviewer --repo widget --pr 7 --workspace alpha --session-backend rex' "$RT/ws")" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'failed\twidget-pr-8-review\t%s\tthe fresh reviewer for open widget#8 started, but its resume brief was not sent (cel inbox: mailbox unavailable) - tell it to re-read the PR and continue at %s' "$RT/ws" "${RG_HEAD:0:12}")" || { _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-pr-8-review.json" || { _rg_down; return 1; }
  assert_eq "$(rex_resume_owed)" "" || { _rg_down; return 1; }
  _rg_down
}

# THE OWNER'S ORDER TO UPGRADE NOW (cel agent rex-upgrade --force) goes past
# a busy agent and a live reviewer, and nothing else: the busy agent is
# resumed in its saved session, the reviewer of the open PR started again,
# and the round says what it went past.
test_rex_upgrade_force_goes_past_busy_agents_and_live_reviewers() {
  needs_proc_children || return 0
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent alpha-orch solo working "$(_rg_line alpha)"
  _rg_reviewer 7; _rg_pr 7 open
  local out old
  old="$(jq -r .pid "$CEL_REX_STATE/widget-pr-7-review.json")"
  out="$(CEL_REX_UPGRADE_IDLE_SECS=0 CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_contains "$out" "$(printf 'blocked\t0.0.2-gbbb\ta restart would end these live reviewers: widget-pr-7-review')" || { _rg_down; return 1; }
  [ ! -e "$REXT_CALLS" ] || { _rg_down; return 1; }
  out="$(unset CEL_ROLE CEL_ROLE_FILE; CEL_REX_UPGRADE_FORCE=1 CEL_REX_UPGRADE_IDLE_SECS=0 CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_eq "$(sed -n 1p <<<"$out")" "$(printf 'upgraded\t0.0.1-gaaa\t0.0.2-gbbb\tcel restarted the server\tforced by the owner past busy agents: alpha-orch (working); live reviewers: widget-pr-7-review')" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s' "$RT/ws")" || { _rg_down; return 1; }
  assert_contains "$out" "$(printf 'relaunched\twidget-pr-7-review\t%s\twidget#7 is open' "$RT/ws")" || { _rg_down; return 1; }
  assert_contains "$(cat "$REXT_CALLS")" 'apt 0.0.2-gbbb' || { _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'the busy agent was not resumed'; _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/widget-pr-7-review.json" && [ "$(jq -r .pid "$CEL_REX_STATE/widget-pr-7-review.json")" != "$old" ] \
    || { echo 'the open PR has no fresh reviewer'; _rg_down; return 1; }
  # never handed down to what it relaunched
  ! grep -q CEL_REX_UPGRADE_FORCE "/proc/$(jq -r .pid "$CEL_REX_STATE/alpha-orch.json")/environ" 2>/dev/null || { _rg_down; return 1; }
  _rg_down
}

# --force skips only those two checks: an agent it could not resume, a
# session Celestial does not manage, an unreadable receipt still refuse it.
test_rex_upgrade_force_still_refuses_unresumable_agents_foreign_sessions_and_unreadable_receipts() {
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent alpha-orch solo working
  local out
  _rg_force() { (unset CEL_ROLE CEL_ROLE_FILE; CEL_REX_UPGRADE_FORCE=1 CEL_REX_UPGRADE_IDLE_SECS=0 CEL_ROOT="$RT/celroot" rex_upgrade_round); }
  out="$(_rg_force)"
  assert_contains "$out" "$(printf 'blocked\t0.0.2-gbbb\tthese Rex agents could not be resumed after a server restart: alpha-orch: its launch predates recorded relaunch lines')" || { _rg_down; return 1; }
  kill "$(jq -r .pid "$CEL_REX_STATE/alpha-orch.json")"; rm -f "$CEL_REX_STATE/alpha-orch.json" "$REXT_SRV/sess/session:alpha-orch"
  _rg_agent beta-orch solo working "$(_rg_line beta)"
  local owner; owner="$(_rg_detached_sleep)"; RG_PIDS="$RG_PIDS $owner"
  printf 'notes\tblock:n\t%s\n' "$owner" > "$REXT_SRV/sess/session:owner"
  out="$(_rg_force)"
  assert_eq "$out" "$(printf 'blocked\t0.0.2-gbbb\tthe Rex server holds sessions Celestial does not manage, which a restart would end: notes (session:owner)')" || { _rg_down; return 1; }
  rm -f "$REXT_SRV/sess/session:owner"
  printf 'not json' > "$CEL_REX_STATE/broken.json"
  out="$(_rg_force)"
  assert_eq "$out" "$(printf 'blocked\t0.0.2-gbbb\ta Rex receipt is unreadable - nothing was changed')" || { _rg_down; return 1; }
  [ ! -e "$REXT_CALLS" ] || { echo "changed the box: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/beta-orch.json" || { _rg_down; return 1; }
  _rg_down
}

# Forcing is the owner's order: an agent asking - the round itself, or the
# command - forces nothing and changes nothing. An agent is any mark of its
# launch (cel_agent_marked, the rule `cel inbox --for` applies): its own
# CEL_ROLE, or - after `env -u CEL_ROLE`, `bash -c` - a launch above it that
# carries CEL_ROLE_FILE or CEL_INBOX_ME though none carries CEL_ROLE. The
# process tree is a fixture (CEL_PROC_DIR, honoured under the suite).
test_rex_upgrade_force_asked_by_an_agent_forces_nothing() {
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent alpha-orch solo working "$(_rg_line alpha)"
  _rg_reviewer 7; _rg_pr 7 open
  local out rc=0 P="$RT/proc"
  out="$(CEL_ROLE=orchestrator CEL_REX_UPGRADE_FORCE=1 CEL_REX_UPGRADE_IDLE_SECS=0 CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_eq "$(cut -f1,4 <<<"$out")" "$(printf 'waiting\tprecheck')" || { _rg_down; return 1; }
  assert_contains "$out" 'an agent (CEL_ROLE=orchestrator) asked for it - nothing was forced or changed' || { _rg_down; return 1; }
  out="$( (CEL_ROLE=solo cmd_sessions rex-upgrade --force) 2>&1 )" || rc=$?
  [ "$rc" != 0 ] || { echo "an agent's --force was accepted: $out"; _rg_down; return 1; }
  assert_contains "$out" "forcing a Rex upgrade is the owner's order" || { _rg_down; return 1; }
  # detached from its launch: no ancestor carries CEL_ROLE, but one carries
  # the launch's other marks
  mkdir -p "$P/$PPID" "$P/4242"
  printf 'HOME=/h\0PATH=/usr/bin\0' > "$P/$PPID/environ"; printf '%s (bash) S 4242 1 1' "$PPID" > "$P/$PPID/stat"
  printf 'HOME=/h\0CEL_ROLE_FILE=/ws/.cel/role-solo.md\0CEL_INBOX_ME=widget-orch\0' > "$P/4242/environ"; printf '4242 (setsid) S 1 1 1' > "$P/4242/stat"
  out="$(unset CEL_ROLE CEL_ROLE_FILE; CEL_PROC_DIR="$P" CEL_REX_UPGRADE_FORCE=1 CEL_REX_UPGRADE_IDLE_SECS=0 CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_eq "$(cut -f1,4 <<<"$out")" "$(printf 'waiting\tprecheck')" || { echo "$out"; _rg_down; return 1; }
  assert_contains "$out" 'an agent (CEL_ROLE_FILE=/ws/.cel/role-solo.md) asked for it' || { _rg_down; return 1; }
  rc=0; out="$( (unset CEL_ROLE CEL_ROLE_FILE; CEL_PROC_DIR="$P" cmd_sessions rex-upgrade --force) 2>&1 )" || rc=$?
  [ "$rc" != 0 ] || { echo "a detached agent's --force was accepted: $out"; _rg_down; return 1; }
  assert_contains "$out" 'this runs under an agent (CEL_ROLE_FILE=' || { _rg_down; return 1; }
  # CEL_INBOX_ME alone on an ancestor marks it too
  printf 'HOME=/h\0CEL_INBOX_ME=widget-orch\0' > "$P/4242/environ"
  out="$(unset CEL_ROLE CEL_ROLE_FILE; CEL_PROC_DIR="$P" CEL_REX_UPGRADE_FORCE=1 CEL_REX_UPGRADE_IDLE_SECS=0 CEL_ROOT="$RT/celroot" rex_upgrade_round)"
  assert_contains "$out" 'an agent (CEL_INBOX_ME=widget-orch) asked for it' || { echo "$out"; _rg_down; return 1; }
  [ ! -e "$REXT_CALLS" ] || { echo "changed the box: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/alpha-orch.json" && _rex_live "$CEL_REX_STATE/widget-pr-7-review.json" || { _rg_down; return 1; }
  assert_eq "$(reviewers_rows | jq length)" 1 || { _rg_down; return 1; }
  _rg_down
}

# The owner's `cel agent rex-upgrade --force`, through the steward's own
# step: the summary says the upgrade was forced and past whom - never "while
# every Rex agent was idle" - and lists the reviewer it started again.
test_owner_rex_upgrade_force_runs_the_steward_round_and_says_it_was_forced() {
  needs_proc_children || return 0
  _rg_setup
  _rg_apt 0.0.1-gaaa 0.0.2-gbbb
  _rg_agent alpha-orch solo working "$(_rg_line alpha)"
  _rg_reviewer 7; _rg_pr 7 open
  (unset CEL_ROLE CEL_ROLE_FILE; CEL_REX_UPGRADE_IDLE_SECS=0 _rg_cel agent rex-upgrade --force) >/dev/null 2>&1
  local all
  all="$(jq -rs '[.[] | (.happened // .message // "")] | join("\n")' "$CEL_INBOX_DIR/alpha.jsonl" 2>/dev/null)"
  assert_contains "$all" "upgraded rex 0.0.1-gaaa -> 0.0.2-gbbb on the owner's order (cel agent rex-upgrade --force), forced by the owner past busy agents: alpha-orch (working); live reviewers: widget-pr-7-review; cel restarted the server." || { _rg_down; return 1; }
  ! grep -q 'while every Rex agent was idle' <<<"$all" || { _rg_down; return 1; }
  assert_contains "$all" 'Reviewers of open PRs started fresh and briefed: widget-pr-7-review (widget#7 is open' || { _rg_down; return 1; }
  _rex_live "$CEL_REX_STATE/alpha-orch.json" && _rex_live "$CEL_REX_STATE/widget-pr-7-review.json" || { _rg_down; return 1; }
  _rg_down
}

# The line recorded at launch is the one a resume runs: role, product,
# workspace, Rex, and only the choices the owner named.
test_rex_receipt_records_its_canonical_relaunch_line() {
  local T; T="$(mktemp -d)"
  export CEL_REX_STATE="$T/state" CEL_REX_BIN="$T/bin/rex" CEL_MANIFEST="$T/agents.yaml" CEL_MANIFEST_CACHE="$T/cache"
  mkdir -p "$T/bin" "$T/ws/repos/widget" "$CEL_REX_STATE"
  cat > "$CEL_MANIFEST" <<YAML
agents:
  omp:
    bin: "$T/bin/runtime"
    role_injection: { strategy: append_flag_file, flag: --append-system-prompt }
    model_flag: --model
    resume: { flag: --resume, value: path }
YAML
  cat > "$T/ws/workspace.yaml" <<'YAML'
name: alpha
runtime: { orchestrator: omp, worker: omp }
repos:
  - name: widget
    url: git@github.com:acme/widget.git
policy: { merge: self, pr: required }
YAML
  cat > "$T/bin/rex" <<'SH'
#!/bin/bash
[ "$1" = --autostart=false ] && shift
[ "$1" = ls ] && { printf '{"sessions":[]}'; exit 0; }
[ "$1" = new ] || exit 1
while [ "$1" != -- ]; do shift; done; shift
"$@" >/dev/null 2>&1 &
printf '{"session_id":"session:t","initial_windows":[{"window_id":"window:t","block_ids":["block:t"]}]}'
SH
  printf '#!/bin/bash\nexec sleep 300\n' > "$T/bin/runtime"
  printf '#!/bin/bash\nprintf %s\n' "'{\"result\":{\"agents\":[]}}'" > "$T/bin/herdr"
  chmod +x "$T/bin/"*
  local out rc=0 line
  out="$(cd "$T/ws" && PATH="$T/bin:$PATH" cmd_run orchestrator --repo widget --session-backend rex --fresh --model m1 2>&1)" || rc=$?
  line="$(jq -c '.relaunch' "$CEL_REX_STATE/widget-orch.json" 2>/dev/null)"
  kill "$(jq -r .pid "$CEL_REX_STATE/widget-orch.json" 2>/dev/null)" 2>/dev/null
  unset CEL_REX_STATE CEL_REX_BIN CEL_MANIFEST CEL_MANIFEST_CACHE
  rm -rf "$T"
  [ "$rc" = 0 ] || { echo "$out"; return 1; }
  assert_eq "$line" '["agent","start","orchestrator","--product","widget","--workspace","alpha","--session-backend","rex","--model","m1"]'
}

# ── resumes still owed (29-30 Nov 2026) ─────────────────────────────────────
_RG_INV='cel agent start: agent inventory is unreadable; refusing duplicate admission'

# Every Rex agent's resume was refused once, on the one tick after a reboot,
# and nothing tried again: 15 hours down. A refused resume is owed: tried each
# tick for the first 10 minutes, then every 30, until it comes back - and once
# back never relaunched again.
test_rex_resume_refused_for_an_unreadable_inventory_is_retried_with_backoff_until_it_comes_back() {
  _rg_setup
  local out
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_REX_NOW=1000 CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  printf 'refuse:%s\n' "$_RG_INV" "$_RG_INV" "$_RG_INV" > "$REXT_SRV/attempts-alpha"
  _rg_server_restart instance-B
  out="$(CEL_REX_NOW=1000 CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'failed\talpha-orch\t%s\t%s' "$RT/ws" "$_RG_INV")"
  assert_eq "$(rex_resume_owed | cut -f1,3,5,6)" "$(printf 'alpha-orch\t1000\t1\t%s' "$_RG_INV")"
  # inside the first 10 minutes: every tick
  out="$(CEL_REX_NOW=1300 CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$(sed -n 1p <<<"$out" | cut -f1,3)" "$(printf 'owed\t-')"
  assert_contains "$out" "$(printf 'failed\talpha-orch\t%s\t%s' "$RT/ws" "$_RG_INV")"
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 2
  # past them: not until 30 minutes after the last try
  assert_eq "$(CEL_REX_NOW=1700 CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  assert_eq "$(CEL_REX_NOW=3099 CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  assert_eq "$(wc -l < "$REXT_LOG" | tr -d ' ')" 2
  out="$(CEL_REX_NOW=3100 CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'failed\talpha-orch')"
  assert_eq "$(rex_resume_owed | cut -f1,3,4,5)" "$(printf 'alpha-orch\t1000\t3100\t3')"
  # the inventory reads again: it comes back through its own line
  out="$(CEL_REX_NOW=4900 CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s\t%s' "$RT/ws" "$RT/sessions/alpha-orch.jsonl")"
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'not alive after its retry'; _rg_down; return 1; }
  assert_eq "$(rex_resume_owed)" ""
  assert_eq "$(CEL_REX_NOW=9000 CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  assert_eq "$(grep -c 'product alpha' "$REXT_LOG")" 4
  _rg_down
}

# Never a duplicate: one brought back by hand meanwhile is settled, not run again.
test_rex_owed_resume_is_settled_not_relaunched_when_the_agent_is_back_by_hand() {
  _rg_setup
  local out
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_REX_NOW=1000 CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  printf 'refuse:%s\n' "$_RG_INV" > "$REXT_SRV/attempts-alpha"
  _rg_server_restart instance-B
  CEL_REX_NOW=1000 CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  REX_AUTOSTART=false "$RT/celroot/bin/cel" agent start orchestrator --product alpha 2>/dev/null
  out="$(CEL_REX_NOW=1100 CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'skipped\talpha-orch\t%s\trunning again, so its owed resume is settled' "$RT/ws")"
  assert_eq "$(grep -c 'product alpha' "$REXT_LOG")" 2   # the failed resume and the hand's, nothing more
  assert_eq "$(rex_resume_owed)" ""
  _rg_down
}

# A reboot that nothing started Rex after: no server answers, and every
# launch the last one ran is dead. A server is started, then they resume.
test_rex_reboot_with_no_rex_server_starts_one_then_resumes() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart ""
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$(sed -n 1p <<<"$out")" "$(printf 'generation\tinstance-A\t-')"
  assert_contains "$(cat "$REXT_CALLS")" 'start running'
  assert_contains "$out" "$(printf 'server\trex\t\tstarted a persistent Rex server')"
  assert_contains "$out" "$(printf 'resumed\talpha-orch')"
  _rex_live "$CEL_REX_STATE/alpha-orch.json" || { echo 'not resumed'; _rg_down; return 1; }
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  _rg_down
}

# No answer while its launches are live is a client that cannot reach a
# running server, not a reboot: nothing is started, nothing relaunched.
test_rex_no_answering_server_with_live_agents_starts_nothing() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  : > "$REXT_SRV/instance"
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  [ ! -e "$REXT_CALLS" ] || { echo "acted: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  [ ! -e "$REXT_LOG" ] || { echo "relaunched: $(cat "$REXT_LOG")"; _rg_down; return 1; }
  _rg_down
}

# A restart that was the box booting is said as one.
test_rex_restart_after_a_reboot_is_reported_as_the_box_restarting() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  _rg_server_restart instance-B
  local out; out="$(CEL_REX_BTIME="$(( $(date +%s) + 60 ))" CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_eq "$(sed -n 1p <<<"$out")" "$(printf 'generation\tinstance-A\tinstance-B\tboot')"
  _rg_down
}

_rg_root_items() { # <fp> -> the open/updated root items under it, as JSON lines
  jq -c --arg fp "$1" 'select(.to == "root" and (.fp // "") == $fp)' "$CEL_INBOX_DIR/alpha.jsonl" 2>/dev/null
}

# ONE root item once an agent has stayed down 10 minutes - who, why, since
# when, the line that brings it back - unchanged ticks add nothing, and it
# comes down with a `cleared:` line when the agent is back.
test_steward_alerts_root_once_when_an_agent_stays_down_and_clears_when_back() {
  _rg_setup
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  CEL_REX_NOW=1000 _rg_steward rex_generation >/dev/null 2>&1
  printf 'refuse:%s\n' "$_RG_INV" > "$REXT_SRV/attempts-alpha"
  _rg_server_restart instance-B
  CEL_REX_NOW=1000 _rg_steward rex_generation >/dev/null 2>&1
  CEL_REX_NOW=1300 _rg_steward rex_agents_down >/dev/null 2>&1
  assert_eq "$(_rg_root_items rex-agents-down)" ""   # not yet 10 minutes
  CEL_REX_NOW=1600 _rg_steward rex_agents_down >/dev/null 2>&1
  CEL_REX_NOW=1601 _rg_steward rex_agents_down >/dev/null 2>&1
  CEL_REX_NOW=1900 _rg_steward rex_agents_down >/dev/null 2>&1
  # past the fast retry window, with the retries still failing, it stays open
  # and unchanged - root is not told again, the agent is not forgotten
  CEL_REX_NOW=2500 _rg_steward rex_generation >/dev/null 2>&1
  CEL_REX_NOW=2500 _rg_steward rex_agents_down >/dev/null 2>&1
  assert_eq "$(jq -s '[.[] | select(.kind == "resolution")] | length' "$CEL_INBOX_DIR/alpha.jsonl")" 0
  assert_eq "$(_rg_root_items rex-agents-down | wc -l | tr -d ' ')" 1
  local item; item="$(_rg_root_items rex-agents-down)"
  assert_eq "$(jq -r .kind <<<"$item")" blocked
  assert_contains "$(jq -r .message <<<"$item")" "alpha-orch (down since"
  assert_contains "$(jq -r .message <<<"$item")" "$_RG_INV"
  assert_contains "$(jq -r .message <<<"$item")" 'by hand: cel agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1'
  # doctor says the same
  source "$CEL_ROOT/lib/doctor.sh"
  local doc rc=0; doc="$(doctor_rex_owed_lines 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$doc" 'alpha-orch is down since a Rex restart'
  # it comes back on its next due try (the launcher admits it now)
  CEL_REX_NOW=3200 _rg_steward rex_generation >/dev/null 2>&1
  CEL_REX_NOW=3200 _rg_steward rex_agents_down >/dev/null 2>&1
  CEL_REX_NOW=3300 _rg_steward rex_agents_down >/dev/null 2>&1
  local f="$CEL_INBOX_DIR/alpha.jsonl"
  assert_eq "$(jq -s --arg id "$(jq -r .id <<<"$item")" '[.[] | select(.kind == "resolution" and .ref == $id)] | length' "$f")" 1
  assert_eq "$(jq -s '[.[] | select(.to == "root" and (.message | startswith("cleared: every agent whose resume")))] | length' "$f")" 1
  # the later try that brought it back asks nobody anything: a routine notice
  assert_contains "$(jq -rs '[.[] | select(.to == "owner" and .routine == true and .notice == "restart")] | last | .happened' "$f")" 'Resumed in their saved sessions and alive: alpha-orch.'
  assert_eq "$(jq -s '[.[] | select(.to == "alpha-orch")] | length' "$f")" 1
  doc="$(doctor_rex_owed_lines 2>&1)" || { echo "doctor still fails: $doc"; _rg_down; return 1; }
  _rg_down
}

# ── an agent running twice (30 Nov 2026) ────────────────────────────────────
_rg_fake_proc() { # <pid> <ppid> <cwd> <environ-nul-separated|""> <argv...>
  local pid="$1" ppid="$2" cwd="$3" env="$4" d; shift 4
  d="$CEL_PROC_ROOT/$pid"; mkdir -p "$d"
  printf '%s\0' "$@" > "$d/cmdline"
  printf 'Name:\tx\nPPid:\t%s\n' "$ppid" > "$d/status"
  ln -sfn "$cwd" "$d/cwd"
  printf '%b' "$env" > "$d/environ"
}

# `claude -c`, typed into the shell Rex had restored in a lane's old session,
# ran for hours beside the lane's registered runtime. A runtime Celestial did
# not start in a managed agent's directory is named - once, to root, by the
# doctor - and nothing under the registered one, nothing that is no agent,
# nothing elsewhere, and none of the copy's own children is.
test_steward_and_doctor_name_an_agent_running_twice_once_and_clear_it() {
  _rg_setup
  _rg_agent alpha-lane solo idle "$(_rg_line alpha)"
  local reg cwd="$RT/ws/products/alpha"
  reg="$(jq -r .pid "$CEL_REX_STATE/alpha-lane.json")"
  export CEL_PROC_ROOT="$RT/proc"
  _rg_fake_proc "$reg" 1 "$cwd" '' /home/u/.local/bin/claude --resume 6b90062c-f7b9-4cf4-859c-6bba6e90df1d
  _rg_fake_proc 4300 2090 "$cwd" 'REX_SESSION=session:old\0REX_BLOCK=block:old\0' claude -c
  _rg_fake_proc 4301 4300 "$cwd" '' node /x/cli.js          # the copy's own child
  _rg_fake_proc 4302 "$reg" "$cwd" '' pi --mode rpc        # under the registered runtime
  _rg_fake_proc 4303 1 "$RT/elsewhere" '' claude -c       # another directory
  _rg_fake_proc 4304 1 "$cwd" '' vim notes.md              # no agent
  local rows; rows="$(run_lane_duplicates)"
  assert_eq "$rows" "$(printf 'alpha-lane\t%s\t%s\t4300\trex/session:old/block:old\tclaude -c' "$cwd" "$reg")"
  source "$CEL_ROOT/lib/doctor.sh"
  local doc rc=0; doc="$(doctor_lane_duplicate_lines 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$doc" "alpha-lane runs twice: registered pid $reg, and pid 4300 (claude -c) in rex/session:old/block:old"
  _steward_lane_duplicates >/dev/null 2>&1; _steward_lane_duplicates >/dev/null 2>&1
  assert_eq "$(_rg_root_items agent-duplicate | wc -l | tr -d ' ')" 1
  assert_eq "$(_rg_root_items agent-duplicate | jq -r .kind)" blocked
  assert_contains "$(_rg_root_items agent-duplicate | jq -r .message)" 'never the registered one'
  # the copy is closed: the item comes down
  rm -rf "$CEL_PROC_ROOT/4300" "$CEL_PROC_ROOT/4301"
  assert_eq "$(run_lane_duplicates)" ""
  _steward_lane_duplicates >/dev/null 2>&1
  assert_eq "$(jq -s '[.[] | select(.to == "root" and (.message | startswith("cleared: no managed agent has a second runtime")))] | length' "$CEL_INBOX_DIR/alpha.jsonl")" 1
  doctor_lane_duplicate_lines >/dev/null 2>&1 || { echo 'doctor still fails'; unset CEL_PROC_ROOT; _rg_down; return 1; }
  unset CEL_PROC_ROOT
  _rg_down
}

# ── an omp agent whose model calls fail (b223) ───────────────────────────────
# omp's own log for its process: a models.yml that failed to load turns off every
# custom provider, and a model call with no key says so there. The steward names
# such an agent once, to root, with its restart in place; the doctor names it too.
_rg_omp_log() { # <pid> <json line...>: that process's omp log under CEL_OMP_LOG_DIR
  local pid="$1" line; shift
  mkdir -p "$CEL_OMP_LOG_DIR"
  : > "$CEL_OMP_LOG_DIR/omp.2026-12-21.$pid.log"
  for line in "$@"; do printf '%s\n' "$line" >> "$CEL_OMP_LOG_DIR/omp.2026-12-21.$pid.log"; done
}
_rg_ago() { date -u -d "@$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%S.000Z; } # <seconds ago> -> a log timestamp
_rg_models_fail() { # <pid> <seconds ago> [models.yml path]: omp could not load its models.yml
  printf '{"timestamp":"%s","level":"warn","pid":%s,"message":"Failed to parse config file","path":"%s","error":{"name":"LoadError","message":"Failed to load config file models, Schema error: providers.celgw-codex.models.8.thinking.efforts.5: must be one of six efforts (was persistent)"}}' "$(_rg_ago "$2")" "$1" "${3:-/home/u/.omp/agent/models.yml}"
}
_rg_no_key() { # <pid> <seconds ago>: a model call that found no key for celgw
  printf '{"timestamp":"%s","level":"warn","pid":%s,"message":"agent turn ended with provider error","provider":"celgw","model":"omp/claude-haiku-5-5","errorMessage":"No API key for provider: celgw"}' "$(_rg_ago "$2")" "$1"
}

test_an_omp_agent_whose_models_fail_is_named_once_with_its_restart_and_clears() {
  _rg_setup
  _rg_agent alpha-lane solo idle "$(_rg_line alpha)"
  _rg_agent beta-lane solo idle "$(_rg_line beta)"
  _rg_agent gamma-lane solo idle "$(_rg_line gamma)"
  local a b c doc rc=0 msg
  a="$(jq -r .pid "$CEL_REX_STATE/alpha-lane.json")"
  b="$(jq -r .pid "$CEL_REX_STATE/beta-lane.json")"
  c="$(jq -r .pid "$CEL_REX_STATE/gamma-lane.json")"
  export CEL_PROC_ROOT="$RT/proc" CEL_OMP_LOG_DIR="$RT/logs"; mkdir -p "$CEL_PROC_ROOT"
  _rg_omp_log "$a" "$(_rg_models_fail "$a" 60)"
  _rg_omp_log "$b" "$(_rg_no_key "$b" 120)"
  _rg_omp_log "$c" "$(_rg_no_key "$c" 7200)"
  source "$CEL_ROOT/lib/doctor.sh"
  doc="$(doctor_omp_failure_lines 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { unset CEL_PROC_ROOT CEL_OMP_LOG_DIR; _rg_down; return 1; }
  assert_contains "$doc" "alpha-lane (solo) is failing its model calls: its models.yml failed to load"
  assert_contains "$doc" "cel agent start orchestrator --product alpha --workspace alpha --session-backend rex --model m1 --restart"
  assert_contains "$doc" "beta-lane (solo) is failing its model calls: a model call found no API key for provider celgw"
  case "$doc" in *gamma-lane*) echo "gamma-lane named from a failure two hours old"; unset CEL_PROC_ROOT CEL_OMP_LOG_DIR; _rg_down; return 1 ;; esac
  # the steward raises one open item for the set, however many ticks run
  _steward_lane_duplicates >/dev/null 2>&1; _steward_lane_duplicates >/dev/null 2>&1
  assert_eq "$(_rg_root_items agent-omp-models | wc -l | tr -d ' ')" 1
  assert_eq "$(_rg_root_items agent-omp-models | jq -r .kind)" blocked
  msg="$(_rg_root_items agent-omp-models | jq -r .message)"
  assert_contains "$msg" "alpha-lane (solo)"
  assert_contains "$msg" "beta-lane (solo)"
  case "$msg" in *gamma-lane*) echo "steward named gamma-lane"; unset CEL_PROC_ROOT CEL_OMP_LOG_DIR; _rg_down; return 1 ;; esac
  # the logs go (the failures age out or the agents come back): the item comes down, and the doctor is silent
  rm -rf "$CEL_OMP_LOG_DIR"
  doc="$(doctor_omp_failure_lines 2>&1)"; rc=$?
  assert_eq "$rc" 0 || { unset CEL_PROC_ROOT CEL_OMP_LOG_DIR; _rg_down; return 1; }
  assert_eq "$doc" ""
  _steward_lane_duplicates >/dev/null 2>&1
  assert_eq "$(jq -s '[.[] | select(.to == "root" and (.message | startswith("cleared: no omp agent")))] | length' "$CEL_INBOX_DIR/alpha.jsonl")" 1
  unset CEL_PROC_ROOT CEL_OMP_LOG_DIR
  _rg_down
}

# A pid's newest omp log decides (b281): a failure in an older log of the same process does not name the agent once
# its newest log is clean, and a failure in the newest one names it whatever the older logs say.
test_an_omp_failure_is_judged_on_the_newest_log_of_its_process() {
  _rg_setup
  _rg_agent alpha-lane solo idle "$(_rg_line alpha)"
  local a doc rc=0
  a="$(jq -r .pid "$CEL_REX_STATE/alpha-lane.json")"
  export CEL_PROC_ROOT="$RT/proc" CEL_OMP_LOG_DIR="$RT/logs"; mkdir -p "$CEL_PROC_ROOT" "$RT/logs"
  source "$CEL_ROOT/lib/doctor.sh"
  printf '%s\n' "$(_rg_no_key "$a" 60)" > "$RT/logs/omp.2026-12-21.$a.log"
  : > "$RT/logs/omp.2026-12-22.$a.log"
  doc="$(doctor_omp_failure_lines 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { unset CEL_PROC_ROOT CEL_OMP_LOG_DIR; _rg_down; return 1; }
  assert_eq "$doc" "" || { unset CEL_PROC_ROOT CEL_OMP_LOG_DIR; _rg_down; return 1; }
  printf '%s\n' "$(_rg_no_key "$a" 60)" > "$RT/logs/omp.2026-12-22.$a.log"
  rc=0; doc="$(doctor_omp_failure_lines 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { unset CEL_PROC_ROOT CEL_OMP_LOG_DIR; _rg_down; return 1; }
  assert_contains "$doc" "alpha-lane (solo) is failing its model calls: a model call found no API key for provider celgw"
  unset CEL_PROC_ROOT CEL_OMP_LOG_DIR
  _rg_down
}

# A models.yml load failure is logged once per reload, and an idle broken agent logs
# nothing more: it stands until the file is rewritten after the line, not for a
# window (b223 follow-up). A dead agent is never named.
test_a_models_load_failure_stands_until_models_yml_is_rewritten_or_the_agent_exits() {
  _rg_setup
  _rg_agent alpha-lane solo idle "$(_rg_line alpha)"
  local a doc rc=0 i
  a="$(jq -r .pid "$CEL_REX_STATE/alpha-lane.json")"
  export CEL_PROC_ROOT="$RT/proc" CEL_OMP_LOG_DIR="$RT/logs"; mkdir -p "$CEL_PROC_ROOT" "$RT/agent"
  printf 'providers: {}\n' > "$RT/agent/models.yml"; touch -d '3 hours ago' "$RT/agent/models.yml"
  _rg_omp_log "$a" "$(_rg_models_fail "$a" 7200 "$RT/agent/models.yml")"
  source "$CEL_ROOT/lib/doctor.sh"
  # two hours after the line, the file untouched since before it: still named
  doc="$(doctor_omp_failure_lines 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { unset CEL_PROC_ROOT CEL_OMP_LOG_DIR; _rg_down; return 1; }
  assert_contains "$doc" "alpha-lane (solo) is failing its model calls: its models.yml failed to load"
  # the file rewritten after the line: no longer standing
  touch "$RT/agent/models.yml"
  rc=0; doc="$(doctor_omp_failure_lines 2>&1)" || rc=$?
  assert_eq "$rc" 0 || { unset CEL_PROC_ROOT CEL_OMP_LOG_DIR; _rg_down; return 1; }
  assert_eq "$doc" ""
  # rewritten back to older than the line, and the agent exits: not named either
  touch -d '3 hours ago' "$RT/agent/models.yml"
  rc=0; doc="$(doctor_omp_failure_lines 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { unset CEL_PROC_ROOT CEL_OMP_LOG_DIR; _rg_down; return 1; }
  kill "$a" 2>/dev/null || true
  for ((i = 0; i < 100; i++)); do _rex_live "$CEL_REX_STATE/alpha-lane.json" || break; sleep 0.05; done
  rc=0; doc="$(doctor_omp_failure_lines 2>&1)" || rc=$?
  assert_eq "$rc" 0
  assert_eq "$doc" ""
  unset CEL_PROC_ROOT CEL_OMP_LOG_DIR
  _rg_down
}

# The omp check is not skipped when the duplicate-runtime half fails (b223 follow-up):
# the step's first half failing under set -e must not end the step before it.
test_the_omp_failure_check_runs_when_the_duplicate_runtime_check_fails() {
  _rg_setup
  _rg_agent alpha-lane solo idle "$(_rg_line alpha)"
  local a
  a="$(jq -r .pid "$CEL_REX_STATE/alpha-lane.json")"
  export CEL_PROC_ROOT="$RT/proc" CEL_OMP_LOG_DIR="$RT/logs"; mkdir -p "$CEL_PROC_ROOT"
  _rg_omp_log "$a" "$(_rg_no_key "$a" 60)"
  (
    set -e
    _steward_twice_runtimes() { return 1; }
    _steward_lane_duplicates
  ) >/dev/null 2>&1
  assert_eq "$(_rg_root_items agent-omp-models | wc -l | tr -d ' ')" 1
  unset CEL_PROC_ROOT CEL_OMP_LOG_DIR
  _rg_down
}

# omp's shared headless Chrome (5 Dec 2026) was named every tick as a second
# runtime of the lane it was opened from: the browser runs under omp's
# systemd-user worker daemon (`omp __omp_worker_daemon`), in the lane's
# directory, and Chrome's helpers rewrite their argv into one string whose
# last path ends in `omp.browser.headless.profile`. A runtime is its main
# process, named by argv[0] (or a node/bun script); nothing a runtime's
# internal helper starts is one. Two real omp mains in a lane still are.
test_lane_duplicates_skip_the_omp_daemons_browser_but_not_a_second_omp() {
  _rg_setup
  _rg_agent alpha-lane solo idle "$(_rg_line alpha)"
  local reg cwd="$RT/ws/products/alpha" chrome="/home/u/.omp/puppeteer/chrome/linux-157/chrome-linux64/chrome"
  local prof="--user-data-dir=/home/u/.omp/run/daemons/e10a/omp.browser.headless.profile"
  reg="$(jq -r .pid "$CEL_REX_STATE/alpha-lane.json")"
  export CEL_PROC_ROOT="$RT/proc"
  _rg_fake_proc "$reg" 1 "$cwd" '' /home/u/.local/bin/omp --resume /s/a.jsonl
  _rg_fake_proc 4400 1 /home/u '' /home/u/.local/bin/omp __omp_worker_daemon
  _rg_fake_proc 4401 4400 "$cwd" '' "$chrome" --headless=new "$prof"
  _rg_fake_proc 4402 4401 "$cwd" '' "$chrome --type=zygote --no-sandbox --headless=new $prof"
  _rg_fake_proc 4403 4401 "$cwd" '' "$chrome --type=utility --utility-sub-type=network.mojom.NetworkService $prof"
  _rg_fake_proc 4404 4400 "$cwd" '' pi --mode rpc          # anything else the daemon runs
  local rows; rows="$(run_lane_duplicates)"
  assert_eq "$rows" "" || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  # a second omp main in the lane is still a second runtime
  _rg_fake_proc 4405 2090 "$cwd" '' /home/u/.local/bin/omp --resume /s/a.jsonl
  rows="$(run_lane_duplicates)"
  assert_eq "$rows" "$(printf 'alpha-lane\t%s\t%s\t4405\t-\t/home/u/.local/bin/omp --resume /s/a.jsonl' "$cwd" "$reg")" \
    || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  # and so is one whose argv was rewritten into a single string
  rm -rf "$CEL_PROC_ROOT/4405"
  _rg_fake_proc 4406 2090 "$cwd" '' "omp --continue"
  rows="$(run_lane_duplicates)"
  assert_eq "$rows" "$(printf 'alpha-lane\t%s\t%s\t4406\t-\tomp --continue' "$cwd" "$reg")" \
    || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  rm -rf "$CEL_PROC_ROOT/4406"
  # an option is never a runtime, wherever it points: a Chrome whose first
  # flag is the profile, outside the daemon, as one string and NUL-separated
  _rg_fake_proc 4407 1 "$cwd" '' "/opt/chrome --user-data-dir=/x/omp.browser.headless.profile"
  _rg_fake_proc 4408 1 "$cwd" '' chrome --user-data-dir=/x/omp
  _rg_fake_proc 4409 1 "$cwd" '' /opt/chrome --user-data-dir=/x/omp.browser.headless.profile --headless=new
  rows="$(run_lane_duplicates)"
  assert_eq "$rows" "" || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  # only the named daemon's subtree is skipped: an omp main under any other
  # `omp __x` process is still a second runtime
  _rg_fake_proc 4410 1 /home/u '' /home/u/.local/bin/omp __something_else
  _rg_fake_proc 4411 4410 "$cwd" '' /home/u/.local/bin/omp --resume /s/a.jsonl
  rows="$(run_lane_duplicates)"
  assert_eq "$rows" "$(printf 'alpha-lane\t%s\t%s\t4411\t-\t/home/u/.local/bin/omp --resume /s/a.jsonl' "$cwd" "$reg")" \
    || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  unset CEL_PROC_ROOT
  _rg_down
}

# Herdr resumes its own saved agents when its server starts again (0.9.1,
# `resume_agents_on_restore`, on by default): an `omp --resume=` in a herdr
# pane, in the directory of an agent that now runs in Rex, is a second copy.
test_lane_duplicates_name_an_agent_herdr_resumed_beside_its_rex_launch() {
  _rg_setup
  _rg_agent alpha-lane solo idle "$(_rg_line alpha)"
  local reg cwd="$RT/ws/products/alpha"
  reg="$(jq -r .pid "$CEL_REX_STATE/alpha-lane.json")"
  export CEL_PROC_ROOT="$RT/proc"
  _rg_fake_proc 4400 50 "$cwd" 'HERDR_PANE_ID=w2:p1\0' omp --resume="$RT/sessions/alpha-lane.jsonl"
  assert_eq "$(run_lane_duplicates)" "$(printf 'alpha-lane\t%s\t%s\t4400\tw2:p1\tomp --resume=%s' "$cwd" "$reg" "$RT/sessions/alpha-lane.jsonl")"
  unset CEL_PROC_ROOT
  _rg_down
}

# A WINDOW REX MOVED TO ANOTHER SESSION keeps its block, and its receipt takes
# the new session and pane. A runtime started before the move still carries the
# session it was started in: its child resuming the same conversation, in the
# agent's own terminal, is that agent's copy - not a second writer. A copy in a
# terminal no receipt names still counts.
test_session_resumers_follow_a_moved_window_by_its_block() {
  _rg_setup
  _rg_agent widget-orch solo idle "$(_rg_line widget)"
  local f="$CEL_REX_STATE/widget-orch.json" reg sess cwd="$RT/ws/products/widget" rows
  reg="$(jq -r .pid "$f")"; sess="$(jq -r .agent_session.value "$f")"
  jq '.rex_session = "session:moved" | .pane_id = ("rex/session:moved/" + .rex_block)' "$f" > "$RT/r.json" && mv "$RT/r.json" "$f"
  export CEL_PROC_ROOT="$RT/proc"
  _rg_fake_proc 4500 "$reg" "$cwd" 'REX_SESSION=session:widget-orch\0REX_BLOCK=block:widget-orch\0' omp --resume "$sess"
  rows="$(run_session_resumers)"
  assert_eq "$rows" "$(printf '%s\t%s\trex/session:moved/block:widget-orch' "$sess" "$reg")" \
    || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  rm -rf "$CEL_PROC_ROOT/4500"
  _rg_fake_proc 4501 "$reg" "$cwd" 'REX_SESSION=session:widget-orch\0REX_BLOCK=block:elsewhere\0' omp --resume "$sess"
  rows="$(run_session_resumers)"
  assert_eq "$rows" "$(printf '%s\t%s\trex/session:moved/block:widget-orch\n%s\t4501\trex/session:widget-orch/block:elsewhere' "$sess" "$reg" "$sess")" \
    || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  unset CEL_PROC_ROOT
  _rg_down
}

# THE SAME BLOCK, THE CURRENT PANE: a lane's copy of an agent whose window Rex
# moved is named at the pane the receipt now gives its block, not at the session
# its own environment still carries.
test_lane_duplicates_name_a_moved_agents_copy_at_its_current_pane() {
  _rg_setup
  _rg_agent alpha-lane solo idle "$(_rg_line alpha)"
  local f="$CEL_REX_STATE/alpha-lane.json" reg cwd="$RT/ws/products/alpha" rows
  reg="$(jq -r .pid "$f")"
  jq '.rex_session = "session:moved" | .pane_id = ("rex/session:moved/" + .rex_block)' "$f" > "$RT/r.json" && mv "$RT/r.json" "$f"
  export CEL_PROC_ROOT="$RT/proc"
  _rg_fake_proc 4300 2090 "$cwd" 'REX_SESSION=session:alpha-lane\0REX_BLOCK=block:alpha-lane\0' claude -c
  rows="$(run_lane_duplicates)"
  assert_eq "$rows" "$(printf 'alpha-lane\t%s\t%s\t4300\trex/session:moved/block:alpha-lane\tclaude -c' "$cwd" "$reg")" \
    || { unset CEL_PROC_ROOT; _rg_down; return 1; }
  unset CEL_PROC_ROOT
  _rg_down
}

# An owed entry for a dead launch, made as the restore makes it.
_rg_owed() { # <name> [gone]: gone = its receipt removed (a closed dead terminal)
  local f="$CEL_REX_STATE/$1.json" snap="$RT/snap"
  _rg_agent "$1" solo idle "$(_rg_line "${1%-orch}")"
  CEL_ROOT="$RT/celroot" rex_generation_tick >/dev/null
  kill "$(jq -r .pid "$f")"
  for ((i = 0; i < 50; i++)); do _rex_live "$f" || break; sleep 0.05; done
  mkdir -p "$snap"; cp "$f" "$snap/"
  [ "${2:-}" != gone ] || rm -f "$f"
  _rex_owed_note "$(printf 'failed\t%s\t%s\tcel agent start: the launch was refused' "$1" "$RT/ws")" "$snap"
}

# One live launch, no server answering (a server this client cannot reach),
# a resume owed: no second server is started, nothing is relaunched, the debt
# is held, still owed.
test_rex_owed_retry_never_starts_a_server_beside_a_live_launch() {
  _rg_setup
  _rg_owed beta-orch
  _rg_agent alpha-orch solo idle "$(_rg_line alpha)"
  : > "$REXT_SRV/instance"
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'held\tbeta-orch\t%s\tno Rex server answered, but a managed launch is still live' "$RT/ws")"
  ! grep -q '^start' "$REXT_CALLS" 2>/dev/null || { echo "started a server: $(cat "$REXT_CALLS")"; _rg_down; return 1; }
  [ ! -e "$REXT_LOG" ] || { echo "relaunched: $(cat "$REXT_LOG")"; _rg_down; return 1; }
  assert_eq "$(rex_resume_owed | cut -f1)" beta-orch
  _rg_down
}

# A deliberate stop cancels the debt, even when the failed attempt left no
# receipt (after "-", which a retry cannot tell from a stop): the operator
# drops it by name, and no tick relaunches it. A stop of a receipt still on
# disk (cel ws down, a restart) drops it too.
test_rex_owed_resume_is_cancelled_by_a_drop_or_a_stop() {
  _rg_setup
  _rg_owed alpha-orch gone
  assert_eq "$(rex_resume_owed | cut -f1)" alpha-orch
  assert_eq "$(cut -f4 "$CEL_REX_STATE/resume-owed/alpha-orch.tsv")" -
  local out; out="$(cmd_sessions owed)"
  assert_contains "$out" 'stop retrying: cel agent owed --drop alpha-orch'
  cmd_sessions owed --drop alpha-orch >/dev/null 2>&1
  assert_eq "$(rex_resume_owed)" ""
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  [ ! -e "$REXT_LOG" ] || { echo "relaunched after a drop: $(cat "$REXT_LOG")"; _rg_down; return 1; }
  if (cmd_sessions owed --drop alpha-orch) >/dev/null 2>&1; then echo 'dropped a debt that is not owed'; _rg_down; return 1; fi
  # `cel ws down` cancels its workspace's debts (rex_owed_names_in +
  # rex_owed_cancel, under the generation lock); nothing is relaunched after
  _rg_owed beta-orch
  assert_eq "$(rex_owed_names_in "$RT/ws")" beta-orch
  assert_eq "$(rex_owed_names_in "$RT/other")" ""
  rex_owed_cancel $(rex_owed_names_in "$RT/ws")
  assert_eq "$(rex_resume_owed)" ""
  assert_eq "$(CEL_ROOT="$RT/celroot" rex_generation_tick)" ""
  [ ! -e "$REXT_LOG" ] || { echo "relaunched after a stop: $(cat "$REXT_LOG")"; _rg_down; return 1; }
  _rg_down
}

# A retry's own relaunch line stops the dead launch's terminal (rex_agent_stop,
# as `cel agent start --restart` does) before it relaunches. If that relaunch then
# fails, the debt stands - one more try, the same since - and a later try
# brings the agent back. Only an operator's stop cancels a debt.
test_rex_owed_debt_survives_its_own_retry_stopping_the_dead_launch() {
  _rg_setup
  _rg_owed alpha-orch
  local since; since="$(cut -f1 "$CEL_REX_STATE/resume-owed/alpha-orch.tsv")"
  printf 'stopfail:cel agent start: the relaunch failed after stopping its terminal\n' > "$REXT_SRV/attempts-alpha"
  local out; out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'failed\talpha-orch\t%s\tcel agent start: the relaunch failed after stopping its terminal' "$RT/ws")"
  [ ! -e "$CEL_REX_STATE/alpha-orch.json" ] || { echo 'the relaunch did not stop the dead launch'; _rg_down; return 1; }
  assert_eq "$(rex_resume_owed | cut -f1,3,5)" "$(printf 'alpha-orch\t%s\t2' "$since")"
  out="$(CEL_ROOT="$RT/celroot" rex_generation_tick)"
  assert_contains "$out" "$(printf 'resumed\talpha-orch\t%s' "$RT/ws")"
  assert_eq "$(rex_resume_owed)" ""
  _rg_down
}
