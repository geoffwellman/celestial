#!/usr/bin/env node
// A stand-in for the box's `cel` in the dashboard's Accounts tests
// (tests/dash-app.test.sh): the gateway verbs the Accounts feed and its save and
// apply call, answered from one state file (ACCOUNTS_STATE) seeded from the
// dashboard's fixture (ACCOUNTS_FIXTURE). Its answers follow the contract the
// dashboard reads (docs/gateway.md, `cel gateway pools --json`, `set`, `--apply
// --json`, `cel quota --json`'s `pools`). It refuses an agent as cel does - by
// the marks a launch puts in its environment - and writes nothing when it
// refuses. The accounts carry secret-looking fields on purpose: the dashboard
// must pass none of them on.
import { existsSync, linkSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';


// the state lives under the dashboard's HOME (the test's own folder), the fixture beside it
const STATE = process.env.ACCOUNTS_STATE || `${process.env.HOME}/accounts-gateway.json`;
const FX = JSON.parse(readFileSync(new URL('../fixtures/dash-v2/accounts.json', import.meta.url), 'utf8'));
const args = process.argv.slice(2).join(' ');

const out = (v, code = 0) => { process.stdout.write(`${JSON.stringify(v)}\n`); process.exit(code); };
const failWith = (line, code = 1) => { process.stderr.write(`${line}\n`); process.exit(code); };
const agent = () => (process.env.CEL_ROLE || process.env.CEL_INBOX_ME ? process.env.CEL_INBOX_ME || 'agent' : null);
const claudeIds = () => new Set(FX.accounts.filter((a) => a.provider === 'claude').map((a) => a.id));
// the list an apply shows, and the sum the owner confirms: this stand-in has no run, sandbox, box agent or unread source, so
// the list is always empty and its sum is fixed
const EMPTY_LIST_SUM = '0123456789abcdef';
const EMPTY_LIST = { runs: [], sandboxes: [], agents: [], unread: [], programs: [], requests: null, cannot_tell: null, claude: [], refusals: [] };
// the saved pools wait for an apply when the state file says so while they are applied: a re-apply would change a prefix
const waitsOf = (s) => !!(s.applied && s.waits === true);

if (!existsSync(STATE)) {
  const pools = Object.fromEntries(FX.pools.map((p) => [p.name, p.accounts.map((a) => a.id)]));
  const workspace_pools = Object.fromEntries(FX.workspaces.filter((w) => w.mapped).map((w) => [w.name, w.mapped]));
  // the Accounts page starts two of these at once: written aside and linked whole, so the other never reads half a file
  // (that was the crash of b234), and never over a state the other has already saved
  const mine = `${STATE}.${process.pid}`;
  writeFileSync(mine, JSON.stringify({ config: { pools, default_pool: FX.default_pool, default_overflow: null, workspace_pools }, applied: false }));
  try { linkSync(mine, STATE); } catch (err) { if (err.code !== 'EEXIST') throw err; }
  rmSync(mine);
}
const state = () => JSON.parse(readFileSync(STATE, 'utf8'));
const store = (s) => { const next = `${STATE}.${process.pid}`; writeFileSync(next, JSON.stringify(s)); renameSync(next, STATE); };

function status(s) {
  const c = s.config;
  const poolOf = {};
  for (const [name, ids] of Object.entries(c.pools ?? {})) for (const id of ids) poolOf[id] = name;
  const accounts = FX.accounts.map((a) => ({
    ...a, disabled: a.disabled || !!s.disabled?.[a.id], usable: a.usable && !s.disabled?.[a.id],
    pool: a.provider === 'claude' ? (poolOf[a.id] ?? null) : null,
    token: 'sk-SECRET-token', api_key: 'k-SECRET-key', file: `/vault/${a.provider}-${a.email}.json`,
  }));
  const pools = Object.entries(c.pools ?? {}).map(([name, ids]) => ({
    name, accounts: ids.map((id) => { const a = FX.accounts.find((x) => x.id === id); return { id, org: a.org, usable: a.usable && !s.disabled?.[id], token: 'sk-SECRET-token' }; }),
  }));
  const workspaces = FX.workspaces.map((w) => {
    const mapped = c.workspace_pools?.[w.name] ?? null;
    const pool = mapped ?? c.default_pool ?? null;
    return { name: w.name, kind: w.kind, mapped, pool, from: mapped ? 'map' : pool ? 'box default' : 'none' };
  });
  const warnings = accounts
    .filter((a) => a.provider === 'claude' && !a.pool)
    .map((a) => ({ field: 'gateway.pools', line: `claude account ${a.id} (org ${a.org}) is in no pool - it would serve any request; place it` }));
  return {
    set: !!c.pools, ok: true, applied: s.applied, apply_waits: waitsOf(s), faults: [], warnings,
    default_pool: c.default_pool ?? null, default_overflow: c.default_overflow ?? null,
    pools, accounts, workspaces,
    core: { pool: c.core_pool ?? null, from: c.core_pool ? 'core.pool' : (c.default_pool ? 'box default' : 'none') },
    secret: 'sk-SECRET-top',
  };
}

// cel's check of a draft: an unknown account, or one in two pools
function faultsOf(draft) {
  const faults = [];
  const seen = new Set();
  const ids = claudeIds();
  for (const [name, list] of Object.entries(draft.pools ?? {})) {
    for (const id of list) {
      if (!ids.has(id)) faults.push({ field: `gateway.pools.${name}.accounts`, line: `'${id}' is no claude account in the vault` });
      else if (seen.has(id)) faults.push({ field: `gateway.pools.${name}.accounts`, line: `${id} is in two pools - an account belongs to one pool` });
      seen.add(id);
    }
  }
  return faults;
}

const DENY = (what) => `cel gateway pools ${what}: gateway pools are the owner's, and this is an agent (${agent()}) - nothing written`;

if (args === 'gateway pools --json') out(status(state()));
if (args === 'gateway pools set --json') {
  const input = readFileSync(0, 'utf8');
  const s = state();
  if (agent()) out({ ok: false, saved: false, applied: s.applied, faults: [], warnings: [], changed: [], refused: DENY('set') }, 1);
  let draft;
  try { draft = JSON.parse(input); } catch { out({ ok: false, saved: false, applied: s.applied, faults: [{ field: '(input)', line: 'the draft is not JSON' }], warnings: [], changed: [], refused: null }, 1); }
  const faults = faultsOf(draft);
  if (faults.length) out({ ok: false, saved: false, applied: s.applied, faults, warnings: [], changed: [], refused: null }, 1);
  s.config = {
    ...(draft.pools !== undefined ? { pools: draft.pools } : {}),
    ...(draft.default_pool ? { default_pool: draft.default_pool } : {}),
    ...(draft.default_overflow ? { default_overflow: draft.default_overflow } : {}),
    ...(draft.workspace_pools ? { workspace_pools: draft.workspace_pools } : {}),
    core_pool: 'core_pool' in draft ? (draft.core_pool || null) : (s.config.core_pool ?? null),
  };
  store(s);
  out({ ok: true, saved: true, applied: s.applied, apply_waits: waitsOf(s), faults: [], warnings: status(s).warnings, changed: [], refused: null,
    affected: s.applied ? EMPTY_LIST : null, confirm: s.applied ? EMPTY_LIST_SUM : null });
}
const applyAnswer = (over) => ({ ok: false, saved: false, applied: false, faults: [], warnings: [], changed: [], refused: null,
  affected: EMPTY_LIST, confirm: EMPTY_LIST_SUM, needs_confirm: false, list_changed: false, ...over });
const applyArgs = /^gateway pools --apply( --dry-run)? --json( --confirm (\S+))?$/.exec(args);
if (applyArgs) {
  const [, dry, , confirm] = applyArgs;
  const s = state();
  if (agent()) out(applyAnswer({ refused: DENY('--apply') }), 1);
  if (!s.config.pools) failWith('cel gateway pools: no gateway.pools in the box config - nothing to apply');
  const unpooled = FX.accounts.filter((a) => a.provider === 'claude' && !Object.values(s.config.pools).flat().includes(a.id));
  if (unpooled.length) {
    out(applyAnswer({ refused: `claude account ${unpooled[0].id} is in no pool - an unprefixed account would serve whatever an agent asks for; name it in gateway.pools - nothing applied` }), 1);
  }
  const changed = Object.entries(s.config.pools).flatMap(([pool, ids]) => ids.map((id) => `claude ${id}: prefix '${pool}'`));
  if (confirm && confirm !== EMPTY_LIST_SUM) out(applyAnswer({ refused: 'nothing applied: the list changed, or --confirm does not match it', list_changed: true }), 1);
  // a list cel refuses the apply for: the dry run ends with 1 and carries the list with its refusals
  if (dry && s.list?.refusals?.length) out(applyAnswer({ refused: `nothing applied: ${s.list.refusals[0].text}`, affected: s.list }), 1);
  if (dry) out(applyAnswer({ ok: true, applied: !!s.applied, changed, affected: s.list ?? EMPTY_LIST }));
  s.applied = true;
  delete s.waits; // an apply puts the saved pools in force, so nothing waits
  store(s);
  out(applyAnswer({ ok: true, applied: true, changed }));
}
// one account's disabled flag, as the gateway's on/off answers it (the dashboard's switch)
const acct = /^gateway account (on|off) (\S+) --json$/.exec(args);
if (acct) {
  const [, verb, id] = acct;
  const s = state();
  const want = verb === 'off';
  const known = FX.accounts.find((a) => a.id === id);
  const pool = known?.provider === 'claude' ? (Object.entries(s.config.pools ?? {}).find(([, ids]) => ids.includes(id))?.[0] ?? null) : null;
  if (agent()) out({ ok: false, action: verb, id, refused: `gateway account ${verb}: an agent (${agent()}) may not switch an account - nothing written` }, 1);
  if (!known) out({ ok: false, action: verb, id, provider: null, pool: null, disabled: null, changed: false, applied: s.applied, uses: [], warnings: [], refused: `no account ${id} in the vault (cel gateway status lists them)` }, 1);
  const before = !!s.disabled?.[id];
  if (before === want) out({ ok: false, action: verb, id, provider: known.provider, pool, disabled: before, changed: false, applied: s.applied, uses: [], warnings: [], refused: `account ${id} is already ${verb} - nothing changed` }, 1);
  s.disabled = { ...(s.disabled ?? {}), [id]: want };
  store(s);
  out({ ok: true, action: verb, id, provider: known.provider, pool, disabled: want, changed: true, applied: s.applied, uses: [], warnings: [], refused: null });
}
if (args === 'quota --json') {
  const s = state();
  const quota = { subscriptions: [], balances: [], orch_pool: { live: [], disabled: [] }, gateway: [] };
  if (s.config.pools) Object.assign(quota, { pools: FX.usage.pools, pools_applied: s.applied, agents_not_in_a_pool: [] });
  out(quota);
}
out([]);
