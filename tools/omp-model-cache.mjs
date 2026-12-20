import { existsSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';
// The OMP model_cache (~/.omp/agent/models.db): THE source of the capability
// data (context window, max output, reasoning, thinking efforts) the gateway's
// writers give every published Claude and Codex id. ONE module: the Pi helper
// (tools/pi/codex-catalog.mjs), omp's writer (this file's CLI, run by
// lib/gateway.sh), tools/opencode/catalog.mjs and tools/opencode/model-contract.mjs
// all read its rows through what is exported here.
//
// OMP 18.x writes 13 or 14 depending on which binary refreshed the cache last;
// 18.16 writes 15. The fields read here keep their meaning in all three: id,
// name, provider, api, reasoning, input, contextWindow, maxTokens, thinking
// {mode, efforts, supportsDisplay, prefixBinding} and identity.family. Version
// 15 marks a non-chat model with `kind` (e.g. "image") where older rows used
// `type`, so readers treat either as the model's kind.
//
// Any other version is refused, loudly: before adding a number, compare a row
// of that version against these fields.
export const OMP_MODEL_CACHE_VERSIONS = Object.freeze([13, 14, 15]);

// A model_cache version for a refusal message: an integer, never raw cache data.
export const cacheVersionLabel = version => Number.isSafeInteger(version) ? String(version) : 'non-integer';

// THE ROW KEYS (model_cache.provider_id) read, one pattern for every reader: a
// family alone (`anthropic`), with the client version that fetched it
// (`openai-codex:0.159.0`), or with the catalog format tag OMP writes before
// that version since 19.x (`openai-codex:models-v2:0.179.0`). A key of these
// families in any other shape is not read.
export const CACHE_SOURCE_KEY = /^(anthropic|openai-codex)(?::(?:models-v2:)?([0-9]+(?:\.[0-9]+)*)(?:[-+][A-Za-z0-9.-]+)?)?$/;

// A row key's family and client version ([] for a family alone), or null.
export function cacheSource(key) {
  const match = typeof key === 'string' && key.length <= 128 ? CACHE_SOURCE_KEY.exec(key) : null;
  if (!match) return null;
  const version = match[2] === undefined ? [] : match[2].split('.').map(Number);
  return version.every(Number.isSafeInteger) ? { family: match[1], version } : null;
}

// Newer client version first; a missing part counts as 0.
export function compareCacheVersions(a, b) {
  for (let i = 0; i < Math.max(a.length, b.length); i++) {
    const d = (b[i] ?? 0) - (a[i] ?? 0);
    if (d) return d;
  }
  return 0;
}

// What a client sends and selects. Codex's catalog also lists `audio` input
// and a `persistent` effort (with an effortMap naming its wire value) that no
// client level selects: a reader keeps the inputs and efforts below and drops
// the rest. An effortMap that renames a kept effort is refused, never guessed.
export const CLIENT_INPUTS = Object.freeze(['text', 'image']);
export const THINKING_EFFORTS = Object.freeze(['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max']);

export function clientInput(input) {
  if (!Array.isArray(input) || new Set(input).size !== input.length) return null;
  const kept = input.filter((value) => CLIENT_INPUTS.includes(value));
  return kept.includes('text') ? kept : null;
}

export function clientEfforts(thinking) {
  if (thinking === null || typeof thinking !== 'object' || !Array.isArray(thinking.efforts)) return null;
  const { efforts, effortMap } = thinking;
  if (new Set(efforts).size !== efforts.length) return null;
  const kept = efforts.filter((effort) => THINKING_EFFORTS.includes(effort));
  if (effortMap !== undefined && (effortMap === null || typeof effortMap !== 'object' || Array.isArray(effortMap)
    || Object.keys(effortMap).some((effort) => kept.includes(effort)))) return null;
  return kept.length ? kept : null;
}

// The authoritative Claude and Codex rows, read-only. Python is already a
// gateway dependency: mode=ro never creates a DB, and query_only plus one
// transaction keep a consistent WAL snapshot. Only these capability fields
// leave the subprocess, never auth or provider options held elsewhere in the
// cached JSON.
const ROW_FIELDS = ['id', 'name', 'provider', 'api', 'type', 'kind', 'reasoning', 'input', 'contextWindow', 'maxTokens', 'thinking', 'cost', 'tokenizer'];
export function readCacheRows(database) {
  const code = `import json, pathlib, sqlite3, sys
with sqlite3.connect(pathlib.Path(sys.argv[1]).resolve().as_uri() + '?mode=ro', uri=True, timeout=2) as db:
 db.execute('PRAGMA query_only = ON')
 db.execute('BEGIN')
 rows = db.execute("SELECT provider_id, version, updated_at, authoritative, models FROM model_cache WHERE provider_id IN ('anthropic', 'openai-codex') OR provider_id GLOB 'anthropic:*' OR provider_id GLOB 'openai-codex:*'").fetchall()
 fields = json.loads(sys.argv[2])
 output = []
 for provider, version, updated, authoritative, raw in rows:
  if authoritative != 1:
   continue
  models = json.loads(raw)
  if not isinstance(models, list) or any(not isinstance(model, dict) for model in models):
   raise ValueError('Invalid authoritative model array')
  output.append({'provider': provider, 'version': version, 'updated': updated, 'models': [{key: model[key] for key in fields if key in model} for model in models]})
 print(json.dumps(output))
`;
  const child = spawnSync('python3', ['-c', code, database, JSON.stringify(ROW_FIELDS)], { encoding: 'utf8', timeout: 5000, maxBuffer: 16 * 1024 * 1024 });
  if (child.error || child.status !== 0) throw new Error('Cannot read authoritative OMP model cache read-only');
  return JSON.parse(child.stdout);
}

// THE ROW A FAMILY'S DATA COMES FROM: its newest authoritative row - highest
// client version, then newest updated_at. A row of the family whose key this
// module does not read, a bad timestamp, a schema version not in
// OMP_MODEL_CACHE_VERSIONS, or two equally new rows that disagree all refuse,
// loudly: no reader falls back to an older or a guessed row.
export function newestCacheRow(rows, family) {
  const label = family === 'anthropic' ? 'Anthropic' : 'Codex';
  const candidates = [];
  for (const row of rows) {
    if (row.provider !== family && !row.provider.startsWith(`${family}:`)) continue;
    const source = cacheSource(row.provider);
    if (!source || source.family !== family) throw new Error(`Unsupported authoritative ${label} cache source`);
    if (!Number.isSafeInteger(row.updated) || row.updated < 0) throw new Error('Invalid authoritative cache timestamp');
    candidates.push({ row, version: source.version });
  }
  const order = (a, b) => compareCacheVersions(a.version, b.version) || b.row.updated - a.row.updated;
  candidates.sort(order);
  if (!candidates.length) return;
  const [first, second] = candidates;
  if (!OMP_MODEL_CACHE_VERSIONS.includes(first.row.version)) {
    throw new Error(`Unsupported authoritative OMP cache schema ${cacheVersionLabel(first.row.version)} for ${family} (this Celestial reads ${OMP_MODEL_CACHE_VERSIONS.join(', ')})`);
  }
  if (second && order(first, second) === 0 && JSON.stringify(first.row.models) !== JSON.stringify(second.row.models)) {
    throw new Error(`Conflicting authoritative OMP cache sources for ${family}`);
  }
  return first.row;
}

// omp's writer: `node omp-model-cache.mjs <models.db> <anthropic|openai-codex>`
// prints the family's newest row's models (the fields above, as OMP wrote
// them), [] when the cache or the row is absent. A refusal prints
// {"error": <fixed message>} on stderr and exits 1; never cached data.
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const [database, family] = process.argv.slice(2);
    if (process.argv.length !== 4 || !['anthropic', 'openai-codex'].includes(family)) throw new Error('Usage: omp-model-cache.mjs <models.db> <anthropic|openai-codex>');
    const row = existsSync(database) ? newestCacheRow(readCacheRows(database), family) : undefined;
    process.stdout.write(`${JSON.stringify(row ? row.models : [])}\n`);
  } catch (error) {
    process.stderr.write(`${JSON.stringify({ error: error.message })}\n`);
    process.exitCode = 1;
  }
}
