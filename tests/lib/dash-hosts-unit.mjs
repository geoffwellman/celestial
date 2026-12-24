// The dashboard's box figures and the Hosts & spend feed, against fixtures: the floor and the levels it
// gives, the monitor's log read in bounded tails and cached, the fall and the writers it names, the week per
// host, and the shell's disk line. Run by tests/dash-hosts.test.sh; exits non-zero on any failure.
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, utimesSync, writeFileSync } from 'node:fs';
import { hostname, tmpdir } from 'node:os';
import { join } from 'node:path';

const root = new URL('../../tools/dash/', import.meta.url);
const box = await import(new URL('box-facts.mjs', root));
const hosts = await import(new URL('hosts.mjs', root));
const { createShell } = await import(new URL('shell.mjs', root));

const { GIB, RECEIPT_TAIL_BYTES } = box;
const results = [];
const check = (name, fn) => {
  try {
    fn();
    results.push(`ok   ${name}`);
  } catch (err) {
    results.push(`FAIL ${name}\n${err.stack}`);
  }
};
const checkAsync = async (name, fn) => {
  try {
    await fn();
    results.push(`ok   ${name}`);
  } catch (err) {
    results.push(`FAIL ${name}\n${err.stack}`);
  }
};

const dir = () => mkdtempSync(join(tmpdir(), 'dash-hosts-'));
const passLine = (t, free, extra = {}) => JSON.stringify({ kind: 'pass', status: 'target-met', time: t, before_available_bytes: free, after_available_bytes: free, capacity_deficit_bytes: 0, observed_df_delta_bytes: 0, ...extra });

// ---- the floor and the levels -------------------------------------------------

check('floor is 20 GiB unset, and FREE_FLOOR_GB is read from the box name first, then the host name', () => {
  assert.equal(box.floorGib({}), 20);
  assert.equal(box.floorGib({ CEL_BOX_FREE_FLOOR_GB: '30' }), 30);
  assert.equal(box.floorGib({ CEL_HOST_FREE_FLOOR_GB: '30' }), 30);
  assert.equal(box.floorGib({ CEL_BOX_FREE_FLOOR_GB: '25', CEL_HOST_FREE_FLOOR_GB: '30' }), 25);
  assert.equal(box.floorGib({ CEL_BOX_FREE_FLOOR_GB: '0' }), 0, '0 turns the floor off');
  assert.equal(box.floorGib({ CEL_BOX_FREE_FLOOR_GB: 'lots' }), 20, 'not a whole number is the default');
  assert.equal(box.floorGib({ CEL_BOX_FREE_FLOOR_GB: '' }), 20, 'an empty value is the default');
});

check('disk level: amber below the floor, red below 10 GiB, exact edges on the good side', () => {
  assert.equal(box.diskLevel(20 * GIB, 20), 'ok', 'exactly the floor is not below it');
  assert.equal(box.diskLevel(20 * GIB - 1, 20), 'warn', 'a byte under the floor is amber');
  assert.equal(box.diskLevel(10 * GIB, 20), 'warn', 'exactly 10 GiB is amber, not red');
  assert.equal(box.diskLevel(10 * GIB - 1, 20), 'bad', 'a byte under 10 GiB is red');
  assert.equal(box.diskLevel(15 * GIB, 0), 'ok', 'a floor of 0 never makes amber');
  assert.equal(box.diskLevel(5 * GIB, 0), 'bad', 'red holds whatever the floor');
  assert.equal(box.diskLevel(null, 20), 'unknown', 'free space that cannot be read is unknown');
});

check('a mount reads as df reads it: free to this user, used percent rounded up', () => {
  const m = box.mountOf('/');
  assert.ok(m, 'statfs of / answers');
  assert.ok(m.free >= 0 && m.free <= m.total);
  assert.ok(Number.isInteger(m.used_pct) && m.used_pct >= 0 && m.used_pct <= 100);
  assert.equal(box.mountOf('/no/such/mount/here'), null);
});

check('memory and swap come from meminfo, in bytes; the used figure is total less MemAvailable', () => {
  const text = 'MemTotal:       16777216 kB\nMemAvailable:    4194304 kB\nSwapTotal:       2097152 kB\nSwapFree:         524288 kB\n';
  const { memory, swap } = box.memoryOf(text);
  assert.equal(memory.total, 16777216 * 1024);
  assert.equal(memory.used_pct, 75);
  assert.equal(swap.used_pct, 75);
  assert.deepEqual(box.memoryOf('nonsense'), { memory: null, swap: null });
});

