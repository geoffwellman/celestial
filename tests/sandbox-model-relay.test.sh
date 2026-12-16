# shellcheck shell=bash
# THE MODEL LINK, END TO END (docs/sandboxes.md "Model access"): an agent's
# model requests made inside a sandbox, to its own 127.0.0.1:8318, reach the
# host's model proxy through the lifecycle unit's link - `ssh -T` through
# Daytona's gateway running `cel relay` - with every byte unchanged.
#
# Daytona is tests/lib/fake_daytona.py on loopback. ssh is a stand-in that
# checks it was asked for no terminal and the relay alone, finds the
# sandbox by the token it was given (as the gateway does), and runs the real
# `cel relay` in that sandbox's folder, listening on a free port. The model
# proxy is a stand-in that records what reaches it and answers, streaming
# one answer as server-sent events spaced out in time. The lifecycle unit
# and cel-agent are this checkout's.
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/rt-fixture.sh"

_cel() { "$CEL_ROOT/bin/cel" "$@"; }
_wait() { # <seconds> <command...> - until the command succeeds
  local n="$1" i; shift
  for i in $(seq 1 $((n * 10))); do "$@" && return 0; sleep 0.1; done
  return 1
}
_link_state() { [ "$(_cel sandbox status "$1" | jq -r '.model_link.state // empty')" = "$2" ]; }
_listening() { python3 -c 'import socket,sys; socket.create_connection(("127.0.0.1",int(sys.argv[1])),1)' "$1" 2>/dev/null; }
# The relay of sandbox <id> listens, and RPORT is the port it said it took.
# The stand-in ssh gives it port 0, so the system picks a port no other
# listener holds: a port picked here and handed on can be taken by another
# process before the relay binds it, and then this test's requests reach
# that process. <n>: the nth relay the sandbox has had (default the first).
_relay_listens() { # <id> [n]
  local n="${2:-1}" said="$1 model link: cel relay: listening on 127.0.0.1:"
  _wait 10 bash -c '[ "$(grep -cF "$1" "$2")" -ge "$3" ]' _ "$said" "$T/life.log" "$n" || return 1
  RPORT="$(grep -F "$said" "$T/life.log" | sed -n "${n}p" | sed 's/.*://')"
  _wait 10 _listening "$RPORT"
}

_mr() { # -> T, SB, D, PPORT; fake Daytona, stand-in ssh and proxy, the lifecycle unit
  rt_fixture_install || return 1
  T="$(mktemp -d)"; SB="$XDG_DATA_HOME/cel/sandbox"; D="$T/daytona"
  mkdir -p "$D"
  export DOCKER_HOST="unix://$T/no-docker.sock" CEL_INBOX_DIR="$T/inbox"
  export FAKE_DAYTONA_KEY="dtn_test_key_$RANDOM$RANDOM" DAYTONA_API_KEY=""
  # The one key is the v0 key, which Daytona v2 takes too: this suite's sandboxes are made on v0, pinned there.
  export CEL_SANDBOX_DAYTONA_API=v0
  unset CEL_SANDBOX_FAKE_DIR CEL_SANDBOX_FAKE_FAIL CEL_SANDBOX_NOW CEL_SANDBOX_DEADLINE_SECS CEL_SANDBOX_DAYTONA_RETRIES
  python3 "$CEL_ROOT/tests/lib/fake_daytona.py" "$D" 2>"$T/fake.err" &
  _MR_PIDS="$!"
  _wait 10 test -s "$D/port" || { echo "the fake Daytona did not start"; cat "$T/fake.err"; return 1; }
  export DAYTONA_API_URL="http://127.0.0.1:$(cat "$D/port")"
  mkdir -p "$SB/keys" && chmod 700 "$SB/keys"
  ( umask 077; printf '# provider keys\nDAYTONA_API_KEY=%s\n' "$FAKE_DAYTONA_KEY" >"$SB/keys/lifecycle.env" )
  # The stand-in ssh: no terminal, no forwarding, the relay alone; then
  # `cel relay` in the sandbox the token names.
  cat >"$T/ssh" <<EOF
#!/bin/bash
printf '%s\n' "\$@" >>"$T/ssh.argv"
dest="" tty=""
for a in "\$@"; do
  case "\$a" in -t|-T) tty="\$a" ;; -L|-R|-D|-A) exit 97 ;; *@127.0.0.1) dest="\$a" ;; esac
