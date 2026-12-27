// The QA recording's comparison (tools/qa-record/pixels.mjs and mask.mjs), with no browser: PNGs built here, in every row
// filter, decoded and compared exactly; and the time-masking rules on text. The recorder's own page expression is the
// same rule list, so a rule proven here is the rule the page runs.
import assert from 'node:assert/strict';
import test from 'node:test';
import { deflateSync } from 'node:zlib';
import { readPng, comparePng, comparePicture, largestStep, judgeAgainstControl, wordsDiffer, PixelError } from '../tools/qa-record/pixels.mjs';

import { maskText, pageWords, railSettled, replaceLiterals, timesOf } from '../tools/qa-record/mask.mjs';

// THE CONTROL (b280): the before commit shot twice (two looks). A change where before and its control differ is the page's own
// moving part; a change anywhere else is a change of the screen; a change only in moving parts is unjudged. Made pictures,
// 40 x 40, with a block of pixels changed by a step of 9 (or 20) in each case.
const CONTROL_W = 40;
const controlBase = () => picture(CONTROL_W, CONTROL_W, 1);
const blockCells = (x0, y0, n) => { const cells = []; for (let y = y0; y < y0 + n; y++) for (let x = x0; x < x0 + n; x++) cells.push([x, y]); return cells; };
const stepped = (cells, delta) => {
  const out = Buffer.from(controlBase());
  for (const [x, y] of cells) { const o = (y * CONTROL_W + x) * 4; out[o] = out[o] > 128 ? out[o] - delta : out[o] + delta; }
  return encodePng(CONTROL_W, CONTROL_W, out);
};
const side = (png, text) => ({ png, words: text ?? 'a\nb' });

test('a page whose only difference is in its own moving part is unjudged, not changed: the limit a change inside a moving part shares', () => {
  const before = side(stepped([], 0)), look = side(stepped(blockCells(5, 5, 4), 9));
  const after = side(stepped(blockCells(5, 5, 4), 20));
  assert.equal(judgeAgainstControl({ state: 'changed', differing: 16 }, before, after, [look, look]).state, 'unjudged');
});

test('a moving part and a change elsewhere is changed, counting only the pixels outside the moving part', () => {
  const before = side(stepped([], 0)), look = side(stepped(blockCells(5, 5, 4), 9));
  const after = side(stepped([...blockCells(5, 5, 4), ...blockCells(30, 30, 2)], 9));
  const v = judgeAgainstControl({ state: 'changed', differing: 20 }, before, after, [look, look]);
  assert.equal(v.state, 'changed');
  assert.equal(v.differing, 4, 'the four pixels outside the moving part are counted');
  assert.equal(v.maxStep, 9);
  assert.deepEqual(v.box, { x0: 5, y0: 5, x1: 8, y1: 8 }, 'the box of the moving part is kept for the record');
});

test('one pixel outside the moving parts, a step of 9, is a change', () => {
  const before = side(stepped([], 0));
  const v = judgeAgainstControl({ state: 'changed', differing: 1 }, before, side(stepped([[3, 3]], 9)), [side(stepped([], 0)), side(stepped([], 0))]);
  assert.equal(v.state, 'changed');
  assert.equal(v.differing, 1);
  assert.equal(v.maxStep, 9);
});

test('the same commit against itself is never changed: a moving part that repeats is unjudged', () => {
  const before = side(stepped([], 0)), look = side(stepped(blockCells(5, 5, 4), 9));
  const after = side(stepped(blockCells(5, 5, 4), 9));
  assert.equal(judgeAgainstControl({ state: 'changed', differing: 16 }, before, after, [look, look]).state, 'unjudged');
});

test('a figure that stands still in the first look and moves in the second is still its moving part: unjudged, not changed', () => {
  const before = side(stepped([], 0)), still = side(stepped([], 0)), moved = side(stepped(blockCells(5, 5, 4), 9));
  const after = side(stepped(blockCells(5, 5, 4), 20));
  assert.equal(judgeAgainstControl({ state: 'changed', differing: 16 }, before, after, [still, moved]).state, 'unjudged');
});

test('words that differ only where a control look also differs are the moving part; a line no look shares is named', () => {
  const pic = stepped([], 0);
  const before = { png: pic, words: 'a\nb' };
  const look = { png: pic, words: 'a\nX' };
  assert.equal(judgeAgainstControl({ state: 'changed', differing: 0 }, before, { png: pic, words: 'a\nX' }, [look, look]).cause, 'moving');
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, before, { png: pic, words: 'a\nc' }, [{ png: pic, words: 'a\nb' }, { png: pic, words: 'a\nb' }]);
  assert.equal(v.cause, 'words');
  assert.deepEqual(v.words, { line: 'c', before: 0, after: 1 });
});

