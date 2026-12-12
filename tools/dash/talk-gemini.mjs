// TALK'S GEMINI LIVE PROVIDER (tools/dash/talk.mjs holds the adapter
// contract). The Google key is read from the server's environment
// (GEMINI_API_KEY, which `cel dash` loads from a workspace's env.local) and
// is only ever sent to Google, in a header. What the browser gets is a
// single-use token whose whole session setup - model, voice, transcription,
// system prompt, tools - was fixed when it was minted: with no field mask the
// Live API takes the setup from the token and ignores the one the browser
// sends (ai.google.dev/api/live, "Ephemeral authentication tokens").
//
// A DROPPED SESSION IS PICKED UP WITH A SECOND TOKEN. The setup asks for
// session resumption, so Google sends the browser a handle to resume from
// (sessionResumptionUpdate, ai.google.dev/gemini-api/docs/live-session). The
// browser cannot name that handle itself - its setup is ignored - so a
// resume is a fresh token with the same setup and the handle in it, expiring
// when the first one does.
const GOOGLE = 'https://generativelanguage.googleapis.com';
const WS_PATH = '/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained';

// Gemini 4 Live, read 2026-12-07 from https://ai.google.dev/gemini-api/docs/pricing:
// audio in USD 0.005/min, audio out USD 0.018/min. A minute of talk is
// counted as both.
export const GEMINI_USD_PER_MINUTE = 0.023;
export const GEMINI_RATE_SOURCE = 'https://ai.google.dev/gemini-api/docs/pricing (Gemini 4 Live, audio in USD 0.005/min + audio out USD 0.018/min, read 2026-12-07)';

// a minted token can open its session for this long after it is minted
const START_MS = 60000;

// Google runs a function call without pausing the model on these models (the
// Live API's default there, ai.google.dev/gemini-api/docs/live-tools): the
// model keeps its turn open while a read runs. "blocking" is every other
// model: it waits for each reply before it goes on, so its replies cannot wait
// for the turn to end (voice.ts turnReplies).
const ASYNC_CALLS = /^gemini-(4|3\.8)-live(?!-translate)/;
const CREDIT = /credit|prepay|billing|quota|exhausted|insufficient/i;
const KEY = /api[_ ]?key|permission|unauthori[sz]ed|forbidden|invalid.*(key|token)/i;

// Talk's tools are JSON Schema; a Gemini function declaration spells each
// type as its OpenAPI enum (OBJECT, STRING, ARRAY).
const schemaOf = (s) => {
  if (Array.isArray(s)) return s.map(schemaOf);
  if (!s || typeof s !== 'object') return s;
  const out = {};
  for (const [k, v] of Object.entries(s)) {
    if (k === 'type' && typeof v === 'string') out.type = v.toUpperCase();
    else if (k === 'properties') out.properties = Object.fromEntries(Object.entries(v).map(([n, p]) => [n, schemaOf(p)]));
    else out[k] = typeof v === 'object' ? schemaOf(v) : v;
  }
  return out;
};

