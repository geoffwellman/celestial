# shellcheck shell=bash
# HEAVY WORK GOES WHERE THE BOX CAN AFFORD IT (docs/sandboxes.md "Offloading
# heavy work"): `cel box offload -- <cmd>` runs a command here, in the box's
# build slot, or in the repo's one sandbox, and always says which and why.
# The sandbox here is the `fake` provider (folders under
# CEL_SANDBOX_FAKE_DIR); no test reaches Daytona or spends anything.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

_off_setup() { # -> T, SB; a repo with one commit at $T/repo, the runtime installed
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  SB="$XDG_DATA_HOME/cel/sandbox"
  export CEL_SANDBOX_FAKE_DIR="$T/fake" DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox"
  # Root's mail waits in the first registered workspace, so the box has one.
  printf 'workspaces:\n  ops:\n    path: %s\n' "$T/ops" >"$XDG_DATA_HOME/cel/registry.yaml"
  export CEL_BUILD_SLOT_DIR="$T/slots" CEL_BUILD_SLOT_POLL=0.1 CEL_OFFLOAD_POLL_MS=100
  # A git that finds no bare repository by itself, as some boxes set it:
  # the sandbox's scripts (which the fake runs with this host's git) name
  # their bare store every time.
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=explicit
  unset CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW CEL_MEMINFO
  git init -q -b main "$T/repo" && printf 'one\n' >"$T/repo/README" && git -C "$T/repo" add README \
    && git -C "$T/repo" -c user.email=t@t -c user.name=t commit -qm one
}
_off() { (cd "$T/repo" && "$CEL_ROOT/bin/cel" box offload "$@"); }
_route() { # <flags and command...> -> the decision line of a dry run
  _off --dry-run "$@" 2>&1 | grep -m1 '^cel box offload: '
}
_meminfo() { # <MemAvailable GB> -> CEL_MEMINFO
  printf 'MemTotal: 24000000 kB\nMemAvailable: %s kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n' \
    "$(( $1 * 1024 * 1024 ))" >"$T/meminfo"
  export CEL_MEMINFO="$T/meminfo"
}

test_offload_routes_each_command_class_and_says_why() {
  _off_setup || return 1
  local l
  # scoped: one package, a test name, a single test file - here
  l="$(_route --provider fake -- cargo test -p cel-sandbox)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "scoped" || return 1
  l="$(_route --provider fake -- cargo test proxy_caps)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "scoped" || return 1
  # its arguments are never repeated
  case "$l" in *proxy_caps*) echo "an argument was printed: $l"; return 1 ;; esac
  l="$(_route --provider fake -- cargo test -pzebra42)"
  case "$l" in *zebra42*) echo "an argument was printed: $l"; return 1 ;; esac
  l="$(_route --provider fake -- bash tests/run.sh gc.test.sh)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "scoped" || return 1
  # a known heavy class - the sandbox
  local c
  for c in "cargo test --workspace" "cargo build --release" "bash tests/run.sh" "./gradlew assemble" "docker build ."; do
    # shellcheck disable=SC2086
    l="$(_route --provider fake -- $c)"
    assert_contains "$l" "sandbox (fake)" || { echo "for: $c"; return 1; }
    assert_contains "$l" "heavy" || { echo "for: $c"; return 1; }
  done
  # neither heavy nor under pressure - here; --heavy sends it
  l="$(_route --provider fake -- echo hi)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "not a heavy class" || return 1
  l="$(_route --provider fake --heavy -- echo hi)"
  assert_contains "$l" "sandbox (fake)" || return 1; assert_contains "$l" "--heavy" || return 1
  # box-only things stay here; called --heavy, which asks for the sandbox,
  # they are not run at all unless the caller allows this box
  for c in "cel dash" "rex ls" "systemctl --user restart x" "curl http://127.0.0.1:8317/v1/models"; do
    # shellcheck disable=SC2086
    l="$(_route --provider fake -- $c)"
    assert_contains "$l" "here (build slot) - it needs this box" || { echo "for: $c"; return 1; }
    # shellcheck disable=SC2086
    l="$(_route --provider fake --heavy -- $c)"
    assert_contains "$l" "NOT RUN - --heavy asks for the sandbox, and it needs this box" || { echo "for: $c"; return 1; }
    # shellcheck disable=SC2086
    l="$(_route --provider fake --heavy --allow-local -- $c)"
    assert_contains "$l" "here (build slot)" || { echo "for: $c"; return 1; }
    assert_contains "$l" "needs this box" || { echo "for: $c"; return 1; }
  done
  # a secret on the line: here, and its value is never printed - by name,
  # by the shape of a value, by an env file (also inside an sh -c line)
  l="$(_route --provider fake -- env GH_TOKEN=sekrit-value cargo build --release)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "secret" || return 1
  case "$l" in *sekrit-value*) echo "the secret was printed: $l"; return 1 ;; esac
  # values made here, so no line of this file reads as a credential
  local pad v; pad="$(printf 'Ab1%.0s' {1..10})"
  for v in "gh""p_$pad" "github""_pat_$pad" "sk-ant-$pad" "sk-$pad" "AKIA$(printf 'Q%.0s' {1..16})" \
    "xox""b-$pad" "ey""J$pad.$pad" "$(printf 'ab%.0s' {1..25})" "$pad$pad"; do
    l="$(_route --provider fake -- cargo build --release --features "$v")"
    assert_contains "$l" "here (build slot)" || { echo "for a ${v:0:4}... value"; return 1; }
    assert_contains "$l" "credential" || { echo "for a ${v:0:4}... value"; return 1; }
    case "$l" in *"$v"*) echo "a value was printed: $l"; return 1 ;; esac
  done
  l="$(_route --provider fake -- docker build --env-file x.env .)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "env file" || return 1
  l="$(_route --provider fake -- sh -c 'source .env && cargo build --release')"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "env file" || return 1
  l="$(_route --provider fake -- sh -c '. ./.env; make test')"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "env file" || return 1
  # a 40-digit commit id is not a credential
  l="$(_route --provider fake -- cargo build --release --features "$(printf 'ab%.0s' {1..20})")"
  assert_contains "$l" "sandbox (fake)" || return 1
  # --local keeps a heavy one here
  l="$(_route --provider fake --local -- cargo test --workspace)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "--local" || return 1
  # a dry run makes nothing
  [ ! -e "$T/fake/calls.log" ] || ! grep -q '^create' "$T/fake/calls.log" || { echo "a dry run made a sandbox"; return 1; }
  rm -rf "$T"
}

