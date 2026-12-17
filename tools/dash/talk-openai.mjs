// TALK'S CHATGPT REALTIME PROVIDER (tools/dash/talk.mjs holds the adapter
// contract). The OpenAI key is read from the server's environment
// (OPENAI_API_KEY, which `cel dash` loads from a workspace's env.local) and
// is only ever sent to OpenAI, in a header. What the browser gets is a
// short-lived client secret (platform.openai.com/docs/api-reference/realtime-sessions,
// "Create client secret") whose session setup - model, voice, transcription,
// system prompt, tools - was fixed when it was minted. It is good to OPEN a
// session for START_MS and is not the key: it cannot be used for anything else.
//
// WHAT THE BROWSER CAN STILL CHANGE. Unlike Gemini's constrained token, an
// OpenAI session accepts a session.update from its own client. That changes
// only what the voice says: every tool call is still answered by the server,
// for the product and the person the talk was granted for (talk.mjs), so no
// setup the browser sends gives the voice a tool or a product it was not
// granted.
//
// A DROPPED SESSION CANNOT BE PICKED UP: OpenAI has no resumption handle, so
// this adapter has no resume() and a talk whose connection drops ends (with
// what it has said handed over, as for any other end).
const OPENAI = 'https://api.openai.com';

// The rate a minute of talk is counted at. Read 2026-12-17 from
// https://platform.openai.com/docs/pricing: gpt-realtime-2.1 audio is USD 32
// per 1M tokens in and USD 64 per 1M out; and from
// https://platform.openai.com/docs/guides/realtime-costs: user audio is 1
// token per 100 ms (600 a minute) and the voice's is 1 token per 50 ms (1,200
// a minute). That is USD 0.0192 in + USD 0.0768 out = USD 0.096 a minute,
// counted here as USD 0.10 and, as for Gemini, as both in and out. Text, tool
// results and the conversation re-read each turn are billed on top and are not
// in it, so a long talk can cost a little more: override it with
// talk.usd_per_minute in the box config when the bill says so.
export const OPENAI_USD_PER_MINUTE = 0.1;
export const OPENAI_RATE_SOURCE = 'https://platform.openai.com/docs/pricing (gpt-realtime-2.1 audio, USD 32 in + USD 64 out per 1M tokens) with https://platform.openai.com/docs/guides/realtime-costs (600 tokens in and 1,200 out per minute of audio) = USD 0.096/min, counted as USD 0.10; read 2026-12-17';

export const OPENAI_DEFAULT_MODEL = 'gpt-realtime-2.1';
export const OPENAI_DEFAULT_VOICE = 'marin';

// a minted secret can open its session for this long after it is minted
const START_MS = 60000;
// insufficient_quota is a spent balance; rate_limit_exceeded is only a wait
const RATE = /rate[_ -]?limit/i;
const CREDIT = /quota|credit|billing|insufficient/i;
const KEY = /api[_ ]?key|incorrect|unauthori[sz]ed|forbidden|permission|invalid.*(key|token|secret)/i;
const SUBPROTOCOL = 'openai-insecure-api-key.';

