// What a browser driver answers the Backlog page with (b275). Its fixture (backlog.json) is the backlog's whole feed, as the
// server holds it; the page is sent what tools/dash/backlog.mjs cuts from it, here as the server cuts it: the first answer, a
// list part, one item, the search. `read(name)` gives a fixture's text or throws. Returns null for any name that is not a
// backlog answer, so a driver can ask the other fixtures' answers next.
import { backlogFirst, backlogItemAnswer, backlogList, backlogSearch, PARTS } from '../../tools/dash/backlog.mjs';

export const backlogAnswer = (name, url, read) => {
  if (name !== 'backlog' && !name.startsWith('backlog/')) return null;
  const feed = JSON.parse(read('backlog'));
  const q = new URL(url).searchParams;
  if (name === 'backlog') return JSON.stringify(backlogFirst(feed));
  if (name === 'backlog/list') {
    const part = q.get('part') || '';
    if (!PARTS.includes(part)) throw new Error('not a backlog part');
    return JSON.stringify(backlogList(feed, part));
  }
  if (name === 'backlog/item') {
    // the server's own item answer: 200 with the item, 404 for a missing one (a throw here is that 404)
    const got = backlogItemAnswer(feed, { ws: q.get('ws') || '', product: q.get('product') || '', id: q.get('id') || '' });
    if (got.code !== 200) throw new Error(`the item answers ${got.code}`);
    return JSON.stringify(got.body);
  }
  if (name === 'backlog/search') {
    const words = (q.get('q') || '').slice(0, 200).split(/\s+/).filter(Boolean);
    return JSON.stringify({ at: feed.at, words, items: backlogSearch(feed, words),
      unavailable: (feed.unavailable || []).filter((u) => /^(backlog|archive):/.test(u)), loading: (feed.loading || []).filter((u) => u.startsWith('backlog:')) });
  }
  throw new Error(`no ${name} in the backlog answers`);
};
