import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { chmod, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { buildConfig, scopedConfigInput } from './config.mjs';
import { PINNED_CATALOG } from './model-contract.mjs';

const launcher = fileURLToPath(new URL('./launch.mjs', import.meta.url));
const plugin = fileURLToPath(new URL('./plugin', import.meta.url));
const fixture = new URL('../../tests/lib/opencode-runtime-fixture.mjs', import.meta.url).href;

// `check`: launch.mjs --check. `nested`: the native executable handed over is
// a second `node launch.mjs --` - the line a Rex restart once built.
async function run(options = {}, args = ['--standalone', '--auto'], interrupt = false, catalog, { check = false, nested = false } = {}) {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'cel-launch-test-'));
  const executable = path.join(dir, 'native-fixture');
  const events = path.join(dir, 'events.jsonl');
  const roleFile = path.join(dir, 'role.md');
  await writeFile(executable, `#!${process.execPath}\nimport(${JSON.stringify(fixture)}).then(module => module.runFixture());\n`);
  await chmod(executable, 0o700);
  await writeFile(roleFile, 'Fixture role');
  const config = buildConfig(scopedConfigInput({ agent: 'cel-orchestrator', roleFile, pluginFile: plugin, baseURL: 'http://127.0.0.1:1/v1', catalog }));
  // An allowlisted env prevents this fixture from inheriting credentials or a
  // Rex receipt. It implements no provider endpoint and can never infer.
  const env = { PATH: process.env.PATH, HOME: dir, OPENCODE_CONFIG_CONTENT: JSON.stringify(config), CEL_OPENCODE_AGENT: 'cel-orchestrator', CEL_ROLE_FILE: roleFile, CEL_FIXTURE_EVENTS: events, CEL_FIXTURE_TUI_EXIT: '1', ...options };
  const native = nested ? [process.execPath, launcher, '--', executable] : [executable];
  const child = spawn(process.execPath, [launcher, ...(check ? ['--check'] : []), '--', ...native, ...args], { cwd: dir, env, stdio: ['ignore', 'pipe', 'pipe'] });
  let output = '';
  child.stdout.setEncoding('utf8'); child.stderr.setEncoding('utf8');
  child.stdout.on('data', text => { output += text; });
  child.stderr.on('data', text => { output += text; });
  const cancellation = interrupt ? setInterval(async () => {
    const text = await readFile(events, 'utf8').catch(() => '');
    if (text.includes('"event":"tui"')) child.kill('SIGTERM');
  }, 25) : undefined;
  const code = await new Promise((resolve, reject) => { child.once('error', reject); child.once('close', resolve); });
  clearInterval(cancellation);
  const rows = await readFile(events, 'utf8').then(text => text.trim().split('\n').filter(Boolean).map(line => JSON.parse(line)), error => error.code === 'ENOENT' ? [] : Promise.reject(error));
  for (const pid of new Set(rows.filter(row => ['serve', 'tui'].includes(row.event)).map(row => row.pid))) {
    assert.throws(() => process.kill(pid, 0), { code: 'ESRCH' }, 'owned native generation survived launcher exit');
  }
  await rm(dir, { recursive: true, force: true });
  return { code, rows, output, directory: dir, config };
}

test('private server admission precedes TUI; transient empty plugin inventory is awaited', async () => {
  const result = await run({ CEL_FIXTURE_PLUGIN: 'delayed' }, ['--standalone', '--auto', '--prompt', 'deterministic fixture']);
  assert.equal(result.code, 0, result.output);
  const events = result.rows.map(row => row.event);
  assert.equal(result.rows[0].admission, false);
  assert.equal(events.filter(event => event === '/api/plugin').length, 2);
  assert.ok(events.indexOf('/api/model') < events.indexOf('tui'));
  const tui = result.rows.find(row => row.event === 'tui');
  assert.ok(tui.args.includes('--server'));
  assert.ok(!tui.args.includes('--standalone'));
  assert.ok(tui.args.includes('deterministic fixture'));
  assert.deepEqual(tui.handoff, { directory: result.directory, agent: 'cel-orchestrator', model: { providerID: 'ompgw-codex', id: 'gpt-6.1-sol', variant: 'medium' } });
  assert.equal(tui.mode, 0o600);
  assert.equal(tui.directoryMode, 0o700);
  assert.ok(!events.includes('server-signal'), 'stdio lease EOF should finish before signal escalation');
});