// ---- the monitor's logs, read in bounded tails ---------------------------------

check('the monitor log is read as its last bounded tail, whole lines only, however large it has grown', () => {
  const d = dir();
  const lines = [];
  for (let i = 0; i < 24000; i += 1) lines.push(passLine(1000000 + i * 600, 50 * GIB + i));
  writeFileSync(join(d, 'receipts.jsonl'), `${lines.join('\n')}\n`);
  const tail = box.readTail(join(d, 'receipts.jsonl'));
  assert.ok(tail.size > RECEIPT_TAIL_BYTES, 'the fixture is larger than the bound');
  assert.ok(tail.text.length <= RECEIPT_TAIL_BYTES, `read ${tail.text.length} bytes, bound is ${RECEIPT_TAIL_BYTES}`);
  assert.equal(tail.text[0], '{', 'the first line read is whole');
  const samples = box.passSamples(tail.text);
  assert.equal(samples[samples.length - 1].t, 1000000 + 23999 * 600, 'the newest pass is the last line');
  assert.ok(samples.length < 24000, 'only the tail is parsed');
});

check('the monitor state is cached by the log\'s size and mtime: an unchanged log is not read again', () => {
  const d = dir();
  writeFileSync(join(d, 'receipts.jsonl'), `${passLine(1000, 60 * GIB)}\n${passLine(1600, 59 * GIB)}\n`);
  const cache = {};
  const a = box.monitorState(d, 2000, cache);
  const samplesFirst = cache.samples;
  const b = box.monitorState(d, 2000, cache);
  assert.equal(cache.samples, samplesFirst, 'the same parsed samples are reused');
  assert.deepEqual(a.fall, b.fall);
});

check('a monitor that never ran reads as absent, with nothing invented about its passes', () => {
  const d = dir();
  const m = box.monitorState(d, 2000, {});
  assert.equal(m.receipts, 'absent');
  assert.equal(m.last_pass, null);
  assert.equal(m.fall, null);
  assert.equal(m.writers, null);
});

check('the last pass is stale after 30 minutes without one', () => {
  const d = dir();
  writeFileSync(join(d, 'receipts.jsonl'), `${passLine(1000, 60 * GIB)}\n`);
  assert.equal(box.monitorState(d, 1000 + 1800 + 1, {}).stale, true);
  assert.equal(box.monitorState(d, 1000 + 600, {}).stale, false);
});

check('the fall is the change over the last hour of passes, in GiB an hour; a short span is not reported', () => {
  const t0 = 100000;
  const samples = [
    { t: t0, free: 80 * GIB },
    { t: t0 + 1800, free: 78 * GIB },
    { t: t0 + 3600, free: 76 * GIB },
  ];
  assert.equal(box.fallOf(samples, t0 + 3600).gib_per_h, 4);
  assert.equal(box.fallOf(samples, t0 + 3600).span_s, 3600);
  assert.equal(box.fallOf([{ t: t0, free: 80 * GIB }, { t: t0 + 300, free: 79 * GIB }], t0 + 300).gib_per_h, null, 'five minutes is not enough');
  assert.equal(box.fallOf([], t0), null);
  const rose = box.fallOf([{ t: t0, free: 70 * GIB }, { t: t0 + 3600, free: 80 * GIB }], t0 + 3600);
  assert.ok(rose.gib_per_h < 0, 'a cleanup inside the hour reads as a rise');
});

check('the writers are the docker classes the monitor named, in decimal sizes, largest first', () => {
  const df = [
    '{"Active":"2","Reclaimable":"16.38kB (0%)","Size":"3.109MB","TotalCount":"3","Type":"Containers"}',
    '{"Active":"3","Reclaimable":"4.755GB (83%)","Size":"5.664GB","TotalCount":"5","Type":"Images"}',
    '{"Active":"0","Reclaimable":"69.98MB (100%)","Size":"69.98MB","TotalCount":"1","Type":"Local Volumes"}',
    '{"Active":"0","Reclaimable":"0B","Size":"0B","TotalCount":"0","Type":"Build Cache"}',
  ].join('\n');
  const w = box.writersOf(df);
  assert.deepEqual(w.map((r) => r.name), ['Images', 'Local Volumes', 'Containers', 'Build Cache']);
  assert.equal(w[0].size, 5664000000);
  assert.equal(w[0].reclaimable, 4755000000);
  assert.equal(w[2].size, 3109000);
  assert.equal(w[1].reclaimable, 69980000);
  assert.deepEqual(box.writersOf('not json'), []);
});

