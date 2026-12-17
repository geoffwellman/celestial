// A SMALL WEBSOCKET SERVER, for the one place the dashboard has to be one:
// Talk's relay (talk-qwen.mjs), where the browser's connection ends here so
// that a provider's key can stay on this side. No library: the handshake and
// the frame codec of RFC 6455 for text messages, which is all Talk sends.
//
//   accept(req, socket, head, { maxBytes }) -> conn | null
//     conn.send(text)           a text message to the browser
//     conn.close(code, reason)  a close frame, then the socket is ended
//     conn.onmessage = (text) => ...
//     conn.onclose = (code, reason) => ...    once, whoever closed it
//     conn.open                 false once closed
//
// Client frames must be masked (the RFC says so); an unmasked one, a binary
// one, or a message over maxBytes closes the connection.
import { createHash } from 'node:crypto';

const GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

export const frame = (opcode, payload) => {
  const n = payload.length;
  let head;
  if (n < 126) head = Buffer.from([0x80 | opcode, n]);
  else if (n < 65536) head = Buffer.from([0x80 | opcode, 126, n >> 8, n & 255]);
  else { head = Buffer.alloc(10); head[0] = 0x80 | opcode; head[1] = 127; head.writeBigUInt64BE(BigInt(n), 2); }
  return Buffer.concat([head, payload]);
};

const closeBody = (code, reason) => {
  const text = Buffer.from(String(reason || '').slice(0, 120));
  const body = Buffer.alloc(2 + text.length);
  body.writeUInt16BE(code, 0);
  text.copy(body, 2);
  return body;
};

// maxQueued: bytes waiting to be written to a client that is not reading; past
// it the connection is closed (1013) and destroyed. A close is a half-close
// only, so the socket is destroyed after CLOSE_GRACE_MS if the client holds it
// open, and a connection that says nothing for IDLE_MS is destroyed.
const CLOSE_GRACE_MS = 3000;
const IDLE_MS = 300000;
export const accept = (req, socket, head, { maxBytes = 1 << 20, maxQueued = 4 << 20 } = {}) => {
  const key = req.headers['sec-websocket-key'];
  if (String(req.headers.upgrade || '').toLowerCase() !== 'websocket' || !key) {
    socket.write('HTTP/1.1 400 Bad Request\r\n\r\n');
    socket.destroy();
    return null;
  }
  const protos = String(req.headers['sec-websocket-protocol'] || '').split(',').map((s) => s.trim()).filter(Boolean);
  socket.write([
    'HTTP/1.1 101 Switching Protocols', 'Upgrade: websocket', 'Connection: Upgrade',
    `Sec-WebSocket-Accept: ${createHash('sha1').update(key + GUID).digest('base64')}`,
    ...(protos.length ? [`Sec-WebSocket-Protocol: ${protos[0]}`] : []), '', '',
  ].join('\r\n'));
  const conn = { open: true, onmessage: null, onclose: null, send: null, close: null };
  let buf = head && head.length ? Buffer.from(head) : Buffer.alloc(0);
  let text = [];
  let size = 0;
  const done = (code, reason) => {
    if (!conn.open) return;
    conn.open = false;
    buf = Buffer.alloc(0);
    text = [];
    if (conn.onclose) conn.onclose(code, reason);
  };
  const write = (data) => {
    if (!conn.open) return;
    if (socket.writableLength > maxQueued) { conn.close(1013, 'client is not reading'); socket.destroy(); return; }
    socket.write(data);
  };
  conn.send = (s) => write(frame(1, Buffer.from(String(s))));
  conn.close = (code = 1000, reason = '') => {
    if (!conn.open) return;
    socket.end(frame(8, closeBody(code, reason)));
    // a client that holds TCP open after a close does not keep the socket
    setTimeout(() => socket.destroy(), CLOSE_GRACE_MS).unref();
    done(code, reason);
  };
  socket.setTimeout(IDLE_MS, () => { conn.close(1001, 'idle'); socket.destroy(); });
  const drain = () => {
    for (;;) {
      if (!conn.open || buf.length < 2) return;
      const op = buf[0] & 15;
      const fin = (buf[0] & 128) !== 0;
      const masked = (buf[1] & 128) !== 0;
      let len = buf[1] & 127;
      let at = 2;
      if (len === 126) { if (buf.length < 4) return; len = buf.readUInt16BE(2); at = 4; }
      else if (len === 127) { if (buf.length < 10) return; len = Number(buf.readBigUInt64BE(2)); at = 10; }
      if (!masked) return conn.close(1002, 'client frames must be masked');
      // control frames (close, ping, pong) are whole and at most 125 bytes
      if (op >= 8 && (len > 125 || !fin)) return conn.close(1002, 'bad control frame');
      if (op === 0 && !text.length) return conn.close(1002, 'continuation with nothing to continue');
      if (len > maxBytes) return conn.close(1009, 'message too big');
      if (buf.length < at + 4 + len) return;
      const mask = buf.subarray(at, at + 4);
      const data = Buffer.from(buf.subarray(at + 4, at + 4 + len));
      for (let i = 0; i < data.length; i++) data[i] ^= mask[i & 3];
      buf = buf.subarray(at + 4 + len);
      if (op === 8) {
        const code = data.length >= 2 ? data.readUInt16BE(0) : 1005;
        conn.close(code === 1005 ? 1000 : code, data.subarray(2).toString());
        done(code, data.subarray(2).toString());
        return;
      }
      if (op === 9) { write(frame(10, data)); continue; }
      if (op === 10) continue;
      if (op === 2) return conn.close(1003, 'text only');
      if (op === 1 || op === 0) {
        text.push(data);
        size += data.length;
        if (size > maxBytes) return conn.close(1009, 'message too big');
        if (fin) {
          const m = Buffer.concat(text).toString();
          text = [];
          size = 0;
          if (conn.onmessage) conn.onmessage(m);
        }
      }
    }
  };
  socket.on('data', (d) => { buf = Buffer.concat([buf, d]); drain(); });
  socket.on('close', () => done(1006, ''));
  socket.on('error', () => done(1006, ''));
  drain();
  return conn;
};
