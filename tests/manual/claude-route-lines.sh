#!/bin/bash
# Manual check (not in the suite): where an installed Claude Code sends a turn, with cel's launch --settings and with the
# owner's lines (b304). Two stand-ins on loopback stand for the door and for the owner's own gateway; the owner's file and
# a project file name the second one. Everything runs in a throwaway HOME with fixture values: no key, account or file of
# this box is read or written. Needs `claude` and python3.
#
#   /bin/bash tests/manual/claude-route-lines.sh            prints one line per case and a summary; exit 1 on a mismatch
#
# Cases: the launch's --settings beats an owner file and a project file that name another address (what cel's launch does
# from now on); an owner file that names the owner's gateway with omp/ models sends a turn there; the owner's lines as cel
# prints them send the same turn to the pool's own id on the box default pool. A turn is measured through `claude -p`. A title,
# a subagent and a compaction need an interactive session: this script does not run them, and says so.
set -uo pipefail
command -v claude >/dev/null || { echo "claude is not on PATH" >&2; exit 2; }
command -v python3 >/dev/null || { echo "python3 is not on PATH" >&2; exit 2; }

work="$(mktemp -d)"; chmod 700 "$work"
trap 'kill "${stub_a:-0}" "${stub_b:-0}" 2>/dev/null; rm -rf "$work"' EXIT
mkdir -p "$work/home/.claude" "$work/project/.claude"
printf '%s' "fixture-token-b304" >"$work/token"; chmod 600 "$work/token"

# THE STAND-IN: an Anthropic messages endpoint on loopback that logs each request (path, model, header names only) and answers a
# text turn, as a stream when asked for one. Its port goes to a file.
cat >"$work/standin.py" <<'PY'
import http.server, json, sys
log, portfile, name = sys.argv[1], sys.argv[2], sys.argv[3]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0) or 0) or 0)
        try: req = json.loads(body or b"{}")
        except ValueError: req = {}
        with open(log, "a") as f:
            f.write(json.dumps({"stand": name, "path": self.path, "model": req.get("model"),
                                "headers": sorted(k.lower() for k in self.headers.keys())}) + "\n")
        text = "ok"
        if req.get("stream"):
            ev = [("message_start", {"type": "message_start", "message": {"id": "m", "type": "message", "role": "assistant", "model": req.get("model"), "content": [], "stop_reason": None, "usage": {"input_tokens": 1, "output_tokens": 1}}}),
                  ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
                  ("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}),
                  ("content_block_stop", {"type": "content_block_stop", "index": 0}),
                  ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 1}}),
                  ("message_stop", {"type": "message_stop"})]
            out = "".join("event: %s\ndata: %s\n\n" % (e, json.dumps(d)) for e, d in ev).encode()
            self.send_response(200); self.send_header("content-type", "text/event-stream"); self.send_header("content-length", str(len(out))); self.end_headers(); self.wfile.write(out)
        else:
            out = json.dumps({"id": "m", "type": "message", "role": "assistant", "model": req.get("model"), "content": [{"type": "text", "text": text}], "stop_reason": "end_turn", "stop_sequence": None, "usage": {"input_tokens": 1, "output_tokens": 1}}).encode()
            self.send_response(200); self.send_header("content-type", "application/json"); self.send_header("content-length", str(len(out))); self.end_headers(); self.wfile.write(out)
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(portfile, "w").write(str(srv.server_port))
srv.serve_forever()
PY
python3 "$work/standin.py" "$work/a.jsonl" "$work/port-a" gateway >/dev/null 2>&1 & stub_a=$!
python3 "$work/standin.py" "$work/b.jsonl" "$work/port-b" door >/dev/null 2>&1 & stub_b=$!
for _ in $(seq 1 50); do [ -s "$work/port-a" ] && [ -s "$work/port-b" ] && break; sleep 0.1; done
url_a="http://127.0.0.1:$(cat "$work/port-a")"; url_b="http://127.0.0.1:$(cat "$work/port-b")"

# THE LAUNCH'S --settings, as cel writes it now (point 1): the address, an empty token and key, and the helper.
launch="$(jq -nc --arg base "$url_b" --arg helper "test -r '$work/token' && tr -d '\\n' < '$work/token'" '
  {env: {ANTHROPIC_BASE_URL: $base, ANTHROPIC_AUTH_TOKEN: "", ANTHROPIC_API_KEY: "", ANTHROPIC_MODEL: "work/claude-opus-5-6"}, apiKeyHelper: $helper}')"
# THE OWNER'S FILE, as he has it: the owner's gateway, a token of his, and omp/ models.
cat >"$work/home/.claude/settings.json" <<JSON
{"env": {"ANTHROPIC_BASE_URL": "$url_a", "ANTHROPIC_AUTH_TOKEN": "fixture-owner-token", "ANTHROPIC_MODEL": "omp/claude-opus-5-6"}}
JSON
# A PROJECT FILE that names a third address: it must lose to the launch.
printf '{"env": {"ANTHROPIC_BASE_URL": "http://127.0.0.1:9"}}\n' >"$work/project/.claude/settings.json"

fail=0
# Claude Code with an environment of its own: nothing the shell that runs this has set (an address, a key) reaches it.
claude_bin="$(command -v claude)"
_claude() {
  ( cd "$work/project" && env -i PATH="$PATH" HOME="$work/home" CLAUDE_CONFIG_DIR="$work/home/.claude" TMPDIR="$work" \
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1 timeout 120 "$claude_bin" -p "say ok" --dangerously-skip-permissions "$@" >/dev/null 2>&1 </dev/null )
}
turn() { # <label> <expected stand: door|gateway> [extra claude args...]
  local label="$1" want="$2"; shift 2
  : >"$work/a.jsonl"; : >"$work/b.jsonl"
  _claude "$@"
  local got=none
  if [ -s "$work/b.jsonl" ] && [ ! -s "$work/a.jsonl" ]; then got=door
  elif [ -s "$work/a.jsonl" ] && [ ! -s "$work/b.jsonl" ]; then got=gateway
  elif [ -s "$work/a.jsonl" ] && [ -s "$work/b.jsonl" ]; then got=both; fi
  if [ "$got" = "$want" ]; then echo "ok    $label: $got"; else echo "FAIL  $label: wanted $want, got $got"; fail=1; fi
}

# 1. cel's launch: its --settings wins over the owner's file and the project's.
turn "launch --settings beats owner and project files" door --settings "$launch"
rm -f "$work/project/.claude/settings.json" # it comes before the owner's file, which the cases below are about
# 2. no launch --settings: the owner's file sends the turn to the owner's gateway (what a hand-started Claude Code does today).
turn "owner file alone" gateway
# 3. the owner's lines as cel prints them, the box default pool 'work' given: the gateway with the pooled id, no omp/ prefix.
cat >"$work/home/.claude/settings.json" <<JSON
{"env": {"ANTHROPIC_BASE_URL": "$url_a", "ANTHROPIC_AUTH_TOKEN": "fixture-owner-token", "ANTHROPIC_MODEL": "work/claude-opus-5-6"}}
JSON
turn "owner lines on the box default pool" gateway
: >"$work/a.jsonl"
_claude
if grep -q '"model": "work/claude-opus-5-6"' "$work/a.jsonl" 2>/dev/null; then echo "ok    owner lines: the pooled id reached the gateway"
else echo "FAIL  owner lines: the pooled id did not reach the gateway"; fail=1; fi

echo "not run here: a title, a subagent and a compaction (they need an interactive session)"
exit "$fail"