// ---- the shell's box card: cheap, and it carries the disk line -------------------

check('the shell reads the box without the monitor logs, and the disk line is its level and free space', async () => {
  const calls = [];
  const fake = (opts) => {
    calls.push(opts);
    return {
      host: 'box-x', load: { one: 1.25, five: 1, fifteen: 0.5 }, cores: 8,
      memory: { used_pct: 42 },
      disk: { free: 15 * GIB, used_pct: 90, floor_gib: 20, level: 'warn' },
    };
  };
  const shell = createShell({ v2: async (req, res) => res.writeHead(200).end('{"runs":[],"loading":[]}'), box: fake });
  let body = '';
  const res = { writeHead() { return this; }, end(t) { body = t; return this; } };
  assert.equal(await shell.handle({ method: 'GET', url: '/api/v2/shell?ws=all' }, res), true);
  const parsed = JSON.parse(body);
  assert.equal(calls[0].monitor, false, 'the page shell does not read the monitor logs');
  assert.equal(parsed.box.ram_pct, 42);
  assert.equal(parsed.box.load, 1.25);
  assert.deepEqual(parsed.box.disk, { free: 15 * GIB, used_pct: 90, floor_gib: 20, level: 'warn' });
});

check('the shell feed\'s box read stays cheap: an average well under the page budget, on the live box', () => {
  const n = 200;
  const t0 = performance.now();
  for (let i = 0; i < n; i += 1) box.boxFacts({ monitor: false });
  const perCall = (performance.now() - t0) / n;
  // a generous bound: the read is a statfs and two /proc files; the live measurement is in the evidence
  assert.ok(perCall < 20, `box read takes ${perCall.toFixed(3)} ms per call`);
});

// ---- the Hosts & spend feed ---------------------------------------------------

const NOW = Date.UTC(2026, 11, 17, 9, 0, 0) / 1000; // seconds, 17 Dec 2026 09:00 UTC
const iso = (s) => new Date(s * 1000).toISOString();

check('a step counts where it ran once it has ended; an unended step is not counted', () => {
  const run = {
    steps: [
      { id: 'a', runs_on: 'host', active_secs: 3600, ended_at: iso(NOW - 3600) },
      { id: 'b', runs_on: { image: 'code', sandbox: 'daytona', size: null }, active_secs: 7200, ended_at: iso(NOW - 7200) },
      { id: 'c', runs_on: 'host', active_secs: 0, ended_at: null },
    ],
  };
  const rows = hosts.stepRowsOf(run);
  assert.equal(rows.length, 2);
  assert.equal(rows[0].host, hosts.THIS_BOX);
  assert.equal(rows[1].host, 'daytona');
  assert.equal(rows[1].active_secs, 7200);
});

check('the week per host: steps, agent hours and their own cost in the last seven days; this box is listed first', () => {
  const steps = [
    { host: hosts.THIS_BOX, ended_s: NOW - 3600, active_secs: 7200, cost_usd: 0 },
    { host: 'daytona', ended_s: NOW - 86400, active_secs: 1800, cost_usd: 1.5 },
    { host: 'daytona', ended_s: NOW - 7200, active_secs: 0, cost_usd: 0 },
    { host: hosts.THIS_BOX, ended_s: NOW - 8 * 86400, active_secs: 99999, cost_usd: 0 }, // outside the week
  ];
  const rows = hosts.weekOf({ steps, nowS: NOW });
  const me = rows.find((r) => r.host === hosts.THIS_BOX);
  const daytona = rows.find((r) => r.host === 'daytona');
  assert.equal(me.steps, 1);
  assert.equal(me.agent_hours, 2);
  assert.equal(me.spend_usd, null, 'this box shows a dash');
  assert.equal(daytona.steps, 2);
  assert.equal(daytona.agent_hours, 0.5);
  assert.equal(daytona.spend_usd, 1.5, 'the steps\' own cost, and the ledger is not added in');
  assert.equal(rows[0].host, hosts.THIS_BOX, 'this box is listed first');
});

