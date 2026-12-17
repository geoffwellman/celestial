// One open dashboard page, as the app drives it on Home: each feed polled at the pace the app
// polls it (tools/dash/app/src: shell 30 s, news 4 s, the rest 8 s). Usage:
//   node dash-page.mjs <port> <seconds> [--no-page]
// Prints one line: the requests it made and how many did not answer 200.
const [port, secs] = [process.argv[2], Number(process.argv[3] || 60)];
const feeds = [
  ['shell?ws=all', 30], ['home?ws=all', 8], ['decisions?ws=all', 8], ['news?ws=all', 4], ['runs?ws=all', 8], ['shared', 8], ['backlog?ws=all', 8],
];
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
const timers = feeds.map(([path, every]) => { void ask(path); return setInterval(() => void ask(path), every * 1000); });
await new Promise((r) => setTimeout(r, Math.max(0, end - Date.now())));
timers.forEach(clearInterval);
console.log(`${asked} ${bad}`);