done
[ "\$tty" = -T ] || exit 98
[ "\${!#}" = "cd '/cel' && exec './bin/cel' 'relay'" ] || exit 99
[ ! -e "$T/outage" ] || exit 75
sid="\$(jq -r --arg t "\${dest%@*}" 'select(.token == \$t) | .sandbox' "$D/access-tokens.log" | tail -1)"
if [ -e "$T/flood-all" ] || [ -e "$T/flood-\$sid" ]; then exec python3 "$T/flood.py"; fi
cd "$D/sb/\$sid/root/cel" || exit 96
echo \$\$ >"$T/relay.pid"
CEL_ROOT="$D/sb/\$sid/root/cel" CEL_RELAY_LISTEN=127.0.0.1:0 exec ./bin/cel relay
EOF
  chmod +x "$T/ssh"
  # A hostile sandbox side: hello, then streams opened and reset, forever.
  cat >"$T/flood.py" <<'PY'
import struct, sys
o = sys.stdout.buffer
o.write(b"CELMUX1\n")
i = 1
while True:
    o.write(struct.pack(">IBI", i, 1, 0) + struct.pack(">IBI", i, 4, 0))
    i += 1
    if i % 512 == 0:
        o.flush()
PY
  # The stand-in proxy: each request recorded whole; a streamed answer sent
  # as four events 0.6 s apart.
  python3 - "$T/pport" "$T/seen.jsonl" <<'PY' 2>"$T/stub.err" &
import http.server, json, sys, time
port_file, seen = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        with open(seen, "a") as f:
            f.write(json.dumps({"path": self.path, "authorization": self.headers.get("authorization"),
                                "x_api_key": self.headers.get("x-api-key"), "body": body.decode()}) + "\n")
        req = json.loads(body)
        if req.get("stream"):
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("transfer-encoding", "chunked")
            self.end_headers()
            for i in range(4):
                ev = ("event: content_block_delta\ndata: " + json.dumps({"i": i}) + "\n\n").encode()
                self.wfile.write(b"%x\r\n%s\r\n" % (len(ev), ev)); self.wfile.flush()
                time.sleep(0.6)
            self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
            return
        b = json.dumps({"id": "chatcmpl-1", "choices": [{"message": {"role": "assistant", "content": "hi"}}],
                        "usage": {"prompt_tokens": 3, "completion_tokens": 1}}).encode()
        self.send_response(200); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
# A listen backlog like a real server's (socketserver's default is 5), so a
# burst of connections is taken at once rather than over SYN retries.
class S(http.server.ThreadingHTTPServer):
    request_queue_size = 512
