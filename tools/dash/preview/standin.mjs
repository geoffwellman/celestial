// THE CLIS A DASHBOARD PREVIEW'S SERVER RUNS (tools/dash/preview.sh): cel,
// gh, herdr and rex, answered from the fixture world world.mjs made - never
// the box's own. Every call is logged to <world>/calls.log.
//
//   node standin.mjs <cel|gh|herdr|rex> <world> <args...>
//
// Reads answer as the real command would, in its own shapes. The owner's
// answers stay in the world: a decision answered or dropped leaves the list
// (<world>/answered.jsonl), and mail - the run view's box, a message, a
// drive send - is appended to the world's inbox. Whatever would start, stop
// or reach something (an agent, a run, a pipeline save, a forge, a terminal)
// is refused in words the page shows.
import { appendFileSync, readFileSync, realpathSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const [tool, world, ...args] = process.argv.slice(2);
appendFileSync(join(world, 'calls.log'), `${tool} ${JSON.stringify(args)}\n`);
const A = JSON.parse(readFileSync(join(world, 'answers.json'), 'utf8'));
const out = (v) => { process.stdout.write(typeof v === 'string' ? `${v}\n` : `${JSON.stringify(v)}\n`); process.exit(0); };
const fail = (line, code = 1) => { process.stderr.write(`${line}\n`); process.exit(code); };
const opt = (name) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : undefined; };
const real = (p) => { try { return realpathSync(p); } catch { return p; } };
// the workspace a command stands in, as cel finds it: its folder or one under it
const here = () => {
  const cwd = real(process.cwd());
  return Object.keys(A.workspaces).find((ws) => { const d = real(A.workspaces[ws]); return cwd === d || cwd.startsWith(`${d}/`); });
};
const answered = () => {
  let lines = [];
  try { lines = readFileSync(join(world, 'answered.jsonl'), 'utf8').split('\n').filter(Boolean); } catch { /* none yet */ }
  return new Set(lines.map((l) => JSON.parse(l).id));
};
let seq = 0;
const mail = (ws, to, text, from, kind) => {
  const id = `${Date.now()}${String(process.pid).padStart(6, '0')}${seq++}`;
  appendFileSync(join(world, 'inbox', `${ws}.jsonl`), `${JSON.stringify({ id, ts: new Date().toISOString(), to, from, kind, message: text })}\n`);
  return id;
};
const PREVIEW = 'this is a dashboard preview on fixture data';
const REAL_CEL = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '..', 'bin', 'cel');

