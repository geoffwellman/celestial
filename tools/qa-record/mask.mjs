// THE COMPARING PICTURES' MASK (tools/qa-record/record.mjs takes them; lib/qa-record.sh says what the verdict means).
// A page's clock, running timer, age and 'updated' time are one fixed text of their kind, so a longer number does not move
// the layout and a page drawn an instant later is the same picture. Only text that is such a time is changed: the whole
// of a text node that is one, or the time inside a sentence. A count, a price, a version, a load or a period is not a time
// and stays, and so does every word; a whole element is never replaced, only the matched characters of its text.
// Motion is stopped too: CSS animations and transitions, Web Animations, SVG animation and video are held still.
//
// The rules are data: the page runs the same list (PAGE_MASK receives it as JSON), so a rule tested here is the rule the
// page runs. Each rule's output is a fixed point of the rules, so a page the observer masks again reads the same.

// [pattern, flags, replacement, kind]. Replacement "$1" and "$2" keep a whole text node's surrounding spaces. The kind is what
// the second look (kindText) keeps of a match: a clock, a timer, 'now', or an age with its unit, never its value. A duration
// (dur, durctx) it keeps whole: "Every 5 min" may be a setting.
export const RULES = [
  // a clock: 9:05, 00:02:12, 03:13:19.123, 10:30 am
  ['(?<![\\w$.:/-])\\d{1,2}:[0-5]\\d(?::[0-5]\\d(?:\\.\\d+)?)?(?:\\s?[ap]m)?(?![\\w/-]|:\\d)', 'gi', '00:00:00', 'clock'],
  // a running timer written 1h 25m, 2h 03m 10s or 2m 03s
  ['(?<![\\w$.:/-])\\d+h\\s?\\d{1,2}m(?:\\s?\\d{1,2}s)?(?!\\w)|(?<![\\w$.:/-])\\d{1,2}m\\s?\\d{1,2}s(?!\\w)', 'g', '00:00:00', 'timer'],
  // an age: 8 s ago, as of 2 min ago, 1.5 h ago
  ['(?<![\\w.])\\d+(?:[.,]\\d+)?\\s?(?:ms|s|secs?|seconds?|m|mins?|minutes?|h|hrs?|hours?|d|days?|w|weeks?)\\s+ago(?!\\w)', 'gi', '0 min ago', 'age'],
  ['(?<!\\w)just now(?!\\w)', 'gi', '0 min ago', 'now'],
  // a duration that is the whole of its text node: 25 min, 8 s, and the rail's 5m (5 m with a space is five of something)
  ['^(\\s*)(?:\\d+m|\\d+(?:\\.\\d+)?\\s?(?:ms|s|secs?|seconds?|mins?|minutes?|h|hrs?|hours?|d|days?))(\\s*)$', '', '$10 min$2', 'dur'],
  // a duration in a sentence, in the units an age uses (hours, minutes, seconds): Oldest: 24 h
  ['(?<![\\w$.:/-])\\d+(?:\\.\\d+)?\\s?(?:h|hrs?|hours?|mins?|minutes?|secs?|seconds?)(?!\\w)', 'gi', '0 min', 'durctx'],
];

// A duration in prose (kind 'durctx') is masked only as an age or a running timer: beside a word that says so (ago, old,
// since, for, as of, updated, elapsed, left, within three words), or with no other word in its text. Otherwise its value stays,
// and the pictures compare it: "Every 5 min" is a period. RUNS IN THE PAGE too (PAGE_MASK receives it as source), so it names
// no module value.
export const maskableDuration = (text, start, end) => {
  const CONTEXT = /^(?:ago|old\w*|since|for|updated|elapsed|left)[:,.;]?$/i;
  const words = (s) => s.split(/\s+/).filter((w) => /[\p{L}\p{N}]/u.test(w));
  const before = words(text.slice(0, start)), after = words(text.slice(end));
  if (before.length + after.length === 0 || /\bas of\s*$/i.test(text.slice(0, start))) return true;
  return [...before.slice(-3), ...after.slice(0, 3)].some((w) => CONTEXT.test(w));
};

// The rules applied to one string, in order.
export const maskText = (s) => {
  let t = s;
  for (const [pattern, flags, to, kind] of RULES) {
    const src = t;
    t = src.replace(new RegExp(pattern, flags), kind === 'durctx'
      ? (m, ...a) => (maskableDuration(src, a[a.length - 2], a[a.length - 2] + m.length) ? to : m)
      : to);
  }
  return t;
};