s = S(("127.0.0.1", 0), H)
open(port_file, "w").write(str(s.server_address[1]))
s.serve_forever()
PY
  _MR_PIDS="$_MR_PIDS $!"
  _wait 10 test -s "$T/pport" || { echo "the proxy stand-in did not start"; cat "$T/stub.err"; return 1; }
  PPORT="$(cat "$T/pport")"
  # The lifecycle unit leads its own process group (setsid execs it in
  # place: a background job is no group leader, so $! is the unit itself),
  # and the links it starts - stand-in ssh, relays, floods - stay in it.
  # A lost-link turn is woken once it has stood for 1 s here (60 s by default: agentlife's unit tests cover the dwell).
  CEL_SANDBOX_SSH="$T/ssh" CEL_SANDBOX_PROXY_ADDR="127.0.0.1:$PPORT" CEL_SANDBOX_RELAY_SECS=0.2 CEL_SANDBOX_REAP_SECS=3600 \
    CEL_SANDBOX_LOST_LINK_DWELL_SECS=1 \
    setsid "$XDG_DATA_HOME/cel/bin/current/cel" sandbox-lifecycle 2>"$T/life.log" &
  _MR_PIDS="$_MR_PIDS $!"
}
_mr_group_gone() { # <pgid> - no process of the group runs (a zombie has ended)
  local f s a
  for f in /proc/[0-9]*/stat; do
    read -r s 2>/dev/null < "$f" || continue
    read -ra a <<<"${s##*) }"   # state ppid pgrp ...
    [ "${a[2]}" = "$1" ] && [ "${a[0]}" != Z ] && return 1
  done
  return 0
}
# Everything the test started is stopped and waited for before $T goes.
# Signalling alone leaves a relay still running as rm returns, and a SIGTERM
# ends the lifecycle unit at once, orphaning the links it started -
# the flooding sandbox's is relaunched every 0.2 s, and its stand-in ssh
# writes $T/ssh.argv and $T/relay.pid. One that wrote into $T as rm emptied
# it failed the test ("rm: cannot remove ...: Directory not empty", CI under
# load). So the unit's whole process group is signalled and waited for.
_mr_down() {
  local p life="${_MR_PIDS##* }"
  # Continued first: a test that stopped the lifecycle unit (SIGSTOP) and
  # ended before it sent SIGCONT would leave it stopped, its SIGTERM pending.
  # shellcheck disable=SC2086 # one pid per word
  for p in $_MR_PIDS; do kill -CONT "$p" 2>/dev/null || true; done
  if [ -n "$life" ]; then
    kill -CONT -- "-$life" 2>/dev/null || true
    kill -TERM -- "-$life" 2>/dev/null || true
  fi
  # shellcheck disable=SC2086 # one pid per word
  for p in $_MR_PIDS; do kill "$p" 2>/dev/null || true; done
  # shellcheck disable=SC2086 # one pid per word
  for p in $_MR_PIDS; do wait "$p" 2>/dev/null || true; done
  if [ -n "$life" ] && ! _wait 10 _mr_group_gone "$life"; then
    kill -KILL -- "-$life" 2>/dev/null || true
    _wait 5 _mr_group_gone "$life" || { echo "teardown: processes of group $life outlived SIGKILL"; return 1; }
  fi
  rm -rf "$T"
}

# Both API shapes, sent inside the sandbox to its 127.0.0.1:$RPORT: the
# OpenAI one whole, the Anthropic one streamed (each event's arrival time
# kept). Prints one JSON object.
_ask() { # <token>
  python3 - "$RPORT" "$1" <<'PY'
import http.client, json, sys, time
port, tok = int(sys.argv[1]), sys.argv[2]
out = {}
c = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
c.request("POST", "/v1/chat/completions", json.dumps({"model": "m1", "messages": [{"role": "user", "content": "hé"}]}),
          {"Authorization": "Bearer " + tok, "content-type": "application/json"})
r = c.getresponse()
out["openai"] = {"status": r.status, "body": json.loads(r.read())}
c.close()
c = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
c.request("POST", "/v1/messages", json.dumps({"model": "m1", "max_tokens": 5, "stream": True, "messages": []}),
          {"x-api-key": tok, "anthropic-version": "2023-06-01", "content-type": "application/json"})
r = c.getresponse()
events, at = [], []
while True:
    line = r.readline()
    if not line:
        break
    if line.startswith(b"data: "):
        events.append(json.loads(line[6:]))
        at.append(time.monotonic())
out["anthropic"] = {"status": r.status, "type": r.getheader("content-type"), "events": events,
                    "spread": at[-1] - at[0] if at else 0}
print(json.dumps(out))
PY
}