test_offload_sends_plain_work_away_when_the_box_is_under_pressure() {
  _off_setup || return 1
  local l
  _meminfo 3
  l="$(_route --provider fake -- echo hi)"
  assert_contains "$l" "sandbox (fake)" || return 1; assert_contains "$l" "pressure" || return 1
  # still never a scoped one
  l="$(_route --provider fake -- cargo test -p x)"
  assert_contains "$l" "here (build slot)" || return 1
  _meminfo 6
  l="$(_route --provider fake -- echo hi)"
  assert_contains "$l" "here (build slot)" || return 1
  # the build slot held, nobody waiting: here; held with one waiting: away
  "$CEL_ROOT/bin/cel" box build-slot -- bash -c 'echo $$ >"$1"; exec sleep 30' _ "$T/sleep.pid" >/dev/null 2>&1 &
  local holder=$! i
  _off_end() { kill "${waiter:-}" "$(cat "$T/sleep.pid" 2>/dev/null)" "$holder" 2>/dev/null; wait 2>/dev/null; }
  for i in $(seq 1 100); do [ -s "$T/slots/slot-0.holder" ] && [ -s "$T/sleep.pid" ] && break; sleep 0.1; done
  [ -s "$T/slots/slot-0.holder" ] || { echo "the holder never took the slot"; _off_end; return 1; }
  l="$(_route --provider fake -- echo hi)"
  assert_contains "$l" "here (build slot)" || { _off_end; return 1; }
  "$CEL_ROOT/bin/cel" box build-slot -- true >/dev/null 2>&1 &
  local waiter=$!
  for i in $(seq 1 100); do compgen -G "$T/slots/wait-*" >/dev/null && break; sleep 0.1; done
  l="$(_route --provider fake -- echo hi)"
  _off_end
  assert_contains "$l" "sandbox (fake)" || return 1
  assert_contains "$l" "build slot is held and 1 wait" || return 1
  rm -rf "$T"
}

test_offload_keeps_it_here_when_the_sandbox_cannot_take_it() {
  _off_setup || return 1
  local l rc
  # Daytona with no key
  l="$(_route --provider daytona -- cargo test --workspace)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "Daytona is not configured" || return 1
  # uncommitted work would not reach it
  printf 'two\n' >"$T/repo/README"
  l="$(_route --provider fake -- cargo test --workspace)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "uncommitted" || return 1
  git -C "$T/repo" checkout -q README
  # so would a new file git does not ignore; an ignored one does not count
  printf 'new\n' >"$T/repo/new.txt"
  l="$(_route --provider fake -- cargo test --workspace)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "untracked" || return 1
  printf 'new.txt\n' >"$T/repo/.git/info/exclude"
  l="$(_route --provider fake -- cargo test --workspace)"
  assert_contains "$l" "sandbox (fake)" || return 1
  # the month's spend at its ceiling
  mkdir -p "$XDG_DATA_HOME/cel"
  printf 'sandbox:\n  monthly_ceiling_usd: 0\n' >"$XDG_DATA_HOME/cel/config.yaml"
  l="$(_route --provider fake -- cargo test --workspace)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "ceiling" || return 1
  rm -f "$XDG_DATA_HOME/cel/config.yaml"
  # a run makes the repo's sandbox; then its provider stops it (the owner's
  # stop): it stays stopped, and work stays here
  rc=0; _off --provider fake --heavy -- true >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || return 1
  local id; id="$(jq -r 'select(.purpose == "offload") | .id' "$SB"/receipts/*.json | head -1)"
  [ -n "$id" ] || { echo "no offload sandbox was made"; return 1; }
  _meta() { jq --arg s "$1" '.state = $s' "$T/fake/fake-$id/meta.json" >"$T/m" && mv "$T/m" "$T/fake/fake-$id/meta.json"; }
  _rcpt() { jq --arg s "$1" '.state = $s' "$SB/receipts/$id.json" >"$T/r" && mv "$T/r" "$SB/receipts/$id.json"; }
  # a state at its provider that is neither plainly running nor stopped:
  # not used, not resumed, and said
  _meta error
  l="$(_route --provider fake -- cargo test --workspace)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "is error at fake" || return 1
  _meta running
  _rcpt stopped; _meta archived
  l="$(_route --provider fake -- cargo test --workspace)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "is archived at fake" || return 1
  ! grep -q "^resume fake-$id" "$T/fake/calls.log" || { echo "an archived sandbox was resumed"; return 1; }
  # stopped here for idleness (not by the owner): resumed and used
  _meta stopped
  rc=0; _off --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  assert_contains "$(cat "$T/err")" "resuming the repo's sandbox $id" || return 1
  # the run ended with this host's own stop: stopped again, by the host
  assert_eq "$(jq -r '.state + " " + .life.stopped_by' "$SB/receipts/$id.json")" "stopped host" || return 1
  # then its provider stops it on its own while the receipt says running -
  # the owner's stop from his dashboard, as a running sandbox gets: it stays
  # stopped, and work stays here
  _rcpt running
  _meta stopped
  local resumed; resumed="$(grep -c "^resume fake-$id" "$T/fake/calls.log")"
  l="$(_route --provider fake -- cargo test --workspace)"
  assert_contains "$l" "here (build slot)" || return 1; assert_contains "$l" "stopped by the owner" || return 1
  rc=0; _off --provider fake -- cargo test --workspace >/dev/null 2>&1 || rc=$?
  rc=0; _off --provider fake --heavy -- true >/dev/null 2>&1 || rc=$?
  assert_eq "$(grep -c "^resume fake-$id" "$T/fake/calls.log")" "$resumed" \
    || { echo "the owner's stopped sandbox was resumed"; return 1; }
  assert_eq "$(jq -r .state "$SB/receipts/$id.json")" stopped || return 1
  jq -e '.life.stopped_by == "owner"' "$SB/receipts/$id.json" >/dev/null || { echo "the owner's stop was cleared"; return 1; }
  rm -rf "$T"
}

# The repo's one offload sandbox made and then stopped here for idleness -> $id; _meta <state> is its provider's word for it.
_off_stopped() {
  _off --provider fake --heavy -- true >/dev/null 2>&1 || return 1
  id="$(jq -r 'select(.purpose == "offload") | .id' "$SB"/receipts/*.json | head -1)"
  jq '.state = "stopped" | .life.stopped_by = "host"' "$SB/receipts/$id.json" >"$T/r" && mv "$T/r" "$SB/receipts/$id.json"
}
_off_meta() { jq --arg s "$1" '.state = $s' "$T/fake/fake-$id/meta.json" >"$T/m" && mv "$T/m" "$T/fake/fake-$id/meta.json"; }
_off_made() { grep -c '^create ' "$T/fake/calls.log"; }

