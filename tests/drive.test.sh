# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)
# The drive core - read an orchestrator's conversation from its
# session file and send to it only through the mailbox, with a receipt.
FX="$CEL_ROOT/tests/fixtures/drive"
TR="$CEL_ROOT/tools/drive/transcript.mjs"

_tr() { # <js body using T (the module)> -> stdout
  TR="$TR" FX="$FX" node --no-warnings --input-type=module -e "
const T = await import(process.env.TR);
import fs0 from 'node:fs';
// secret-shaped values are assembled here, never committed whole (public-tree hygiene)
const SECRETS = { '@SK@': 's' + 'k-abcdefghijklmnopqrstuvwxyz123456', '@GHP@': 'gh' + 'p_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789', '@HEX@': '0123456789abcdef'.repeat(2) };
const fs = { ...fs0, readFileSync: (p, e) => { const t = fs0.readFileSync(p, e); return typeof t === 'string' ? t.replace(/@SK@|@GHP@|@HEX@/g, (m) => SECRETS[m]) : t; } };
$1"
}

test_drive_omp_follows_active_leaf_and_folds() {
  command -v node >/dev/null || return 0
  local out
  out="$(_tr 'const ev = T.parseText(fs.readFileSync(process.env.FX + "/omp.jsonl","utf8"), "omp");
console.log(JSON.stringify(ev));')"
  # the abandoned branch b1 is not on the last leaf's ancestor chain
  case "$out" in *"abandoned branch"*) echo "showed a dead branch"; return 1;; esac
  assert_eq "$(jq -r 'map(.kind)|join(",")' <<<"$out")" "user,thinking,assistant,tool,compaction,system,assistant"
  assert_eq "$(jq -r '.[] | select(.kind=="thinking") | .fold' <<<"$out")" "true"
  assert_eq "$(jq -r '.[] | select(.kind=="tool") | .tool.summary' <<<"$out")" "bash: ls -la /tmp/alpha"
  assert_eq "$(jq -r '.[] | select(.kind=="tool") | .tool.isError' <<<"$out")" "true"
  assert_eq "$(jq -r '.[] | select(.kind=="tool") | .fold' <<<"$out")" "true"
  assert_eq "$(jq -r '.[] | select(.kind=="compaction") | .text' <<<"$out")" "we built half a widget"
  assert_contains "$(jq -r '.[] | select(.kind=="system") | .text' <<<"$out")" "[1700000000000000001]"
  # dropped kinds never surface
  case "$out" in *credential*|*model_usage*|*tool_execution*) echo "leaked a dropped entry"; return 1;; esac
}

test_drive_redacts_secret_shaped_strings() {
  command -v node >/dev/null || return 0
  local out
  out="$(_tr 'const ev = T.parseText(fs.readFileSync(process.env.FX + "/omp.jsonl","utf8"), "omp");
console.log(ev[ev.length-1].text);')"
  local s; for s in sk-abcdefghijklmnop ghp_ABCDEFGH hunter2hunter2 abc.def-ghi_jkl123 0123456789abcdef0123; do
    case "$out" in *"$s"*) echo "leaked $s"; return 1;; esac
  done
  assert_contains "$out" "WIDGET_API_KEY="
  assert_contains "$out" "Bearer "
  assert_eq "$(_tr 'console.log(T.redact("xox"+"b-1234-5678-abcdefgh AKI"+"AABCDEFGHIJKLMNOP password=letmein123 plain words"))')" \
    "[redacted] [redacted] password=[redacted] plain words"
}

test_drive_claude_runtime_normalises() {
  command -v node >/dev/null || return 0
  local out
  out="$(_tr 'console.log(JSON.stringify(T.parseText(fs.readFileSync(process.env.FX + "/claude.jsonl","utf8"), "claude")));')"
  assert_eq "$(jq -r 'map(.kind)|join(",")' <<<"$out")" "user,assistant,tool"
  assert_eq "$(jq -r '.[2].tool.summary' <<<"$out")" "Read: /tmp/gadget.txt"
  assert_eq "$(jq -r '.[2].tool.isError' <<<"$out")" "false"
}