// The one line a refused launch prints names the step that refused.
const reasonOf = result => /guarded private launch refused \(reason=([A-Za-z0-9_]+)\)/.exec(result.output)?.[1];

for (const [mode, reason] of [['failed', 'guard_inactive'], ['wrong-source', 'guard_inactive'], ['duplicate', 'guard_ambiguous']]) {
  test(`guard ${mode} refuses before TUI and cleans owned server`, async () => {
    const result = await run({ CEL_FIXTURE_PLUGIN: mode });
    assert.notEqual(result.code, 0);
    assert.ok(!result.rows.some(row => row.event === 'tui'));
    assert.ok(!result.output.includes('fixture-secret-do-not-echo'));
    assert.equal(reasonOf(result), reason, result.output);
  });
}

for (const [mode, reason] of [['missing', 'session_response_404'], ['wrong-medium', 'session_identity']]) {
  test(`native resume ${mode} refuses without creating or attaching`, async () => {
    const result = await run({ CEL_FIXTURE_SESSION: mode }, ['--standalone', '--auto', '--session', 'ses_SavedNative']);
    assert.notEqual(result.code, 0);
    assert.ok(result.rows.some(row => row.event === '/api/session/ses_SavedNative'));
    assert.ok(!result.rows.some(row => row.event === 'tui'));
    assert.ok(result.rows.every(row => !row.event.includes('prompt')));
    assert.equal(reasonOf(result), reason, result.output);
    assert.ok(!result.output.includes('ses_SavedNative'), 'the reason must not carry the native session ID');
  });
}

// The first relaunch after a Rex restart: the first location-scoped request
// boots the location and loads every plugin inside it, and on a box busy with
// every agent relaunching it outlasts the 2s every other request is capped at.
// It is awaited for its own bounded wait, and the guard is still proven.
test('a plugin inventory slower than the request cap is awaited, then admitted', async () => {
  const result = await run({ CEL_FIXTURE_PLUGIN: 'slow' });
  assert.equal(result.code, 0, result.output);
  assert.ok(result.rows.some(row => row.event === 'tui'));
  assert.equal(reasonOf(result), undefined, result.output);
});

// Fail-closed and bounded: the wait ends (refusing, as guard_not_loaded or
// plugin_request_timeout) well inside the time a Rex relaunch waits for the
// launcher to admit a TUI (rex_launch_settle, 1000 polls of 0.1s).
test('the location boot wait is longer than the request cap and bounded', async () => {
  const { PLUGIN_WAIT_MS } = await import('./launch.mjs');
  assert.ok(PLUGIN_WAIT_MS >= 30000 && PLUGIN_WAIT_MS <= 45000, String(PLUGIN_WAIT_MS));
});

test('a native server that exits before readiness refuses as server_exited', async () => {
  const result = await run({ CEL_FIXTURE_SERVE: 'exit' });
  assert.notEqual(result.code, 0);
  assert.ok(!result.rows.some(row => row.event === 'tui'));
  assert.equal(reasonOf(result), 'server_exited', result.output);
});

test('existing exact native session is read before admission and passed unchanged', async () => {
  const result = await run({}, ['--standalone', '--auto', '--session', 'ses_SavedNative']);
  assert.equal(result.code, 0, result.output);
  const events = result.rows.map(row => row.event);
  assert.ok(events.indexOf('/api/session/ses_SavedNative') < events.indexOf('tui'));
  assert.ok(result.rows.find(row => row.event === 'tui').args.includes('ses_SavedNative'));
  assert.deepEqual(result.rows.find(row => row.event === 'tui').handoff, {
    sessionID: 'ses_SavedNative', directory: result.directory, agent: 'cel-orchestrator',
    model: { providerID: 'ompgw-codex', id: 'gpt-6.1-sol', variant: 'medium' },
  });
});