// #893, 27 December: a line below what the picture shows was gone. The two pictures agree, so "changed" beside them told the
// owner nothing: the words that differ are named, and the builder is asked as for an equal page.
test('a page whose words alone changed is not called changed beside two equal pictures: the line is named, new before gone', () => {
  const pic = stepped([], 0);
  const judge = (b, a) => judgeAgainstControl({ state: 'changed', differing: 0 }, { png: pic, words: b }, { png: pic, words: a }, [{ png: pic, words: b }, { png: pic, words: b }]);
  const gone = judge('Risk\n21 Dec: it called land', 'Risk');
  assert.equal(gone.state, 'unjudged');
  assert.equal(gone.cause, 'words');
  assert.deepEqual(gone.words, { line: '21 Dec: it called land', before: 1, after: 0 });
  assert.equal(judge('Risk\nold', 'Risk\nnew').words.line, 'new');
  assert.equal(judge('read 3 min ago at 12:36', 'read 3 h ago at 12:36').words.line, 'read 3 h ago at 12:36');
  const seen = judgeAgainstControl({ state: 'changed', differing: 1 }, { png: pic, words: 'a' }, { png: stepped([[3, 3]], 9), words: 'b' }, [{ png: pic, words: 'a' }, { png: pic, words: 'a' }]);
  assert.equal(seen.state, 'changed', 'a change the picture shows is a change');
});

test('the same lines in another order are not equal: rows sorted anew and two values swapped are named', () => {
  const pic = stepped([], 0);
  const judge = (b, a, c = b) => judgeAgainstControl({ state: 'changed', differing: 0 }, { png: pic, words: b }, { png: pic, words: a }, [{ png: pic, words: b }, { png: pic, words: c }]);
  const rows = judge('Alpha\nBravo\nCharlie', 'Alpha\nCharlie\nBravo');
  assert.equal(rows.cause, 'words');
  assert.deepEqual(rows.words, { line: 'Charlie', before: 1, after: 1 });
  assert.equal(judge('api\n3\nweb\n5', 'api\n5\nweb\n3').cause, 'words');
  assert.equal(judge('Alpha\nBravo', 'Bravo\nAlpha', 'Bravo\nAlpha').cause, 'moving', 'the before commit sorts them anew by itself');
  assert.equal(judge('Alpha\nBravo\nCharlie', 'Charlie\nAlpha\nBravo', 'Bravo\nAlpha\nCharlie').cause, 'moving');
});

test('only numbers differ in the words, no pixel outside the moving parts: unjudged, naming the line', () => {
  const pic = stepped([], 0);
  const before = { png: pic, words: 'Hosts\ndashboard up 2 min 91 MB' };
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, before, { png: pic, words: 'Hosts\ndashboard up 2 min 92 MB' }, [{ png: pic, words: before.words }, { png: pic, words: before.words }]);
  assert.equal(v.state, 'unjudged');
  assert.equal(v.why, 'only numbers differ in its words: dashboard up 2 min 92 MB');
});

test('a number that moved and one word that changed is a change of words, not of numbers', () => {
  const pic = stepped([], 0);
  const before = { png: pic, words: 'dashboard up 2 min 91 MB' };
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, before, { png: pic, words: 'dashboard down 2 min 92 MB' }, [{ png: pic, words: before.words }, { png: pic, words: before.words }]);
  assert.equal(v.cause, 'words');
});

test('a line added to the words is a change of words, not of numbers', () => {
  const pic = stepped([], 0);
  const before = { png: pic, words: 'a\nb' };
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, before, { png: pic, words: 'a\nb\nc' }, [{ png: pic, words: 'a\nb' }, { png: pic, words: 'a\nb' }]);
  assert.equal(v.cause, 'words');
});

test('a page that differs with no control to compare with is unjudged, with the reason', () => {
  const before = side(stepped([], 0)), after = side(stepped([[3, 3]], 9));
  const v = judgeAgainstControl({ state: 'changed', differing: 1 }, before, after, [{ error: 'the control did not start' }]);
  assert.equal(v.state, 'unjudged');
  assert.match(v.why, /the control did not start/);
});

