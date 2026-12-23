// cel bot ... (lib/bot.sh runs this): the bot config check and the listing.
//   validate [<file>...] [--templates] [--json]   no file: every bot declared in the bots folder
//   templates [--json]                            the templates that ship, all disabled
//   list [--json]                                 the bots declared on this box
//   enable <id> | disable <id> | run <id> | add <template|file> [--id <id>] [--workspace <ws>]   the owner's (lib/bot.sh refuses an agent)
//   set-workspace <id> <ws>                       the owner's: the workspace the bot belongs to, one the registry names
//   tick                                          one pass: run every bot that is due (the steward runs it each minute)
//   event <name> [--repo r] [--pr n]              a PR opened, updated or merged... a triggered bot may wait for it
//   guard <id>                                    an action as JSON on stdin: exit 0 allowed, 1 refused, with why
import { readdirSync, existsSync, readFileSync, mkdirSync, statSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { join, basename, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { validateBot, explain, EVENTS } from './config.mjs';
import { authorize } from './guard.mjs';
import { openStore } from './store.mjs';
import { runBot } from './run.mjs';
import { tick } from './tick.mjs';
import { emit, since } from './events.mjs';
import { live } from './live.mjs';
import { declaration, publish, setWorkspace } from './declaration.mjs';
import { tryLock } from './lock.mjs';
import { botsDir, stateDir } from './dirs.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const TEMPLATES = join(here, '..', '..', 'templates', 'bots');
const STATE = stateDir();
const BOTS = botsDir();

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
// the workspaces cel's registry names, as cel's own host reader lists them (tools/bots/host.sh workspaces)
const registeredOrNull = () => {
  try { return JSON.parse(execFileSync('/bin/bash', [join(here, 'host.sh'), 'workspaces'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })); }
  catch { return null; }
};
const registeredWorkspaces = () => registeredOrNull() ?? fail('could not read the registered workspaces; nothing was changed');
// a workspace a bot belongs to is one the registry names: add and set-workspace both check it here, and say what is registered
const requireRegistered = (name, then) => {
  const known = registeredWorkspaces();
  if (!known.includes(name)) fail(`no workspace '${name}' is registered here (registered: ${known.join(', ')}): ${then}`);
};
// add's flags, each a name and its value once: --id <id> and --workspace <ws>
const addFlags = (pairs) => {
  const got = {};
  for (let i = 0; i < pairs.length; i += 2) {
    const key = pairs[i]; const value = pairs[i + 1];
    if (!['--id', '--workspace'].includes(key) || value === undefined || value.startsWith('--') || Object.hasOwn(got, key.slice(2))) fail('usage: cel bot add <template|file> [--id <id>] [--workspace <ws>]');
    got[key.slice(2)] = value;
  }
  return got;
};
const file = id => {
  const yaml = join(BOTS, `${id}.yaml`); const yml = join(BOTS, `${id}.yml`);
  if (existsSync(yaml) && existsSync(yml)) fail(`duplicate declarations for ${id}`);
  return existsSync(yml) ? yml : yaml;
};
const goodOrFail = (id) => {
  if (!/^[a-z][a-z0-9-]{0,39}$/.test(id || '')) fail(`name a bot: ${id ? `'${id}' is not a bot name` : 'no bot named'}`);
  if (!existsSync(file(id))) fail(`no bot '${id}' in ${BOTS} (cel bot list; cel bot add <template>)`);
  const [row] = check([file(id)]);
  if (row.bad.length) { for (const l of explain(row.bad)) process.stderr.write(`${file(id)}: ${l}\n`); fail(`${id} is not valid, so nothing was changed`); }
  return row.bot;
};
// a declared bot as its file says now, for a run that has just taken its lock; null when it is gone, doubled or not valid
const rereadBot = ({ id }) => {
  const named = yamls(BOTS).filter((f) => basename(f).replace(/\.ya?ml$/, '') === id);
  if (named.length !== 1) return null;
  const [row] = check(named);
  return row.bad.length ? null : row.bot;
};
// The JS entry point is executable directly too. Use the same role/ancestry
// test as bin/cel, before opening any declaration or state.
function requireOwner() {
  const identity = join(here, '../../lib/identity.sh');
  const mark = execFileSync('/bin/bash', ['-c', '. "${1%/*}/common.sh" && . "$1" || exit 2; cel_agent_marked || :', 'bot', identity], { encoding: 'utf8' });
  if (mark || process.env.CEL_INBOX_ME) fail('only the owner may control bots');
}

async function owned(v) {
  if (v !== 'guard') requireOwner();
  if (['enable', 'disable', 'run', 'guard'].includes(v) && args.length !== 1) fail(`usage: cel bot ${v} <id>`);
  if (v === 'enable' || v === 'disable') {
    const id = args[0]; const old = goodOrFail(id);
    const next = declaration(readFileSync(file(id), 'utf8'), v === 'enable');
    if (next.bot.id !== id) fail('the declaration changed; retry');
    const store = openStore(STATE, id);
    const previous = store.state();
    const enabling = v === 'enable' && (!old.enabled || previous.stopped);
    const cursor = enabling && old.run.mode === 'triggered' ? since(STATE, 0).total : null;
    if (v === 'disable') store.stop(true);
    publish(file(id), next.text);
    if (v === 'enable') store.update(s => {
      s.stopped = false;
      if (cursor !== null) s.eventsSeen = cursor;
      if (enabling && old.run.mode === 'scheduled') s.lastScheduled = Math.max(s.lastScheduled || 0, Date.now() - 60000);
    });
    say(v === 'enable' ? `${id} is on: it runs by its own schedule, within its caps` : `${id} is off and stopped: nothing of it runs, a round in progress ends`);
  } else if (v === 'run') {
    const bot = goodOrFail(rest[0]);
    const store = openStore(STATE, bot.id);
    const row = await runBot({ bot, store, services: live, reread: rereadBot, trigger: 'manual' });
    say(`${bot.id}: ${row.outcome}${row.said ? ` - ${row.said}` : ''}${row.spent ? ` (spent $${row.spent.toFixed(4)})` : ''}`);
    if (!['reported', 'unchanged'].includes(row.outcome)) process.exitCode = 1;
  } else if (v === 'add') {
    const from = args[0]; if (!from || from.startsWith('--')) fail('name a template (cel bot templates) or a file');
    // a bare name is a shipped template, whatever is in the working directory; a path is a file, and a folder is neither
    const named = join(TEMPLATES, `${from}.yaml`);
    const template = !from.includes('/') && existsSync(named);
    const src = template ? named : from;
    if (!existsSync(src) || statSync(src).isDirectory()) fail(`no template or file '${from}' (cel bot templates)`);
    const flags = addFlags(args.slice(1));
    // a shipped template bills a placeholder workspace: the owner names the one this bot belongs to
    if (template && flags.workspace === undefined) fail(`${from} bills a placeholder workspace: name the workspace this bot belongs to with --workspace <ws> (registered here: ${registeredWorkspaces().join(', ')}); nothing was added`);
    // the name is checked as a bot's scope.workspace is, then the workspace must be one the registry names
    let made;
    try { made = declaration(readFileSync(src, 'utf8'), false, flags.id, flags.workspace); } catch (e) { fail(`${e.message}; nothing was added`); }
    const { bot, text } = made;
    // a file's own workspace is held to the same: a template added by its path still names the placeholder
    requireRegistered(bot.scope.workspace, 'name one with --workspace <ws>; nothing was added');
    const id = bot.id; const dest = file(id);
    if (existsSync(dest) || existsSync(join(BOTS, `${id}.yml`))) fail(`not added: ${dest} already exists`);
    publish(dest, text, true);
    say(`added ${id} (off): ${dest}\nturn it on with: cel bot enable ${id}`);
  } else if (v === 'set-workspace') {
    // the workspace a bot belongs to, changed on its own: the registry's check add makes, and the file's one value. A run in
    // progress holds the round lock, so the change waits for it to end rather than landing mid-run.
    if (args.length !== 2) fail('usage: cel bot set-workspace <id> <workspace>');
    const [id, workspace] = args;
    const old = goodOrFail(id);
    requireRegistered(workspace, 'nothing was changed');
    mkdirSync(join(STATE, id), { recursive: true });
    const release = tryLock(join(STATE, id, '.round.lock'));
    if (release === null) fail(`${id} is running: its workspace changes when the run ends; nothing was changed`);
    try {
      publish(file(id), setWorkspace(readFileSync(file(id), 'utf8'), workspace).text);
    } catch (e) { fail(`${e.message}; nothing was changed`); } finally { release(); }
    say(`${id} belongs to workspace ${workspace} now${old.enabled ? ' (it stays on)' : ' (it stays off)'}`);
  } else if (v === 'tick') {
    const rows = check(yamls(BOTS));
    const ids = new Set(); const duplicate = new Set();
    for (const r of rows) {
      if (r.bad.length) { process.stderr.write(`${r.file}: ${explain(r.bad).join('; ')}\n`); continue; }
      if (ids.has(r.id)) duplicate.add(r.id);
      ids.add(r.id);
    }
    for (const id of duplicate) process.stderr.write(`duplicate declarations for ${id}; skipped\n`);
    const bots = rows.filter(r => !r.bad.length && !duplicate.has(r.id)).map(r => r.bot);
    if (args.length) fail('usage: cel bot tick');
    const done = await tick({ bots, root: STATE, services: live, reread: (b) => { const now = rereadBot(b); return now && now.enabled === true ? now : null; } });
    for (const d of done) say(`${d.id || '-'}: ${d.outcome}${d.trigger ? ` (${d.trigger})` : ''}${d.said ? ` - ${d.said}` : ''}`);
  } else if (v === 'event') {
    const name = rest[0];
    if (!EVENTS.includes(name)) fail(`'${name || ''}' is not an event (${EVENTS.join(', ')})`);
    const event = { event: name };
    for (let i = 1; i < args.length; i += 2) {
      const key = args[i].slice(2); const value = args[i + 1];
      if (!['--repo', '--pr', '--workspace', '--product'].includes(args[i]) || !value || key in event ||
          !(key === 'pr' ? /^[1-9][0-9]*$/ : /^[A-Za-z0-9][A-Za-z0-9._-]*$/).test(value)) fail(`invalid event field ${args[i]}`);
      event[key] = value;
    }
    if (name.startsWith('pr_') && !(event.repo && event.workspace && event.pr)) fail('a PR event requires --workspace, --repo and --pr');
    mkdirSync(STATE, { recursive: true });
    emit(STATE, event);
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
  const how = (b) => (b.run ? (b.run.mode === 'scheduled' ? `cron ${b.run.cron}` : b.run.mode === 'heartbeat' ? `every ${b.run.every_minutes} min` : `on ${Array.isArray(b.run.on) ? b.run.on.join(', ') : '?'}`) : '?');
  // cel's registry says whether each bot's workspace is one it names (null when the registry cannot be read): a bot it does not
  // cannot run or bill until its workspace is changed, and the listing says so
  const known = verb === 'list' ? registeredOrNull() : null;
  const knownOf = (r) => (known === null || !usable(r) || !r.bot.scope ? null : known.includes(r.bot.scope.workspace));
  if (json) say(JSON.stringify(rows.map((r) => (!usable(r) ? { file: r.file, id: null, valid: false } : { file: r.file, id: r.bot.id, about: r.bot.about ?? null, enabled: r.bot.enabled === true, scope: r.bot.scope, run: r.bot.run, may: r.bot.may, outside: r.bot.outside ?? [], cap: r.bot.cap, valid: !r.bad.length, workspace_known: knownOf(r) }))));
  else for (const r of rows) say(!usable(r) ? `${basename(r.file).padEnd(18)} (invalid: cel bot validate ${r.file})` : `${r.bot.id.padEnd(18)} ${(r.bot.enabled === true ? 'on' : 'off').padEnd(4)} ${r.bot.scope ? r.bot.scope.kind : '?'}  ${how(r.bot)}  may ${r.bot.may}${r.bad.length ? '  (invalid: cel bot validate)' : ''}${knownOf(r) === false ? `  (workspace ${r.bot.scope.workspace} is not registered here: it cannot run or bill until cel bot set-workspace ${r.bot.id} <ws>)` : ''}`);
} else if (['enable', 'disable', 'run', 'add', 'set-workspace', 'tick', 'event', 'guard'].includes(verb)) {
  await owned(verb).catch(e => fail(e.message));
} else {
  process.stderr.write('usage: cel bot validate [<file>...] [--templates] [--json] | cel bot templates | cel bot list   (each [--json])\n');
  process.exit(2);
}
