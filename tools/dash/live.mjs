// One SSE connection per page. Only emit invalidations, never fetch an arbitrary URL
// on a subscriber's behalf. Share the source probes (including the roster) across tabs.
export function createLive({ snapshot, interval = 1000 }) {
  let warned = false;
  function probe() {
    try {
      const keys = snapshot();
      warned = false;
      return keys;
    } catch (error) {
      if (!warned) console.warn('Dashboard live snapshot failed; retrying:', error?.message ?? String(error));
      warned = true;
      return null;
    }
  }
  const clients = new Map();
  let timer;
  const send = (res, event, data) => res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
  function tick() {
    if (!clients.size) return;
    const keys = probe();
    if (!keys) return;
    for (const [res, page] of clients) {
      for (const [url, entry] of page) {
        const next = keys[entry.name];
        if (next !== entry.key) {
          entry.key = next;
          send(res, 'changed', { url });
          // A write just after a read can be inside b167's 3s re-read floor.
          // Coalesce bursts, but always check again once the floor has passed.
          if (!entry.retry && ['home', 'runs', 'decisions', 'pipelines', 'checkpoint', 'backlog'].includes(entry.name)) entry.retry = Date.now() + 3000;
        } else if (entry.retry && Date.now() >= entry.retry) {
          entry.retry = 0;
          send(res, 'changed', { url });
        }
      }
    }
  }
  function attach(req, res, url) {
    const keys = probe();
    if (!keys) { res.writeHead(503).end('Live updates unavailable'); return; }
    const page = new Map();
    for (const path of url.searchParams.getAll('w').slice(0, 24)) {
      const name = /^\/api\/v2\/([a-z-]+)(?:\?.*)?$/.exec(path)?.[1];
      if (path.length <= 400 && Object.hasOwn(keys, name)) page.set(path, { name, key: keys[name] });
    }
    res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-store', 'x-accel-buffering': 'no' });
    res.write('retry: 2000\n\n');
    clients.set(res, page);
    send(res, 'hello', { watching: page.size });
    timer ??= setInterval(tick, interval).unref();
    const beat = setInterval(() => res.write(': beat\n\n'), 15000).unref();
    res.once('close', () => {
      clearInterval(beat);
      clients.delete(res);
      if (!clients.size) { clearInterval(timer); timer = null; }
    });
  }
  // `tick` is also asked for between two of the timer's own: when something the page waits for is known to be there
  return { attach, tick };
}
