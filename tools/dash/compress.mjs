// THE DASHBOARD'S TEXT RESPONSES, COMPRESSED WHEN THE CLIENT ASKS. The feeds (/api/v2/*, /api/state) and the app's
// text files are text: a 1.5 MB skills answer is far smaller on the wire, and a page on a tailnet link is that much
// sooner. Brotli when the client accepts it, else gzip; nothing when it accepts neither, the body is small, or it is not
// one of the text types below. Pictures, video, and every stream (the live feed's event stream, a proxied service) are
// never passed through here: a stream is written as it comes, and a picture is already compressed.
//
// A response is compressed at its end(): writeHead's status and headers are held back until then, so the length and
// the encoding header are the ones sent. The compressing itself runs on libuv's threads (zlib's async API), never on
// the event loop.
//
// Two ways a compressed copy is kept, so an unchanged answer is compressed once:
//  - keepBody(res, obj): the caller says the body is a function of `obj` alone and `obj` is not changed after it is
//    sent (a kept feed answer, the skills envelope). The copy is kept by that object, and a later send of the same object
//    is answered from it with no hashing and no copy of the body.
//  - otherwise the copy is kept by a SHA-1 of the bytes (64 entries, least recently used out first), so the same bytes
//    sent again are not compressed again either.
import { brotliCompress, gzip, constants } from 'node:zlib';
import { createHash } from 'node:crypto';
import { promisify } from 'node:util';

const MIN_BYTES = 1024;
// text types only: an event stream and an image are not among them, whatever their prefix
const TEXT = /^(text\/(plain|html|css|javascript)|application\/(json|javascript))(;|$)/;
const KEEP = 64;
const kept = new Map();
const byObject = new WeakMap();
const KEYED = Symbol('keyed body');
let runs = 0;
const brotli = promisify(brotliCompress);
const deflate = promisify(gzip);

// what the tests read: how many compressions ran, and how many byte-keyed copies are kept
export const stats = () => ({ compressions: runs, kept: kept.size });

// the v2 routes a copy is made for: a feed, read the way the router reads the path (the URL parser's, so ../ is resolved
// as the router resolves it), with its name decoded as the router's own match is not. A picture (pr-media) and the live
// stream are never compressed, by any spelling of their path.
export const feedRoute = (url) => {
  // every feed is asked for under this path as written; anything else (`//` among it, which the parser refuses) is not one
  if (!String(url || '').startsWith('/api/v2/')) return false;
  const path = new URL(url, 'http://localhost').pathname;
  if (!path.startsWith('/api/v2/')) return false;
  let name;
  try { name = decodeURIComponent(path.slice('/api/v2/'.length)); } catch { return false; }
  return !/^(live|pr-media)(\/|$)/.test(name);
};

// the body of this response is a function of `obj` alone, and `obj` is not changed after it is sent (see above)
export const keepBody = (res, obj) => {
  res[KEYED] = obj;
  return res;
};

// the encoding the client asks for, best first: br, gzip, or null. One it refuses (q=0) is not asked for.
export const encodingOf = (req) => {
  const asked = String(req.headers?.['accept-encoding'] || '').toLowerCase().split(',').map((x) => x.trim())
    .filter((x) => !/;\s*q=0(\.0*)?$/.test(x)).map((x) => x.split(';')[0].trim());
  return asked.includes('br') ? 'br' : asked.includes('gzip') ? 'gzip' : null;
};

const encode = (raw, enc) => {
  runs += 1;
  return enc === 'br'
    ? brotli(raw, { params: { [constants.BROTLI_PARAM_QUALITY]: 5, [constants.BROTLI_PARAM_SIZE_HINT]: raw.length } })
    : deflate(raw, { level: 6 });
};

// the compressed copy kept by the object, for this encoding; made once
const keyedCopy = (obj, raw, enc) => {
  let m = byObject.get(obj);
  if (!m) byObject.set(obj, (m = new Map()));
  let p = m.get(enc);
  if (!p) {
    p = encode(raw, enc);
    m.set(enc, p);
    p.catch(() => m.delete(enc));
  }
  return p;
};

// the compressed copy of `raw` in `enc`, kept by its digest; the least recently used one goes when KEEP is passed
const digestCopy = (raw, enc) => {
  const id = `${enc}|${createHash('sha1').update(raw).digest('base64')}`;
  let p = kept.get(id);
  if (p) {
    kept.delete(id);
  } else {
    p = encode(raw, enc);
    p.catch(() => kept.delete(id));
    if (kept.size >= KEEP) kept.delete(kept.keys().next().value);
  }
  kept.set(id, p);
  return p;
};

// A varied response: the same URL is answered plain or compressed, so a cache must keep the two apart.
const varied = (headers) => ({ ...headers, vary: headers.vary ? `${headers.vary}, accept-encoding` : 'accept-encoding' });

// Wraps res (in place) so its one response is compressed when the request and the response allow it. Only the
// responses the caller applies it to are touched (server.mjs names them).
export const compressing = (req, res) => {
  const enc = req.method === 'GET' ? encodingOf(req) : null;
  const writeHead = res.writeHead.bind(res);
  const end = res.end.bind(res);
  let held = null;
  res.writeHead = (status, ...rest) => {
    const headers = rest.find((x) => x && typeof x === 'object' && !Array.isArray(x)) || {};
    held = { status, headers: varied({ ...headers }) };
    return res;
  };
  // a chunk written before end() goes out with the held headers first, plain: a stream is never compressed, and its
  // bytes never reach the client without the headers that describe them
  const write = res.write.bind(res);
  res.write = (chunk, ...rest) => {
    if (held) {
      const { status, headers } = held;
      held = null;
      writeHead(status, headers);
    }
    return write(chunk, ...rest);
  };
  res.end = (body, ...rest) => {
    if (!held) return end(body, ...rest);
    const { status, headers } = held;
    held = null;
    const type = String(headers['content-type'] || '');
    const obj = res[KEYED];
    const plainOnly = !enc || !TEXT.test(type) || headers['content-encoding'];
    const hit = obj !== undefined && byObject.get(obj)?.get(enc);
    // a kept body that is already compressed is sent without its bytes being made again
    if (hit && !plainOnly && body !== undefined && body !== null && String(body).length >= MIN_BYTES) {
      hit.then((out) => {
        writeHead(status, { ...headers, 'content-encoding': enc, 'content-length': out.length });
        end(out);
      }, () => {
        writeHead(status, headers);
        end(body);
      });
      return res;
    }
    const raw = body === undefined || body === null ? null : Buffer.isBuffer(body) ? body : Buffer.from(String(body));
    if (plainOnly || !raw || raw.length < MIN_BYTES) {
      writeHead(status, headers);
      return end(body, ...rest);
    }
    const copy = obj !== undefined ? keyedCopy(obj, raw, enc) : digestCopy(raw, enc);
    copy.then((out) => {
      writeHead(status, { ...headers, 'content-encoding': enc, 'content-length': out.length });
      end(out);
    }, () => {
      writeHead(status, headers);
      end(raw);
    });
    return res;
  };
  return res;
};
