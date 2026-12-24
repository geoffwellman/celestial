// WHAT A FAILED COMMAND SAID (b234). The dashboard runs cel, gh, git and python for its feeds. One rule picks the line a
// page shows, and one place writes the whole output to the dashboard's log: every runner imports `execFile` from here.
import { execFile as nodeExecFile } from 'node:child_process';
import { basename } from 'node:path';
import { redact } from '../drive/transcript.mjs';

const LINE_MAX = 300;
const LOG_MAX = 4000; // characters of output kept in the log for one failure
const REPEAT_MS = 600000; // the same failure again within this is counted, not written again

const plain = (s) => String(s ?? '').replace(/\x1b\[[0-9;]*m/g, '');
// secrets go before anything is cut: half a token no longer looks like one
const cut = (s, n) => (s.length > n ? `${s.slice(0, n - 1)}…` : s);

const FRAME = /^\s*at (?:.*\(.*:\d+(?::\d+)?\)|(?:async )?\S*:\d+(?::\d+)?|.*<anonymous>.*)$/;
const NODE_VERSION = /^Node\.js v\d+\.\d+/;
const NAMED = /^(?:Uncaught )?(?:[A-Za-z_$][\w$.]*)?(?:Error|Exception)(?: \[[\w-]+\])?(?::|$)/;

// The line that names the error: cel's last refusal (its ✗ line) when there is one; of a crash in node, its
// `TypeError: ...`; of anything else the last line it wrote. Never node's version, a stack frame or a blank line; '' when
// it wrote none.
export const errorLine = (text) => {
  const all = plain(redact(plain(text))).split('\n').map((l) => l.trimEnd()).filter((l) => l.trim());
  const crashed = all.some((l) => NODE_VERSION.test(l) || FRAME.test(l));
  const lines = all.filter((l) => !NODE_VERSION.test(l) && !FRAME.test(l)).map((l) => l.trim());
  const refused = lines.findLast((l) => l.startsWith('✗'))?.replace(/^✗\s*/, '');
  const named = refused || (crashed ? lines.find((l) => NAMED.test(l)) : null);
  return cut(named ?? lines.at(-1) ?? '', LINE_MAX);
};
export const crashed = (text) => plain(text).split('\n').some((l) => NODE_VERSION.test(l) || FRAME.test(l));

// the command's name for the log: the program and its leading words, never an option or a value
const nameOf = (cmd, args) => {
  const words = [];
  for (const a of args) { if (words.length === 3 || !/^[a-z][a-z-]*$/.test(a)) break; words.push(a); }
  return [basename(String(cmd)), ...words].join(' ');
};
// two failures are the same one when they differ only in a number, an id or a temporary path
const sameAs = (line) => line.replace(/\/tmp\/\S+|\b(?=[0-9a-f-]*\d)[0-9a-f-]{7,}\b|\d+/gi, '#');
const seen = new Map();
const logFailure = (cmd, args, timeout, err, out, errOut) => {
  const said = plain(errOut);
  // a check that answers "no" in JSON with nothing on stderr is an answer (cel pipeline validate)
  if (typeof err.code === 'number' && !said.trim() && String(out ?? '').trim()) return;
  const how = typeof err.code === 'number' && !err.killed && !err.signal ? `exit ${err.code}`
    : err.killed ? `stopped after ${timeout} ms` : err.signal ? `ended by ${err.signal}` : `not run: ${err.code || 'unknown'}`;
  logSaid(nameOf(cmd, args), how, said);
};
// one failure to the log, its secrets removed; also for a command that answered, and said in the answer what it could not read
export const logSaid = (name, how, said) => {
  const body = cut(redact(said).trim().replace(/\r?\n/g, '\\n'), LOG_MAX) || '(nothing on stderr)';
  const key = `${name}|${how}|${sameAs(errorLine(said))}`;
  const now = Date.now();
  for (const [k, s] of seen) if (now - s.at >= REPEAT_MS && k !== key) seen.delete(k);
  const s = seen.get(key);
  if (s && now - s.at < REPEAT_MS) { s.more++; return; }
  seen.set(key, { at: now, more: 0 });
  console.error(`${new Date(now).toISOString()} failed: ${name}: ${how}${s?.more ? ` (and ${s.more} times since it was last written)` : ''}: ${body}`);
};

// node's execFile, its failures logged
export const execFile = (cmd, args, opts, done) => nodeExecFile(cmd, args, opts, (err, out, errOut) => {
  if (err) logFailure(cmd, args, opts?.timeout, err, out, errOut);
  done(err, out, errOut);
});
