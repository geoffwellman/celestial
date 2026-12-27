// THE PIXEL COMPARISON OF A QA RECORDING (lib/qa-record.sh; record.mjs compares each page's before and after with it).
// It reads the PNG that Chrome's screenshot is, with node's own zlib and no image tool (no ImageMagick, no PIL, nothing a
// box may lack), and compares every pixel: one that differs by more than CHANNEL_TOLERANCE in any channel is a change, and
// no size or count of pixels is tolerated. A picture it cannot read - not a PNG, a bit depth or interlacing it does not decode - is not
// compared at all: comparePicture says so ("failed"), and nothing is called the same.
import { inflateSync } from 'node:zlib';
import { timesOf } from './mask.mjs';

export class PixelError extends Error {}

// The largest step one channel of a pixel may take and still be the same picture: a colour step nobody can see. Above it,
// the pixel is a change; no count or area of pixels is tolerated.
export const CHANNEL_TOLERANCE = 8;

const SIGNATURE = [137, 80, 78, 71, 13, 10, 26, 10];

// The channels of each PNG colour type at 8 bits; the others are not decoded here.
const CHANNELS = { 0: 1, 2: 3, 3: 1, 4: 2, 6: 4 };

const paeth = (a, b, c) => {
  const p = a + b - c, pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
  return pa <= pb && pa <= pc ? a : pb <= pc ? b : c;
};

// Undo the row filters of one non-interlaced 8-bit image: raw rows of 1 filter byte then width * channels bytes.
const unfilter = (raw, width, height, bpp) => {
  const stride = width * bpp;
  const out = Buffer.alloc(height * stride);
  if (raw.length !== height * (stride + 1)) throw new PixelError('the picture data is the wrong length');
  for (let y = 0; y < height; y++) {
    const f = raw[y * (stride + 1)];
    const src = y * (stride + 1) + 1, dst = y * stride, up = dst - stride;
    for (let i = 0; i < stride; i++) {
      const x = raw[src + i];
      const a = i >= bpp ? out[dst + i - bpp] : 0;
      const b = y > 0 ? out[up + i] : 0;
      const c = y > 0 && i >= bpp ? out[up + i - bpp] : 0;
      let pred;
      switch (f) {
        case 0: pred = 0; break;
        case 1: pred = a; break;
        case 2: pred = b; break;
        case 3: pred = (a + b) >> 1; break;
        case 4: pred = paeth(a, b, c); break;
        default: throw new PixelError(`row ${y} has filter ${f}, which no PNG has`);
      }
      out[dst + i] = (x + pred) & 0xff;
    }
  }
  return out;
};

