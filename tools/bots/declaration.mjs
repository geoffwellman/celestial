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

export function publish(path, text, create = false) {
  mkdirSync(dirname(path), { recursive: true });
  const temp = `${path}.${randomUUID()}.tmp`;
  writeFileSync(temp, text, { flag: 'wx', mode: 0o600 });
  if (!create) return renameSync(temp, path);
  try { linkSync(temp, path); } finally { unlinkSync(temp); }
}