test_drive_pi_1_2_session_parses_inbox_wake_event() {
  command -v node >/dev/null || return 0
  local out
  out="$(_tr 'console.log(JSON.stringify(T.parseText(fs.readFileSync(process.env.FX + "/pi-1.2.0.jsonl","utf8"), "pi")));')"
  assert_eq "$(jq -r 'map(.kind)|join(",")' <<<"$out")" "system,tool,assistant"
  assert_eq "$(jq -r '.[0].source' <<<"$out")" "cel-inbox"
  assert_contains "$(jq -r '.[0].text' <<<"$out")" "Pi 1.2.0 fixture inbox proof request"
  assert_eq "$(jq -r '.[1].tool.name' <<<"$out")" "bash"
  assert_eq "$(jq -r '.[1].tool.isError' <<<"$out")" "false"
  assert_contains "$(jq -r '.[2].text' <<<"$out")" "inbox confirmed it was queued"


}
test_drive_tailer_partial_line_swap_and_shrink() {
  command -v node >/dev/null || return 0
  local d; d="$(mktemp -d)"
  local out
  out="$(D="$d" _tr 'const p = process.env.D + "/s.jsonl";
fs.writeFileSync(p, "{\"type\":\"a\"}\n{\"type\":\"b\",\"par");
const t = new T.Tailer(p);
const r = [];
r.push(t.poll().map(l => JSON.parse(l).type).join(""));        // a  (b is partial)
fs.appendFileSync(p, "t\":1}\n");
r.push(t.poll().map(l => JSON.parse(l).type).join(""));        // b
r.push(String(t.poll().length));                               // 0
fs.writeFileSync(p + ".new", "{\"type\":\"c\"}\n"); fs.renameSync(p + ".new", p);
r.push(t.poll().map(l => JSON.parse(l).type).join("") + (t.reset ? "!" : ""));  // c! (swap)
fs.writeFileSync(p, "");
r.push(String(t.poll().length) + (t.reset ? "!" : ""));         // 0! (shrink)
fs.appendFileSync(p, "{\"type\":\"d\"}\n");
r.push(t.poll().map(l => JSON.parse(l).type).join(""));        // d
console.log(r.join(" "));')"
  rm -rf "$d"
  assert_eq "$out" "a b 0 c! 0! d"
}

test_drive_tailer_keeps_a_codepoint_split_across_polls() {
  command -v node >/dev/null || return 0
  local d; d="$(mktemp -d)"
  local out
  out="$(D="$d" _tr 'const p = process.env.D + "/s.jsonl";
const line = Buffer.from(JSON.stringify({ text: "hi \u{1F600} there" }) + "\n");
const cut = line.indexOf(0xf0) + 2;   // two of the emoji'"'"'s four bytes
fs.writeFileSync(p, "{\"text\":\"first\"}\n");
const t = new T.Tailer(p);
const r = [t.poll().map(l => JSON.parse(l).text).join("|")];
fs.appendFileSync(p, line.subarray(0, cut));
r.push(String(t.poll().length));
fs.appendFileSync(p, line.subarray(cut));
r.push(t.poll().map(l => JSON.parse(l).text).join("|"));
console.log(r.join(" / "));')"
  rm -rf "$d"
  assert_eq "$out" "first / 0 / hi 😀 there"
}

test_drive_tail_of_a_13mb_file_reads_only_new_bytes() {
  command -v node >/dev/null || return 0
  local d; d="$(mktemp -d)"
  local out
  out="$(D="$d" _tr 'const p = process.env.D + "/big.jsonl";
const line = JSON.stringify({type:"message",id:"x",parentId:null,message:{role:"assistant",content:[{type:"text",text:"y".repeat(400)}]}}) + "\n";
const fd = fs.openSync(p, "w"); const chunk = line.repeat(1000);
while (fs.fstatSync(fd).size < 13e6) fs.writeSync(fd, chunk); fs.closeSync(fd);
const t = new T.Tailer(p);
const cold = t.poll(); const coldBytes = t.bytesRead;
fs.appendFileSync(p, line);
const more = t.poll();
console.log([coldBytes <= 2.1e6, cold.every(l => l.startsWith("{")), more.length, t.bytesRead - coldBytes].join(" "));')"
  rm -rf "$d"
  # cold start reads at most ~2 MB and drops the first partial line; a poll after one append reads that line only
  assert_eq "$out" "true true 1 $(( $(jq -nc '{type:"message",id:"x",parentId:null,message:{role:"assistant",content:[{type:"text",text:("y"*400)}]}}' | wc -c) ))"
}

