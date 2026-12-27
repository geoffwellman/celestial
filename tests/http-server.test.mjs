import assert from 'node:assert/strict';
import { test } from 'node:test';
import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { cp, mkdtemp, mkdir, readFile, writeFile, rm, symlink } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import { request, createServer as createHttpServer } from 'node:http';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { runInNewContext } from 'node:vm';

const root = fileURLToPath(new URL('../', import.meta.url));

// Only fixture executables are visible to either server. No real CLI, fleet,
// account or workspace is reachable when a mutation test succeeds.
const boot = async (t, kind, extraEnv = {}) => {
  const dir = await mkdtemp(join(tmpdir(), 'cel-http-'));
  const bin = join(dir, 'bin');
  await mkdir(bin);
  await mkdir(join(dir, 'pub'));
  await mkdir(join(dir, 'inbox'));
  await writeFile(join(dir, 't.html'), '<!doctype html><title>Test</title><p>plain page</p>');
  await writeFile(join(bin, 'fixture'), `#!/bin/sh
case "$1 $2" in
  'agent list') printf '{"result":{"agents":[]}}';;
  'workspace list') printf '{"result":{"workspaces":[]}}';;
  'pane list') printf '{"result":{"panes":[]}}';;
  'agent prompt'|'pane focus') printf '%s %s\\n' "$1" "$2" >> "$CALLS"; printf ok;;
  # No mail. A mailbox that is a directory is one cel cannot read, and it says so (--workspace is $4).
  'inbox export') [ ! -d "$CEL_INBOX_DIR/$4.jsonl" ] || { echo "inbox: $4.jsonl cannot be read - its mail is unknown, not empty" >&2; exit 1; };;
  'inbox cursors') ;;
  # The combined workspace yq read needs an explicit, known read-only list.
  *'readOnly:'*) printf '{"repos":[],"products":[],"readOnly":[]}';;
  *read_only*) printf '[]';;
  *) printf '{}';;
esac
`, { mode: 0o700 });
  for (const name of ['herdr', 'gh', 'yq', 'cel']) await symlink('fixture', join(bin, name));
  // Port 0: the server binds whatever the kernel hands out and its listening
  // line names it (tests/lib/ports.sh); a port picked beforehand could be a
  // parallel test's by the time the server binds it.
  const env = {
    PATH: bin, HOME: dir, CALLS: join(dir, 'calls'), CEL_ROOT: dir,
    // the seam port 0 is honoured only under the suite: the runner's token and its run folder
    ...(process.env.CEL_SUITE_GRANT ? { CEL_SUITE_GRANT: process.env.CEL_SUITE_GRANT, CEL_SUITE_FENCE: process.env.CEL_SUITE_FENCE } : {}),
    CEL_INBOX_DIR: join(dir, 'inbox'), CEL_EFFECTS_DIR: join(dir, 'effects'),
    CEL_PAGES_ROOT: dir, CEL_PAGES_PUBLIC_ROOT: join(dir, 'pub'),
    CEL_PAGES_PUBLIC_URL: 'https://share.example', CEL_PAGES_HOST: '127.0.0.1',
    CEL_PAGES_PORT: '0', CEL_PAGES_FEEDBACK: kind === 'public' ? '0' : '1',
    CEL_DASH_CONFIG: JSON.stringify({ name: 'test', wsdir: dir, host: '127.0.0.1', port: 0, repos: [], services: [] }),
    ...extraEnv,
  };
  const child = spawn(process.execPath, [join(root, `tools/${kind === 'dash' ? 'dash' : 'pages'}/server.mjs`)], {
    env, stdio: ['ignore', 'pipe', 'pipe'],
  });
  let logs = '';
  child.stderr.on('data', (c) => { logs += c; });
  const exited = once(child, 'close');
  t.after(async () => {
    if (child.exitCode === null && child.signalCode === null) child.kill('SIGTERM');
    await exited;
    await rm(dir, { recursive: true, force: true });
  });
  let out = '';
  const listening = new Promise((resolve) => child.stdout.on('data', (c) => {
    out += c;
    const m = / on http:\/\/\S+:(\d+)$/m.exec(out);
    if (m) resolve(Number(m[1]));
  }));
  const port = await Promise.race([
    listening,
    exited.then(() => { throw new Error(`server exited before readiness: ${logs}`); }),
  ]);
  const call = (path, { method = 'GET', headers = {}, body } = {}) => new Promise((resolve, reject) => {
    const req = request({ hostname: '127.0.0.1', port, path, method, headers, agent: false }, (res) => {
      let text = '';
      res.setEncoding('utf8');
      res.on('data', (part) => { text += part; });
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, text }));
      res.on('error', reject);
    });
    req.setTimeout(10000, () => req.destroy(new Error('request timed out')));
    req.on('error', reject);
    req.end(body);
  });
  assert.equal((await call('/')).status, 200);
  return { dir, port, call, child, logs: () => logs };
};