check('the ledger: this month\'s spend and today\'s sandbox offloads with their reason; a torn line is skipped', () => {
  const text = [
    JSON.stringify({ ts: NOW - 60, month: '2026-12', provider: 'daytona', usd: 1.25, run: { where: 'sandbox', why: 'memory pressure' } }),
    JSON.stringify({ ts: NOW - 120, month: '2026-12', provider: 'daytona', usd: 0.75, run: { where: 'sandbox', why: 'memory pressure' } }),
    JSON.stringify({ ts: NOW - 180, month: '2026-11', provider: 'daytona', usd: 9 }),
    '{"ts": 17',
  ].join('\n');
  const ledger = hosts.ledgerOf(text);
  assert.equal(ledger.length, 3);
  const t = hosts.ledgerTotals(ledger, NOW, new Date(NOW * 1000));
  assert.equal(t.month_usd, 2);
  assert.deepEqual(t.offloads_today, { count: 2, why: 'memory pressure' });
});

await checkAsync('the hosts feed: a run outside the week is not read, an unchanged run is not shown again, and an unread list is null', async () => {
  const d = dir();
  mkdirSync(join(d, 'cel', 'sandbox'), { recursive: true });
  writeFileSync(join(d, 'cel', 'sandbox', 'spend.jsonl'), `${JSON.stringify({ ts: NOW - 60, month: '2026-12', provider: 'daytona', usd: 3, kind: 'compute' })}\n`);
  const shows = [];
  const runs = [
    { ws: 'plane', product: 'celestial', id: 'r1', updated_at: iso(NOW - 3600) },
    { ws: 'plane', product: 'celestial', id: 'old', updated_at: iso(NOW - 30 * 86400) },
  ];
  const feed = hosts.createHosts({
    env: { XDG_DATA_HOME: d },
    now: () => NOW * 1000,
    sources: {
      sandboxList: async () => [{ id: 's1', state: 'running', provider: 'daytona', owner: 'celestial-orch', workspace: 'plane', purpose: 'agent', life: { history: [{ state: 'running', at: NOW - 100 }] } }],
      ceiling: async () => null,
      runs: async () => runs,
      show: async (r) => { shows.push(r.id); return { steps: [{ id: 'implement', runs_on: { sandbox: 'daytona' }, active_secs: 3600, ended_at: iso(NOW - 1800) }] }; },
    },
  });
  const first = await feed();
  assert.deepEqual(shows, ['r1'], 'only the week\'s run is read');
  assert.equal(first.sandboxes.ceiling_usd, 100, 'the default ceiling when none is set');
  assert.equal(first.sandboxes.running[0].owner, 'celestial-orch');
  assert.equal(first.sandboxes.month_usd, 3);
  assert.equal(first.sandboxes.kept, 1, 'every sandbox listed is kept, running or stopped');
  const daytona = first.week.rows.find((r) => r.host === 'daytona');
  assert.equal(daytona.steps, 1);
  assert.equal(daytona.agent_hours, 1);
  assert.equal(first.week.runs_read, 1);
  await feed();
  assert.deepEqual(shows, ['r1'], 'an unchanged run is served from the cache');

  const blind = hosts.createHosts({
    env: { XDG_DATA_HOME: d },
    now: () => NOW * 1000,
    sources: { sandboxList: async () => null, ceiling: async () => 50, runs: async () => null, show: async () => null },
  });
  const none = await blind();
  assert.equal(none.sandboxes, null, 'a sandbox list that could not be read is unknown');
  assert.equal(none.week, null, 'runs that could not be read are unknown');
});

checkAsync('the hosts parts: the sandboxes answer while the week\'s runs are still unread, never behind them', async () => {
  const d = mkdtempSync(join(tmpdir(), 'hosts-parts-'));
  const runsHeld = Promise.withResolvers();
  const feed = hosts.createHosts({
    env: { XDG_DATA_HOME: d },
    now: () => NOW * 1000,
    sources: { sandboxList: async () => [], ceiling: async () => 50, runs: () => runsHeld.promise, show: async () => null },
  });
  const sb = await feed.sandboxes();
  assert.deepEqual(sb.running, [], 'the sandbox list answers with the runs still held');
  assert.equal(sb.ceiling_usd, 50);
  runsHeld.resolve([]);
  const wk = await feed.week();
  assert.deepEqual(wk.rows.map((r) => r.host), [hostname()], 'the week answers once its runs arrive');
});