// AN UNJUDGED PAGE SAYS WHY (cause): by its own moving parts, because only numbers differ, or because no second look at the
// control could be made. The three are not one thing, and the verdict names each in its own words.
test('an unjudged page carries its cause: moving parts, numbers only, or no control', () => {
  const pic = stepped([], 0);
  const moving = judgeAgainstControl({ state: 'changed', differing: 16 }, side(stepped([], 0)), side(stepped(blockCells(5, 5, 4), 20)), [side(stepped(blockCells(5, 5, 4), 9)), side(stepped(blockCells(5, 5, 4), 9))]);
  assert.equal(moving.state, 'unjudged');
  assert.equal(moving.cause, 'moving');
  const numbers = judgeAgainstControl({ state: 'changed', differing: 0 }, { png: pic, words: 'dashboard up 2 min 91 MB' }, { png: pic, words: 'dashboard up 2 min 92 MB' }, [{ png: pic, words: 'dashboard up 2 min 91 MB' }, { png: pic, words: 'dashboard up 2 min 91 MB' }]);
  assert.equal(numbers.state, 'unjudged');
  assert.equal(numbers.cause, 'numbers');
  assert.equal(numbers.numbers.line, 'dashboard up 2 min 92 MB');
  const control = judgeAgainstControl({ state: 'changed', differing: 1 }, side(stepped([], 0)), side(stepped([[3, 3]], 9)), [{ error: 'the control did not start' }]);
  assert.equal(control.state, 'unjudged');
  assert.equal(control.cause, 'control');
});

// THE RECORDER'S OWN STRINGS: each side's data folder, and each side's host and port, read as one fixed text on both sides.
// Nothing else is replaced by pattern: a host or a path of another product stays what it is.
test("the recorder's own data folders, host and port read as one fixed text on both sides, and nothing else does", () => {
  const lits = ['/home/x/data-before', '/home/x/data-after', '127.0.0.1:47804', '127.0.0.1:47805'];
  assert.equal(replaceLiterals('stored in /home/x/data-before/world', lits), replaceLiterals('stored in /home/x/data-after/world', lits));
  assert.equal(replaceLiterals('from 127.0.0.1:47804/risk', lits), replaceLiterals('from 127.0.0.1:47805/risk', lits));
  assert.notEqual(replaceLiterals('stored in /home/x/data-before/world', lits), replaceLiterals('stored in /home/x/data-other/world', lits));
  assert.notEqual(replaceLiterals('from 10.0.0.9:47804', lits), replaceLiterals('from 10.0.0.9:47805', lits), 'another host is not ours');
});

const CRC = (() => {
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[n] = c >>> 0;
  }
  return (buf) => {
    let c = 0xffffffff;
    for (const b of buf) c = t[(c ^ b) & 0xff] ^ (c >>> 8);
    return (c ^ 0xffffffff) >>> 0;
  };
})();

const chunk = (type, data) => {
  const len = Buffer.alloc(4); len.writeUInt32BE(data.length);
  const body = Buffer.concat([Buffer.from(type, 'latin1'), data]);
  const crc = Buffer.alloc(4); crc.writeUInt32BE(CRC(body));
  return Buffer.concat([len, body, crc]);
};

// An 8-bit RGBA PNG. Row y uses filter filters[y % filters.length]: every PNG row filter is exercised.
const paeth = (a, b, c) => {
  const p = a + b - c, pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
  return pa <= pb && pa <= pc ? a : pb <= pc ? b : c;
};
const encodePng = (w, h, rgba, filters = [0, 1, 2, 3, 4]) => {
  const stride = w * 4;
  const raw = Buffer.alloc(h * (stride + 1));
  for (let y = 0; y < h; y++) {
    const f = filters[y % filters.length];
    raw[y * (stride + 1)] = f;
    for (let i = 0; i < stride; i++) {
      const x = rgba[y * stride + i];
      const a = i >= 4 ? rgba[y * stride + i - 4] : 0;
      const b = y > 0 ? rgba[(y - 1) * stride + i] : 0;
      const c = y > 0 && i >= 4 ? rgba[(y - 1) * stride + i - 4] : 0;
      const pred = [0, a, b, (a + b) >> 1, paeth(a, b, c)][f];
      raw[y * (stride + 1) + 1 + i] = (x - pred) & 0xff;
    }
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4);
  ihdr[8] = 8; ihdr[9] = 6; ihdr[10] = 0; ihdr[11] = 0; ihdr[12] = 0;
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', ihdr),
    chunk('IDAT', deflateSync(raw)), chunk('IEND', Buffer.alloc(0))]);
};