test_model_link_carries_both_apis_unchanged_and_streams_unbuffered() {
  _mr || { echo "setup failed"; _mr_down; return 1; }
  local out id tok got
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --models m1 --max-requests 9 --max-tokens 9000 2>"$T/err")" \
    || { echo "create failed: $(cat "$T/err")"; _mr_down; return 1; }
  id="$(jq -r .id <<<"$out")"; tok="$(jq -r .token <<<"$out")"
  _wait 20 _link_state "$id" up || { echo "the link never came up:"; tail -5 "$T/life.log"; _mr_down; return 1; }
  _relay_listens "$id" || { echo "cel relay is not listening"; tail -5 "$T/life.log"; _mr_down; return 1; }
  # A job sandbox gets cel-agent from the link itself, sha256-checked.
  assert_eq "$(sha256sum <"$D/sb/$(jq -r .provider_id <<<"$out")/root/cel/bin/cel")" \
    "$(sha256sum <"$XDG_DATA_HOME/cel/bin/current/cel-agent")" || { _mr_down; return 1; }
  got="$(_ask "$tok")" || { echo "the requests failed"; tail -5 "$T/life.log"; _mr_down; return 1; }
  # The answers came back whole.
  jq -e '.openai.status == 200 and .openai.body.choices[0].message.content == "hi"
      and .anthropic.status == 200 and .anthropic.type == "text/event-stream"
      and ([.anthropic.events[].i] == [0,1,2,3])' <<<"$got" >/dev/null \
    || { echo "the answers: $got"; _mr_down; return 1; }
  # Event by event: 1.8 s between the first and the last sent, so a relay
  # that held them for a fuller buffer would bring them together.
  jq -e '.anthropic.spread > 1.2' <<<"$got" >/dev/null || { echo "the stream came buffered: $got"; _mr_down; return 1; }
  # The proxy saw each request as it was sent: the sandbox's own token in
  # its own header, the body byte for byte.
  assert_eq "$(jq -s length "$T/seen.jsonl")" 2 || { _mr_down; return 1; }
  jq -se --arg t "$tok" '.[0].path == "/v1/chat/completions" and .[0].authorization == ("Bearer " + $t)
      and .[0].body == "{\"model\": \"m1\", \"messages\": [{\"role\": \"user\", \"content\": \"h\\u00e9\"}]}"
      and .[1].path == "/v1/messages" and .[1].x_api_key == $t and .[1].authorization == null
      and .[1].body == "{\"model\": \"m1\", \"max_tokens\": 5, \"stream\": true, \"messages\": []}"' "$T/seen.jsonl" >/dev/null \
    || { echo "the proxy saw:"; cat "$T/seen.jsonl"; _mr_down; return 1; }
  # The link's ssh keeps its own liveness check.
  grep -qx 'ServerAliveInterval=15' "$T/ssh.argv" && grep -qx 'ServerAliveCountMax=3' "$T/ssh.argv" \
    || { echo "the link's ssh has no ServerAlive options"; _mr_down; return 1; }
  # Its state, for the owner (written at most once a second): one link,
  # three streams (the readiness probe above and the two requests).
  _wait 5 bash -c '"$1" sandbox status "$2" | jq -e ".model_link.streams == 3" >/dev/null' _ "$CEL_ROOT/bin/cel" "$id" || true
  _cel sandbox status "$id" | jq -e '.model_link.state == "up" and .model_link.opened == 1 and .model_link.streams == 3' >/dev/null \
    || { echo "status: $(_cel sandbox status "$id" | jq -c .model_link)"; _mr_down; return 1; }
  # One token minted, for one minute, and the token is in no output or log.
  assert_eq "$(jq -r .expiresInMinutes "$D/access-tokens.log")" 1 || { _mr_down; return 1; }
  ! grep -qF "$(jq -r .token "$D/access-tokens.log")" "$T/life.log" || { echo "the ssh token reached the log"; _mr_down; return 1; }
  _mr_down
}

test_model_link_comes_back_after_a_drop_and_ends_with_the_sandbox() {
  _mr || { echo "setup failed"; _mr_down; return 1; }
  local out id tok rpid got
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --models m1 --max-requests 9 --max-tokens 9000 2>"$T/err")" \
    || { echo "create failed: $(cat "$T/err")"; _mr_down; return 1; }
  id="$(jq -r .id <<<"$out")"; tok="$(jq -r .token <<<"$out")"
  _wait 20 _link_state "$id" up || { echo "the link never came up:"; tail -5 "$T/life.log"; _mr_down; return 1; }
  _relay_listens "$id" || { echo "cel relay is not listening"; tail -5 "$T/life.log"; _mr_down; return 1; }
  # The session dies (as when the gateway drops it): in-flight requests
  # fail, nothing is replayed, and a new session with a new token follows.
  rpid="$(cat "$T/relay.pid")"
  kill "$rpid"
  _wait 10 _link_state "$id" down || { echo "the drop was not seen"; _mr_down; return 1; }
  _cel sandbox status "$id" | jq -e '.model_link.error | length > 0' >/dev/null \
    || { echo "no reason for the drop: $(_cel sandbox status "$id" | jq -c .model_link)"; _mr_down; return 1; }
  _wait 20 _link_state "$id" up || { echo "the link did not come back:"; tail -5 "$T/life.log"; _mr_down; return 1; }
  _relay_listens "$id" 2 || { echo "the new cel relay is not listening"; tail -5 "$T/life.log"; _mr_down; return 1; }
  [ "$(cat "$T/relay.pid")" != "$rpid" ] || { echo "the same relay?"; _mr_down; return 1; }
  assert_eq "$(jq -r .token "$D/access-tokens.log" | sort -u | grep -c .)" 2 || { echo "no fresh token for the new session"; _mr_down; return 1; }
  got="$(_ask "$tok")" || { echo "the requests failed after the drop"; tail -5 "$T/life.log"; _mr_down; return 1; }
  jq -e '.openai.status == 200 and .anthropic.status == 200' <<<"$got" >/dev/null || { echo "after the drop: $got"; _mr_down; return 1; }
  # The sandbox goes: so does its link, its relay and its state.
  _cel sandbox destroy "$id" >/dev/null 2>"$T/err" || { echo "destroy failed: $(cat "$T/err")"; _mr_down; return 1; }
  _wait 10 bash -c '! kill -0 "$1" 2>/dev/null' _ "$(cat "$T/relay.pid")" || { echo "the relay outlived its sandbox"; _mr_down; return 1; }
  _wait 10 bash -c '[ ! -e "$1" ]' _ "$SB/link/$id.json" || { echo "the link state outlived its sandbox"; _mr_down; return 1; }
  ! _listening "$RPORT" || { echo "something still listens for the sandbox"; _mr_down; return 1; }
  _mr_down
}