check('the monitor status: a torn status.json is not cached, so the rewrite is read (same size and mtime)', () => {
  const d = dir();
  const torn = '{"target_bytes":2000000000,';
  const good = JSON.stringify({ target_bytes: 2000000000 });
  assert.equal(good.length, torn.length, 'same size, so only the content tells them apart');
  const file = join(d, 'status.json');
  const when = new Date(1700000000000);
  writeFileSync(file, torn);
  utimesSync(file, when, when);
  const cache = {};
  assert.equal(box.monitorState(d, 2000, cache).target_gib, null, 'the torn file is unread');
  writeFileSync(file, good);
  utimesSync(file, when, when);
  assert.equal(box.monitorState(d, 2000, cache).target_gib, 1.86, 'the rewrite is read');
});

await checkAsync('the hosts feed: a run is shown at most forty times a refresh, four at a time; an open one is read with the rest', async () => {
  const d = dir();
  mkdirSync(join(d, 'cel', 'sandbox'), { recursive: true });
  writeFileSync(join(d, 'cel', 'sandbox', 'spend.jsonl'), `${JSON.stringify({ ts: NOW - 60, month: '2026-12', provider: 'daytona', usd: 3, kind: 'compute' })}\n`);
  const runs = [];
  for (let i = 0; i < 60; i++) runs.push({ ws: 'plane', product: 'celestial', id: `f${i}`, status: 'done', updated_at: iso(NOW - 60 - i) });
  runs.push({ ws: 'plane', product: 'celestial', id: 'live', status: 'running', updated_at: iso(NOW - 5) });
  const shows = [];
  let inFlight = 0;
  let peak = 0;
  const feed = hosts.createHosts({
    env: { XDG_DATA_HOME: d },
    now: () => NOW * 1000,
    sources: {
      sandboxList: async () => [],
      ceiling: async () => null,
      runs: async () => runs,
      show: async (r) => {
        shows.push(r.id);
        inFlight += 1;
        peak = Math.max(peak, inFlight);
        await new Promise((res) => setTimeout(res, 5));
        inFlight -= 1;
        return { steps: [] };
      },
    },
  });
  const first = await feed();
  assert.equal(shows.length, 40, 'forty shown on the first refresh');
  assert.ok(peak > 1 && peak <= 4, `four at a time, a peak of ${peak}`);
  assert.equal(shows.includes('live'), true, 'an open run is read as it stands');
  assert.equal(first.week.runs_unread, 21, 'the rest wait for the next refresh');
  const second = await feed();
  assert.equal(shows.length, 61, 'the rest are shown on the next refresh');
  assert.equal(new Set(shows).size, 61, 'no run is shown twice');
  assert.equal(second.week.runs_unread, 0);
  await feed();
  assert.equal(shows.length, 61, 'an unchanged run is not shown again');
});

await checkAsync('an open run counts the steps that ended in the week, not its running one; it is read again once it changes', async () => {
  const d = dir();
  mkdirSync(join(d, 'cel', 'sandbox'), { recursive: true });
  writeFileSync(join(d, 'cel', 'sandbox', 'spend.jsonl'), '');
  let updated = iso(NOW - 600);
  const shows = [];
  const feed = hosts.createHosts({
    env: { XDG_DATA_HOME: d },
    now: () => NOW * 1000,
    sources: {
      sandboxList: async () => [],
      ceiling: async () => null,
      runs: async () => [{ ws: 'plane', product: 'celestial', id: 'open', status: 'running', updated_at: updated }],
      show: async (r) => {
        shows.push(r.id);
        return { steps: [
          { id: 'implement', runs_on: { sandbox: 'daytona' }, active_secs: 3600, ended_at: iso(NOW - 1800) },
          { id: 'review', runs_on: { sandbox: 'daytona' }, active_secs: 900, ended_at: null },
        ] };
      },
    },
  });
  const first = await feed();
  assert.deepEqual(shows, ['open'], 'the open run is read');
  const daytona = first.week.rows.find((r) => r.host === 'daytona');
  assert.equal(daytona.steps, 1, 'only the step that ended is counted');
  assert.equal(daytona.agent_hours, 1, 'with its own active time');
  assert.equal(first.week.runs_read, 1);
  await feed();
  assert.deepEqual(shows, ['open'], 'unchanged since, so served from the cache');
  updated = iso(NOW - 60);
  await feed();
  assert.deepEqual(shows, ['open', 'open'], 'read again once its updated_at has moved');
});