const session = async (server) => {
  const res = await server.call('/api/session');
  assert.equal(res.status, 200);
  assert.equal(res.headers['cache-control'], 'no-store');
  assert.equal(res.headers['access-control-allow-origin'], undefined);
  return JSON.parse(res.text).csrfToken;
};
const post = (server, path, token, body, headers = {}) => server.call(path, {
  method: 'POST', body: JSON.stringify(body),
  headers: { 'content-type': 'application/json', ...(token ? { 'x-cel-csrf': token } : {}), ...headers },
});

for (const kind of ['pages', 'dash']) {
  test(`${kind}: private reads and writes refuse alien Host and missing/wrong CSRF`, { timeout: 20000 }, async (t) => {
    const s = await boot(t, kind);
    const token = await session(s);
    const paths = kind === 'pages' ? ['/api/promote', '/api/revoke', '/api/feedback'] :
      ['/api/focus', '/api/client-log', '/api/decide', '/api/decide-bulk', '/api/v2/decisions', '/api/v2/checkpoint', '/api/v2/backlog', '/api/v2/pipeline/check', '/api/v2/pipeline/save', '/api/v2/pipeline/start', '/api/v2/accounts/save', '/api/v2/accounts/apply'];
    for (const path of paths) {
      assert.equal((await post(s, path, null, {})).status, 403, path);
      const wrongToken = (token[0] === 'A' ? 'B' : 'A') + token.slice(1);
      assert.equal((await post(s, path, wrongToken, {})).status, 403, path);
      assert.equal((await post(s, path, token, {}, { host: 'attacker.example', origin: 'http://attacker.example' })).status, 403, path);
      assert.equal((await post(s, path, token, {}, { origin: 'http://attacker.example' })).status, 403, path);
      assert.equal((await post(s, path, token, {}, { origin: `https://127.0.0.1:${s.port}` })).status, 403, path);
      assert.equal((await post(s, path, token, {}, { 'sec-fetch-site': 'cross-site' })).status, 403, path);
      assert.equal((await post(s, path, token, {}, { 'content-type': 'text/plain' })).status, 403, path);
    }
    const reads = ['/', '/api/session', ...(kind === 'dash' ? ['/api/state', '/decisions', '/risk', '/backlog', '/api/v2/decisions?ws=all', '/api/v2/checkpoint?ws=all', '/api/v2/checkpoint/call?ws=all&pr=widget%237', '/api/v2/backlog?ws=all'] : ['/api/doc?name=t.html']), '/t.html?raw=1'];
    for (const path of reads) {
      assert.equal((await s.call(path, { headers: { host: `attacker.example:${s.port}`, 'x-forwarded-host': `127.0.0.1:${s.port}` } })).status, 403, path);
    }
    assert.equal((await s.call('/', { method: 'HEAD', headers: { host: 'attacker.example' } })).status, 403);
    assert.equal((await s.call('/', { headers: { host: `localhost:${s.port}` } })).status, 200);
    assert.equal((await s.call('/', { headers: { host: `localhost:${s.port + 1}` } })).status, 403);
    assert.equal((await s.call('/api/session', { headers: { 'sec-fetch-site': 'cross-site' } })).status, 403);
    await assert.rejects(readFile(join(s.dir, 'calls')), { code: 'ENOENT' });
    await assert.rejects(readFile(join(s.dir, '.meta/promotions.log')), { code: 'ENOENT' });
    assert.ok(!s.logs().includes(token), 'server must not log its secret');
  });

  test(`${kind}: configured proxy authority and explicit automation token work`, { timeout: 20000 }, async (t) => {
    const token = 'test-only-automation-secret-0123456789';
    const prefix = kind === 'dash' ? 'CEL_DASH' : 'CEL_PAGES';
    const s = await boot(t, kind, { [`${prefix}_TRUSTED_ORIGINS`]: 'https://control.example,https://control.example:8443', [`${prefix}_CSRF_TOKEN`]: token });
    assert.equal(await session(s), token);
    for (const host of ['control.example', 'control.example:8443']) {
      assert.equal((await s.call('/', { headers: { host } })).status, 200);
      const res = await post(s, kind === 'dash' ? '/api/client-log' : '/api/feedback', token,
        { doc: 't.html', message: 'ordinary feedback' }, { host, origin: `https://${host}`, 'sec-fetch-site': 'same-origin' });
      assert.equal(res.status, kind === 'dash' ? 204 : 200);
      assert.equal((await post(s, kind === 'dash' ? '/api/client-log' : '/api/feedback', token,
        { doc: 't.html', message: 'refused feedback' }, { host, origin: `http://${host}` })).status, 403);
    }
    assert.equal((await s.call('/', { headers: { host: 'control.example:8444' } })).status, 403);
    assert.equal((await s.call('/', { headers: { host: 'another.example', forwarded: 'host=control.example' } })).status, 403);
    assert.ok(!s.logs().includes(token));
  });
}

