// A STAND-IN FOR THE VOICE PROVIDER, for Talk's tests: Google's token
// endpoint and the Live websocket a browser opens with the token it minted.
// No test dependency is installed for this: the websocket is node's own http
// server and a few lines of framing.
//
//   node talk-voice-standin.mjs <log> <stray-log> <mode-file> <prefix>
//
// It binds port 0 on 127.0.0.1 and prints "port <n>". Everything it serves is
// under <prefix>, a path only its own dashboard knows; anything else is
// answered 404 and kept apart in <stray-log>.
//
// POST <prefix>/v1beta/auth_tokens - a mint: one line in <log> with the path,
//   the key header and the body. <mode-file> "deny" answers 403 as Google does
//   for a bad key; "slow" answers after half a second, so mints asked at once
//   are all in flight together. A mint whose setup carries a resumption handle
//   is a resume: it gets a token of its own ("auth_tokens/stand-in-resume-<n>");
//   every other mint gets "auth_tokens/stand-in-token".
//
// <prefix>/ws/...BidiGenerateContentConstrained?access_token=<token> - the
//   voice session. After the setup message it says setupComplete, gives a
//   resumption handle, and then talks: a line every 200 ms, the owner's and
//   the voice's by turns ("Owner line 1.", "Voice line 2." ...), with a fresh
//   handle now and then. It counts the audio chunks it is sent. A resume token
//   carries on the talk its handle came from, line numbers and all; one whose
//   handle it never gave is closed at once (1008), as is every resume while
//   <mode-file> says "no-resume".
//
// POST <prefix>/control/drop - cut every open voice connection with no close
//   frame, as a lost network does (the browser sees 1006).
// GET  <prefix>/control/state - {talks: [{id, lines, audio, connections}], open}.
// <mode-file> "reads": instead of talking, the voice makes one turn of three
//   reads, each a tool call in a message of its own 300 ms after the last and
//   none waiting for a reply, then ends the turn. Each reply the page sends
//   back is kept in control/state with its time and call ids, and the voice
//   says one line for it.
// <mode-file> "reads-wait": the same turn of reads, but the voice then waits
//   for the page's reply before it ends its turn, as a model that pauses for its
//   calls does; it ends the turn once the reply has come.
import { createServer } from 'node:http';
import { createHash } from 'node:crypto';
import { appendFileSync, readFileSync } from 'node:fs';

const [log, stray, modeFile, prefix] = process.argv.slice(2);
const WS_PATH = '/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained';
const mode = () => { try { return readFileSync(modeFile, 'utf8').trim(); } catch { return 'ok'; } };

const talks = [];            // {id, lines, audio, connections}
const handles = new Map();   // handle -> its talk
const resumes = new Map();   // resume token -> the handle it was minted with
const open = new Set();      // live sockets

const frame = (opcode, payload) => {
  const n = payload.length;
  let head;
  if (n < 126) head = Buffer.from([0x80 | opcode, n]);
  else if (n < 65536) head = Buffer.from([0x80 | opcode, 126, n >> 8, n & 255]);
  else { head = Buffer.alloc(10); head[0] = 0x80 | opcode; head[1] = 127; head.writeBigUInt64BE(BigInt(n), 2); }
  return Buffer.concat([head, payload]);
};

