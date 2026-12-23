// THE DASHBOARD'S TEXT RESPONSES, COMPRESSED WHEN THE CLIENT ASKS. The feeds (/api/v2/*, /api/state) and the app's
// text files are text: a 1.5 MB skills answer is far smaller on the wire, and a page on a tailnet link is that much
// sooner. Brotli when the client accepts it, else gzip; nothing when it accepts neither, the body is small, or it is not
// one of the text types below. Pictures, video, and every stream (the live feed's event stream, a proxied service) are
// never passed through here: a stream is written as it comes, and a picture is already compressed.
//
// A response is compressed at its end(): writeHead's status and headers are held back until then, so the length and
// the encoding header are the ones sent. The compressing itself runs on libuv's threads (zlib's async API), never on
// the event loop. Each compressed body is kept by a digest of its bytes, so an unchanged answer - a feed kept between
// polls, an app file - is compressed once and sent from the kept copy after that.
import { brotliCompress, gzip, constants } from 'node:zlib';
import { createHash } from 'node:crypto';
import { promisify } from 'node:util';

const MIN_BYTES = 1024;
// text types only: an event stream and an image are not among them, whatever their prefix
const TEXT = /^(text\/(plain|html|css|javascript)|application\/(json|javascript))(;|$)/;
const KEEP = 64;
const kept = new Map();
let runs = 0;
const brotli = promisify(brotliCompress);
const deflate = promisify(gzip);

// what the tests read: how many compressions ran, and how many compressed bodies are kept
export const stats = () => ({ compressions: runs, kept: kept.size });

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

// the compressed copy of `raw` in `enc`, kept by its digest; the least recently used one goes when KEEP is passed
const encoded = (raw, enc) => {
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
  res.end = (body, ...rest) => {
    if (!held) return end(body, ...rest);
    const { status, headers } = held;
    held = null;
    const type = String(headers['content-type'] || '');
    const raw = body === undefined || body === null ? null : Buffer.isBuffer(body) ? body : Buffer.from(String(body));
    if (!enc || !raw || raw.length < MIN_BYTES || !TEXT.test(type) || headers['content-encoding']) {
      writeHead(status, headers);
      return end(body, ...rest);
    }
    encoded(raw, enc).then((out) => {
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