// A refusal for a missing or wrong control token is marked `x-cel-refusal: token`,
// so a page can take the current token and send the same action once more. The
// status and the text are unchanged. Refusals for another reason (an alien Origin
// or Host) are not marked. A forged token is refused and is not taken as the token.
for (const kind of ['pages', 'dash']) {
  test(`${kind}: a token refusal is marked, other refusals are not, a forged token is taken by nothing`, { timeout: 20000 }, async (t) => {
    const s = await boot(t, kind);
    const token = await session(s);
    const path = kind === 'pages' ? '/api/promote' : '/api/v2/pipeline/save';
    const missing = await post(s, path, null, {});
    assert.equal(missing.status, 403);
    assert.equal(missing.headers['x-cel-refusal'], 'token');
    const forged = await post(s, path, 'f'.repeat(token.length), {});
    assert.equal(forged.status, 403);
    assert.equal(forged.headers['x-cel-refusal'], 'token');
    assert.equal(await session(s), token);
    const alien = await post(s, path, token, {}, { origin: 'http://attacker.example' });
    assert.equal(alien.status, 403);
    assert.equal(alien.headers['x-cel-refusal'], undefined);
    const host = await post(s, path, token, {}, { host: 'attacker.example', origin: 'http://attacker.example' });
    assert.equal(host.status, 403);
    assert.equal(host.headers['x-cel-refusal'], undefined);
  });
}

test('dashboard: absent inbox returns complete empty state on repeated HTTP reads', { timeout: 20000 }, async (t) => {
  const s = await boot(t, 'dash');
  for (let i = 0; i < 2; i++) {
    const res = await s.call('/api/state');
    assert.equal(res.status, 200);
    const state = JSON.parse(res.text);
    assert.deepEqual(state.inbox, []);
    assert.deepEqual(state.inboxBy, []);
    assert.deepEqual(state.inboxOpen, []);
  }
  assert.equal((await s.call('/')).status, 200);
});

// The checkpoint feed asks `python3 <cel root>/tools/checkpoint/gate.py` for
// every count. Beside the fixture bin: the real python3 and a copy of this
// checkout's tools/checkpoint with the tools/release/hygiene.py it imports
// ('missing' leaves gate.py's directory out, 'failing' makes gate.py exit
// non-zero); nothing else of the checkout or the box.
const python3 = (process.env.PATH || '').split(':').map((d) => join(d, 'python3')).find((p) => existsSync(p));
const withGate = async (s, gate = 'real') => {
  assert.ok(python3, 'python3 is on PATH');
  if (!existsSync(join(s.dir, 'bin/python3'))) await symlink(python3, join(s.dir, 'bin/python3'));
  const tools = join(s.dir, 'tools/checkpoint');
  await rm(tools, { recursive: true, force: true });
  if (gate === 'missing') return;
  await cp(join(root, 'tools/checkpoint'), tools, { recursive: true, filter: (src) => !src.includes('__pycache__') });
  await mkdir(join(s.dir, 'tools/release'), { recursive: true });
  await cp(join(root, 'tools/release/hygiene.py'), join(s.dir, 'tools/release/hygiene.py'));
  if (gate === 'failing') await writeFile(join(tools, 'gate.py'), 'import sys\nsys.exit(3)\n');
};
const checkpointCall = () => ({ kind: 'call', id: 'widget#7@' + 'a'.repeat(40), at: new Date().toISOString(), repo: 'widget', pr: 7, head: 'a'.repeat(40), call: 'ask', score: 25, floors: [], points: [], process: [], reasons: [] });

test('dashboard: the checkpoint feed is a read of one known workspace, and takes no writes', { timeout: 20000 }, async (t) => {
  const s = await boot(t, 'dash');
  await withGate(s);
  const token = await session(s);
  await mkdir(join(s.dir, '.cel/checkpoint'), { recursive: true });
  const call = checkpointCall();
  await writeFile(join(s.dir, '.cel/checkpoint/widget.jsonl'), JSON.stringify(call) + '\n');
  const res = await s.call('/api/v2/checkpoint?ws=test');
  assert.equal(res.status, 200);
  assert.equal(res.headers['cache-control'], 'no-store');
  const feed = JSON.parse(res.text);
  assert.deepEqual(feed.calls.map((c) => [c.ws, c.id, c.call]), [['test', call.id, 'ask']]);
  assert.deepEqual(feed.unavailable, []);
  assert.deepEqual(feed.products.map((p) => [p.product, p.unavailable === true, p.unlabelled]), [['widget', false, 1]]);
  assert.equal((await s.call('/api/v2/checkpoint?ws=nope')).status, 400);
  const headers = { origin: `http://127.0.0.1:${s.port}`, 'sec-fetch-site': 'same-origin' };
  assert.equal((await post(s, '/api/v2/checkpoint?ws=test', token, { label: 'land' }, headers)).status, 404);
  assert.equal((await readFile(join(s.dir, '.cel/checkpoint/widget.jsonl'), 'utf8')), JSON.stringify(call) + '\n');
});

