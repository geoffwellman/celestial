// The coverage check of the speed script's lists, on the source, with no browser:
//   - every route the app serves is named in ROUTES: the router's screens and product and PR paths
//     (tools/dash/app/src/router.tsx), and the server's own list (tools/dash/server.mjs APP_ROUTES);
//   - every button and switch the app declares is in a list: BUTTONS (measured, or with its reason) by its own text, or
//     UNTIMED by its label. A button's label is its literal text, or its aria-label, or '' when it has no fixed one;
//   - the buttons and switches each file declares, by label and number, are those of tests/lib/dash-speed-controls.json: a
//     second "Save", or one more with no fixed label, is as new as a new label. --write rewrites that file, once the new
//     one is timed in BUTTONS or is known not to need it.
// Fields, tabs, menus, links and the parts of a list are not scanned.
//
//   node tests/lib/dash-speed-coverage.mjs <checkout root> [--write]
//
// Prints each gap and exits 1 when there is one. A new screen or a new button fails here until it is listed.
import { readFileSync, readdirSync, statSync, writeFileSync } from 'node:fs';
import { join, relative } from 'node:path';
import { ROUTES, BUTTONS, UNTIMED } from './dash-speed.mjs';

const root = process.argv[2];
if (!root) { console.error('usage: dash-speed-coverage.mjs <checkout root> [--write]'); process.exit(2); }

const router = readFileSync(join(root, 'tools/dash/app/src/router.tsx'), 'utf8');
const server = readFileSync(join(root, 'tools/dash/server.mjs'), 'utf8');

