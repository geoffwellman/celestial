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
  assert_eq "$(jq -r .state "$SB/receipts/$id.json")" running || return 1
  # then its provider stops it on its own (the owner's stop): it stays
  # stopped, and work stays here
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
  jq -e --arg r "$(cd "$T/repo" && pwd -P)" '.life.host_repo == $r and .state == "running" and .idle_secs > 0' \
    "$SB/receipts/$id.json" >/dev/null || { echo "the sandbox is not the repo's, running with an idle stop"; return 1; }
  jq -e --arg id "$id" --arg c "$head" 'select(.sandbox == $id and .run != null)
      | .run.where == "sandbox" and .run.exit == 3 and .run.commit == $c and .run.what == "sh"
        and (.run.why | contains("--heavy"))' "$SB/spend.jsonl" >/dev/null \
    || { echo "no ledger row for the run:"; cat "$SB/spend.jsonl"; return 1; }
  # a new commit reaches the warm sandbox, which is used again
  printf 'two\n' >"$T/repo/README" && git -C "$T/repo" -c user.email=t@t -c user.name=t commit -qam two
  mkdir -p "$T/repo/sub"
  rc=0; out="$(_off --provider fake --heavy --artifact out/a.txt -- sh -c 'cat README; mkdir -p out; echo art >out/a.txt' 2>"$T/err")" || rc=$?
  assert_eq "$rc" 0 || { cat "$T/err"; return 1; }
  assert_eq "$out" two || return 1
  assert_eq "$(cat "$T/repo/out/a.txt")" art || return 1
  assert_eq "$(grep -c '^create ' "$T/fake/calls.log")" 1 || { echo "the warm sandbox was not used again"; return 1; }
  assert_contains "$(cat "$T/err")" "warm sandbox $id" || return 1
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
  id="$(jq -r 'select(.purpose == "offload" and .state == "running") | .id' "$SB"/receipts/*.json)"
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
