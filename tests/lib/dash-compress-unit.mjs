// The rules of tools/dash/compress.mjs, on fake requests and responses. Prints "ok" and exits 0 when they all hold.
import { gunzipSync, brotliDecompressSync } from 'node:zlib';
import { compressing, feedRoute, keepBody, stats } from '../../tools/dash/compress.mjs';

const fail = (what) => { console.error(`FAIL: ${what}`); process.exit(1); };
const check = (cond, what) => { if (!cond) fail(what); };

// a response that records what the server writes to it (writeHead, end)
const sink = () => {
  const r = {
    status: null, headers: null, body: null, written: '',
    writeHead(s, h) { this.status = s; this.headers = h; return this; },
    write(c) { this.written += String(c); return true; },
    end(b) { this.body = b; return this; },
  };
  return r;
};
const waitFor = async (pred) => { for (let i = 0; i < 400 && !pred(); i++) await new Promise((r) => setTimeout(r, 5)); };

// one response, as the server sends it
const send = async ({ accept, type, body, method = 'GET' }) => {
  const req = { method, headers: accept ? { 'accept-encoding': accept } : {} };
  const res = compressing(req, sink());
  res.writeHead(200, { 'content-type': type });
  res.end(body);
  await waitFor(() => res.body !== null);
  return res;
};

const json = JSON.stringify({ rows: Array.from({ length: 200 }, (_, i) => ({ i, text: `row ${i} with some words in it` })) });

{
  const r = await send({ accept: 'gzip', type: 'application/json; charset=utf-8', body: json });
  check(r.headers['content-encoding'] === 'gzip', 'gzip is used when only gzip is accepted');
  check(gunzipSync(r.body).toString() === json, 'gzip body unpacks to the plain answer');
  check(r.headers['content-length'] === r.body.length, 'content-length is the compressed length');
  check(/accept-encoding/.test(r.headers.vary), 'a compressed response varies by accept-encoding');
}
{
  const r = await send({ accept: 'br, gzip', type: 'application/json; charset=utf-8', body: json });
  check(r.headers['content-encoding'] === 'br', 'br is preferred when accepted');
  check(brotliDecompressSync(r.body).toString() === json, 'br body unpacks to the plain answer');
}
{
  const r = await send({ accept: 'br;q=0, gzip;q=0.5', type: 'application/json', body: json });
  check(r.headers['content-encoding'] === 'gzip', 'an encoding refused with q=0 is not used');
  const none = await send({ accept: 'gzip;q=0.0, br; q=0', type: 'application/json', body: json });
  check(none.headers['content-encoding'] === undefined, 'every encoding refused: the plain answer');
}
{
  const fresh = json.replace('row 1 ', 'row 1x ');
  const before = stats().compressions;
  await send({ accept: 'br', type: 'application/json', body: fresh });
  await send({ accept: 'br', type: 'application/json', body: fresh });
  await send({ accept: 'br', type: 'application/json', body: fresh });
  check(stats().compressions === before + 1, `an unchanged body is compressed once, not per request (got ${stats().compressions - before})`);
  const other = json.replace('row 7 ', 'row 8 ');
  await send({ accept: 'br', type: 'application/json', body: other });
  check(stats().compressions === before + 2, 'a changed body is compressed again');
}
{
  const png = Buffer.alloc(4000, 7);
  const r = await send({ accept: 'br, gzip', type: 'image/png', body: png });
  check(r.headers['content-encoding'] === undefined, 'a picture is never compressed');
  check(Buffer.compare(r.body, png) === 0, 'a picture is sent unchanged');
  const vid = await send({ accept: 'br', type: 'video/mp4', body: Buffer.alloc(4000, 1) });
  check(vid.headers['content-encoding'] === undefined, 'a video is never compressed');
}
{
  const r = await send({ accept: 'br, gzip', type: 'text/event-stream', body: `data: ${json}\n\n` });
  check(r.headers['content-encoding'] === undefined, 'an event stream is never compressed');
}
{
  const r = await send({ accept: 'br, gzip', type: 'application/json', body: '{"small":true}' });
  check(r.headers['content-encoding'] === undefined, 'a body under 1 KB is not compressed');
}
{
  const r = await send({ accept: undefined, type: 'application/json', body: json });
  check(r.headers['content-encoding'] === undefined, 'nothing is compressed when the client accepts neither');
  check(r.body === json, 'the plain body is sent unchanged');
}
// a kept body is compressed once for the object it is kept by, however many asks it answers, and not hashed on the way
{
  const kept = { n: 1 };
  const body = JSON.stringify({ rows: Array.from({ length: 300 }, (_, i) => ({ i, text: `kept row ${i} with words` })) });
  const before = stats().compressions;
  for (let i = 0; i < 4; i++) {
    const req = { method: 'GET', headers: { 'accept-encoding': 'br' } };
    const res = compressing(req, keepBody(sink(), kept));
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(body);
    await waitFor(() => res.body !== null);
  }
  check(stats().compressions === before + 1, `a kept body is compressed once per kept object (got ${stats().compressions - before})`);
  const other = { n: 2 };
  const res = compressing({ method: 'GET', headers: { 'accept-encoding': 'br' } }, keepBody(sink(), other));
  res.writeHead(200, { 'content-type': 'application/json' });
  res.end(body);
  await waitFor(() => res.body !== null);
  check(stats().compressions === before + 2, 'another kept object is compressed on its own');
}
// the routes a copy is made for are the router's own reading of the path: a dotted or a percent-encoded picture or stream
// route is not a feed, whatever the raw URL looks like
{
  check(feedRoute('/api/v2/decisions?ws=alpha') === true, 'a feed is compressed');
  check(feedRoute('/api/v2/x/../decisions?ws=alpha') === true, 'a dotted path to a feed is compressed (the router reads it as the feed)');
  check(feedRoute('/api/v2/x/../pr-media?src=a') === false, 'a dotted path to a picture is not compressed');
  check(feedRoute('/api/v2/pr-media?src=a') === false, 'a picture is not compressed');
  check(feedRoute('/api/v2/%70r-media?src=a') === false, 'a percent-encoded picture is not compressed');
  check(feedRoute('/api/v2/x/../live?ws=alpha') === false, 'a dotted path to the live stream is not compressed');
  check(feedRoute('/api/v2/live?ws=alpha') === false, 'the live stream is not compressed');
  check(feedRoute('//') === false, 'a url the parser refuses is not a feed, and does not throw');
  check(feedRoute('/api/talk/status') === false, 'talk is not compressed here');
}
// a write() before end(): the held headers go first, plain, and the chunk follows; end() then only ends the response
{
  const r = sink();
  const res = compressing({ method: 'GET', headers: { 'accept-encoding': 'br' } }, r);
  res.writeHead(200, { 'content-type': 'application/json' });
  res.write('part one');
  check(r.status === 200, 'write() sends the held status first');
  check(r.headers['content-encoding'] === undefined, 'write() sends the held headers plain');
  check(r.written === 'part one', 'write() passes its chunk on');
  res.end(' part two');
  check(r.written === 'part one part two' || r.body === ' part two', 'end() after write() ends the response');
  check(r.body === ' part two', 'end() after write() sends its own body');
}
console.log('ok');