# DAYTONA DELETES AN IDLE SANDBOX soon after it stops, while the receipt still says stopped: the provider's word that it is gone is
# enough to make another. An agent's own sandbox of the same repo is not offload's to judge, deleted or not.
test_offload_replaces_a_sandbox_its_provider_deleted() {
  _off_setup || return 1
  local id word rc agent="sbx-1-agent" l
  for word in deleted destroyed; do
    rm -rf "$SB/receipts" "$T/fake"
    _off_stopped || { echo "no sandbox was made"; return 1; }
    jq --arg i "$agent" '.id = $i | .purpose = "agent" | .provider_id = "fake-" + $i' "$SB/receipts/$id.json" > "$SB/receipts/$agent.json"
    cp -r "$T/fake/fake-$id" "$T/fake/fake-$agent"
    _off_meta "$word"; cp "$T/fake/fake-$id/meta.json" "$T/fake/fake-$agent/meta.json"
    # the decision goes to a sandbox, and a dry run records nothing
    l="$(_route --provider fake -- cargo test --workspace)"
    assert_contains "$l" "sandbox (fake)" || return 1
    assert_eq "$(jq -r .state "$SB/receipts/$id.json")" stopped || return 1
    rc=0; _off --provider fake --heavy -- cat README >"$T/out" 2>"$T/err" || rc=$?
    assert_eq "$rc $(cat "$T/out")" "0 one" || { cat "$T/err"; return 1; }
    assert_eq "$(grep -c "fake deleted the repo's sandbox $id: it is recorded as lost" "$T/err")" 1 || { cat "$T/err"; return 1; }
    assert_eq "$(jq -r '.state + " " + .note' "$SB/receipts/$id.json")" "lost deleted at fake" || return 1
    assert_eq "$(_off_made)" 2 || return 1
    assert_eq "$(jq -r .state "$SB/receipts/$agent.json")" stopped || { echo "an agent's sandbox was written off"; return 1; }
    # the new one is the repo's from then on
    rc=0; _off --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
    assert_eq "$rc $(_off_made)" "0 2" || { cat "$T/err"; return 1; }
  done
  rm -rf "$T"
}

# Anything but the provider's plain word that it is gone leaves the receipt as it is, and makes no second sandbox.
test_offload_never_writes_off_a_sandbox_on_another_answer() {
  _off_setup || return 1
  local id word rc
  _off_stopped || { echo "no sandbox was made"; return 1; }
  for word in deleting destroying archived error lost unheard-of; do
    _off_meta "$word"
    rc=0; _off --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
    assert_eq "$word $rc $(jq -r .state "$SB/receipts/$id.json") $(_off_made)" "$word 125 stopped 1" || { cat "$T/err"; return 1; }
  done
  # deleted, but the provider cannot be asked
  _off_meta deleted
  rc=0; (export CEL_SANDBOX_FAKE_FAIL=status; _off --provider fake --heavy -- true) >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc $(jq -r .state "$SB/receipts/$id.json") $(_off_made)" "125 stopped 1" || { cat "$T/err"; return 1; }
  assert_contains "$(cat "$T/err")" "could not be asked about" || return 1
  rm -rf "$T"
}

# Offloads started together, their sandbox deleted: one makes the new one, the others use it.
test_offloads_at_once_make_one_new_sandbox() {
  _off_setup || return 1
  local id n
  _off_stopped || { echo "no sandbox was made"; return 1; }
  _off_meta deleted
  for n in 1 2 3 4; do
    (_off --provider fake --heavy -- sh -c 'cat README' >"$T/out.$n" 2>"$T/err.$n"; echo $? >"$T/rc.$n") &
  done
  wait
  assert_eq "$(cat "$T"/rc.?  | paste -sd' ')" "0 0 0 0" || { cat "$T"/err.?; return 1; }
  assert_eq "$(cat "$T"/out.? | paste -sd' ')" "one one one one" || return 1
  assert_eq "$(_off_made)" 2 || { echo "sandboxes made: $(_off_made), the first and one new wanted"; cat "$T"/err.?; return 1; }
  rm -rf "$T"
}

# IN A NEW SANDBOX they also set up its git store at the same moment. That window is a few milliseconds, so a git that takes its time
# in it stands in, and refuses what git refuses: a store another is making, and a ref another fetch is writing.
test_offloads_at_once_share_one_git_store() {
  _off_setup || return 1
  local n
  mkdir "$T/slow"
  cat >"$T/slow/git" <<EOF
#!/bin/sh
git="$(command -v git)"
for last in "\$@"; do :; done
case " \$* " in
  *" init "*) mark="\$last.making" word="fatal: cannot mkdir \$last: File exists" ;;
  *" fetch "*) mark=ref.making word="error: cannot lock ref: File exists" ;;
  *) exec "\$git" "\$@" ;;
esac
mkdir "\$mark" 2>/dev/null || { echo "\$word" >&2; exit 128; }
sleep 0.4; "\$git" "\$@"; rc=\$?; rmdir "\$mark"; exit "\$rc"
EOF
  chmod +x "$T/slow/git"
  for n in 1 2 3 4; do
    (PATH="$T/slow:$PATH"; _off --provider fake --heavy -- sh -c 'cat README' >"$T/out.$n" 2>"$T/err.$n"; echo $? >"$T/rc.$n") &
  done
  wait
  assert_eq "$(cat "$T"/rc.? | paste -sd' ')" "0 0 0 0" || { cat "$T"/err.?; return 1; }
  assert_eq "$(cat "$T"/out.? | paste -sd' ')" "one one one one" || return 1
  assert_eq "$(find "$T/fake" -maxdepth 4 -name 'repo.*' ! -name repo.git | wc -l)" 0 || { echo "a store of its own was left behind"; return 1; }
  rm -rf "$T"
}