// the router's screens and its product and PR paths, and the server's own list of routes it serves the app at
const appPaths = new Set([...router.matchAll(/\{ path: "([^"]+)", label/g)].map((m) => m[1]));
for (const m of router.matchAll(/export const (PRODUCT_PATH|PR_PATH) = "([^"]+)"/g)) appPaths.add(m[2]);
const served = server.match(/const APP_ROUTES = new Set\(\[([^\]]+)\]\)/);
const servedPaths = served ? [...served[1].matchAll(/'([^']+)'/g)].map((m) => m[1]) : [];
for (const p of servedPaths) appPaths.add(p);

const problems = [];
if (appPaths.size < 15) problems.push(`the router and server name only ${appPaths.size} routes: the check found too few to trust`);
const listed = new Set(ROUTES.map((r) => r.path.split('?')[0]));
for (const p of appPaths) {
  if (!listed.has(p)) problems.push(`route ${p} is in no list: not measured in ROUTES (tests/lib/dash-speed.mjs)`);
}
for (const r of ROUTES) {
  if (!r.redirect && !r.first) problems.push(`route ${r.id} (${r.path}) has no first-content landmark`);
}
const ids = new Set(ROUTES.map((r) => r.id));
for (const b of BUTTONS) {
  if (!ids.has(b.route)) problems.push(`button ${b.id} names route ${b.route}, which is not in ROUTES`);
  if (!b.reason && !b.expect && !b.request) problems.push(`button ${b.id} is driven but names no request and no expect: nothing would say its press worked`);
  if (!['write', 'load', 'view'].includes(b.kind)) problems.push(`button ${b.id} has kind ${b.kind}, not write, load or view`);
  if (!b.reason && !b.text && !b.textRe && !b.selector && !b.type) problems.push(`button ${b.id} is driven but names no text, textRe or selector`);
}
for (const [label, reason] of Object.entries(UNTIMED)) {
  if (!reason) problems.push(`UNTIMED label "${label}" has no reason`);
}

// every button the app declares: <Button>, <button> and <Switch> in the app's source (its tests excluded)
const files = [];
const walk = (dir) => {
  for (const name of readdirSync(dir)) {
    const p = join(dir, name);
    if (statSync(p).isDirectory()) { if (name !== 'test' && name !== 'node_modules') walk(p); continue; }
    if (p.endsWith('.tsx')) files.push(p);
  }
};
walk(join(root, 'tools/dash/app/src'));

// the end of a JSX opening tag: the first '>' outside braces and quotes (a template string's own ' is no quote)
const openEnd = (s, i) => {
  let depth = 0, quote = null;
  for (let j = i; j < s.length; j++) {
    const c = s[j];
    if (quote) { if (c === quote) quote = null; continue; }
    if (c === '"' || c === "'" || c === '`') { quote = c; continue; }
    if (c === '{') depth++;
    else if (c === '}') depth--;
    else if (c === '>' && depth === 0) return j;
  }
  return -1;
};
// the literal text of a JSX body: expressions and tags left out, an expression leaving a space
const literal = (body) => {
  let out = '', depth = 0, tag = false;
  for (const c of body) {
    if (tag) { if (c === '>') tag = false; continue; }
    if (depth > 0) { if (c === '{') depth++; else if (c === '}') depth--; continue; }
    if (c === '{') { depth = 1; out += ' '; continue; }
    if (c === '<') { tag = true; continue; }
    out += c;
  }
  return out.replace(/\s+/g, ' ').trim();
};

const declared = [];
for (const file of files) {
  const s = readFileSync(file, 'utf8');
  const re = /<(Button|button|Switch)\b/g;
  let m;
  while ((m = re.exec(s))) {
    const start = m.index + m[0].length;
    const end = openEnd(s, start);
    if (end < 0) continue;
    const attrs = s.slice(start, end);
    const aria = (attrs.match(/aria-label="([^"]+)"/) || [])[1] ?? null;
    const selfClosing = attrs.endsWith('/');
    const close = selfClosing ? -1 : s.indexOf(`</${m[1]}>`, end);
    const body = close > end ? s.slice(end + 1, close) : '';
    declared.push({ file: relative(join(root, 'tools/dash/app/src'), file), label: aria ?? literal(body) });
  }
}

const controlsFile = join(root, 'tests/lib/dash-speed-controls.json');
const found = {};
for (const d of declared) { found[d.file] ??= {}; found[d.file][d.label] = (found[d.file][d.label] ?? 0) + 1; }
if (process.argv.includes('--write')) {
  const lines = Object.keys(found).sort().map((file) => `  ${JSON.stringify(file)}: ${JSON.stringify(found[file])}`);
  writeFileSync(controlsFile, `{\n${lines.join(',\n')}\n}\n`);
}
const kept = JSON.parse(readFileSync(controlsFile, 'utf8'));
for (const file of new Set([...Object.keys(found), ...Object.keys(kept)])) {
  for (const label of new Set([...Object.keys(found[file] ?? {}), ...Object.keys(kept[file] ?? {})])) {
    const now = found[file]?.[label] ?? 0, was = kept[file]?.[label] ?? 0;
    const what = `${file}: ${label ? `button ${JSON.stringify(label)}` : 'buttons with no fixed label'}: ${now} in the source, ${was} in tests/lib/dash-speed-controls.json`;
    if (now > was) problems.push(`${what}. Time the new one in BUTTONS (tests/lib/dash-speed.mjs), or give there the reason not to; then run node tests/lib/dash-speed-coverage.mjs . --write`);
    if (now < was) problems.push(`${what}. Run node tests/lib/dash-speed-coverage.mjs . --write`);
  }
}

const textsOf = BUTTONS.filter((b) => b.text).map((b) => b.text);
const reOf = BUTTONS.filter((b) => b.textRe).map((b) => new RegExp(b.textRe));
const selectorsOf = BUTTONS.filter((b) => b.selector).map((b) => b.selector);
const listedLabel = (label) => textsOf.includes(label) || reOf.some((re) => re.test(label)) || UNTIMED[label] !== undefined
  || (label !== '' && BUTTONS.some((b) => b.reason && b.text === label));
const unlisted = new Map();
for (const d of declared) {
  if (listedLabel(d.label)) continue;
  if (!unlisted.has(d.label)) unlisted.set(d.label, []);
  unlisted.get(d.label).push(d.file);
}
for (const label of Object.keys(UNTIMED)) {
  if (!declared.some((d) => d.label === label)) problems.push(`UNTIMED label ${JSON.stringify(label)} matches no button in the app: remove it from tests/lib/dash-speed.mjs`);
}
for (const [label, where] of unlisted) {
  problems.push(`button ${JSON.stringify(label)} is in no list (BUTTONS or UNTIMED in tests/lib/dash-speed.mjs): ${[...new Set(where)].join(', ')}`);
}

if (problems.length) {
  console.error(problems.join('\n'));
  process.exit(1);
}
console.log(`ok: ${appPaths.size} routes measured, ${BUTTONS.length} buttons listed (${BUTTONS.filter((b) => !b.reason).length} driven), ${declared.length} buttons declared in the app, all in a list`);
