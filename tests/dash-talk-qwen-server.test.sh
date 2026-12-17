# shellcheck shell=bash
# Talk's Qwen relay on the REAL dashboard server (docs/talk.md, "Qwen
# realtime"): the server's WebSocket upgrade for /api/talk/relay, its host and
# origin checks, and the key held server-side. Alibaba is a stand-in that keeps
# what it was sent. The relay's own behaviour is in tests/dash-talk-qwen.test.sh.
source "$CEL_ROOT/tests/lib/talk-fixture.sh"

# the stand-in Alibaba: prints "port <n>", and appends one line per
# connection to $TQS_DIR/alibaba.log as {auth, url}
_tqs_alibaba() {
  cat >"$TQS_DIR/alibaba.mjs" <<JS
import { createServer } from 'node:http';
import { appendFileSync } from 'node:fs';
import { accept } from '$CEL_ROOT/tools/dash/ws-lite.mjs';
const s = createServer((q, r) => r.writeHead(404).end());
s.on('upgrade', (req, socket, head) => {
  appendFileSync('$TQS_DIR/alibaba.log', JSON.stringify({ auth: req.headers.authorization, url: req.url }) + '\n');
  const c = accept(req, socket, head);
  c.onmessage = (m) => { if (JSON.parse(m).type === 'session.update') c.send(JSON.stringify({ type: 'session.updated' })); };
  c.send(JSON.stringify({ type: 'session.created' }));
});
s.listen(0, '127.0.0.1', () => console.log('port ' + s.address().port));
JS
  : > "$TQS_DIR/alibaba.log"
  node "$TQS_DIR/alibaba.mjs" >"$TQS_DIR/alibaba.out" 2>&1 &
  TQS_PID=$!
  while kill -0 "$TQS_PID" 2>/dev/null && ! grep -q '^port ' "$TQS_DIR/alibaba.out"; do sleep 0.1; done
  TK_QWEN_BASE="ws://127.0.0.1:$(sed -n 's/^port //p' "$TQS_DIR/alibaba.out")"
}

test_talk_the_dashboard_relays_qwen_to_its_own_page_only_and_holds_the_key() {
  TQS_DIR="$(mktemp -d)"
  _tqs_alibaba
  TK_CONFIG=$'  qwen:\n    workspace_id: ws-test\n    usd_per_minute: 0.05\n' _tk_boot
  cat >"$T/client.mjs" <<JS
import { request } from 'node:http';
const origin = 'http://127.0.0.1:$DASH_PORT';
const sess = await (await fetch(origin + '/api/session')).json();
const grant = await fetch(origin + '/api/talk/grant', { method: 'POST', headers: { 'content-type': 'application/json', 'x-cel-csrf': sess.csrfToken, 'sec-fetch-site': 'same-origin', 'sec-fetch-mode': 'cors', 'user-agent': 'Mozilla/5.0 Chrome/150' }, body: JSON.stringify({ ws: 'alpha', product: 'widget', provider: 'qwen', webdriver: false, activated: true }) });
const g = await grant.json();
const url = (t) => 'ws://127.0.0.1:$DASH_PORT' + g.connect.url + '?ticket=' + t;
const tryOpen = (t, headers = {}) => new Promise((resolve) => {
  const got = [];
  const ws = new WebSocket(url(t), { headers });
  const to = setTimeout(() => { ws.close(); resolve({ opened: false, got, code: 'timeout' }); }, 8000);
  let opened = false;
  ws.onopen = () => { opened = true; };
  ws.onmessage = (e) => { got.push(JSON.parse(e.data).type); if (got.includes('session.updated')) { clearTimeout(to); ws.close(1000); resolve({ opened, got, code: 'ok' }); } };
  ws.onerror = () => { clearTimeout(to); resolve({ opened, got, code: 'refused' }); };
});
// a raw upgrade request, so the Host and Origin are exactly what is said here: the status it gets
const sampleNonce = Buffer.from('the sample nonce').toString('base64');
const raw = (t, headers) => new Promise((resolve) => {
  const q = request({ host: '127.0.0.1', port: $DASH_PORT, path: g.connect.url + '?ticket=' + t, headers: { Connection: 'Upgrade', Upgrade: 'websocket', 'Sec-WebSocket-Version': '13', 'Sec-WebSocket-Key': sampleNonce, ...headers } });
  q.on('upgrade', (res, socket) => { socket.destroy(); resolve(res.statusCode); });
  q.on('response', (res) => { res.resume(); resolve(res.statusCode); });
  q.on('error', () => resolve('error'));
  q.end();
});
const out = { grant: [grant.status, g.provider, g.connect.url, Object.keys(g.connect).sort()] };
// another site's page (a different Origin) and an untrusted Host are refused, and cost the ticket nothing
out.foreign = await raw(g.connect.token, { Origin: 'http://evil.example' });
out.crosssite = await raw(g.connect.token, { 'Sec-Fetch-Site': 'cross-site' });
out.badhost = await raw(g.connect.token, { Host: 'evil.example' });
const mine = await tryOpen(g.connect.token, { Origin: origin });
out.mine = [mine.opened, mine.got];
out.reuse = (await tryOpen(g.connect.token)).code;
console.log(JSON.stringify(out));
process.exit(0);
JS
  local out; out="$(timeout 60 node "$T/client.mjs" 2>/dev/null)"
  kill "$TQS_PID" 2>/dev/null || true
  assert_eq "$(jq -c .grant <<<"$out")" '[200,"qwen","/api/talk/relay",["calls","model","token","url"]]'
  assert_eq "$(jq -c '[.foreign, .crosssite, .badhost]' <<<"$out")" "[403,403,403]"
  assert_eq "$(jq -c .mine <<<"$out")" '[true,["session.created","session.updated"]]'
  assert_eq "$(jq -r .reuse <<<"$out")" "refused"
  # Alibaba was opened once, by the dashboard, with the key in its header
  assert_eq "$(wc -l <"$TQS_DIR/alibaba.log" | tr -d ' ')" "1"
  assert_eq "$(jq -r .auth "$TQS_DIR/alibaba.log")" "Bearer $TK_KEY"
  assert_eq "$(jq -r .url "$TQS_DIR/alibaba.log")" "/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime"
  _tk_absent "$out" "$TK_KEY"
  _tk_absent "$(cat "$T/dash.log")" "$TK_KEY"
  _tk_down
  rm -rf "$TQS_DIR"
}