test_offload_runs_in_the_sandbox_streams_output_returns_the_exit_and_books_each_run() {
  _off_setup || return 1
  local rc out err head id
  head="$(git -C "$T/repo" rev-parse HEAD)"
  rc=0; out="$(_off --provider fake --heavy -- sh -c 'cat README; echo to-err >&2; exit 3' 2>"$T/err")" || rc=$?
  err="$(cat "$T/err")"
  assert_eq "$rc" 3 || { echo "$err"; return 1; }
  assert_eq "$out" one || return 1
  assert_contains "$err" "cel box offload: sandbox (fake) - --heavy" || return 1
  assert_contains "$err" "to-err" || return 1
  id="$(jq -r 'select(.purpose == "offload") | .id' "$SB"/receipts/*.json)"
  jq -e --arg r "$(cd "$T/repo" && pwd -P)" '.life.host_repo == $r and .state == "stopped" and .life.stopped_by == "host" and .idle_secs > 0' \
    "$SB/receipts/$id.json" >/dev/null || { echo "the sandbox is not the repo's, stopped by this host when its run ended, with an idle stop"; return 1; }
  jq -e --arg id "$id" --arg c "$head" 'select(.sandbox == $id and .run != null)
      | .run.where == "sandbox" and .run.exit == 3 and .run.commit == $c and .run.what == "sh"
        and (.run.why | contains("--heavy")) and .run.make_secs != null and .run.ship_secs != null and .run.wait_secs == 0' "$SB/spend.jsonl" >/dev/null \
    || { echo "no ledger row for the run:"; cat "$SB/spend.jsonl"; return 1; }
  # a new commit reaches the warm sandbox, which is used again
  printf 'two\n' >"$T/repo/README" && git -C "$T/repo" -c user.email=t@t -c user.name=t commit -qam two
  mkdir -p "$T/repo/sub"
  rc=0; out="$(_off --provider fake --heavy --artifact out/a.txt -- sh -c 'cat README; mkdir -p out; echo art >out/a.txt' 2>"$T/err")" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  assert_eq "$out" two || return 1
  assert_eq "$(cat "$T/repo/out/a.txt")" art || return 1
  assert_eq "$(grep -c '^create ' "$T/fake/calls.log")" 1 || { echo "the warm sandbox was not used again"; return 1; }
  assert_contains "$(cat "$T/err")" "resuming the repo's sandbox $id" || return 1
  # a run kept here is booked too, at no cost
  rc=0; _off --provider fake -- sh -c 'exit 0' >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || return 1
  assert_contains "$(cat "$T/err")" "here (build slot)" || return 1
  jq -e 'select(.run != null and .run.where == "here") | .usd == 0 and .run.exit == 0
      and (.run.why | contains("not a heavy class"))' "$SB/spend.jsonl" >/dev/null \
    || { echo "no ledger row for the local run:"; cat "$SB/spend.jsonl"; return 1; }
  rm -rf "$T"
}