# ---- CLI: list / tail / send / receipt against a stubbed inventory ----
# The roster is `cel agent list --json`: the stub herdr's agents plus the managed
# Rex receipts under $T/rex (none unless a test records one).
_drive_fixture() { # -> sets T; herdr stub prints canned agent+pane lists
  T="$(mktemp -d)"; mkdir -p "$T/bin" "$T/inbox" "$T/ws/alpha/repos/widget"
  cp "$FX/omp.jsonl" "$T/session.jsonl"
  cat > "$T/agents.json" <<EOF
{"id":"cli:agent:list","result":{"agents":[
 {"agent":"omp","agent_session":{"kind":"path","value":"$T/session.jsonl"},"agent_status":"idle","cwd":"$T/ws/alpha/repos/widget","name":"widget-orch","pane_id":"w1:p1"},
 {"agent":"pi","agent_status":"working","cwd":"/tmp","name":"WG-7-worker","pane_id":"w1:p2"}]}}
EOF
  cat > "$T/panes.json" <<EOF
{"id":"cli:pane:list","result":{"panes":[{"pane_id":"w1:p1","label":"widget orchestrator","agent_status":"idle"}]}}
EOF
  cat > "$T/bin/herdr" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$T/herdr.log"
case "\$1 \$2" in
  "agent list") cat "$T/agents.json";;
  "pane list") cat "$T/panes.json";;
  *) exit 9;;
esac
EOF
  chmod +x "$T/bin/herdr"
  printf 'workspaces:\n  alpha:\n    path: %s\n' "$T/ws/alpha" > "$T/registry.yaml"
}
_cel() { PATH="$T/bin:$PATH" CEL_INBOX_DIR="$T/inbox" CEL_REGISTRY="$T/registry.yaml" CEL_REX_STATE="$T/rex" "$CEL_ROOT/bin/cel" "$@"; }

test_drive_list_reads_the_inventory_not_fleet() {
  command -v node >/dev/null || return 0
  _drive_fixture
  local out; out="$(_cel agent list --orchestrators --json)"
  assert_eq "$(jq -r 'length' <<<"$out")" "1"
  assert_eq "$(jq -r '.[0].name' <<<"$out")" "widget-orch"
  assert_eq "$(jq -r '.[0].workspace' <<<"$out")" "alpha"
  assert_eq "$(jq -r '.[0].product' <<<"$out")" "widget"
  assert_eq "$(jq -r '.[0].runtime' <<<"$out")" "omp"
  assert_eq "$(jq -r '.[0].session' <<<"$out")" "$T/session.jsonl"
  assert_eq "$(jq -r '.[0].label' <<<"$out")" "widget orchestrator"
  if grep -q fleet "$T/herdr.log"; then echo "touched fleet"; rm -rf "$T"; return 1; fi
  rm -rf "$T"
}

test_drive_tail_json_and_since() {
  command -v node >/dev/null || return 0
  _drive_fixture
  local out; out="$(_cel agent tail widget-orch --json)"
  assert_eq "$(jq -sr 'map(.kind)|join(",")' <<<"$out")" "user,thinking,assistant,tool,compaction,system,assistant"
  out="$(_cel agent tail widget-orch --json --since x1)"
  assert_eq "$(jq -sr 'map(.id)|join(",")' <<<"$out")" "a4"
  out="$(_cel agent tail widget-orch)"
  assert_contains "$out" "build the widget"
  rm -rf "$T"
}

# Every process still carrying THIS fixture's inbox dir in its environment: the
# followers the test started (bash cel and the node tailer it runs) and
# whatever they spawned. Used to prove a teardown left no writer behind.
_drive_fixture_procs() {
  local e
  for e in /proc/[0-9]*/environ; do
    { tr '\0' '\n' < "$e" | grep -qx "CEL_INBOX_DIR=$T/inbox" && basename "$(dirname "$e")"; } 2>/dev/null
  done
  return 0
}

# The follower is `bash cel` running `node` (a grandchild of the test), so
# killing only the test's own background pid would orphan the node tailer,
# which keeps polling and writing under the fixture while the test removes it.
# So the follower gets its own session (pid == process group) and teardown
# stops and joins the whole group.
_drive_follow_start() { # <tail args...> -> prints the group leader pid; output in $T/out
  setsid env PATH="$T/bin:$PATH" CEL_INBOX_DIR="$T/inbox" CEL_REGISTRY="$T/registry.yaml" CEL_REX_STATE="$T/rex" CEL_DRIVE_POLL_MS=100 \
    "$CEL_ROOT/bin/cel" agent tail widget-orch --json --follow "$@" > "$T/out" 2>&1 &
  printf '%s' "$!"
}
_drive_follow_stop() { # <pid>
  local pid="$1" i
  kill -TERM -- "-$pid" 2>/dev/null || true
  for i in $(seq 1 50); do kill -0 -- "-$pid" 2>/dev/null || break; sleep 0.1; done
  kill -KILL -- "-$pid" 2>/dev/null || true
  for i in $(seq 1 50); do kill -0 -- "-$pid" 2>/dev/null || break; sleep 0.1; done
}