test_model_link_a_flooding_sandbox_costs_the_host_bounded_work() {
  _mr || { echo "setup failed"; _mr_down; return 1; }
  local out bad good bpid tok life fds rss got
  life="${_MR_PIDS##* }"
  # A sandbox whose side opens and resets streams as fast as it can: cut
  # off by the mux's bound on streams waiting, or by the opens-a-second limit.
  : >"$T/flood-all"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --models m1 --max-requests 9 --max-tokens 9000 2>"$T/err")" \
    || { echo "create failed: $(cat "$T/err")"; _mr_down; return 1; }
  bad="$(jq -r .id <<<"$out")"; bpid="$(jq -r .provider_id <<<"$out")"
  _wait 20 bash -c '"$1" sandbox status "$2" | jq -e ".model_link.error // \"\" | test(\"streams in a second|faster than they were taken\")" >/dev/null' _ "$CEL_ROOT/bin/cel" "$bad" \
    || { echo "the flood was not cut off: $(_cel sandbox status "$bad" | jq -c .model_link)"; tail -5 "$T/life.log"; _mr_down; return 1; }
  # It keeps flooding, link after link; a well-behaved sandbox beside it.
  : >"$T/flood-$bpid"; rm "$T/flood-all"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --models m1 --max-requests 9 --max-tokens 9000 2>"$T/err")" \
    || { echo "create failed: $(cat "$T/err")"; _mr_down; return 1; }
  good="$(jq -r .id <<<"$out")"; tok="$(jq -r .token <<<"$out")"
  _wait 20 _link_state "$good" up || { echo "the good link never came up beside the flood"; tail -5 "$T/life.log"; _mr_down; return 1; }
  _relay_listens "$good" || { echo "cel relay is not listening"; tail -5 "$T/life.log"; _mr_down; return 1; }
  got="$(_ask "$tok")" || { echo "the good sandbox's requests failed"; _mr_down; return 1; }
  jq -e '.openai.status == 200 and .anthropic.status == 200' <<<"$got" >/dev/null || { echo "beside the flood: $got"; _mr_down; return 1; }
  # The lifecycle unit is alive, and its descriptors and memory are bounded.
  kill -0 "$life" || { echo "the lifecycle unit died"; _mr_down; return 1; }
  fds="$(ls "/proc/$life/fd" | wc -l)"
  rss="$(awk '/^VmRSS/ {print $2}' "/proc/$life/status")"
  [ "$fds" -lt 100 ] || { echo "the lifecycle unit holds $fds descriptors"; _mr_down; return 1; }
  [ "$rss" -lt 204800 ] || { echo "the lifecycle unit uses ${rss} KiB"; _mr_down; return 1; }
  _mr_down
}