const cel = () => {
  const [a, b] = args;
  if (a === 'agent' && b === 'list') {
    if (!args.includes('--orchestrators')) out({ result: { agents: A.roster } });
    out(A.roster.filter((r) => !r.cwd.startsWith(join(world, 'reviews'))).map((r) => ({ name: r.name, pane: r.pane_id, runtime: r.agent,
      status: r.agent_status, workspace: Object.keys(A.workspaces).find((ws) => r.cwd.startsWith(A.workspaces[ws])) || null, session: null })));
  }
  if (a === 'agent' && b === 'send') {
    const to = args[2]; const r = A.roster.find((x) => x.name === to);
    const ws = r && Object.keys(A.workspaces).find((w) => r.cwd.startsWith(A.workspaces[w]));
    if (!ws) fail(`cel agent send: ${to} is not running`);
    out({ id: mail(ws, to, args[3], 'owner', 'owner'), workspace: ws });
  }
  if (a === 'fleet') out(A.fleet);
  if (a === 'quota') out(A.quota);
  if (a === 'gateway' && b === 'pools' && args.length === 3 && args[2] === '--json') out(A.gateway);
  if (a === 'gateway' && b === 'pools' && (args[2] === 'set' || args.includes('--apply'))) {
    process.stdout.write(`${JSON.stringify({ ok: false, saved: false, applied: false, faults: [], warnings: [], changed: [], refused: `${PREVIEW}: it changes no gateway pool` })}\n`);
    process.exit(1);
  }
  if (a === 'shared' && b === 'list') out(A.shared);
  if (a === 'bot' && b === 'list') out(A.bots);
  if (a === 'settings' && b === 'list') out(A.settings);
  if (a === 'pr' && b === 'list') {
    const got = A.prs[`${opt('--workspace')}/${args[2]}`];
    out((got && got[args[3]]) || []);
  }
  if (a === 'pr' && b === 'approvals') {
    const refs = new Set(args.slice(2).filter((x) => /#\d+$/.test(x)));
    out((A.approvals[opt('--workspace')] || []).filter((x) => refs.has(x.ref)));
  }
  if (a === 'decide' && b === 'list') {
    const gone = answered(); const ws = opt('--workspace');
    const open = A.decisions.filter((d) => !gone.has(d.id) && (!ws || d.workspace === ws));
    process.stdout.write(open.map((d) => `${JSON.stringify(d)}\n`).join(''));
    process.exit(0);
  }
  if (a === 'decide' && (b === 'answer' || b === 'drop')) {
    const id = args[2];
    if (!A.decisions.some((d) => d.id === id) || answered().has(id)) fail(`cel decide ${b}: ${id} is not open`);
    appendFileSync(join(world, 'answered.jsonl'), `${JSON.stringify({ id, how: b, args: args.slice(3), at: new Date().toISOString() })}\n`);
    out(`${b === 'drop' ? 'dropped' : 'answered'} ${id}`);
  }
  if (a === 'backlog' && (b === 'list' || b === 'search')) {
    // the real list: the open items, with --done the done ones, or those with a --status named; a search takes the words too
    const p = opt('--product');
    const ws = opt('--workspace');
    const done = ['accepted', 'landed', 'dropped'];
    const asked = opt('--status')?.split(',');
    const wanted = (it) => (asked ? asked.includes(it.status) : args.includes('--done') ? done.includes(it.status) : !done.includes(it.status));
    const stop = args.findIndex((w, i) => i >= 2 && w.startsWith('--'));
    const words = b === 'search' ? args.slice(2, stop < 0 ? undefined : stop).map((w) => w.toLowerCase()) : [];
    // the archive: the items that moved out of the working list (the fixture has none, so this answers none)
    if (args.includes('--archived')) out((A.backlog[ws] || []).filter((it) => it.archived === true && (!p || it.product === p)));
    const items = (A.backlog[ws] || []).filter((it) => !p || it.product === p)
      .filter((it) => b === 'search' || (it.archived !== true && wanted(it)));
    out(items.filter((it) => words.every((w) => JSON.stringify(it).toLowerCase().includes(w))));
  }
  if (a === 'inbox' && b === 'send') {
    const ws = opt('--workspace');
    if (!A.workspaces[ws]) fail(`cel inbox send: no workspace ${ws}`);
    out(mail(ws, args[2], args[3], opt('--from') || 'owner', opt('--kind') || 'status'));
  }
  if (a === 'inbox' && b === 'receipt') out(A.receipt);
  // the mailbox as the box's own cel keeps it: that command reads this world's inbox, and this file is not read here
  if (a === 'inbox' && (b === 'export' || b === 'cursors')) {
    const env = { ...process.env, CEL_INBOX_DIR: join(world, 'inbox') };
    delete env.CEL_ROOT;
    const r = spawnSync(REAL_CEL, args, { env, encoding: 'utf8', maxBuffer: 256 * 1024 * 1024 });
    process.stdout.write(r.stdout ?? '');
    process.stderr.write(r.stderr ?? '');
    process.exit(r.status ?? 1);
  }
  if (a === 'sandbox' && b === 'list') out(A.sandboxList);
  if (a === 'serve' && b === 'preview' && args[2] === '--list') out([]);
  if (a === 'services' || (a === 'serve' && (b === 'list' || b === 'adopt'))) out([]);
  if (a === 'pipeline') {
    const ws = here();
    if (b === 'validate') {
      const names = args.slice(2).filter((x) => x !== '--json');
      const mine = (ws && A.pipelines[ws]) || {};
      if (!names.length) out(Object.values(mine));
      out(names.map((n) => {
        if (mine[n]) return mine[n];
        const file = n.includes('/') ? n : join(A.workspaces[ws] || '.', '.cel', 'pipelines', `${n}.yaml`);
        let text = null;
        try { text = readFileSync(file, 'utf8'); } catch { /* none */ }
        return { file, valid: false, text, pipeline: null,
          problems: [{ field: '', reason: text === null ? `cannot read ${file}: no such file` : `${PREVIEW}: it validates only its own pipeline files` }] };
      }));
    }
    if (b === 'run' && args[2] === 'list') out((ws && A.runs[ws]) || []);
    if (b === 'run' && args[2] === 'show') {
      const run = A.shows[`${ws}/${args[3]}/${args[4]}`];
      if (!run) fail(`cel pipeline run show: ${args[3]} has no run ${args[4]}`);
      out(run);
    }
    if (b === 'save') { process.stdout.write(`${JSON.stringify({ refused: `${PREVIEW}: it checks and saves no pipeline` })}\n`); process.exit(1); }
    if (b === 'run' && args[2] === 'start') { process.stdout.write(`${JSON.stringify({ refused: `${PREVIEW}: it starts no run` })}\n`); process.exit(1); }
  }
  fail(`cel ${args.join(' ')}: ${PREVIEW} - it starts, stops and reaches nothing`, 2);
};

const herdr = () => {
  const [a, b] = args;
  if (a === 'workspace' && b === 'list') out({ result: { workspaces: [] } });
  if (a === 'agent' && b === 'list') out({ result: { agents: [], workspaces: [], panes: [] } });
  if (a === 'pane' && b === 'read' && A.roster.some((r) => r.backend === 'herdr' && r.pane_id === args[2])) out(A.terminal);
  fail(`herdr ${args.join(' ')}: ${PREVIEW} - it drives no terminal`);
};

const rex = () => {
  if (args[0] === 'capture' && A.roster.some((r) => r.pane_id === `rex/${opt('-s')}/${opt('-b')}`)) out(A.terminal);
  fail(`rex ${args.join(' ')}: ${PREVIEW} - it drives no terminal`);
};

if (tool === 'cel') cel();
else if (tool === 'herdr') herdr();
else if (tool === 'rex') rex();
else fail(`${tool} ${args.join(' ')}: ${PREVIEW} - it reaches no forge`);
