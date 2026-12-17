// TALK'S QWEN REALTIME PROVIDER (tools/dash/talk.mjs holds the adapter
// contract): Alibaba Cloud Model Studio's Qwen-Omni-Realtime, which runs in
// Singapore or Beijing only.
//
// WHY THIS ONE IS A RELAY. DashScope's realtime WebSocket is opened with an
// `Authorization: Bearer <key>` header, which a browser cannot set, and it has
// no short-lived secret to hand a browser instead (docs:
// alibabacloud.com/help/en/model-studio/realtime, "Connection parameters").
// So the browser never talks to Alibaba. It opens a WebSocket to THIS
// dashboard (/api/talk/relay) with a single-use ticket the grant gave it, and
// the dashboard holds the upstream connection, with the key in its header.
// The key is read from the server's environment (DASHSCOPE_API_KEY, which
// `cel dash` loads from a workspace's env.local) and never leaves this file's
// upstream call.
//
// THE RELAY IS A FILTER, NOT A PIPE. The session setup (model, voice,
// transcription, system prompt, tools) is sent upstream by the server, from
// what was locked at the grant, and the browser's own session.update is
// dropped. Of what the browser sends, only audio, a user text line, a tool's
// result and a request for a reply go on. The browser is told the session is
// ready when Alibaba confirms the server's setup (session.updated).
//
// A DROPPED CONNECTION CANNOT BE PICKED UP (no handle), so this adapter has no
// resume(): a talk whose connection drops ends and is handed over.
//
// PER-PROVIDER SETTINGS come from `talk.qwen:` in the box config and arrive as
// cfg.settings: workspace_id (Alibaba's workspace id; the endpoint is per
// workspace), region (ap-southeast-1, the default, or cn-beijing) and
// usd_per_minute. Alibaba publishes its realtime prices only in the Model
// Studio console, so NO RATE IS ASSUMED: with no usd_per_minute set, Qwen is
// not configured and a talk cannot start with it.
import { randomBytes } from 'node:crypto';
import { accept } from './ws-lite.mjs';

export const QWEN_DEFAULT_MODEL = 'qwen3.8-omni-flash-realtime';
export const QWEN_DEFAULT_VOICE = 'Tina';
export const QWEN_RATE_NOTE = 'Alibaba lists realtime prices only in its Model Studio console, so the rate is the one in talk.qwen.usd_per_minute in the box config';
// audio is metered by tokens: 7 a second in and 12.5 a second out on
// qwen3.8-omni-flash-realtime (same page, "Billing rules"), so the rate to
// set is those tokens at the console's per-token prices, in and out together

const REGIONS = ['ap-southeast-1', 'cn-beijing'];
const WORKSPACE = /^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/;
const START_MS = 60000;
const CREDIT = /quota|balance|arrear|overdue|insufficient|credit|bill/i;
// an error after setup that still ends the talk: the key is refused
const AUTH = /invalid[_ ]?api[_ ]?key|unauthori[sz]ed|forbidden|access denied/i;
const TICKET = /^[0-9a-f]{36}$/;
// the codes a server may put in a close frame
const SENDABLE = (c) => c === 1000 || (c >= 1001 && c <= 1003) || (c >= 1007 && c <= 1011) || (c >= 3000 && c <= 4999);
const MAX_AUDIO_B64 = 400000;
const MAX_TEXT = 8000;

const settingsOf = (s) => {
  const x = s && typeof s === 'object' ? s : {};
  const rate = Number(x.usd_per_minute);
  return {
    workspace: typeof x.workspace_id === 'string' && WORKSPACE.test(x.workspace_id) ? x.workspace_id : '',
    region: REGIONS.includes(x.region) ? x.region : REGIONS[0],
    rate: Number.isFinite(rate) && rate > 0 && rate <= 100 ? rate : 0,
  };
};