// A picture with structure in every channel, so a filter that is applied wrongly cannot decode to the same bytes.
const picture = (w, h, seed = 1) => {
  const out = Buffer.alloc(w * h * 4);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const o = (y * w + x) * 4;
    out[o] = (x * 7 + y * seed) & 0xff;
    out[o + 1] = (x * x + 3 * y) & 0xff;
    out[o + 2] = ((x ^ y) * 13 + seed) & 0xff;
    out[o + 3] = 255;
  }
  return out;
};

test('the same pixels, encoded with each row filter, decode to the same picture and compare the same', () => {
  const w = 37, h = 23, rgba = picture(w, h);
  const a = encodePng(w, h, rgba, [0]);
  const b = encodePng(w, h, rgba, [4, 3, 2, 1, 0]);
  assert.notDeepEqual(a, b, 'the two PNG files really differ');
  assert.deepEqual(readPng(b).rgba, rgba, 'a filter is undone exactly');
  assert.deepEqual(comparePng(a, b), { same: true, differing: 0 });
});

test('one channel of one pixel off by sixteen is a change, counted as one pixel - no tolerance on count', () => {
  const w = 40, h = 30, rgba = picture(w, h);
  const changed = Buffer.from(rgba);
  changed[(12 * w + 7) * 4 + 2] ^= 16;
  assert.deepEqual(comparePng(encodePng(w, h, rgba), encodePng(w, h, changed)), { same: false, differing: 1 });
  assert.equal(largestStep(encodePng(w, h, rgba), encodePng(w, h, changed)), 16);
});

test('a block of one colour that changed is a change, counted by its pixels', () => {
  const w = 64, h = 48, before = Buffer.alloc(w * h * 4, 255), after = Buffer.from(before);
  for (let y = 10; y < 13; y++) for (let x = 20; x < 23; x++) {
    const o = (y * w + x) * 4; after[o] = 0x22; after[o + 1] = 0x66; after[o + 2] = 0xaa;
  }
  assert.deepEqual(comparePng(encodePng(w, h, before), encodePng(w, h, after)), { same: false, differing: 9 });
});

// THE COLOUR STEP: a channel may differ by up to CHANNEL_TOLERANCE (8 of 255, a step nobody sees); a pixel whose largest
// channel step is above it is a change, and one such pixel is still one. Counts and areas are never tolerated.
test('a colour step of 8 in one channel is the same; a step of 9 is a change, even on one pixel', () => {
  const w = 30, h = 20, before = Buffer.alloc(w * h * 4, 200), eight = Buffer.from(before), nine = Buffer.from(before);
  eight[(5 * w + 5) * 4 + 1] = 208; // one pixel, green 200 -> 208
  nine[(5 * w + 5) * 4 + 1] = 209;
  assert.equal(comparePng(encodePng(w, h, before), encodePng(w, h, eight)).same, true, 'a step of 8 is not a change');
  assert.deepEqual(comparePng(encodePng(w, h, before), encodePng(w, h, nine)), { same: false, differing: 1 }, 'a step of 9 is one change');
});

test('pictures of different sizes are a change, not a comparison of their overlap', () => {
  const a = encodePng(10, 10, picture(10, 10)), b = encodePng(10, 11, picture(10, 11));
  assert.equal(comparePng(a, b).same, false);
  assert.match(comparePng(a, b).why, /size/);
});

test('bytes that are not a PNG, or a PNG this reader does not decode, cannot be compared', () => {
  const good = encodePng(4, 4, picture(4, 4));
  assert.throws(() => comparePng(Buffer.from('not a picture'), good), PixelError);
  const sixteen = Buffer.from(good);
  sixteen[24] = 16; // bit depth 16 in IHDR (the CRC is not checked here)
  assert.throws(() => comparePng(sixteen, good), PixelError);
});

test('a pair that cannot be compared is failed, with why - never same, and never a throw to the caller', () => {
  const good = encodePng(4, 4, picture(4, 4));
  const failed = comparePicture(Buffer.from('not a picture'), good);
  assert.equal(failed.state, 'failed');
  assert.match(failed.why, /not a PNG/);
  assert.deepEqual(comparePicture(good, good), { state: 'same', differing: 0 });
  assert.equal(comparePicture(good, encodePng(4, 4, picture(4, 4, 9))).state, 'changed');
});

