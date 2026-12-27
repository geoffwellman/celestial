// Focus Flow's own check of a card, run on a JSON list of cards from stdin:
//   focus_flow_check.mjs <inbox-cards.ts> < cards.json
// prints the list of each card's problems, as fake_focus_flow.py --check does.
// The file is Focus Flow's (packages/store-types/src/inbox-cards.ts); its
// imports are dropped, since cardProblems uses none of them. Node 24 or later:
// it runs TypeScript with its types taken off.
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const dir = mkdtempSync(join(tmpdir(), 'cel-ff-'));
try {
  const file = join(dir, 'inbox-cards.ts');
  writeFileSync(file, readFileSync(process.argv[2], 'utf8').replace(/^import [^;]*;$/gm, ''));
  const { cardProblems } = await import(file);
  process.stdout.write(JSON.stringify(JSON.parse(readFileSync(0, 'utf8')).map(cardProblems)));
} finally {
  rmSync(dir, { recursive: true, force: true });
}