test('dashboard: a checkpoint record gate.py cannot count is unavailable, never counted as zero', { timeout: 20000 }, async (t) => {
  const s = await boot(t, 'dash');
  await mkdir(join(s.dir, '.cel/checkpoint'), { recursive: true });
  await writeFile(join(s.dir, '.cel/checkpoint/widget.jsonl'), JSON.stringify(checkpointCall()) + '\n');
  const read = async () => JSON.parse((await s.call('/api/v2/checkpoint?ws=test')).text);
  // no python3 at all, then no gate.py, then a gate.py that fails
  for (const gate of [null, 'missing', 'failing']) {
    if (gate) await withGate(s, gate);
    const feed = await read();
    assert.deepEqual(feed.unavailable, ['checkpoint:test/widget'], String(gate));
    assert.deepEqual(feed.products, [{ ws: 'test', product: 'widget', unavailable: true }], String(gate));
    assert.deepEqual(feed.calls, [], String(gate));
  }
  // a failed count is not kept: once gate.py answers, the next ask counts the call
  await withGate(s);
  const feed = await read();
  assert.deepEqual(feed.unavailable, []);
  assert.deepEqual(feed.products.map((p) => [p.product, p.unavailable === true, p.unlabelled]), [['widget', false, 1]]);
});

// THE BACKLOG'S STAMP AND ITEM ANSWERS (b275, decided on #900): the first answer carries a stamp that holds while the items hold
// and moves when one changes; one item answers 404 only once its workspace's backlog and archive are read and hold no such item,
// 503 with words while either is still being read or cannot be read, and 404 for a workspace the first answer does not name.
const backlogBin = async (t, { items, archived = [], wait = false }) => {
  const bin = await mkdtemp(join(tmpdir(), 'cel-backlog-stamp-'));
  t.after(() => rm(bin, { recursive: true, force: true }));
  // the server runs with PATH set to the fixture bin alone, so the gate waits on builtins only (no sleep)
  const gate = wait ? `while [ ! -f "${bin}/go" ]; do :; done\n` : '';
  await writeFile(join(bin, 'cel'), `#!/bin/sh\necho "$*" >> "${bin}/calls"\n[ "$1 $2" = "backlog list" ] || exit 1\n${gate}case " $* " in *" --archived "*) printf '%s' '${JSON.stringify(archived)}' ;; *) printf '%s' '${JSON.stringify(items)}' ;; esac\n`, { mode: 0o700 });
  return bin;
};
const bootBacklog = async (t, opts) => {
  const bin = await backlogBin(t, opts);
  const s = await boot(t, 'dash', { CEL_DASH_CEL: join(bin, 'cel') });
  await session(s);
  await mkdir(join(s.dir, '.cel'), { recursive: true });
  return { s, bin };
};
const stampItems = [{ id: 'b1', product: 'widget', title: 'first', rank: 1, status: 'building', why: 'a why', acceptance: [], prs: [] }];

test('dashboard: the first answer carries a stamp that holds while the items hold and moves when one changes', { timeout: 20000 }, async (t) => {
  const first = await bootBacklog(t, { items: stampItems });
  const a = JSON.parse((await first.s.call('/api/v2/backlog?ws=test')).text);
  assert.equal(typeof a.stamp, 'string');
  const again = await bootBacklog(t, { items: stampItems });
  const b = JSON.parse((await again.s.call('/api/v2/backlog?ws=test')).text);
  assert.equal(b.stamp, a.stamp);
  const changed = await bootBacklog(t, { items: [{ ...stampItems[0], why: 'a changed why' }] });
  const c = JSON.parse((await changed.s.call('/api/v2/backlog?ws=test')).text);
  assert.notEqual(c.stamp, a.stamp);
});