test_offload_never_gives_the_sandbox_a_secret() {
  _off_setup || return 1
  local rc s=sentinel
  # Built from parts, so no line here reads as a credential to a scanner.
  export DAYTONA_API_KEY="$s-1" GH_TOKEN="$s-2" OMP_GATEWAY_TOKEN="$s-3" ANTHROPIC_API_KEY="$s-4"
  rc=0; _off --provider fake --heavy -- sh -c 'echo ok' >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 0 || return 1
  # what the provider was given: every call's command line, the sandbox's
  # environment and every file put in it
  if grep -rq 'sentinel-' "$T/fake"; then
    echo "a secret reached the sandbox:"; grep -rl 'sentinel-' "$T/fake"; return 1
  fi
  jq -e 'select(.purpose == "offload") | .life.host_repo != null' "$SB"/receipts/*.json >/dev/null || return 1
  rm -rf "$T"
}

# A run the sandbox was wanted for and did not get is never silent. --heavy
# insists on the sandbox: nothing runs here (exit 125) unless --allow-local
# says it may; any other run that falls back says so on a line of its own,
# with the reason, before the command's output and after it.
test_offload_heavy_is_not_run_here_unless_allowed_and_a_fallback_says_so() {
  _off_setup || return 1
  local rc out id
  # at the decision: uncommitted work would not reach the sandbox
  printf 'two\n' >"$T/repo/README"
  rc=0; out="$(_off --dry-run --provider fake --heavy -- echo hi 2>&1)" || rc=$?
  assert_eq "$rc" 125 || { echo "$out"; return 1; }
  assert_contains "$out" "cel box offload: NOT RUN - --heavy asks for the sandbox, and 1 uncommitted" || return 1
  assert_contains "$out" "--allow-local" || return 1
  case "$out" in *"here ("*) echo "a run that was refused named a place: $out"; return 1 ;; esac
  rc=0; _off --provider fake --heavy --no-slot -- sh -c 'echo ran >"$1"' _ "$T/ran" >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 125 || { cat "$T/err"; return 1; }
  [ ! -e "$T/ran" ] || { echo "a --heavy command the sandbox could not take ran here"; return 1; }
  # allowed, or a heavy class nobody insisted on: here, and it says so
  out="$(_off --dry-run --provider fake --heavy --allow-local -- echo hi 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$(sed -n 1p <<<"$out")" "here (build slot) - wanted the sandbox (--heavy" || return 1
  assert_contains "$(sed -n 2p <<<"$out")" "cel box offload: FALLBACK - this runs on this box, not in the sandbox: 1 uncommitted" || return 1
  out="$(_off --dry-run --provider fake -- cargo test --workspace 2>&1)" || { echo "$out"; return 1; }
  assert_contains "$(sed -n 2p <<<"$out")" "cel box offload: FALLBACK - this runs on this box, not in the sandbox: 1 uncommitted" || return 1
  git -C "$T/repo" checkout -q README
  # the sandbox is chosen, then does not start it: the same two answers
  export CEL_SANDBOX_FAKE_FAIL=create
  rc=0; _off --provider fake --heavy --no-slot -- sh -c 'echo ran >"$1"' _ "$T/ran" >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 125 || { cat "$T/err"; return 1; }
  [ ! -e "$T/ran" ] || { echo "a --heavy command the sandbox did not start ran here"; return 1; }
  assert_contains "$(tail -1 "$T/err")" "cel box offload: NOT RUN - --heavy asks for the sandbox, and it could not run it:" || { cat "$T/err"; return 1; }
  rc=0; _off --provider fake --heavy --allow-local --no-slot -- sh -c 'echo ran >"$1"; exit 4' _ "$T/ran" >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 4 || { cat "$T/err"; return 1; }
  [ -s "$T/ran" ] || { echo "--allow-local did not run it here"; return 1; }
  assert_eq "$(grep -c '^cel box offload: FALLBACK - this runs on this box, not in the sandbox: it could not run it: ' "$T/err")" 1 || { cat "$T/err"; return 1; }
  assert_contains "$(tail -1 "$T/err")" "cel box offload: FALLBACK - exit 4 after" || { cat "$T/err"; return 1; }
  jq -e 'select(.run != null and .run.where == "here" and .run.exit == 4) | .run.why | contains("wanted the sandbox")' \
    "$SB/spend.jsonl" >/dev/null || { echo "the fallback was not booked with its reason:"; cat "$SB/spend.jsonl"; return 1; }
  # a plain command the box's pressure sent away falls back the same way
  _meminfo 3; rm -f "$T/ran"
  rc=0; _off --provider fake --no-slot -- sh -c 'echo ran >"$1"' _ "$T/ran" >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  [ -s "$T/ran" ] || return 1
  assert_eq "$(grep -c '^cel box offload: FALLBACK - ' "$T/err")" 2 || { cat "$T/err"; return 1; }
  unset CEL_SANDBOX_FAKE_FAIL CEL_MEMINFO
  # a run that goes where it was sent says no such thing
  rc=0; _off --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  ! grep -q 'FALLBACK\|NOT RUN' "$T/err" || { cat "$T/err"; return 1; }
  rc=0; _off --provider fake --no-slot -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || return 1
  ! grep -q 'FALLBACK\|NOT RUN' "$T/err" || { cat "$T/err"; return 1; }
  # --image asked of a repo whose warm sandbox was made from another: said,
  # with the way to boot the one asked for
  id="$(jq -r 'select(.purpose == "offload" and .state == "stopped") | .id' "$SB"/receipts/*.json)"
  rc=0; _off --provider fake --heavy --image two -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  assert_contains "$(cat "$T/err")" "cel box offload: --image two is not booted: the repo's sandbox $id (made from its provider's default image)" || return 1
  assert_contains "$(cat "$T/err")" "cel sandbox destroy $id --discard" || return 1
  rm -rf "$T"
}

# tests/run.sh --offload (or CEL_TEST_OFFLOAD=1) hands the run to `cel box
# offload`: a full run as heavy, a filtered one for it to judge, never a
# second offload inside, and never through the build slot (the suite's own
# cargo takes it).
test_offload_tests_run_sh_hands_a_full_run_to_cel_box_offload() {
  local T; T="$(mktemp -d)"
  mkdir -p "$T/root/bin" "$T/root/tests"
  cp "$CEL_ROOT/tests/run.sh" "$T/root/tests/run.sh"
  mkdir -p "$T/root/lib" && cp "$CEL_ROOT/lib/rustenv.sh" "$T/root/lib/"
  cat >"$T/root/bin/cel" <<'SH'
#!/bin/bash
printf '%s|%s\n' "$*" "${CEL_TEST_OFFLOAD:-unset}" >>"$OFFLOAD_SEEN"
SH
  chmod +x "$T/root/bin/cel"
  export OFFLOAD_SEEN="$T/seen"
  /bin/bash "$T/root/tests/run.sh" --offload || return 1
  CEL_TEST_OFFLOAD=1 /bin/bash "$T/root/tests/run.sh" gc.test.sh || return 1
  assert_eq "$(sed -n 1p "$T/seen")" "box offload --no-slot --heavy --repo $T/root -- bash tests/run.sh|unset" || return 1
  assert_eq "$(sed -n 2p "$T/seen")" "box offload --no-slot --repo $T/root -- bash tests/run.sh gc.test.sh|unset" || return 1
  # --list runs nothing: it stays here, whichever way round
  /bin/bash "$T/root/tests/run.sh" --offload --list >/dev/null || return 1
  CEL_TEST_OFFLOAD=1 /bin/bash "$T/root/tests/run.sh" --list --offload >/dev/null || return 1
  assert_eq "$(wc -l <"$T/seen" | tr -d ' ')" 2 || { cat "$T/seen"; return 1; }
  rm -rf "$T"
}

# THE OWNER STOPS THE SANDBOX DURING A RUN: the run's end does not stop it again. The provider's stop is judged as his, so the
# next run is refused and does not resume it.
test_a_run_does_not_stop_a_sandbox_its_owner_stopped_during_it() {
  _off_setup || return 1
  local rc=0 id m resumed
  _off_in "$T/repo" --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  id="$(jq -r 'select(.purpose == "offload") | .id' "$SB"/receipts/*.json)"
  m="$T/fake/fake-$id/meta.json"
  # the second run's command is the owner's stop at the provider, under way while the run is
  _off_in "$T/repo" --provider fake --heavy -- sh -c "jq '.state = \"stopped\"' '$m' > '$m.t' && mv '$m.t' '$m'" >/dev/null 2>&1 || true
  assert_eq "$(jq -r '.life.stopped_by' "$SB/receipts/$id.json")" owner || return 1
  assert_eq "$(_calls stop)" 1 || { echo "the run stopped the owner's sandbox again: stops $(_calls stop)"; return 1; }
  resumed="$(_calls resume)"
  rc=0; _off_in "$T/repo" --provider fake --heavy -- true >"$T/out" 2>&1 || rc=$?
  assert_eq "$rc" 125 || { echo "the owner's stopped sandbox was used (exit $rc)"; cat "$T/out"; return 1; }
  assert_eq "$(_calls resume)" "$resumed" || { echo "the owner's stopped sandbox was resumed"; return 1; }
  assert_contains "$(cat "$T/out")" "stopped by the owner" || return 1
  rm -rf "$T"
}

# A STOP IN FLIGHT IS WAITED FOR BY THE PREFLIGHT: a run's end stops its sandbox, which takes a while. `offload check` from another
# worktree of the repo waits for that stop and then answers for the stopped sandbox (usable), not for a sandbox neither used nor resumed.
test_the_offload_check_waits_for_a_stop_another_run_has_in_flight() {
  _off_setup || return 1
  git -C "$T/repo" worktree add -q --detach "$T/wt-b" || return 1
  local rc=0 i out
  _off_in "$T/repo" --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  ( export CEL_SANDBOX_FAKE_STOP_SECS=3; _off_in "$T/repo" --provider fake --heavy -- true >/dev/null 2>"$T/err2" ) &
  local bg=$!
  for i in $(seq 1 150); do [ "$(_calls stop)" -ge 2 ] && break; sleep 0.1; done
  assert_eq "$(_calls stop)" 2 || { echo "the run's stop did not start"; wait "$bg"; return 1; }
  out="$(cd "$T/wt-b" && "$CEL_ROOT/bin/cel" sandbox offload check --provider fake --repo "$T/wt-b")"
  wait "$bg" || { echo "the run failed"; cat "$T/err2"; return 1; }
  assert_eq "$(jq -r .ok <<<"$out")" true || { echo "the check answered during the stop: $out"; return 1; }
  assert_eq "$(jq -r .state <<<"$out")" stopped || return 1
  rm -rf "$T"
}

# b298: one sandbox per repository, one checkout per worktree, a queued run's wait outside its timeout.
# A run from worktree $1; the arguments after it are cel box offload's.
_off_in() { local d="$1"; shift; (cd "$d" && "$CEL_ROOT/bin/cel" box offload "$@"); }
# How many times the fake provider was asked for call $1 (create, resume, stop).
_calls() { local n; n="$(grep -c "^$1 " "$T/fake/calls.log" 2>/dev/null)"; echo "${n:-0}"; }
# Waits until a run has started in the fake sandbox.
_run_started() { local i; for i in $(seq 1 150); do compgen -G "$T/fake/fake-*/root/cel/runs/*/started" >/dev/null && return 0; sleep 0.1; done; return 1; }

# ONE SANDBOX PER REPOSITORY: two worktrees of one repo use one sandbox, one run after the other, stopped in between.
test_worktrees_of_one_repo_use_one_sandbox_stopped_in_between() {
  _off_setup || return 1
  git -C "$T/repo" worktree add -q --detach "$T/wt-b" || return 1
  local rc=0 id
  _off_in "$T/repo" --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  id="$(jq -r 'select(.purpose == "offload") | .id' "$SB"/receipts/*.json)"
  assert_eq "$(jq -r '.state + " " + .life.stopped_by' "$SB/receipts/$id.json")" "stopped host" || return 1
  assert_eq "$(jq -r .state "$T/fake/fake-$id/meta.json")" stopped || return 1
  rc=0; _off_in "$T/wt-b" --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  assert_eq "$(_calls create)" 1 || { echo "sandboxes made: $(_calls create)"; return 1; }
  assert_eq "$(_calls resume)" 1 || { echo "resumes: $(_calls resume)"; return 1; }
  assert_eq "$(jq -s '[.[] | select(.purpose == "offload")] | length' "$SB"/receipts/*.json)" 1 || return 1
  assert_contains "$(cat "$T/err")" "resuming the repo's sandbox $id" || return 1
  rm -rf "$T"
}

# NO WORKTREE SEES ANOTHER'S FILES: one sandbox, but each worktree has a checkout folder of its own, so an ignored build output
# one left is not in another's; the one left is kept for its own next run.
test_a_worktree_never_sees_an_ignored_file_another_left() {
  _off_setup || return 1
  # The ignore rule is committed: the sandbox's checkout is a clone, which reads no host exclude file.
  printf 'build/\n' >"$T/repo/.gitignore" && git -C "$T/repo" add .gitignore \
    && git -C "$T/repo" -c user.email=t@t -c user.name=t commit -qm ignore || return 1
  git -C "$T/repo" worktree add -q --detach "$T/wt-b" || return 1
  local rc=0 out
  _off_in "$T/repo" --provider fake --heavy -- sh -c 'mkdir -p build && echo a-left >build/out.bin' >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  rc=0; out="$(_off_in "$T/wt-b" --provider fake --heavy -- sh -c 'if [ -e build/out.bin ]; then echo LEAKED; else echo clean; fi' 2>"$T/err")" || rc=$?
  assert_eq "$rc $out" "0 clean" || { cat "$T/err"; return 1; }
  rc=0; out="$(_off_in "$T/repo" --provider fake --heavy -- cat build/out.bin 2>"$T/err")" || rc=$?
  assert_eq "$rc $out" "0 a-left" || { cat "$T/err"; return 1; }
  assert_eq "$(_calls create)" 1 || return 1
  rm -rf "$T"
}

# ONE RUN AT A TIME: a run that finds another under way waits for it, untimed - its --timeout starts when its own command does -
# and neither run's end stops the sandbox under the other.
test_a_run_waits_for_another_untimed_and_neither_stop_cuts_the_other_off() {
  _off_setup || return 1
  git -C "$T/repo" worktree add -q --detach "$T/wt-b" || return 1
  (_off_in "$T/repo" --provider fake --heavy --timeout 60 -- sh -c 'sleep 3; echo a-done' >"$T/out.a" 2>"$T/err.a"; echo $? >"$T/rc.a") &
  _run_started || { echo "run A never started"; wait; return 1; }
  (_off_in "$T/wt-b" --provider fake --heavy --timeout 4 -- sh -c 'sleep 3; echo b-done' >"$T/out.b" 2>"$T/err.b"; echo $? >"$T/rc.b") &
  wait
  assert_eq "$(cat "$T/rc.a") $(cat "$T/rc.b")" "0 0" || { cat "$T/err.a" "$T/err.b"; return 1; }
  assert_eq "$(cat "$T/out.a") $(cat "$T/out.b")" "a-done b-done" || return 1
  assert_eq "$(grep -c 'waiting for another run of this repo' "$T/err.b")" 1 || { cat "$T/err.b"; return 1; }
  assert_contains "$(cat "$T/err.b")" "cel box offload: waited " || { cat "$T/err.b"; return 1; }
  assert_eq "$(_calls create)" 1 || { echo "sandboxes made: $(_calls create)"; return 1; }
  assert_eq "$(_calls stop)" 1 || { echo "stops: $(_calls stop)"; return 1; }
  assert_eq "$(jq -s '[.[] | select(.run.wait_secs >= 1)] | length' "$SB/spend.jsonl")" 1 || return 1
  jq -s -e '[.[] | select(.run.wait_secs >= 1) | .run.took] | .[0] | . >= 3 and . <= 4' "$SB/spend.jsonl" >/dev/null \
    || { echo "the waiter's run took other than its 3s command:"; cat "$SB/spend.jsonl"; return 1; }
  rm -rf "$T"
}

# A RUN THAT NEVER GETS ITS TURN NEVER STARTS: it gives up its wait at its --timeout, and the command runs here instead, said so.
test_a_waiter_that_gives_up_never_starts_in_the_sandbox() {
  _off_setup || return 1
  git -C "$T/repo" worktree add -q --detach "$T/wt-b" || return 1
  (_off_in "$T/repo" --provider fake --heavy --timeout 60 -- sh -c 'sleep 4; echo a-done' >"$T/out.a" 2>"$T/err.a"; echo $? >"$T/rc.a") &
  _run_started || { echo "run A never started"; wait; return 1; }
  local rc=0 out
  out="$(_off_in "$T/wt-b" --provider fake --heavy --allow-local --timeout 1 -- sh -c 'touch ran-b; echo b-here' 2>"$T/err.b")" || rc=$?
  assert_eq "$rc $out" "0 b-here" || { cat "$T/err.b"; wait; return 1; }
  assert_contains "$(cat "$T/err.b")" "FALLBACK - this runs on this box, not in the sandbox: it could not run it: the sandbox could not start it: gave up after 1s waiting for another run of this repo" \
    || { cat "$T/err.b"; wait; return 1; }
  wait
  assert_eq "$(cat "$T/rc.a")" 0 || return 1
  assert_eq "$(find "$T/fake" -name ran-b | wc -l | tr -d ' ')" 0 || { echo "the waiter started in the sandbox after all"; return 1; }
  rm -rf "$T"
}

# THE LAST LINE SAYS WHAT THE RUN COST AND WHAT THE REPO'S SANDBOXES COST TODAY; the run's ledger row says its paid time.
test_the_last_line_says_what_the_run_cost_and_the_repo_today() {
  _off_setup || return 1
  local rc=0 id last
  _off --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  id="$(jq -r 'select(.purpose == "offload") | .id' "$SB"/receipts/*.json)"
  jq '.usd_per_sec = 0.0001' "$T/fake/fake-$id/meta.json" >"$T/m" && mv "$T/m" "$T/fake/fake-$id/meta.json"
  _spend_during_run 0.25 &
  rc=0; _off --provider fake --heavy -- sh -c 'sleep 2' >/dev/null 2>"$T/err" || rc=$?
  wait
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  last="$(tail -1 "$T/err")"
  case "$last" in
    "cel box offload: exit 0 after "[0-9]*"s in sandbox $id (fake), USD 0.2500; this repo today: USD 0.25") ;;
    *) echo "the last line is: $last"; return 1 ;;
  esac
  assert_eq "$(jq -s --arg id "$id" '[.[] | select(.sandbox == $id and .run != null) | .run | (.make_secs != null and .ship_secs != null and .wait_secs != null)] | all' "$SB/spend.jsonl")" true \
    || { cat "$SB/spend.jsonl"; return 1; }
  rm -rf "$T"
}

# THE SPEND IS SAID IN TIME: the day's offload line and each month mark go once, to root and to the agent who spent (with who spent
# how much on what), and a jump over both marks is one message, for the higher. A bad line is said, not read as no line.
test_the_spend_is_said_once_to_root_and_to_the_agent_who_spent_it() {
  _off_setup || return 1
  mkdir -p "$XDG_DATA_HOME/cel"
  printf 'sandbox:\n  offload_daily_usd: 1\n  monthly_ceiling_usd: 10\n' >"$XDG_DATA_HOME/cel/config.yaml"
  local rc=0 id
  _root_says() { cat "$T"/inbox/*.jsonl 2>/dev/null | jq -r 'select(.to == "root") | .message' | grep -c -- "$1"; }
  _agent_says() { jq -r 'select(.to == "agent-x") | .message' "$T/inbox/ws1.jsonl" 2>/dev/null | grep -c -- "$1"; }
  CEL_INBOX_ME=agent-x CEL_INBOX_WS=ws1 _off --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  id="$(jq -r 'select(.purpose == "offload") | .id' "$SB"/receipts/*.json)"
  # USD 2 spent by this run: past the USD 1 line
  _spend_during_run 2 &
  rc=0; CEL_INBOX_ME=agent-x CEL_INBOX_WS=ws1 _off --provider fake --heavy -- sh -c 'sleep 2' >/dev/null 2>"$T/err" || rc=$?
  wait
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  assert_eq "$(_root_says 'passed the USD 1.00 daily line')" 1 || { echo "root was not told the day's line once"; return 1; }
  assert_eq "$(_agent_says 'passed the USD 1.00 daily line')" 1 || { echo "the agent was not told the day's line once"; return 1; }
  assert_eq "$(_root_says 'agent-x USD 2.00 (offload USD 2.00; programs: sh x1, true x1; 1 sandboxes made)')" 1 \
    || { echo "root's line does not name who spent what:"; cat "$T"/inbox/*.jsonl; return 1; }
  # more the same day: not said again
  jq '.cost_usd = 2.5' "$T/fake/fake-$id/meta.json" >"$T/m" && mv "$T/m" "$T/fake/fake-$id/meta.json"
  rc=0; CEL_INBOX_ME=agent-x CEL_INBOX_WS=ws1 _off --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || return 1
  assert_eq "$(_root_says 'passed the USD 1.00 daily line')" 1 || { echo "the day's line was said twice"; return 1; }
  # USD 6 of the USD 10 ceiling: half, to root and the top spender
  jq '.cost_usd = 6' "$T/fake/fake-$id/meta.json" >"$T/m" && mv "$T/m" "$T/fake/fake-$id/meta.json"
  rc=0; CEL_INBOX_ME=agent-x CEL_INBOX_WS=ws1 _off --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || return 1
  assert_eq "$(_root_says 'reached half of the USD 10 ceiling')" 1 || { echo "root was not told half once"; cat "$T"/inbox/*.jsonl; return 1; }
  assert_eq "$(_agent_says 'reached half of the USD 10 ceiling')" 1 || { echo "the top spender was not told half once"; return 1; }
  # USD 9: past three quarters - one message, for three quarters, and half not said again
  jq '.cost_usd = 9' "$T/fake/fake-$id/meta.json" >"$T/m" && mv "$T/m" "$T/fake/fake-$id/meta.json"
  rc=0; CEL_INBOX_ME=agent-x CEL_INBOX_WS=ws1 _off --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || return 1
  assert_eq "$(_root_says 'reached three quarters of the USD 10 ceiling')" 1 || { echo "root was not told three quarters once"; return 1; }
  assert_eq "$(_root_says 'reached half of the USD 10 ceiling')" 1 || { echo "half was said again"; return 1; }
  assert_eq "$(_agent_says 'reached three quarters of the USD 10 ceiling')" 1 || return 1
  # a bad line is said, the run still ends with its line
  printf 'sandbox:\n  offload_daily_usd: lots\n  monthly_ceiling_usd: 10\n' >"$XDG_DATA_HOME/cel/config.yaml"
  jq '.cost_usd = 10' "$T/fake/fake-$id/meta.json" >"$T/m" && mv "$T/m" "$T/fake/fake-$id/meta.json"
  rc=0; _off --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || return 1
  assert_contains "$(cat "$T/err")" "sandbox.offload_daily_usd in" || { cat "$T/err"; return 1; }
  assert_contains "$(cat "$T/err")" "is not a number of dollars" || return 1
  case "$(tail -1 "$T/err")" in "cel box offload: exit 0 after "*) ;; *) echo "the last line is not the run's:"; tail -1 "$T/err"; return 1 ;; esac
  rm -rf "$T"
}

# A REPO'S SANDBOX LIVES A DAY PAST ITS LAST USE, AND ITS STOPPED FORM IS DESTROYED BY THE REAPER ONCE PAST THAT.
test_a_stopped_offload_sandbox_lives_a_day_then_the_reaper_destroys_it() {
  _off_setup || return 1
  local rc=0 id left
  _off --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  id="$(jq -r 'select(.purpose == "offload") | .id' "$SB"/receipts/*.json)"
  left=$(( $(jq -r .expires_at "$SB/receipts/$id.json") - $(date +%s) ))
  [ "$left" -ge 86000 ] && [ "$left" -le 87300 ] || { echo "its life ends $left s from its last use, not a day"; return 1; }
  jq '.expires_at = 1' "$SB/receipts/$id.json" >"$T/r" && mv "$T/r" "$SB/receipts/$id.json"
  rc=0; "$CEL_ROOT/bin/cel" sandbox reap --once >"$T/reap" 2>&1 || rc=$?
  assert_eq "$(jq -r .state "$SB/receipts/$id.json")" destroyed || { cat "$T/reap"; return 1; }
  [ ! -e "$T/fake/fake-$id" ] || { echo "the sandbox is still at the provider"; return 1; }
  rm -rf "$T"
}

# THE LEAST RECENTLY USED CHECKOUTS GO BEFORE A RUN: with five worktrees run in turn, the sandbox keeps at most three
# checkouts, the newest one among them, and the oldest is gone.
test_the_least_recently_used_checkouts_go_before_a_run() {
  _off_setup || return 1
  local n rc
  for n in 1 2 3 4 5; do git -C "$T/repo" worktree add -q --detach "$T/wt-$n" || return 1; done
  for n in 1 2 3 4 5; do
    rc=0; _off_in "$T/wt-$n" --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
    assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  done
  local id root h1 h5
  id="$(jq -r 'select(.purpose == "offload") | .id' "$SB"/receipts/*.json)"
  root="$T/fake/fake-$id/root/cel"
  _ckout() { printf '%s' "$(cd "$1" && pwd -P)" | sha256sum | cut -c1-12; }
  h1="$(_ckout "$T/wt-1")"; h5="$(_ckout "$T/wt-5")"
  [ -d "$root/work-$h5" ] || { echo "the newest checkout is not in the sandbox"; return 1; }
  [ ! -d "$root/work-$h1" ] || { echo "the least recently used checkout was kept"; return 1; }
  local kept; kept="$(ls -d "$root"/work-* | wc -l | tr -d ' ')"
  [ "$kept" -le 3 ] || { echo "$kept checkouts are kept"; return 1; }
  rm -rf "$T"
}

# A run from the repo as agent $1 in workspace $2; the arguments after them are cel box offload's.
_off_as() { (cd "$T/repo" && CEL_INBOX_ME="$1" CEL_INBOX_WS="$2" "$CEL_ROOT/bin/cel" box offload "${@:3}"); }
# How many mails to $1 say $2, in any workspace's mailbox.
_told() { cat "$T"/inbox/*.jsonl 2>/dev/null | jq -r --arg to "$1" 'select(.to == $to) | .message' | grep -c -- "$2"; }
# Adds USD $1 to the fake sandbox's cost once a run in it has started, so the cost rises while that run is under way.
_spend_during_run() {
  local i m cost
  for i in $(seq 1 150); do compgen -G "$T/fake/fake-*/root/cel/runs/*/started" >/dev/null && break; sleep 0.1; done
  m="$(compgen -G "$T/fake/fake-*/meta.json")"
  cost="$(jq -r .cost_usd "$m")"
  jq --argjson c "$(awk -v a="$cost" -v b="$1" 'BEGIN { printf "%.2f", a + b }')" '.cost_usd = $c' "$m" >"$m.tmp" && mv "$m.tmp" "$m"
}