test_model_link_a_stalled_host_drains_a_backlog_and_keeps_the_link() {
  _mr || { echo "setup failed"; _mr_down; return 1; }
  local out id tok life holder got
  life="${_MR_PIDS##* }"
  out="$(_cel sandbox create --provider daytona --owner alice --purpose job --models m1 --max-requests 9 --max-tokens 9000 2>"$T/err")" \
    || { echo "create failed: $(cat "$T/err")"; _mr_down; return 1; }
  id="$(jq -r .id <<<"$out")"; tok="$(jq -r .token <<<"$out")"
  _wait 20 _link_state "$id" up || { echo "the link never came up:"; tail -5 "$T/life.log"; _mr_down; return 1; }
  _relay_listens "$id" || { echo "cel relay is not listening"; tail -5 "$T/life.log"; _mr_down; return 1; }
  # The host stops (starved of CPU, swapped out) while the sandbox's agents
  # go on connecting, 100 a second, well under the limit: 230 streams wait
  # for it in the link.
  kill -STOP "$life"
  python3 - "$RPORT" "$T/held" <<'PY' &
import socket, sys, time
port, done = int(sys.argv[1]), sys.argv[2]
held = []
for _ in range(230):
    held.append(socket.create_connection(("127.0.0.1", port)))
    time.sleep(0.01)
open(done, "w").close()
time.sleep(3600)
PY
  holder="$!"
  if ! _wait 20 test -e "$T/held"; then
    kill -CONT "$life"; kill "$holder"; echo "the connections were not made"; _mr_down; return 1
  fi
  # Running again, it takes the 230 at once: a backlog, not a flood.
  kill -CONT "$life"
  if ! _wait 20 bash -c '"$1" sandbox status "$2" | jq -e ".model_link.streams >= 231" >/dev/null' _ "$CEL_ROOT/bin/cel" "$id"; then
    echo "the backlog was not taken: $(_cel sandbox status "$id" | jq -c .model_link)"; kill "$holder"; _mr_down; return 1
  fi
  if ! _cel sandbox status "$id" | jq -e '.model_link.state == "up" and .model_link.opened == 1 and (.model_link.error // "") == ""' >/dev/null; then
    echo "the link was closed: $(_cel sandbox status "$id" | jq -c .model_link)"; kill "$holder"; _mr_down; return 1
  fi
  got="$(_ask "$tok")" || { echo "the requests failed after the backlog"; kill "$holder"; _mr_down; return 1; }
  jq -e '.openai.status == 200 and .anthropic.status == 200' <<<"$got" >/dev/null || { echo "after the backlog: $got"; kill "$holder"; _mr_down; return 1; }
  kill "$holder"
  _mr_down
}

