// THE MAIL THE DASHBOARD READS. A workspace's mailbox and read positions are
// cel's to read (docs/inbox.md, "For a script that reads mail"): the dashboard
// asks `cel inbox export` for the records and `cel inbox cursors` for the
// cursors, and never opens a mailbox or a cursor file itself. One instance per
// process (server.mjs), shared by the inbox card, the activity feed and the
// stamps that say when they must be read again.
//
// A read starts a process only when the stamp of the workspace's mail files
// says it changed; an unchanged mailbox starts none. A change asks only for the
// lines after the last one held: `--after` one position before it, so that line
// comes back first, and when it does not (a prune rewrote the mailbox) the whole
// mailbox is read. A mailbox not read whole for ten minutes is read whole. A
// failed read throws cel's words and is never read as no mail: the caller keeps
// the last good answer (cached.mjs), and the next ask reads again.
import { readdirSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { join } from 'node:path';
import { stampOf } from './cached.mjs';
import { errorLine, execFile } from './childerr.mjs';

const WHOLE_MS = 10 * 60 * 1000;
const MAIL_FILE = /\.(jsonl|db|db-wal)$/;

// `<ws>.<recipient>.cursor` and `<ws>.<recipient>.<reader>.cursor`: names hold no dot
const cursorOf = (ws, n) => {
  if (!n.startsWith(`${ws}.`) || !n.endsWith('.cursor')) return false;
  const parts = n.slice(ws.length + 1, -'.cursor'.length).split('.');
  return parts.length <= 2 && parts.every((p) => p.length > 0);
};

// A record is one JSON object; a line that is not one is no record, and is skipped.
const record = (raw) => {
  try {
    const v = JSON.parse(raw);
    return v && typeof v === 'object' && !Array.isArray(v) ? v : null;
  } catch { return null; }
};

// fn(seq, raw) for each line `cel inbox export --seq` gave: `SEQ<TAB>record`, in order
const eachLine = (text, fn) => {
  for (let at = 0; at < text.length;) {
    let end = text.indexOf('\n', at);
    if (end < 0) end = text.length;
    const tab = text.indexOf('\t', at);
    if (tab >= 0 && tab < end) fn(Number(text.slice(at, tab)), text.slice(tab + 1, end));
    at = end + 1;
  }
};

export const createMail = ({ inboxDir, cel, now = () => Date.now() }) => {
  const mailFiles = (ws) => [`${ws}.jsonl`, `${ws}.db`, `${ws}.db-wal`].map((n) => join(inboxDir, n));
  const listed = (keep) => {
    try { return readdirSync(inboxDir).filter(keep).sort().map((n) => join(inboxDir, n)); } catch { return []; }
  };
  const folderFiles = () => listed((n) => MAIL_FILE.test(n));
  const cursorFiles = (ws) => listed((n) => cursorOf(ws, n));

  const exportText = (ws, after) => new Promise((resolve, reject) => {
    const args = ['inbox', 'export', '--workspace', ws, '--if-exists', '--seq'];
    if (after !== undefined) args.push('--after', String(after));
    execFile(cel(), args, { timeout: 60000, maxBuffer: 256 * 1024 * 1024 }, (err, out, errOut) => {
      if (err) return reject(new Error(errorLine(`${out ?? ''}\n${errOut ?? ''}`) || `cel inbox export ${ws} gave no answer`));
      resolve(String(out));
    });
  });

  const wholeRows = async (ws) => {
    const text = await exportText(ws);
    const digest = createHash('sha1').update(text).digest('base64');
    const rows = [];
    let last = null;
    eachLine(text, (seq, raw) => {
      last = { seq, raw };
      const r = record(raw);
      if (r) rows.push(r);
    });
    return { rows, last, digest };
  };

  // the lines after the held one, when the export begins with that very line (same position, same text); else null
  const sinceLast = async (st) => {
    const text = await exportText(st.ws, st.last.seq - 1);
    let first = true;
    let held = false;
    let last = st.last;
    const added = [];
    eachLine(text, (seq, raw) => {
      if (first) { first = false; held = seq === st.last.seq && raw === st.last.raw; return; }
      if (!held) return;
      last = { seq, raw };
      const r = record(raw);
      if (r) added.push(r);
    });
    return held ? { added, last } : null;
  };

  const readRows = async (st) => {
    if (st.value !== undefined && st.last && st.last.seq > 0 && now() - st.whole < WHOLE_MS) {
      const got = await sinceLast(st);
      if (got) {
        st.last = got.last;
        if (!got.added.length) return st.value;
        // the contents are no longer the ones the digest names
        st.digest = undefined;
        return st.value.concat(got.added);
      }
    }
    const prev = st.digest;
    const w = await wholeRows(st.ws);
    st.digest = w.digest;
    st.last = w.last;
    st.whole = now();
    // the same mail again keeps the array, so nothing that compares it sees a change
    return st.value !== undefined && w.digest === prev ? st.value : w.rows;
  };

  const readCursors = (st) => new Promise((resolve, reject) => {
    execFile(cel(), ['inbox', 'cursors', '--workspace', st.ws, '--json'], { timeout: 60000, maxBuffer: 16 * 1024 * 1024 }, (err, out, errOut) => {
      if (err) return reject(new Error(errorLine(`${out ?? ''}\n${errOut ?? ''}`) || `cel inbox cursors ${st.ws} gave no answer`));
      const map = new Map();
      try {
        for (const line of String(out).split('\n')) {
          if (!line) continue;
          const c = JSON.parse(line);
          if (typeof c.cursor !== 'string') throw new Error('no cursor name');
          map.set(c.cursor, { mark: String(c.mark ?? ''), holes: new Set(Array.isArray(c.holes) ? c.holes.map(String) : []) });
        }
      } catch { return reject(new Error(`cel inbox cursors ${st.ws}: an answer it could not read`)); }
      resolve(map);
    });
  });

  const slots = new Map();
  const slot = (kind, ws) => {
    const k = `${kind}:${ws}`;
    let st = slots.get(k);
    if (!st) slots.set(k, (st = { ws, value: undefined, stamp: undefined, p: null, pStamp: undefined, last: null, digest: undefined, whole: 0 }));
    return st;
  };
  // One read in flight per workspace and kind. An ask whose stamp is the kept one gets the kept answer and starts nothing;
  // an ask while a read runs shares it when that read began at the same stamp, else it waits for the read and reads once more.
  const flight = (st, stampNow, read) => {
    const s = stampNow();
    if (st.value !== undefined && st.stamp === s) return Promise.resolve(st.value);
    if (st.p) return st.pStamp === s ? st.p : st.p.then(() => flight(st, stampNow, read));
    const p = Promise.resolve()
      .then(() => read(st))
      .then((value) => { st.value = value; st.stamp = s; return value; })
      .finally(() => { if (st.p === p) st.p = null; });
    st.p = p;
    st.pStamp = s;
    return p;
  };

  // the workspace's records, in mailbox order; the array is new only when a record is new, and its records are never changed
  const rows = (ws) => flight(slot('rows', ws), () => stampOf(mailFiles(ws)), readRows);
  // name -> { mark, holes: Set } for every cursor of the workspace; a cursor file's change moves the stamp too
  const cursors = (ws) => flight(slot('cursors', ws), () => stampOf([...mailFiles(ws), ...cursorFiles(ws)]), readCursors);

  return { mailFiles, folderFiles, cursorFiles, rows, cursors };
};
