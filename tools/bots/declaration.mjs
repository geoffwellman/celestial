// Edit the declaration in memory. No staging area named by untrusted YAML,
// and no write at all until the final bytes parse as the intended bot.
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
import { linkSync, mkdirSync, renameSync, unlinkSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import { validateBot, explain } from './config.mjs';

const parse = input => JSON.parse(execFileSync('yq', ['-c', '.', '-'], { input, encoding: 'utf8', stdio: 'pipe' }));

// `workspace`, when given, is the workspace the bot bills (cel bot add --workspace): it replaces the file's own, and is checked
// the way any bot's scope.workspace is.
export function declaration(text, enabled, override, workspace) {
  const original = parse(text);
  let bot = { ...original, enabled, id: override ?? original?.id };
  if (workspace !== undefined) bot = { ...bot, scope: { ...bot.scope, workspace } };
  const bad = validateBot(bot);
  if (bad.length) throw new Error(`not a valid bot: ${explain(bad).join('; ')}`);
  let next = text;
  if (override !== undefined) next = next.replace(/^id:.*$/m, `id: ${bot.id}`);
  // the scope's own workspace, on its line or in its block: the same word in a comment above it is not the setting
  if (workspace !== undefined) next = next.replace(/^(scope:(?:[^\n#]|\n[ \t])*?\bworkspace:[ \t]*)[^,}\s#]+/m, `$1${workspace}`);
  next = /^enabled:.*$/m.test(next) ? next.replace(/^enabled:.*$/m, `enabled: ${enabled}`)
    : next.replace(/^(id:.*)$/m, `$1\nenabled: ${enabled}`);
  // Preserve comments for ordinary block YAML. For flow mappings or aliases
  // fall back to the complete validated object (JSON is also YAML).
  try { if (isDeepStrictEqual(parse(next), bot)) return { bot, text: next }; } catch { /* use canonical form */ }
  const canonical = `${JSON.stringify(bot, null, 2)}\n`;
  if (!isDeepStrictEqual(parse(canonical), bot)) throw new Error('cannot save this declaration without changing it');
  return { bot, text: canonical };
}

// cel bot set-workspace: the scope's workspace value and nothing else. The scope block is read line by line (a comment line is
// not part of it, and the block ends at the first line indented no deeper than the scope's own, which covers YAML and JSON alike);
// the one workspace value in it is replaced in place, its quotes kept. The new text is parsed and checked against the bot with
// that one value changed, and only then does the caller write it. A file that cannot be changed so is refused, never rewritten.
export function setWorkspace(text, workspace) {
  const original = parse(text);
  const lines = text.split('\n');
  const at = lines.findIndex((l) => /^[ \t]*"?scope"?[ \t]*:/.test(l));
  if (at < 0) throw new Error('the file has no scope to change');
  const indent = lines[at].match(/^[ \t]*/)[0].length;
  const hits = [];
  for (let i = at; i < lines.length; i++) {
    const line = lines[i];
    if (i > at && /^[ \t]*(#|$)/.test(line)) continue;
    if (i > at && line.match(/^[ \t]*/)[0].length <= indent) break;
    const code = line.replace(/(^|\s)#.*$/, '');
    const m = /(?<![\w-])("?)workspace\1[ \t]*:[ \t]*("[^"\n]*"|'[^'\n]*'|[^,}\]\s]+)/.exec(code);
    if (m) hits.push({ i, token: m[2], start: m.index + m[0].length - m[2].length });
  }
  if (hits.length !== 1) throw new Error(`the scope names its workspace ${hits.length ? 'more than once' : 'nowhere'}, so it cannot be changed by hand`);
  const { i, token, start } = hits[0];
  const quote = /^["']/.test(token) ? token[0] : '';
  lines[i] = lines[i].slice(0, start) + quote + workspace + quote + lines[i].slice(start + token.length);
  const next = lines.join('\n');
  const bot = { ...original, scope: { ...original.scope, workspace } };
  const bad = validateBot(bot);
  if (bad.length) throw new Error(`not a valid bot: ${explain(bad).join('; ')}`);
  let same = false;
  try { same = isDeepStrictEqual(parse(next), bot); } catch { /* not read back: refused below */ }
  if (!same) throw new Error('cannot change this file\'s workspace without rewriting it: edit scope.workspace by hand');
  return { bot, text: next };
}

export function publish(path, text, create = false) {
  mkdirSync(dirname(path), { recursive: true });
  const temp = `${path}.${randomUUID()}.tmp`;
  writeFileSync(temp, text, { flag: 'wx', mode: 0o600 });
  if (!create) return renameSync(temp, path);
  try { linkSync(temp, path); } finally { unlinkSync(temp); }
}
