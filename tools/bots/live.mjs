// Live adapters are lazy: a stopped, unchanged or capped bot never even loads
// a session. A missing adapter fails closed, not to an unguarded shell command.
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const celPath = fileURLToPath(new URL('../../bin/cel', import.meta.url));
const send = (bot, args) => execFileSync(celPath, [...args, '--workspace', bot.scope.workspace], {
  // cel's own mail for the bot, whoever started this pass (cel-inbox ident.rs `signer`)
  encoding: 'utf8', stdio: 'pipe', timeout: 30000, env: { ...process.env, CEL_SENT_BY_CEL: '1' },
}).trim();

export const liveSinks = ({ store }) => ({
  report: async (_bot, text, at) => store.writeReport(at, text),
  card: async (bot, text) => {
    send(bot, ['decide', 'todo', '--title', `${bot.id}: something to look at`,
      '--happened', `The bot ${bot.id} found this since its last report: ${text}`,
      '--action', 'Read it, then decide what to do.']);
    return 'card';
  },
  propose: async (bot, items) => {
    const lead = `${bot.scope.product}-lead`;
    const body = `PROPOSED by bot ${bot.id} (add as proposed only; the lead decides what to sign off):\n${items.map(i => `- ${i.title}`).join('\n')}`;
    send(bot, ['inbox', 'send', lead, body, '--from', `bot-${bot.id}`]);
    return lead;
  },
  notice: async (_bot, text) => store.writeReport(new Date().toISOString(), text),
});

export function live(bot, store) {
  let gateway;
  return {
    runtime: { start: async spec => {
      const adapter = await import('./session.mjs');
      gateway = adapter.liveGateway();
      return adapter.liveRuntime({ store, bot }).start(spec);
    } },
    gateway: { spent: id => gateway.spent(id) },
    checks: { housekeeper: async () => (await import('./readers.mjs')).liveChecks(bot).housekeeper() },
    sinks: liveSinks({ store }),
  };
}
