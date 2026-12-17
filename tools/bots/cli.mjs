// cel bot ... (lib/bot.sh runs this): the bot config check and the listing.
//   validate [<file>...] [--templates] [--json]   no file: every bot declared in the bots folder
//   templates [--json]                            the templates that ship, all disabled
//   list [--json]                                 the bots declared on this box
import { readdirSync, existsSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { join, basename, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { validateBot, explain } from './config.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const TEMPLATES = join(here, '..', '..', 'templates', 'bots');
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
} else {
  process.stderr.write('usage: cel bot validate [<file>...] [--templates] [--json] | cel bot templates | cel bot list   (each [--json])\n');
  process.exit(2);
}
