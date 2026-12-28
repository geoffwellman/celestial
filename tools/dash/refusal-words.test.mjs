// A refusal that cel prints on standard error (a name, a workspace, a repo it cannot tell) reaches the
// dashboard's Land all as its words: runCel reads both streams, so a refusal moved off standard output
// is still the reason the page shows, never "no answer".
import { expect, test } from 'bun:test';
import { wordsOf } from './actions.mjs';

test('a land refused on standard error keeps its words', () => {
  const said = wordsOf('', '  \u001b[31m✗\u001b[0m cel pr: not inside a workspace (cd into one, or pass --workspace <name>)\n', false);
  expect(said).toContain('not inside a workspace');
  expect(said).not.toBe('');
});

test('a land refused on standard output keeps its words too', () => {
  const said = wordsOf('  ✗ cel pr: which repo? write it as <repo>#<n>\n', '', false);
  expect(said).toContain('which repo?');
});
