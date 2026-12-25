// One open dashboard page, as the app drives it on Home: each feed polled at the pace the app
// polls it (tools/dash/app/src: shell 30 s, news 4 s, the rest 8 s). News itself
// composes backlog and runs. Home reads accounts, not shared agents. Usage:
//   node dash-page.mjs <port> <seconds> [--finished]
// --finished: the Backlog screen is open on its finished filters too, so it also polls its first answer and the done and
// archived parts at the pace the screen polls them (8 s). Without it, only the Home feeds.
// Prints one line: the requests it made and how many did not answer 200.
const [port, secs] = [process.argv[2], Number(process.argv[3] || 60)];
const feeds = [
  ['shell?ws=all', 30], ['home?ws=all', 8], ['decisions?ws=all', 8], ['news?ws=all', 4], ['runs?ws=all', 8], ['accounts', 8],
];
const finished = process.argv.includes('--finished');
const polled = finished
  ? [...feeds, ['backlog?ws=all', 8], ['backlog/list?ws=all&part=done', 8], ['backlog/list?ws=all&part=archived', 8]]
  : feeds;
// Open the same live stream as the app, including the follow-up GETs it prompts.
const stream = new AbortController();
const params = new URLSearchParams();
for (const [path] of feeds) if (path !== 'accounts') params.append('w', `/api/v2/${path}`);
async function listen() {
  const r = await fetch(`http://127.0.0.1:${port}/api/v2/live?${params}`, { signal: stream.signal });
  if (!r.ok) throw new Error(`live: ${r.status}`);
  let pending = '';
  for await (const chunk of r.body.pipeThrough(new TextDecoderStream())) {
    const events = (pending + chunk).split('\n\n');
    pending = events.pop();
    for (const event of events) if (event.startsWith('event: changed\n')) void ask(JSON.parse(event.split('data: ')[1]).url.slice(8));
  }
  if (!stream.signal.aborted) bad++;
}
const listening = listen().catch(() => { if (!stream.signal.aborted) bad++; });
let asked = 0, bad = 0;
const ask = async (path) => {
  asked++;
  try {
    const r = await fetch(`http://127.0.0.1:${port}/api/v2/${path}`, { headers: { accept: 'application/json' }, signal: AbortSignal.timeout(20000) });
    if (r.status !== 200) bad++;
    await r.arrayBuffer();
  } catch { bad++; }
};
const end = Date.now() + secs * 1000;
const timers = polled.map(([path, every]) => { void ask(path); return setInterval(() => void ask(path), every * 1000); });
await new Promise((r) => setTimeout(r, Math.max(0, end - Date.now())));
stream.abort();
await listening;
timers.forEach(clearInterval);
console.log(`${asked} ${bad}`);