// THE WORDS KEEP EACH TIME'S VALUE (b280, round 2): a clock, a running timer and an age are compared by what they show, not by
// their kind. A time that differs between before and control moves by itself and is not compared; a time that agrees there and
// differs after is a change of words, unless it is an age or a timer that moved no further than the time between the two
// pictures (pixels.mjs says why). The words are read as pageWords reads them.
const wordsOf = (text) => pageWords(text, []);
const timed = (png, text, at) => ({ png, words: wordsOf(text), page: at });
test('a timer that went from 1m 30s to 5m 00s is a change of words, named with its line', () => {
  const pic = stepped([], 0), look = timed(pic, 'Timeout 1m 30s');
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, timed(pic, 'Timeout 1m 30s', 0), timed(pic, 'Timeout 5m 00s', 30000), [look, look]);
  assert.equal(v.state, 'unjudged');
  assert.equal(v.cause, 'words');
  assert.equal(v.words.line, 'Timeout 5m 00s');
});
test('a time of day that went from 02:00 to 14:00 is a change of words, named with its line', () => {
  const pic = stepped([], 0), look = timed(pic, 'Backup at 02:00');
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, timed(pic, 'Backup at 02:00', 0), timed(pic, 'Backup at 14:00', 30000), [look, look]);
  assert.equal(v.cause, 'words');
  assert.equal(v.words.line, 'Backup at 14:00');
});
test('a time that differs between before and control moves by itself and is not compared, however far it moves', () => {
  const pic = stepped([], 0);
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, timed(pic, 'Updated 12:36:02', 0), timed(pic, 'Updated 12:41:09', 300000),
    [timed(pic, 'Updated 12:36:05', 0), timed(pic, 'Updated 12:36:05', 0)]);
  assert.equal(v.state, 'same');
});
test('an age that grew one minute in the few seconds between two pictures is not a change', () => {
  const pic = stepped([], 0), look = timed(pic, 'Synced 3 min ago');
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, timed(pic, 'Synced 3 min ago', 0), timed(pic, 'Synced 4 min ago', 4000), [look, look]);
  assert.equal(v.state, 'same');
});
test('an age that grew by more than the time between the two pictures is a change of words', () => {
  const pic = stepped([], 0), look = timed(pic, 'Synced 3 min ago');
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, timed(pic, 'Synced 3 min ago', 0), timed(pic, 'Synced 9 min ago', 4000), [look, look]);
  assert.equal(v.cause, 'words');
  assert.equal(v.words.line, 'Synced 9 min ago');
});
test('the time between the two pictures decides: 8 s to 1 min is a change in ten seconds, not in a minute', () => {
  const pic = stepped([], 0), look = timed(pic, 'Synced 8 s ago');
  assert.equal(judgeAgainstControl({ state: 'changed', differing: 0 }, timed(pic, 'Synced 8 s ago', 0), timed(pic, 'Synced 1 min ago', 10000), [look, look]).cause, 'words');
  assert.equal(judgeAgainstControl({ state: 'changed', differing: 0 }, timed(pic, 'Synced 8 s ago', 0), timed(pic, 'Synced 1 min ago', 60000), [look, look]).state, 'same');
});
test('a page whose pictures and words are unchanged, its times too, is the same', () => {
  const pic = stepped([], 0), text = 'Backup at 02:00\nSynced 3 min ago\nUpdated 12:36:02';
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, timed(pic, text, 0), timed(pic, text, 4000), [timed(pic, text, 0), timed(pic, text, 0)]);
  assert.equal(v.state, 'same');
});
test('the page words keep each time as its value: a timer or a clock that changed is not the same words', () => {
  assert.notEqual(wordsOf('Timeout 1m 30s'), wordsOf('Timeout 5m 00s'));
  assert.notEqual(wordsOf('Backup at 02:00'), wordsOf('Backup at 14:00'));
});

