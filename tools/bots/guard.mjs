// WHAT A BOT MAY DO, ENFORCED (docs/bots.md). Every action a bot's session
// takes that reaches past its own folder goes through authorize(); the launch
// hands the session only this guard, so what the config says is what happens,
// not only what is written down. A refusal says why, in plain words.
//
//   action = { kind, ... }
//     repo.read     { repo }
//     repo.write    { repo, branch, default_branch }   a commit, on a branch
//     pr.open       { repo, branch, base }             a PR from a branch
//     pr.land | pr.merge | pr.approve                  never, for any bot
//     backlog.propose { product, route: 'lead', status: 'proposed' }
//     backlog.edit  { product }                        never, for any bot
//     report.write  { }                                its own report page
//     card.ask      { }                                one card for the owner
//     outside       { verb, target }                   only what the owner named

const NEVER = ['pr.land', 'pr.merge', 'pr.approve', 'backlog.edit', 'backlog.rank', 'backlog.signoff'];
const ok = () => ({ allow: true });
const no = (why) => ({ allow: false, why });

// a repo is within what the bot watches: "all", or named (a product bot's own
// product's repos come in as `bot.product_repos`, which the launch fills from
// the workspace)
const watchesRepo = (bot, repo) => {
  const repos = (bot.watches && bot.watches.repos) || [];
  const own = bot.product_repos || [];
  return repos.includes('all') || repos.includes(repo) || own.includes(repo);
};
// writing is narrower than watching: only the repos of the bot's own product,
// as the launch fills them in. With none named, nothing is writable.
const ownsRepo = (bot, repo) => Array.isArray(bot.product_repos) && bot.product_repos.includes(repo);

export const authorize = (bot, action) => {
  const k = action && action.kind;
  if (NEVER.includes(k)) return no(`a bot never does this (${k}): landing, merging, approving and ranking are the product's own`);
  switch (k) {
    case 'repo.read':
      return watchesRepo(bot, action.repo) ? ok() : no(`${action.repo} is not one of the repos this bot watches`);
    case 'repo.write': {
      if (bot.may !== 'pr') return no(`this bot may only ${bot.may === 'propose' ? 'read and propose items' : 'read and report'}: it cannot write to a repo`);
      if (!ownsRepo(bot, action.repo)) return no(`${action.repo} is not one of this bot's product's repos`);
      if (!action.branch || action.branch === action.default_branch) return no('a bot writes to a branch of its own, never to the default branch');
      return ok();
    }
    case 'pr.open': {
      if (bot.may !== 'pr') return no(`this bot may only ${bot.may === 'propose' ? 'read and propose items' : 'read and report'}: it cannot open a PR`);
      if (!ownsRepo(bot, action.repo)) return no(`${action.repo} is not one of this bot's product's repos`);
      if (!action.branch || action.branch === action.base) return no('a PR comes from a branch of its own, not from the branch it is to join');
      return ok();
    }
    case 'backlog.propose': {
      if (bot.may !== 'propose' && bot.may !== 'pr') return no('this bot may only read and report: it cannot add items to a backlog');
      if (!bot.scope || bot.scope.kind !== 'product' || action.product !== bot.scope.product) return no('a bot proposes only to its own product\'s lead');
      if (action.route !== 'lead') return no('items go in through the lead\'s route only');
      if (action.status !== 'proposed') return no('a bot adds only proposed items, never ready ones');
      return ok();
    }
    case 'report.write':
      return bot.results && bot.results.to === 'report' ? ok() : no('this bot does not send its results to a report page');
    case 'card.ask':
      return bot.results && bot.results.to === 'card' ? ok() : no('this bot does not send its results as a card');
    case 'outside': {
      const exact = `${action.verb}:${action.target}`;
      return (bot.outside || []).includes(exact) ? ok() : no(`the owner has not allowed '${exact}': a bot acts outside the box only on what he named`);
    }
    default:
      return no(`unknown action '${k}': refused`);
  }
};

// the kinds this bot's session is handed at launch (shown on its page)
export const grantsOf = (bot) => {
  const g = ['repo.read'];
  if (bot.results && bot.results.to === 'report') g.push('report.write');
  if (bot.results && bot.results.to === 'card') g.push('card.ask');
  if (bot.may === 'propose' || bot.may === 'pr') g.push('backlog.propose');
  if (bot.may === 'pr') g.push('repo.write', 'pr.open');
  return [...g, ...(bot.outside || []).map((o) => `outside ${o}`)];
};
