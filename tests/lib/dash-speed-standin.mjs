#!/usr/bin/env node
// The dashboard speed check's stand-in for the box's `cel`, for the four verbs its timed buttons send (tests/lib/dash-speed.mjs,
// BUTTONS): restart an orchestrator (`agent start orchestrator --restart`), land one PR (`pr land`), stop a server (`serve stop`)
// and save a subagent model (`subagents set`). The fixture box's cel wrapper (tests/lib/dash-fixture-box.mjs, SCRIPT.cel) sends
// those verbs here and nowhere else; the rest of cel is the real one.
//
// Each verb answers its one shape of call as cel does: the same words on stdout (cel's colour codes included) and the same exit
// status, from the fixture's own files (fixtures/approvals.json, serve.json, subagents.json). It changes nothing: no restart,
// landing, stop or save reaches the box. Any other argument of those verbs is refused: the line goes to
// fixtures/standin-refused.log and to stderr, and the exit status is 2, so the press is an answer with an error and the check
// fails. Each call it answers is written to fixtures/standin-calls.log. DASH_SPEED_STANDIN_DELAY_MS makes every answer wait that
// many milliseconds first: the red proof that a slow button fails the check.
import { appendFileSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { WORKSPACES } from './dash-fixture-box.mjs';

const FX = process.env.FX;
const argv = process.argv.slice(2);
const line = argv.join(' ');
const TICK = '\x1b[32m✓\x1b[0m';
const CROSS = '\x1b[31m✗\x1b[0m';
const MODEL = /^claude-[a-z0-9.-]{1,60}(:[a-z]{1,12})?$/;

const fixture = (name) => JSON.parse(readFileSync(join(FX, name), 'utf8'));
const workspace = (name) => WORKSPACES.find((w) => w.name === name);

// The answer to one call of the four verbs, { out, err, code }, or null when the arguments are not one of the shapes the
// timed buttons send (the caller refuses those).
function answerOf(args) {
  const [verb, sub, ...rest] = args;
  if (verb === 'agent' && sub === 'start') {
    // agent start orchestrator --workspace <ws> --product <product> --restart (lib/run.sh: "<name> restarted (pid <n>)")
    const [role, f1, ws, f2, product, f3] = rest;
    if (rest.length !== 6 || role !== 'orchestrator' || f1 !== '--workspace' || f2 !== '--product' || f3 !== '--restart') return null;
    if (!workspace(ws)?.products.some((p) => p.name === product)) return null;
    return { out: `  ${TICK} ${product}-orch restarted (pid ${process.pid})\n`, code: 0 };
  }
  if (verb === 'pr' && sub === 'land') {
    // pr land <repo>#<n> --workspace <ws> (lib/solo.sh cmd_solo_land: "landed <repo>#<n> on <ws>/<repo> (approved via ...)")
    const [ref, flag, ws] = rest;
    if (rest.length !== 3 || flag !== '--workspace' || !workspace(ws)) return null;
    const m = /^([a-z][a-z0-9-]*)#(\d+)$/.exec(ref ?? '');
    const pr = m && fixture('approvals.json').find((x) => x.ref === ref);
    if (!pr) return null;
    if (pr.state !== 'approved') {
      return { out: '', err: `  ${CROSS} cel pr land: #${m[2]} is not approved (review decision=none, recorded verdict=none)\n`, code: 1 };
    }
    return { out: `  ${TICK} landed ${ref} on ${ws}/${m[1]} (approved via github approval)\n`, code: 0 };
  }
  if (verb === 'serve' && sub === 'stop') {
    // serve stop <name> of a ledgered server: nothing is printed when it stops (lib/serve.sh serve_stop)
    const [name] = rest;
    if (rest.length !== 1 || !fixture('serve.json').some((s) => s.name === name)) return null;
    return { out: '', code: 0 };
  }
  if (verb === 'subagents' && sub === 'set') {
    // subagents set <class> <model> [--ws <ws>] --json (lib/subagents.sh _sub_set: one JSON line, "ok" and the message)
    const [cls, model, ...more] = rest;
    const ws = more[0] === '--ws' ? more[1] : null;
    const tail = more[0] === '--ws' ? more.slice(2) : more;
    if (tail.length !== 1 || tail[0] !== '--json') return null;
    if (!fixture('subagents.json').classes.some((c) => c.id === cls) || !MODEL.test(model ?? '')) return null;
    if (ws !== null && !workspace(ws)) return null;
    const message = `class ${cls} = ${model}${ws ? ` for ${ws}` : ''} saved; it takes effect at the next launch`;
    return { out: `${JSON.stringify({ ok: true, class: cls, model, ws, checked: false, message })}\n`, code: 0 };
  }
  return null;
}

async function main() {
  if (!FX) {
    process.stderr.write('dash speed stand-in: FX (the fixture folder) is not set; nothing answered\n');
    process.exitCode = 2;
    return;
  }
  const got = answerOf(argv);
  if (!got) {
    appendFileSync(join(FX, 'standin-refused.log'), `${line}\n`);
    process.stderr.write(`  ${CROSS} dash speed stand-in: refused "cel ${line}": it answers only the calls the timed buttons make; nothing ran\n`);
    process.exitCode = 2;
    return;
  }
  const delay = Number(process.env.DASH_SPEED_STANDIN_DELAY_MS || 0);
  if (delay > 0) await new Promise((resolve) => setTimeout(resolve, delay));
  if (got.out) process.stdout.write(got.out);
  if (got.err) process.stderr.write(got.err);
  appendFileSync(join(FX, 'standin-calls.log'), `${line}\n`);
  process.exitCode = got.code;
}

main();
