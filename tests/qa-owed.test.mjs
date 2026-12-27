// The builder is asked under one rule (lib/qa-record.sh _qa_owed), and the dashboard's cards (tools/dash/pulls.mjs qaOwed) must
// agree with it on every case of the table in tests/qa-owed-cases.json.
// The shell side is pinned by the same table in tests/qa-record.test.sh.
import assert from 'node:assert/strict';
import test from 'node:test';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { qaOwed } from '../tools/dash/pulls.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const cases = JSON.parse(readFileSync(join(here, 'qa-owed-cases.json'), 'utf8'));

for (const c of cases) {
  test(`the owed answer for "${c.name}" is ${c.owed}`, () => {
    assert.equal(qaOwed(c.verdict), c.owed);
  });
}