export const createQwen = ({ key = () => process.env.DASHSCOPE_API_KEY || '', base = () => process.env.CEL_TALK_QWEN_BASE || '', now = () => Date.now() } = {}) => {
  const urlOf = (settings, model) => {
    const s = settingsOf(settings);
    const root = base() || `wss://${s.workspace}.${s.region}.maas.aliyuncs.com`;
    return `${root.replace(/^http/, 'ws')}/api-ws/v1/realtime?model=${encodeURIComponent(model)}`;
  };
  const explainClose = (code, reason) => {
    const why = String(reason || '');
    if (CREDIT.test(why)) return 'The Alibaba account has no balance left, so Talk cannot run: top up in the Model Studio console, then try again.';
    if (code === 1008 || /^Alibaba refused/.test(why)) return `Alibaba refused the connection (${why.replace(/^Alibaba refused( the connection)?:? ?/, '').slice(0, 160) || `close ${code}`}): check DASHSCOPE_API_KEY, talk.qwen.workspace_id and talk.qwen.region (the key must be for that region), then run cel dash --restart.`;
    if (code === 1000 || code === 1005) return null;
    return `The voice session closed early (${code}${why ? `: ${why.slice(0, 160)}` : ''}). Try again; if it keeps happening, run the connection check.`;
  };
  const sessionUpdate = ({ voice, system, tools }) => ({
    type: 'session.update',
    session: {
      modalities: ['text', 'audio'],
      instructions: system,
      turn_detection: { type: 'server_vad', threshold: 0.5, prefix_padding_ms: 500, silence_duration_ms: 800 },
      input_audio_transcription: { model: 'qwen3-asr-flash-realtime' },
      audio: {
        input: { format: { type: 'pcm', sample_rate: 16000 } },
        output: { voice, format: { type: 'pcm', sample_rate: 24000 } },
      },
      ...(tools.length ? { tools: tools.map((t) => ({ type: 'function', function: { name: t.name, description: t.description, parameters: t.parameters } })) } : {}),
    },
  });

  // THE UPSTREAM CONNECTION, with the key in its header. on(event) gets each
  // parsed server event; end(code, reason) once, when it is over. Until
  // Alibaba confirms the setup nothing but the setup goes up.
  const upstream = (cfg, { on, ready, end }) => {
    let ws;
    let over = false;
    const finish = (code, reason) => { if (!over) { over = true; end(code, reason); } };
    try {
      ws = new WebSocket(urlOf(cfg.settings, cfg.model), { headers: { Authorization: `Bearer ${key()}` } });
    } catch (e) {
      finish(1008, `Alibaba refused: ${e.message}`);
      return { send() {}, close() {} };
    }
    let up = false;
    ws.onopen = () => { up = true; };
    let setUp = false;
    ws.onmessage = (ev) => {
      let m;
      try { m = JSON.parse(typeof ev.data === 'string' ? ev.data : new TextDecoder().decode(ev.data)); } catch { return; }
      if (m.type === 'session.created') ws.send(JSON.stringify(sessionUpdate(cfg)));
      else if (m.type === 'session.updated') { setUp = true; ready(); }
      else if (m.type === 'error') {
        // An `error` answers an invalid client event; it is not the end of the
        // session. It ends it only before the setup took, or when it says the
        // account cannot pay or the key is refused; otherwise the page gets it.
        const why = (m.error && [m.error.code, m.error.message].filter(Boolean).join(' ')) || 'error';
        if (!setUp || CREDIT.test(why) || AUTH.test(why)) {
          finish(CREDIT.test(why) ? 1011 : 1008, `Alibaba refused: ${why}`);
          return;
        }
      }
      on(m);
    };
    ws.onclose = (ev) => finish(up ? ev.code : 1008, up ? ev.reason : 'Alibaba refused: the connection did not open');
    // a handshake Alibaba refused (a wrong key, workspace or region) can end in
    // an error alone, with no close after it
    ws.onerror = () => finish(up ? 1011 : 1008, up ? 'the connection to Alibaba failed' : 'Alibaba refused: the connection did not open');
    return {
      send: (m) => { if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify(m)); },
      close: () => { over = true; try { ws.close(1000); } catch { /* already closed */ } },
    };
  };

  // what the browser may send up, and in what form; anything else is dropped
  const allowed = (m) => {
    if (!m || typeof m !== 'object') return null;
    if (m.type === 'input_audio_buffer.append') return typeof m.audio === 'string' && m.audio.length <= MAX_AUDIO_B64 ? { type: m.type, audio: m.audio } : null;
    if (m.type === 'response.create') return { type: 'response.create' };
    if (m.type === 'conversation.item.create' && m.item && typeof m.item === 'object') {
      const i = m.item;
      if (i.type === 'message' && i.role === 'user' && Array.isArray(i.content) && i.content.length === 1 && i.content[0] && i.content[0].type === 'input_text' && typeof i.content[0].text === 'string') {
        return { type: m.type, item: { type: 'message', role: 'user', content: [{ type: 'input_text', text: i.content[0].text.slice(0, MAX_TEXT) }] } };
      }
      if (i.type === 'function_call_output' && typeof i.call_id === 'string' && typeof i.output === 'string') {
        return { type: m.type, item: { type: 'function_call_output', call_id: i.call_id.slice(0, 200), output: i.output.slice(0, 100000) } };
      }
    }
    return null;
  };

  const tickets = new Map();
  const purge = () => { for (const [t, e] of tickets) if (now() > Date.parse(e.expiresAt)) tickets.delete(t); };

  return {
    name: 'qwen',
    label: 'Qwen realtime',
    configured: (settings) => {
      const s = settingsOf(settings);
      return key().length > 0 && s.workspace !== '' && s.rate > 0;
    },
    missingLine: (settings) => {
      const s = settingsOf(settings);
      if (!key().length) return 'Talk needs an Alibaba Model Studio key on this box for Qwen realtime: put DASHSCOPE_API_KEY=... in a workspace\'s env.local, then run cel dash --restart.';
      if (!s.workspace) return 'Qwen realtime needs your Alibaba workspace id: set talk.qwen.workspace_id in the box config (and talk.qwen.region if it is cn-beijing).';
      return `Qwen realtime needs a rate to count its minutes at: ${QWEN_RATE_NOTE}. Set talk.qwen.usd_per_minute (USD) in the box config.`;
    },
    usdPerMinute: null,
    rateSource: QWEN_RATE_NOTE,
    defaultModel: QWEN_DEFAULT_MODEL,
    defaultVoice: QWEN_DEFAULT_VOICE,
    startMs: START_MS,
    explainClose,
    // the browser's half: the relay to open and the ticket for it; never the key
    async grant(cfg, minutes) {
      purge();
      const ticket = randomBytes(18).toString('hex');
      const expiresAt = new Date(now() + minutes * 60000).toISOString();
      tickets.set(ticket, { cfg, expiresAt, startBy: now() + START_MS, used: false });
      return { connect: { url: '/api/talk/relay', token: ticket, model: cfg.model, calls: 'blocking' }, expiresAt };
    },
    // THE RELAY: the browser's upgrade request for /api/talk/relay?ticket=...
    // (server.mjs checks the dashboard's host and origin first). True once the
    // request was taken, whether the socket was opened or refused.
    relay(req, socket, head) {
      const t = new URL(req.url || '/', 'http://x').searchParams.get('ticket') || '';
      const e = TICKET.test(t) ? tickets.get(t) : null;
      if (!e || e.used || now() > e.startBy) {
        socket.write('HTTP/1.1 403 Forbidden\r\n\r\n');
        socket.destroy();
        return true;
      }
      e.used = true;
      const conn = accept(req, socket, head, { maxBytes: MAX_AUDIO_B64 + 1000 });
      if (!conn) return true;
      let live = false;
      let timer;
      let up;
      const stop = (code, reason) => {
        clearTimeout(timer);
        tickets.delete(t);
        if (up) up.close();
        conn.close(SENDABLE(code) ? code : 1011, reason);
      };
      up = upstream(e.cfg, {
        ready: () => { live = true; },
        on: (m) => conn.send(JSON.stringify(m)),
        end: (code, reason) => stop(code, reason),
      });
      conn.onmessage = (s) => {
        if (!live) return;
        let m;
        try { m = JSON.parse(s); } catch { return; }
        const ok = allowed(m);
        if (ok) up.send(ok);
      };
      conn.onclose = () => { clearTimeout(timer); tickets.delete(t); if (up) up.close(); };
      timer = setTimeout(() => stop(1000, ''), Math.max(0, Date.parse(e.expiresAt) - now()));
      timer.unref();
      return true;
    },
    // A REAL session, the only proof the key, workspace and region can talk:
    // open the upstream connection, set the session up, send one line of text
    // and wait for the first reply.
    async check(cfg, timeoutMs = 25000) {
      const t0 = Date.now();
      const out = { ok: false, setupComplete: false, setupMs: null, firstReplyMs: null, reply: '', closeCode: null, closeReason: '' };
      return new Promise((resolve) => {
        let up;
        let done = false;
        const finish = (extra = {}) => {
          if (done) return;
          done = true;
          clearTimeout(timer);
          if (up) up.close();
          const r = { ...out, ...extra };
          r.line = r.ok ? null : explainClose(r.closeCode ?? 1011, r.closeReason) || 'The voice model did not answer the check. Try again.';
          resolve(r);
        };
        const timer = setTimeout(() => finish({ closeReason: out.closeReason || `no reply within ${Math.round(timeoutMs / 1000)} s` }), timeoutMs);
        up = upstream({ ...cfg, tools: [] }, {
          ready: () => {
            out.setupComplete = true;
            out.setupMs = Date.now() - t0;
            up.send({ type: 'conversation.item.create', item: { type: 'message', role: 'user', content: [{ type: 'input_text', text: 'This is a connection check. Say hello in three words.' }] } });
            up.send({ type: 'response.create' });
          },
          on: (m) => {
            if (m.type === 'response.audio_transcript.delta' && m.delta) out.reply += m.delta;
            if ((m.type === 'response.audio.delta' || m.type === 'response.audio_transcript.delta') && out.firstReplyMs === null) out.firstReplyMs = Date.now() - t0;
            if (m.type === 'response.done' && out.firstReplyMs !== null) finish({ ok: true });
          },
          end: (code, reason) => finish({ closeCode: code, closeReason: reason, ok: out.firstReplyMs !== null }),
        });
      });
    },
  };
};