test('dashboard: an item answers 503 while its workspace is still being read, 404 once read and absent, and 404 for a workspace not named', { timeout: 30000 }, async (t) => {
  const { s, bin } = await bootBacklog(t, { items: stampItems, wait: true });
  // cold start: the cel that reads the backlog is held (the first answer starts the read, as a page does); the item is not
  // known yet, so 503 with words, never 404
  await s.call('/api/v2/backlog?ws=test');
  const cold = await s.call('/api/v2/backlog/item?ws=test&product=widget&id=b9');
  assert.equal(cold.status, 503);
  const coldFeed = (await s.call('/api/v2/backlog?ws=test')).text;
  assert.match(cold.text, /still being read/, `cold answer ${cold.text}; first answer ${coldFeed}; calls ${await readFile(join(bin, 'calls'), 'utf8').catch(() => 'none')}`);
  // read and absent: the backlog and its archive are read and hold no b9 - a 404
  await writeFile(join(bin, 'go'), '');
  let answer = null;
  for (let i = 0; i < 100 && !answer; i++) {
    const got = JSON.parse((await s.call('/api/v2/backlog?ws=test')).text);
    if (!got.loading.length) answer = got;
    else await new Promise((r) => setTimeout(r, 100));
  }
  assert.ok(answer, 'the backlog never finished reading');
  const absent = await s.call('/api/v2/backlog/item?ws=test&product=widget&id=b9');
  assert.equal(absent.status, 404, `absent ${absent.text}; answer ${JSON.stringify(answer)}; calls ${await readFile(join(bin, 'calls'), 'utf8').catch(() => 'none')}`);
  // a workspace the first answer does not name is a 404 too (not the 400 the workspace filter gives)
  assert.equal((await s.call('/api/v2/backlog/item?ws=nope&product=widget&id=b1')).status, 404);
  // and an item it holds answers whole
  assert.equal((await s.call('/api/v2/backlog/item?ws=test&product=widget&id=b1')).status, 200);
});

test('dashboard: the backlog feed reads one known workspace, open and done items, with its PR reviews, and takes no writes', { timeout: 20000 }, async (t) => {
  const bin = await mkdtemp(join(tmpdir(), 'cel-backlog-'));
  const items = [
    { id: 'b2', product: 'widget', title: 'second', rank: 2, status: 'proposed', acceptance: [], prs: [] },
    { id: 'b1', product: 'widget', title: 'first', rank: 1, status: 'building', builder: 'widget-orch',
      acceptance: [{ id: 'a1', text: 'works', evidence: 'test' }], prs: [{ repo: 'widget', number: 7, url: null }] },
  ];
  const done = [{ id: 'b3', product: 'widget', title: 'third', rank: 3, status: 'accepted', acceptance: [], prs: [] }];
  // `backlog list` with every status answers the open and the done items, and `--archived` the archive (none here), as cel does
  await writeFile(join(bin, 'cel'), `#!/bin/sh\n[ "$1 $2" = "backlog list" ] || exit 1\ncase " $* " in *" --archived "*) printf '[]' ;; *) printf '%s' '${JSON.stringify([...items, ...done])}' ;; esac\n`, { mode: 0o700 });
  t.after(() => rm(bin, { recursive: true, force: true }));
  const s = await boot(t, 'dash', { CEL_DASH_CEL: join(bin, 'cel') });
  const token = await session(s);
  await mkdir(join(s.dir, '.cel'), { recursive: true });
  const reviews = JSON.stringify({ 'widget#7': { verdict: 'approved', by: 'widget-pr-7-review', head: 'a'.repeat(40), at: '2026-12-01T00:00:00Z' } });
  await writeFile(join(s.dir, '.cel/solo-reviews.json'), reviews);
  const res = await s.call('/api/v2/backlog?ws=test');
  assert.equal(res.status, 200);
  assert.equal(res.headers['cache-control'], 'no-store');
  const feed = JSON.parse(res.text);
  // the first answer holds the open items as rows, and no why, criteria or PRs of any
  assert.deepEqual(feed.items.map((i) => [i.ws, i.product, i.id, i.rank, i.status]), [['test', 'widget', 'b1', 1, 'building'], ['test', 'widget', 'b2', 2, 'proposed']]);
  assert.equal(feed.items.some((i) => 'prs' in i || 'acceptance' in i || 'why' in i), false);
  assert.deepEqual(feed.products.filter((p) => p.name === 'widget').map((p) => [p.name, p.state, p.done, p.top_rank]), [['widget', 'read', 1, 3]]);
  // the finished item is a list part; the open item whole is one item of its own (its PRs, criteria and reviews)
  const finished = JSON.parse((await s.call('/api/v2/backlog/list?ws=test&part=done')).text);
  assert.deepEqual(finished.items.map((i) => [i.id, i.status]), [['b3', 'accepted']]);
  const item = JSON.parse((await s.call('/api/v2/backlog/item?ws=test&product=widget&id=b1')).text).item;
  assert.deepEqual(item.prs, [{ repo: 'widget', number: 7, url: null, review: { verdict: 'approved', by: 'widget-pr-7-review', head: 'a'.repeat(40), at: '2026-12-01T00:00:00.000Z', note: null }, slots: [] }]);
  assert.deepEqual(item.acceptance, [{ id: 'a1', text: 'works', evidence: 'test' }]);
  assert.equal((await s.call('/api/v2/backlog/item?ws=test&product=widget&id=b9')).status, 404);
  assert.deepEqual([feed.loading, feed.unavailable], [[], []]);
  assert.equal((await s.call('/api/v2/backlog?ws=nope')).status, 400);
  const headers = { origin: `http://127.0.0.1:${s.port}`, 'sec-fetch-site': 'same-origin' };
  assert.equal((await post(s, '/api/v2/backlog?ws=test', token, { status: 'dropped' }, headers)).status, 404);
  assert.equal(await readFile(join(s.dir, '.cel/solo-reviews.json'), 'utf8'), reviews);
});

