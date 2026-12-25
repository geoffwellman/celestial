// What a browser driver answers the Risk page with. Its fixture (checkpoint.json) is the checkpoint's whole feed, as the server
// holds it; the page is sent what tools/dash/risk.mjs cuts from it, here as there. `read(name)` gives a fixture's text or
// throws; any other name is that fixture as it is.
import { riskFirst, riskPart } from '../../tools/dash/risk.mjs';

export const riskAnswer = (name, url, read) => {
  if (name !== 'checkpoint' && !name.startsWith('checkpoint/')) return read(name);
  const whole = JSON.parse(read('checkpoint'));
  if (name === 'checkpoint') return JSON.stringify(riskFirst(whole));
  const part = name.slice('checkpoint/'.length);
  const v = riskPart(part, whole, new URL(url).searchParams, part === 'cards' ? JSON.parse(read('decisions')).items ?? [] : []);
  if (!v) throw new Error(`no ${name} in the fixture`);
  return JSON.stringify(v);
};