// A PNG as RGBA, 8 bits a channel: { width, height, rgba }. Throws PixelError for anything it does not read.
export const readPng = (buf) => {
  if (!Buffer.isBuffer(buf) || buf.length < 33 || SIGNATURE.some((b, i) => buf[i] !== b)) {
    throw new PixelError('not a PNG picture');
  }
  let at = 8, ihdr = null, palette = null, trns = null;
  const idat = [];
  while (at + 8 <= buf.length) {
    const len = buf.readUInt32BE(at), type = buf.toString('latin1', at + 4, at + 8);
    const data = buf.subarray(at + 8, at + 8 + len);
    if (data.length !== len) throw new PixelError('a PNG chunk runs past the end of the file');
    if (type === 'IHDR') ihdr = data;
    else if (type === 'PLTE') palette = data;
    else if (type === 'tRNS') trns = data;
    else if (type === 'IDAT') idat.push(data);
    else if (type === 'IEND') break;
    at += 12 + len;
  }
  if (!ihdr || ihdr.length !== 13 || idat.length === 0) throw new PixelError('the PNG has no picture data');
  const width = ihdr.readUInt32BE(0), height = ihdr.readUInt32BE(4);
  const [depth, colour, compression, filter, interlace] = [ihdr[8], ihdr[9], ihdr[10], ihdr[11], ihdr[12]];
  if (!(width > 0 && height > 0)) throw new PixelError('the PNG has no size');
  if (depth !== 8) throw new PixelError(`a ${depth}-bit PNG is not read (8 bits only)`);
  if (!(colour in CHANNELS)) throw new PixelError(`PNG colour type ${colour} is not read`);
  if (compression !== 0 || filter !== 0) throw new PixelError('the PNG uses a method this reader does not read');
  if (interlace !== 0) throw new PixelError('an interlaced PNG is not read');
  if (colour === 3 && !palette) throw new PixelError('the PNG has no palette');
  const bpp = CHANNELS[colour];
  const pixels = unfilter(inflateSync(Buffer.concat(idat)), width, height, bpp);
  const rgba = Buffer.alloc(width * height * 4);
  for (let p = 0, n = width * height; p < n; p++) {
    const s = p * bpp, d = p * 4;
    if (colour === 0 || colour === 4) { rgba[d] = rgba[d + 1] = rgba[d + 2] = pixels[s]; rgba[d + 3] = colour === 4 ? pixels[s + 1] : 255; }
    else if (colour === 2 || colour === 6) { rgba[d] = pixels[s]; rgba[d + 1] = pixels[s + 1]; rgba[d + 2] = pixels[s + 2]; rgba[d + 3] = colour === 6 ? pixels[s + 3] : 255; }
    else {
      const i = pixels[s];
      if (3 * i + 2 >= palette.length) throw new PixelError('a palette index is out of range');
      rgba[d] = palette[3 * i]; rgba[d + 1] = palette[3 * i + 1]; rgba[d + 2] = palette[3 * i + 2];
      rgba[d + 3] = trns && i < trns.length ? trns[i] : 255;
    }
  }
  return { width, height, rgba };
};

// Two PNG files compared pixel by pixel: { same, differing } (differing counts pixels), or { same: false, why } for a size
// that differs. A picture that cannot be read throws PixelError.
export const comparePng = (a, b) => {
  const x = readPng(a), y = readPng(b);
  if (x.width !== y.width || x.height !== y.height) {
    return { same: false, differing: null, why: `the sizes differ: ${x.width}x${x.height} and ${y.width}x${y.height}` };
  }
  const { differing } = diffOf(x, y);
  return { same: differing === 0, differing };
};

// The pixels that differ above the tolerance, and the largest channel step of any pixel (the colour step the owner would
// never see is reported, so the tolerance can be judged from real pages).
const diffOf = (x, y) => {
  let differing = 0, maxStep = 0;
  const p = x.rgba, q = y.rgba;
  for (let i = 0; i < p.length; i += 4) {
    const step = Math.max(Math.abs(p[i] - q[i]), Math.abs(p[i + 1] - q[i + 1]), Math.abs(p[i + 2] - q[i + 2]), Math.abs(p[i + 3] - q[i + 3]));
    if (step > maxStep) maxStep = step;
    if (step > CHANNEL_TOLERANCE) differing++;
  }
  return { differing, maxStep };
};

// The largest channel step between two PNG files (for the record's report), or null when they cannot be compared.
export const largestStep = (a, b) => {
  const x = readPng(a), y = readPng(b);
  return x.width === y.width && x.height === y.height ? diffOf(x, y).maxStep : null;
};

// THE CONTROL (b280): the BEFORE commit shot a second time. Where the before and its control differ are the page's own moving
// parts (a figure, a timer, a live count): a change there is not a change of the screen. Outside them, every pixel that differs
// between before and after is a change. A line of words that differs and that the control does not also differ at is a change
// the picture does not show (it is below the picture): it is named. A time in the words is judged by its value (judgeWords).
// A page whose differences lie only inside its moving parts is unjudged, not same. Limit: a change inside a moving part is not
// seen; it is
// unjudged, and the docs say so. The moving parts grow by MOVING_MARGIN pixels each way, so a figure that grows a digit and
// pushes its neighbours still counts as moving.
export const MOVING_MARGIN = 12;

const stepAt = (p, q, k) => Math.max(Math.abs(p[4 * k] - q[4 * k]), Math.abs(p[4 * k + 1] - q[4 * k + 1]),
  Math.abs(p[4 * k + 2] - q[4 * k + 2]), Math.abs(p[4 * k + 3] - q[4 * k + 3]));

