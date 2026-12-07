// TALK: the owner talks an idea through with a product's lead by voice
// (docs/talk.md). The server's half: it grants a session, serves the voice
// model's tools, counts the spend and hands the talk to <product>-lead.
//
// A PROVIDER ADAPTER is what Talk needs of a live voice service; the Talk
// screen and the lead handoff never see which one runs. One implementation
// today, Gemini Live (talk-gemini.mjs):
//   name, label         - what the screen says is talking
//   configured()        - whether its key is on this box; never the key
//   missingLine         - what to do when it is not
//   usdPerMinute, rateSource - the rate a granted minute is counted at, and where it came from
//   startMs             - how long a granted session can still be OPENED
//                         after its grant (the token's start window)
//   grant(cfg, minutes) - mint a single-use, short-lived session for the
//                         browser with cfg {model, voice, system, tools}
//                         locked in it: { connect, expiresAt }
//   check(cfg)          - open a REAL session and wait for a reply:
//                         { ok, line, setupComplete, setupMs, firstReplyMs, reply, closeCode, closeReason }
//   explainClose(code, reason) - one plain line for a close the owner must
//                         act on, else null
//
// The browser opens the session itself, so the model's tool calls arrive
// there: it relays each to POST /api/talk/tool, and every call is answered
// HERE, for the product the session was granted for - never one the browser
// or the model names. The voice model reads; it never writes the backlog.
//
// SHARED STATE IS CHANGED UNDER A LOCK. Every dashboard on the box (one per
// workspace) writes the same spend ledger and talk files, so a read that
// decides a write - the cap check before a reservation, a session's draft
// list, whether a talk has ended - happens with the write under one lock
// file (withLock). The locked lines are synchronous, so no other request in
// this process can run between them either; nothing awaits under a lock.
import { existsSync, mkdirSync, readFileSync, readdirSync, statSync, writeFileSync, appendFileSync, renameSync, openSync, writeSync, closeSync, unlinkSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { randomBytes } from 'node:crypto';
import { store } from './store.mjs';

// A lock file held for a few synchronous lines; it names its holder's pid.
// A holder that died inside them (or a pid since reused by this process) no
// longer holds it; one being written for over ten seconds is abandoned.
const NAP = new Int32Array(new SharedArrayBuffer(4));
const living = (pid) => { try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; } };
export const withLock = (file, fn, waitMs = 5000) => {
  const until = Date.now() + waitMs;
  let fd;
  for (;;) {
    try { fd = openSync(file, 'wx', 0o600); break; } catch (e) {
      if (e.code !== 'EEXIST') throw e;
    }
    let held = '';
    try { held = readFileSync(file, 'utf8'); } catch { continue; }
    const pid = Number(held);
    let dead = pid > 0 ? pid === process.pid || !living(pid) : false;
    if (!(pid > 0)) { try { dead = Date.now() - statSync(file).mtimeMs > 10000; } catch { continue; } }
    if (dead) {
      try { if (readFileSync(file, 'utf8') === held) unlinkSync(file); } catch { /* gone already */ }
      continue;
    }
    if (Date.now() > until) throw Object.assign(new Error('Talk is busy on another request; try again.'), { code: 503 });
    Atomics.wait(NAP, 0, 0, 5);
  }
  try {
    writeSync(fd, String(process.pid));
    return fn();
  } finally {
    closeSync(fd);
    try { unlinkSync(file); } catch { /* removed by a breaker */ }
  }
};

const ID = /^[0-9a-f]{8}$/;
const ITEM = /^b\d{1,6}$/;
const PRODUCT = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;
const DEFAULTS = { provider: 'gemini', monthly_cap_usd: 20, session_minutes: 10, model: 'gemini-4-live', voice: 'Kore' };
const PAGE_MAX = 12000;
const MAIL_TRANSCRIPT_MAX = 60000;
// a talk's tools answer until a minute past its expiry; past that, a talk
// nobody ended is swept (sweep, below)
const GRACE_MS = 60000;
// the page says it is alive every 30 s (and the browser may stretch a
// timer in a background tab to a minute): a talk that never ended is
// counted up to two minutes past the last time it was heard from
const ALIVE_SLACK_MS = 120000;
const iso = (t) => new Date(t).toISOString();

const money = (usd) => `USD ${usd.toFixed(2)}`;
const monthOf = (t) => new Date(t).toISOString().slice(0, 7);
const resetOf = (t) => {
  const d = new Date(t);
  return new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, 1));
};
const dayText = (d) => d.toLocaleDateString('en-GB', { day: 'numeric', month: 'long', year: 'numeric', timeZone: 'UTC' });