// THE REVIEW OF 14da6129a (b280, round 3): a time is judged time by time; the gap is the page's own time between the two reads
// (`page`, read with the words), not the real time between the shots; m:ss counters and midnight wraps are not 12:00 clocks.
// `at` is the real stamp the first judgement read: the reviewer's cases are the ones where the two differ.
const timedAt = (png, text, page, real = page) => ({ png, words: wordsOf(text), page, at: real });
test('a line whose clock moved by itself in the control is skipped time by time: its timer is still compared', () => {
  const pic = stepped([], 0);
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, timedAt(pic, 'Run 12:36:02 timeout 1m 30s', 0), timedAt(pic, 'Run 12:36:04 timeout 5m 00s', 30000),
    [timedAt(pic, 'Run 12:36:05 timeout 1m 30s', 0), timedAt(pic, 'Run 12:36:05 timeout 1m 30s', 0)]);
  assert.equal(v.cause, 'words');
  assert.equal(v.words.line, 'Run 12:36:04 timeout 5m 00s');
});
test("a static timer that changed is named at the page's own gap, not at the real time between the shots", () => {
  const pic = stepped([], 0), look = timedAt(pic, 'Timeout 1m 30s', 0);
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, timedAt(pic, 'Timeout 1m 30s', 0, 0), timedAt(pic, 'Timeout 2m 00s', 4000, 60000), [look, look]);
  assert.equal(v.cause, 'words');
  assert.equal(v.words.line, 'Timeout 2m 00s');
});
test("a static 02:00 that became 02:02 is named at the page's own gap of 4 s, though the real gap was 90 s", () => {
  const pic = stepped([], 0), look = timedAt(pic, 'Backup at 02:00', 0);
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, timedAt(pic, 'Backup at 02:00', 0, 0), timedAt(pic, 'Backup at 02:02', 4000, 90000), [look, look]);
  assert.equal(v.cause, 'words');
  assert.equal(v.words.line, 'Backup at 02:02');
});
test("an m:ss countdown is not a clock: '0:02' that reads '0:07' in five seconds, control still '0:02', is the same", () => {
  const pic = stepped([], 0), look = timedAt(pic, '0:02', 0);
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, timedAt(pic, '0:02', 0, 0), timedAt(pic, '0:07', 5000, 60000), [look, look]);
  assert.equal(v.state, 'same');
});
test('a clock wraps at midnight and nowhere else: 23:59:59 to 00:00:01 and 11:59 pm to 12:00 am are the same, 02:00 to 14:00 and 2:00 am to 2:00 pm are not', () => {
  const pic = stepped([], 0);
  const judge = (x, y) => judgeAgainstControl({ state: 'changed', differing: 0 }, timedAt(pic, x, 0, 0), timedAt(pic, y, 5000, 60000), [timedAt(pic, x, 0), timedAt(pic, x, 0)]);
  assert.equal(judge('Ends 23:59:59', 'Ends 00:00:01').state, 'same');
  assert.equal(judge('Ends 23:59', 'Ends 00:00').state, 'same');
  assert.equal(judge('Ends 11:59 pm', 'Ends 12:00 am').state, 'same');
  assert.equal(judge('Backup at 02:00', 'Backup at 14:00').cause, 'words');
  assert.equal(judge('Backup at 2:00 am', 'Backup at 2:00 pm').cause, 'words');
  assert.equal(judge('Backup at 2:00 pm', 'Backup at 2:00 am').cause, 'words');
});

// THE TIME RULES: a clock, a running timer, an age or an updated time is one fixed text of its kind, wherever it is. A
// number that is not a time (a count, a price, a version, a load, a period) is left as it is.
test('a clock that moved, an age that grew a digit and a duration in a sentence are the same text once masked', () => {
  assert.equal(maskText('Updated 03:13:19.'), maskText('Updated 03:13:21.'));
  assert.equal(maskText('00:02:12'), maskText('00:10:45'));
  assert.equal(maskText('Synced 8 s ago'), maskText('Synced 18 s ago'));
  assert.equal(maskText('as of 2 min ago'), maskText('as of 12 min ago'));
  assert.equal(maskText('25 min'), maskText('2 min'));
  assert.equal(maskText('Oldest: 24 h'), maskText('Oldest: 25 h'));
  assert.equal(maskText('Running 1h 25m'), maskText('Running 2h 03m'));
  assert.equal(maskText('26 Dec 07:57'), maskText('26 Dec 08:01'));
});

// A clock that ends a label's phrase: "Since you last looked, 12:36:02: 4 new" is the Activity page's marker; the clock is
// followed by a colon and a space, so it is still a clock.
test('a clock followed by a colon and a space is still a clock', () => {
  assert.equal(maskText('Since you last looked, 12:36:02: 4 new'), maskText('Since you last looked, 12:36:05: 4 new'));
  assert.equal(maskText('Updated 12:36:02.'), maskText('Updated 12:36:05.'));
});