# A TURN THAT ENDED ON A LOST LINK: an agent sandbox's link goes down while its
# turn runs, and the turn ends on a connection error while the link is still down
# (pi's own retries run out: 4 tries over 14 s). The host cannot read that turn
# until the link is back, so it first sees the error then. The lifecycle wakes
# that agent once its link is up - by mail, which the relay carries in for the
# agent's inbox wake - and not while the link is down, nor an agent whose turn
# ended some other way.
# CEL_ROOT is the sandbox's own folder, set for the call: the suite exports the
# checkout's CEL_ROOT, and cel-agent takes that one first.
_turn() { # <cel root> <state> [error text] - a stand-in runtime's turn report
  if [ "$2" = error ]; then CEL_ROOT="$1" "$1/bin/cel" agent note 4242 error "" "$3"; else CEL_ROOT="$1" "$1/bin/cel" agent note 4242 "$2" ""; fi
}
# THE OUTAGE: the link is refused (the ssh stand-in), and the host's read of the
# sandbox's turn state fails too (the fake Daytona answers that one file's
# download 503). The test lifts the refusal first; the read only once the link
# is back, so the host first sees a turn that died on the link after it returns.
_outage_begin() { : >"$T/outage"; printf '%s' '{"GET /files/download?path=/cel/state/session.json": {"status": 503}}' >"$D/faults.json"; }
test_model_link_outage_wakes_an_agent_whose_turn_ended_on_a_lost_link_once_the_link_is_back() {
  _mr || { echo "setup failed"; _mr_down; return 1; }
  local a b ia ib ra rb ta got
  a="$(_cel sandbox create --provider daytona --owner w1 --purpose agent --agent w1 --workspace demo --models m1 --max-requests 9 --max-tokens 9000 --image cel-agent-test 2>"$T/err")" \
    || { echo "create failed: $(cat "$T/err")"; _mr_down; return 1; }
  b="$(_cel sandbox create --provider daytona --owner w2 --purpose agent --agent w2 --workspace demo --models m1 --max-requests 9 --max-tokens 9000 --image cel-agent-test 2>"$T/err")" \
    || { echo "create failed: $(cat "$T/err")"; _mr_down; return 1; }
  ia="$(jq -r .id <<<"$a")"; ib="$(jq -r .id <<<"$b")"; ta="$(jq -r .token <<<"$a")"
  ra="$D/sb/$(jq -r .provider_id <<<"$a")/root/cel"; rb="$D/sb/$(jq -r .provider_id <<<"$b")/root/cel"
  _wait 20 _link_state "$ia" up && _wait 20 _link_state "$ib" up && _relay_listens "$ia" && _relay_listens "$ib" \
    || { echo "the links did not come up:"; tail -5 "$T/life.log"; _mr_down; return 1; }
  # w1's turn is running and w2's is idle when the link drops.
  _turn "$ra" working || { echo "w1's turn was not reported"; _mr_down; return 1; }
  _turn "$rb" idle || { echo "w2's idle turn was refused"; _mr_down; return 1; }
  _wait 20 bash -c '"$1" sandbox status "$2" | jq -e ".session.agent_status == \"working\"" >/dev/null' _ "$CEL_ROOT/bin/cel" "$ia" \
    || { echo "the relay did not bring w1's turn up: $(_cel sandbox status "$ia" | jq -c .session)"; _mr_down; return 1; }
  _wait 20 bash -c '"$1" sandbox status "$2" | jq -e ".session.agent_status == \"idle\"" >/dev/null' _ "$CEL_ROOT/bin/cel" "$ib" \
    || { echo "the relay did not bring w2's turn up"; _mr_down; return 1; }
  # The link drops for longer than the default retries, and stays down.
  _outage_begin
  # Each relay keeps its pid in its own root (run/relay.pid): the drop is its death.
  kill "$(cat "$ra/run/relay.pid")" "$(cat "$rb/run/relay.pid")"
  _wait 10 _link_state "$ia" down && _wait 10 _link_state "$ib" down \
    || { echo "the drop was not seen"; tail -5 "$T/life.log"; _mr_down; return 1; }
  # w1's turn ends on the lost connection while its link is down: the host cannot see it yet.
  _turn "$ra" error "Connection error." || { echo "w1's turn that ended on an error was refused"; _mr_down; return 1; }
  sleep 20
  ! grep -rqs "carry on with the task" "$T/inbox" || { echo "an agent was woken while its link was down:"; grep -h "model link" "$T/life.log" | tail -12; grep -rh "carry on" "$T/inbox" | cut -c1-200; _cel sandbox status "$ia" | jq -c '{session, error_wake_for: .life.error_wake_for, link: .model_link}'; _mr_down; return 1; }
  # The link is back: each sandbox's new relay carries its mail down.
  rm -f "$T/outage"
  _wait 90 _link_state "$ia" up && _wait 90 _link_state "$ib" up && _relay_listens "$ia" 2 && _relay_listens "$ib" 2 \
    || { echo "the links did not come back:"; tail -5 "$T/life.log"; _mr_down; return 1; }
  rm -f "$D/faults.json"
  _wait 40 grep -rqs "carry on with the task" "$ra/inbox" \
    || { echo "w1 was not woken: $(ls -R "$ra/inbox" 2>/dev/null)"; tail -5 "$T/life.log"; _mr_down; return 1; }
  sleep 3
  assert_eq "$(grep -rho "carry on with the task" "$ra/inbox" | wc -l)" 1 || { echo "w1 was woken more than once"; _mr_down; return 1; }
  ! grep -rqs "carry on with the task" "$rb/inbox" || { echo "w2's turn ended idle, and it was woken"; _mr_down; return 1; }
  # The agent carries on: its next model request goes through the link it was woken on.
  _relay_listens "$ia" 2 || { echo "w1's relay is not listening"; _mr_down; return 1; }
  got="$(_ask "$ta")" || { echo "the request failed after the wake"; tail -5 "$T/life.log"; _mr_down; return 1; }
  jq -e '.openai.status == 200 and .anthropic.status == 200' <<<"$got" >/dev/null \
    || { echo "after the wake: $got"; _mr_down; return 1; }
  _mr_down
}