export const createOpenAI = ({ key = () => process.env.OPENAI_API_KEY || '', base = () => process.env.CEL_TALK_OPENAI_BASE || OPENAI } = {}) => {
  const wsBase = () => base().replace(/^http/, 'ws');
  const explainClose = (code, reason) => {
    const why = String(reason || '');
    if (RATE.test(why)) return 'OpenAI is rate-limiting this key; wait a minute and try again.';
    if (CREDIT.test(why)) return 'The OpenAI key has no credit left, so Talk cannot run: add credit at platform.openai.com/settings/organization/billing, then try again.';
    if (KEY.test(why) || code === 1008) return `OpenAI refused the key on this box (${why.slice(0, 160) || `close ${code}`}): check OPENAI_API_KEY in the workspace's env.local, then run cel dash --restart.`;
    if (code === 1000 || code === 1005) return null;
    return `The voice session closed early (${code}${why ? `: ${why.slice(0, 160)}` : ''}). Try again; if it keeps happening, run the connection check.`;
  };
  // Talk's tools are JSON Schema, which is what a Realtime function takes
  const sessionOf = ({ model, voice, system, tools }) => ({
    type: 'realtime',
    model,
    instructions: system,
    output_modalities: ['audio'],
    audio: {
      input: {
        format: { type: 'audio/pcm', rate: 24000 },
        transcription: { model: 'gpt-4o-mini-transcribe' },
        turn_detection: { type: 'server_vad' },
      },
      output: { format: { type: 'audio/pcm', rate: 24000 }, voice },
    },
    ...(tools.length ? { tools: tools.map((t) => ({ type: 'function', name: t.name, description: t.description, parameters: t.parameters })), tool_choice: 'auto' } : {}),
  });
  const mint = async (session) => {
    let res;
    try {
      res = await fetch(`${base()}/v1/realtime/client_secrets`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', authorization: `Bearer ${key()}` },
        body: JSON.stringify({ expires_after: { anchor: 'created_at', seconds: START_MS / 1000 }, session }),
        signal: AbortSignal.timeout(15000),
      });
    } catch (e) {
      throw Object.assign(new Error(`Couldn't reach OpenAI to start the talk (${e.name === 'TimeoutError' ? 'no answer in 15 s' : 'network error'}). Try again.`), { code: 502 });
    }
    const text = await res.text();
    if (!res.ok) {
      let why = '';
      try { const e = JSON.parse(text).error; why = `${e.code || ''} ${e.message || ''}`.trim(); } catch { why = text.slice(0, 160); }
      throw Object.assign(new Error(explainClose(res.status === 401 || res.status === 403 ? 1008 : 1011, why || `HTTP ${res.status}`)), { code: 502 });
    }
    let secret = '';
    try { secret = JSON.parse(text).value || ''; } catch { /* refused below */ }
    if (!secret) throw Object.assign(new Error('OpenAI answered the talk request without a session secret. Try again.'), { code: 502 });
    return secret;
  };
  const connectOf = (token, model) => ({ url: `${wsBase()}/v1/realtime?model=${encodeURIComponent(model)}`, token, model, calls: 'blocking' });
  return {
    name: 'openai',
    label: 'ChatGPT Realtime',
    configured: () => key().length > 0,
    missingLine: 'Talk needs an OpenAI key on this box for ChatGPT Realtime: put OPENAI_API_KEY=... in a workspace\'s env.local, then run cel dash --restart.',
    usdPerMinute: OPENAI_USD_PER_MINUTE,
    rateSource: OPENAI_RATE_SOURCE,
    defaultModel: OPENAI_DEFAULT_MODEL,
    defaultVoice: OPENAI_DEFAULT_VOICE,
    startMs: START_MS,
    explainClose,
    // the browser's half: where to connect and with what; never the key
    async grant(cfg, minutes) {
      const secret = await mint(sessionOf(cfg));
      return { connect: connectOf(secret, cfg.model), expiresAt: new Date(Date.now() + minutes * 60000).toISOString() };
    },
    // A REAL session, the only proof the key can talk: mint, open the session
    // the way the browser does, send one line of text, wait for the reply.
    async check(cfg, timeoutMs = 25000) {
      const t0 = Date.now();
      const out = { ok: false, setupComplete: false, setupMs: null, firstReplyMs: null, reply: '', closeCode: null, closeReason: '' };
      let secret;
      try { secret = await mint(sessionOf(cfg)); } catch (e) { return { ...out, line: e.message }; }
      return new Promise((resolve) => {
        let ws;
        let done = false;
        const finish = (extra = {}) => {
          if (done) return;
          done = true;
          clearTimeout(timer);
          try { ws.close(1000); } catch { /* already closed */ }
          const r = { ...out, ...extra };
          r.line = r.ok ? null : explainClose(r.closeCode ?? 1011, r.closeReason) || 'The voice model did not answer the check. Try again.';
          resolve(r);
        };
        const timer = setTimeout(() => finish({ closeReason: out.closeReason || `no reply within ${Math.round(timeoutMs / 1000)} s` }), timeoutMs);
        try {
          ws = new WebSocket(connectOf(secret, cfg.model).url, ['realtime', `${SUBPROTOCOL}${secret}`]);
        } catch (e) { finish({ closeReason: e.message }); return; }
        ws.onmessage = (ev) => {
          let m;
          try { m = JSON.parse(typeof ev.data === 'string' ? ev.data : new TextDecoder().decode(ev.data)); } catch { return; }
          if (m.type === 'session.created' && !out.setupComplete) {
            out.setupComplete = true;
            out.setupMs = Date.now() - t0;
            ws.send(JSON.stringify({ type: 'conversation.item.create', item: { type: 'message', role: 'user', content: [{ type: 'input_text', text: 'This is a connection check. Say hello in three words.' }] } }));
            ws.send(JSON.stringify({ type: 'response.create' }));
          }
          if (m.type === 'error') finish({ closeReason: (m.error && (m.error.code || m.error.message)) || 'error' });
          if (m.type === 'response.output_audio_transcript.delta' && m.delta) out.reply += m.delta;
          if ((m.type === 'response.output_audio.delta' || m.type === 'response.output_audio_transcript.delta') && out.firstReplyMs === null) out.firstReplyMs = Date.now() - t0;
          if (m.type === 'response.done' && out.firstReplyMs !== null) finish({ ok: true });
        };
        ws.onclose = (ev) => {
          out.closeCode = ev.code;
          out.closeReason = ev.reason || '';
          finish({ ok: out.firstReplyMs !== null });
        };
        ws.onerror = () => { /* onclose follows with the code */ };
      });
    },
  };
};