// b237: `cel backlog list --all` that cannot read one product's backlog answers its others and exits 1, naming the product and
// its file on stderr. The feed keeps the others, names that product as unreadable (its items are not shown), and shows its
// state as unavailable; a whole failure is still a failed read.
test('dashboard: a partial backlog answer keeps the other products and names the one whose file cannot be read', { timeout: 20000 }, async (t) => {
  const bin = await mkdtemp(join(tmpdir(), 'cel-backlog-partial-'));
  t.after(() => rm(bin, { recursive: true, force: true }));
  const tools = [{ id: 'b1', product: 'tools', title: 'tools open', rank: 1, status: 'ready', acceptance: [], prs: [] }];
  const cached = [{ id: 'b1', product: 'shop', title: 'shop cached', rank: 1, status: 'ready', acceptance: [], prs: [] }];
  await writeFile(join(bin, 'cel'), `#!/bin/sh\n[ "$1 $2" = "backlog list" ] || exit 1\ncase " $* " in *" --archived "*) printf '[]' ;; *) printf '%s' '${JSON.stringify([...cached, ...tools])}'; echo "cel backlog list: shop's backlog (/x/shop/backlog.yaml) cannot be read" >&2; exit 1 ;; esac\n`, { mode: 0o700 });
  const s = await boot(t, 'dash', { CEL_DASH_CEL: join(bin, 'cel') });
  await session(s);
  await mkdir(join(s.dir, '.cel'), { recursive: true });
  const feed = JSON.parse((await s.call('/api/v2/backlog?ws=test')).text);
  assert.deepEqual(feed.loading, []);
  assert.deepEqual(feed.unreadable, [{ ws: 'test', product: 'shop', part: 'backlog' }]);
  assert.deepEqual(feed.items.map((i) => [i.product, i.id]), [['tools', 'b1']]);
  assert.deepEqual(feed.products.filter((p) => p.name === 'shop').map((p) => p.state), ['unavailable']);
  assert.deepEqual(feed.products.filter((p) => p.name === 'tools').map((p) => p.state), ['read']);
});

test('dashboard: failed async state read returns 500 and the next request survives', { timeout: 20000 }, async (t) => {
  const s = await boot(t, 'dash');
  await mkdir(join(s.dir, 'inbox/test.jsonl'));
  assert.equal((await s.call('/api/state')).status, 500);
  await rm(join(s.dir, 'inbox/test.jsonl'), { recursive: true });
  assert.equal((await s.call('/api/state')).status, 200);
  await mkdir(join(s.dir, 'effects/broken.js'), { recursive: true });
  assert.equal((await s.call('/fx/broken.js')).status, 500);
  assert.equal((await s.call('/')).status, 200);
});

test('dashboard: all control mutations accept the current browser token', { timeout: 20000 }, async (t) => {
  const s = await boot(t, 'dash');
  // the app at / and the classic page at /classic carry the same token
  const tokenOf = async (path) => (await s.call(path)).text.match(/<meta name="cel-csrf-token" content="([^"]+)"/)[1];
  const token = await tokenOf('/');
  assert.equal(await tokenOf('/classic'), token);
  const headers = { origin: `http://127.0.0.1:${s.port}`, 'sec-fetch-site': 'same-origin' };
  for (const [path, body, status] of [
    ['/api/focus', { pane: 'w1:p1' }, 200],
    ['/api/client-log', { event: 'fixture' }, 204],
  ]) assert.equal((await post(s, path, token, body, headers)).status, status, path);
  assert.deepEqual((await readFile(join(s.dir, 'calls'), 'utf8')).trim().split('\n'), ['pane focus']);
  // the one remote-typing endpoint is gone
  assert.equal((await post(s, '/api/prompt', token, { target: 'w1:p1', message: 'x' }, headers)).status, 404);
});