// The tools as JSON Schema, which the Live API takes as function declarations.
// Every one takes an optional `product`: one that is not this talk's is
// refused, so the model cannot be talked into reading another product.
const PRODUCT_ARG = { product: { type: 'string', description: 'The product this is about. Only the product of this talk is open; leave it out.' } };
export const TOOLS = [
  { name: 'list_backlog', description: "List this product's backlog items in rank order: id, title, status, rank.", parameters: { type: 'object', properties: { status: { type: 'string', description: 'Only items with this status: proposed, ready, building, built, accepted, rejected, landed or dropped.' }, ...PRODUCT_ARG } } },
  { name: 'show_item', description: 'Read one backlog item whole: why, acceptance criteria, status, linked PRs.', parameters: { type: 'object', properties: { id: { type: 'string', description: 'The item id, like b12.' }, ...PRODUCT_ARG }, required: ['id'] } },
  { name: 'list_pages', description: "List this product's plan and spec pages by name.", parameters: { type: 'object', properties: { ...PRODUCT_ARG } } },
  { name: 'read_page', description: 'Read one plan or spec page by the name list_pages gave.', parameters: { type: 'object', properties: { name: { type: 'string' }, ...PRODUCT_ARG }, required: ['name'] } },
  { name: 'list_open_prs', description: "List this product's open pull requests.", parameters: { type: 'object', properties: { ...PRODUCT_ARG } } },
  {
    name: 'draft_item',
    description: 'Note a candidate backlog item the owner wants. It only collects a draft for the lead, who decides whether to add it after the talk; it adds nothing.',
    parameters: {
      type: 'object',
      properties: {
        title: { type: 'string', description: 'What to build, one line.' },
        why: { type: 'string', description: 'The problem, who it is for, what is in and out of scope.' },
        criteria: { type: 'array', items: { type: 'string' }, description: 'Checks another agent could run to judge the result.' },
        ...PRODUCT_ARG,
      },
      required: ['title', 'why'],
    },
  },
];

const systemFor = (ws, product) => [
  `You are the voice of ${product}-lead, the lead of the product "${product}" in the workspace "${ws}". The owner is talking an idea through with you.`,
  'Speak plain English in short turns. Ask a question when something is unclear.',
  "You can read this product's backlog (list_backlog, show_item), its plan and spec pages (list_pages, read_page) and its open pull requests (list_open_prs). Look before you answer about them.",
  'You cannot add, edit, rank, sign off or drop backlog items, and you never say you did. When the owner asks for something to be built or changed in the product, that is an item to draft, not something you do yourself: capture it with draft_item, in his words - a title, why it matters, and criteria someone could check. Ask what you need to fill those in.',
  'When the talk ends, the transcript and the drafts go to the lead, who turns the drafts into proposed items, ranks them and replies to the owner.',
  `Only ${product} is open to you. If the owner asks about another product, say this talk is about ${product}.`,
].join('\n');