// one voice connection: `talk` is the talk it carries on, null for a way in
// the stand-in refuses
const serve = (socket, talk) => {
  const say = (m) => socket.write(frame(1, Buffer.from(JSON.stringify(m))));
  const close = (code, reason) => {
    const body = Buffer.alloc(2 + Buffer.byteLength(reason));
    body.writeUInt16BE(code, 0);
    body.write(reason, 2);
    socket.end(frame(8, body));
  };
  let timer;
  let readsMode = false;
  let readsWaits = false;
  const handle = () => {
    const h = `handle-${talk.id}-${talk.lines}`;
    handles.set(h, talk);
    say({ sessionResumptionUpdate: { newHandle: h, resumable: true } });
  };
  const text = (m) => {
    if (m.setup) {
      if (!talk) { close(1008, 'the session to resume was not found'); return; }
      talk.connections++;
      say({ setupComplete: {} });
      handle();
      const kind = mode();
      readsMode = kind === 'reads' || kind === 'reads-wait';
      readsWaits = kind === 'reads-wait';
      if (!readsMode) timer = setInterval(() => {
        const n = ++talk.lines;
        say({ serverContent: n % 2 ? { inputTranscription: { text: `Owner line ${n}.` } } : { outputTranscription: { text: `Voice line ${n}.` } } });
        if (n % 5 === 0) handle();
      }, 200);
    }
    // the owner's first words (the fake microphone's audio) start the turn
    if (m.realtimeInput && talk) {
      talk.audio++;
      if (readsMode && !talk.reads && talk.audio >= 5) readsTurn();
    }
    if (m.toolResponse && talk && talk.reads) {
      const rs = Array.isArray(m.toolResponse.functionResponses) ? m.toolResponse.functionResponses : [];
      talk.reads.replies.push({ at: Date.now(), ids: rs.map((r) => r.id), answered: rs.filter((r) => r.response && !r.response.error).length, audio: talk.audio });
      say({ serverContent: { outputTranscription: { text: 'Here is what the reads found.' } } });
      say({ serverContent: { turnComplete: true } });
    }
  };
  // the turn of three reads, one call every 300 ms, then the end of the turn
  const readsTurn = () => {
    talk.reads = { calls: [], replies: [] };
    [['r1', 'list_backlog'], ['r2', 'list_open_prs'], ['r3', 'in_flight']].forEach(([id, name], i) => setTimeout(() => {
      talk.reads.calls.push({ id, name, at: Date.now() });
      say({ toolCall: { functionCalls: [{ id, name, args: {} }] } });
    }, 300 * i));
    if (!readsWaits) setTimeout(() => say({ serverContent: { turnComplete: true } }), 900);
  };
  let buf = Buffer.alloc(0);
  let parts = [];
  socket.on('data', (d) => {
    buf = Buffer.concat([buf, d]);
    for (;;) {
      if (buf.length < 2) return;
      const op = buf[0] & 0x0f;
      const fin = (buf[0] & 0x80) !== 0;
      let n = buf[1] & 0x7f;
      let at = 2;
      if (n === 126) { if (buf.length < 4) return; n = buf.readUInt16BE(2); at = 4; }
      else if (n === 127) { if (buf.length < 10) return; n = Number(buf.readBigUInt64BE(2)); at = 10; }
      if (buf.length < at + 4 + n) return;
      const mask = buf.subarray(at, at + 4);
      const payload = Buffer.from(buf.subarray(at + 4, at + 4 + n));
      for (let i = 0; i < n; i++) payload[i] ^= mask[i % 4];
      buf = buf.subarray(at + 4 + n);
      if (op === 8) { socket.end(frame(8, payload.subarray(0, 2))); return; }
      if (op === 9) { socket.write(frame(10, payload)); continue; }
      if (op !== 0 && op !== 1 && op !== 2) continue;
      parts.push(payload);
      if (!fin) continue;
      const whole = Buffer.concat(parts);
      parts = [];
      try { text(JSON.parse(whole.toString('utf8'))); } catch { /* not a message */ }
    }
  });
  const gone = () => { clearInterval(timer); open.delete(socket); };
  socket.on('close', gone);
  socket.on('error', gone);
  open.add(socket);
};

const srv = createServer(async (req, res) => {
  let body = '';
  for await (const c of req) body += c;
  const path = (req.url || '').startsWith(prefix) ? req.url.slice(prefix.length) : null;
  const json = (code, v) => res.writeHead(code, { 'content-type': 'application/json' }).end(JSON.stringify(v));
  if (req.method === 'POST' && path === '/control/drop') {
    const n = open.size;
    for (const s of open) s.destroy();
    json(200, { dropped: n });
    return;
  }
  if (req.method === 'GET' && path === '/control/state') { json(200, { talks, open: open.size }); return; }
  if (req.method !== 'POST' || path !== '/v1beta/auth_tokens') {
    appendFileSync(stray, JSON.stringify({ method: req.method, url: req.url }) + '\n');
    res.writeHead(404).end();
    return;
  }
  let parsed = null;
  try { parsed = JSON.parse(body || '{}'); } catch { parsed = body; }
  appendFileSync(log, JSON.stringify({ path, key: req.headers['x-goog-api-key'] || null, body: parsed }) + '\n');
  const m = mode();
  if (m === 'deny') { res.writeHead(403, { 'content-type': 'application/json' }).end('{"error":{"code":403,"message":"Method doesn\'t allow unregistered callers (callers without established identity). Please use API Key."}}'); return; }
  if (m === 'slow') await new Promise((r) => setTimeout(r, 500));
  const setup = parsed && typeof parsed === 'object' ? parsed.bidiGenerateContentSetup : null;
  const handle = setup && setup.sessionResumption ? setup.sessionResumption.handle : undefined;
  let name = 'auth_tokens/stand-in-token';
  if (typeof handle === 'string' && handle) {
    name = `auth_tokens/stand-in-resume-${resumes.size + 1}`;
    resumes.set(name, handle);
  }
  json(200, { name });
});

srv.on('upgrade', (req, socket) => {
  const url = new URL(req.url || '/', 'http://localhost');
  const key = req.headers['sec-websocket-key'];
  if (url.pathname !== prefix + WS_PATH || !key) {
    appendFileSync(stray, JSON.stringify({ method: 'UPGRADE', url: req.url }) + '\n');
    socket.destroy();
    return;
  }
  const accept = createHash('sha1').update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
  socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
  const token = url.searchParams.get('access_token') || '';
  let talk;
  if (resumes.has(token)) talk = mode() === 'no-resume' ? null : handles.get(resumes.get(token)) || null;
  else { talk = { id: talks.length + 1, lines: 0, audio: 0, connections: 0 }; talks.push(talk); }
  serve(socket, talk);
});

srv.listen(0, '127.0.0.1', () => console.log(`port ${srv.address().port}`));
