# shellcheck shell=bash
# SANDBOXES, FROM OUTSIDE (docs/sandboxes.md): `bin/cel sandbox …` reaches the
# Rust runtime of this checkout (tests/lib/rt-fixture.sh) and runs against the
# `fake` provider, whose sandboxes are folders under CEL_SANDBOX_FAKE_DIR.
# Docker is kept out of reach (DOCKER_HOST names no socket), so the reaper
# only ever sees the fake provider here; tests/sandbox-docker.test.sh covers
# local-docker.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
source "$CEL_ROOT/tests/lib/ports.sh"

_sbx() { # -> T, SB (state folder); a fresh fake provider and runtime
  rt_fixture_install || return 1
  T="$(mktemp -d)"
  SB="$XDG_DATA_HOME/cel/sandbox"
  export CEL_SANDBOX_FAKE_DIR="$T/fake" DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox"
  unset CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW
}
# A test that writes $T/registry.yaml (the proxy tests) has its registry passed to every cel it runs: root's mail waits in its first workspace.
_cel() { if [ -f "${T:-/nonexistent}/registry.yaml" ]; then CEL_REGISTRY="$T/registry.yaml" "$CEL_ROOT/bin/cel" "$@"; else "$CEL_ROOT/bin/cel" "$@"; fi; }
_new() { # [create flags...] -> the new sandbox's id on stdout
  _cel sandbox create --provider fake --owner alice --workspace demo "$@" | jq -r .id
}
_field() { _cel sandbox status "$1" | jq -r ".$2"; }
_repo() { # <dir> - a repository with one commit on main, and no background maintenance
  # (see test_sandbox_collect_fixture_repo_runs_no_background_maintenance: git 2.4x+ detaches a repack after every fetch
  # and commit, and it deletes packs under the `git clone <path>` the collect test makes of this repository)
  git init -q -b main "$1" && git -C "$1" config maintenance.auto false && git -C "$1" config gc.auto 0 \
    && printf 'one\n' >"$1/README" && git -C "$1" add README \
    && git -C "$1" commit -qm one
}

