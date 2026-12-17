// BOTS: standing agents outside any pipeline (docs/bots.md). This file is the
// bot config check: a bot is declared on its own, and `cel bot validate`
// refuses a bad one with the field named. It reads a plain object (cli.mjs
// turns the YAML into one); it reads no file and runs nothing.

export const KINDS = ['box', 'workspace', 'product'];
export const MODES = ['scheduled', 'heartbeat', 'triggered'];
// what a triggered bot can wait for
export const EVENTS = ['pr_opened', 'pr_updated', 'main_ci_failed', 'release', 'issue_opened', 'card_answered'];
// what a bot may do, least first: read and report; also propose backlog items
// to a product's lead; also open PRs (as a branch, through that product's
// review and landing - a bot never lands)
export const MAY = ['read', 'propose', 'pr'];
export const RESULTS = ['report', 'backlog', 'card'];
export const CHECKS = ['housekeeper'];

const TOP = ['id', 'about', 'enabled', 'scope', 'watches', 'run', 'may', 'outside', 'model', 'cap', 'results', 'params', 'check', 'instructions'];
const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const isStr = (v) => typeof v === 'string' && v.trim() !== '';
const isNum = (v) => typeof v === 'number' && Number.isFinite(v);
const ID = /^[a-z][a-z0-9-]{0,39}$/;
const NAME = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
// <verb>:<target> - the exact outside action the owner allows, nothing wider
const OUTSIDE = /^[a-z][a-z-]*:\S+$/;

// one cron field: *, a number, a list, a range, or a step, within [lo, hi]
const cronField = (f, lo, hi) => f.split(',').every((part) => {
  const m = /^(\*|\d+(?:-\d+)?)(?:\/(\d+))?$/.exec(part);
  if (!m) return false;
  if (m[2] !== undefined && Number(m[2]) < 1) return false;
  if (m[1] === '*') return true;
  const [a, b] = m[1].split('-').map(Number);
  return a >= lo && (b === undefined ? a <= hi : b <= hi && a <= b);
});
export const cronOk = (s) => {
  if (!isStr(s)) return false;
  const f = s.trim().split(/\s+/);
  return f.length === 5 && cronField(f[0], 0, 59) && cronField(f[1], 0, 23) && cronField(f[2], 1, 31)
    && cronField(f[3], 1, 12) && cronField(f[4], 0, 7);
};