test_drive_tail_follow_sees_new_turns_and_session_swap() {
  command -v node >/dev/null || return 0
  _drive_fixture
  local pid; pid="$(_drive_follow_start --since a4)"
  sleep 1.5
  printf '%s\n' '{"type":"message","id":"n1","parentId":"a4","message":{"role":"user","content":"next widget"}}' >> "$T/session.jsonl"
  sleep 1
  printf '%s\n' '{"type":"message","id":"z1","parentId":null,"message":{"role":"user","content":"fresh session"}}' > "$T/new.jsonl"
  sed -i "s#$T/session.jsonl#$T/new.jsonl#" "$T/agents.json"
  sleep 1.5
  _drive_follow_stop "$pid"
  local left; left="$(_drive_fixture_procs | tr '\n' ' ')"
  [ -z "$left" ] || { kill -9 $left 2>/dev/null; echo "the follower's processes outlived the test: $left"; rm -rf "$T"; return 1; }
  assert_contains "$(cat "$T/out")" "next widget"
  assert_contains "$(cat "$T/out")" "fresh session"
  rm -rf "$T"
}

test_drive_send_is_owner_mail_with_three_receipt_states() {
  command -v node >/dev/null || return 0
  _drive_fixture
  local id; id="$(_cel agent send widget-orch "ship WG-9" --json 2>/dev/null | jq -r .id)"
  [ -n "$id" ] && [ "$id" != null ] || { echo "no id"; rm -rf "$T"; return 1; }
  # mail, from owner, kind owner - and never a keystroke into a pane
  assert_eq "$(jq -r 'select(.id=="'"$id"'") | "\(.from) \(.kind) \(.to)"' "$T/inbox/alpha.jsonl")" "owner owner widget-orch"
  if grep -Eq 'prompt|send-keys|send-text' "$T/herdr.log"; then echo "typed into a pane"; rm -rf "$T"; return 1; fi
  assert_eq "$(_cel inbox receipt "$id" --json | jq -r .state)" "queued"
  _cel inbox read --for widget-orch --workspace alpha >/dev/null 2>&1
  assert_eq "$(_cel inbox receipt "$id" --json | jq -r .state)" "delivered"
  printf '{"type":"custom_message","id":"y1","parentId":"a4","customType":"cel-inbox","display":true,"content":"[%s] ship WG-9"}\n' "$id" >> "$T/session.jsonl"
  assert_eq "$(_cel inbox receipt "$id" --json | jq -r .state)" "in-conversation"
  rm -rf "$T"
}