// Every pixel within r of a set pixel, through a summed-area table: linear in the picture, whatever r.
const grow = (mask, w, h, r) => {
  const W = w + 1, sum = new Uint32Array(W * (h + 1));
  for (let y = 0; y < h; y++) {
    let row = 0;
    for (let x = 0; x < w; x++) { row += mask[y * w + x]; sum[(y + 1) * W + x + 1] = sum[y * W + x + 1] + row; }
  }
  const out = new Uint8Array(w * h);
  for (let y = 0; y < h; y++) {
    const y0 = Math.max(0, y - r), y1 = Math.min(h - 1, y + r);
    for (let x = 0; x < w; x++) {
      const x0 = Math.max(0, x - r), x1 = Math.min(w - 1, x + r);
      if (sum[(y1 + 1) * W + x1 + 1] - sum[y0 * W + x1 + 1] - sum[(y1 + 1) * W + x0] + sum[y0 * W + x0] > 0) out[y * w + x] = 1;
    }
  }
  return out;
};

// The pixels of before and after that differ outside the page's moving parts (outside: the count, maxOutside: its largest
// step), and inside them (inside: the count), with the box of the moving parts.
const judgePixels = (before, after, controls) => {
  const w = before.width, h = before.height, p = before.rgba, q = after.rgba;
  const moving = new Uint8Array(w * h);
  let x0 = w, y0 = h, x1 = -1, y1 = -1;
  for (let k = 0; k < w * h; k++) {
    if (!controls.some((c) => stepAt(p, c.rgba, k) > CHANNEL_TOLERANCE)) continue;
    moving[k] = 1;
    const x = k % w, y = (k - x) / w;
    if (x < x0) x0 = x;
    if (x > x1) x1 = x;
    if (y < y0) y0 = y;
    if (y > y1) y1 = y;
  }
  const near = grow(moving, w, h, MOVING_MARGIN);
  let outside = 0, inside = 0, maxOutside = 0;
  for (let k = 0; k < w * h; k++) {
    const s = stepAt(p, q, k);
    if (s <= CHANNEL_TOLERANCE) continue;
    if (near[k]) inside++;
    else { outside++; if (s > maxOutside) maxOutside = s; }
  }
  return { outside, inside, maxOutside, box: x1 < 0 ? null : { x0, y0, x1, y1 } };
};

// A page's words as the second look judges them: each line's skeleton and its times (mask.mjs timesOf), in the page's order.
const linesOf = (text) => text.split('\n').map((raw) => ({ raw, ...timesOf(raw) }));
const countBy = (lines, key) => {
  const m = new Map();
  for (const l of lines) m.set(key(l), (m.get(key(l)) ?? 0) + 1);
  return m;
};
const groupBy = (lines, key) => {
  const m = new Map();
  for (const l of lines) {
    const list = m.get(key(l));
    if (list) list.push(l);
    else m.set(key(l), [l]);
  }
  return m;
};
const skeletonOf = (l) => l.skeleton;
const digitsOnly = (l) => l.skeleton.replace(/\d+/g, '#');
// A line as a person reads it: as the page wrote it, cut to 120 characters.
const asRead = (line) => line.slice(0, 120);

// THE SHOWN DISTANCE (b280, round 3). A clock, a running timer or an age moves by itself with the page's own clock, which is
// restarted at the recording's moment in every document: between two word reads it moves by the page's gap (pageGap), and the
// control says the rest. Each shown time stands for the moments from its value up to one unit of its display later (8 s is
// [8, 9), 3 min is [180, 240)). Two shown times are the same motion when some moments they stand for are no further apart than
// the page's gap: "3 min ago" to "4 min ago" in a few seconds is rounding; "8 s ago" to "1 min ago" in ten seconds is a change.
// No fixed tolerance: the page's own gap is the only motion there is, and the shown unit is the only rounding.
const gapOf = (x, y) => Math.max(0, y.value - (x.value + x.unit), x.value - (y.value + y.unit));
// THE DISTANCE between two shown times (seconds): gapOf, circular on a clock's cycle (23:59:59 and 00:00:01 are two seconds
// apart, and so are 11:59 pm and 12:00 am on a 12-hour cycle; a 24-hour clock with no am/pm wraps at 86400 s, because on it
// 02:00 and 14:00 are twelve hours apart), and the nearer of the two readings where a time has an m:ss one (a single-digit
// 'X:YY' without am/pm may be a counter, so '0:02' to '0:07' is five seconds in that reading).
const distanceOf = (x, y) => {
  let d = gapOf(x, y);
  if (x.cycle && y.cycle) {
    const P = x.cycle, xv = x.value % P, yv = y.value % P;
    d = Math.min(...[-P, 0, P].map((s) => gapOf({ value: xv, unit: x.unit }, { value: yv + s, unit: y.unit })));
  }
  if (x.alt && y.alt) d = Math.min(d, gapOf(x.alt, y.alt));
  return d;
};
const sameTime = (x, y) => x.value === y.value && x.unit === y.unit;