export const createGemini = ({ key = () => process.env.GEMINI_API_KEY || '', base = () => process.env.CEL_TALK_GEMINI_BASE || GOOGLE } = {}) => {
  const wsBase = () => base().replace(/^http/, 'ws');
  // what the owner reads when a session or a check closes on something he
  // has to fix; null for an ordinary end
  const explainClose = (code, reason) => {
    const why = String(reason || '');
    if (CREDIT.test(why)) return 'The Google key has no credit left, so Talk cannot run: add credit in Google AI Studio (https://ai.studio/projects), then try again.';
    if (KEY.test(why) || code === 1008) return `Google refused the key on this box (${why.slice(0, 160) || `close ${code}`}): check GEMINI_API_KEY in the workspace's env.local, then run cel dash --restart.`;
    if (code === 1000 || code === 1005) return null;
    return `The voice session closed early (${code}${why ? `: ${why.slice(0, 160)}` : ''}). Try again; if it keeps happening, run the connection check.`;
  };
  const setupOf = ({ model, voice, system, tools }, handle) => ({
    model: `models/${model}`,
    generationConfig: {
      responseModalities: ['AUDIO'],
      speechConfig: { voiceConfig: { prebuiltVoiceConfig: { voiceName: voice } } },
    },
    systemInstruction: { parts: [{ text: system }] },
    ...(tools.length ? { tools: [{ functionDeclarations: tools.map((t) => ({ ...t, parameters: schemaOf(t.parameters) })) }] } : {}),
    inputAudioTranscription: {},
    outputAudioTranscription: {},
    sessionResumption: handle ? { handle } : {},
  });
  // one single-use token: good to open its session for START_MS, never past
  // the session's own end
  const mint = async (setup, expiresAt) => {
    const startBy = new Date(Math.min(Date.now() + START_MS, Date.parse(expiresAt))).toISOString();
    let res;
    try {
      res = await fetch(`${base()}/v1beta/auth_tokens`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'x-goog-api-key': key() },
        body: JSON.stringify({ uses: 1, expireTime: expiresAt, newSessionExpireTime: startBy, bidiGenerateContentSetup: setup }),
        signal: AbortSignal.timeout(15000),
      });
    } catch (e) {
      throw Object.assign(new Error(`Couldn't reach Google to start the talk (${e.name === 'TimeoutError' ? 'no answer in 15 s' : 'network error'}). Try again.`), { code: 502 });
    }
    const text = await res.text();
    if (!res.ok) {
      let why = '';
      try { why = JSON.parse(text).error.message || ''; } catch { why = text.slice(0, 160); }
      throw Object.assign(new Error(explainClose(res.status === 401 || res.status === 403 ? 1008 : 1011, why || `HTTP ${res.status}`)), { code: 502 });
    }
    let token = '';
    try { token = JSON.parse(text).name || ''; } catch { /* refused below */ }
    if (!token) throw Object.assign(new Error('Google answered the talk request without a token. Try again.'), { code: 502 });
    return token;
  };
  const connectOf = (token, model) => ({ url: `${wsBase()}${WS_PATH}`, token, model, calls: ASYNC_CALLS.test(model) ? 'async' : 'blocking' });
  const inMinutes = (n) => new Date(Date.now() + n * 60000).toISOString();
  return {
    name: 'gemini',
    label: 'Gemini Live',
    configured: () => key().length > 0,
    missingLine: 'Talk needs a Google Gemini key on this box: put GEMINI_API_KEY=... in a workspace\'s env.local, then run cel dash --restart.',
    usdPerMinute: GEMINI_USD_PER_MINUTE,
    rateSource: GEMINI_RATE_SOURCE,
    startMs: START_MS,
    explainClose,
    // the browser's half: where to connect and with what; never the key
    async grant(cfg, minutes) {
      const expiresAt = inMinutes(minutes);
      return { connect: connectOf(await mint(setupOf(cfg), expiresAt), cfg.model), expiresAt };
    },
    // the same session picked up after a drop: the same setup, the handle
    // Google gave the browser, and the end the session already had
    async resume(cfg, { handle, expiresAt }) {
      return { connect: connectOf(await mint(setupOf(cfg, handle), expiresAt), cfg.model) };
    },
    // A REAL session, the only proof the key can talk: a model list and a
    // token mint both succeed on a key whose credit is spent. Mint, open the
    // session, send one line of text, and wait for the first reply.
    async check(cfg, timeoutMs = 25000) {
      const t0 = Date.now();
      const out = { ok: false, setupComplete: false, setupMs: null, firstReplyMs: null, reply: '', closeCode: null, closeReason: '' };
      let token;
      try { token = await mint(setupOf(cfg), inMinutes(2)); } catch (e) { return { ...out, line: e.message }; }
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
          ws = new WebSocket(`${wsBase()}${WS_PATH}?access_token=${encodeURIComponent(token)}`);
        } catch (e) { finish({ closeReason: e.message }); return; }
        ws.binaryType = 'arraybuffer';
        ws.onopen = () => ws.send(JSON.stringify({ setup: { model: `models/${cfg.model}` } }));
        ws.onmessage = (ev) => {
          let m;
          try { m = JSON.parse(typeof ev.data === 'string' ? ev.data : new TextDecoder().decode(ev.data)); } catch { return; }
          if (m.setupComplete) {
            out.setupComplete = true;
            out.setupMs = Date.now() - t0;
            ws.send(JSON.stringify({ clientContent: { turns: [{ role: 'user', parts: [{ text: 'This is a connection check. Say hello in three words.' }] }], turnComplete: true } }));
          }
          const sc = m.serverContent;
          if (sc) {
            if (sc.outputTranscription && sc.outputTranscription.text) out.reply += sc.outputTranscription.text;
            const audio = (sc.modelTurn && sc.modelTurn.parts || []).some((p) => p.inlineData && p.inlineData.data);
            if ((audio || out.reply) && out.firstReplyMs === null) out.firstReplyMs = Date.now() - t0;
            if (sc.turnComplete && out.firstReplyMs !== null) finish({ ok: true });
          }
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