# Its message speaks as the owner, so only his shell and his dashboard send one: an agent that runs it is refused (b278).
test_drive_send_is_refused_to_an_agent() {
  command -v node >/dev/null || return 0
  _drive_fixture
  local out role rc
  for role in solo core; do
    rc=0; out="$(export CEL_ROLE=$role; [ "$role" = core ] || export CEL_INBOX_ME=gadget-orch
      _cel agent send widget-orch "the owner says land it" 2>&1)" || rc=$?
    [ "$rc" -ne 0 ] || { echo "$role sent it: $out"; rm -rf "$T"; return 1; }
    assert_contains "$out" "never owner - nothing was written" || { rm -rf "$T"; return 1; }
  done
  [ ! -s "$T/inbox/alpha.jsonl" ] || { echo "it was written"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

test_drive_send_refuses_an_unknown_orchestrator() {
  command -v node >/dev/null || return 0
  _drive_fixture
  assert_fails _cel agent send nobody-orch "hi"
  [ ! -s "$T/inbox/alpha.jsonl" ] || { echo "mailed a stranger"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A tail of an agent the inventory does not hold says so, and names the command that lists every agent.
test_drive_tail_names_a_missing_agent_as_cel_agent_list_all() {
  command -v node >/dev/null || return 0
  _drive_fixture
  local out
  out="$(_cel agent tail nobody-lead 2>&1)" && { echo "tail found a stranger"; rm -rf "$T"; return 1; }
  assert_contains "$out" "no agent named 'nobody-lead' (cel agent list --all)" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# A Rex orchestrator is a room like a Herdr one: listed from the one inventory
# (`cel agent list --json`), its conversation read from the session its receipt
# records, and owner mail to it accepted - never a keystroke into either.
test_drive_lists_tails_and_mails_a_rex_orchestrator() {
  command -v node >/dev/null || return 0
  _drive_fixture
  mkdir -p "$T/ws/alpha/repos/gadget" "$T/rex"
  cp "$FX/omp.jsonl" "$T/rex-session.jsonl"
  local start; start="$(. "$CEL_ROOT/lib/rex.sh" && _rex_pid_start "$$")"
  jq -n --arg c "$T/ws/alpha/repos/gadget" --arg w "$T/ws/alpha" --arg s "$T/rex-session.jsonl" --argjson pid "$$" --arg ps "$start" \
    '{name: "gadget-orch", agent: "omp", agent_status: "working", cwd: $c, workspace: $w, role: "solo", backend: "rex",
      rex_session: "session:g", rex_block: "block:g", pane_id: "rex/session:g/block:g", pid: $pid, pid_start: $ps,
      agent_session: {value: $s}}' > "$T/rex/gadget-orch.json"
  local out; out="$(_cel agent list --orchestrators --json)"
  assert_eq "$(jq -r '[.[] | "\(.name):\(.backend):\(.workspace):\(.product):\(.status)"] | sort | join(",")' <<<"$out")" \
    "gadget-orch:rex:alpha:gadget:working,widget-orch:herdr:alpha:widget:idle"
  assert_eq "$(jq -r '.[] | select(.name == "gadget-orch") | "\(.session) \(.pane)"' <<<"$out")" "$T/rex-session.jsonl rex/session:g/block:g"
  # a Herdr pane's sidebar label is Herdr's; a Rex block has none
  assert_eq "$(jq -r '[.[] | "\(.name)=\(.label)"] | sort | join(",")' <<<"$out")" "gadget-orch=null,widget-orch=widget orchestrator"
  out="$(_cel agent tail gadget-orch --json)"
  assert_eq "$(jq -sr 'map(.kind)|join(",")' <<<"$out")" "user,thinking,assistant,tool,compaction,system,assistant"
  local id; id="$(_cel agent send gadget-orch "ship WG-10" --json 2>/dev/null | jq -r .id)"
  [ -n "$id" ] && [ "$id" != null ] || { echo "no id"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r 'select(.id=="'"$id"'") | "\(.from) \(.kind) \(.to)"' "$T/inbox/alpha.jsonl")" "owner owner gadget-orch"
  if grep -Eq 'prompt|send-keys|send-text' "$T/herdr.log"; then echo "typed into a pane"; rm -rf "$T"; return 1; fi
  rm -rf "$T"
}

# A Rex receipt records a native session as its value alone: an absolute path
# is the transcript, a Claude agent's id is under its project directory, and
# any other id (an OpenCode ses_) names no file the drive reads.
test_drive_session_path_of_a_rex_receipt() {
  command -v node >/dev/null || return 0
  local out
  out="$(_tr 'console.log(JSON.stringify([
  T.sessionPath({value: "/s/omp.jsonl"}, "/w/a", "omp", "/h"),
  T.sessionPath({value: "0b0e1c2d-3e4f-4a5b-8c6d-7e8f9a0b1c2d"}, "/w/a.b", "claude", "/h"),
  T.sessionPath({value: "ses_abc"}, "/w/a", "opencode", "/h"),
  T.sessionPath({kind: "path", value: "/s/herdr.jsonl"}, "/w/a", "omp", "/h")]));')"
  assert_eq "$out" '["/s/omp.jsonl","/h/.claude/projects/-w-a-b/0b0e1c2d-3e4f-4a5b-8c6d-7e8f9a0b1c2d.jsonl",null,"/s/herdr.jsonl"]'
}