export const createTalk = ({ run, CEL, CEL_ROOT, STATE_DIR, workspaces, openPrs, providers, configFile, now = () => Date.now() }) => {
  const DIR = join(STATE_DIR, 'talk');
  const SESSIONS = join(DIR, 'sessions');
  const SPEND = join(DIR, 'spend.jsonl');
  const CHECK = join(DIR, 'check.json');
  const ensureDir = (d) => mkdirSync(d, { recursive: true, mode: 0o700 });

  // box config, `talk:` in cel's config.yaml; read per ask, so an edit
  // takes effect without a restart
  const config = async () => {
    let doc = {};
    if (existsSync(configFile())) {
      try { doc = JSON.parse(await run('yq', ['-c', '.talk // {}', configFile()], 5000) || '{}') || {}; } catch { doc = {}; }
    }
    const num = (v, d, lo, hi) => (Number.isFinite(Number(v)) && Number(v) >= lo && Number(v) <= hi ? Number(v) : d);
    const c = {
      provider: typeof doc.provider === 'string' && providers[doc.provider] ? doc.provider : DEFAULTS.provider,
      cap: num(doc.monthly_cap_usd, DEFAULTS.monthly_cap_usd, 0, 100000),
      minutes: Math.floor(num(doc.session_minutes, DEFAULTS.session_minutes, 1, 60)),
      model: typeof doc.model === 'string' && /^[A-Za-z0-9._-]{1,80}$/.test(doc.model) ? doc.model : DEFAULTS.model,
      voice: typeof doc.voice === 'string' && /^[A-Za-z0-9._-]{1,80}$/.test(doc.voice) ? doc.voice : DEFAULTS.voice,
    };
    const p = providers[c.provider];
    c.rate = num(doc.usd_per_minute, p.usdPerMinute, 0, 100);
    c.rateSource = doc.usd_per_minute !== undefined && c.rate !== p.usdPerMinute ? 'talk.usd_per_minute in the box config' : p.rateSource;
    return c;
  };

  // ---- spend: one line per grant (a reservation, written before the
  // provider is asked), refund, settle and check, counted per UTC month
  const spendRows = () => { try { return store.jsonl(SPEND); } catch { return []; } };
  const spent = (t = now()) => {
    const m = monthOf(t);
    return Math.max(0, spendRows().filter((r) => r.month === m).reduce((s, r) => s + (Number(r.usd) || 0), 0));
  };
  const record = (row) => {
    ensureDir(DIR);
    appendFileSync(SPEND, `${JSON.stringify({ at: new Date(now()).toISOString(), month: monthOf(now()), ...row, usd: Math.round(row.usd * 1e6) / 1e6 })}\n`, { mode: 0o600 });
  };
  const budget = (c) => {
    const used = spent();
    return { used: Math.round(used * 10000) / 10000, cap: c.cap, resets: resetOf(now()).toISOString().slice(0, 10), rate: c.rate, rate_source: c.rateSource, session_minutes: c.minutes, session_usd: Math.round(c.minutes * c.rate * 10000) / 10000 };
  };
  const capLine = (c, need) => {
    const used = spent();
    if (used + need <= c.cap + 1e-9) return null;
    return `Talk is off until ${dayText(resetOf(now()))}: this month's voice spend is ${money(used)} of its ${money(c.cap)} cap, and a talk can cost up to ${money(need)}.`;
  };
  // The cap check and the reservation it allows, under the ledger's lock:
  // N grants at once, from any dashboard, cannot all pass a cap that fits one.
  const reserve = (c, need, row) => {
    ensureDir(DIR);
    return withLock(`${SPEND}.lock`, () => {
      const over = capLine(c, need);
      if (!over) record({ ...row, usd: need });
      return over;
    });
  };
  // A talk's spend, settled ONCE (the caller holds its session's lock) to
  // the minutes it ran: at least one, at most the minutes granted.
  const settle = (s, minutes) => {
    const used = Math.min(s.minutes, Math.max(1, minutes));
    const back = s.usd - used * (s.usd / s.minutes);
    if (back > 1e-9) record({ kind: 'settle', session: s.id, ws: s.ws, product: s.product, provider: s.provider, minutes: used, usd: -back });
    s.settled = { minutes: used, at: iso(now()) };
    delete s.settleUsed;
  };

  // ---- sessions: one small file each, so a restart mid-talk keeps it
  const sessionFile = (id) => join(SESSIONS, `${id}.json`);
  const load = (id) => {
    if (!ID.test(String(id || ''))) return null;
    try { return JSON.parse(readFileSync(sessionFile(id), 'utf8')); } catch { return null; }
  };
  const save = (s) => {
    ensureDir(SESSIONS);
    const tmp = `${sessionFile(s.id)}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(s), { mode: 0o600 });
    renameSync(tmp, sessionFile(s.id));
  };
  // read-modify-write of one talk under its own lock; fn gets the talk as it
  // is on disk now (null if there is none) and saves what it changes
  const update = (id, fn) => {
    if (!ID.test(String(id || ''))) return fn(null);
    ensureDir(SESSIONS);
    return withLock(`${sessionFile(id)}.lock`, () => fn(load(id)));
  };
  const expired = (s, t = now()) => t > Date.parse(s.expires) + GRACE_MS;
  const linesOf = (v) => (Array.isArray(v) ? v : []).slice(0, 4000)
    .map((l) => ({ who: l && l.who === 'owner' ? 'owner' : 'model', text: String((l && l.text) || '').trim().slice(0, 4000) })).filter((l) => l.text);
  const recent = (ws, product, n = 5) => {
    let names = [];
    try { names = readdirSync(SESSIONS).filter((f) => /^[0-9a-f]{8}\.json$/.test(f)); } catch { return []; }
    return names.map((f) => load(f.slice(0, 8))).filter((s) => s && s.ws === ws && s.product === product)
      .sort((a, b) => b.at.localeCompare(a.at)).slice(0, n);
  };

  // ---- products: every product each workspace builds, with its repos and
  // whether it has a lead (lib/workspace.sh's rule: products[] in file
  // order, then each repo no product claims)
  const productExpr = '(.products // []) as $ps | ([$ps[].repos // []] | flatten) as $used'
    + ' | [($ps[] | {name: .name, repos: (.repos // []), lead: (.lead == true)}),'
    + ' ((.repos // [])[] | select(.name as $n | $used | any(. == $n) | not) | {name: .name, repos: [.name], lead: (.lead == true)})]';
  const products = async (w) => {
    try {
      const list = JSON.parse(await run('yq', ['-c', productExpr, join(w.wsdir, 'workspace.yaml')], 8000) || '[]');
      return Array.isArray(list) ? list.filter((p) => p && typeof p.name === 'string' && PRODUCT.test(p.name)) : [];
    } catch { return []; }
  };
  const wsOf = (name) => workspaces().find((w) => w.name === name) || null;
  const productOf = async (wsName, name) => {
    const w = wsOf(wsName);
    if (!w) return null;
    const p = (await products(w)).find((x) => x.name === name);
    return p ? { w, p } : null;
  };

  // A mailbox name is lib/common.sh's cel_alias_norm, asked of that one rule.
  const aliases = new Map();
  const alias = async (name) => {
    if (aliases.has(name)) return aliases.get(name);
    const out = await run('bash', ['-c', '. "$0" && cel_alias_norm "$1"', join(CEL_ROOT, 'lib', 'common.sh'), name], 8000);
    const a = out === null ? name.toLowerCase() : out.trim();
    aliases.set(name, a);
    return a;
  };

  // A product's plan and spec pages: its own folder, .cel/products/<p>/pages,
  // and - in a workspace that builds just this one product - the workspace's
  // .cel/pages and .cel/specs. Text files only, newest first.
  const pagesOf = async (w, product) => {
    const dirs = [['product', join(w.wsdir, '.cel', 'products', product, 'pages')]];
    if ((await products(w)).length === 1) dirs.push(['pages', join(w.wsdir, '.cel', 'pages')], ['specs', join(w.wsdir, '.cel', 'specs')]);
    const out = [];
    for (const [tag, dir] of dirs) {
      let names = [];
      try { names = readdirSync(dir); } catch { continue; }
      for (const n of names) {
        if (!/\.(md|html|txt)$/i.test(n) || n.startsWith('.')) continue;
        const f = join(dir, n);
        let st;
        try { st = statSync(f); } catch { continue; }
        if (st.isFile()) out.push({ name: `${tag}/${n}`, file: f, mtime: st.mtimeMs, size: st.size });
      }
    }
    return out.sort((a, b) => b.mtime - a.mtime).slice(0, 200);
  };
  const textOf = (f) => {
    const raw = readFileSync(f, 'utf8');
    if (!/\.html$/i.test(f)) return raw;
    return raw.replace(/<(script|style)[\s\S]*?<\/\1>/gi, ' ').replace(/<[^>]+>/g, ' ')
      .replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"')
      .replace(/[ \t]+/g, ' ').replace(/\n\s*\n+/g, '\n\n').trim();
  };

  const backlog = async (s, args) => {
    const out = await run(CEL(), ['backlog', ...args, '--product', s.product, '--workspace', s.ws, '--json'], 15000);
    if (out === null) return null;
    try { return JSON.parse(out); } catch { return null; }
  };

  // One tool call, for the session's product only.
  const tool = async (s, name, args) => {
    const a = args && typeof args === 'object' && !Array.isArray(args) ? args : {};
    if (a.product !== undefined && a.product !== null && String(a.product) !== s.product) {
      return { error: `This talk is about ${s.product}; ${String(a.product).slice(0, 80)} is not open to it. Start a talk for that product from its own Talk screen.` };
    }
    switch (name) {
      case 'list_backlog': {
        const items = await backlog(s, ['list', ...(typeof a.status === 'string' && /^[a-z,]{1,80}$/.test(a.status) ? ['--status', a.status] : [])]);
        if (!Array.isArray(items)) return { error: `Couldn't read ${s.product}'s backlog just now.` };
        return { product: s.product, items: items.map((i) => ({ id: i.id, title: i.title, status: i.status, rank: i.rank ?? null })) };
      }
      case 'show_item': {
        if (!ITEM.test(String(a.id || ''))) return { error: 'An item id looks like b12.' };
        const i = await backlog(s, ['show', String(a.id)]);
        if (!i || typeof i !== 'object') return { error: `${s.product} has no item ${a.id}.` };
        return { product: s.product, id: i.id, title: i.title, why: i.why, acceptance: i.acceptance, status: i.status, rank: i.rank ?? null, prs: i.prs || [] };
      }
      case 'list_pages': {
        const pages = await pagesOf(wsOf(s.ws), s.product);
        return { product: s.product, pages: pages.map((p) => p.name) };
      }
      case 'read_page': {
        const page = (await pagesOf(wsOf(s.ws), s.product)).find((p) => p.name === String(a.name || ''));
        if (!page) return { error: `${s.product} has no page named ${String(a.name || '').slice(0, 120)}; list_pages names them.` };
        const text = textOf(page.file);
        return { product: s.product, name: page.name, text: text.slice(0, PAGE_MAX), truncated: text.length > PAGE_MAX };
      }
      case 'list_open_prs': {
        const rows = await openPrs(s.ws);
        if (!rows) return { error: `Couldn't read ${s.product}'s pull requests just now.` };
        const repos = new Set(s.repos);
        return { product: s.product, prs: rows.filter((r) => repos.has(r.repo)).map((r) => ({ repo: r.repo, number: r.number, title: r.title, url: r.url, review: r.reviewDecision || 'none', draft: !!r.isDraft })) };
      }
      case 'draft_item': {
        const title = String(a.title || '').trim().slice(0, 200);
        const why = String(a.why || '').trim().slice(0, 4000);
        if (!title || !why) return { error: 'A draft needs a title and why it matters.' };
        const criteria = (Array.isArray(a.criteria) ? a.criteria : []).map((c) => String(c).trim().slice(0, 500)).filter(Boolean).slice(0, 20);
        // onto the talk as it is on disk, under its lock: two calls at once
        // both keep their draft, and a talk that has ended takes none
        return update(s.id, (x) => {
          if (!x || x.ended || expired(x)) return { error: 'This talk has ended, so the draft was not kept.' };
          if (x.drafts.length >= 50) return { error: 'This talk already holds 50 drafts.' };
          x.drafts.push({ title, why, criteria, at: iso(now()) });
          x.seen = iso(now());
          save(x);
          s.drafts = x.drafts;
          return { drafted: x.drafts.length, note: 'Kept as a draft for the lead. Nothing was added to the backlog; the lead decides after the talk.' };
        });
      }
      default:
        return { error: `There is no tool called ${String(name).slice(0, 80)}.` };
    }
  };

  // The lead's answer, kept by `cel talk reply` beside the talk's transcript.
  const replyOf = (s) => {
    if (!s.file) return null;
    try {
      const r = JSON.parse(readFileSync(s.file.replace(/\.md$/, '.reply.json'), 'utf8'));
      if (r.talk !== s.id || r.product !== s.product || typeof r.text !== 'string') return null;
      return { text: r.text, at: r.at || null, by: r.by || null };
    } catch { return null; }
  };
  const view = async (s) => ({
    id: s.id, ws: s.ws, product: s.product, at: s.at, ended: s.ended || null, unended: !!s.unended, minutes: s.minutes,
    test: s.who !== 'owner', drafts: s.drafts, sent: s.sent || null, file: s.file || null, reply: replyOf(s),
  });

  // WHO STARTED A TALK, decided by the server at grant time and never by
  // anything the model or the page says later. The owner's talk is a
  // browser's request from the dashboard page: the control token (CSRF,
  // checked before this runs), the Sec-Fetch-* headers a browser sets on its
  // own fetch, a browser that is not headless, and the page's own word, sent
  // with the grant, that navigator.webdriver is false and that the page had
  // been clicked (navigator.userActivation.hasBeenActive) when Start was
  // pressed. A hint that is missing counts as automation, never as the owner.
  // Anything else - a test (`test: true`), a scratch server
  // (CEL_TALK_TEST=1), curl, a script, a headless or driven browser - is a
  // test talk, and a test talk never reaches a lead. An agent running as the
  // same user can still forge all of it (it can read the token, set any
  // header and send any hint): this keeps honest automation out of the
  // lead's inbox, it does not stop a hostile one (docs/talk.md).
  const whoStarted = (req, b) => {
    if (b.test === true || process.env.CEL_TALK_TEST === '1') return 'test';
    if (b.webdriver !== false || b.activated !== true) return 'test';
    const h = req.headers || {};
    const ua = String(h['user-agent'] || '');
    if (h['sec-fetch-site'] !== 'same-origin' || h['sec-fetch-mode'] !== 'cors') return 'test';
    if (!/^Mozilla\//.test(ua) || /HeadlessChrome|Headless|curl|node|python|bun|Go-http|wget/i.test(ua)) return 'test';
    return 'owner';
  };

  // ---- the handoff: the transcript kept in the lead's folder and ONE
  // message to <product>-lead with the transcript and every draft. A test
  // talk's transcript is kept under the dashboard's own state, labelled as a
  // test, and nothing is sent.
  const say = (s, who) => (who === 'owner' ? (s.who === 'owner' ? 'Owner' : 'Test') : 'Voice');
  const handoff = async (s, lines) => {
    const day = new Date(s.at).toISOString().slice(0, 10);
    const test = s.who !== 'owner';
    const dir = test ? join(DIR, 'tests') : join(wsOf(s.ws).wsdir, '.cel', 'products', s.product, 'lead', 'talks');
    ensureDir(dir);
    const file = join(dir, `${day}-${s.id}.md`);
    // a talk nobody ended is counted to its settled minutes (sweep)
    const mins = s.unended && s.settled ? s.settled.minutes : Math.max(1, Math.round((Date.parse(s.ended || iso(now())) - Date.parse(s.at)) / 60000));
    const unended = s.unended
      ? `It ended without End: the page stopped saying it was alive (a closed tab, a crash or a lost connection) and the talk ran out at ${s.expires}, so the transcript is what the page had sent by ${s.seen || s.at}.`
      : null;
    const draftText = s.drafts.length ? s.drafts.map((d, i) => [
      `${i + 1}. ${d.title}`,
      `   Why: ${d.why}`,
      ...(d.criteria.length ? ['   Criteria:', ...d.criteria.map((c) => `   - ${c}`)] : ['   Criteria: none said']),
    ].join('\n')).join('\n') : 'None.';
    const transcript = lines.length ? lines.map((l) => `${say(s, l.who)}: ${l.text}`).join('\n') : '(nothing was transcribed)';
    writeFileSync(file, [
      `# ${test ? 'TEST talk' : 'Talk'} ${s.id}: ${s.product}`, '',
      `Workspace ${s.ws}, ${new Date(s.at).toISOString()}, about ${mins} min, voice ${s.provider}, started by ${test ? 'a test, not the owner' : 'the owner on the dashboard'}.`, '',
      ...(unended ? [unended, ''] : []),
      '## Drafts', '', draftText, '',
      '## Transcript', '', transcript, '',
    ].join('\n'), { mode: 0o600 });
    if (test) return { file, sent: null };
    const head = [
      `TALK ${s.id}: the owner talked ${s.product} through by voice (about ${mins} min, ${s.drafts.length} draft${s.drafts.length === 1 ? '' : 's'}).${unended ? ` ${unended}` : ''}`,
      `Turn the drafts into proposed items, rank them, and answer the owner in plain English with what you added, where it ranks and what you left out: cel talk reply ${s.id} --file <answer.md>. It shows on his Talk screen beside this talk.`,
      '', 'Drafts:', draftText, '',
      `Transcript (kept at ${file}):`,
    ].join('\n');
    const body = transcript.length > MAIL_TRANSCRIPT_MAX ? `${transcript.slice(0, MAIL_TRANSCRIPT_MAX)}\n[... cut here; the whole transcript is in the file above]` : transcript;
    const to = await alias(`${s.product}-lead`);
    const sent = await run(CEL(), ['inbox', 'send', to, `${head}\n${body}`, '--from', 'talk', '--workspace', s.ws, '--kind', 'owner'], 15000);
    return { file, sent: sent === null ? null : String(sent).trim() || 'sent' };
  };
  // A talk marked ended, then handed off: the second End (a retry, another
  // tab, a sweep on another dashboard) found it ended under the lock and
  // sends nothing. The handoff's result is patched in after.
  const handOver = async (s, lines) => {
    const out = await handoff(s, lines);
    return update(s.id, (x) => {
      if (!x) return s;
      Object.assign(x, out, { handoff: 'done' });
      save(x);
      return x;
    });
  };

  // ---- THE SWEEP, on every status read and grant (and once a minute from
  // the server): talks the page never ended, and ends whose refund waited.
  //  - An End that came while the talk's token could still open a session
  //    (its start window) is refunded once that window has passed, to the
  //    minutes counted at End.
  //  - A talk nobody ended (the tab was killed, the browser crashed, the
  //    network went) is ended a minute past its expiry. Its spend is settled
  //    to what the server can show it ran: until two minutes past the last
  //    time the page was heard from (a tool call, or its alive beat every
  //    30 s), at most its minutes - the server never sees the voice session
  //    itself. The owner's talk with drafts or a transcript (the page sends
  //    what it has heard with each beat) is handed to the lead once, marked
  //    as ended without End.
  const sweep = async () => {
    let names = [];
    try { names = readdirSync(SESSIONS).filter((f) => /^[0-9a-f]{8}\.json$/.test(f)); } catch { return; }
    for (const f of names) {
      const peek = load(f.slice(0, 8));
      if (!peek || peek.settled || (peek.ended && peek.settleUsed === undefined)) continue;
      if (peek.ended ? now() < Date.parse(peek.startBy) : !expired(peek)) continue;
      const owed = update(peek.id, (x) => {
        if (!x || x.settled) return null;
        if (x.ended) {
          if (x.settleUsed === undefined || now() < Date.parse(x.startBy)) return null;
          settle(x, x.settleUsed);
          save(x);
          return null;
        }
        if (!expired(x)) return null;
        const at = Date.parse(x.at);
        const heard = Math.max(at, Date.parse(x.seen || x.at));
        x.ended = iso(now());
        x.unended = true;
        settle(x, Math.ceil((heard + ALIVE_SLACK_MS - at) / 60000));
        const lines = x.transcript || [];
        delete x.transcript;
        x.handoff = lines.length || x.drafts.length ? 'pending' : null;
        save(x);
        return x.handoff ? { s: x, lines } : null;
      });
      if (owed) await handOver(owed.s, owed.lines);
    }
  };

  const json = (res, code, v) => res.writeHead(code, { 'content-type': 'application/json', 'cache-control': 'no-store' }).end(JSON.stringify(v));
  const refuse = (res, code, line) => json(res, code, { line });
  const statusOf = async (c) => {
    const p = providers[c.provider];
    let check = null;
    try { check = JSON.parse(readFileSync(CHECK, 'utf8')); } catch { check = null; }
    return { provider: p.name, label: p.label, configured: p.configured(), line: p.configured() ? null : p.missingLine, budget: budget(c), check };
  };

  const handle = async (req, res, readBody) => {
    const url = new URL(req.url || '/', 'http://localhost');
    if (!url.pathname.startsWith('/api/talk/')) return false;
    const name = url.pathname.slice('/api/talk/'.length);
    const body = async (max) => { try { return (await readBody(req, max)) || {}; } catch { return null; } };
    if (req.method === 'GET' && name === 'status') {
      await sweep();
      const c = await config();
      const want = url.searchParams.get('ws') || 'all';
      const list = [];
      for (const w of workspaces()) {
        if (want !== 'all' && w.name !== want) continue;
        for (const p of await products(w)) {
          list.push({ ws: w.name, name: p.name, lead: p.lead, talks: await Promise.all(recent(w.name, p.name).map(view)) });
        }
      }
      json(res, 200, { at: new Date(now()).toISOString(), ...(await statusOf(c)), products: list });
      return true;
    }
    if (req.method === 'GET' && name === 'session') {
      const s = load(url.searchParams.get('id'));
      if (!s) { refuse(res, 404, 'No such talk.'); return true; }
      json(res, 200, await view(s));
      return true;
    }
    if (req.method !== 'POST') { res.writeHead(404).end('not found'); return true; }
    const c = await config();
    const p = providers[c.provider];
    if (name === 'grant') {
      const b = await body(2000);
      if (!b) { refuse(res, 400, 'invalid request body'); return true; }
      const found = PRODUCT.test(String(b.product || '')) ? await productOf(String(b.ws || ''), String(b.product)) : null;
      if (!found) { refuse(res, 404, `There is no product ${String(b.product || '').slice(0, 64)} in ${String(b.ws || '').slice(0, 64)}.`); return true; }
      if (!found.p.lead) { refuse(res, 409, `${found.p.name} has no lead to hand a talk to: set lead: true on it in workspace.yaml and start it (cel agent start lead --product ${found.p.name}).`); return true; }
      if (!p.configured()) { refuse(res, 503, p.missingLine); return true; }
      await sweep();
      const need = c.minutes * c.rate;
      const id = randomBytes(4).toString('hex');
      const s = { id, ws: found.w.name, product: found.p.name, repos: found.p.repos, provider: p.name, who: whoStarted(req, b), at: iso(now()), minutes: c.minutes, usd: need, expires: iso(now() + c.minutes * 60000), startBy: iso(now() + p.startMs), drafts: [] };
      // the talk is counted BEFORE the provider is asked, under the ledger's
      // lock, and refunded if no session comes of it
      const over = reserve(c, need, { kind: 'grant', session: id, ws: s.ws, product: s.product, provider: p.name, minutes: c.minutes });
      if (over) { refuse(res, 402, over); return true; }
      save(s);
      let g;
      try {
        g = await p.grant({ model: c.model, voice: c.voice, system: systemFor(found.w.name, found.p.name), tools: TOOLS }, c.minutes);
      } catch (e) {
        record({ kind: 'refund', session: id, ws: s.ws, product: s.product, provider: p.name, minutes: 0, usd: -need });
        rmSync(sessionFile(id), { force: true });
        refuse(res, e.code || 502, e.message || 'The talk could not start. Try again.');
        return true;
      }
      // the session can be opened from now until its start window closes
      update(id, (x) => { if (x) { x.expires = g.expiresAt; x.startBy = iso(now() + p.startMs); save(x); } });
      json(res, 200, { session: id, test: s.who !== 'owner', provider: p.name, label: p.label, minutes: c.minutes, expires_at: g.expiresAt, connect: g.connect, budget: budget(c) });
      return true;
    }
    if (name === 'tool') {
      const b = await body(20000);
      if (!b) { refuse(res, 400, 'invalid request body'); return true; }
      const s = load(b.session);
      if (!s) { refuse(res, 404, 'No such talk.'); return true; }
      if (s.ended || expired(s)) { refuse(res, 410, 'This talk has ended.'); return true; }
      const calls = Array.isArray(b.calls) ? b.calls.slice(0, 20) : [];
      const responses = [];
      for (const call of calls) {
        const cname = String((call && call.name) || '');
        responses.push({ id: call && call.id !== undefined ? String(call.id).slice(0, 200) : undefined, name: cname, response: await tool(s, cname, call && call.args) });
      }
      // a tool call is a sign of life
      const after = update(s.id, (x) => { if (x && !x.ended) { x.seen = iso(now()); save(x); } return x; });
      json(res, 200, { responses, drafts: (after || s).drafts });
      return true;
    }
    if (name === 'alive') {
      // every 30 s while the talk is live: the page is still there, and what
      // it has heard so far, for a talk that never reaches End (the sweep)
      const b = await body(400000);
      if (!b) { refuse(res, 400, 'invalid request body'); return true; }
      const lines = linesOf(b.transcript);
      const ok = update(b.session, (x) => {
        if (!x) return null;
        if (x.ended || expired(x)) return false;
        x.seen = iso(now());
        x.transcript = lines;
        save(x);
        return true;
      });
      if (ok === null) refuse(res, 404, 'No such talk.');
      else if (!ok) refuse(res, 410, 'This talk has ended.');
      else json(res, 200, { ok: true });
      return true;
    }
    if (name === 'end') {
      const b = await body(400000);
      if (!b) { refuse(res, 400, 'invalid request body'); return true; }
      const close = b.close && typeof b.close === 'object' ? { code: Number(b.close.code) || null, reason: String(b.close.reason || '').slice(0, 300) } : null;
      const line = close ? p.explainClose(close.code, close.reason) : null;
      const sent = linesOf(b.transcript);
      // ended and saved under the talk's lock BEFORE the handoff: a second
      // End finds it ended and hands nothing over
      const first = update(b.session, (x) => {
        if (!x) return null;
        if (x.ended) return { s: x, again: true };
        const lines = sent.length ? sent : x.transcript || [];
        x.ended = iso(now());
        if (close) x.close = close;
        // settled on the server's clock to the minutes since the grant - but
        // not while the token could still open a session: then the refund
        // waits for the sweep, once the start window has passed
        const used = Math.ceil((now() - Date.parse(x.at)) / 60000);
        if (now() >= Date.parse(x.startBy || x.expires)) settle(x, used);
        else x.settleUsed = used;
        delete x.transcript;
        x.handoff = lines.length || x.drafts.length ? 'pending' : null;
        save(x);
        return { s: x, lines };
      });
      if (!first) { refuse(res, 404, 'No such talk.'); return true; }
      const s = !first.again && first.s.handoff === 'pending' ? await handOver(first.s, first.lines) : first.s;
      json(res, 200, { ...(await view(s)), line });
      return true;
    }
    if (name === 'check') {
      if (!p.configured()) { refuse(res, 503, p.missingLine); return true; }
      const need = c.rate * 2;
      const over = reserve(c, need, { kind: 'check', provider: p.name });
      if (over) { refuse(res, 402, over); return true; }
      const r = await p.check({ model: c.model, voice: c.voice, system: 'You are checking that this voice connection works. Answer in a few words.', tools: [] });
      const kept = { at: new Date(now()).toISOString(), provider: p.name, model: c.model, ...r };
      ensureDir(DIR);
      writeFileSync(CHECK, JSON.stringify(kept), { mode: 0o600 });
      json(res, 200, kept);
      return true;
    }
    res.writeHead(404).end('not found');
    return true;
  };
  return { handle, tool, config, sweep };
};