// The second look: the page's words with each time that can only be one taken to its kind. A clock is a clock, a timer a timer,
// and an age keeps its unit (8 s ago and 8 min ago differ; 8 s ago and 18 s ago do not). A duration stays as it is written,
// also where the mask covers it in the picture: "5 min" that became "30 min" may be a setting, so it is never called equal
// here, and the control says whether it moves by itself. It runs on the page's text before the mask.
const UNITS = {
  ms: 'ms', s: 's', sec: 's', secs: 's', second: 's', seconds: 's', m: 'min', min: 'min', mins: 'min', minute: 'min',
  minutes: 'min', h: 'h', hr: 'h', hrs: 'h', hour: 'h', hours: 'h', d: 'd', day: 'd', days: 'd', w: 'w', week: 'w', weeks: 'w',
};
const unitOf = (match) => {
  const words = match.toLowerCase().match(/[a-z]+/g).filter((w) => w !== 'ago');
  return UNITS[words[0]] ?? words[0];
};
export const kindText = (s) => RULES.filter(([, , , kind]) => kind !== 'dur' && kind !== 'durctx')
  .reduce((t, [pattern, flags, , kind]) => t.replace(new RegExp(pattern, flags), (m) => (kind === 'age' ? `⟨age:${unitOf(m)}⟩` : `⟨${kind}⟩`)), s);

// THE RECORDER'S OWN STRINGS: its data folders, and each side's host and port. Each one reads as the same fixed text, in the
// page's text and in its picture. Nothing else is replaced by pattern.
export const LITERAL_TEXT = '⟦here⟧';
export const replaceLiterals = (text, literals) => {
  const longest = [...literals].filter(Boolean).sort((a, b) => b.length - a.length);
  return longest.reduce((t, lit) => t.split(lit).join(LITERAL_TEXT), text);
};

// THE PAGE'S WORDS for the second look: its text as the browser reads it out, the recorder's own strings and each time taken to
// its kind, a line at a time. The spacing is the layout's, not a word: a blank line more or a wider gap is no change of words
// (the picture sees it where it shows).
export const pageWords = (text, literals) => kindText(replaceLiterals(text, literals)).split('\n')
  .map((line) => line.replace(/\s+/g, ' ').trim()).filter(Boolean).join('\n');
// The same literals as page-mask rules (escaped, so a dot or a slash is itself), for PAGE_MASK.
export const literalRules = (literals) => [...literals].filter(Boolean)
  .sort((a, b) => b.length - a.length)
  .map((lit) => [lit.replace(/[.*+?^${}()|[\]\\/]/g, '\\$&'), 'g', LITERAL_TEXT, 'lit']);

// The rail has settled: its counts (samples { at, text }, in ms) have held the same text for the whole window, with no question
// mark (a question mark is a count the screen has not read yet). Until then the rail is still answering.
export const railSettled = (samples, windowMs) => {
  if (samples.length === 0) return false;
  const last = samples[samples.length - 1];
  if (/(?:^|\s)\?(?=\s|$)/.test(last.text)) return false;
  let first = samples.length - 1;
  while (first > 0 && samples[first - 1].text === last.text) first--;
  return last.at - samples[first].at >= windowMs;
};

// RUNS IN THE PAGE (a Runtime.evaluate expression: record.mjs stringifies it with the rules as its argument). It masks the
// text of the document, keeps masking whatever the page writes next (its clock keeps running), and holds the motion still.
// It returns true, or throws when the page cannot be masked. It uses only the page's own globals.
export const PAGE_MASK = (rules, maskable) => {
  const R = rules.map(([pattern, flags, to, kind]) => [new RegExp(pattern, flags), to, kind]);
  const mask = (s) => {
    let t = s;
    for (const [re, to, kind] of R) {
      const src = t;
      t = src.replace(re, kind === 'durctx' ? (m, ...a) => (maskable(src, a[a.length - 2], a[a.length - 2] + m.length) ? to : m) : to);
    }
    return t;
  };
  const SKIP = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'TEXTAREA', 'INPUT', 'SELECT', 'OPTION']);
  const fixNode = (node) => {
    if (node.nodeType !== Node.TEXT_NODE) return;
    const parent = node.parentElement;
    if (!parent || SKIP.has(parent.tagName)) return;
    const t = mask(node.data);
    if (t !== node.data) node.data = t;
  };
  const fixTree = (root) => {
    if (root.nodeType === Node.TEXT_NODE) { fixNode(root); return; }
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    for (let n = walker.nextNode(); n; n = walker.nextNode()) fixNode(n);
  };
  let style = document.getElementById('cel-qa-still');
  if (!style) {
    style = document.createElement('style');
    style.id = 'cel-qa-still';
    (document.head || document.documentElement).appendChild(style);
  }
  style.textContent = '*,*::before,*::after{animation:none!important;transition:none!important;caret-color:transparent!important}';
  for (const a of document.getAnimations()) a.cancel();
  for (const v of document.querySelectorAll('video')) v.pause();
  for (const s of document.querySelectorAll('svg')) if (typeof s.pauseAnimations === 'function') s.pauseAnimations();
  if (!window.__celQaMask) {
    window.__celQaMask = new MutationObserver((records) => {
      for (const r of records) {
        if (r.type === 'characterData') fixNode(r.target);
        else for (const n of r.addedNodes) fixTree(n);
      }
    });
    window.__celQaMask.observe(document, { subtree: true, childList: true, characterData: true });
  }
  if (!document.body) throw new Error('the page has no body to mask');
  fixTree(document.body);
  return true;
};
