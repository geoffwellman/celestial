// Contrast on a page as a person sees it, read in a real browser from the
// colors it paints (a 1px canvas resolves oklch, light-dark() and alpha), each
// against what is painted behind it: the stack under the point, so a tint, an
// overlay or a sliding indicator counts, and opacity is applied.
//
//   text      every visible text (placeholders too) against what is behind
//             it, 4.5:1; text in a disabled control is exempt (WCAG 1.4.3)
//   edges     a control's box against what is around it, 3:1 (WCAG 1.4.11):
//             a text field, select, radio, checkbox or switch always (its
//             box is what shows it is one), and a button whenever it draws
//             a box (all four borders, or a fill of its own); a tab, an
//             option or a segment is told by its text, and its state below
//   focus     each focusable element focused from the keyboard (keyboardMode
//             first): its outline,
//             ring or changed border against what is around it, 3:1; none
//             visible is a failure
//   states    each selected, checked, pressed or current element against a
//             sibling without it: a fill change, a full outline (its own or a
//             painted indicator's), a bar its sibling lacks, a checked mark,
//             each 3:1, or a weight change of 200
//   graphics  a meter's indicator against its track and a drawn line against
//             what is behind it, 3:1 (WCAG 1.4.11)
//
// measure(ev, { scope }) runs it in the page through `ev` (a Runtime.evaluate
// returning the value) over `scope` (a selector, the whole body by default)
// and gives, per kind, how many were measured, the lowest ratio and where,
// and every failure. Measure with the page's whole height in the viewport: a
// point outside it hits nothing.
export const TEXT = 4.5;
export const NON_TEXT = 3;

