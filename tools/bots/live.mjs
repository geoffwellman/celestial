// WHAT A LIVE ROUND IS HANDED (run.mjs takes these in, so a test hands in fakes).
//
// runtime: a FRESH session each round, started as the command in CEL_BOT_SESSION_CMD (the
//   box's agent launcher for bots). It is given the round's spec as a JSON file
//   ($CEL_BOT_SPEC), the workspace account pool it bills ($CEL_BOT_POOL), the file it
//   appends what it has spent, in USD, one number a line ($CEL_BOT_SPENT_FILE), and the
//   bot's guard as `cel bot guard <id>` (reads an action as JSON on stdin; exit 1 = refused).
//   It prints {"report": "...", "findings": [{"id","text"}]} as its last line. Stopping it
//   sends SIGTERM, then SIGKILL after 10 seconds. No command named: the round fails, said.
// gateway: what a session has spent, from that file.
// sinks: a report page in the bot's folder; a card for the owner (cel decide todo); proposed
//   items for the product's lead, by its mailbox (cel inbox send).
import { spawn, spawnSync } from 'node:child_process';
import { existsSync, readFileSync, writeFileSync, mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

export const liveRuntime = ({ env = process.env, store }) => ({
  start: async (spec) => {
    const cmd = env.CEL_BOT_SESSION_CMD;
    if (!cmd) throw new Error('no session command: set CEL_BOT_SESSION_CMD to the command that starts a bot session');
    const dir = mkdtempSync(join(tmpdir(), `bot-${spec.bot}-`));
    const { guard, ...plain } = spec;
    const specFile = join(dir, 'spec.json'); const spentFile = join(dir, 'spent');
    writeFileSync(specFile, JSON.stringify(plain)); writeFileSync(spentFile, '');
    const child = spawn('/bin/sh', ['-c', cmd], { env: { ...env, CEL_BOT_ID: spec.bot, CEL_BOT_SPEC: specFile, CEL_BOT_POOL: spec.pool, CEL_BOT_SPENT_FILE: spentFile, CEL_BOT_MEMORY: spec.memoryPath }, stdio: ['ignore', 'pipe', 'inherit'] });
    let outText = '';
    child.stdout.on('data', (d) => { outText += d; });
    const done = new Promise((res, rej) => {
      child.on('error', rej);
      child.on('close', (code, sig) => {
        if (child.stopped) return res({});
        if (code !== 0) return rej(new Error(`the session ended with ${sig || `exit ${code}`}`));
        const last = outText.trim().split('\n').pop();
        try { res(JSON.parse(last)); } catch { res({ report: outText.trim() }); }
      });
    });
    return {
      id: spentFile, done,
      stop: async () => { child.stopped = true; child.kill('SIGTERM'); setTimeout(() => child.kill('SIGKILL'), 10000).unref(); },
    };
  },
});

export const liveGateway = () => ({
  spent: async (spentFile) => (existsSync(spentFile) ? readFileSync(spentFile, 'utf8').split('\n').map(Number).filter(Number.isFinite).reduce((a, b) => a + b, 0) : 0),
});

const cel = (args) => spawnSync(join(process.env.CEL_ROOT || '', 'bin', 'cel'), args, { encoding: 'utf8' });

export const liveSinks = ({ store }) => ({
  report: async (bot, text, at) => store.writeReport(at, text),
  card: async (bot, text) => {
    const r = cel(['decide', 'todo', '--title', `${bot.id}: something to look at`, '--happened', `The bot ${bot.id} found this since its last report: ${text}`, '--action', 'Read it, then decide what to do.']);
    if (r.status !== 0) throw new Error(`could not file the card: ${(r.stderr || r.stdout).trim().split('\n')[0]}`);
    return 'card';
  },
  propose: async (bot, items) => {
    const lead = `${bot.scope.product}-lead`;
    const body = `PROPOSED by bot ${bot.id} (add each as a proposed item; sign off only what you want built):\n${items.map((i) => `- ${i.title}`).join('\n')}`;
    const r = cel(['inbox', 'send', lead, body, '--from', `bot-${bot.id}`]);
    if (r.status !== 0) throw new Error(`could not reach ${lead}: ${(r.stderr || r.stdout).trim().split('\n')[0]}`);
    return lead;
  },
  notice: async (bot, text) => { store.writeReport(new Date().toISOString(), text); },
});
