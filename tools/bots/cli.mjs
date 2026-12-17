// cel bot ... (lib/bot.sh runs this): the bot config check and the listing.
//   validate [<file>...] [--templates] [--json]   no file: every bot declared in the bots folder
//   templates [--json]                            the templates that ship, all disabled
//   list [--json]                                 the bots declared on this box
//   enable <id> | disable <id> | run <id> | add <template|file> [--id <id>]   the owner's (lib/bot.sh refuses an agent)
//   tick                                          one pass: run every bot that is due (the steward runs it each minute)
//   event <name> [--repo r] [--pr n]              a PR opened, updated or merged... a triggered bot may wait for it
//   guard <id>                                    an action as JSON on stdin: exit 0 allowed, 1 refused, with why
import { readdirSync, existsSync, readFileSync, writeFileSync, renameSync, mkdirSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { join, basename, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { validateBot, explain, EVENTS } from './config.mjs';
import { authorize } from './guard.mjs';
import { openStore } from './store.mjs';
import { runBot } from './run.mjs';
import { tick } from './tick.mjs';
import { emit } from './events.mjs';
import { liveRuntime, liveGateway, liveSinks } from './live.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const TEMPLATES = join(here, '..', '..', 'templates', 'bots');
const STATE = process.env.CEL_BOTS_STATE_DIR || join(process.env.XDG_STATE_HOME || join(process.env.HOME || '', '.local/state'), 'cel', 'bots');
const BOTS = process.env.CEL_BOTS_DIR || join(process.env.XDG_DATA_HOME || join(process.env.HOME || '', '.local/share'), 'cel', 'bots');

const load = (file) => {
  try { return { bot: JSON.parse(execFileSync('yq', ['-c', '.', file], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })) }; }
  catch (e) { return { bad: [{ field: '(file)', why: `could not be read as YAML: ${String(e.stderr || e.message).trim().split('\n')[0]}` }] }; }
};
const yamls = (dir) => (existsSync(dir) ? readdirSync(dir).filter((f) => /\.ya?ml$/.test(f)).sort().map((f) => join(dir, f)) : []);

const args = process.argv.slice(2);
const verb = args.shift();
const json = args.includes('--json');
const rest = args.filter((a) => !a.startsWith('--'));
const say = (s) => process.stdout.write(`${s}\n`);

const check = (files) => files.map((file) => {
  const got = load(file);
  const bad = got.bad || validateBot(got.bot);
  // a file is named for its bot
  if (got.bot && got.bot.id && basename(file).replace(/\.ya?ml$/, '') !== got.bot.id) bad.push({ field: 'id', why: `'${got.bot.id}' does not match the file name '${basename(file)}'` });
  return { file, id: got.bot && got.bot.id, bot: got.bot, bad };
});

const fail = (m) => { process.stderr.write(`cel bot: ${m}\n`); process.exit(1); };
const file = (id) => join(BOTS, `${id}.yaml`);
const goodOrFail = (id) => {
  if (!/^[a-z][a-z0-9-]{0,39}$/.test(id || '')) fail(`name a bot: ${id ? `'${id}' is not a bot name` : 'no bot named'}`);
  if (!existsSync(file(id))) fail(`no bot '${id}' in ${BOTS} (cel bot list; cel bot add <template>)`);
  const [row] = check([file(id)]);
  if (row.bad.length) { for (const l of explain(row.bad)) process.stderr.write(`${file(id)}: ${l}\n`); fail(`${id} is not valid, so nothing was changed`); }
  return row.bot;
};
// set `enabled:` in the text, keeping every comment
const withEnabled = (text, on) => (/^enabled:.*$/m.test(text) ? text.replace(/^enabled:.*$/m, `enabled: ${on}`) : text.replace(/^(id:.*)$/m, `$1\nenabled: ${on}`));
const writeNew = (path, text) => { mkdirSync(dirname(path), { recursive: true }); writeFileSync(`${path}.tmp`, text); renameSync(`${path}.tmp`, path); };
const live = (bot) => { const store = openStore(STATE, bot.id); return { store, runtime: liveRuntime({ store }), gateway: liveGateway(), sinks: liveSinks({ store }) }; };

async function owned(v) {
  if (v === 'enable' || v === 'disable') {
    const id = rest[0]; const bot = goodOrFail(id);
    const text = readFileSync(file(id), 'utf8');
    const next = withEnabled(text, v === 'enable');
    writeNew(file(id), next);
    openStore(STATE, id).stop(v === 'disable');
    say(v === 'enable' ? `${id} is on: it runs by its own schedule, within its caps` : `${id} is off and stopped: nothing of it runs, a round in progress ends`);
  } else if (v === 'run') {
    const bot = goodOrFail(rest[0]);
    const l = live(bot);
    const row = await runBot({ bot, store: l.store, runtime: l.runtime, gateway: l.gateway, sinks: l.sinks, trigger: 'manual' });
    say(`${bot.id}: ${row.outcome}${row.said ? ` - ${row.said}` : ''}${row.spent ? ` (spent $${row.spent.toFixed(4)})` : ''}`);
    process.exit(['failed', 'refused', 'stopped'].includes(row.outcome) ? 1 : 0);
  } else if (v === 'add') {
    const from = rest[0]; if (!from) fail('name a template (cel bot templates) or a file');
    const src = existsSync(from) ? from : join(TEMPLATES, `${from}.yaml`);
    if (!existsSync(src)) fail(`no template or file '${from}' (cel bot templates)`);
    const idFlag = args.indexOf('--id'); const want = idFlag >= 0 ? args[idFlag + 1] : null;
    let text = readFileSync(src, 'utf8');
    const tmpl = load(src).bot;
    const id = want || (tmpl && tmpl.id);
    if (want) text = text.replace(/^id:.*$/m, `id: ${want}`);
    text = withEnabled(text, false);
    const dest = file(id || '');
    const stage = join(mkdirSync(join(STATE, '.stage'), { recursive: true }) || join(STATE, '.stage'), `${id}.yaml`);
    writeFileSync(stage, text);
    const [row] = check([stage]);
    if (!id || row.bad.length) { for (const l of explain(row.bad)) process.stderr.write(`${from}: ${l}\n`); fail('not added: it is not a valid bot'); }
    if (existsSync(dest)) fail(`not added: ${dest} already exists`);
    writeNew(dest, text);
    say(`added ${id} (off): ${dest}\nturn it on with: cel bot enable ${id}`);
  } else if (v === 'tick') {
    const bots = check(yamls(BOTS)).filter((r) => r.bot && !r.bad.length).map((r) => r.bot);
    const store = openStore(STATE, '_box');
    const rt = liveRuntime({ store });
    const sinksOf = (bot) => liveSinks({ store: openStore(STATE, bot.id) });
    const sinks = { report: (b, t, at) => sinksOf(b).report(b, t, at), card: (b, t) => sinksOf(b).card(b, t), propose: (b, i) => sinksOf(b).propose(b, i), notice: (b, t) => sinksOf(b).notice(b, t) };
    const done = await tick({ bots, root: STATE, runtime: rt, gateway: liveGateway(), sinks });
    for (const d of done) say(`${d.id || '-'}: ${d.outcome}${d.trigger ? ` (${d.trigger})` : ''}`);
  } else if (v === 'event') {
    const name = rest[0];
    if (!EVENTS.includes(name)) fail(`'${name || ''}' is not an event (${EVENTS.join(', ')})`);
    const val = (f) => { const i = args.indexOf(f); return i >= 0 ? args[i + 1] : undefined; };
    mkdirSync(STATE, { recursive: true });
    emit(STATE, { event: name, ...(val('--repo') ? { repo: val('--repo') } : {}), ...(val('--pr') ? { pr: val('--pr') } : {}) });
    say(`noted: ${name}`);
  } else if (v === 'guard') {
    const bot = goodOrFail(rest[0]);
    let action; try { action = JSON.parse(readFileSync(0, 'utf8')); } catch { fail('the action is JSON on standard input'); }
    const g = authorize(bot, action);
    if (!g.allow) { process.stderr.write(`refused: ${g.why}\n`); process.exit(1); }
    say('allowed');
  }
}

if (verb === 'validate') {
  const files = args.includes('--templates') ? yamls(TEMPLATES) : rest.length ? rest : yamls(BOTS);
  const rows = check(files);
  if (json) say(JSON.stringify(rows.map(({ file, id, bad }) => ({ file, id, problems: bad }))));
  else {
    if (!rows.length) say('no bots declared');
    for (const r of rows) {
      if (!r.bad.length) say(`ok  ${r.file}`);
      else for (const l of explain(r.bad)) say(`${r.file}: ${l}`);
    }
  }
  process.exit(rows.some((r) => r.bad.length) ? 1 : 0);
} else if (verb === 'templates' || verb === 'list') {
  // every file is a row: one that cannot be read, or has no usable id, shows by file name
  const rows = check(yamls(verb === 'templates' ? TEMPLATES : BOTS));
  const usable = (r) => r.bot && typeof r.bot === 'object' && typeof r.bot.id === 'string';
  const how = (b) => (b.run ? (b.run.mode === 'scheduled' ? `cron ${b.run.cron}` : b.run.mode === 'heartbeat' ? `every ${b.run.every_minutes} min` : `on ${(b.run.on || []).join(', ')}`) : '?');
  if (json) say(JSON.stringify(rows.map((r) => (!usable(r) ? { file: r.file, id: null, valid: false } : { file: r.file, id: r.bot.id, enabled: r.bot.enabled === true, scope: r.bot.scope, run: r.bot.run, may: r.bot.may, cap: r.bot.cap, valid: !r.bad.length }))));
  else for (const r of rows) say(!usable(r) ? `${basename(r.file).padEnd(18)} (invalid: cel bot validate ${r.file})` : `${r.bot.id.padEnd(18)} ${(r.bot.enabled === true ? 'on' : 'off').padEnd(4)} ${r.bot.scope ? r.bot.scope.kind : '?'}  ${how(r.bot)}  may ${r.bot.may}${r.bad.length ? '  (invalid: cel bot validate)' : ''}`);
} else if (['enable', 'disable', 'run', 'add', 'tick', 'event', 'guard'].includes(verb)) {
  await owned(verb);
} else {
  process.stderr.write('usage: cel bot validate [<file>...] [--templates] [--json] | cel bot templates | cel bot list   (each [--json])\n');
  process.exit(2);
}