test('a count, a price, a version, a load or a period is not a time and stays', () => {
  assert.notEqual(maskText('Agents 4'), maskText('Agents 5'));
  assert.equal(maskText('9 of 50'), '9 of 50');
  assert.equal(maskText('$12:50'), '$12:50');
  assert.equal(maskText('v1.2.3'), 'v1.2.3');
  assert.equal(maskText('load 1.5 · 8 cores'), 'load 1.5 · 8 cores');
  assert.equal(maskText('1 unsafe miss in 90 days'), '1 unsafe miss in 90 days');
  assert.notEqual(maskText('1 unsafe miss in 60 days'), maskText('1 unsafe miss in 90 days'));
});

test('a word that changed is a change: the masking never touches words', () => {
  assert.notEqual(maskText('Agents'), maskText('Tasks'));
  assert.notEqual(maskText('Ready 3 · Updated 00:02:12'), maskText('Done 3 · Updated 00:02:12'));
});

test('masking is idempotent: a page the observer masks again reads the same', () => {
  for (const s of ['Updated 03:13:19.', '8 s ago', '25 min', 'Oldest: 24 h', '1h 25m', 'just now', 'plain words']) {
    assert.equal(maskText(maskText(s)), maskText(s), s);
  }
});

// THE SECOND LOOK (the page's words): the masked picture of a cell that says "5 min" and of one that says "5 h" or "30 min" is
// the same. The words can tell them apart, and the words round a time, and a time where there was none. A time keeps its value
// in the words, so a unit that changed is a difference of words here (whether a time counts is judged, not read here).
test('a time that changed in kind is a change of words, even where its masked picture is the same', () => {
  assert.notEqual(maskText('a run may take 5 min'), maskText('a run may take 5 h'), 'a duration in prose keeps its unit');
  assert.notEqual(wordsOf('a run may take 5 min'), wordsOf('a run may take 5 h'), 'another unit');
  assert.notEqual(wordsOf('a run may take 5 min'), wordsOf('a run may take 5 days'), 'another unit');
  assert.notEqual(wordsOf('a run may take 5 min'), wordsOf('a run may take 5 min, then rerun'), 'another sentence round it');
  assert.notEqual(wordsOf('Oldest'), wordsOf('Oldest 5 min'), 'a time where there was none');
  assert.notEqual(wordsOf('Synced 8 s ago'), wordsOf('Synced 8 min ago'), 'an age in another unit');
});

// THE DURATIONS IN PROSE (the owner's rule): a duration is masked only as an age or a running timer - beside a word that says
// so (ago, old, since, for, as of, updated, elapsed, left), or with no other word in its text. With other words its value
// stays, so the pictures compare it: a difference is a change.
test('a duration in a sentence without an age word keeps its value: 5 to 9 min and 30 to 60 s are changes', () => {
  assert.notEqual(maskText('a run may take 5 min'), maskText('a run may take 9 min'));
  assert.notEqual(maskText('waits up to 30 s'), maskText('waits up to 60 s'));
  assert.notEqual(maskText('Every 5 min'), maskText('Every 30 min'), 'a period in a short label');
  assert.notEqual(maskText('Wait 10 seconds'), maskText('Wait 20 seconds'));
  assert.notEqual(maskText('5 m'), maskText('6 m'), 'five of something');
  assert.notEqual(wordsOf('a run may take 5 min'), wordsOf('a run may take 9 min'));
});

test('a duration that is an age, or alone in a row meta line, is masked: 25 to 26 min, 2 to 3 min as of, Oldest 24 to 25 h', () => {
  assert.equal(maskText('25 min'), maskText('26 min'), 'a row meta line');
  assert.equal(maskText(' · 25 min · '), maskText(' · 26 min · '), 'and its separators');
  assert.equal(maskText('5m'), maskText('6m'), "the rail's short age");
  assert.equal(maskText('as of 2 h'), maskText('as of 3 h'));
  assert.equal(maskText('as of 2 min ago'), maskText('as of 3 min ago'), 'an age');
  assert.equal(maskText('Oldest: 24 h'), maskText('Oldest: 25 h'), 'an age label');
});

test("a duration's value is kept in the words, also where the mask covers it: a setting that changed is never equal", () => {
  assert.notEqual(wordsOf('5 min'), wordsOf('30 min'), 'a cell with a setting');
  assert.notEqual(wordsOf('Kept for 5 min'), wordsOf('Kept for 30 min'));
  const pic = stepped([], 0);
  const v = judgeAgainstControl({ state: 'changed', differing: 0 }, { png: pic, words: 'Timeout\n5 min' }, { png: pic, words: 'Timeout\n30 min' }, [{ png: pic, words: 'Timeout\n5 min' }, { png: pic, words: 'Timeout\n5 min' }]);
  assert.equal(v.cause, 'numbers');
  assert.equal(v.numbers.line, '30 min');
});