// THE WORDS, line by line on each line's skeleton (its words, each time as its kind). Changed: a line whose words (not its
// numbers) differ, and no control look shares that difference. Numbers: lines that differ only in a number (each run of digits
// read as one sign), which no control look shares either. Moving: a difference that a control look shares. A time: a line whose
// words agree and whose time differs from before by more than the page's gap (seconds), unless a
// control look shows that same time differs from before too: that time moved by itself, and is not compared. The same lines in
// another order (rows sorted anew, two values swapped) are a change too, named by the first line out of its place, unless the
// control has that order or changes its own.
const judgeWords = (before, after, controls, gap = 0) => {
  const B = linesOf(before), A = linesOf(after), C = controls.map(linesOf);
  const b = countBy(B, skeletonOf), a = countBy(A, skeletonOf), cs = C.map((c) => countBy(c, skeletonOf));
  const bn = countBy(B, digitsOnly), an = countBy(A, digitsOnly), cn = C.map((c) => countBy(c, digitsOnly));
  const readOf = (key, keyOf) => [...A, ...B].find((l) => keyOf(l) === key)?.raw ?? key;
  let changed = null, numbers = null, moving = false;
  for (const key of new Set([...bn.keys(), ...an.keys(), ...cn.flatMap((m) => [...m.keys()])])) {
    const dA = (an.get(key) ?? 0) - (bn.get(key) ?? 0);
    if (dA === 0 || cn.some((m) => (m.get(key) ?? 0) - (bn.get(key) ?? 0) === dA)) continue;
    if (changed && !(dA > 0 && changed.after < changed.before)) continue;
    changed = { line: asRead(readOf(key, digitsOnly)), before: bn.get(key) ?? 0, after: an.get(key) ?? 0 };
  }
  for (const key of new Set([...a.keys(), ...b.keys(), ...cs.flatMap((m) => [...m.keys()])])) {
    const dA = (a.get(key) ?? 0) - (b.get(key) ?? 0);
    if (dA === 0) continue;
    if (cs.some((m) => (m.get(key) ?? 0) - (b.get(key) ?? 0) === dA)) moving = true;
    else numbers ??= { line: asRead(readOf(key, skeletonOf)), before: b.get(key) ?? 0, after: a.get(key) ?? 0 };
  }
  if (!changed) {
    const bg = groupBy(B, skeletonOf), ag = groupBy(A, skeletonOf), cg = C.map((c) => groupBy(c, skeletonOf));
    for (const [key, bl] of bg) {
      const al = ag.get(key) ?? [];
      if (al.length !== bl.length) continue;
      bl.forEach((line, j) => {
        line.times.forEach((t, i) => {
          // a time is skipped only where a control look moved that same time; the other times on the line are compared
          const movedHere = cg.some((m) => { const c = m.get(key)?.[j]?.times[i]; return c && !sameTime(c, t); });
          if (!changed && !movedHere && distanceOf(t, al[j].times[i]) > gap) changed = { line: asRead(al[j].raw), before: 1, after: 1 };
        });
      });
    }
  }
  const from = B.map(skeletonOf), to = A.map(skeletonOf);
  if (!changed && !numbers && !moving && from.join('\n') !== to.join('\n')) {
    const sorted = (xs) => [...xs].sort().join('\n');
    moving = C.some((c) => {
      const s = c.map(skeletonOf);
      return s.join('\n') === to.join('\n') || (s.join('\n') !== from.join('\n') && sorted(s) === sorted(from));
    });
    if (!moving) {
      const i = to.findIndex((l, k) => l !== from[k]);
      changed = { line: asRead(A[i].raw), before: b.get(to[i]) ?? 0, after: a.get(to[i]) ?? 0 };
    }
  }
  return { changed, numbers: changed ? null : numbers, moving };
};