// OpenCode 2.2.5 unloads a location's services 60 minutes after its last
// session activity and boots them again only for the next request; the
// celestial plugin, whose observer delivers inbox mail on idle, is one of
// them. The private server keeps its agent's location for its whole life,
// fresh or resumed, whatever else its canonical config says.
for (const [kind, args] of [['fresh', ['--standalone', '--auto', '--prompt', 'kickoff']], ['resumed', ['--standalone', '--auto', '--session', 'ses_SavedNative']]]) {
  test(`the private server never unloads its location (${kind})`, async () => {
    const result = await run({}, args);
    assert.equal(result.code, 0, result.output);
    const { experimental, ...served } = result.rows.find(row => row.event === 'serve').config;
    assert.deepEqual(experimental, { location_idle_timeout: false });
    assert.deepEqual(served, result.config, 'everything else reaches the server exactly as validated');
  });
}

// The setting is only as good as the native decoder: 2.2.5 silently drops an
// invalid value (true, a misspelt key) from a config document. Where the
// binary is installed, the server's exact value must survive it.
test('the native config decoder keeps the server location setting', async (t) => {
  // Under tests/run.sh, past the suite fence's opencode sentinel: this check
  // runs the installed binary isolated (private HOME and XDG, --standalone).
  const fence = process.env.CEL_SUITE_FENCE ? path.join(process.env.CEL_SUITE_FENCE, '.fence-bin') : null;
  const binary = (process.env.PATH ?? '').split(':').filter(dir => dir !== fence).map(dir => path.join(dir, 'opencode')).find(file => path.isAbsolute(file) && existsSync(file));
  if (!binary) { t.skip('opencode not installed'); return; }
  const { rows } = await run({}, ['--standalone', '--auto']);
  const { experimental } = rows.find(row => row.event === 'serve').config;
  const dir = await mkdtemp(path.join(os.tmpdir(), 'cel-opencode-decoder-'));
  try {
    const env = { PATH: process.env.PATH, HOME: dir, XDG_CONFIG_HOME: path.join(dir, 'config'), XDG_DATA_HOME: path.join(dir, 'data'),
      XDG_STATE_HOME: path.join(dir, 'state'), XDG_CACHE_HOME: path.join(dir, 'cache'), OPENCODE_DISABLE_AUTOUPDATE: '1',
      OPENCODE_DISABLE_MODELS_FETCH: '1', OPENCODE_DISABLE_DEFAULT_PLUGINS: '1', OPENCODE_CONFIG_CONTENT: JSON.stringify({ experimental }) };
    // --standalone: a private server, never the box's background service.
    const listed = spawnSync(binary, ['debug', 'config', '--standalone'], { cwd: dir, env, encoding: 'utf8', timeout: 30000 });
    assert.equal(listed.status, 0, listed.stderr);
    const documents = JSON.parse(listed.stdout).filter(entry => entry.type === 'document');
    assert.deepEqual(documents.map(entry => entry.info.experimental), [{ location_idle_timeout: false }]);
  } finally { await rm(dir, { recursive: true, force: true }); }
});

test('unfinished migration never attaches or creates a session', async () => {
  const result = await run({ CEL_FIXTURE_MIGRATION: 'required' });
  assert.notEqual(result.code, 0);
  assert.ok(!result.rows.some(row => row.event === 'tui'));
  assert.equal(reasonOf(result), 'migration_incomplete', result.output);
});

test('native server, model and agent override flags refuse before native startup', async () => {
  for (const [args, reason] of [[['--server', 'http://127.0.0.1:1'], 'unsupported_argument'], [['--model', 'other/model'], 'unsupported_argument'], [['--agent', 'other'], 'unsupported_argument'], [['--continue'], 'unsupported_argument'], [['--session', 'ses_one', '--session', 'ses_two'], 'session_argument']]) {
    const result = await run({}, args);
    assert.notEqual(result.code, 0);
    assert.equal(result.rows.length, 0);
    assert.equal(reasonOf(result), reason, result.output);
  }
});