test('dashboard: the client log writes only the allowed fields, each cut, with no control characters', { timeout: 20000 }, async (t) => {
  const s = await boot(t, 'dash');
  const token = await session(s);
  const headers = { origin: `http://127.0.0.1:${s.port}`, 'sec-fetch-site': 'same-origin' };
  // a page's report: its id has control characters and runs past the cap; a field that is not allowed carries a marker
  const id = `widget#7${'x'.repeat(200)}\u0007\nforged`;
  const res = await post(s, '/api/client-log', token, { event: 'break', page: '/risk', id, type: 'TypeError', place: 'a row', text: 'marker-server-7731', detail: 'd'.repeat(400) }, headers);
  assert.equal(res.status, 204);
  // an old caller's shape still answers 204, and is logged as its event
  assert.equal((await post(s, '/api/client-log', token, { event: 'fixture' }, headers)).status, 204);
  // the log comes through a pipe of its own, so the answer can be here before the line is
  const clientLines = () => s.logs().split('\n').filter((l) => l.includes(' CLIENT '));
  for (let i = 0; i < 100 && !clientLines().some((l) => l.endsWith('event=fixture')); i++) await new Promise((r) => setTimeout(r, 50));
  const lines = clientLines();
  const report = lines.find((l) => l.includes('event=break'));
  assert.ok(report, 'the break is logged');
  assert.ok(report.includes(' page=/risk ') && report.endsWith(' type=TypeError place=a row'), report);
  assert.equal(report.match(/ id=(\S*)/)[1], `widget#7${'x'.repeat(72)}`, 'the id is cut to 80 characters and has no control characters');
  assert.equal(report.match(/ detail=(\S*)/)[1].length, 300, 'a detail is cut to 300');
  assert.ok(!s.logs().includes('marker-server-7731'), 'a field the log does not name is never written');
  assert.ok(!s.logs().includes('forged'), 'control characters never split a line');
  assert.ok(lines.some((l) => l.endsWith('CLIENT event=fixture')), 'an old caller is logged as before');
});

test('dashboard: a burst of proxy asks shares one `cel services` read, and a failed read keeps the last good ports', { timeout: 30000 }, async (t) => {
  const s = await boot(t, 'dash');
  const token = await session(s);
  const up = createHttpServer((req, res) => res.end('upstream'));
  up.listen(0, '127.0.0.1');
  await once(up, 'listening');
  t.after(() => up.close());
  const port = up.address().port;
  await rm(join(s.dir, 'bin/cel'));
  await writeFile(join(s.dir, 'bin/cel'), `#!/bin/sh
case "$1" in
  services) echo x >> "$HOME/services-calls"; /bin/sleep 0.3
    [ -e "$HOME/services-fail" ] && exit 1
    printf '[{"port":${port},"workspace":"test"}]';;
  *) printf '{}';;
esac
`, { mode: 0o700 });
  const get = () => s.call(`/svc/${port}/x`, { headers: { 'x-cel-csrf': token } });
  const calls = async () => (await readFile(join(s.dir, 'services-calls'), 'utf8')).trim().split('\n').length;
  const burst = await Promise.all(Array.from({ length: 8 }, get));
  assert.deepEqual(burst.map((r) => `${r.status} ${r.text}`), Array(8).fill('200 upstream'));
  assert.equal(await calls(), 1);
  // past the 5 s budget, `cel services` fails: the proxy must not forget the port
  await writeFile(join(s.dir, 'services-fail'), '');
  await new Promise((r) => setTimeout(r, 5200));
  assert.equal((await get()).status, 200);
  assert.equal(await calls(), 2);
  // and the failed read holds off the next try for the same budget
  assert.equal((await get()).status, 200);
  assert.equal(await calls(), 2);
});

test('pages: stored feedback renders as text and the real chrome mutation handlers work', { timeout: 20000 }, async (t) => {
  const s = await boot(t, 'pages');
  const marker = '<img src=x onerror="globalThis.feedbackExecuted=true">';
  const quote = '<svg onload="globalThis.quoteExecuted=true"> & ordinary text';
  await mkdir(join(s.dir, '.meta'));
  await writeFile(join(s.dir, '.meta/t.html.json'), JSON.stringify({ pane: marker }));
  const token = await session(s);
  assert.equal((await post(s, '/api/feedback', token, { doc: 't.html', message: marker, quote })).status, 200);
  const receipt = JSON.parse((await s.call('/api/doc?name=t.html')).text).feedback[0];
  assert.equal(receipt.message, marker);
  assert.equal(receipt.quote, quote);
  assert.equal(receipt.pane, marker);
  const html = (await s.call('/t.html')).text;
  const elements = new Map();
  const element = (id) => {
    if (!elements.has(id)) elements.set(id, { style: {}, dataset: {}, value: '', innerHTML: '', textContent: '', addEventListener() {} });
    return elements.get(id);
  };
  const pending = new Set();
  const context = {
    document: { getElementById: element, querySelector: () => ({ content: token }) },
    location: { origin: `http://127.0.0.1:${s.port}` },
    navigator: { clipboard: { writeText: async () => {} } }, window: { isSecureContext: true },
    confirm: () => true, setTimeout: () => {}, URL,
    fetch: (url, options = {}) => {
      const promise = s.call(new URL(url).pathname + new URL(url).search, options).then((res) => ({
        ok: res.status >= 200 && res.status < 300, json: async () => JSON.parse(res.text), text: async () => res.text,
      }));
      pending.add(promise);
      promise.finally(() => pending.delete(promise));
      return promise;
    },
  };
  const settle = async () => {
    do { await Promise.all([...pending]); await new Promise(setImmediate); } while (pending.size);
  };
  runInNewContext(html.match(/<script>([\s\S]*?)<\/script>/)[1], context);
  await settle();
  assert.doesNotMatch(element('timeline').innerHTML, /<(?:img|svg|script)\b/i);
  assert.doesNotMatch(element('fbhist').innerHTML, /<(?:img|svg|script)\b/i);
  assert.ok(element('timeline').innerHTML.includes('&lt;img'));
  assert.ok(element('timeline').innerHTML.includes('&lt;svg'));
  assert.ok(element('fbhist').innerHTML.includes('&lt;img'));
  element('fbmsg').value = 'another ordinary <line> & "quote"';
  await element('fbsend').onclick();
  await settle();
  assert.equal(JSON.parse((await s.call('/api/doc?name=t.html')).text).feedback[0].message, 'another ordinary <line> & "quote"');
  element('ttl').value = '24';
  await element('visbtn').onclick();
  const shared = JSON.parse((await s.call('/api/doc?name=t.html')).text).public;
  assert.ok(shared.startsWith('https://share.example/'));
  await element('visbtn').onclick();
  assert.equal(JSON.parse((await s.call('/api/doc?name=t.html')).text).public, null);
});

