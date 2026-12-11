# shellcheck shell=bash
source "$CEL_ROOT/tests/lib/rt-fixture.sh"
rt_fixture_install  # `cel inbox` is the Rust runtime (lib/rt.sh)
test_claude_native_idle_watcher_identity_retry_and_cursor_contract() {
  python3 "$CEL_ROOT/tests/claude-idle.test.py"
}

# IN A SANDBOX (docs/sandboxes.md "Mail"): claude's hooks, written there by
# cel-agent (`cel hooks write claude`: the host's files, byte for byte, and a
# settings file), with cel-agent as its `cel` and the sandbox's own inbox,
# filled as the host's relay fills it (`relay-in`). A stand-in claude runs
# the hooks the settings name, as claude does, and owns the native peer
# socket. Mail to an idle claude wakes it once through that socket - never
# its terminal - and stays unread until its turn drains it; mail that comes
# in during a turn holds its Stop; the turn state and the wake are reported
# for the relay to bring up.
test_claude_inbox_wake_in_a_sandbox_is_written_by_cel_agent_and_wakes_an_idle_claude_once() {
  local SBX out f
  SBX="$(mktemp -d)"
  mkdir -p "$SBX/bin" "$SBX/inbox" "$SBX/outbox"
  cp "$XDG_DATA_HOME/cel/bin/current/cel-agent" "$SBX/bin/cel"
  cat > "$SBX/mail.sh" <<SH
#!/bin/bash
h="\$(mktemp -d)"
CEL_INBOX_DIR="\$h" "$CEL_ROOT/bin/cel" inbox send widget-orch "\$1" --workspace demo --from alpha-orch >/dev/null 2>&1
find "\$h" -name '*.jsonl' -exec cat {} + > "$SBX/batch.jsonl"
"$SBX/bin/cel" relay-in --dir "$SBX/inbox" --ws demo "$SBX/batch.jsonl" >/dev/null
rm -rf "\$h"
SH
  chmod +x "$SBX/mail.sh"
  out="$(env CEL_ROOT="$SBX" "$SBX/bin/cel" hooks write claude)" || { echo "cel hooks write claude failed: $out"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -c .args <<<"$out")" '["--settings","state/hooks/claude-settings.json"]' || { rm -rf "$SBX"; return 1; }
  for f in claude-idle-mail.py inbox-drain.sh inbox-stop.sh; do
    cmp -s "$SBX/state/hooks/$f" "$CEL_ROOT/tools/hooks/$f" || { echo "$f that cel-agent wrote is not tools/hooks/$f"; rm -rf "$SBX"; return 1; }
  done
  ! grep -q 'tools/hooks' "$SBX/state/hooks/claude-settings.json" || { echo "the settings name a host hook"; rm -rf "$SBX"; return 1; }
  out="$(env CEL_ROOT="$SBX" CEL_IN_SANDBOX=1 CEL_INBOX_DIR="$SBX/inbox" CEL_OUTBOX_DIR="$SBX/outbox" \
    CEL_INBOX_WS=demo CEL_INBOX_ME=widget-orch timeout 60 python3 - "$SBX/state/hooks/claude-settings.json" <<'PY'
import json, os, signal, socket, subprocess, sys, tempfile, time, uuid
sbx = os.environ["CEL_ROOT"]
settings = json.load(open(sys.argv[1]))
native = str(uuid.uuid4())
peer = os.path.join(sbx, "peer.sock")
server = socket.socket(socket.AF_UNIX)
server.bind(peer)
server.listen()
server.settimeout(20)
# launch.sh becomes the runtime (exec): its pid is the runtime's.
env = dict(os.environ, CEL_AGENT_PID=str(os.getpid()), CLAUDE_CODE_MESSAGING_SOCKET=peer,
           CLAUDE_CODE_MESSAGING_TOKEN="peer-token")
watchers = []
report = {}


def hook(event, **extra):
    payload = json.dumps({"session_id": native, "cwd": sbx, "hook_event_name": event,
                          "transcript_path": os.path.join(sbx, native + ".jsonl"), **extra})
    outs = []
    for group in settings["hooks"][event]:
        for h in group["hooks"]:
            # The payload is the hook's whole stdin before the hook starts. A
            # pipe written after the hook has exited fails with EPIPE, and the
            # synchronous inbox-drain.sh never reads its input, so it can exit
            # before the write; a file cannot race the hook's lifetime.
            with tempfile.TemporaryFile("w+") as stdin:
                stdin.write(payload)
                stdin.seek(0)
                p = subprocess.Popen(["sh", "-c", h["command"]], stdin=stdin, stdout=subprocess.PIPE,
                                     env=env, text=True, start_new_session=bool(h.get("async")))
            if h.get("async"):
                watchers.append(p)
            else:
                outs.append(p.stdout.read())
                p.wait()
    return "".join(outs)


def cel(*args):
    return subprocess.run([sbx + "/bin/cel", *args], capture_output=True, text=True, env=env).stdout


def session():
    for _ in range(50):
        try:
            return json.load(open(sbx + "/state/session.json"))
        except (FileNotFoundError, ValueError):
            time.sleep(0.1)
    return {}


try:
    hook("SessionStart", source="startup")
    time.sleep(1)
    report["start"] = session().get("agent_status")
    subprocess.run([sbx + "/mail.sh", "pick up WG-9 next"], check=True)
    conn, _ = server.accept()
    conn.settimeout(10)
    data = b""
    while data.count(b"\n") < 2:
        chunk = conn.recv(65536)
        if not chunk:
            break
        data += chunk
    report["frames"] = [json.loads(line) for line in data.splitlines()]
    report["unread_after_wake"] = cel("inbox", "count").strip()
    report["prompt"] = hook("UserPromptSubmit")
    time.sleep(1)  # its note is async, as on the host
    report["turn"] = session().get("agent_status")
    report["unread_after_turn"] = cel("inbox", "count").strip()
    subprocess.run([sbx + "/mail.sh", "and WG-10"], check=True)
    report["stop_with_mail"] = hook("Stop")
    report["after_held_stop"] = session().get("agent_status")
    report["stop_empty"] = hook("Stop")
    report["after_stop"] = session().get("agent_status")
    report["session"] = session().get("agent_session")
    report["native"] = native
    report["wake"] = json.load(open(sbx + "/state/wake.json"))
    report["pid"] = os.getpid()
finally:
    for w in watchers:
        try:
            os.killpg(w.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
print(json.dumps(report))
PY
)" || { echo "the stand-in claude failed: $out"; rm -rf "$SBX"; return 1; }
  # Started idle; one wake through the peer socket, as the runtime's own peer
  # message (its token first), and the mail still unread until the turn.
  assert_eq "$(jq -r .start <<<"$out")" idle || { echo "$out"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq '.frames | length' <<<"$out")" 2 || { echo "$out"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r '.frames[0].token' <<<"$out")" peer-token || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r '.frames[1].session_id == .native' <<<"$out")" true || { echo "$out"; rm -rf "$SBX"; return 1; }
  assert_contains "$(jq -r '.frames[1].message.content' <<<"$out")" "cel inbox read --for widget-orch --workspace demo" || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .unread_after_wake <<<"$out")" 1 || { echo "$out"; rm -rf "$SBX"; return 1; }
  # The turn drains it, once.
  assert_contains "$(jq -r .prompt <<<"$out")" "pick up WG-9 next" || { echo "$out"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .turn <<<"$out")" working || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .unread_after_turn <<<"$out")" 0 || { rm -rf "$SBX"; return 1; }
  # Mail during the turn holds its Stop; then the turn ends idle.
  assert_eq "$(jq -r '.stop_with_mail | fromjson | .decision' <<<"$out")" block || { echo "$out"; rm -rf "$SBX"; return 1; }
  assert_contains "$(jq -r .stop_with_mail <<<"$out")" "and WG-10" || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .after_held_stop <<<"$out")" working || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .stop_empty <<<"$out")" "" || { echo "$out"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r .after_stop <<<"$out")" idle || { rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r '.session == .native' <<<"$out")" true || { echo "$out"; rm -rf "$SBX"; return 1; }
  # It says it is watching, for the host's steward to see.
  assert_eq "$(jq -r .wake.state <<<"$out")" watching || { echo "$out"; rm -rf "$SBX"; return 1; }
  assert_eq "$(jq -r '.wake.pid == .pid' <<<"$out")" true || { echo "$out"; rm -rf "$SBX"; return 1; }
  rm -rf "$SBX"
}
