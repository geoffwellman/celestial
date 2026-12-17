// WHILE A TALK IS LIVE the feeds the voice opens (backlog, decisions, runs) are kept for a
// shorter time, so a change made during the talk shows on the open screen within a few
// seconds. A talk is live while its page is heard from: each tool call and each alive beat
// (every 30 s) marks it, and it stays live for a beat and a half after the last.
const LIVE_FOR_MS = 45000;
const LIVE_TTL_MS = 2000;
let last = 0;

export const markTalkLive = () => { last = Date.now(); };
export const talkIsLive = () => Date.now() - last < LIVE_FOR_MS;
export const liveTtl = (base) => (talkIsLive() ? Math.min(base, LIVE_TTL_MS) : base);
