// THE DASHBOARD'S OWN RESPONSES, COMPRESSED WHEN THE CLIENT ASKS. The feeds (/api/v2/*, /api/state)
// and the app's files are text: a 1 MB feed is about 230 KB on the wire, and a page on a tailnet
// link is that much faster. Brotli when the client accepts it, else gzip; nothing when it accepts
// neither, the response is small, or it is not a method that sends a body. Only the responses this
// module is applied to (server.mjs names them) are touched: streams (the talk voice, a proxied
// service) never pass through here, so nothing is buffered that was streamed.
//
// A response is compressed at its end(): writeHead's status and headers are held back until then,
// so the length and the encoding header are the ones sent. A compressed app asset is kept by its
// file name (the names carry the content's hash, so a name never changes its bytes).
import { brotliCompressSync, gzipSync, constants } from 'node:zlib';

const MIN_BYTES = 1024;
const TEXT = /^(text\/|application\/(json|javascript)|image\/svg\+xml)/;
const memo = new Map();

// the encoding the client asks for, best first: br, gzip, or null
export const encodingOf = (req) => {
  const accept = String(req.headers['accept-encoding'] || '');
  if (/\bbr\b/.test(accept)) return 'br';
  if (/\bgzip\b/.test(accept)) return 'gzip';
  return null;
};

const encode = (buf, enc) => (enc === 'br'
  ? brotliCompressSync(buf, { params: { [constants.BROTLI_PARAM_QUALITY]: 5, [constants.BROTLI_PARAM_SIZE_HINT]: buf.length } })
  : gzipSync(buf, { level: 6 }));

// A response this module is applied to varies by Accept-Encoding whether it is compressed or not:
// a cache must keep the two apart.
const varied = (headers) => ({ ...headers, vary: headers.vary ? `${headers.vary}, accept-encoding` : 'accept-encoding' });

// Wraps res so its one response is compressed when the request and the response allow it. `key`
// names an immutable body (an app file), whose compressed form is then kept.
export const compressing = (req, res, key = null) => {
  const enc = req.method === 'GET' ? encodingOf(req) : null;
  if (!enc) return res;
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
    if (!raw || raw.length < MIN_BYTES || !TEXT.test(type) || headers['content-encoding']) {
      writeHead(status, headers);
      return end(body, ...rest);
    }
    const id = key ? `${key}|${enc}` : null;
    let out = id && memo.get(id);
    if (!out) {
      out = encode(raw, enc);
      if (id) memo.set(id, out);
    }
    writeHead(status, { ...headers, 'content-encoding': enc, 'content-length': out.length });
    return end(out);
  };
  return res;
};