// A clock, a running timer or an age that moved no further than the time between the two pictures is no difference of the words:
// its value is kept, so the words differ as text, and wordsDiffer says they are the same beyond the page's own motion.
test('a clock, a running timer or an age whose value moved within the time between the pictures is no difference of the words', () => {
  const same = (x, y, gap) => !wordsDiffer({ words: wordsOf(x) }, { words: wordsOf(y) }, gap);
  assert.equal(same('Updated 12:36:02', 'Updated 12:36:09', 10), true, 'a clock');
  assert.equal(same('Synced 8 s ago', 'Synced 18 s ago', 10), true, 'an age');
  assert.equal(same('as of 2 min ago', 'as of 3 min ago', 60), true, 'an age in minutes');
  assert.equal(same('Running 1h 25m', 'Running 1h 26m', 60), true, 'a running timer');
  assert.equal(same('Synced 8 s ago', 'Synced 18 s ago', 5), false, 'more than the time between the pictures is a difference');
  assert.equal(same('Agents 4 · updated 00:02:12', 'Agents 5 · updated 00:02:12', 60), false, 'a count is a word of the page, not a time');
});
test('a time is read as its value and unit, and its line as its words with each time as its kind', () => {
  assert.deepEqual(timesOf('Timeout 1m 30s').times, [{ kind: 'timer', value: 90, unit: 1 }]);
  assert.equal(timesOf('Timeout 1m 30s').skeleton, 'Timeout ⟨timer⟩');
  assert.deepEqual(timesOf('Synced 3 min ago').times, [{ kind: 'age', value: 180, unit: 60 }]);
  assert.deepEqual(timesOf('Backup at 14:00').times, [{ kind: 'clock', value: 50400, unit: 60 }]);
  assert.deepEqual(timesOf('0:02').times, [{ kind: 'clock', value: 120, unit: 60, alt: { value: 2, unit: 1 } }], 'a counter in m:ss rides along');
  assert.deepEqual(timesOf('Ends 11:59 pm').times, [{ kind: 'clock', value: 86340, unit: 60 }], 'pm is the later half of the day');
  assert.deepEqual(timesOf('Synced 1.5 h ago').times, [{ kind: 'age', value: 5400, unit: 360 }]);
  assert.equal(timesOf('a run may take 5 min').skeleton, 'a run may take 5 min', 'a duration is not a time here');
});

// #893's risk page read "Changed" on 27 December for one blank line more in its text, with no pixel different.
test('a blank line or a wider gap is not a word of the page; a line of words is', () => {
  const before = pageWords('Risk\n\nCalls\t14\nUpdated 00:02:12.', []);
  assert.equal(pageWords('Risk\n\n\nCalls  14 \n \nUpdated 00:02:12.', []), before);
  assert.notEqual(pageWords('Risk\n\nCalls 14\nMisses\nUpdated 00:02:12.', []), before);
  assert.equal(pageWords('from http://127.0.0.1:1\n', ['http://127.0.0.1:1']), pageWords('from http://127.0.0.1:2', ['http://127.0.0.1:2']));
});

// THE RAIL'S SETTLE: the rail's counts (samples of its text, at each time in ms) have held for the whole window, with no
// question mark. A count that answers late, or that moves, has not settled.
test('the rail has settled when its counts have held for the whole window and show no question mark', () => {
  const held = [{ at: 0, text: 'Pull requests 0' }, { at: 2000, text: 'Pull requests 2' }, { at: 6000, text: 'Pull requests 2' }, { at: 6500, text: 'Pull requests 2' }];
  assert.equal(railSettled(held.slice(0, 2), 4500), false, 'a count that changed at 2 s has not held yet');
  assert.equal(railSettled(held, 4500), true, 'held from 2 s to 6.5 s is a settled 4.5 s window');
  assert.equal(railSettled([{ at: 0, text: 'Pull requests 2' }, { at: 4000, text: 'Pull requests 2' }], 4500), false, 'less than the window');
  assert.equal(railSettled([{ at: 0, text: 'Pull requests ?' }, { at: 5000, text: 'Pull requests ?' }], 4500), false, 'a question mark is not a count');
  assert.equal(railSettled([], 4500), false, 'no samples yet');
});