test_sandbox_create_exec_put_get_and_destroy() {
  _sbx || return 1
  local id out
  id="$(_new)"
  [ -n "$id" ] && [ "$id" != null ] || { echo "create gave no id"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  assert_eq "$(_field "$id" provider_state)" running || return 1
  printf 'payload\n' >"$T/in.txt"
  _cel sandbox put "$id" "$T/in.txt" /cel/data/in.txt >/dev/null || return 1
  out="$(_cel sandbox exec "$id" --workdir /cel/data -- cat in.txt)" || { echo "exec failed: $out"; return 1; }
  assert_eq "$(jq -r .stdout <<<"$out")" "payload" || return 1
  assert_eq "$(jq -r .exit <<<"$out")" 0 || return 1
  _cel sandbox exec "$id" --workdir /cel/data -- sh -c 'echo made >out.txt' >/dev/null || return 1
  _cel sandbox get "$id" /cel/data/out.txt "$T/out.txt" >/dev/null || return 1
  assert_eq "$(cat "$T/out.txt")" made || return 1
  # A failing command is exit 1 with its own exit code in the JSON.
  local rc=0; out="$(_cel sandbox exec "$id" -- sh -c 'exit 3')" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_eq "$(jq -r .exit <<<"$out")" 3 || return 1
  assert_eq "$(_cel sandbox list --owner alice | jq length)" 1 || return 1
  _cel sandbox destroy "$id" >/dev/null || { echo "destroy failed"; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || return 1
  [ ! -d "$T/fake/fake-$id" ] || { echo "the fake sandbox is still there"; return 1; }
  grep -q "^destroy fake-$id" "$T/fake/calls.log" || { echo "destroy never reached the provider"; return 1; }
  assert_eq "$(_cel sandbox list --owner alice | jq length)" 0 || return 1
  rm -rf "$T"
}

test_sandbox_receipt_is_recorded_before_the_provider_is_called() {
  _sbx || return 1
  local id rc=0 f
  id="$(_new)"
  grep -qx "create $id receipt=present" "$T/fake/calls.log" \
    || { echo "the provider was called before the receipt existed:"; cat "$T/fake/calls.log"; return 1; }
  jq -e '.schema == 1 and .owner == "alice" and .workspace == "demo" and .provider == "fake"' \
    "$SB/receipts/$id.json" >/dev/null || { echo "receipt fields wrong"; return 1; }
  [ -f "$SB/receipts/$id.lock" ] || { echo "no per-receipt lock"; return 1; }
  # A provider that refuses leaves the receipt, handed to the reaper with its reason.
  CEL_SANDBOX_FAKE_FAIL=create _cel sandbox create --provider fake --owner alice >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1 || return 1
  f="$(grep -l 'injected' "$SB"/receipts/*.json | head -1)"
  [ -n "$f" ] || { echo "no receipt kept with the failure reason"; return 1; }
  jq -e '.state == "destroyed"' "$f" >/dev/null || { echo "the failed create's receipt was not reaped"; return 1; }
  rm -rf "$T"
}

test_sandbox_dispatch_runs_a_job_returns_files_mails_the_result_and_destroys() {
  _sbx || return 1
  _repo "$T/repo" || return 1
  local out id
  out="$(_cel sandbox dispatch --provider fake --repo "$T/repo" --to widget-orch --workspace demo \
    --cmd 'cat README >seen.txt && echo all good' --result seen.txt)" || { echo "dispatch failed: $out"; return 1; }
  id="$(jq -r .id <<<"$out")"
  assert_eq "$(jq -r .exit <<<"$out")" 0 || return 1
  assert_eq "$(jq -r .sent <<<"$out")" true || return 1
  assert_eq "$(jq -r .commit <<<"$out")" "$(git -C "$T/repo" rev-parse HEAD)" || return 1
  assert_eq "$(cat "$SB/results/$id/seen.txt")" one || return 1
  grep -rqF "sandbox job $id passed" "$T/inbox" || { echo "no result mail"; return 1; }
  grep -rqF "all good" "$T/inbox" || { echo "the mail lacks the job's last line"; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || return 1
  # A failing job is reported as failed, and still destroyed.
  local rc=0
  out="$(_cel sandbox dispatch --provider fake --repo "$T/repo" --to widget-orch --workspace demo --cmd 'exit 4')" || rc=$?
  assert_eq "$rc" 1 || return 1
  id="$(jq -r .id <<<"$out")"
  grep -rqF "sandbox job $id failed: exit 4" "$T/inbox" || { echo "no failure mail"; return 1; }
  assert_eq "$(_field "$id" state)" destroyed || return 1
  rm -rf "$T"
}

# Mail to a non-root recipient needs a workspace to wait in: a dispatch with none is refused BEFORE the job runs, so
# no sandbox is made and nothing is run.
test_sandbox_dispatch_to_a_recipient_without_a_workspace_is_refused_before_it_runs() {
  _sbx || return 1
  _repo "$T/repo" || return 1
  local out rc=0
  out="$(cd "$T" && _cel sandbox dispatch --provider fake --repo "$T/repo" --to widget-orch --cmd 'echo ran > ran.txt' 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "dispatch ran: $out"; return 1; }
  assert_contains "$out" "needs a workspace" || return 1
  assert_contains "$out" "nothing was run" || return 1
  rm -rf "$T"
}

# THE CAUSE OF THE COLLECT TEST'S ONE-IN-HUNDREDS "failed to copy file to .../w-linked/.git/objects/pack/pack-<id>.pack:
# No such file or directory" (CI, git 2.56.1): after every fetch, commit and merge git runs `git maintenance run --auto
# --detach`, and since git 2.4x that DETACHES a repack (`repack -d -l --cruft --write-midx`, geometric) even for a
# repository of a handful of objects. It deletes the old packs while the next `git clone <path>` of the fixture repo is
# copying them, and the clone dies on a pack that was there when it listed the folder. (Reproduced with git 2.56.1:
# a repack loop against a clone loop gives this very message, and also "hardlink different from source".) The box's git
# (2.53) also detaches `maintenance run --auto` after a commit or fetch, but runs no repack for a repository this
# small; 2.39 in the sandboxes runs none either. That is why it never showed here.
# cel sandbox collect itself only reads the repository after its fetch (git copes with a pack that moves under a
# read), and nothing of ours clones a repository by path while collect works on it; the fixture's clones do. So the
# fixture repos run no background maintenance: _repo says so, and this test fails if a collect against it starts any.
test_sandbox_collect_fixture_repo_runs_no_background_maintenance() {
  _sbx || return 1
  _repo "$T/repo" || return 1
  local id out rc=0
  id="$(_new)"
  git clone -q "$T/repo" "$T/w" && git -C "$T/w" checkout -qb feature && mkdir -p "$T/w/docs" && printf 'doc\n' >"$T/w/docs/a.md" \
    && git -C "$T/w" add -A && git -C "$T/w" commit -qm feature \
    && git -C "$T/w" bundle create -q "$T/feature.bundle" main..feature || return 1
  _cel sandbox put "$id" "$T/feature.bundle" /cel/out/branch.bundle >/dev/null || return 1
  # what git runs, in the repository collect fetches into, is traced for the three collects
  local n
  for n in 1 2 3; do
    GIT_TRACE="$T/git.trace" _cel sandbox collect "$id" --repo "$T/repo" --branch feature --base main --allow 'docs/**' >/dev/null 2>&1 || rc=$?
  done
  assert_eq "$rc" 0 || return 1
  grep -q 'index-pack' "$T/git.trace" || { echo "the collect fetched nothing: the trace shows no fetch"; return 1; }
  if grep -Eq 'maintenance run|repack|gc --auto' "$T/git.trace"; then
    echo "a fixture repo started background maintenance (it deletes packs under a clone):"
    grep -E 'maintenance run|repack|gc --auto' "$T/git.trace" | head -3
    return 1
  fi
  assert_eq "$(git -C "$T/repo" config --type=bool --get maintenance.auto)" false || return 1
  assert_eq "$(git -C "$T/repo" config --get gc.auto)" 0 || return 1
  rm -rf "$T"
}

test_sandbox_collect_accepts_a_good_bundle_and_refuses_each_failed_check() {
  _sbx || return 1
  _repo "$T/repo" || return 1
  mkdir -p "$T/repo/.github/workflows" && printf 'ci\n' >"$T/repo/.github/workflows/ci.yml"
  git -C "$T/repo" add .github && git -C "$T/repo" commit -qm ci
  local id out rc
  # The sandbox's work: a clone that commits on a branch and bundles it.
  _work() { # <branch> <commands...> - a branch of main in $T/w-<branch>, bundled into the sandbox
    local b="$1"; shift
    rm -rf "$T/w-$b"; git clone -q "$T/repo" "$T/w-$b" && git -C "$T/w-$b" config maintenance.auto false \
      && git -C "$T/w-$b" config gc.auto 0 && git -C "$T/w-$b" checkout -qb "$b" || return 1
    ( cd "$T/w-$b" && eval "$*" && git add -A && git commit -qm "$b" ) || return 1
    git -C "$T/w-$b" bundle create -q "$T/$b.bundle" "main..$b" || return 1
    _cel sandbox put "$id" "$T/$b.bundle" /cel/out/branch.bundle >/dev/null
  }
  _collect() { # <branch> [flags...] -> rc in rc, output in out
    local b="$1"; shift
    rc=0; out="$(_cel sandbox collect "$id" --repo "$T/repo" --branch "$b" --base main "$@" 2>&1)" || rc=$?
  }
  id="$(_new)"
  _work feature 'mkdir -p docs && printf "doc\n" >docs/a.md' || return 1
  _collect feature --allow 'docs/**'
  assert_eq "$rc" 0 || { echo "a good bundle was refused: $out"; return 1; }
  assert_eq "$(jq -r '.files | join(",")' <<<"$out")" "docs/a.md" || return 1
  assert_eq "$(git -C "$T/repo" rev-parse feature)" "$(git -C "$T/w-feature" rev-parse feature)" || return 1
  # --allow is required: there is no allow-everything default
  _collect feature
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "--allow is required" || return 1
  # paths outside the allowed set
  _collect feature --allow 'src/**'
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "paths outside the allowed set" || return 1
  # the wrong branch
  _collect other --allow 'docs/**'
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "does not carry branch other" || return 1
  # over the size limit: refused before it is even fetched from the sandbox
  _collect feature --allow 'docs/**' --max-bytes 10
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "byte limit" || return 1
  # a rename out of .github/ deletes a protected path: both ends are judged
  _work moved 'mkdir -p docs && git mv .github/workflows/ci.yml docs/ci.md' || return 1
  _collect moved --allow 'docs/**'
  assert_eq "$rc" 1 || { echo "a rename out of .github/ was accepted: $out"; return 1; }
  assert_contains "$out" ".github/workflows/ci.yml" || return 1
  # a symlink, even under an allowed path, needs its own opt-in
  _work linked 'mkdir -p docs && ln -s /etc/passwd docs/link' || return 1
  _collect linked --allow 'docs/**'
  assert_eq "$rc" 1 || { echo "a symlink was accepted: $out"; return 1; }
  assert_contains "$out" "symlink" || return 1
  _collect linked --allow 'docs/**' --allow-mode symlink
  assert_eq "$rc" 0 || { echo "an opted-in symlink was refused: $out"; return 1; }
  # .gitattributes needs an --allow naming it exactly
  _work attrs 'printf "* filter=x\n" >.gitattributes' || return 1
  _collect attrs --allow '*'
  assert_eq "$rc" 1 || { echo ".gitattributes passed a wildcard: $out"; return 1; }
  # not a fast-forward of the base: main moved on without it
  _work late 'printf "x\n" >docs-late.md' || return 1
  printf 'two\n' >>"$T/repo/README" && git -C "$T/repo" commit -qam two
  _collect late --allow '*'
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "not a fast-forward" || return 1
  [ -z "$(git -C "$T/repo" for-each-ref refs/cel-sandbox)" ] || { echo "a quarantine ref was left behind"; return 1; }
  rm -rf "$T"
}

test_sandbox_reaper_keeps_and_alerts_on_an_unknown_sandbox() {
  _sbx || return 1
  local out id
  id="$(_new)"
  # Something with a Celestial label that no receipt accounts for.
  mkdir -p "$T/fake/fake-rogue/root"
  printf '{"labels":{"cel.sandbox":"sbx-rogue","cel.owner":"mallory"},"state":"running"}' >"$T/fake/fake-rogue/meta.json"
  out="$(_cel sandbox reap --once)" || { echo "reap failed: $out"; return 1; }
  assert_eq "$(jq -r '.kept_unknown | join(",")' <<<"$out")" fake-rogue || return 1
  [ -d "$T/fake/fake-rogue" ] || { echo "the reaper deleted an unknown sandbox"; return 1; }
  ! grep -q '^destroy fake-rogue' "$T/fake/calls.log" || { echo "the reaper tried to destroy it"; return 1; }
  jq -e 'select(.kind == "unknown_sandbox" and .provider_id == "fake-rogue")' "$SB/alerts.jsonl" >/dev/null \
    || { echo "no alert recorded"; return 1; }
  assert_eq "$(_field "$id" state)" running || return 1
  # A recorded sandbox past its expiry is destroyed by the same pass.
  out="$(CEL_SANDBOX_NOW=$(( $(date +%s) + 999999 )) _cel sandbox reap --once)" || return 1
  assert_eq "$(jq -r '.destroyed | join(",")' <<<"$out")" "$id" || return 1
  [ -d "$T/fake/fake-rogue" ] || { echo "the unknown sandbox went on the second pass"; return 1; }
  rm -rf "$T"
}

test_sandbox_per_sandbox_cap_is_hard() {
  _sbx || return 1
  local id rc=0 out
  id="$(_new --max-usd 1)"
  _cel sandbox exec "$id" -- true >/dev/null || { echo "exec under the cap was refused"; return 1; }
  # USD 1 is booked, and the provider now reports USD 2 spent.
  jq -nc --arg s "$id" '{ts:now|floor, month:(now|strftime("%Y-%m")), sandbox:$s, owner:"alice", provider:"fake", kind:"compute", usd:1, secs:0}' >>"$SB/spend.jsonl"
  jq '.cost_usd = 2' "$T/fake/fake-$id/meta.json" >"$T/m" && mv "$T/m" "$T/fake/fake-$id/meta.json"
  assert_eq "$(_cel sandbox cost "$id" | jq ".spent_usd == 2")" true || return 1
  out="$(_cel sandbox exec "$id" -- true 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "at its cap" || return 1
  out="$(_cel sandbox reap --once)" || return 1
  assert_eq "$(jq -r '.stopped | join(",")' <<<"$out")" "$id" || return 1
  assert_eq "$(_field "$id" state)" stopped || return 1
  rc=0; _cel sandbox resume "$id" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1 || { echo "a sandbox at its cap resumed"; return 1; }
  assert_eq "$(jq -s --arg s "$id" '[.[] | select(.sandbox == $s and .kind == "compute") | .usd] | add == 2' "$SB/spend.jsonl")" true \
    || { echo "the reaper did not book the rest:"; cat "$SB/spend.jsonl"; return 1; }
  rm -rf "$T"
}

# A gateway stand-in: answers every request with usage figures and records
# the Authorization header it was given (and, in <seen>.paths, the path).
_fake_gateway() { # <port file> <seen file>
  python3 - "$1" "$2" <<'PY' &
import http.server, json, os, sys, time
port_file, seen = sys.argv[1], sys.argv[2]
delay = float(os.environ.get("CEL_FAKE_GW_DELAY", "0"))
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length", 0)))
        time.sleep(delay)
        with open(seen, "a") as f:
            f.write(self.headers.get("authorization", "") + "\n")
        with open(seen + ".paths", "a") as f:
            f.write(self.path + "\n")
        body = json.dumps({"ok": True, "usage": {"prompt_tokens": 3, "completion_tokens": 4, "total_tokens": 7}}).encode()
        self.send_response(200); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(port_file, "w").write(str(s.server_address[1]))
s.serve_forever()
PY
}
_wait_file() { local i; for i in $(seq 1 100); do [ -s "$1" ] && return 0; sleep 0.1; done; return 1; }

test_sandbox_proxy_enforces_caps_and_audits_before_forwarding() {
  _sbx || return 1
  local tok id gport pport out code
  _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || { echo "gateway stand-in did not start"; return 1; }
  gport="$(cat "$T/gport")"
  port_reserve pport || return 1
  CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$gport" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  out="$(_cel sandbox create --provider fake --owner alice --models m1 --max-requests 1 --max-tokens 100)" || return 1
  tok="$(jq -r .token <<<"$out")"; id="$(jq -r .id <<<"$out")"
  [ -n "$tok" ] && [ "$tok" != null ] || { echo "no token minted"; return 1; }
  ! grep -qF "$tok" "$SB/receipts/$id.json" || { echo "the token itself is in the receipt"; return 1; }
  local i; for i in $(seq 1 50); do grep -q listening "$T/proxy.log" && break; sleep 0.1; done
  _post() { curl -s -o "$T/body" -w '%{http_code}' -H "Authorization: Bearer $1" \
    -H 'content-type: application/json' -d "{\"model\":\"$2\",\"max_tokens\":10}" "http://127.0.0.1:$pport/v1/chat/completions"; }
  code="$(_post "$tok" m2)"; assert_eq "$code" 403 || return 1   # model not allowed
  code="$(_post nope m1)"; assert_eq "$code" 401 || return 1     # unknown token
  code="$(_post "$tok" m1)"; assert_eq "$code" 200 || return 1
  assert_eq "$(jq -r .ok "$T/body")" true || return 1
  assert_eq "$(cat "$T/seen")" "Bearer gw-secret" || { echo "the gateway did not get the gateway key"; return 1; }
  code="$(_post "$tok" m1)"; assert_eq "$code" 403 || return 1   # over the request cap
  assert_contains "$(cat "$T/body")" "request cap" || return 1
  assert_eq "$(grep -c . "$T/seen")" 1 || { echo "a refused request reached the gateway"; return 1; }
  # Audit: forward written before the call, and a row for each refusal.
  assert_eq "$(jq -r 'select(.sandbox == "'"$id"'") | .decision' "$SB/audit.jsonl" | tr '\n' ' ')" \
    "refused forward refused " || return 1
  for i in $(seq 1 50); do [ "$(_field "$id" usage.tokens)" = 7 ] && break; sleep 0.1; done
  assert_eq "$(_field "$id" usage.tokens)" 7 || return 1
  rm -rf "$T"
}

test_sandbox_caps_raise_a_live_token_and_the_proxy_admits_at_once() {
  _sbx || return 1
  local tok id gport pport out code sha rc=0
  _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || { echo "gateway stand-in did not start"; return 1; }
  gport="$(cat "$T/gport")"
  port_reserve pport || return 1
  CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$gport" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  out="$(_cel sandbox create --provider fake --owner alice --models m1 --max-requests 5 --max-tokens 15)" || return 1
  tok="$(jq -r .token <<<"$out")"; id="$(jq -r .id <<<"$out")"
  sha="$(_field "$id" token_sha256)"
  local i; for i in $(seq 1 50); do grep -q listening "$T/proxy.log" && break; sleep 0.1; done
  _post() { curl -s -o "$T/body" -w '%{http_code}' -H "Authorization: Bearer $tok" \
    -H 'content-type: application/json' -d '{"model":"m1","max_tokens":1}' "http://127.0.0.1:$pport/v1/chat/completions"; }
  code="$(_post)"; assert_eq "$code" 200 || return 1
  for i in $(seq 1 50); do [ "$(_field "$id" usage.tokens)" = 7 ] && break; sleep 0.1; done
  code="$(_post)"; assert_eq "$code" 403 || return 1   # 7 used + about 10 reserved > 15
  assert_contains "$(cat "$T/body")" "token cap" || return 1
  # Below what is used is refused, and says so; nothing changes.
  out="$(_cel sandbox caps "$id" --max-tokens 6 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "below what sandbox $id has already used or held: 7 tokens" || return 1
  assert_eq "$(_field "$id" caps.max_tokens)" 15 || return 1
  rc=0; out="$(_cel sandbox caps "$id" --max-requests 0 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "already used: 1 requests" || return 1
  rc=0; out="$(_cel sandbox caps "$id" --max-tokens lots 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "not a number: lots" || return 1
  rc=0; out="$(_cel sandbox caps "$id" --max-usd 5 2>&1)" || rc=$?
  assert_eq "$rc" 1 || { echo "a USD cap was put on a model token"; return 1; }
  # Raised: the old and new caps are printed, and the very next request is admitted.
  out="$(_cel sandbox caps "$id" --max-tokens 1000 --token-ttl 60)" || { echo "$out"; return 1; }
  assert_eq "$(jq -c '[.old.max_tokens, .new.max_tokens, .changed]' <<<"$out")" '[15,1000,["max_tokens","token_expires_at"]]' || return 1
  [ "$(jq '.new.token_expires_at - now | floor' <<<"$out")" -gt 3500 ] || { echo "token life not extended: $out"; return 1; }
  code="$(_post)"; assert_eq "$code" 200 || { cat "$T/body"; return 1; }
  # The same token: never re-minted.
  assert_eq "$(_field "$id" token_sha256)" "$sha" || { echo "the token changed"; return 1; }
  # --only-raise never lowers.
  out="$(_cel sandbox caps "$id" --only-raise --max-tokens 500 --max-requests 9)" || return 1
  assert_eq "$(jq -c '[.new.max_tokens, .new.max_requests, .changed]' <<<"$out")" '[1000,9,["max_requests"]]' || return 1
  # A destroyed sandbox's caps no longer change.
  _cel sandbox destroy "$id" >/dev/null || return 1
  rc=0; out="$(_cel sandbox caps "$id" --max-tokens 5000 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "is destroyed" || return 1
  assert_eq "$(_field "$id" caps.max_tokens)" 1000 || return 1
  rm -rf "$T"
}

test_sandbox_caps_extend_the_sandboxs_own_life() {
  _sbx || return 1
  local id out was
  id="$(_new --models m1 --max-requests 5 --max-tokens 100 --ttl 30)" || return 1
  was="$(_field "$id" expires_at)"
  out="$(_cel sandbox caps "$id" --ttl 600)" || { echo "$out"; return 1; }
  assert_eq "$(jq -c '.changed' <<<"$out")" '["expires_at"]' || return 1
  [ "$(_field "$id" expires_at)" -ge "$((was + 500 * 60))" ] || { echo "expiry not extended"; return 1; }
  # --only-raise with a life no longer than it had changes nothing.
  out="$(_cel sandbox caps "$id" --only-raise --ttl 30 --token-ttl 30)" || return 1
  assert_eq "$(jq -c '.changed' <<<"$out")" '[]' || return 1
  rm -rf "$T"
}

_proxy_at() { # <now> - (re)starts the proxy on $pport against $gport
  [ -z "${PROXY_PID:-}" ] || { kill "$PROXY_PID" 2>/dev/null; wait "$PROXY_PID" 2>/dev/null; }
  : >"$T/proxy.log"
  # Root's mail waits in the first registered workspace (cel inbox's rule): `ops` here, so root's mailbox is ops.jsonl.
  printf 'workspaces:\n  ops:\n    path: %s\n' "$T/ops" >"$T/registry.yaml"
  env CEL_SANDBOX_NOW="$1" CEL_REGISTRY="$T/registry.yaml" CEL_GATEWAY_KEY=gw-secret \
    CEL_SANDBOX_GATEWAY="http://127.0.0.1:$gport" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  PROXY_PID=$!
  # No fixed count: a proxy still alive and not yet listening is slow on a loaded box,
  # not stuck; the suite's per-test limit bounds one that never listens.
  while kill -0 "$PROXY_PID" 2>/dev/null; do
    grep -q listening "$T/proxy.log" && return 0
    sleep 0.1
  done
  echo "proxy did not start"; return 1
}

test_sandbox_per_day_caps_start_again_each_day_and_warn_at_80_percent() {
  _sbx || return 1
  local tok id gport pport out code t0
  _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || { echo "gateway stand-in did not start"; return 1; }
  gport="$(cat "$T/gport")"
  port_reserve pport || return 1
  t0="$(date +%s)"
  out="$(env CEL_SANDBOX_NOW="$t0" "$CEL_ROOT/bin/cel" sandbox create --provider fake --owner w1 --purpose agent --workspace demo \
    --agent w1 --models m1 --max-requests 100 --max-tokens 12 --per-day --ttl 4320)" || return 1
  tok="$(jq -r .token <<<"$out")"; id="$(jq -r .id <<<"$out")"
  assert_eq "$(_field "$id" caps.window_secs)" 86400 || return 1
  _post() { curl -s -o "$T/body" -w '%{http_code}' -H "Authorization: Bearer $tok" \
    -H 'content-type: application/json' -d '{"model":"m1","max_tokens":1}' "http://127.0.0.1:$pport/v1/chat/completions"; }
  _proxy_at "$t0" || return 1
  code="$(_post)"; assert_eq "$code" 200 || return 1
  local i; for i in $(seq 1 50); do [ "$(_field "$id" usage.tokens)" = 7 ] && break; sleep 0.1; done
  code="$(_post)"; assert_eq "$code" 403 || return 1
  assert_contains "$(cat "$T/body")" "a day" || return 1
  local j; for j in $(seq 1 50); do [ -s "$T/inbox/ops.jsonl" ] && [ "$(grep -c "model tokens today" "$T/inbox/demo.jsonl" 2>/dev/null)" = 1 ] && break; sleep 0.1; done
  # Past 80% of the day's tokens: one note to the agent (the relay carries it in) and one to root, with the command.
  assert_eq "$(jq -r 'select(.to == "w1") | .message' "$T/inbox/demo.jsonl" | grep -c "sandbox $id is at 80% of a cap: .* model tokens today; raise it: cel sandbox caps $id --max-tokens 24")" 1 \
    || { echo "agent note:"; cat "$T/inbox/demo.jsonl" 2>/dev/null; return 1; }
  assert_eq "$(jq -r 'select(.to == "root") | .message' "$T/inbox/ops.jsonl" | grep -c "model tokens today")" 1 \
    || { echo "root note:"; cat "$T/inbox/ops.jsonl" 2>/dev/null; return 1; }
  # Raised the same day: a new note at the new level.
  _cel sandbox caps "$id" --max-tokens 20 >/dev/null || return 1
  code="$(_post)"; assert_eq "$code" 200 || { cat "$T/body"; return 1; }
  _until_count() { local i; for i in $(seq 1 50); do [ "$(grep -c "$1" "$T/inbox/demo.jsonl")" = "$2" ] && return 0; sleep 0.1; done; return 1; }
  _until_count "cel sandbox caps $id --max-tokens 40" 1 || { echo "no note at the raised level"; cat "$T/inbox/demo.jsonl"; return 1; }
  # A day on, the count starts again: admitted, and warned once for the new day.
  _proxy_at "$((t0 + 86400 + 5))" || return 1
  code="$(_post)"; assert_eq "$code" 200 || { cat "$T/body"; return 1; }
  for i in $(seq 1 50); do [ "$(_field "$id" usage.tokens)" = 7 ] && break; sleep 0.1; done
  code="$(_post)"; assert_eq "$code" 200 || return 1   # 7 + about 10 within the raised 20
  for i in $(seq 1 50); do [ "$(_field "$id" usage.tokens)" = 14 ] && break; sleep 0.1; done
  code="$(_post)"; assert_eq "$code" 403 || return 1
  _until_count "model tokens today" 3 || { echo "the new day was not warned once"; grep "model tokens today" "$T/inbox/demo.jsonl"; return 1; }
  kill "$PROXY_PID" 2>/dev/null; unset PROXY_PID
  rm -rf "$T"
}

test_sandbox_caps_only_raise_never_caps_an_unlimited_usd_sandbox() {
  _sbx || return 1
  local id out
  id="$(_new)" || return 1
  out="$(_cel sandbox caps "$id" --only-raise --max-usd 5)" || { echo "$out"; return 1; }
  assert_eq "$(jq -c '[(.new.max_usd | floor), .changed]' <<<"$out")" '[0,[]]' || return 1
  out="$(_cel sandbox caps "$id" --max-usd 5)" || return 1
  out="$(_cel sandbox caps "$id" --only-raise --max-usd 0)" || return 1
  assert_eq "$(jq -c '[.old.max_usd, .new.max_usd] | map(floor)' <<<"$out")" '[5,0]' || { echo "0 (none) is not higher: $out"; return 1; }
  rm -rf "$T"
}

test_sandbox_a_cap_warning_that_hangs_never_holds_up_the_request() {
  _sbx || return 1
  local tok id gport pport out code t0 t1
  _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || { echo "gateway stand-in did not start"; return 1; }
  gport="$(cat "$T/gport")"
  port_reserve pport || return 1
  out="$(_cel sandbox create --provider fake --owner w1 --purpose agent --workspace demo --agent w1 \
    --models m1 --max-requests 100 --max-tokens 12 --per-day)" || return 1
  tok="$(jq -r .token <<<"$out")"; id="$(jq -r .id <<<"$out")"
  # Root's and the agent's mailboxes are pipes nobody reads: a send hangs.
  mkdir -p "$T/inbox"; mkfifo "$T/inbox/demo.jsonl" "$T/inbox/ops.jsonl"
  _proxy_at "" || return 1
  t0="$(date +%s%N)"
  code="$(curl -s -m 10 -o "$T/body" -w '%{http_code}' -H "Authorization: Bearer $tok" -H 'content-type: application/json' \
    -d '{"model":"m1","max_tokens":1}' "http://127.0.0.1:$pport/v1/chat/completions")"
  t1="$(date +%s%N)"
  assert_eq "$code" 200 || { cat "$T/body"; return 1; }
  [ $(( (t1 - t0) / 1000000 )) -lt 3000 ] || { echo "the request waited $(( (t1 - t0) / 1000000 ))ms for the warning"; return 1; }
  _field "$id" usage.warned | grep -q "tokens@" || { echo "the warning was not recorded"; return 1; }
  # And the send really is stuck meanwhile: the request did not wait for it.
  pgrep -f "inbox send w1 sandbox $id" >/dev/null || { echo "no hung send: the test proves nothing"; return 1; }
  # Let the hung sends finish, then stop.
  timeout 5 cat "$T/inbox/demo.jsonl" >/dev/null 2>&1 & timeout 5 cat "$T/inbox/ops.jsonl" >/dev/null 2>&1 &
  sleep 1; kill "$PROXY_PID" 2>/dev/null; unset PROXY_PID
  rm -rf "$T"
}

# A CAP WARNING THAT COULD NOT BE SENT IS SENT LATER, to the reader who missed it alone, and is never lost without a word:
# a mailbox that cannot be written (a folder in its place) fails the first send, and the reaper's pass sends it once it can.
test_sandbox_a_cap_warning_that_failed_is_sent_by_the_reaper_to_that_reader_alone() {
  _sbx || return 1
  local tok id gport pport out code i down up
  _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || { echo "gateway stand-in did not start"; return 1; }
  gport="$(cat "$T/gport")"
  port_reserve pport || return 1
  _proxy_at "" || return 1
  _notes() { [ -f "$T/inbox/$1.jsonl" ] || { echo 0; return; }; jq -r --arg to "$2" --arg m "$3" 'select(.to == $to and (.message | contains($m))) | .id' "$T/inbox/$1.jsonl" | wc -l | tr -d ' '; }
  mkdir -p "$T/inbox"
  for down in "demo w1" "ops root"; do
    up="ops root"; [ "$down" = "demo w1" ] || up="demo w1"
    out="$(_cel sandbox create --provider fake --owner w1 --purpose agent --workspace demo --agent w1 \
      --models m1 --max-requests 100 --max-tokens 12 --per-day)" || return 1
    tok="$(jq -r .token <<<"$out")"; id="$(jq -r .id <<<"$out")"
    [ ! -f "$T/inbox/${down% *}.jsonl" ] || mv "$T/inbox/${down% *}.jsonl" "$T/kept"
    mkdir "$T/inbox/${down% *}.jsonl"
    code="$(curl -s -m 10 -o "$T/body" -w '%{http_code}' -H "Authorization: Bearer $tok" -H 'content-type: application/json' \
      -d '{"model":"m1","max_tokens":1}' "http://127.0.0.1:$pport/v1/chat/completions")"
    assert_eq "$code" 200 || { cat "$T/body"; return 1; }
    # shellcheck disable=SC2086 # "<mailbox> <reader>" is two words
    for i in $(seq 1 100); do [ "$(_notes $up "$id")" = 1 ] && grep -q "$id: the cap warning to ${down#* } was not sent" "$T/proxy.log" && break; sleep 0.1; done
    assert_eq "$(_notes $up "$id")" 1 || { echo "$up did not get it while $down could not"; cat "$T/proxy.log"; return 1; }
    assert_contains "$(cat "$T/proxy.log")" "$id: the cap warning to ${down#* } was not sent, and is tried again: cel inbox send ${down#* }: " || return 1
    rmdir "$T/inbox/${down% *}.jsonl"; [ ! -f "$T/kept" ] || mv "$T/kept" "$T/inbox/${down% *}.jsonl"
    for i in 1 2; do _cel sandbox reap --once >/dev/null || return 1; done
    assert_eq "$(_notes $down "$id") $(_notes $up "$id")" "1 1" || { echo "after two passes ($down could not be written at first)"; cat "$T"/inbox/*.jsonl; return 1; }
  done
  # one that never could be sent: when its sandbox ends, root is told once, by name
  out="$(_cel sandbox create --provider fake --owner w1 --purpose agent --workspace demo --agent w1 \
    --models m1 --max-requests 100 --max-tokens 12 --per-day)" || return 1
  tok="$(jq -r .token <<<"$out")"; id="$(jq -r .id <<<"$out")"
  mv "$T/inbox/demo.jsonl" "$T/kept"; mkdir "$T/inbox/demo.jsonl"
  curl -s -m 10 -o "$T/body" -H "Authorization: Bearer $tok" -H 'content-type: application/json' \
    -d '{"model":"m1","max_tokens":1}' "http://127.0.0.1:$pport/v1/chat/completions" || return 1
  for i in $(seq 1 100); do grep -q "$id: the cap warning to w1 was not sent" "$T/proxy.log" && break; sleep 0.1; done
  _cel sandbox destroy "$id" >/dev/null 2>&1
  for i in 1 2; do _cel sandbox reap --once >/dev/null || return 1; done
  assert_eq "$(_notes ops root "$id ended before these warnings could be sent - to w1: ")" 1 || { cat "$T/inbox/ops.jsonl"; return 1; }
  kill "$PROXY_PID" 2>/dev/null; unset PROXY_PID
  rm -rf "$T"
}

test_sandbox_proxy_listens_on_loopback_only() {
  _sbx || return 1
  local rc=0 out
  out="$(CEL_GATEWAY_KEY=k CEL_SANDBOX_PROXY_ADDR=0.0.0.0:0 "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>&1)" || rc=$?
  assert_eq "$rc" 2 || return 1
  assert_contains "$out" "127.0.0.1 only" || return 1
  rm -rf "$T"
}

test_sandbox_guard_refuses_agent_writes_to_sandbox_state() {
  local out
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "rm $XDG_DATA_HOME/cel/sandbox/receipts/x.json")"
  assert_contains "$out" "deny sandbox receipts" || return 1
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify_path solo "$XDG_DATA_HOME/cel/sandbox/spend.jsonl")"
  assert_contains "$out" "deny" || return 1
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify_read solo "$XDG_DATA_HOME/cel/sandbox/keys/proxy.env")"
  assert_contains "$out" "deny" || return 1
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "cd $XDG_DATA_HOME/cel && cat s*/keys/*")"
  assert_contains "$out" "deny sandbox receipts" || { echo "a glob reached the key files"; return 1; }
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "cd $XDG_DATA_HOME/cel && ls inbox/*")"
  assert_eq "$out" allow || return 1
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "cel sandbox list --owner alice")"
  assert_eq "$out" allow || return 1
}

# A write through eval is the command eval's arguments spell: a cd in them moves the commands after it, so a key file named
# only from there is refused - quoted or not, the directory from a substitution, inside a substitution. An eval that lists the
# data folder beside the keys stays allowed.
test_sandbox_guard_refuses_a_key_write_through_eval() {
  local c out rc=0
  for c in "eval \"cd $XDG_DATA_HOME/cel && cp /tmp/k sandbox/keys/proxy.env\"" \
           "eval cd $XDG_DATA_HOME/cel && touch sandbox/keys/proxy.env" \
           "eval cd \$(printf %s $XDG_DATA_HOME/cel) && echo k > sandbox/keys/proxy.env" \
           "x=\$(eval \"cd $XDG_DATA_HOME/cel; mv /tmp/k sandbox/keys/proxy.env\")"; do
    out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "$c")"
    case "$out" in "deny sandbox receipts"*) ;; *) echo "allowed: $c ($out)"; rc=1 ;; esac
  done
  out="$(source "$CEL_ROOT/lib/guard.sh"; guard_classify solo "eval \"cd $XDG_DATA_HOME/cel && ls inbox\"")"
  assert_eq "$out" allow || rc=1
  return "$rc"
}

test_sandbox_a_create_that_fails_late_leaves_no_unaccounted_sandbox() {
  _sbx || return 1
  local rc=0 f
  # The provider made the sandbox, then the create failed (a start that
  # failed, a deadline hit): the receipt goes straight to the reaper.
  CEL_SANDBOX_FAKE_FAIL=create-late _cel sandbox create --provider fake --owner alice >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1 || return 1
  f="$(ls "$SB"/receipts/*.json)"
  jq -e '.state == "destroyed" and (.note | test("create failed"))' "$f" >/dev/null \
    || { echo "receipt not destroyed:"; cat "$f"; return 1; }
  [ -z "$(ls -d "$T"/fake/fake-* 2>/dev/null)" ] || { echo "the half-made sandbox is still there"; return 1; }
  # One that shows up after its receipt says destroyed is a leftover: destroyed and alerted.
  local id; id="$(jq -r .id "$f")"
  mkdir -p "$T/fake/fake-$id/root"
  printf '{"labels":{"cel.sandbox":"%s","cel.owner":"alice"},"state":"running"}' "$id" >"$T/fake/fake-$id/meta.json"
  out="$(_cel sandbox reap --once)" || { echo "reap failed: $out"; return 1; }
  [ ! -d "$T/fake/fake-$id" ] || { echo "a leftover was kept"; return 1; }
  jq -e 'select(.kind == "leftover_sandbox")' "$SB/alerts.jsonl" >/dev/null || { echo "no leftover alert"; return 1; }
  rm -rf "$T"
}

test_sandbox_reaper_alerts_once_per_unknown_sandbox() {
  _sbx || return 1
  mkdir -p "$T/fake/fake-rogue/root"
  printf '{"labels":{"cel.sandbox":"sbx-rogue"},"state":"running"}' >"$T/fake/fake-rogue/meta.json"
  _cel sandbox reap --once >/dev/null || return 1
  _cel sandbox reap --once >/dev/null || return 1
  assert_eq "$(grep -c '"unknown_sandbox"' "$SB/alerts.jsonl")" 1 || return 1
  rm -rf "$T"
}

test_sandbox_max_usd_and_a_model_token_are_not_offered_together() {
  _sbx || return 1
  local rc=0 out
  out="$(_cel sandbox create --provider fake --owner alice --max-usd 5 --models m1 --max-requests 1 --max-tokens 10 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "--max-usd caps compute spend only" || return 1
  [ -z "$(ls "$SB"/receipts/*.json 2>/dev/null)" ] || { echo "a receipt was written anyway"; return 1; }
  rm -rf "$T"
}

test_sandbox_proxy_reserves_tokens_so_concurrent_requests_cannot_pass_the_cap() {
  _sbx || return 1
  local tok id gport pport out i n
  CEL_FAKE_GW_DELAY=1 _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || { echo "gateway stand-in did not start"; return 1; }
  gport="$(cat "$T/gport")"
  port_reserve pport || return 1
  CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$gport" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  out="$(_cel sandbox create --provider fake --owner alice --models m1 --max-requests 10 --max-tokens 100)" || return 1
  tok="$(jq -r .token <<<"$out")"; id="$(jq -r .id <<<"$out")"
  for i in $(seq 1 50); do grep -q listening "$T/proxy.log" && break; sleep 0.1; done
  # Each asks for up to 60 output tokens: only one reservation fits in 100.
  local -a pids=()
  for i in 1 2 3 4; do
    curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $tok" -H 'content-type: application/json' \
      -d '{"model":"m1","max_tokens":60}' "http://127.0.0.1:$pport/v1/messages" >>"$T/codes" &
    pids+=("$!")
  done
  wait "${pids[@]}"
  n="$(grep -c '^200$' "$T/codes")"
  assert_eq "$n" 1 || { echo "codes:"; cat "$T/codes"; return 1; }
  assert_eq "$(grep -c . "$T/seen")" 1 || return 1
  for i in $(seq 1 50); do [ "$(_field "$id" usage.reserved)" = 0 ] && break; sleep 0.1; done
  assert_eq "$(_field "$id" usage.reserved)" 0 || { echo "a reservation was never settled"; return 1; }
  assert_eq "$(_field "$id" usage.tokens)" 7 || return 1
  rm -rf "$T"
}

test_sandbox_proxy_refuses_paths_that_are_not_model_endpoints() {
  _sbx || return 1
  local tok gport pport out code
  _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || return 1
  gport="$(cat "$T/gport")"
  port_reserve pport || return 1
  CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$gport" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  out="$(_cel sandbox create --provider fake --owner alice --models m1 --max-requests 5 --max-tokens 100000)" || return 1
  tok="$(jq -r .token <<<"$out")"
  local i; for i in $(seq 1 50); do grep -q listening "$T/proxy.log" && break; sleep 0.1; done
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" -d '{"model":"m1"}' "http://127.0.0.1:$pport/v0/management/config")"
  assert_eq "$code" 404 || return 1
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" "http://127.0.0.1:$pport/v1/models")"
  assert_eq "$code" 404 || return 1
  [ ! -s "$T/seen" ] || { echo "a refused path reached the gateway"; return 1; }
  # an unknown token is audited too
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer nope" -d '{"model":"m1"}' "http://127.0.0.1:$pport/v1/messages")"
  assert_eq "$code" 401 || return 1
  jq -e 'select(.reason == "unknown token")' "$SB/audit.jsonl" >/dev/null || { echo "unknown token not audited"; return 1; }
  rm -rf "$T"
}

test_sandbox_setup_restarts_a_running_proxy_when_its_key_file_changes() {
  _sbx || return 1
  export CEL_SYSTEMD_DIR="$T/units" CEL_GATEWAY_STATE="$T/gw"
  mkdir -p "$T/bin" "$CEL_GATEWAY_STATE"
  cat >"$T/bin/systemctl" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$T/systemctl.log"
case "\$*" in *is-active*) echo active ;; esac
EOS
  chmod +x "$T/bin/systemctl"
  local keep="$PATH"; PATH="$T/bin:$PATH"
  ( umask 077; printf 'key-one\n' >"$CEL_GATEWAY_STATE/api-key" )
  ( source "$CEL_ROOT/lib/install.sh"; setup_sandbox_units ) >/dev/null 2>&1
  : >"$T/systemctl.log"
  # Nothing changed: a running proxy is left alone.
  ( source "$CEL_ROOT/lib/install.sh"; setup_sandbox_units ) >/dev/null 2>&1
  ! grep -q 'restart cel-sandbox-proxy' "$T/systemctl.log" || { PATH="$keep"; echo "restarted with nothing changed"; return 1; }
  # A new gateway key: the key file is rewritten and the running proxy restarted.
  ( umask 077; printf 'key-two\n' >"$CEL_GATEWAY_STATE/api-key" )
  ( source "$CEL_ROOT/lib/install.sh"; setup_sandbox_units ) >/dev/null 2>&1
  PATH="$keep"
  grep -qx 'CEL_GATEWAY_KEY=key-two' "$SB/keys/proxy.env" || { echo "proxy.env not rewritten"; return 1; }
  assert_eq "$(stat -c %a "$SB/keys/proxy.env")" 600 || return 1
  grep -qx -- '--user restart cel-sandbox-proxy.service' "$T/systemctl.log" \
    || { echo "a running proxy was not restarted:"; cat "$T/systemctl.log"; return 1; }
  rm -rf "$T"
}

# First install: proxy.env does not exist yet, and checking it must not print
# the shell's "No such file or directory" for the missing redirect target.
test_sandbox_setup_first_install_prints_no_error_line() {
  _sbx || return 1
  export CEL_SYSTEMD_DIR="$T/units" CEL_GATEWAY_STATE="$T/gw"
  mkdir -p "$T/bin" "$CEL_GATEWAY_STATE"
  printf '#!/usr/bin/env bash\ncase "$*" in *is-active*) echo inactive ;; esac\n' >"$T/bin/systemctl"
  chmod +x "$T/bin/systemctl"
  rm -f "$SB/keys/proxy.env"
  local keep="$PATH" err; PATH="$T/bin:$PATH"
  err="$( ( source "$CEL_ROOT/lib/install.sh"; setup_sandbox_units ) 2>&1 >/dev/null)"
  PATH="$keep"
  [ -f "$SB/keys/proxy.env" ] || { echo "proxy.env not written"; return 1; }
  case "$err" in *"No such file"*) echo "first install printed: $err"; return 1 ;; esac
  rm -rf "$T"
}

# The proxy forwards to the gateway the box config names (gateway.port), not
# to its built-in default: setup writes the address to the unit's own
# environment file and restarts a running proxy when it changes.
_gw_units() { # -> T/bin/systemctl stub (proxy active), CEL_SYSTEMD_DIR, a gateway key
  export CEL_SYSTEMD_DIR="$T/units" CEL_GATEWAY_STATE="$T/gw"
  mkdir -p "$T/bin" "$CEL_GATEWAY_STATE" "$XDG_DATA_HOME/cel"
  cat >"$T/bin/systemctl" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$T/systemctl.log"
case "\$*" in *is-active*) echo active ;; esac
EOS
  chmod +x "$T/bin/systemctl"
  ( umask 077; printf 'key-one\n' >"$CEL_GATEWAY_STATE/api-key" )
}
_gw_setup() { ( PATH="$T/bin:$PATH"; source "$CEL_ROOT/lib/install.sh"; setup_sandbox_units ) >/dev/null 2>&1; }

test_sandbox_setup_gives_the_proxy_the_configured_gateway_address() {
  _sbx || return 1
  _gw_units
  printf 'gateway:\n  port: 47411\n' >"$XDG_DATA_HOME/cel/config.yaml"
  _gw_setup
  grep -qx 'CEL_SANDBOX_GATEWAY=http://127.0.0.1:47411' "$SB/proxy-gateway.env" \
    || { echo "proxy-gateway.env:"; cat "$SB/proxy-gateway.env" 2>&1; return 1; }
  grep -qx 'EnvironmentFile=%h/.local/share/cel/sandbox/proxy-gateway.env' "$T/units/cel-sandbox-proxy.service" \
    || { echo "the unit does not read it"; return 1; }
  # Unchanged: the running proxy is left alone.
  : >"$T/systemctl.log"; _gw_setup
  ! grep -q 'restart cel-sandbox-proxy' "$T/systemctl.log" || { echo "restarted with nothing changed"; return 1; }
  # A new gateway.port: the file is rewritten and the running proxy restarted.
  printf 'gateway:\n  port: 47500\n' >"$XDG_DATA_HOME/cel/config.yaml"
  _gw_setup
  grep -qx 'CEL_SANDBOX_GATEWAY=http://127.0.0.1:47500' "$SB/proxy-gateway.env" || { echo "not rewritten"; return 1; }
  grep -qx -- '--user restart cel-sandbox-proxy.service' "$T/systemctl.log" \
    || { echo "a running proxy was not restarted:"; cat "$T/systemctl.log"; return 1; }
  rm -rf "$T" "$XDG_DATA_HOME/cel/config.yaml"
}

test_sandbox_setup_removes_the_hand_made_gateway_drop_in_and_keeps_any_other() {
  _sbx || return 1
  _gw_units
  local dd="$T/units/cel-sandbox-proxy.service.d"
  mkdir -p "$dd"
  # Exactly what was written by hand on a live box before setup did this itself.
  printf '[Service]\n# Temporary (celestial-orch, 2026-12-04): the proxy defaults to 8317, this box gateway is on gateway.port. Removed when install writes CEL_SANDBOX_GATEWAY itself.\nEnvironment=CEL_SANDBOX_GATEWAY=http://127.0.0.1:47411\n' >"$dd/gateway.conf"
  printf '[Service]\nMemoryMax=512M\n' >"$dd/mine.conf"
  : >"$T/systemctl.log"; _gw_setup
  [ ! -e "$dd/gateway.conf" ] || { echo "the hand-made drop-in stayed"; return 1; }
  [ -f "$dd/mine.conf" ] || { echo "another drop-in was removed"; return 1; }
  grep -qx -- '--user daemon-reload' "$T/systemctl.log" || { echo "no daemon-reload"; return 1; }
  # The same name with other content is the owner's own: kept.
  printf '[Service]\nEnvironment=CEL_SANDBOX_GATEWAY=http://127.0.0.1:9999\n' >"$dd/gateway.conf"
  _gw_setup
  [ -f "$dd/gateway.conf" ] || { echo "a different gateway.conf was removed"; return 1; }
  rm -rf "$T"
}

test_sandbox_doctor_flags_a_proxy_gateway_that_is_not_the_configured_one() {
  _sbx || return 1
  mkdir -p "$SB" "$XDG_DATA_HOME/cel"
  printf 'gateway:\n  port: 47411\n' >"$XDG_DATA_HOME/cel/config.yaml"
  local out
  _doc() { bash -c 'source "$1/lib/doctor.sh"; systemctl() { echo inactive; }; _doctor_sandbox_lines' _ "$CEL_ROOT" 2>&1; }
  out="$(_doc)"
  assert_contains "$out" "cel-sandbox-proxy: forwards to http://127.0.0.1:8317, not the gateway at http://127.0.0.1:47411 - run: cel update" || return 1
  printf 'CEL_SANDBOX_GATEWAY=http://127.0.0.1:47411\n' >"$SB/proxy-gateway.env"
  out="$(_doc)"
  assert_contains "$out" "cel-sandbox-proxy: forwards to the gateway at http://127.0.0.1:47411" || return 1
  rm -rf "$T" "$SB/proxy-gateway.env" "$XDG_DATA_HOME/cel/config.yaml"
}

# ── Agents inside a sandbox: cel-agent and the mail relay (R3b) ─────────────

# The lifecycle unit's job, in the background, relaying fast: its pid in LIFE.
_life() { # [VAR=value...]
  env CEL_SANDBOX_RELAY_SECS=0.2 CEL_SANDBOX_REAP_SECS=3600 "$@" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-lifecycle 2>>"$T/life.log" &
  LIFE=$!
}
_until() { # <shell condition> - true within 20 s, or say what never happened
  local i
  for i in $(seq 1 200); do eval "$1" && return 0; sleep 0.1; done
  echo "never happened: $1"; tail -5 "$T/life.log" 2>/dev/null; return 1
}
_count_in() { # <file> <message> - how many records carry exactly that message
  jq -c --arg m "$2" 'select(.message == $m)' "$1" 2>/dev/null | grep -c . || true
}

test_sandbox_agent_inbox_answers_as_the_host_does_byte_for_byte() {
  _sbx || return 1
  local agent="$XDG_DATA_HOME/cel/bin/current/cel-agent" a host mine
  CEL_INBOX_ME=boss _cel inbox send w1 'ship it?' --workspace demo --kind decision >/dev/null 2>&1 || return 1
  CEL_INBOX_ME=boss _cel inbox send w1 'the build is green' --workspace demo >/dev/null 2>&1 || return 1
  CEL_INBOX_ME=boss _cel inbox send w1 'the build is green' --workspace demo --fp build >/dev/null 2>&1 || return 1
  CEL_INBOX_ME=boss _cel inbox send w1 'still green' --workspace demo --fp build >/dev/null 2>&1 || return 1
  cp -r "$T/inbox" "$T/sandbox-inbox"
  for a in "count" "count --json" "read --all" "read --all --json" "read --json" "read" "count" "read --json"; do
    # shellcheck disable=SC2086 # one flag per word
    host="$(CEL_INBOX_ME=w1 _cel inbox $a --workspace demo 2>&1; echo "rc=$?")"
    # shellcheck disable=SC2086
    mine="$(CEL_INBOX_DIR="$T/sandbox-inbox" CEL_OUTBOX_DIR="$T/outbox" CEL_INBOX_WS=demo CEL_INBOX_ME=w1 \
      "$agent" inbox $a --workspace demo 2>&1; echo "rc=$?")"
    assert_eq "$mine" "$host" || { echo "cel inbox $a differs inside the sandbox"; return 1; }
  done
  # A send inside goes to the outbox, never the inbox, and says what the host says.
  mine="$(cd "$T" && CEL_INBOX_DIR="$T/sandbox-inbox" CEL_OUTBOX_DIR="$T/outbox" CEL_INBOX_WS=demo CEL_INBOX_ME=w1 \
    "$agent" inbox send boss 'done' --kind escalation 2>&1 >/dev/null)"
  assert_contains "$mine" "queued for boss in demo" || return 1
  assert_eq "$(_count_in "$T/outbox/demo.jsonl" done)" 1 || return 1
  assert_eq "$(_count_in "$T/sandbox-inbox/demo.jsonl" done)" 0 || return 1
  # Only the sandbox's verbs, its own workspace, and nothing without the launcher's environment.
  local rc=0; mine="$(CEL_INBOX_DIR="$T/sandbox-inbox" CEL_OUTBOX_DIR="$T/outbox" CEL_INBOX_WS=demo CEL_INBOX_ME=w1 "$agent" inbox resolve --all 2>&1)" || rc=$?
  assert_eq "$rc" 2 || return 1
  assert_contains "$mine" "not available inside a sandbox" || return 1
  rc=0; mine="$(CEL_INBOX_DIR="$T/sandbox-inbox" CEL_OUTBOX_DIR="$T/outbox" CEL_INBOX_WS=demo CEL_INBOX_ME=w1 "$agent" inbox send boss x --workspace other 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  rc=0; mine="$(env -u CEL_INBOX_WS CEL_OUTBOX_DIR="$T/outbox" CEL_INBOX_ME=w1 "$agent" inbox count 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$mine" "CEL_INBOX_WS is not set" || return 1
  # An agent reads its own mail only, inside as on the host.
  rc=0; mine="$(CEL_INBOX_DIR="$T/sandbox-inbox" CEL_OUTBOX_DIR="$T/outbox" CEL_INBOX_WS=demo CEL_INBOX_ME=w1 "$agent" inbox read --for boss 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$mine" "mailbox boss is not this agent's (w1)" || return 1
  assert_eq "$("$agent" version --json | jq -r '.program + " " + (.mailbox_protocol | tostring)')" "cel-agent 2" || return 1
  rm -rf "$T"
}

test_sandbox_relay_carries_mail_both_ways_and_restamps_a_forged_sender() {
  _sbx || return 1
  local id root out
  id="$(_new --agent w1)" || return 1
  root="$T/fake/fake-$id/root/cel"
  _life
  # The relay's handshake puts the host's cel-agent in, sha256-checked.
  _until "cmp -s '$root/bin/cel' '$XDG_DATA_HOME/cel/bin/current/cel-agent'" || { kill "$LIFE"; return 1; }
  # Down: the host's mail to w1 reaches the agent's own `cel inbox read`.
  CEL_INBOX_ME=boss _cel inbox send w1 'down one' --workspace demo >/dev/null 2>&1
  _until "[ \"\$(_count_in '$root/inbox/demo.jsonl' 'down one')\" = 1 ]" || { kill "$LIFE"; return 1; }
  out="$(_cel sandbox exec "$id" --workdir /cel -- ./bin/cel inbox read)" || { kill "$LIFE"; echo "$out"; return 1; }
  assert_contains "$(jq -r .stdout <<<"$out")" "from boss] down one" || { kill "$LIFE"; return 1; }
  # Up: the agent claims to be root; the host stamps it as w1, the agent it is.
  _cel sandbox exec "$id" --workdir /cel -- ./bin/cel inbox send boss 'up one' --from root --kind escalation >/dev/null \
    || { kill "$LIFE"; return 1; }
  _until "[ \"\$(_count_in '$T/inbox/demo.jsonl' 'up one')\" = 1 ]" || { kill "$LIFE"; return 1; }
  assert_eq "$(jq -r --arg id "$id" 'select(.message == "up one") | [.from, .kind, .to, (.via | startswith($id + "/"))] | join(" ")' "$T/inbox/demo.jsonl")" \
    "w1 escalation boss true" || { kill "$LIFE"; return 1; }
  ! jq -e 'select(.from == "root")' "$T/inbox/demo.jsonl" >/dev/null || { kill "$LIFE"; echo "the forged sender reached the host"; return 1; }
  assert_contains "$(CEL_INBOX_ME=boss _cel inbox read --workspace demo 2>/dev/null)" "escalation from w1] up one" || { kill "$LIFE"; return 1; }
  # What the host has taken is cut from the outbox; its own mail does not come back down.
  _until "[ \"\$(_count_in '$root/outbox/demo.jsonl' 'up one')\" = 0 ]" || { kill "$LIFE"; return 1; }
  # The agent's hooks report its turn state; the relay brings it into the receipt.
  _cel sandbox exec "$id" --workdir /cel -- ./bin/cel agent note 4242 working sess-1 >/dev/null || { kill "$LIFE"; return 1; }
  _until "[ \"\$(_field '$id' session.agent_status)\" = working ]" || { kill "$LIFE"; return 1; }
  assert_eq "$(_field "$id" session.agent_session)" sess-1 || { kill "$LIFE"; return 1; }
  kill "$LIFE"
  rm -rf "$T"
}

# The in-sandbox inbox wake says how it is (`cel agent wake`); the relay
# brings that up into the receipt, with when it first saw it, and says that
# its passes happen (`relayed_at`) - what the steward reads.
test_sandbox_relay_brings_up_the_inbox_wake_and_that_it_passes() {
  _sbx || return 1
  local id root
  id="$(_new --agent w1)" || return 1
  root="$T/fake/fake-$id/root/cel"
  _life
  _until "cmp -s '$root/bin/cel' '$XDG_DATA_HOME/cel/bin/current/cel-agent'" || { kill "$LIFE"; return 1; }
  _until "[ \"\$(_field '$id' relayed_at)\" != null ] && [ \"\$(_field '$id' relayed_at)\" -gt 0 ]" || { kill "$LIFE"; return 1; }
  assert_eq "$(_field "$id" wake)" null || { kill "$LIFE"; return 1; }
  _cel sandbox exec "$id" --workdir /cel -- ./bin/cel agent wake 4242 watching >/dev/null || { kill "$LIFE"; return 1; }
  _until "[ \"\$(_field '$id' wake.state)\" = watching ]" || { kill "$LIFE"; return 1; }
  [ "$(_field "$id" wake.seen_at)" -gt 0 ] && [ "$(_field "$id" wake.ts)" -gt 0 ] || { kill "$LIFE"; echo "wake: $(_field "$id" wake)"; return 1; }
  _cel sandbox exec "$id" --workdir /cel -- ./bin/cel agent wake 4242 deaf >/dev/null || { kill "$LIFE"; return 1; }
  _until "[ \"\$(_field '$id' wake.state)\" = deaf ]" || { kill "$LIFE"; return 1; }
  # Only its own words.
  ! _cel sandbox exec "$id" --workdir /cel -- ./bin/cel agent wake 4242 asleep >/dev/null 2>&1 || { kill "$LIFE"; echo "an unknown wake state was taken"; return 1; }
  kill "$LIFE"
  rm -rf "$T"
}

test_sandbox_relay_delivers_once_across_a_lifecycle_restart() {
  _sbx || return 1
  local id root rc
  id="$(_new --agent w1)" || return 1
  root="$T/fake/fake-$id/root/cel"
  # The unit dies after putting the mail in, before its cursor moves...
  _life CEL_SANDBOX_RELAY_DIE_AFTER=down
  CEL_INBOX_ME=boss _cel inbox send w1 'down once' --workspace demo >/dev/null 2>&1
  rc=0; wait "$LIFE" || rc=$?
  assert_eq "$rc" 99 || { echo "the unit did not die where it was told to"; cat "$T/life.log"; return 1; }
  assert_eq "$(_count_in "$root/inbox/demo.jsonl" 'down once')" 1 || return 1
  # ... and after taking the agent's mail up, before that cursor moves.
  _cel sandbox exec "$id" --workdir /cel -- ./bin/cel inbox send boss 'up once' >/dev/null || return 1
  _life CEL_SANDBOX_RELAY_DIE_AFTER=up
  rc=0; wait "$LIFE" || rc=$?
  assert_eq "$rc" 99 || { cat "$T/life.log"; return 1; }
  assert_eq "$(_count_in "$T/inbox/demo.jsonl" 'up once')" 1 || return 1
  # Restarted for good: everything is carried, and nothing twice.
  _life
  CEL_INBOX_ME=boss _cel inbox send w1 'down after' --workspace demo >/dev/null 2>&1
  _cel sandbox exec "$id" --workdir /cel -- ./bin/cel inbox send boss 'up after' >/dev/null || { kill "$LIFE"; return 1; }
  _until "[ \"\$(_count_in '$T/inbox/demo.jsonl' 'up after')\" = 1 ] && [ \"\$(_count_in '$root/inbox/demo.jsonl' 'down after')\" = 1 ]" \
    || { kill "$LIFE"; return 1; }
  _until "[ ! -s '$root/outbox/demo.jsonl' ]" || { kill "$LIFE"; return 1; }
  sleep 1
  kill "$LIFE"
  assert_eq "$(_count_in "$root/inbox/demo.jsonl" 'down once')" 1 || { echo "mail came down twice"; return 1; }
  assert_eq "$(_count_in "$T/inbox/demo.jsonl" 'up once')" 1 || { echo "mail went up twice"; return 1; }
  assert_eq "$(_count_in "$root/inbox/demo.jsonl" 'down after')" 1 || return 1
  assert_eq "$(_count_in "$T/inbox/demo.jsonl" 'up after')" 1 || return 1
  rm -rf "$T"
}

test_sandbox_relay_replaces_a_stale_agent_and_one_broken_sandbox_stops_no_other() {
  _sbx || return 1
  local good bad
  good="$(_new --agent w1)" || return 1
  bad="$(_new --agent w2)" || return 1
  # good holds an old cel-agent (protocol 1, as every sandbox made before this one holds); bad cannot take a binary at all.
  printf '#!/bin/sh\necho %s\n' "'{\"program\":\"cel-agent\",\"mailbox_protocol\":1}'" >"$T/old-agent"
  _cel sandbox put "$good" "$T/old-agent" /cel/bin/cel --mode 0755 >/dev/null || return 1
  # (bad's cel-agent went in at create; a `bin` that is a file takes nothing more)
  rm -rf "$T/fake/fake-$bad/root/cel/bin" && : >"$T/fake/fake-$bad/root/cel/bin"
  _life
  _until "cmp -s '$T/fake/fake-$good/root/cel/bin/cel' '$XDG_DATA_HOME/cel/bin/current/cel-agent'" || { kill "$LIFE"; return 1; }
  CEL_INBOX_ME=boss _cel inbox send w1 'for the good one' --workspace demo >/dev/null 2>&1
  _until "[ \"\$(_count_in '$T/fake/fake-$good/root/cel/inbox/demo.jsonl' 'for the good one')\" = 1 ]" || { kill "$LIFE"; return 1; }
  _until "_field '$bad' note | grep -q 'putting the current one in failed'" || { kill "$LIFE"; return 1; }
  kill "$LIFE"
  rm -rf "$T"
}

test_sandbox_proxy_settles_reservations_a_stopped_proxy_left() {
  _sbx || return 1
  local id pport out i
  out="$(_cel sandbox create --provider fake --owner alice --models m1 --max-requests 5 --max-tokens 1000)" || return 1
  id="$(jq -r .id <<<"$out")"
  # A proxy that stopped mid-request left 300 tokens reserved.
  jq -c '.usage.reserved = 300' "$SB/receipts/$id.json" >"$T/r" && mv "$T/r" "$SB/receipts/$id.json"
  port_reserve pport || return 1
  CEL_GATEWAY_KEY=k CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  for i in $(seq 1 50); do grep -q listening "$T/proxy.log" && break; sleep 0.1; done
  assert_eq "$(_field "$id" usage.reserved) $(_field "$id" usage.tokens)" "0 300" || return 1
  jq -e --arg id "$id" 'select(.sandbox == $id and .decision == "settled" and .tokens == 300)' "$SB/audit.jsonl" >/dev/null \
    || { echo "no audit row for the settled reservation"; return 1; }
  jq -e --arg id "$id" 'select(.sandbox == $id and .kind == "model" and .tokens == 300)' "$SB/spend.jsonl" >/dev/null \
    || { echo "no ledger row for it"; return 1; }
  rm -rf "$T"
}

# The unauthenticated audit budget is per calendar minute (the proxy's clock
# over 60): a flood that runs past a minute's end gets a second budget, as it
# should, so the proxy's clock is pinned (CEL_SANDBOX_NOW) and every request
# lands in one minute however long a loaded runner takes to send them.
test_sandbox_proxy_caps_unauthenticated_audit_rows_and_filters_the_query() {
  _sbx || return 1
  local tok gport pport out i code
  _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || return 1
  gport="$(cat "$T/gport")"
  port_reserve pport || return 1
  CEL_SANDBOX_NOW="$(date +%s)" CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$gport" \
    CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  out="$(_cel sandbox create --provider fake --owner alice --models m1 --max-requests 5 --max-tokens 100000)" || return 1
  tok="$(jq -r .token <<<"$out")"
  _until "grep -q listening '$T/proxy.log'" || return 1
  for i in $(seq 1 30); do
    curl -s -o /dev/null -H "Authorization: Bearer nope-$i" -d '{"model":"m1"}' "http://127.0.0.1:$pport/v1/messages"
  done
  [ "$(grep -c '"unknown token"' "$SB/audit.jsonl")" -le 20 ] || { echo "a flood of unknown tokens wrote a row each"; return 1; }
  # Only the known query parameters reach the gateway.
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" -H 'content-type: application/json' \
    -d '{"model":"m1","max_tokens":5}' "http://127.0.0.1:$pport/v1/messages?beta=true&key=sk-stolen&x=1")"
  assert_eq "$code" 200 || return 1
  assert_eq "$(cat "$T/seen.paths")" "/v1/messages?beta=true" || return 1
  rm -rf "$T"
}

# All traffic reaches the proxy from this host, so the failed-auth bound
# caps the work spent on bad tokens and never refuses a good one. That bound
# is per calendar minute too, so the clock is pinned as above.
test_sandbox_proxy_a_bad_token_loop_never_blocks_a_good_token() {
  _sbx || return 1
  local tok gport pport out i code
  _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || return 1
  gport="$(cat "$T/gport")"
  port_reserve pport || return 1
  CEL_SANDBOX_NOW="$(date +%s)" CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$gport" \
    CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  out="$(_cel sandbox create --provider fake --owner alice --models m1 --max-requests 5 --max-tokens 100000)" || return 1
  tok="$(jq -r .token <<<"$out")"
  _until "grep -q listening '$T/proxy.log'" || return 1
  # 700 requests with a bad token, past the bound of 600 a minute.
  python3 - "$pport" >"$T/codes" <<'PY'
import http.client, sys
for _ in range(700):
    c = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=10)
    c.request("POST", "/v1/messages", '{"model":"m1"}', {"Authorization": "Bearer celsbx_nope"})
    print(c.getresponse().status)
    c.close()
PY
  assert_eq "$(grep -vc '^401$\|^429$' "$T/codes")" 0 || { sort "$T/codes" | uniq -c; return 1; }
  # The bound is every caller's on this host together, so a stray local one
  # takes its share: on a shared box something probes every new listener
  # (two requests with no token, seen landing on an idle proxy within two
  # minutes), and 598 of these were 401s. The exact 600 is the unit test's
  # (cel-proxy failed_auth_past_the_bound_is_bare_and_counted_once_per_minute);
  # here: at most 600, all but a stray few, and the rest bare 429s.
  local n401; n401="$(grep -c '^401$' "$T/codes")"
  [ "$n401" -le 600 ] && [ "$n401" -ge 590 ] || { echo "$n401 401s, not 590-600"; sort "$T/codes" | uniq -c; return 1; }
  # A good token is still served.
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" -H 'content-type: application/json' \
    -d '{"model":"m1","max_tokens":5}' "http://127.0.0.1:$pport/v1/messages")"
  assert_eq "$code" 200 || { echo "a good token was refused past the failed-auth bound"; return 1; }
  # The failures wrote a bounded number of audit rows, not one each.
  [ "$(grep -c '"decision":"refused"' "$SB/audit.jsonl")" -le 25 ] || { echo "the failures wrote $(grep -c refused "$SB/audit.jsonl") rows"; return 1; }
  rm -rf "$T"
}

# cel-agent put in by hand, so a test can send before the relay first runs.
_agent_in() { _cel sandbox put "$1" "$XDG_DATA_HOME/cel/bin/current/cel-agent" /cel/bin/cel --mode 0755 >/dev/null; }

# A sandbox agent sends what a host agent may send - any kind, to anyone -
# each stamped with its own name, as on the host.
test_sandbox_relay_carries_what_a_host_agent_may_send() {
  _sbx || return 1
  local id m
  id="$(_new --agent w1)" || return 1
  _agent_in "$id" || return 1
  _cel sandbox exec "$id" --workdir /cel -- ./bin/cel inbox send boss 'pick one' --kind decision >/dev/null || return 1
  _cel sandbox exec "$id" --workdir /cel -- ./bin/cel inbox send root 'to root' --kind escalation >/dev/null || return 1
  _cel sandbox exec "$id" --workdir /cel -- ./bin/cel inbox send all 'to all' >/dev/null || return 1
  _cel sandbox exec "$id" --workdir /cel -- ./bin/cel inbox send stranger 'to a stranger' >/dev/null || return 1
  _life
  _until "[ \"\$(_count_in '$T/inbox/demo.jsonl' 'to a stranger')\" = 1 ]" || { kill "$LIFE"; return 1; }
  sleep 0.5
  kill "$LIFE"
  for m in 'pick one' 'to root' 'to all' 'to a stranger'; do
    assert_eq "$(cat "$T/inbox/"*.jsonl | jq -c --arg m "$m" 'select(.message == $m and .from == "w1")' | grep -c .)" 1 \
      || { echo "not carried as w1: $m"; cat "$T/inbox/"*.jsonl; return 1; }
  done
  ! grep -qs relay_refused "$SB/alerts.jsonl" || { echo "a send was refused"; return 1; }
  rm -rf "$T"
}

test_sandbox_relay_up_is_capped_per_hour_and_an_oversized_outbox_never_wedges() {
  _sbx || return 1
  local id root i
  id="$(_new --agent w1)" || return 1
  _agent_in "$id" || return 1
  root="$T/fake/fake-$id/root/cel"
  # A line too long to ever carry up sits first in the outbox.
  mkdir -p "$root/outbox"
  python3 -c 'import json; print(json.dumps({"id": "1", "to": "boss", "kind": "status", "message": "x" * 400000}))' >"$root/outbox/demo.jsonl"
  for i in 1 2 3 4; do
    _cel sandbox exec "$id" --workdir /cel -- ./bin/cel inbox send boss "n$i" >/dev/null || return 1
  done
  # The relay counts its hourly budget in util::now() / 3600, so a run that crosses the top of a clock hour is given a second
  # budget. Its clock is pinned to the middle of the current hour: a pinned clock does not advance, so the run stays in one hour.
  local hour_mid=$(( $(date +%s) / 3600 * 3600 + 1800 ))
  _life CEL_SANDBOX_RELAY_UP_PER_HOUR=2 CEL_SANDBOX_RELAY_OUTBOX_MAX=4096 CEL_SANDBOX_NOW="$hour_mid"
  _until "[ \"\$(_count_in '$T/inbox/demo.jsonl' n2)\" = 1 ]" || { kill "$LIFE"; return 1; }
  _until "grep -q '\"relay_budget\"' '$SB/alerts.jsonl'" || { kill "$LIFE"; return 1; }
  sleep 1
  kill "$LIFE"
  assert_eq "$(_count_in "$T/inbox/demo.jsonl" n1)$(_count_in "$T/inbox/demo.jsonl" n3)$(_count_in "$T/inbox/demo.jsonl" n4)" 100 \
    || { echo "the hourly budget was passed"; return 1; }
  grep -q '"outbox_over_limit"' "$SB/alerts.jsonl" || { echo "no alert for the oversized outbox"; return 1; }
  ! grep -q xxxxxxxxxx "$root/outbox/demo.jsonl" || { echo "the over-long line still blocks the outbox"; return 1; }
  rm -rf "$T"
}

# The window that looks back behind the down cursor stops where the sandbox
# was recorded: mail sent to the agent's name before then is not its own.
test_sandbox_relay_never_delivers_mail_from_before_the_sandbox_existed() {
  _sbx || return 1
  local id root made
  id="$(_new --agent w1)" || return 1
  root="$T/fake/fake-$id/root/cel"
  made="$(jq -r .created_at "$SB/receipts/$id.json")"
  mkdir -p "$T/inbox"
  printf '{"id":"%s","ts":"t","to":"w1","from":"boss","kind":"status","message":"before it","cwd":"/x","pane":""}\n' "$(( (made - 10) * 1000000000 ))" >>"$T/inbox/demo.jsonl"
  printf '{"id":"%s","ts":"t","to":"w1","from":"boss","kind":"status","message":"after it","cwd":"/x","pane":""}\n' "$(date +%s%N)" >>"$T/inbox/demo.jsonl"
  _life
  _until "[ \"\$(_count_in '$root/inbox/demo.jsonl' 'after it')\" = 1 ]" || { kill "$LIFE"; return 1; }
  sleep 1
  kill "$LIFE"
  assert_eq "$(_count_in "$root/inbox/demo.jsonl" 'before it')" 0 || { echo "mail from before the sandbox went down"; return 1; }
  rm -rf "$T"
}

test_sandbox_relay_down_delivers_an_older_id_appended_after_a_newer_one() {
  _sbx || return 1
  local id root now
  id="$(_new --agent w1)" || return 1
  root="$T/fake/fake-$id/root/cel"
  mkdir -p "$T/inbox"
  # The sandbox was recorded a minute ago, so both ids below are its own.
  jq -c '.created_at -= 60' "$SB/receipts/$id.json" >"$T/r" && mv "$T/r" "$SB/receipts/$id.json"
  now="$(date +%s%N)"
  _life
  # A bash writer took its id before the lock, or the clock stepped back:
  # the older id lands after the newer one.
  printf '{"id":"%s","ts":"t","to":"w1","from":"boss","kind":"status","message":"newer","cwd":"/x","pane":""}\n' "$((now - 20000000000))" >>"$T/inbox/demo.jsonl"
  _until "[ \"\$(_count_in '$root/inbox/demo.jsonl' newer)\" = 1 ]" || { kill "$LIFE"; return 1; }
  sleep 0.5
  printf '{"id":"%s","ts":"t","to":"w1","from":"boss","kind":"status","message":"older","cwd":"/x","pane":""}\n' "$((now - 30000000000))" >>"$T/inbox/demo.jsonl"
  _until "[ \"\$(_count_in '$root/inbox/demo.jsonl' older)\" = 1 ]" || { kill "$LIFE"; return 1; }
  sleep 1
  kill "$LIFE"
  assert_eq "$(_count_in "$root/inbox/demo.jsonl" newer)" 1 || return 1
  rm -rf "$T"
}

test_sandbox_relay_never_resends_a_message_the_host_pruned() {
  _sbx || return 1
  local id root c
  id="$(_new --agent w1)" || return 1
  _agent_in "$id" || return 1
  root="$T/fake/fake-$id/root/cel"
  _cel sandbox exec "$id" --workdir /cel -- ./bin/cel inbox send boss 'once only' >/dev/null || return 1
  cp "$root/outbox/demo.jsonl" "$T/outbox.copy"
  _life
  _until "[ \"\$(_count_in '$T/inbox/demo.jsonl' 'once only')\" = 1 ]" || { kill "$LIFE"; return 1; }
  _until "[ ! -s '$root/outbox/demo.jsonl' ]" || { kill "$LIFE"; return 1; }
  kill "$LIFE"; wait "$LIFE" 2>/dev/null || true
  # The host pruned it, and the relay's up cursor went back with the outbox
  # record still there: its sent set still knows the message.
  c="$SB/relay/$id.json"
  jq -e --arg v "$id/" '.up_sent | any(startswith($v))' "$c" >/dev/null || { echo "no sent via kept"; return 1; }
  jq -c '.up = ""' "$c" >"$T/c" && mv "$T/c" "$c"
  cp "$T/outbox.copy" "$root/outbox/demo.jsonl"
  jq -c 'select(.message != "once only")' "$T/inbox/demo.jsonl" >"$T/m" || true
  cat "$T/m" >"$T/inbox/demo.jsonl"
  _life
  _until "[ ! -s '$root/outbox/demo.jsonl' ]" || { kill "$LIFE"; return 1; }
  kill "$LIFE"
  assert_eq "$(_count_in "$T/inbox/demo.jsonl" 'once only')" 0 || { echo "a pruned message was sent again"; return 1; }
  rm -rf "$T"
}

test_sandbox_proxy_gives_each_sandbox_its_own_slots_and_audit_budget() {
  _sbx || return 1
  local tok id gport pport out i
  CEL_FAKE_GW_DELAY=2 _fake_gateway "$T/gport" "$T/seen"; _wait_file "$T/gport" || return 1
  gport="$(cat "$T/gport")"
  port_reserve pport || return 1
  # Pin each request and its later audit timestamp to the same minute.
  CEL_SANDBOX_NOW="$(date +%s)" CEL_GATEWAY_KEY=gw-secret CEL_SANDBOX_GATEWAY="http://127.0.0.1:$gport" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$pport" \
    "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-proxy 2>"$T/proxy.log" &
  out="$(_cel sandbox create --provider fake --owner alice --models m1 --max-requests 100 --max-tokens 10000000)" || return 1
  tok="$(jq -r .token <<<"$out")"; id="$(jq -r .id <<<"$out")"
  for i in $(seq 1 50); do grep -q listening "$T/proxy.log" && break; sleep 0.1; done
  # Six at once from one sandbox: four go, two are told it has four in flight.
  local -a pids=()
  for i in 1 2 3 4 5 6; do
    curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $tok" -H 'content-type: application/json' \
      -d '{"model":"m1","max_tokens":5}' "http://127.0.0.1:$pport/v1/messages" >>"$T/codes" &
    pids+=("$!")
  done
  wait "${pids[@]}"
  assert_eq "$(grep -c '^200$' "$T/codes") $(grep -c '^429$' "$T/codes")" "4 2" || { cat "$T/codes"; return 1; }
  # Its refusals are audited within its own budget, not a row each.
  for i in $(seq 1 30); do
    curl -s -o /dev/null -H "Authorization: Bearer $tok" -d '{"model":"nope"}' "http://127.0.0.1:$pport/v1/messages"
  done
  # Force a calendar boundary in a replay of this sandbox's valid audit
  # rows. Forward rows deliberately have no reason.
  jq -nc --arg id "$id" '{sandbox:$id,decision:"forward",ts:59},
    (range(30) | {sandbox:$id,decision:"refused",reason:"not allowed",ts:(if . < 15 then 59 else 60 end)})' > "$T/replay"
  _sandbox_audit_budget "$id" "$T/replay" || { echo 'two legal minutes counted as one'; return 1; }
  _sandbox_audit_budget "$id" "$SB/audit.jsonl" || return 1
  rm -rf "$T"
}

_sandbox_audit_budget() {
  jq -se --arg id "$1" '
    map(select(.sandbox == $id and .decision == "refused" and ((.reason // "") | test("not allowed"))))
    | length > 0 and (group_by(.ts / 60 | floor) | all(length <= 20))' "$2" >/dev/null
}

test_sandbox_collect_pushes_the_checked_branch_and_opens_its_pr_with_the_hosts_tools() {
  _sbx || return 1
  local id out ws="$T/ws" rc
  # A workspace whose repo `widget` is on GitHub; its origin here is a bare repo.
  mkdir -p "$ws/repos"
  printf 'name: forgetest\nrepos:\n  - name: widget\n    url: git@github.com:acme/widget.git\n' >"$ws/workspace.yaml"
  _repo "$ws/repos/widget" || return 1
  # A hardened host (safe.bareRepository=explicit) refuses a bare repository
  # found by looking around: the test names it with --git-dir on every git
  # call it makes there, and every git the host's tools run in this test is
  # told the same through the environment (command-line scope, above any
  # system or global setting).
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all
  _origin() { git --git-dir="$T/origin.git" "$@"; }
  git init -q --bare "$T/origin.git" && git -C "$ws/repos/widget" remote add origin "$T/origin.git" \
    && git -C "$ws/repos/widget" push -q origin main || return 1
  # The forge: gh, recorded.
  mkdir -p "$T/bin"
  cat >"$T/bin/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$T/gh.log"
case "\$1 \$2" in
  "pr create") echo "https://github.com/acme/widget/pull/12" ;;
  "pr list") echo "[]" ;;
  "pr view") cat "$CEL_ROOT/tests/fixtures/forge/github/pr-view.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
SH
  chmod +x "$T/bin/gh"
  export CEL_FORGE_GH="$T/bin/gh"
  id="$(_new)"
  # The sandbox's work: a branch of main, bundled.
  git clone -q "$ws/repos/widget" "$T/w" && git -C "$T/w" checkout -qb docs-fix \
    && mkdir -p "$T/w/docs" && printf 'doc\n' >"$T/w/docs/a.md" && git -C "$T/w" add docs \
    && git -C "$T/w" commit -qm docs && git -C "$T/w" bundle create -q "$T/b.bundle" main..docs-fix || return 1
  _cel sandbox put "$id" "$T/b.bundle" /cel/out/branch.bundle >/dev/null || return 1
  # A bundle that fails a check pushes nothing and opens nothing.
  rc=0; _cel sandbox collect "$id" --repo "$ws/repos/widget" --branch docs-fix --base main --allow 'src/**' \
    --pr --forge-repo widget --title 'Docs fix' >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1 || return 1
  [ ! -s "$T/gh.log" ] || { echo "a refused bundle reached the forge"; return 1; }
  ! _origin rev-parse -q --verify refs/heads/docs-fix >/dev/null || { echo "a refused bundle was pushed"; return 1; }
  # A good one: checked, pushed with the host's git, its PR opened with cel pr open.
  out="$(_cel sandbox collect "$id" --repo "$ws/repos/widget" --branch docs-fix --base main --allow 'docs/**' \
    --pr --forge-repo widget --title 'Docs fix')" || { echo "collect failed: $out"; cat "$T/gh.log" 2>/dev/null; return 1; }
  assert_eq "$(_origin rev-parse refs/heads/docs-fix)" "$(git -C "$T/w" rev-parse docs-fix)" || return 1
  assert_eq "$(jq -r '.pr.number' <<<"$out")" 12 || return 1
  grep -q '^pr create --repo acme/widget --head docs-fix --base main --title Docs fix --body-file ' "$T/gh.log" \
    || { echo "gh was not asked for the PR:"; cat "$T/gh.log"; return 1; }
  # The branch is the receipt's: a sandbox made for one branch gives no other.
  local id2; id2="$(_new --agent w9 --branch docs-fix)" || return 1
  _cel sandbox put "$id2" "$T/b.bundle" /cel/out/branch.bundle >/dev/null || return 1
  rc=0; out="$(_cel sandbox collect "$id2" --repo "$ws/repos/widget" --branch other --base main --allow 'docs/**' 2>&1)" || rc=$?
  assert_eq "$rc" 1 || return 1
  assert_contains "$out" "works on docs-fix, not other" || return 1
  unset CEL_FORGE_GH GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
  rm -rf "$T"
}

test_sandbox_collect_a_later_round_on_an_open_branch_updates_its_pr_and_opens_no_second() {
  _sbx || return 1
  local id out n ws="$T/ws"
  mkdir -p "$ws/repos"
  printf 'name: forgetest\nrepos:\n  - name: widget\n    url: git@github.com:acme/widget.git\n' >"$ws/workspace.yaml"
  _repo "$ws/repos/widget" || return 1
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all
  _origin() { git --git-dir="$T/origin.git" "$@"; }
  git init -q --bare "$T/origin.git" && git -C "$ws/repos/widget" remote add origin "$T/origin.git" \
    && git -C "$ws/repos/widget" push -q origin main || return 1
  # The forge: gh, recorded. Once a PR is opened, its branch lists it.
  mkdir -p "$T/bin"
  cat >"$T/bin/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$T/gh.log"
case "\$1 \$2" in
  "pr create") touch "$T/opened"; echo "https://github.com/acme/widget/pull/12" ;;
  "pr view") cat "$CEL_ROOT/tests/fixtures/forge/github/pr-view.json" ;;
  "pr list") if [ -e "$T/opened" ]; then printf '[%s]\n' "\$(cat "$CEL_ROOT/tests/fixtures/forge/github/pr-view.json")"; else echo '[]'; fi ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
SH
  chmod +x "$T/bin/gh"
  export CEL_FORGE_GH="$T/bin/gh"
  id="$(_new)"
  git clone -q "$ws/repos/widget" "$T/w" && git -C "$T/w" checkout -qb docs-fix \
    && mkdir -p "$T/w/docs" && printf 'doc\n' >"$T/w/docs/a.md" && git -C "$T/w" add docs \
    && git -C "$T/w" commit -qm docs && git -C "$T/w" bundle create -q "$T/b.bundle" main..docs-fix || return 1
  _cel sandbox put "$id" "$T/b.bundle" /cel/out/branch.bundle >/dev/null || return 1
  _cel sandbox collect "$id" --repo "$ws/repos/widget" --branch docs-fix --base main --allow 'docs/**' \
    --pr --forge-repo widget --title 'Docs fix' >/dev/null || { echo "round 1 failed"; cat "$T/gh.log"; return 1; }
  # round 2: one more commit on the same branch, brought out the same way
  printf 'more\n' >"$T/w/docs/b.md" && git -C "$T/w" add docs && git -C "$T/w" commit -qm more \
    && git -C "$T/w" bundle create -q "$T/b2.bundle" main..docs-fix || return 1
  _cel sandbox put "$id" "$T/b2.bundle" /cel/out/branch.bundle >/dev/null || return 1
  out="$(_cel sandbox collect "$id" --repo "$ws/repos/widget" --branch docs-fix --base main --allow 'docs/**' \
    --pr --forge-repo widget --title 'Docs fix')" || { echo "round 2 failed: $out"; cat "$T/gh.log"; return 1; }
  assert_eq "$(jq -r '.pr.number' <<<"$out")" 12 || return 1
  assert_eq "$(_origin rev-parse refs/heads/docs-fix)" "$(git -C "$T/w" rev-parse docs-fix)" || return 1
  n="$(grep -c '^pr create ' "$T/gh.log")"
  assert_eq "$n" 1 || { echo "a second PR was opened:"; cat "$T/gh.log"; return 1; }
  unset CEL_FORGE_GH GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
  rm -rf "$T"
}

# THE AGENT LIST SHOWS A TURN'S END: a sandboxed agent's Rex window reads the
# turn its sandbox reports. A turn that ended on an error shows as error, with
# its message and the time it ended (the hook's ts, not when this host saw it),
# never as working; a sandbox whose turn is not seen yet shows as unknown.
test_sandbox_agent_list_shows_a_turn_that_ended_on_an_error_not_as_working() {
  _sbx || return 1
  local id ended out row old_path="$PATH"
  id="$(_cel sandbox create --provider fake --owner w1 --workspace demo --purpose agent --agent w1 2>"$T/err" | jq -r .id)" \
    || { echo "create failed: $(cat "$T/err")"; rm -rf "$T"; return 1; }
  [ -n "$id" ] && [ "$id" != null ] || { echo "create gave no id"; rm -rf "$T"; return 1; }
  # Its Rex window, as lib/rex.sh records it: this test's own process stands in
  # for the live terminal, and herdr has no agents.
  mkdir -p "$T/rex" "$T/herdr"
  cat >"$T/herdr/herdr" <<'SH'
#!/bin/bash
[ "$*" = 'agent list' ] || exit 1
printf '{"result":{"agents":[]}}'
SH
  chmod +x "$T/herdr/herdr"
  jq -n --arg sb "$id" --arg start "$(awk '{print $22}' "/proc/$$/stat")" --argjson pid "$$" \
    '{name: "w1", agent: "pi", cwd: "/tmp", role: "solo", workspace: "/tmp", repo: "", pr: "",
      pane_id: "rex/s1/b1", backend: "rex", rex_session: "s1", rex_block: "b1", rex_scope: "session",
      pid: $pid, pid_start: $start, agent_status: "working", sandbox: $sb}' >"$T/rex/w1.json"
  export CEL_REX_STATE="$T/rex" PATH="$T/herdr:$PATH"
  # The turn its sandbox reports, as the relay brings it into the receipt: it
  # ended at `ended`, and this host first saw it 90 seconds later.
  ended=1797000000
  _set_turn() { jq "$@" "$SB/receipts/$id.json" >"$SB/receipts/$id.json.t" && mv "$SB/receipts/$id.json.t" "$SB/receipts/$id.json"; }
  _set_turn --argjson e "$ended" '.session = {agent_status: "error", ts: $e, error: "Connection error.", seen_at: ($e + 90)}' \
    || { echo "the receipt was not written"; PATH="$old_path"; unset CEL_REX_STATE; rm -rf "$T"; return 1; }
  out="$("$CEL_ROOT/bin/cel" agent list --json 2>&1)" || { echo "$out"; PATH="$old_path"; unset CEL_REX_STATE; rm -rf "$T"; return 1; }
  row="$(jq -c '.result.agents[] | select(.name == "w1")' <<<"$out")"
  assert_eq "$(jq -r .agent_status <<<"$row")" error || { echo "the row: $row"; PATH="$old_path"; unset CEL_REX_STATE; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r .agent_error.message <<<"$row")" "Connection error." || { echo "the row: $row"; PATH="$old_path"; unset CEL_REX_STATE; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r .agent_error.since <<<"$row")" "$ended" || { echo "the row: $row"; PATH="$old_path"; unset CEL_REX_STATE; rm -rf "$T"; return 1; }
  out="$("$CEL_ROOT/bin/cel" agent list 2>&1)" || { echo "$out"; PATH="$old_path"; unset CEL_REX_STATE; rm -rf "$T"; return 1; }
  assert_contains "$out" "error since $(date -u -d "@$ended" +%Y-%m-%dT%H:%M:%SZ): Connection error." \
    || { echo "the table: $out"; PATH="$old_path"; unset CEL_REX_STATE; rm -rf "$T"; return 1; }
  # A new turn, then an idle one: the list follows them, and no error stays.
  _set_turn --argjson e "$ended" '.session = {agent_status: "working", ts: ($e + 60), seen_at: ($e + 60)}' || return 1
  row="$("$CEL_ROOT/bin/cel" agent list --json | jq -c '.result.agents[] | select(.name == "w1")')"
  assert_eq "$(jq -r .agent_status <<<"$row")" working || { echo "the row: $row"; PATH="$old_path"; unset CEL_REX_STATE; rm -rf "$T"; return 1; }
  _set_turn --argjson e "$ended" '.session = {agent_status: "idle", ts: ($e + 120), seen_at: ($e + 120)}' || return 1
  row="$("$CEL_ROOT/bin/cel" agent list --json | jq -c '.result.agents[] | select(.name == "w1")')"
  assert_eq "$(jq -r .agent_status <<<"$row")" idle || { echo "the row: $row"; PATH="$old_path"; unset CEL_REX_STATE; rm -rf "$T"; return 1; }
  assert_eq "$(jq -c 'has("agent_error")' <<<"$row")" false || { echo "the row: $row"; PATH="$old_path"; unset CEL_REX_STATE; rm -rf "$T"; return 1; }
  # A sandbox whose turn is not seen yet is unknown, not the working its launch recorded.
  _set_turn 'del(.session)' || return 1
  row="$("$CEL_ROOT/bin/cel" agent list --json | jq -c '.result.agents[] | select(.name == "w1")')"
  assert_eq "$(jq -r .agent_status <<<"$row")" unknown || { echo "the row: $row"; PATH="$old_path"; unset CEL_REX_STATE; rm -rf "$T"; return 1; }
  PATH="$old_path"; unset CEL_REX_STATE
  rm -rf "$T"
}