check('the week: a sandbox row sums its steps\' own cost in the week; this box is keyed by the hostname and its spend is a dash', () => {
  const steps = [
    { host: 'daytona', ended_s: NOW - 100, active_secs: 60, cost_usd: 0.5 },
    { host: 'daytona', ended_s: NOW - 200, active_secs: 60, cost_usd: 0.25 },
    { host: 'daytona', ended_s: NOW - 8 * 86400, active_secs: 60, cost_usd: 9 },
    { host: hosts.THIS_BOX, ended_s: NOW - 100, active_secs: 3600, cost_usd: 0 },
  ];
  const rows = hosts.weekOf({ steps, nowS: NOW });
  const d = rows.find((r) => r.host === 'daytona');
  assert.equal(d.spend_usd, 0.75, 'the steps in the week, by their own cost');
  assert.equal(d.steps, 2);
  const me = rows.find((r) => r.host === hosts.THIS_BOX);
  assert.equal(hosts.THIS_BOX, hostname());
  assert.equal(me.kind, 'this box');
  assert.equal(me.spend_usd, null);
});

await checkAsync('the box agent count: never held for a read, the last count kept through a failed one, read again once its ttl has passed', async () => {
  const settle = () => new Promise((r) => setTimeout(r, 5));
  let t = NOW * 1000;
  let next = 21;
  let fail = false;
  const reads = [];
  const count = hosts.createAgentCount({
    now: () => t,
    read: async () => {
      reads.push(next);
      if (fail) throw new Error('the roster is slow');
      return next;
    },
  });
  assert.equal(count(), null, 'the first ask is not held for the read');
  await settle();
  assert.deepEqual(count(), { count: 21, at: iso(NOW) }, 'the count once read, with its age');
  t += 5000;
  assert.equal(count().count, 21);
  await settle();
  assert.equal(reads.length, 1, 'not read again inside the ttl');
  t += 20000;
  next = 30;
  count();
  await settle();
  assert.equal(count().count, 30, 'read again past the ttl');
  t += 20000;
  fail = true;
  count();
  await settle();
  assert.equal(count().count, 30, 'a failed read keeps the last count');
  assert.equal(reads.length, 3);
  t += 5000;
  count();
  await settle();
  assert.equal(reads.length, 3, 'a failed read is not retried on every ask: the next one waits out the ttl');
  t += 20000;
  count();
  await settle();
  assert.equal(reads.length, 4, 'and is tried again once the ttl has passed');
});

await checkAsync('the box agent count: a read that never answers is given up, and the count is read again', async () => {
  const settle = (ms = 5) => new Promise((r) => setTimeout(r, ms));
  let t = NOW * 1000;
  let hang = true;
  let reads = 0;
  const count = hosts.createAgentCount({
    now: () => t,
    readMs: 20,
    read: () => { reads += 1; return hang ? new Promise(() => {}) : Promise.resolve(7); },
  });
  count();
  await settle(40);
  hang = false;
  t += 20000;
  count();
  await settle();
  assert.equal(reads, 2, 'a hung read does not keep the next one out');
  assert.deepEqual(count(), { count: 7, at: iso(NOW + 20) });
});

await checkAsync('the box agent count through the roster cache: no count (not 0) until a good read, and a failing roster keeps its last read time', async () => {
  const settle = (ms = 5) => new Promise((r) => setTimeout(r, ms));
  const { createCached } = await import(new URL('cached.mjs', root));
  const { cache, cached } = createCached();
  let roster = undefined;
  const agents = () => cached('agents', 1, async () => roster, []);
  let t = Date.now();
  // the read v2 hands in: the count and its time come from the cache's own record of the last good roster read
  const read = async () => {
    const list = await agents();
    const e = cache.agents;
    if (!e || e.v === undefined || !e.good) return null;
    return { count: list.length, at: e.good };
  };
  const count = hosts.createAgentCount({ now: () => t, read });
  count();
  await settle();
  assert.equal(count(), null, 'a roster that has never read is no count, not 0 agents');
  roster = ['a', 'b', 'c'];
  t += 20000;
  count();
  await settle();
  const good = count();
  assert.equal(good.count, 3);
  roster = undefined;
  await settle(20);
  t += 20000;
  count();
  await settle();
  assert.deepEqual(count(), good, 'a failing roster keeps the count and the time of its last good read');
});

const failed = results.filter((r) => r.startsWith('FAIL'));
for (const r of results) console.log(r);
console.log(`${results.length - failed.length} passed, ${failed.length} failed`);
process.exitCode = failed.length ? 1 : 0;