// A restart proves its relaunch line with --check before stopping the agent
// the line replaces: the same config, location and argv admission, nothing
// native started.
test('--check admits the canonical resume line without starting a native process', async () => {
  const result = await run({}, ['--standalone', '--auto', '--session', 'ses_SavedNative'], false, undefined, { check: true });
  assert.equal(result.code, 0, result.output);
  assert.equal(result.rows.length, 0);
  assert.equal(result.output, '');
});

test('--check refuses what launch refuses, before native startup', async () => {
  for (const [args, reason] of [[['--model', 'other/model'], 'unsupported_argument'], [['--session', 'ses_one', '--session', 'ses_two'], 'session_argument']]) {
    const result = await run({}, args, false, undefined, { check: true });
    assert.notEqual(result.code, 0);
    assert.equal(result.rows.length, 0);
    assert.equal(reasonOf(result), reason, result.output);
  }
  const unscoped = await run({ CEL_OPENCODE_AGENT: 'cel-other' }, ['--standalone', '--auto'], false, undefined, { check: true });
  assert.equal(reasonOf(unscoped), 'config_contract', unscoped.output);
});

test('a second launcher in the line is refused as unsupported_argument, in check and launch alike', async () => {
  for (const check of [true, false]) {
    const result = await run({}, ['--standalone', '--auto', '--session', 'ses_SavedNative'], false, undefined, { check, nested: true });
    assert.notEqual(result.code, 0);
    assert.equal(result.rows.length, 0);
    assert.equal(reasonOf(result), 'unsupported_argument', result.output);
  }
});

test('terminating the owned parent stops both exact native children', async () => {
  const result = await run({ CEL_FIXTURE_TUI_EXIT: '0' }, ['--standalone', '--auto'], true);
  assert.notEqual(result.code, 0);
  assert.ok(result.rows.some(row => row.event === 'serve'));
  assert.ok(result.rows.some(row => row.event === 'tui'));
});

const source = { providerKey: 'openai-codex:0.159.0', schemaVersion: 14, updatedAt: 1 };
const catalog = { schemaVersion: 1, sources: [{ ...source, hashVerification: 'not_verified' }], excluded: [], models: [
  { ...structuredClone(PINNED_CATALOG.models[0]), source, thinking: { mode: 'effort', efforts: ['low', 'medium', 'high'] } },
  { id: 'claude-advertised-fixture', name: 'Advertised fixture', providerID: 'ompgw-claude', api: 'anthropic-messages', source: { kind: 'gateway-advertised' } },
] };

test('catalog native resume carries the actual eligible selection and exact existing ID into private handoff', async () => {
  for (const selection of [
    { providerID: 'ompgw-codex', id: 'gpt-6.1-sol', variant: 'high' },
    { providerID: 'ompgw-claude', id: 'claude-advertised-fixture' },
  ]) {
    const result = await run({ CEL_FIXTURE_SELECTION: JSON.stringify(selection) }, ['--standalone', '--auto', '--session', 'ses_SavedNative'], false, catalog);
    assert.equal(result.code, 0, result.output);
    const tui = result.rows.find(row => row.event === 'tui');
    assert.deepEqual(tui.handoff.model, selection);
    assert.equal(tui.handoff.sessionID, 'ses_SavedNative');
    assert.ok(tui.args.includes('ses_SavedNative'));
  }
});

test('catalog launch refuses foreign native models and mutated exact capability limits', async () => {
  for (const [mode, reason] of [['foreign', 'model_unscoped'], ['wrong-limits', 'model_contract']]) {
    const result = await run({ CEL_FIXTURE_MODELS: mode }, ['--standalone', '--auto'], false, catalog);
    assert.notEqual(result.code, 0);
    assert.ok(!result.rows.some(row => row.event === 'tui'));
    assert.equal(reasonOf(result), reason, result.output);
  }
});