test('pages: response construction errors do not crash later requests', { timeout: 20000 }, async (t) => {
  const s = await boot(t, 'pages');
  await mkdir(join(s.dir, '.versions/t.html'), { recursive: true });
  await writeFile(join(s.dir, '.versions/t.html/not-an-epoch.html'), 'old');
  assert.equal((await s.call('/api/doc?name=t.html')).status, 500);
  await rm(join(s.dir, '.versions/t.html/not-an-epoch.html'));
  assert.equal((await s.call('/api/doc?name=t.html')).status, 200);
  await mkdir(join(s.dir, 'directory.txt'));
  assert.equal((await s.call('/directory.txt')).status, 500);
  assert.equal((await s.call('/t.html?raw=1')).status, 200);
});

test('pages: a malformed JSON body is the caller\'s 400, not a server 500', { timeout: 20000 }, async (t) => {
  const s = await boot(t, 'pages');
  const token = await session(s);
  const raw = (path, body) => s.call(path, { method: 'POST', body,
    headers: { 'content-type': 'application/json', 'x-cel-csrf': token } });
  for (const path of ['/api/feedback', '/api/promote', '/api/revoke']) {
    for (const body of ['{not json', 'null', '[]', '"t.html"']) assert.equal((await raw(path, body)).status, 400, `${path} ${body}`);
  }
  assert.equal((await raw('/api/feedback', JSON.stringify({ doc: 't.html', message: 'x'.repeat(30000) }))).status, 413);
  assert.equal((await raw('/api/promote', JSON.stringify({ doc: 't.html', pad: 'x'.repeat(5000) }))).status, 413);
  assert.equal((await post(s, '/api/feedback', token, { doc: 't.html', message: 'still fine' })).status, 200);
});

test('pages: feedback is accepted only for a published document', { timeout: 20000 }, async (t) => {
  const s = await boot(t, 'pages');
  const token = await session(s);
  await mkdir(join(s.dir, 'folder.html'));
  await mkdir(join(s.dir, '.meta'));
  // a crafted sidecar for an unpublished name must not reach a pane
  await writeFile(join(s.dir, '.meta/ghost.html.json'), JSON.stringify({ pane: 'w9:p9' }));
  for (const doc of ['ghost.html', '.meta', '.hidden.html', 'folder.html', 'a\\b.html']) {
    assert.equal((await post(s, '/api/feedback', token, { doc, message: 'hello' })).status, 404, doc);
  }
  await assert.rejects(readFile(join(s.dir, 'calls')), { code: 'ENOENT' });
  await assert.rejects(readFile(join(s.dir, '.meta/feedback.log')), { code: 'ENOENT' });
  assert.equal((await post(s, '/api/feedback', token, { doc: 't.html', message: 'hello' })).status, 200);
  assert.equal(JSON.parse((await s.call('/api/doc?name=t.html')).text).feedback[0].message, 'hello');
});

test('public pages: arbitrary tunnel Host can read a live token, never private APIs', { timeout: 20000 }, async (t) => {
  const s = await boot(t, 'public');
  const token = randomBytes(12).toString('hex');
  await mkdir(join(s.dir, token));
  await writeFile(join(s.dir, token, 't.html'), '<p>shared</p>');
  await writeFile(join(s.dir, token, '.share.json'), JSON.stringify({ doc: 't.html', expires: null }));
  const headers = { host: 'any-random-tunnel.example' };
  const res = await s.call(`/${token}/t.html`, { headers });
  assert.equal(res.status, 200);
  assert.equal(res.text, '<p>shared</p>');
  for (const path of ['/t.html', '/api/session', '/api/doc?name=t.html']) assert.equal((await s.call(path, { headers })).status, 404);
  assert.equal((await post(s, '/api/promote', null, { doc: 't.html' }, headers)).status, 405);
});