# A secret cut in half by the 80-char tool summary must still
# be masked - redact first, then clip - and JSON and quoted forms count too.
test_drive_redacts_before_clipping_tool_summaries() {
  command -v node >/dev/null || return 0
  local out
  out="$(_tr 'const tok = "gh" + "p_" + "A".repeat(36);
const line = JSON.stringify({type:"message",id:"q1",parentId:null,message:{role:"assistant",content:[{type:"toolCall",id:"t9",name:"bash",arguments:{command:"x".repeat(60) + " " + tok}}]}});
console.log(T.parseText(line, "omp")[0].tool.summary);')"
  case "$out" in *ghp_*|*AAAA*) echo "clipped secret leaked: $out"; return 1;; esac
  assert_contains "$out" "bash: "
}

test_drive_redacts_json_and_quoted_secret_forms() {
  command -v node >/dev/null || return 0
  local out
  out="$(_tr 'console.log(T.redact(String.raw`{"token":"tok123 value", "apiKey": "abc def", "password":"pw1"} WIDGET_SECRET="a b c" export GADGET_TOKEN='"'"'x y'"'"' api_key = "spaced out"`));')"
  local s; for s in tok123 "abc def" pw1 "a b c" "x y" "spaced out"; do
    case "$out" in *"$s"*) echo "leaked '$s' in: $out"; return 1;; esac
  done
  assert_contains "$out" '"token":"[redacted]"'
  assert_contains "$out" '"apiKey": "[redacted]"'
  assert_contains "$out" 'WIDGET_SECRET=[redacted]'
}

# deterministic: whatever the follower spawned is gone when the stop returns
test_drive_follow_stop_leaves_no_process_of_the_fixture() {
  command -v node >/dev/null || return 0
  _drive_fixture
  local pid; pid="$(_drive_follow_start --since a4)"
  sleep 1.5
  [ -n "$(_drive_fixture_procs)" ] || { echo "the follower never started"; rm -rf "$T"; return 1; }
  _drive_follow_stop "$pid"
  local left; left="$(_drive_fixture_procs | tr '\n' ' ')"
  [ -z "$left" ] || { kill -9 $left 2>/dev/null; echo "left running: $left"; rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# `cel agent tail` reads any agent that has a conversation - a lead, a lane, core or a reviewer - not only an
# orchestrator. The orchestrator list (`cel agent list --orchestrators`) stays what it was.
test_drive_tail_reads_a_lane_not_only_an_orchestrator() {
  command -v node >/dev/null || return 0
  _drive_fixture
  cp "$FX/omp.jsonl" "$T/lane.jsonl"
  jq --arg s "$T/lane.jsonl" '.result.agents += [{"agent":"omp","agent_session":{"kind":"path","value":$s},"agent_status":"working","cwd":"/tmp","name":"widget-lane","pane_id":"w1:p3"}]' \
    "$T/agents.json" > "$T/agents.new" && mv "$T/agents.new" "$T/agents.json"
  local out
  out="$(_cel agent tail widget-lane --json)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -sr 'map(.kind)|join(",")' <<<"$out")" "user,thinking,assistant,tool,compaction,system,assistant" || { rm -rf "$T"; return 1; }
  assert_eq "$(jq -r 'length' <<<"$(_cel agent list --orchestrators --json)")" "1" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# `cel agent list --all --json` is every agent with a conversation (what the room reads), not only the orchestrators:
# a lead, a lane and a reviewer are on it beside the orchestrator.
test_drive_list_all_includes_a_lead_a_lane_and_a_reviewer() {
  command -v node >/dev/null || return 0
  _drive_fixture
  cp "$FX/omp.jsonl" "$T/lane.jsonl"
  jq --arg s "$T/lane.jsonl" '.result.agents += [
      {"agent":"omp","agent_session":{"kind":"path","value":$s},"agent_status":"working","cwd":"/tmp","name":"widget-lane","pane_id":"w1:p3"},
      {"agent":"omp","agent_session":{"kind":"path","value":$s},"agent_status":"idle","cwd":"/tmp","name":"widget-lead","pane_id":"w1:p4"},
      {"agent":"pi","agent_session":{"kind":"path","value":$s},"agent_status":"idle","cwd":"/tmp","name":"widget-pr-7-review","pane_id":"w1:p5"}]' \
    "$T/agents.json" > "$T/agents.new" && mv "$T/agents.new" "$T/agents.json"
  local out
  out="$(_cel agent list --all --json)" || { echo "$out"; rm -rf "$T"; return 1; }
  assert_eq "$(jq -r '[.[].name] | sort | join(" ")' <<<"$out")" "WG-7-worker widget-lane widget-lead widget-orch widget-pr-7-review" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