// THE PAGE'S OWN GAP (seconds) between two word reads: the time each page's clock moved between them, read in the same evaluate
// as the words (`page`, performance.now() since its document loaded). Every document's clock starts at the recording's moment,
// so this is the motion of the page's clock, not the real time between the shots (other pages, sign-in and the video also pass
// in that). A time that the server moves is the control's to say, not this gap's.
export const pageGap = (before, after) => (Number.isFinite(before.page) && Number.isFinite(after.page)
  ? Math.abs(after.page - before.page) / 1000 : 0);

// Whether two pages' words differ beyond the page's own motion. Only then is the page judged against the control: a page whose
// words differ by no more than the time between the pictures has the same words (a clock that moved in that time is no difference).
export const wordsDiffer = (before, after, gap) => {
  const w = judgeWords(before.words, after.words, [], gap);
  return Boolean(w.changed || w.numbers);
};

// The verdict of a page that differs: changed (a pixel differs outside the moving parts), unjudged with its cause (only its
// words differ; the differences lie in the moving parts; only numbers differ in its words; or no control could be made), or
// same. A page is not called changed for its words alone: its two pictures show nothing of it. The control
// looks are taken together: a figure that stands still in one look moves in the other. The record keeps the pixel count
// outside, the box of the moving parts and the first differing line, so a strange page explains itself. No picture is kept.
export const judgeAgainstControl = (verdict, before, after, controls) => {
  if (verdict.state !== 'changed') return verdict;
  const broken = controls.find((c) => c.error || !c.png);
  if (controls.length === 0 || broken) {
    return { state: 'unjudged', cause: 'control', why: `the control could not be shot (${broken?.error ?? 'no picture'}), so the change cannot be told from the page's own`, differing: null, words: null };
  }
  let b, a, cs;
  try {
    b = readPng(before.png); a = readPng(after.png); cs = controls.map((c) => readPng(c.png));
  } catch (error) {
    if (error instanceof PixelError) return { state: 'failed', why: error.message };
    throw error;
  }
  if (a.width !== b.width || a.height !== b.height || cs.some((c) => c.width !== b.width || c.height !== b.height)) return verdict;
  const px = judgePixels(b, a, cs);
  const wd = judgeWords(before.words, after.words, controls.map((c) => c.words), pageGap(before, after));
  const detail = { differing: px.outside, maxStep: px.outside > 0 ? px.maxOutside : null, box: px.box, words: wd.changed };
  if (px.outside > 0) return { state: 'changed', ...detail };
  if (wd.changed) return { state: 'unjudged', cause: 'words', why: `the pictures agree and a line of its words differs: ${wd.changed.line}`, ...detail };
  if (px.inside > 0 || wd.moving) {
    return { state: 'unjudged', cause: 'moving', why: "the differences are in the page's own moving parts: the before commit differs from its control there", ...detail, words: null };
  }
  if (wd.numbers) {
    return { state: 'unjudged', cause: 'numbers', why: `only numbers differ in its words: ${wd.numbers.line}`, differing: 0, maxStep: null, box: null, words: null, numbers: wd.numbers };
  }
  return { state: 'same', differing: 0 };
};

// The recorder's answer for one page's pair: { state: 'same' | 'changed', differing } or { state: 'failed', why } when either
// picture cannot be read. Never throws: a comparison that cannot be made is said, not raised.
export const comparePicture = (before, after) => {
  try {
    const r = comparePng(before, after);
    if (r.same) return { state: 'same', differing: 0 };
    if (r.differing === null) return { state: 'changed', differing: null, why: r.why };
    return { state: 'changed', differing: r.differing };
  } catch (error) {
    if (error instanceof PixelError) return { state: 'failed', why: error.message };
    throw error;
  }
};