function inPage({ scope, text, nonText }) {
  const root = (scope && document.querySelector(scope)) || document.body;
  const ctx = document.createElement('canvas').getContext('2d', { willReadFrequently: true });
  const rgba = (css) => {
    ctx.clearRect(0, 0, 1, 1); ctx.fillStyle = 'rgba(0, 0, 0, 0)'; ctx.fillStyle = css; ctx.fillRect(0, 0, 1, 1);
    const d = ctx.getImageData(0, 0, 1, 1).data;
    return [d[0], d[1], d[2], d[3] / 255];
  };
  const over = (t, b) => [0, 1, 2].map((i) => t[i] * t[3] + b[i] * (1 - t[3])).concat(1);
  const lum = (c) => {
    const [r, g, b] = c.slice(0, 3).map((x) => { x /= 255; return x <= 0.04045 ? x / 12.92 : ((x + 0.055) / 1.055) ** 2.4; });
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  };
  const ratio = (a, b) => { const x = lum(a), y = lum(b); return Math.round(((Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05)) * 100) / 100; };
  const css = (c) => `rgb(${c.slice(0, 3).map(Math.round).join(' ')})`;
  const opacity = (el) => { let o = 1; for (let e = el; e instanceof Element; e = e.parentElement) o *= +getComputedStyle(e).opacity; return o; };
  const faded = (c, el) => [c[0], c[1], c[2], c[3] * opacity(el)];
  const name = (el) => {
    const label = el.getAttribute('aria-label') || el.textContent.trim().replace(/\s+/g, ' ');
    return `${el.getAttribute('data-slot') || el.getAttribute('role') || el.tagName.toLowerCase()}${el.className && typeof el.className === 'string' ? '.' + el.className.split(' ')[0] : ''} "${label.slice(0, 40)}"`;
  };
  // elementsFromPoint skips pointer-events: none (an indicator, a backdrop)
  const unblock = document.createElement('style');
  unblock.textContent = '* { pointer-events: auto !important }';
  document.head.append(unblock);
  const base = (() => { const p = document.createElement('div'); p.style.background = 'Canvas'; document.body.append(p); const c = rgba(getComputedStyle(p).backgroundColor); p.remove(); return c; })();
  // the color painted under `el` at (x, y): el's own fill when `self`, and
  // whatever lies below it in the stack
  const behind = (el, x, y, self) => {
    const stack = document.elementsFromPoint(x, y);
    const i = stack.indexOf(el);
    if (i < 0) return null;
    let c = base;
    for (const layer of stack.slice(self ? i : i + 1).reverse()) {
      const b = rgba(getComputedStyle(layer).backgroundColor);
      if (b[3] > 0) c = over(faded(b, layer), c);
    }
    return c;
  };
  // the centre of its first box: a link that wraps onto two lines has nothing of its own at its bounding box's centre
  const center = (el) => {
    const r = [...el.getClientRects()].find((q) => q.width > 1 && q.height > 1) ?? el.getBoundingClientRect();
    return [r.left + r.width / 2, r.top + r.height / 2];
  };
  // drawn, and on the page: a skip link parked above it until focused is not
  const seen = (el) => {
    if (!el.checkVisibility({ opacityProperty: true, visibilityProperty: true }) || el.closest('.vh, [hidden]')) return false;
    const r = el.getBoundingClientRect();
    return r.width >= 2 && r.height >= 2 && r.bottom + scrollY > 0 && r.right + scrollX > 0;
  };
  // bring an element inside a scrolled panel into view before reading it
  const reach = (el, at) => {
    let p = at();
    if (behind(el, ...p, true)) return p;
    el.scrollIntoView({ block: 'center', inline: 'center' });
    p = at();
    return behind(el, ...p, true) ? p : null;
  };
  const exempt = (el) => el.closest(':disabled, [aria-disabled=true], [data-disabled]');
  // a full box: all four borders, or an outline drawn while not focused
  const box = (el) => {
    const s = getComputedStyle(el);
    const sides = ['Top', 'Right', 'Bottom', 'Left'];
    const border = rgba(s.borderTopColor), outline = rgba(s.outlineColor);
    if (border[3] > 0 && sides.every((k) => parseFloat(s[`border${k}Width`]) >= 1 && !/none|hidden/.test(s[`border${k}Style`]))) return border;
    if (outline[3] > 0 && s.outlineStyle !== 'none' && parseFloat(s.outlineWidth) >= 1) return outline;
    return null;
  };
  // the side borders 2px or wider (a tab's underline): their colors
  const bars = (el) => {
    const s = getComputedStyle(el);
    return ['Top', 'Right', 'Bottom', 'Left'].filter((k) => parseFloat(s[`border${k}Width`]) >= 2 && !/none|hidden/.test(s[`border${k}Style`]))
      .map((k) => [k, rgba(s[`border${k}Color`])]).filter(([, c]) => c[3] > 0);
  };
  const kinds = {};
  const kind = (k) => (kinds[k] ??= { n: 0, low: 99, where: '', fails: [] });
  const record = (k, el, r, ok, extra = {}) => {
    const o = kind(k);
    o.n += 1;
    if (r < o.low) { o.low = r; o.where = name(el); }
    if (!ok) o.fails.push({ where: name(el), ratio: r, ...extra });
  };
  const unseen = [];

  // text
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, { acceptNode: (n) => (n.data.trim() ? 1 : 3) });
  const done = new Set();
  for (let n; (n = walker.nextNode());) {
    const el = n.parentElement;
    if (!el || done.has(el) || el.closest('svg, script, style, template, textarea') || exempt(el) || !seen(el)) continue;
    done.add(el);
    // a point the element draws: the first line's part inside the element's own box, so text cut with an ellipsis
    // (styles.css, Home rows) is measured where it shows, and nothing beyond the cut counts as seen
    const at = () => {
      const range = document.createRange(); range.selectNodeContents(n);
      const box = el.getBoundingClientRect();
      const r = [...range.getClientRects()].map((q) => ({ l: Math.max(q.left, box.left), r: Math.min(q.right, box.right), t: Math.max(q.top, box.top), b: Math.min(q.bottom, box.bottom) }))
        .find((q) => q.r - q.l > 1 && q.b - q.t > 1);
      return r ? [(r.l + r.r) / 2, (r.t + r.b) / 2] : [-1, -1];
    };
    const p = reach(el, at);
    if (!p) { unseen.push(name(el)); continue; }
    const bg = behind(el, ...p, true);
    const fg = over(faded(rgba(getComputedStyle(el).color), el), bg);
    const r = ratio(fg, bg);
    record('text', el, r, r >= text, { text: n.data.trim().slice(0, 60), fg: css(fg), bg: css(bg) });
  }
  // what a field holds, or its placeholder while empty
  for (const el of root.querySelectorAll('input:not([type=hidden], [aria-hidden=true]), textarea')) {
    if ((!el.value && !el.placeholder) || exempt(el) || !seen(el)) continue;
    const p = reach(el, () => center(el));
    if (!p) { unseen.push(name(el)); continue; }
    const bg = behind(el, ...p, true);
    const fg = over(faded(rgba(getComputedStyle(el, el.value ? null : '::placeholder').color), el), bg);
    const r = ratio(fg, bg);
    record('text', el, r, r >= text, { text: el.value ? `value: ${el.value.slice(0, 50)}` : `placeholder: ${el.placeholder.slice(0, 50)}`, fg: css(fg), bg: css(bg) });
  }

  // edges: a field's box is what shows it is one, so it is always measured
  // (its own border or fill, or the frame it sits in); a button is measured
  // when it draws a box or a fill of its own, unless that fill is its state
  // (a current link), which states measures
  const required = '[data-slot=input], [data-slot=textarea], textarea, input:not([type=hidden]):not([data-slot$="-input"]), [data-slot=select-trigger], [data-slot=radio], [data-slot=checkbox], [data-slot=switch]';
  const buttons = 'button:not([role=tab], [role=option], [role=radio], [role=checkbox], [role=switch], [aria-pressed=true]), [role=button], a[data-slot=button]:not([aria-current])';
  const edge = (el, p) => {
    const outside = behind(el, ...p, false);
    const border = box(el);
    return Math.max(ratio(behind(el, ...p, true), outside), border ? ratio(over(faded(border, el), outside), outside) : 1);
  };
  for (const el of root.querySelectorAll(`${required}, ${buttons}`)) {
    if (exempt(el) || !seen(el)) continue;
    const p = reach(el, () => center(el));
    if (!p) { unseen.push(name(el)); continue; }
    if (el.matches(required)) {
      let r = edge(el, p), frame = null;
      for (let up = el.parentElement, i = 0; r < nonText && up && i < 3; up = up.parentElement, i += 1) {
        if (box(up)) { frame = up; r = Math.max(r, edge(up, center(up))); }
      }
      record('edges', el, r, r >= nonText, frame ? { frame: name(frame) } : {});
    } else {
      const r = edge(el, p);
      // a fill the same as what is around it draws nothing
      if (box(el) || r > 1.05) record('edges', el, r, r >= nonText);
    }
  }

  // states
  const stateful = '[aria-selected=true], [aria-checked=true], [aria-pressed=true], [aria-current=page], [aria-current=true]';
  const weight = (e) => {
    const own = [...e.childNodes].some((t) => t.nodeType === 3 && t.data.trim());
    return +getComputedStyle(own ? e : [...e.querySelectorAll('*')].find((c) => [...c.childNodes].some((t) => t.nodeType === 3 && t.data.trim())) ?? e).fontWeight;
  };
  for (const el of root.querySelectorAll(stateful)) {
    if (!seen(el) || el.matches('[data-slot$="-input"]')) continue;
    const group = el.parentElement.closest('[role=radiogroup], [role=listbox], [role=tablist], [role=group], nav, ul, ol, tbody, [data-slot]') || el.parentElement;
    const key = el.getAttribute('data-slot');
    const p = reach(el, () => center(el));
    if (!p) { unseen.push(name(el)); continue; }
    // a peer painted where it is now: one laid out but clipped by its scrolled list has nothing under its centre
    const peer = [...group.querySelectorAll(key ? `[data-slot="${key}"]` : el.tagName)]
      .find((e) => e !== el && !e.matches(stateful) && seen(e) && behind(e, ...center(e), true));
    const mine = behind(el, ...p, true);
    const around = peer ? behind(peer, ...center(peer), true) : behind(el, ...p, false);
    const ways = { fill: ratio(mine, around) };
    // a full outline on the element itself or on what is painted under it
    // (a segmented control's indicator), that its peer does not have
    const stack = document.elementsFromPoint(...p);
    const peerBox = peer && box(peer);
    if (!peerBox || ratio(over(peerBox, around), around) < nonText) {
      for (const painter of [el, ...stack.slice(stack.indexOf(el) + 1)]) {
        if (painter !== el && (painter.contains(el) || (peer && painter.contains(peer)))) break;
        const b = box(painter);
        if (b) ways.outline = Math.max(ways.outline ?? 0, ratio(over(faded(b, painter), around), around));
      }
    }
    const peerBars = new Set(peer ? bars(peer).filter(([, c]) => ratio(over(c, around), around) >= nonText).map(([k]) => k) : []);
    for (const [k, c] of bars(el)) if (!peerBars.has(k)) ways.bar = Math.max(ways.bar ?? 0, ratio(over(faded(c, el), around), around));
    const mark = el.querySelector('[data-slot$="-indicator"]');
    if (mark && seen(mark)) ways.mark = ratio(behind(mark, ...center(mark), true) ?? mine, mine);
    const heavier = peer ? weight(el) - weight(peer) : 0;
    const best = Math.max(...Object.values(ways));
    record('states', el, best, best >= nonText || heavier >= 200, { ways, heavier });
  }

  // focus, from the keyboard (the caller pressed Tab first); an element that
  // shows only while focused (the skip link) is measured where it shows, its
  // text too
  const focusable = 'a[href], button, input:not([type=hidden]):not([aria-hidden=true]), textarea, select, [tabindex]';
  for (const el of root.querySelectorAll(focusable)) {
    if (exempt(el) || el.matches('[aria-hidden=true] *') || !el.checkVisibility({ visibilityProperty: true }) || el.closest('.vh, [hidden]')) continue;
    const shown = seen(el);
    const before = getComputedStyle(el).borderTopColor;
    el.focus({ preventScroll: true });
    if (document.activeElement !== el || !seen(el)) continue;
    const p = reach(el, () => center(el));
    if (!p) { unseen.push(name(el)); continue; }
    const s = getComputedStyle(el);
    const outside = behind(el, ...p, false);
    const shades = [];
    if (s.outlineStyle !== 'none' && parseFloat(s.outlineWidth) >= 1) shades.push(rgba(s.outlineColor));
    // a ring is a shadow with a spread: color, x, y, blur, spread
    for (const part of s.boxShadow === 'none' ? [] : s.boxShadow.split(/,(?![^(]*\))/)) {
      const color = part.match(/(?:rgba?|oklch|color|hsla?|lab|lch)\([^)]*\)/)?.[0];
      const spread = parseFloat(part.replace(color ?? '', '').replace('inset', '').trim().split(/\s+/)[3]);
      if (color && spread >= 1) shades.push(rgba(color));
    }
    if (s.borderTopColor !== before) shades.push(rgba(s.borderTopColor));
    const r = shades.length ? Math.max(...shades.map((c) => ratio(over(faded(c, el), outside), outside))) : 0;
    record('focus', el, r, r >= nonText, { visible: el.matches(':focus-visible'), outside: css(outside) });
    if (!shown) {
      const bg = behind(el, ...p, true);
      const t = ratio(over(faded(rgba(s.color), el), bg), bg);
      record('text', el, t, t >= text, { text: el.textContent.trim().slice(0, 60), when: 'focused' });
    }
  }
  document.activeElement?.blur();

  // graphics
  for (const el of root.querySelectorAll('[data-slot=meter-indicator]')) {
    if (!seen(el)) continue;
    const track = el.closest('[data-slot=meter-track]') ?? el.parentElement;
    const r = track.getBoundingClientRect(), i = el.getBoundingClientRect();
    const fill = behind(el, i.left + Math.min(i.width / 2, 2), i.top + i.height / 2, true);
    const rest = i.right + 2 < r.right ? behind(track, r.right - 2, r.top + r.height / 2, true) : behind(track, ...center(track), false);
    if (fill && rest) { const q = ratio(fill, rest); record('graphics', el, q, q >= nonText); }
  }
  for (const svg of root.querySelectorAll('svg')) {
    if (!svg.checkVisibility()) continue;
    const r = svg.getBoundingClientRect();
    if (r.width < 2) continue;
    const host = svg.parentElement;
    for (const path of svg.querySelectorAll('path, line, polyline')) {
      const s = getComputedStyle(path);
      if (s.stroke === 'none' || !parseFloat(s.strokeWidth) || path.closest('marker, defs')) continue;
      const b = path.getBoundingClientRect();
      const bg = behind(host, b.left + b.width / 2, b.top + b.height / 2, true) ?? behind(host, ...center(host), true);
      const q = ratio(over(faded(rgba(s.stroke), path), bg), bg);
      record('graphics', path, q, q >= nonText);
    }
  }
  unblock.remove();
  return { ...kinds, unseen };
}

