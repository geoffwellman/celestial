// A signed-in preview's output with its test login taken out (lib/preview.sh): stdin to stdout, every occurrence of
// $CEL_SIGNIN_SECRET as ***. Output passes through as it comes; only an ending that could be the start of the secret
// waits for the next bytes, so a secret cut across two writes is still caught.
const secret = process.env.CEL_SIGNIN_SECRET || '';
let held = '';

// the longest ending of <text> that the secret starts with
const startOfSecret = (text) => {
  for (let n = Math.min(secret.length - 1, text.length); n > 0; n--) if (secret.startsWith(text.slice(-n))) return n;
  return 0;
};

process.stdin.setEncoding('latin1'); // one character a byte, so any encoding passes through whole
process.stdin.on('data', (chunk) => {
  if (!secret) return; // nothing to look for: an app's output is not passed on unread
  const text = (held + chunk).replaceAll(secret, '***');
  const keep = startOfSecret(text);
  held = keep ? text.slice(-keep) : '';
  process.stdout.write(Buffer.from(keep ? text.slice(0, -keep) : text, 'latin1'));
});
process.stdin.on('end', () => { process.stdout.write(Buffer.from(held, 'latin1')); });