# A RUN IS CHARGED TO ITS RUNNER, NOT TO THE AGENT WHO MADE THE SANDBOX: two agents' runs in one repo's sandbox each cost their own
# amount; the day's line, once the two together pass the line, names each with that amount, and each is told once. The maker ran nothing that cost.
test_a_run_is_charged_to_its_runner_and_each_runner_is_told() {
  _off_setup || return 1
  mkdir -p "$XDG_DATA_HOME/cel"
  printf 'sandbox:\n  offload_daily_usd: 1\n  monthly_ceiling_usd: 100\n' >"$XDG_DATA_HOME/cel/config.yaml"
  local rc=0
  _off_as ann ws-a --provider fake --heavy -- true >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  _spend_during_run 0.6 &
  rc=0; _off_as bob ws-b --provider fake --heavy -- sh -c 'sleep 3' >/dev/null 2>"$T/err" || rc=$?
  wait
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  _spend_during_run 0.6 &
  rc=0; _off_as carol ws-c --provider fake --heavy -- sh -c 'sleep 3' >/dev/null 2>"$T/err" || rc=$?
  wait
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  assert_eq "$(jq -s -c '[.[] | select(.kind == "compute" and .usd > 0) | [.owner, (.usd * 100 | round)]]' "$SB/spend.jsonl")" '[["bob",60],["carol",60]]' \
    || { echo "the charges are not the runners':"; cat "$SB/spend.jsonl"; return 1; }
  assert_eq "$(_told root 'bob USD 0.60')" 1 || { echo "root was not told bob's amount once:"; cat "$T"/inbox/*.jsonl; return 1; }
  assert_eq "$(_told root 'carol USD 0.60')" 1 || { echo "root was not told carol's amount once"; return 1; }
  assert_eq "$(_told bob 'passed the USD 1.00 daily line')" 1 || { echo "bob was not told the line once"; cat "$T"/inbox/*.jsonl; return 1; }
  assert_eq "$(_told bob 'bob USD 0.60')" 1 || { echo "bob's mail does not name his own amount"; return 1; }
  assert_eq "$(_told carol 'passed the USD 1.00 daily line')" 1 || { echo "carol was not told the line once"; return 1; }
  assert_eq "$(_told carol 'carol USD 0.60')" 1 || { echo "carol's mail does not name her own amount"; return 1; }
  assert_eq "$(_told ann 'daily line')" 0 || { echo "ann, who ran nothing that cost, was told"; return 1; }
  rm -rf "$T"
}

# A PROCESS A RUN LEAVES BEHIND DOES NOT HOLD THE NEXT RUN: the command does not inherit the sandbox's run lock, so a run that
# finds it free starts at once, and does not wait out the process and give up at its own timeout.
test_a_process_a_run_leaves_behind_does_not_hold_the_next_run() {
  _off_setup || return 1
  git -C "$T/repo" worktree add -q --detach "$T/wt-b" || return 1
  local rc=0 out
  _off_in "$T/repo" --provider fake --heavy --timeout 60 -- sh -c 'sleep 15 & echo a-done' >/dev/null 2>"$T/err.a" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err.a"; return 1; }
  out="$(_off_in "$T/wt-b" --provider fake --heavy --timeout 5 -- sh -c 'echo b-done' 2>"$T/err.b")" || rc=$?
  assert_eq "$rc $out" "0 b-done" || { cat "$T/err.b"; return 1; }
  assert_eq "$(_calls create)" 1 || return 1
  rm -rf "$T"
}

# A COMMAND THAT EXITS 124 BY ITSELF IS NOT SAID TO HAVE RUN PAST ITS TIMEOUT; one that does run past it is.
test_a_command_that_exits_124_itself_is_not_said_to_have_run_past_its_timeout() {
  _off_setup || return 1
  local rc=0
  _off_in "$T/repo" --provider fake --heavy --timeout 60 -- sh -c 'exit 124' >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 124 || { cat "$T/err"; return 1; }
  assert_eq "$(grep -c 'ran past its' "$T/err")" 0 || { echo "said to have run past its timeout:"; cat "$T/err"; return 1; }
  rc=0
  _off_in "$T/repo" --provider fake --heavy --timeout 2 -- sleep 10 >/dev/null 2>"$T/err" || rc=$?
  assert_eq "$rc" 124 || { cat "$T/err"; return 1; }
  assert_contains "$(cat "$T/err")" "ran past its 2s timeout" || { cat "$T/err"; return 1; }
  rm -rf "$T"
}