// [{ field, why }] - empty when the bot is good
export const validateBot = (bot) => {
  const bad = [];
  const no = (field, why) => bad.push({ field, why });
  if (!isObj(bot)) return [{ field: '(bot)', why: 'a bot is a map of fields' }];
  for (const k of Object.keys(bot)) if (!TOP.includes(k)) no(k, `not a bot field (known: ${TOP.join(', ')})`);

  if (!isStr(bot.id)) no('id', 'required: a short name, lower case, letters, digits and dashes');
  else if (!ID.test(bot.id)) no('id', `'${bot.id}' is not a name: lower case, letters, digits and dashes, starting with a letter`);
  if (bot.about !== undefined && !isStr(bot.about)) no('about', 'one line of text');
  if (bot.enabled !== undefined && typeof bot.enabled !== 'boolean') no('enabled', 'true or false');
  if (bot.model !== undefined && !isStr(bot.model)) no('model', 'a model name, or "cheapest"');
  if (bot.instructions !== undefined && !isStr(bot.instructions)) no('instructions', 'text');
  else if (bot.instructions === undefined && bot.check === undefined) no('instructions', 'required: what the bot is to do');

  // scope
  const sc = bot.scope;
  if (!isObj(sc)) no('scope', 'required: {kind: box} or {kind: workspace, workspace: <name>} or {kind: product, workspace: <name>, product: <name>}');
  else {
    if (!KINDS.includes(sc.kind)) no('scope.kind', `one of ${KINDS.join(', ')}`);
    for (const k of Object.keys(sc)) if (!['kind', 'workspace', 'product'].includes(k)) no(`scope.${k}`, 'not a scope field');
    if (sc.kind === 'workspace' || sc.kind === 'product') {
      if (!isStr(sc.workspace) || !NAME.test(sc.workspace)) no('scope.workspace', `required for a ${sc.kind} bot: the workspace it bills`);
    } else if (sc.kind === 'box' && sc.workspace !== undefined && !(isStr(sc.workspace) && NAME.test(sc.workspace))) {
      no('scope.workspace', 'a workspace name, or leave it out');
    }
    if (sc.kind === 'product' && (!isStr(sc.product) || !NAME.test(sc.product))) no('scope.product', 'required for a product bot: the product');
    if (sc.kind !== 'product' && sc.product !== undefined) no('scope.product', 'only a product bot has one');
  }

  // watches
  const w = bot.watches;
  if (!isObj(w)) no('watches', 'required: {repos: [...], products: [...], urls: [...]} - at least one');
  else {
    for (const k of Object.keys(w)) if (!['repos', 'products', 'urls'].includes(k)) no(`watches.${k}`, 'not a watch field (repos, products, urls)');
    for (const k of ['repos', 'products']) {
      if (w[k] === undefined) continue;
      if (!Array.isArray(w[k]) || !w[k].every((x) => isStr(x) && (x === 'all' || NAME.test(x)))) no(`watches.${k}`, 'a list of names, or ["all"]');
    }
    if (w.urls !== undefined && (!Array.isArray(w.urls) || !w.urls.every((u) => { try { return /^https?:$/.test(new URL(u).protocol); } catch { return false; } }))) no('watches.urls', 'a list of http or https addresses');
    const any = ['repos', 'products', 'urls'].some((k) => Array.isArray(w[k]) && w[k].length);
    if (!any) no('watches', 'watch at least one repo, product or address');
  }

  // how it runs
  const r = bot.run;
  if (!isObj(r)) no('run', 'required: {mode: scheduled, cron: "0 7 * * *"} or {mode: heartbeat, every_minutes: 60} or {mode: triggered, on: [pr_opened]}');
  else {
    const own = { scheduled: ['mode', 'cron'], heartbeat: ['mode', 'every_minutes'], triggered: ['mode', 'on'] };
    if (!MODES.includes(r.mode)) no('run.mode', `one of ${MODES.join(', ')}`);
    else {
      for (const k of Object.keys(r)) if (!own[r.mode].includes(k)) no(`run.${k}`, `not a field of a ${r.mode} bot`);
      if (r.mode === 'scheduled' && !cronOk(r.cron)) no('run.cron', 'required: five fields - minute hour day month weekday, e.g. "0 7 * * *"');
      if (r.mode === 'heartbeat' && !(Number.isInteger(r.every_minutes) && r.every_minutes >= 1)) no('run.every_minutes', 'required: a whole number of minutes, 1 or more (the next round starts that long after the last one ends)');
      if (r.mode === 'triggered') {
        if (!Array.isArray(r.on) || !r.on.length) no('run.on', `required: a list of events (${EVENTS.join(', ')})`);
        else for (const e of r.on) if (!EVENTS.includes(e)) no('run.on', `'${e}' is not an event (${EVENTS.join(', ')})`);
      }
    }
  }

  // what it may do
  if (!MAY.includes(bot.may)) no('may', `required, one of ${MAY.join(', ')}`);
  const productBound = bot.may === 'propose' || bot.may === 'pr';
  if (productBound && isObj(sc) && sc.kind !== 'product') no('may', `a bot that may ${bot.may} works for one product's lead: its scope must be a product`);
  if (bot.outside !== undefined) {
    if (!Array.isArray(bot.outside) || !bot.outside.every((o) => isStr(o) && OUTSIDE.test(o))) no('outside', 'a list of exact actions the owner allows, each <verb>:<target> (e.g. http-get:https://app.example.invalid/health)');
  }

  // spend
  const c = bot.cap;
  if (!isObj(c)) no('cap', 'required: {per_run_usd: 0.05, per_day_usd: 0.50}');
  else {
    for (const k of Object.keys(c)) if (!['per_run_usd', 'per_day_usd'].includes(k)) no(`cap.${k}`, 'not a cap field');
    for (const k of ['per_run_usd', 'per_day_usd']) if (!isNum(c[k]) || c[k] <= 0) no(`cap.${k}`, 'required: dollars, more than 0');
    if (isNum(c.per_run_usd) && isNum(c.per_day_usd) && c.per_run_usd > c.per_day_usd) no('cap.per_run_usd', 'more than the day\'s cap');
  }

  // where results go
  const to = isObj(bot.results) ? bot.results.to : undefined;
  if (!isObj(bot.results)) no('results', 'required: {to: report} or {to: backlog} or {to: card}');
  else {
    for (const k of Object.keys(bot.results)) if (k !== 'to') no(`results.${k}`, 'not a results field');
    if (!RESULTS.includes(to)) no('results.to', `one of ${RESULTS.join(', ')}`);
    if (to === 'backlog' && bot.may !== 'propose' && bot.may !== 'pr') no('results.to', 'backlog needs a bot that may propose (it adds proposed items for the lead)');
  }

  // a built-in check and its thresholds
  if (bot.check !== undefined && !CHECKS.includes(bot.check)) no('check', `one of ${CHECKS.join(', ')}`);
  if (bot.params !== undefined) {
    if (!isObj(bot.params)) no('params', 'a map of numbers');
    else for (const [k, v] of Object.entries(bot.params)) if (!Number.isInteger(v) || v < 1) no(`params.${k}`, 'a whole number, 1 or more');
  }
  return bad;
};

export const explain = (bad) => bad.map((b) => `${b.field}: ${b.why}`);