export const measure = (ev, { scope = null } = {}) => ev(`(${inPage})(${JSON.stringify({ scope, text: TEXT, nonText: NON_TEXT })})`);

// Text entry: a field the person types into. The selectors spec says these should match :focus-visible
// whatever the modality, so they cannot tell keyboard mode from pointer mode.
export const TEXT_ENTRY = 'textarea, [contenteditable]:not([contenteditable=false]), input:not([type=button]):not([type=checkbox]):not([type=color]):not([type=file]):not([type=image]):not([type=radio]):not([type=range]):not([type=reset]):not([type=submit])';

// Keyboard-focus modality. A script focus matches :focus-visible only while the
// document has had a keyboard event, and the focus reads in measure() are script
// focus, so they are the keyboard user's reads only when a script focus here
// matches :focus-visible. The probe is a control whose :focus-visible depends on
// the modality: text entry is skipped, since the spec says it should match
// whatever the modality. It is chosen the way measure()'s own focus loop chooses:
// focused, then read as drawn on the page. Text entry is probed only when the
// scope holds no other drawn control, so the view's reads are still checked.
// keyboardMode presses (press()) until the probe is in keyboard mode, at most
// `tries` times. It gives the number of presses and what was probed (null when
// the view has nothing focusable to read). 0 presses means the page never got
// keyboard mode, and the caller refuses the view rather than read focus.
const inKeyboardMode = ({ scope, textEntry }) => {
  const root = (scope && document.querySelector(scope)) || document.body;
  const focusable = 'a[href], button, input:not([type=hidden]):not([aria-hidden=true]), textarea, select, [tabindex]';
  // as measure() reads it: drawn, and on the page
  const seen = (el) => {
    if (!el.checkVisibility({ opacityProperty: true, visibilityProperty: true }) || el.closest('.vh, [hidden]')) return false;
    const r = el.getBoundingClientRect();
    return r.width >= 2 && r.height >= 2 && r.bottom + scrollY > 0 && r.right + scrollX > 0;
  };
  const candidates = [...root.querySelectorAll(focusable)].filter((el) => !el.closest(':disabled, [aria-disabled=true], [data-disabled], [aria-hidden=true] *') && el.checkVisibility({ visibilityProperty: true }) && !el.closest('.vh, [hidden]'));
  for (const wantText of [false, true]) {
    for (const el of candidates) {
      if (el.matches(textEntry) !== wantText) continue;
      el.focus({ preventScroll: true });
      if (document.activeElement !== el || !seen(el)) continue;
      const label = (el.textContent || el.placeholder || '').trim().slice(0, 24);
      return { keyboard: el.matches(':focus-visible'), probe: `${el.tagName.toLowerCase()}${el.type ? '[' + el.type + ']' : ''} ${el.getAttribute('data-slot') || el.getAttribute('role') || ''} "${label}"` };
    }
  }
  return { none: true };
};
export const keyboardMode = async (ev, press, { scope = null, tries = 3 } = {}) => {
  for (let n = 1; n <= tries; n += 1) {
    await press();
    const r = await ev(`(${inKeyboardMode})(${JSON.stringify({ scope, textEntry: TEXT_ENTRY })})`);
    if (r.none || r.keyboard) return { presses: n, probe: r.probe ?? null };
  }
  return { presses: 0, probe: null };
};
