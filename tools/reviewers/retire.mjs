import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { reviewerRetirementPaths, reviewerRoleFile } from './retirement-protocol.mjs';
import { INBOX_WATCH_PROGRAMS, inboxWatchShape } from './inbox-watch-programs.mjs';

// Only the shell entrypoint holds the launcher's per-record flock. This module
// owns one supported Rex kill; it never signals a PID or releases a checkout.
class Refusal extends Error {
  constructor(reason, status = 'unknown') { super(reason); this.status = status; }
}
const requireProof = (condition, reason, status = 'unknown') => { if (!condition) throw new Refusal(reason, status); };
const sha = bytes => crypto.createHash('sha256').update(bytes).digest('hex');
const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const timestamp = value => typeof value === 'string' ? Date.parse(value) : NaN;
const uid = process.getuid();
const MAX_NATIVE = 64 * 1024 * 1024;
// What ownedFile read, for tests and for the cost of a lookup: files and bytes.
export const readStats = { files: 0, bytes: 0 };

function noSymlinks(filename) {
  requireProof(path.isAbsolute(filename), 'non_absolute_evidence_path');
  let current = path.parse(filename).root;
  for (const part of filename.split(path.sep).filter(Boolean)) {
    current = path.join(current, part);
    requireProof(!fs.lstatSync(current).isSymbolicLink(), 'symlinked_evidence_path');
  }
}
function ownedFile(filename, limit = MAX_NATIVE, privateMode = false) {
  noSymlinks(filename);
  const fd = fs.openSync(filename, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW);
  try {
    const before = fs.fstatSync(fd);
    requireProof(before.isFile() && before.uid === uid && before.size <= limit, 'unsafe_evidence_file');
    requireProof((before.mode & (privateMode ? 0o077 : 0o022)) === 0, 'unsafe_evidence_permissions');
    const bytes = fs.readFileSync(fd);
    readStats.files++; readStats.bytes += bytes.length;
    const after = fs.fstatSync(fd);
    const named = fs.lstatSync(filename);
    requireProof(before.dev === after.dev && before.ino === after.ino && before.size === after.size && before.mtimeMs === after.mtimeMs && named.ino === after.ino && named.dev === after.dev, 'evidence_changed_during_read');
    return { bytes, hash: sha(bytes), size: bytes.length, dev: before.dev, ino: before.ino };
  } finally { fs.closeSync(fd); }
}
function jsonFile(filename, privateMode = false, limit = MAX_NATIVE) {
  const evidence = ownedFile(filename, limit, privateMode);
  return { ...evidence, value: JSON.parse(evidence.bytes.toString('utf8')) };
}
function command(bin, args, { json = true, cwd, env } = {}) {
  const result = spawnSync(bin, args, { cwd, env, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 15000, maxBuffer: 2 * 1024 * 1024 });
  if (result.error || result.status !== 0) throw new Refusal(commandFailure(bin, args, result));
  return json ? JSON.parse(result.stdout) : result.stdout;
}
// A failed command says which and why - `command_failed: cel inbox count:
// mailbox ... is not this agent's ...` - so a refusal that starts failing
// every retirement is read off the result, not reproduced by hand: the
// program and its first two words, and the first line it wrote to stderr,
// else to stdout (cel's own refusals go there, as die does), else how it
// ended - colour and status marks dropped, on one bounded line.
function commandFailure(bin, args, result) {
  const cel = bin === 'bash' && /(^|\/)bin\/cel$/.test(args[0] ?? '');
  const label = [cel ? 'cel' : path.basename(bin), ...(cel ? args.slice(1) : args).filter(arg => !arg.startsWith('-')).slice(0, 2)].join(' ');
  const first = text => String(text ?? '').replace(/\x1b\[[0-9;]*m/g, '').split('\n').map(line => line.trim().replace(/^[✗!✓]\s+/, '')).find(Boolean);
  const why = result.error ? (result.error.code || result.error.message) : first(result.stderr) ?? first(result.stdout) ?? (result.signal ? `killed by ${result.signal}` : `exit ${result.status}`);
  const text = why.startsWith(`${label}: `) ? why.slice(label.length + 2) : why;
  return `command_failed: ${label}: ${text.replace(/\s+/g, ' ')}`.slice(0, 300);
}
function selectedEnv(pid) {
  // Values outside this launch-identity allowlist never leave /proc parsing.
  const allowed = new Set(['CEL_AGENT_NAME', 'CEL_ROLE', 'CEL_ROLE_FILE', 'CEL_WORKSPACE', 'CEL_ROOT', 'CEL_REX_RECORD', 'CEL_PI_ROOT', 'PI_CODING_AGENT_DIR', 'CEL_WATCH_PARENT_POLL']);
  const result = {};
  for (const entry of fs.readFileSync(`/proc/${pid}/environ`, 'utf8').split('\0')) {
    const equal = entry.indexOf('=');
    const key = entry.slice(0, equal);
    if (allowed.has(key)) result[key] = entry.slice(equal + 1);
  }
  // Pi on its default root is launched without the variable (lib/run.sh _run_launch_env); the launch still says which root
  if (result.PI_CODING_AGENT_DIR === undefined && result.CEL_PI_ROOT !== undefined) result.PI_CODING_AGENT_DIR = result.CEL_PI_ROOT;
  return result;
}
function processIdentity(pid) {
  const stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8');
  const end = stat.lastIndexOf(') ');
  requireProof(end > 0, 'malformed_kernel_identity');
  const fields = stat.slice(end + 2).trim().split(/\s+/);
  const status = fs.readFileSync(`/proc/${pid}/status`, 'utf8');
  requireProof(Number(status.match(/^Uid:\s+(\d+)/m)?.[1]) === uid, 'foreign_process');
  const argv = fs.readFileSync(`/proc/${pid}/cmdline`, 'utf8').split('\0').filter(Boolean);
  const cwd = fs.readlinkSync(`/proc/${pid}/cwd`);
  const exe = fs.readlinkSync(`/proc/${pid}/exe`);
  // A program removed while it runs reads `<path> (deleted)`; the kernel's
  // link count (0) tells it from a file merely named so.
  const exeUnlinked = exe.endsWith(' (deleted)') && fs.statSync(`/proc/${pid}/exe`).nlink === 0;
  const p = { pid, start: fields[19], ppid: Number(fields[1]), pgrp: Number(fields[2]), comm: stat.slice(stat.indexOf('(') + 1, end), argv, cwd, exe, exeUnlinked, env: selectedEnv(pid), deleted: [] };
  requireProof(/^\d+$/.test(p.start), 'malformed_kernel_identity');
  // Open files whose name is gone, with their open flags: judged with the
  // launch (validatedProcessEvidence). A deleted file shows as
  // `<path> (deleted)`, a memfd as `/memfd:<name> (deleted)`; anon_inode:,
  // socket: and pipe: entries were never files and carry no suffix.
  for (const fd of fs.readdirSync(`/proc/${pid}/fd`)) {
    let target, info;
    try {
      target = fs.readlinkSync(`/proc/${pid}/fd/${fd}`);
      if (target.endsWith(' (deleted)')) info = fs.readFileSync(`/proc/${pid}/fdinfo/${fd}`, 'utf8');
    } catch (error) { if (error.code === 'ENOENT') continue; throw error; }
    if (info === undefined) continue;
    const flags = info.match(/^flags:\s+([0-7]+)$/m)?.[1];
    requireProof(flags !== undefined, 'malformed_kernel_identity');
    p.deleted.push({ target, flags: parseInt(flags, 8) });
  }
  return p;
}
// A plane source file an update replaced under a running process (bash keeps
// its script open: a watcher's `bin/cel` after `cel update`): bin/*, lib/*.sh
// or tools/** of exactly the launch's installed root, open read-only, whose
// path holds a regular file again (replaced, not removed) that git tracks in
// that root. Nothing else - review checkouts, evidence, /tmp, memfd, a file
// written through the fd, one removed or never part of the plane - is this.
function replacedPlaneSource({ target, flags } = {}, rootPath) {
  if (typeof target !== 'string' || !Number.isInteger(flags) || (flags & 3) !== 0) return false; // O_ACCMODE == O_RDONLY
  const file = target.slice(0, -' (deleted)'.length);
  if (!path.isAbsolute(rootPath) || rootPath === path.sep || !path.isAbsolute(file) || path.normalize(file) !== file) return false;
  const rel = path.relative(rootPath, file);
  if (!rel || rel.startsWith('..') || path.isAbsolute(rel)) return false;
  const parts = rel.split(path.sep);
  if (!((parts[0] === 'bin' && parts.length === 2) || (parts[0] === 'lib' && parts.length === 2 && parts[1].endsWith('.sh')) || (parts[0] === 'tools' && parts.length >= 2))) return false;
  try { if (!fs.lstatSync(file).isFile()) return false; } catch { return false; }
  const git = spawnSync('git', ['-C', rootPath, 'ls-files', '--error-unmatch', '--', rel], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], timeout: 5000, env: fixedGitEnv() });
  return !git.error && git.status === 0 && git.stdout.trim() === rel;
}
// A commit of exactly the launch's installed root, by its git: what a removed
// runtime folder must be named for (inbox-watch-programs.mjs).
function rootCommit(rootPath, commit) {
  if (!path.isAbsolute(rootPath) || rootPath === path.sep) return false;
  const git = spawnSync('git', ['-C', rootPath, 'cat-file', '-e', `${commit}^{commit}`], { stdio: 'ignore', timeout: 5000, env: fixedGitEnv() });
  return !git.error && git.status === 0;
}
// An MCP server a declared npm tool (externals.yaml npm_tools) runs for the
// runtime. Every path is derived from the node that runs the runtime itself
// (root.exe, the kernel's answer): the child must be that same node binary,
// run as `<its bin dir>/node <its bin dir>/<bin> <args>` where the bin
// resolves into <its prefix>/lib/node_modules/<package> at exactly the
// pinned version. The launch's runtime config (pi's mcp.json) is
// agent-writable, so it only has to name that same argv - it never
// supplies a path. LIMIT: the node prefix (a mise install) is writable by
// this user, so these checks prove which package path runs, not that its
// files were not edited after npm installed them.
// declaration: ['npm-mcp', tool, package, version, bin, config-dir env, config file, args]
function registeredNpmMcp(p, root, declaration) {
  const [kind, tool, pkg, version, bin, envKey, configFile, args = ''] = declaration;
  if (kind !== 'npm-mcp' || !tool || !pkg || !version || !bin || !configFile || configFile.includes('/') || configFile.startsWith('.')) return false;
  const dir = root.env[envKey];
  if (typeof dir !== 'string' || !path.isAbsolute(dir)) return false;
  try {
    const node = fs.realpathSync(root.exe);
    if (path.basename(node) !== 'node' || fs.realpathSync(p.exe) !== node) return false;
    const binDir = path.dirname(node), pkgDir = path.join(path.dirname(binDir), 'lib', 'node_modules', pkg);
    const manifest = JSON.parse(fs.readFileSync(path.join(pkgDir, 'package.json'), 'utf8'));
    const target = typeof manifest.bin === 'string' ? manifest.bin : manifest.bin?.[bin];
    if (manifest.name !== pkg || manifest.version !== version || typeof target !== 'string') return false;
    const expected = [path.join(binDir, 'node'), path.join(binDir, bin), ...args.split(' ').filter(Boolean)];
    if (fs.realpathSync(expected[1]) !== fs.realpathSync(path.join(pkgDir, target))) return false;
    const entry = JSON.parse(fs.readFileSync(path.join(dir, configFile), 'utf8'))?.mcpServers?.[tool];
    if (!object(entry) || !Array.isArray(entry.args)) return false;
    return JSON.stringify([entry.command, ...entry.args]) === JSON.stringify(expected) && JSON.stringify(p.argv) === JSON.stringify(expected);
  } catch { return false; }
}
function liveGeneration(p) {
  try {
    const text = fs.readFileSync(`/proc/${p.pid}/stat`, 'utf8');
    const fields = text.slice(text.lastIndexOf(') ') + 2).trim().split(/\s+/);
    return fields[19] === p.start; // Zombies are not proven exited/reaped.
    // ESRCH: the stat file was opened, then the task was reaped before the read.
  } catch (error) { if (error.code === 'ENOENT' || error.code === 'ESRCH') return false; throw error; }
}
function descendants(root) {
  const out = [], seen = new Set(), queue = [root];
  while (queue.length) {
    const pid = queue.shift();
    requireProof(!seen.has(pid) && seen.size < 256, 'unbounded_or_changed_process_tree');
    seen.add(pid);
    const p = processIdentity(pid); out.push(p);
    const children = new Set();
    for (const tid of fs.readdirSync(`/proc/${pid}/task`)) {
      const content = fs.readFileSync(`/proc/${pid}/task/${tid}/children`, 'utf8').trim();
      if (content) for (const child of content.split(/\s+/)) children.add(Number(child));
    }
    queue.push(...[...children].sort((a, b) => a - b));
  }
  for (const p of out.slice(1)) requireProof(seen.has(p.ppid), 'reparented_process_tree');
  return out;
}
export function validatedProcessEvidence(tree, r, declared, rootPath) {
  const root = tree[0];
  const watchers = new Set(), rustWatchers = new Set(), pollSleeps = new Set();
  const sameLaunch = p => p.env.CEL_REX_RECORD === root.env.CEL_REX_RECORD && p.env.CEL_ROOT === rootPath && p.env.CEL_AGENT_NAME === r.name && p.env.CEL_ROLE === 'reviewer' && p.env.CEL_WORKSPACE === r.workspace;
  const deletedOk = p => (p.deleted || []).every(target => sameLaunch(p) && replacedPlaneSource(target, rootPath));
  requireProof(deletedOk(root), 'open_deleted_artifact', 'protected');
  for (const p of tree.slice(1)) {
    requireProof(BigInt(p.start) >= BigInt(root.start) && sameLaunch(p), 'unowned_descendant', 'protected');
    requireProof(deletedOk(p), 'open_deleted_artifact', 'protected');
    const a = p.argv;
    // A watcher is the runtime's direct child in either shape
    // (inbox-watch-programs.mjs): bash, or the one-process Rust watcher.
    // THREAT MODEL: this check guards against ACCIDENTS - retiring a reviewer
    // that is still working because some process under it was misread - not
    // against a malicious agent of the same user. That agent can already
    // signal the reviewer directly, and ~/.local/share/cel/bin is writable by
    // this user: a binary planted at bin/<a real commit>/cel, run as
    // `current/cel inbox watch ...` and unlinked, passes as a watcher whose
    // runtime folder `cel update` pruned. That was spoofable before the
    // removed-runtime case too (plant it, run it, leave it); no content hash
    // is taken, by decision.
    const watch = inboxWatchShape(p, rootPath, commit => rootCommit(rootPath, commit));
    if (p.ppid === root.pid && watch) {
      const options = watch.options, pairs = new Map();
      for (let i = 0; i < options.length;) {
        const key = options[i++];
        requireProof(['--for', '--workspace', '--parent', '--all-workspaces'].includes(key) && !pairs.has(key), 'unknown_inbox_watcher', 'protected');
        const value = key === '--all-workspaces' ? true : options[i++];
        requireProof(value !== undefined, 'unknown_inbox_watcher', 'protected');
        pairs.set(key, value);
      }
      requireProof(!pairs.has('--for') || pairs.get('--for') === r.name, 'foreign_inbox_watcher', 'protected');
      requireProof(pairs.get('--parent') === String(root.pid) && p.pgrp === p.pid, 'unbound_inbox_watcher', 'protected');
      watchers.add(p.pid);
      if (watch.shape === 'rust') rustWatchers.add(p.pid);
      continue;
    }
    // A shell function in the watcher pipeline inherits the watcher's argv;
    // its own descendants remain in that exact detached watcher process group.
    const watcher = tree.find(w => watchers.has(w.pid) && w.pgrp === p.pgrp);
    // The Rust watcher starts no process at all: anything it started, or in
    // its group, is no part of it.
    requireProof(!rustWatchers.has(p.ppid) && !(watcher && rustWatchers.has(watcher.pid)), 'unknown_watcher_child', 'protected');
    if (watcher) {
      const basename = path.basename(a[0] || '');
      const ancestor = tree.find(x => x.pid === p.ppid);
      requireProof(ancestor && ancestor.pgrp === watcher.pgrp, 'unbound_watcher_child', 'protected');
      // The parent is followed by the tail (`-s <poll> --pid=<root>`), or, by
      // a tail without `--pid`, by the watcher shell polling with sleep.
      // Watchers started before either still run a poller subshell, whose
      // sleep is the same poll one level down.
      const poll = root.env.CEL_WATCH_PARENT_POLL || '5';
      const poller = ancestor.pid === watcher.pid || (ancestor.ppid === watcher.pid && JSON.stringify(ancestor.argv) === JSON.stringify(watcher.argv));
      const sleep = basename === 'sleep' && a.length === 2 && a[1] === poll && /^(?:[1-9]|[1-5][0-9]|60|0\.[0-9]+)$/.test(poll) && poller && !tree.some(child => child.ppid === p.pid);
      const follow = ['-s', poll, `--pid=${root.pid}`];
      const files = a.slice(4, 7).every((v, i) => v === follow[i]) ? a.slice(7) : a.slice(4);
      const tail = basename === 'tail' && a.length >= 5 && a[1] === '-n' && a[2] === '0' && a[3] === '-F' && files.length > 0 && files.every(filename => path.isAbsolute(filename) && filename.endsWith('.jsonl'));
      // The jq program is one a release started its watcher with, by exact
      // hash: lib/inbox.sh no longer holds it.
      const jq = ['jq', 'jaq'].includes(basename) && a.length === 10 && a[1] === '-nRr' && a[2] === '--unbuffered' && a[3] === '--arg' && a[4] === 'who' && a[5] === r.name && a[6] === '--arg' && a[7] === 'dir' && path.isAbsolute(a[8]) && a[8].endsWith('/') && INBOX_WATCH_PROGRAMS.has(sha(a[9]));
      const shell = watch?.shape === 'bash' && JSON.stringify(a) === JSON.stringify(watcher.argv);
      requireProof(sleep || tail || jq || shell, 'unknown_watcher_child', 'protected');
      if (sleep) pollSleeps.add(p.pid);
      continue;
    }
    // Pi starts an MCP server detached, leading its own process group (and
    // session); a helper agents.yaml declares stays in the runtime's group.
    const mcp = p.ppid === root.pid && declared.some(declaration => {
      if (declaration[0] === 'npm-mcp') return (p.pgrp === root.pgrp || p.pgrp === p.pid) && registeredNpmMcp(p, root, declaration);
      if (p.pgrp !== root.pgrp) return false;
      const [bin, suffix] = declaration;
      const expected = `${process.env.HOME}${suffix}`;
      if (a.length !== 2 || path.basename(a[0]) !== bin || !fs.existsSync(expected) || !fs.existsSync(a[1])) return false;
      return fs.realpathSync(a[1]) === fs.realpathSync(expected);
    });
    requireProof(mcp, 'active_or_unknown_descendant', 'protected');
  }
  const stable = [root, ...tree.slice(1).filter(p => !pollSleeps.has(p.pid)).sort((a, b) => a.pid - b.pid)];
  return {
    processes: stable.map(p => ({ pid: p.pid, start: p.start, ppid: p.ppid, pgrp: p.pgrp, comm: p.comm, cwd: p.cwd, exe: p.exe, argvHash: sha(JSON.stringify(p.argv)) })),
    watcherGroups: tree.filter(p => watchers.has(p.pid)).map(p => ({ pgrp: p.pgrp, leader: p.pid, start: p.start })).sort((a, b) => a.pgrp - b.pgrp),
  };
}

function watcherGroupPresent(pgrp) {
  requireProof(Number.isInteger(pgrp) && pgrp > 1, 'invalid_owned_watcher_group');
  try { process.kill(-pgrp, 0); return true; } catch (error) {
    if (error.code === 'ESRCH') return false;
    if (error.code === 'EPERM') return true;
    throw error;
  }
}
function retirementProcessesPresent(evidence) {
  requireProof(Array.isArray(evidence.processes) && evidence.processes.length > 0 && Array.isArray(evidence.watcherGroups), 'incomplete_retirement_process_proof');
  return evidence.processes.some(liveGeneration) || evidence.watcherGroups.some(group => watcherGroupPresent(group.pgrp));
}

function nativeStructure(bytes, cwd) {
  requireProof(bytes.length > 0 && bytes.at(-1) === 10, 'truncated_native_history');
  const text = bytes.toString('utf8');
  requireProof(Buffer.from(text).equals(bytes), 'invalid_native_encoding');
  const entries = text.trimEnd().split('\n').map(line => JSON.parse(line));
  const header = entries.shift();
  requireProof(header?.type === 'session' && header.version === 3 && typeof header.id === 'string' && header.id.length > 0 && header.cwd === cwd, 'unsupported_native_header');
  const byId = new Map();
  for (const e of entries) {
    requireProof(object(e) && typeof e.id === 'string' && e.id.length > 0 && !byId.has(e.id) && Number.isFinite(timestamp(e.timestamp)), 'malformed_native_entry');
    requireProof(e.parentId === null || (typeof e.parentId === 'string' && byId.has(e.parentId)), 'unknown_native_branch');
    byId.set(e.id, e);
  }
  requireProof(entries.length > 0, 'empty_native_history');
  return { header, entries, byId };
}

// The custom entries pi extensions (tools/pi/extensions.txt) append to a
// session hold their state; each is replayed last-write-wins along the branch
// (the extension's own restore), so every entry must have the writer's exact
// shape and the latest one per extension must be idle. Known writers:
// - pi-background-tasks `pipeline-anthropic-cache-retention`: a preference.
// - @plannotator/pi-extension `plannotator` (persistState): idle is phase
//   `idle` with nothing of a phase left and no plan-mode-off notice still owed
//   to the model (`idleNoticePending`); planning/executing/reviewing is plan
//   mode on, awaiting the owner or a plan. Its `plannotator-handoff` and
//   `plannotator-execute` markers only exist around plan mode: unknown.
// - @juicesharp/rpiv-todo `rpiv-todo-state` (TaskDetails): a `pending` or
//   `in_progress` item is work the reviewer set itself and did not finish.
// - pi-subagents `subagent_supervisor_reply` / `subagent_watchdog_warning`: a
//   child run was asked about, or flagged; nothing here proves it over -
//   unknown. (A running subagent or background task is also a live
//   descendant, or a background-store task, and keeps the reviewer there.)
// pi-statusline, pi-memory, pi-web-search and pi-anthropic-auth append none.
// Pi itself appends `codemode-store` ({ set, delete }): the values a codemode
// script stored for a later one, written only once that script has finished.
const PLANNOTATOR_KEYS = ['framingDelivered', 'idleNoticePending', 'lastSubmittedPath', 'phase', 'phaseAddedTools', 'savedState'];
const TODO_STATUSES = ['pending', 'in_progress', 'completed', 'deleted'];
const TODO_ACTIONS = ['create', 'update', 'list', 'get', 'delete', 'clear'];
const onlyKeys = (value, required, optional = []) => object(value) && required.every(k => Object.hasOwn(value, k)) && Object.keys(value).every(k => required.includes(k) || optional.includes(k));
const integers = value => Array.isArray(value) && value.every(Number.isInteger);
function todoTask(t) {
  return onlyKeys(t, ['id', 'subject', 'status'], ['description', 'activeForm', 'blockedBy', 'owner', 'metadata'])
    && Number.isInteger(t.id) && t.id > 0 && typeof t.subject === 'string' && TODO_STATUSES.includes(t.status)
    && ['description', 'activeForm', 'owner'].every(k => t[k] === undefined || typeof t[k] === 'string')
    && (t.blockedBy === undefined || integers(t.blockedBy)) && (t.metadata === undefined || object(t.metadata));
}
function extensionState(e) {
  const d = e.data;
  if (e.customType === 'pipeline-anthropic-cache-retention') {
    return d?.schema_version === 'pipeline.anthropic_cache_retention.v1' && ['default', 'short', 'long'].includes(d.retention);
  }
  if (e.customType === 'plannotator') {
    if (!(onlyKeys(d, PLANNOTATOR_KEYS) && ['idle', 'planning', 'executing', 'reviewing'].includes(d.phase)
      && typeof d.framingDelivered === 'boolean' && typeof d.idleNoticePending === 'boolean'
      && (d.lastSubmittedPath === null || typeof d.lastSubmittedPath === 'string')
      && Array.isArray(d.phaseAddedTools) && d.phaseAddedTools.every(t => typeof t === 'string')
      && (d.savedState === null || object(d.savedState)))) return false;
    // returnToIdle leaves nothing of a phase behind
    return d.phase !== 'idle' || (!d.framingDelivered && d.lastSubmittedPath === null && d.savedState === null && d.phaseAddedTools.length === 0);
  }
  if (e.customType === 'codemode-store') {
    return onlyKeys(d, ['set', 'delete']) && object(d.set) && Array.isArray(d.delete) && d.delete.every(k => typeof k === 'string');
  }
  if (e.customType === 'rpiv-todo-state') {
    return onlyKeys(d, ['action', 'params', 'tasks', 'nextId'], ['error']) && TODO_ACTIONS.includes(d.action) && object(d.params)
      && Array.isArray(d.tasks) && d.tasks.every(todoTask) && Number.isInteger(d.nextId) && d.nextId > 0
      && (d.error === undefined || typeof d.error === 'string');
  }
  return false;
}

export function parseNative(bytes, cwd, verdictAt, leaf) {
  const { header, byId } = nativeStructure(bytes, cwd);
  // The persisted last append is not necessarily SessionManager's live leaf
  // after branch()/resetLeaf(). Only a native in-process attestation selects it.
  requireProof(typeof leaf === 'string' && leaf.length > 0 && byId.has(leaf), 'unattested_native_leaf', 'protected');
  const branch = [], visited = new Set();
  let current = byId.get(leaf);
  while (current) {
    requireProof(!visited.has(current.id), 'cyclic_native_branch');
    visited.add(current.id); branch.push(current);
    current = current.parentId === null ? null : byId.get(current.parentId);
  }
  branch.reverse();
  const pending = new Set(), calls = new Set(), latest = new Map();
  let lastConversation, final;
  for (const e of branch) {
    if (e.type === 'message') {
      const m = e.message;
      requireProof(object(m) && ['assistant', 'toolResult', 'user', 'system', 'bashExecution'].includes(m.role), 'unknown_native_message');
      if (m.role === 'assistant') {
        requireProof(Array.isArray(m.content), 'malformed_assistant_content');
        for (const c of m.content) {
          requireProof(object(c) && ['text', 'thinking', 'toolCall', 'image'].includes(c.type), 'unknown_assistant_content');
          if (c.type === 'toolCall') {
            requireProof(typeof c.id === 'string' && !calls.has(c.id), 'duplicate_native_tool');
            calls.add(c.id); pending.add(c.id);
          }
        }
        final = e;
      } else if (m.role === 'toolResult') {
        requireProof(typeof m.toolCallId === 'string' && pending.has(m.toolCallId), 'unmatched_native_tool_result');
        pending.delete(m.toolCallId);
      }
      if (m.role !== 'system') lastConversation = e;
    } else if (e.type === 'custom_message') {
      // Inbox and background notifications are actual work, not passive metadata.
      lastConversation = e;
    } else if (e.type === 'custom') {
      requireProof(extensionState(e), 'unknown_native_custom_state');
      latest.set(e.customType, e.data);
    } else {
      requireProof(['model_change', 'thinking_level_change', 'session_info', 'label', 'compaction', 'branch_summary', 'context_edit', 'usage'].includes(e.type), 'unknown_native_entry_type');
      if (['compaction', 'branch_summary', 'context_edit'].includes(e.type)) lastConversation = e;
    }
  }
  requireProof(pending.size === 0, 'pending_native_tools', 'protected');
  requireProof(final && lastConversation === final && final.message.stopReason === 'stop' && !final.message.content.some(c => c.type === 'toolCall'), 'native_round_not_completed', 'protected');
  requireProof(timestamp(final.timestamp) >= verdictAt && timestamp(final.timestamp) <= Date.now(), 'native_stop_not_after_verdict', 'protected');
  const plan = latest.get('plannotator');
  requireProof(!plan || plan.phase === 'idle', 'plannotator_plan_mode_active', 'protected');
  requireProof(!plan || !plan.idleNoticePending, 'plannotator_notice_owed', 'protected');
  requireProof(!(latest.get('rpiv-todo-state')?.tasks ?? []).some(t => t.status === 'pending' || t.status === 'in_progress'), 'open_todo_items', 'protected');
  return { id: header.id, leaf, final: final.id, finalAt: timestamp(final.timestamp) };
}

// Pi 1.5's footer (FooterComponent.render, modes/interactive/components/
// footer.js) under the composer: the session's cwd - `~`-relative inside
// HOME - then ` (<branch>)` in a git checkout (`detached` off a branch) and
// ` • <name>` for a named session; under it the stats line, which is Pi's
// own from its first character: optional counters (`↑<in> ↓<out> R<read>
// W<write> CH<hit%>`, a cost `$<n>` with ` (sub)` on a subscription), then
// the context usage, `<n>%/<window>` or `?/<window>` (` (auto)` while
// auto-compaction is on), then - after two or more spaces - the provider,
// model and ` • <thinking level>`; then at most one line of extension
// statuses. Only this checkout's own line is this reviewer's: another or
// longer path, a line Pi cut off, or anything else after the branch is an
// unknown footer, and so is a stats line that does not start Pi's way (an
// extension status that merely carries a usage-like token).
const PI_CWD_SUFFIX = /^(?: \(\S+\))?(?: • \S.*)?$/;
const PI_STATS_LINE = /^(?:(?:[↑↓RW]\d+(?:\.\d+)?[kM]?|CH\d+(?:\.\d+)?%|\$\d+(?:\.\d+)?(?: \(sub\))?) )*(?:\d+(?:\.\d+)?%|\?)\/\d+(?:\.\d+)?[kM]?(?: \(auto\))?(?: {2,}(\S.*))?$/;
const PI_BUSY = /working|thinking|compacting|queued|pending|retry|running/i;
function piFooterCwd(line, cwd) {
  const home = process.env.HOME ? path.resolve(process.env.HOME) : '';
  const forms = [cwd];
  if (home && home !== '/' && (cwd === home || cwd.startsWith(`${home}/`))) forms.push(`~${cwd.slice(home.length)}`);
  return forms.some(form => line.startsWith(form) && PI_CWD_SUFFIX.test(line.slice(form.length)));
}

// pi-statusline (tools/pi/extensions.txt) replaces Pi's footer with its own
// once it loads - and it loads in a Pi started through cel's launcher
// (tools/pi/install.sh), so every reviewer launched since shows it. Its
// default shape only (src/render.ts, src/powerline.ts at 0.50.0): ONE row,
// `░▒▓`, then blocks each opening with a space and closing with U+E0B4;
// within a block segments are joined by a space, each with its own prefix -
// `🤖 <model>`, `🧠 <thinking level>`, `📁 <directory>`, `🌿 <branch>`,
// `🪟 ctx <usage>/<window>`, `🕒 <time>`; a running tool shows as `⚙️ <name>`,
// a prompt as `⌨ waiting for …` and a streaming turn as `💭 thinking` - then
// at most two lines of extension statuses. Segments a narrower terminal
// cannot fit are dropped, lowest retention priority first (powerline.ts:
// time, thinking level, directory, then branch, model and context last), so
// an idle reviewer's 80-column pane shows no directory. Its checkout is then
// proven by the block's foreground process and that process's cwd, and the
// row is this extension's idle row only when the drop is the extension's
// own: neither the thinking level nor the time left, the row within the
// terminal's width (the composer rules', which Pi draws across it), and the
// block this checkout's directory would add - ` 📁 <dir>` and a separator,
// five columns and the directory, in every form the extension may show it -
// wider than what is left. (That cost is the default palette's and compact
// density's; a custom palette can merge the block into a neighbour's and cozy
// density widens it, and either only makes the drop harder to prove.) But
// the tools segment - a running tool, a prompt, a streaming turn - outlives
// the directory only while it fits: a long tool name or prompt title is
// dropped too, and a busy pane then draws this very row. So a row without
// its directory proves nothing about a turn: it needs the native inspect
// handshake's own answer (idle, no turn active, no SDK work pending) - none
// is refused - and at least 13 spare columns, so that `💭 thinking` would
// have shown. Any other prefix, separator or segment, a second row, a
// character whose width is not known, or a directory that is not this
// checkout's as the extension renders it (formatDirectoryPath: the git
// root's name and the path under it, else `~`-relative inside HOME; only the
// last three components) is an unknown footer.
const STATUSLINE_SEP = '\ue0b4';
const STATUSLINE_SPLIT = / (?=(?:🤖|🧠|📁|🌿|🪟|🕒|⚙️|⚙|⌨|💭) )/u;
const STATUSLINE_SEGMENT = /^(?:🤖 \S+|🧠 (?:off|minimal|low|medium|high|xhigh|max)|📁 \S.*|🌿 \S.*|🪟 ctx (?:\d+(?:\.\d+)?%|\?)\/\d+(?:\.\d+)?[km]?|🕒 \d{2}:\d{2})$/u;
// Columns as pi-tui's visibleWidth counts them, for the characters such a
// row shows; any other character makes the width unknown (NaN).
const STATUSLINE_WIDE = new Set(['🤖', '🧠', '📁', '🌿', '🪟', '🕒']);
function statuslineWidth(text) {
  let width = 0;
  for (const ch of text) {
    if (STATUSLINE_WIDE.has(ch)) width += 2;
    else if (/^[\x20-\x7e░▒▓⇡⇣\ue0b4]$/u.test(ch)) width += 1;
    else return NaN;
  }
  return width;
}
function gitTop(dir) {
  for (let d = dir; ; d = path.dirname(d)) {
    if (fs.existsSync(path.join(d, '.git'))) return d;
    if (path.dirname(d) === d) return null;
  }
}
function statuslineDirectories(cwd) {
  const home = process.env.HOME ? path.resolve(process.env.HOME) : '';
  const tail = p => {
    const parts = p.split('/').filter(Boolean);
    return parts.length > 3 ? parts.slice(-3).join('/') : p;
  };
  // before its git status has been read: the path, `~`-relative in HOME
  const forms = [tail(home && home !== '/' && (cwd === home || cwd.startsWith(`${home}/`)) ? `~${cwd.slice(home.length)}` : cwd)];
  const root = gitTop(cwd);
  if (root && root !== home) {
    const rel = path.relative(root, cwd);
    forms.push(tail(rel ? `${path.basename(root)}/${rel}` : path.basename(root)));
  }
  return forms;
}
// The native inspect answer a row without its directory needs is not there
// yet in the preflight snapshot: the handshake comes next, and every later
// snapshot - the ones a retirement rests on - checks the row again with it.
const NATIVE_INSPECT_FOLLOWS = Symbol('native inspect follows');
const STATUSLINE_TOOLS_SPARE = 13;
function statuslineFooter(footer, cwd, columns, native) {
  const [row, ...statuses] = footer;
  requireProof(statuses.length <= 2 && !statuses.some(line => line.startsWith('░▒▓')) && row.startsWith('░▒▓') && row.endsWith(STATUSLINE_SEP) && row.length > 4, 'unknown_pi_footer');
  const segments = [];
  for (const block of row.slice(3, -1).split(STATUSLINE_SEP)) {
    requireProof(block.length > 1 && block.startsWith(' ') && !block.startsWith('  '), 'unknown_pi_footer');
    segments.push(...block.slice(1).split(STATUSLINE_SPLIT));
  }
  // a tool under way, a prompt waiting for an answer, or a turn streaming
  requireProof(!segments.some(s => /^(?:⚙️?|⌨|💭) /u.test(s)), 'unsettled_terminal_tail', 'protected');
  requireProof(segments.every(s => STATUSLINE_SEGMENT.test(s)), 'unknown_pi_footer');
  const count = prefix => segments.filter(s => s.startsWith(prefix)).length;
  requireProof(count('🤖 ') === 1 && count('🪟 ctx ') === 1 && count('📁 ') <= 1, 'unknown_pi_footer');
  if (count('📁 ') === 1) {
    const dir = segments.find(s => s.startsWith('📁 ')).slice('📁 '.length);
    requireProof(!cwd || statuslineDirectories(cwd).includes(dir), 'unknown_pi_footer');
  } else {
    const width = statuslineWidth(row);
    requireProof(count('🧠 ') === 0 && count('🕒 ') === 0 && width + STATUSLINE_TOOLS_SPARE <= columns
      && (!cwd || statuslineDirectories(cwd).every(dir => width + 5 + statuslineWidth(dir) > columns)), 'unknown_pi_footer');
    if (native !== NATIVE_INSPECT_FOLLOWS) {
      requireProof(object(native) && ['is_idle', 'native_turn_active', 'sdk_pending'].every(key => typeof native[key] === 'boolean'), 'unknown_pi_footer');
      requireProof(native.is_idle && !native.native_turn_active && !native.sdk_pending, 'unsettled_terminal_tail', 'protected');
    }
  }
  requireProof(!statuses.some(line => PI_BUSY.test(line)), 'unsettled_terminal_tail', 'protected');
}

// <native>: the native inspect handshake's validated response, which a
// pi-statusline row without its directory needs (see above).
export function emptyComposer(capture, cwd, native) {
  requireProof(object(capture) && capture.eof === true && typeof capture.content === 'string' && Number.isInteger(capture.total) && capture.total >= 0 && capture.total <= 983040 && Buffer.byteLength(capture.content) === capture.total, 'incomplete_terminal_capture');
  const text = capture.content.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, '').replace(/\r/g, '');
  const lines = text.split('\n');
  const borders = [];
  for (let i = 0; i < lines.length; i++) if (/^[─━═]{6,}\s*$/.test(lines[i].trim())) borders.push(i);
  requireProof(borders.length >= 2, 'unknown_composer_layout');
  const top = borders.at(-2), bottom = borders.at(-1);
  requireProof(bottom > top && bottom - top <= 12, 'unknown_composer_layout');
  requireProof(lines.slice(top + 1, bottom).every(line => /^\s*$/.test(line)), 'unsent_composer_draft', 'protected');
  const footer = lines.slice(bottom + 1).filter(line => line.trim()).map(line => line.trimEnd());
  if (footer.length > 0 && footer[0].startsWith('░▒▓')) {
    // Pi draws both rules across the terminal: their length is its width
    const rule = lines[bottom].trimEnd();
    statuslineFooter(footer, cwd, lines[top].trimEnd() === rule && /^─+$/.test(rule) ? rule.length : NaN, native);
  } else {
    requireProof(footer.length >= 2 && footer.length <= 3 && (!cwd || piFooterCwd(footer[0], cwd)) && PI_STATS_LINE.test(footer[1]), 'unknown_pi_footer');
    // The cwd and stats lines are proven above, each in Pi's own shape; what
    // follows the usage is provider and model (a model may be named
    // `*-thinking`), so only the extension status line is scanned.
    requireProof(!footer.slice(2).some(line => PI_BUSY.test(line)), 'unsettled_terminal_tail', 'protected');
  }
  return sha(Buffer.from(text.slice(text.lastIndexOf(lines[top]))));
}

function taskMetadata(cwd, native, pid, finalAt) {
  const base = path.join(cwd, '.pi', 'tasks');
  const root = `${native.id.replace(/[^a-zA-Z0-9_.-]+/g, '-').replace(/^-+|-+$/g, '') || 'session'}-${pid}`;
  const evidence = [];
  // Inspect the actual fixed store, including stale session/PID directories:
  // a completed shell launch response is not proof its detached task ended.
  try { fs.lstatSync(base); } catch (error) {
    if (error.code === 'ENOENT') return { root: path.join(base, root), files: evidence };
    throw error;
  }
  noSymlinks(base);
  let filesSeen = 0;
  const directories = fs.readdirSync(base, { withFileTypes: true });
  requireProof(directories.length <= 2000, 'background_store_too_large');
  for (const dir of directories) {
    requireProof(dir.isDirectory() && !dir.isSymbolicLink(), 'unknown_background_store');
    const directory = path.join(base, dir.name);
    for (const file of fs.readdirSync(directory, { withFileTypes: true })) {
      requireProof(++filesSeen <= 20000, 'background_store_too_large');
      requireProof(!file.isSymbolicLink(), 'symlinked_background_metadata');
      if (!file.name.endsWith('.json')) continue;
      // Task attestations are evidence only; task state comes from <id>.json.
      if (file.name.endsWith('.attestation.json')) continue;
      requireProof(file.isFile(), 'unknown_background_metadata');
      const filename = path.join(directory, file.name), saved = jsonFile(filename), task = saved.value;
      requireProof(object(task) && task.id === file.name.slice(0, -5) && task.cwd === cwd && typeof task.command === 'string' && typeof task.outputPath === 'string' && Number.isFinite(task.startTime) && typeof task.notified === 'boolean' && typeof task.notifyOnCompletion === 'boolean' && typeof task.triggerOnCompletion === 'boolean', 'malformed_background_metadata');
      requireProof(['completed', 'failed', 'killed'].includes(task.status) && Number.isFinite(task.endTime) && task.endTime >= task.startTime && task.endTime <= finalAt, 'pending_background_task', 'protected');
      requireProof((!task.notifyOnCompletion && !task.triggerOnCompletion) || task.notified, 'owed_background_notification', 'protected');
      if (task.pid !== undefined) requireProof(Number.isInteger(task.pid) && !fs.existsSync(`/proc/${task.pid}`), 'background_pid_still_present', 'protected');
      evidence.push({ path: filename, hash: saved.hash, size: saved.size });
    }
  }
  return { root: path.join(base, root), files: evidence };
}
// A CARGO TARGET DIR IS NOT EVIDENCE. A directory below the checkout root that
// is named `target`, is gitignored in the checkout, and holds a regular-file
// CACHEDIR.TAG whose first line is the cachedir.org signature (cargo writes one
// at the top of every target dir) is regenerable: it is inventoried as ONE
// entry, its byte total from a walk that hashes nothing, and does not count
// toward the evidence byte cap. It is removed with the checkout as before.
// All three are required: a tag alone, which a PR or a reviewer can write
// anywhere, would hide real files from the inventory that guards their
// deletion. A tag that is a symlink, unreadable, or carries any other first
// line, a folder of another name, one git does not ignore, or any git error,
// leaves the directory inventoried file by file. The checkout itself is never
// a cache. Packet version 1 predates this: its inventory is rebuilt the old way.
//
// A DEPENDENCY FOLDER AN INSTALL WROTE IS NOT EVIDENCE EITHER (version 3): a
// reviewer that ran `bun install` (npm, pnpm, yarn) or `uv sync` (poetry,
// pdm) leaves tens of thousands of files that the lockfile regenerates. A
// folder named for its ecosystem's installed tree, gitignored in the checkout,
// directly beside a regular-file manifest and a regular-file lockfile of that
// ecosystem (DEPENDENCY_DIRS) is one cache entry like a target dir. One that
// is not ignored (tracked or loose work), has no lockfile beside it (nothing
// pins what would regenerate it - an npm workspace member's own node_modules,
// whose lockfile is the root's), or whose manifest or lockfile is a symlink or
// not a file, is inventoried file by file. A version 2 packet keeps its old
// inventory: only the cargo target dir is cache there.
export const PREPARED_VERSION = 3;
const preparedVersion = version => version === 1 || version === 2 || version === PREPARED_VERSION;
const CACHEDIR_SIGNATURE = 'Signature: 8a477f597d28d172789f06886806bc55';
const DEPENDENCY_DIRS = {
  node_modules: { manifests: ['package.json'], locks: ['bun.lock', 'bun.lockb', 'package-lock.json', 'npm-shrinkwrap.json', 'pnpm-lock.yaml', 'yarn.lock'] },
  '.venv': { manifests: ['pyproject.toml'], locks: ['uv.lock', 'poetry.lock', 'pdm.lock'] },
};
// The same fixed environment as every other git call here.
const fixedGitEnv = () => ({ PATH: process.env.PATH, HOME: process.env.HOME, GIT_CONFIG_NOSYSTEM: '1' });
const regularFile = filename => { try { return fs.lstatSync(filename).isFile(); } catch { return false; } };
function cargoTarget(cwd, rel) {
  if (path.basename(rel) !== 'target') return false;
  const tag = path.join(cwd, rel, 'CACHEDIR.TAG');
  let fd;
  try {
    if (!fs.lstatSync(tag).isFile()) return false;
    fd = fs.openSync(tag, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW);
    if (!fs.fstatSync(fd).isFile()) return false;
    const head = Buffer.alloc(CACHEDIR_SIGNATURE.length + 1);
    const read = fs.readSync(fd, head, 0, head.length, 0), text = head.subarray(0, read).toString('latin1');
    if (text !== CACHEDIR_SIGNATURE && text !== `${CACHEDIR_SIGNATURE}\n`) return false;
  } catch { return false; } finally { if (fd !== undefined) fs.closeSync(fd); }
  return true;
}
function lockedDependencies(cwd, rel) {
  const kind = Object.hasOwn(DEPENDENCY_DIRS, path.basename(rel)) ? DEPENDENCY_DIRS[path.basename(rel)] : null;
  if (!kind) return false;
  const beside = path.join(cwd, path.dirname(rel));
  return kind.manifests.some(name => regularFile(path.join(beside, name))) && kind.locks.some(name => regularFile(path.join(beside, name)));
}
// The ignore rules are read with `gitArgs`: the checkout's own repository by default, or, for a checkout whose git entry
// is lost (checkoutMatchesHead), the repository's git dir and the checkout as its work tree.
function cacheDirectory(cwd, rel, version, gitArgs = ['-C', cwd]) {
  if (!cargoTarget(cwd, rel) && !(version >= 3 && lockedDependencies(cwd, rel))) return false;
  const git = spawnSync('git', [...gitArgs, 'check-ignore', '-q', '--no-index', '--', rel], { cwd, stdio: 'ignore', timeout: 5000, env: fixedGitEnv() });
  return !git.error && git.status === 0;
}
// The entry count is bounded; the byte total is not, on purpose: the bytes are
// regenerable cache, never evidence, so their size is reported, not capped.
// Symlinks inside are counted, never followed.
function cacheBytes(directory, maxEntries) {
  const queue = [directory];
  let bytes = 0, seen = 0;
  while (queue.length) {
    const current = queue.pop();
    for (const entry of fs.readdirSync(current, { withFileTypes: true })) {
      requireProof(++seen <= maxEntries, 'cache_inventory_too_large');
      const filename = path.join(current, entry.name);
      if (entry.isDirectory()) queue.push(filename);
      else if (entry.isFile()) bytes += fs.lstatSync(filename).size;
    }
  }
  return bytes;
}
export function artifacts(cwd, version = PREPARED_VERSION, { maxCacheEntries = 2000000 } = {}) {
  const entries = [];
  try { fs.lstatSync(cwd); } catch (error) {
    if (error.code === 'ENOENT') return { cwd, exists: false, entries };
    throw error;
  }
  const queue = [''], buffer = Buffer.allocUnsafe(65536);
  let totalBytes = 0;
  while (queue.length) {
    const rel = queue.shift(), filename = path.join(cwd, rel), stat = fs.lstatSync(filename);
    requireProof(entries.length < 20000, 'artifact_inventory_too_large');
    if (version >= 2 && rel !== '' && stat.isDirectory() && cacheDirectory(cwd, rel, version)) {
      entries.push({ path: rel, kind: 'cache', bytes: cacheBytes(filename, maxCacheEntries) });
      continue;
    }
    let hash;
    if (stat.isFile()) {
      requireProof((totalBytes += stat.size) <= 1024 * 1024 * 1024, 'artifact_byte_inventory_too_large');
      const fd = fs.openSync(filename, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW);
      try {
        const digest = crypto.createHash('sha256');
        let read, bytesRead = 0;
        while ((read = fs.readSync(fd, buffer, 0, buffer.length, null)) > 0) {
          bytesRead += read;
          requireProof(bytesRead <= stat.size, 'artifact_changed_during_read');
          digest.update(buffer.subarray(0, read));
        }
        const after = fs.fstatSync(fd);
        requireProof(bytesRead === stat.size && stat.dev === after.dev && stat.ino === after.ino && stat.mtimeMs === after.mtimeMs && stat.size === after.size, 'artifact_changed_during_read');
        hash = digest.digest('hex');
      } finally { fs.closeSync(fd); }
    }
    requireProof(stat.isDirectory() || stat.isFile() || stat.isSymbolicLink(), 'unknown_checkout_artifact');
    entries.push({ path: rel, dev: stat.dev, ino: stat.ino, mode: stat.mode, size: stat.size, mtime: stat.mtimeMs, ...(hash ? { hash } : {}), ...(stat.isSymbolicLink() ? { target: fs.readlinkSync(filename) } : {}) });
    if (stat.isDirectory() && path.basename(rel) !== '.git') for (const name of fs.readdirSync(filename).sort()) queue.push(path.join(rel, name));
  }
  return { cwd, exists: true, entries };
}
export function selectedRound(ledger, selector) {
  requireProof(selector.kind === 'solo' && object(ledger), 'unknown_solo_review_ledger');
  const round = ledger[selector.key];
  requireProof(object(round), 'own_review_round_unavailable');
  return { round, hash: sha(JSON.stringify(round)) };
}
function currentRoundHash(proof) {
  return selectedRound(jsonFile(proof.path).value, proof.selector).hash;
}

// WHAT A RETIREMENT RESTS ON. Once its PR is merged or closed no push or
// re-review request can come, so a reviewer is retirable whatever its rounds
// (the snapshot refuses an open PR before this is asked). An APPROVED round of
// the final head signed by this reviewer's own alias is what it rests on when
// there is one, as in gc: the plain reviewer's round is `<repo>#<n>`, an extra
// reviewer's `<repo>#<n>/<slot>` (lib/solo.sh), whichever key holds it.
// Without one - no verdict recorded (a PR `cel pr review` never took one for),
// a changes round, an approval of an older head, another alias's round - it
// rests on the ended PR: its state and head as the forge gave them (the
// snapshot's `remote`), and this reviewer's own last verdict, whatever it said
// and for whatever head, or none. An open PR without an approved round of its
// head has nothing to rest on.
const PULL_REQUEST_ENDED = 'pull_request_ended';
// A DELIBERATE retirement of a reviewer whose PR is still open (--open-pr): an idle reviewer, its
// own last verdict on record for any head, and the open PR's state and head as the forge gave them.
export const PULL_REQUEST_OPEN_DELIBERATE = 'pull_request_open_deliberate';
const isPullRequestBasis = basis => basis.kind === PULL_REQUEST_ENDED || basis.kind === PULL_REQUEST_OPEN_DELIBERATE;
export function retirementBasis(r, pr, { openPr = false } = {}) {
  const solo = path.join(r.workspace, '.cel', 'solo-reviews.json');
  const own = [];
  if (fs.existsSync(solo)) {
    const saved = jsonFile(solo), pull = `${r.repo}#${r.pr}`;
    for (const key of object(saved.value) ? Object.keys(saved.value) : []) {
      if (!saved.value[key] || (key !== pull && !key.startsWith(`${pull}/`))) continue;
      const selector = { kind: 'solo', key };
      const candidate = { path: solo, selector, ...selectedRound(saved.value, selector) };
      if (candidate.round.by === r.name && Number.isFinite(timestamp(candidate.round.at))) own.push(candidate);
    }
  }
  const latest = rounds => rounds.sort((a, b) => timestamp(b.round.at) - timestamp(a.round.at))[0];
  if (openPr && pr.state === 'OPEN') {
    requireProof(own.length > 0, 'no_recorded_verdict', 'protected');
    return { kind: PULL_REQUEST_OPEN_DELIBERATE, state: pr.state, headRefOid: pr.headRefOid, lastVerdict: latest(own) };
  }
  const approved = own.filter(c => c.round.verdict === 'approved' && c.round.head === pr.headRefOid);
  if (approved.length > 0) return latest(approved);
  requireProof(pr.state === 'MERGED' || pr.state === 'CLOSED', 'no_completed_current_head_round', 'protected');
  return { kind: PULL_REQUEST_ENDED, state: pr.state, headRefOid: pr.headRefOid, lastVerdict: latest(own) ?? null };
}
// This reviewer's verdict a retirement rests on: the approved round, or an
// ended PR's own last verdict (none when it recorded none).
const ownVerdict = basis => isPullRequestBasis(basis) ? basis.lastVerdict : basis;
const verdictFile = basis => ownVerdict(basis)?.path ?? null;
// The time parseNative's final stop must not precede: a reviewer records its
// verdict in a turn of its own, which then stops, so a stop older than the
// verdict is a branch that does not hold it (native_stop_not_after_verdict).
// A reviewer that recorded no verdict has none its stop must follow. That it
// is idle and finished never rested on this time: the attested live leaf's
// completed stop, the native handshake, the empty composer, the mail count
// and the background tasks (ended by that stop, not by now) prove it, for
// every reviewer alike.
export function verdictTime(basis) {
  const verdict = ownVerdict(basis);
  return verdict ? timestamp(verdict.round.at) : -Infinity;
}
function fsyncDirectory(directory) {
  settleStats.directoryFsyncs++; // every directory fsync made, wherever it is asked for
  const dir = fs.openSync(directory, fs.constants.O_RDONLY);
  try { fs.fsyncSync(dir); } finally { fs.closeSync(dir); }
}
function saveProof(filename, value, { syncDirectory = true } = {}) {
  const fd = fs.openSync(filename, fs.constants.O_WRONLY | fs.constants.O_CREAT | fs.constants.O_EXCL, 0o600);
  try { fs.writeFileSync(fd, `${JSON.stringify(value, null, 2)}\n`); fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
  if (syncDirectory) fsyncDirectory(path.dirname(filename));
}

function nativePrefixPreserved(first) {
  const native = ownedFile(first.native.path);
  requireProof(native.dev === first.native.dev && native.ino === first.native.ino && native.size >= first.native.size && sha(native.bytes.subarray(0, first.native.size)) === first.native.hash, 'native_evidence_not_preserved');
  return native.size;
}

export function validateArchivedRole(role) {
  requireProof(object(role) && role.encoding === 'base64' && typeof role.contentBase64 === 'string' && Number.isSafeInteger(role.size) && role.size >= 0 && role.size <= 1024 * 1024 && role.contentBase64.length === Math.ceil(role.size / 3) * 4, 'archived_role_evidence_unavailable');
  const bytes = Buffer.from(role.contentBase64, 'base64');
  requireProof(bytes.length === role.size && bytes.toString('base64') === role.contentBase64 && sha(bytes) === role.hash, 'archived_role_evidence_changed');
  return bytes;
}
// The verdict evidence a packet archived: the approved round it rests on
// (every packet written before ended PRs retired), or the ended PR - the
// state and head the forge gave, as its `remote` recorded them, and the
// reviewer's own last verdict unchanged when it names one.
const archivedRound = verdict => object(verdict?.round) && sha(JSON.stringify(verdict.round)) === verdict.hash;
export function archivedInstructionsPreserved(evidence) {
  validateArchivedRole(evidence.role);
  const basis = evidence.round;
  requireProof(basis?.kind === PULL_REQUEST_OPEN_DELIBERATE
    ? basis.state === 'OPEN' && basis.state === evidence.remote?.state && /^[a-f0-9]{40}$/.test(basis.headRefOid)
      && basis.headRefOid === evidence.remote.headRefOid && archivedRound(basis.lastVerdict)
    : basis?.kind === PULL_REQUEST_ENDED
    ? (basis.state === 'MERGED' || basis.state === 'CLOSED') && basis.state === evidence.remote?.state
      && /^[a-f0-9]{40}$/.test(basis.headRefOid) && basis.headRefOid === evidence.remote.headRefOid
      && (basis.lastVerdict === null || archivedRound(basis.lastVerdict))
    : archivedRound(basis), 'archived_verdict_evidence_changed');
}

function preservedEvidence(first, inventory) {
  const nativeLength = nativePrefixPreserved(first);
  archivedInstructionsPreserved(first);
  requireProof(JSON.stringify(artifacts(first.checkout.path, first.version ?? PREPARED_VERSION)) === JSON.stringify(inventory), 'checkout_artifacts_not_preserved');
  return nativeLength;
}

function sessionPresent(rex, session) {
  const roster = rex(['ls', '--json', '--short=false']);
  requireProof(Array.isArray(roster.sessions) && roster.sessions.every(s => object(s) && typeof s.session_id === 'string'), 'unknown_rex_roster');
  return roster.sessions.some(s => s.session_id === session);
}

const layerBlocks = layer => {
  requireProof(object(layer) && Array.isArray(layer.blocks), 'unknown_rex_layer_topology');
  return layer.blocks.map(block => {
    requireProof(object(block) && typeof block.block_id === 'string' && block.block_id.length > 0, 'unknown_rex_block_topology');
    return block.block_id;
  });
};

export function sessionTopology(session) {
  requireProof(object(session) && typeof session.session_id === 'string' && session.session_id.length > 0 && (session.label === undefined || typeof session.label === 'string') && (session.windows === undefined || Array.isArray(session.windows)), 'unknown_rex_session_topology');
  // Rex leaves `windows` out of a session with no window: that is an empty session.
  const windows = (session.windows ?? []).map(window => {
    requireProof(typeof window.window_id === 'string' && window.window_id.length > 0 && Array.isArray(window.layers), 'unknown_rex_window_topology');
    return { id: window.window_id, layers: window.layers.map(layerBlocks) };
  });
  return { id: session.session_id, label: session.label, windows };
}

// A reviewer opened as a window in its product agent's session (rex_scope
// "window") owns only that window; one that opened a session of its own owns
// that session. Receipts older than scopes are session-scoped.
export function receiptScope(r) {
  const scope = r.rex_scope ?? 'session';
  const named = value => typeof value === 'string' && value.length > 0;
  requireProof((scope === 'session' && (r.rex_window === undefined || named(r.rex_window)))
    || (scope === 'window' && named(r.rex_window) && named(r.rex_host)), 'receipt_identity_mismatch');
  return scope;
}

export function windowTopology(window) {
  requireProof(object(window) && typeof window.session_id === 'string' && window.session_id.length > 0 && typeof window.window_id === 'string' && window.window_id.length > 0 && (window.label === undefined || typeof window.label === 'string') && Array.isArray(window.layers), 'unknown_rex_window_topology');
  return { scope: 'window', session: window.session_id, id: window.window_id, label: window.label, layers: window.layers.map(layerBlocks) };
}

// The container this reviewer owns, as Rex shows it now: its window, or its
// session. Only this container's topology takes part in freshness checks -
// the product agent's own window and its other members' windows change freely.
function containerTopology(rex, r) {
  return receiptScope(r) === 'window'
    ? windowTopology(rex(['window', 'inspect', r.rex_window, '-s', r.rex_session, '--json']))
    : sessionTopology(rex(['session', 'inspect', r.rex_session, '--json']));
}

// Exactly one terminal, the receipt's: a block or window anyone added makes
// the container not only this reviewer's, and it is protected.
function holdsOnlyItsTerminal(topology, r) {
  const only = layers => layers.length === 1 && layers[0].length === 1 && layers[0][0] === r.rex_block;
  if (receiptScope(r) === 'window') return topology.session === r.rex_session && topology.id === r.rex_window && only(topology.layers);
  return topology.id === r.rex_session && topology.windows.length === 1 && (r.rex_window === undefined || topology.windows[0].id === r.rex_window) && only(topology.windows[0].layers);
}

// Rex answers a window-scoped call only for a block that is in that window.
const blockTarget = r => ['-s', r.rex_session, ...(receiptScope(r) === 'window' ? ['-w', r.rex_window] : []), '-b', r.rex_block];

// THE RECEIPT FOLLOWS ITS BLOCK, IN MEMORY. A reviewer's window moved by hand keeps
// its id and block, and the session it left may be closed, so the receipt's session
// names nothing while Rex still holds the block (`cel agent regroup` moves windows
// the same way). A window-scoped receipt whose block is in another window is followed
// to that window and pane: the identity proofs read it as followed, and nothing is
// written. The receipt on disk is what a retirement removes, and only while it is
// unchanged, so a dry run and a refused proof leave it byte-identical. Returns
// { pane, record }: the pane the receipt names now, and the followed receipt (null
// when it names its place already). Anything else - a row or receipt that is not
// this one, a session-scoped receipt, a block Rex holds in no session - is left as
// it is for the identity proofs to refuse.
function followReceipt(rex, receipt, pane) {
  const kept = { pane, record: null };
  if (!fs.existsSync(receipt)) return kept;
  const r = jsonFile(receipt, true).value;
  if (!object(r) || r.backend !== 'rex' || r.pane_id !== pane || typeof r.rex_block !== 'string' || receiptScope(r) !== 'window') return kept;
  // A window still holding the block is the common case: asked of the reviewer's own window only (never a session)
  let held = false;
  try { held = windowTopology(rex(['window', 'inspect', r.rex_window, '-s', r.rex_session, '--json'])).layers.some(layer => layer.includes(r.rex_block)); }
  catch { held = false; } // the session or window it names is gone: the roster below finds the block, if Rex has it
  if (held) return kept;
  const roster = rex(['ls', '--json', '--short=false']);
  requireProof(Array.isArray(roster.sessions) && roster.sessions.every(s => object(s) && typeof s.session_id === 'string'), 'unknown_rex_roster');
  let where = null;
  for (const s of roster.sessions) {
    const topology = sessionTopology(rex(['session', 'inspect', s.session_id, '--json']));
    const holds = topology.windows.find(w => w.layers.some(layer => layer.includes(r.rex_block)));
    if (holds) { where = { session: topology.id, window: holds.id }; break; }
  }
  if (!where || (where.session === r.rex_session && where.window === r.rex_window)) return kept;
  const moved = `rex/${where.session}/${r.rex_block}`;
  return { pane: moved, record: { ...r, rex_session: where.session, rex_window: where.window, pane_id: moved } };
}

function containerPresent(rex, r) {
  if (!sessionPresent(rex, r.rex_session)) return false;
  if (receiptScope(r) !== 'window') return true;
  const listed = rex(['window', 'ls', '-s', r.rex_session, '--json']);
  requireProof(object(listed) && Array.isArray(listed.windows) && listed.windows.every(w => object(w) && typeof w.window_id === 'string'), 'unknown_rex_window_roster');
  return listed.windows.some(w => w.window_id === r.rex_window);
}

// Never the product agent's session: a window-scoped reviewer closes its own
// window only, and its absence is seen before anything is recorded.
function closeContainer(rex, r) {
  if (receiptScope(r) === 'window') rex(['window', 'close', '-s', r.rex_session, r.rex_window], { json: false });
  else rex(['kill', r.rex_session], { json: false });
  requireProof(!containerPresent(rex, r), receiptScope(r) === 'window' ? 'rex_window_still_present' : 'rex_session_still_present');
}

// What the completion proof records as gone: the session, or - window-scoped -
// only the reviewer's own window (its product's session stays).
const containerAbsence = r => receiptScope(r) === 'window'
  ? { container: 'window', containerAbsent: true, sessionAbsent: false }
  : { container: 'session', containerAbsent: true, sessionAbsent: true };

function emptyRexContainer(rex, first) {
  const r = first.identity;
  requireProof(JSON.stringify(containerTopology(rex, r)) === JSON.stringify(first.session), 'rex_container_replaced_or_extended', 'protected');
  const info = rex(['block', 'call', 'process', '{}', ...blockTarget(r)]);
  requireProof(object(info) && info.error == null, 'unknown_stopped_rex_process');
  // Observed supported Rex process API omits child/foreground after exit;
  // explicit null is equivalent ONLY with the successful last_exit receipt.
  requireProof((!Object.hasOwn(info, 'child') || info.child === null) && (!Object.hasOwn(info, 'foreground') || info.foreground === null), 'rex_terminal_replacement_process', 'protected');
  requireProof(object(info.last_exit) && Number.isInteger(info.last_exit.exit_code) && info.last_exit.exit_code === 0 && info.last_exit.error == null, 'rex_successful_native_exit_unproven');
}

const PROTOCOL_TTL = 15000;
const protocolIdentity = (value, identity) => value?.name === identity.name && value.pid === identity.pid && value.pid_start === identity.pid_start && value.native_session === identity.agent_session.value;
function protocolFile(filename) {
  const evidence = ownedFile(filename, 65536, true);
  return { ...evidence, value: JSON.parse(evidence.bytes.toString('utf8')) };
}
function ownedProtocolPaths(receipt) {
  const paths = reviewerRetirementPaths(receipt);
  noSymlinks(paths.directory);
  const directory = fs.lstatSync(paths.directory);
  requireProof(directory.isDirectory() && directory.uid === uid && (directory.mode & 0o077) === 0, 'unsafe_native_retirement_protocol_directory');
  return paths;
}
function nativeCapability(receipt, identity) {
  try {
    const paths = ownedProtocolPaths(receipt), saved = protocolFile(paths.capability), capability = saved.value;
    requireProof(capability.version === 1 && capability.type === 'cel-reviewer-retirement-capability' && protocolIdentity(capability, identity) && Number.isFinite(capability.created_at) && capability.created_at <= Date.now() && Array.isArray(capability.features) && ['live_leaf', 'inbox_debt', 'graceful_shutdown'].every(feature => capability.features.includes(feature)), 'native_retirement_capability_unavailable', 'protected');
    return { path: paths.capability, hash: saved.hash, value: capability };
  } catch { throw new Refusal('native_retirement_capability_unavailable', 'protected'); }
}

export function validateNativeResponse(response, request, now = Date.now()) {
  requireProof(object(response) && response.version === 1 && response.type === 'cel-reviewer-retirement-response' && response.phase === request.phase && response.nonce === request.nonce && response.name === request.name && response.pid === request.pid && response.pid_start === request.pid_start && response.native_session === request.native_session, 'native_response_identity_mismatch');
  requireProof(Number.isFinite(response.observed_at) && response.observed_at >= request.created_at && response.observed_at <= request.expires_at && response.observed_at <= now && now <= request.expires_at, 'stale_native_retirement_response');
  if (response.status === 'protected' || response.status === 'unknown') {
    const reason = typeof response.reason === 'string' && /^[a-z][a-z0-9_]{0,100}$/.test(response.reason) ? response.reason : 'native_retirement_refused';
    throw new Refusal(reason, response.status);
  }
  requireProof(response.status === (request.phase === 'exit' ? 'exiting' : 'ready'), 'unknown_native_retirement_status');
  requireProof(typeof response.live_leaf === 'string' && response.live_leaf.length > 0 && ['is_idle', 'sdk_pending', 'native_turn_active', 'inbox_owed', 'inbox_pending', 'inbox_waking', 'composer_empty', 'exit_committed'].every(key => typeof response[key] === 'boolean'), 'incomplete_native_retirement_state');
  requireProof(response.is_idle && !response.sdk_pending && !response.native_turn_active && !response.inbox_owed && !response.inbox_pending && !response.inbox_waking && response.composer_empty, 'native_retirement_work_owed', 'protected');
  requireProof(response.exit_committed === (request.phase === 'exit') && (request.phase !== 'exit' || response.live_leaf === request.expected_leaf), 'native_exit_leaf_or_commit_changed', 'protected');
  return response;
}

export function validateExitCommitment(exit, preparedPath, prepared) {
  try {
    const inspect = prepared.handshake?.inspect, request = exit.request;
    requireProof(preparedVersion(prepared.version) && prepared.stage === 'prepared' && prepared.identity?.role === 'reviewer' && prepared.identity.agent === 'pi' && prepared.identity.backend === 'rex' && inspect?.request?.phase === 'inspect' && inspect.request.version === 1 && inspect.request.type === 'cel-reviewer-retirement-request', 'invalid_native_inspection_proof');
    requireProof(typeof inspect.request.nonce === 'string' && inspect.request.nonce.length > 0 && inspect.request.nonce.length <= 128, 'unbound_native_inspection_nonce');
    requireProof(protocolIdentity(inspect.request, prepared.identity) && protocolIdentity(inspect.response, prepared.identity) && prepared.native?.path === prepared.identity.agent_session.value, 'native_inspection_identity_mismatch');
    requireProof(exit.version === 1 && exit.stage === 'native-exit-committed' && exit.prepared === preparedPath && request?.version === 1 && request.type === 'cel-reviewer-retirement-request' && request.phase === 'exit' && request.nonce === inspect.request.nonce && protocolIdentity(request, prepared.identity), 'native_exit_proof_identity_mismatch');
    for (const entry of [inspect.request, request]) requireProof(Number.isSafeInteger(entry.created_at) && Number.isSafeInteger(entry.expires_at) && entry.expires_at > entry.created_at && entry.expires_at - entry.created_at <= 30000, 'invalid_native_exit_proof_lease');
    validateNativeResponse(inspect.response, inspect.request, inspect.response.observed_at);
    validateNativeResponse(exit.response, request, exit.response.observed_at);
    requireProof(request.expected_leaf === prepared.native.leaf && request.expected_leaf === inspect.response.live_leaf && request.created_at >= inspect.response.observed_at && exit.response.observed_at <= inspect.request.expires_at, 'native_exit_not_bound_to_ready_inspection');
    return exit;
  } catch { throw new Refusal('native_exit_commitment_unavailable'); }
}

function savedExitCommitment(preparedPath, prepared, recover = false) {
  try {
    requireProof(preparedPath.endsWith('.json'), 'invalid_prepared_proof_path');
    const filename = `${preparedPath.slice(0, -5)}.exit.json`;
    if (!fs.existsSync(filename) && recover) {
      // Native shutdown may commit before the controller journals its copy.
      // Recover only an absent copy; an existing invalid proof remains a veto.
      const paths = ownedProtocolPaths(prepared.receipt.path);
      const value = { version: 1, stage: 'native-exit-committed', prepared: preparedPath,
        request: protocolFile(paths.request).value, response: protocolFile(paths.response).value };
      validateExitCommitment(value, preparedPath, prepared);
      saveProof(filename, value);
    }
    const saved = jsonFile(filename, true);
    validateExitCommitment(saved.value, preparedPath, prepared);
    return { path: filename, hash: saved.hash };
  } catch { throw new Refusal('native_exit_commitment_unavailable'); }
}

function writeProtocol(filename, value) {
  if (fs.existsSync(filename)) protocolFile(filename);
  const temporary = `${filename}.${crypto.randomUUID()}.tmp`;
  saveProof(temporary, value);
  fs.renameSync(temporary, filename);
  const directory = fs.openSync(path.dirname(filename), fs.constants.O_RDONLY);
  try { fs.fsyncSync(directory); } finally { fs.closeSync(directory); }
}

export async function nativeHandshake(receipt, identity, phase, nonce, leaf) {
  const { request: requestPath, response: responsePath } = ownedProtocolPaths(receipt);
  if (phase === 'inspect' && fs.existsSync(requestPath)) {
    const prior = protocolFile(requestPath).value;
    if (prior.phase === 'exit') {
      let response;
      try { response = protocolFile(responsePath).value; } catch { /* Retain unresolved exit debt. */ }
      requireProof(response?.version === 1 && response.type === 'cel-reviewer-retirement-response' && response.phase === 'exit' && response.nonce === prior.nonce && response.name === prior.name && response.pid === prior.pid && response.pid_start === prior.pid_start && response.native_session === prior.native_session && ['protected', 'unknown'].includes(response.status) && response.exit_committed === false && Number.isFinite(response.observed_at) && response.observed_at >= prior.created_at && response.observed_at <= prior.expires_at, 'native_exit_debt_unsettled', 'protected');
    }
  }
  const now = Date.now();
  const request = { version: 1, type: 'cel-reviewer-retirement-request', phase, nonce, name: identity.name, pid: identity.pid, pid_start: identity.pid_start, native_session: identity.agent_session.value, created_at: now, expires_at: now + PROTOCOL_TTL, ...(phase === 'exit' ? { expected_leaf: leaf } : {}) };
  writeProtocol(requestPath, request);
  while (Date.now() <= request.expires_at) {
    let response;
    // The native side publishes by rename over the previous answer (exit
    // replaces inspect): a read that straddles that rename sees the name move
    // to a new inode. That is a reply in flight, so it is read again; only a
    // settled answer for this nonce is ever validated.
    try { response = protocolFile(responsePath).value; } catch (error) {
      const replaced = error instanceof Refusal && error.message === 'evidence_changed_during_read';
      if (error.code !== 'ENOENT' && !replaced) throw error;
    }
    if (response?.nonce === nonce && response.phase === phase) return { request, response: validateNativeResponse(response, request) };
    await new Promise(resolve => setTimeout(resolve, 50));
  }
  throw new Refusal('native_retirement_response_unavailable');
}

function clearSettledRequest(receipt, nonce) {
  const filename = reviewerRetirementPaths(receipt).request;
  if (!fs.existsSync(filename)) return;
  ownedProtocolPaths(receipt);
  const saved = protocolFile(filename);
  if (saved.value.nonce === nonce && saved.value.phase === 'exit') fs.unlinkSync(filename);
}

// The gh this retirement runs with the workspace's token is the one the bash
// side resolved (lib/reviewer-retirement.sh, cel_gh_bin: the box's gh, a test
// stub only under the suite) and passed as an argument, and so is the PATH it
// runs on (cel_tool_path): gh starts git and a pager through PATH, and a git
// planted first on the caller's PATH would be handed GH_TOKEN in its
// environment. No environment variable here names either.
export function githubBinary(ghBin) {
  requireProof(typeof ghBin === 'string' && ghBin !== '', 'github_binary_unavailable');
  return ghBin;
}
export function githubEnv(toolPath, token, base = process.env) {
  requireProof(typeof toolPath === 'string' && toolPath !== '', 'github_tool_path_unavailable');
  const env = { ...base, PATH: toolPath, GH_PAGER: 'cat', PAGER: 'cat' };
  if (token) env.GH_TOKEN = token;
  return env;
}

// THE --wedged THRESHOLD: CEL_REVIEWER_WEDGED_MIN, digits of minutes; unset or empty is 30.
export function wedgedMinutes(value) {
  if (value === undefined || value === '') return 30;
  requireProof(/^\d+$/.test(value), 'wedged_threshold_invalid');
  return Number(value);
}
// WEDGED PROGRESS: the newer of a native session log's mtime and its last recorded entry or tool
// result. The receipt's own mtime is never progress - a spinner rewrites it. A log whose file or
// folder is gone is read where the sessions root keeps it: the newest file there whose name carries
// the same session id (a pi log is <stamp>_<id>.jsonl). `unwritable` says it was not at the place the
// receipt records. Nothing found is session_log_unreadable.
export function wedgedProgress(nativePath, sessionsRoot) {
  requireProof(path.isAbsolute(nativePath) && path.isAbsolute(sessionsRoot), 'session_log_unreadable');
  const unwritable = !fs.existsSync(nativePath);
  const file = unwritable ? findSessionLog(sessionsRoot, sessionIdOf(nativePath)) : nativePath;
  requireProof(file, 'session_log_unreadable');
  const mtime = fs.statSync(file).mtimeMs;
  let lastEntry = -Infinity, lastKind = '';
  for (const line of fs.readFileSync(file, 'utf8').split('\n')) {
    if (!line) continue;
    let entry;
    try { entry = JSON.parse(line); } catch { continue; }
    if (!object(entry)) continue;
    const when = timestamp(entry.timestamp);
    if (when > lastEntry) { lastEntry = when; lastKind = 'entry'; }
    if (object(entry.message) && entry.message.role === 'toolResult' && Number.isFinite(entry.message.timestamp) && entry.message.timestamp > lastEntry) {
      lastEntry = entry.message.timestamp; lastKind = 'tool result';
    }
  }
  const entryNewer = lastEntry > mtime;
  return {
    at: entryNewer ? lastEntry : mtime,
    source: entryNewer ? `last ${lastKind} at ${new Date(lastEntry).toISOString()}` : `session log mtime ${new Date(mtime).toISOString()}`,
    path: file, unwritable, mtime, lastEntry: Number.isFinite(lastEntry) ? lastEntry : null,
  };
}
const sessionIdOf = file => { const base = path.basename(file, '.jsonl'); return base.slice(base.lastIndexOf('_') + 1); };
function findSessionLog(root, id) {
  if (!id || !fs.existsSync(root)) return null;
  const found = [], queue = [root];
  let looked = 0;
  while (queue.length) {
    const dir = queue.shift();
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      requireProof(++looked <= MAX_ENTRIES, 'session_log_unreadable');
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) queue.push(full);
      else if (entry.isFile() && entry.name.endsWith('.jsonl') && entry.name.includes(id)) found.push(full);
    }
  }
  return found.sort((a, b) => fs.statSync(b).mtimeMs - fs.statSync(a).mtimeMs)[0] ?? null;
}
export async function retire(options) {
  const { repo, pr: number, pane, agent, dry, receipt, wsname, slug, forge = '', declared = [], githubUser = '', repodir = '', ghBin = '', toolPath = '', mode = '' } = options;
  const openPr = mode === 'open-pr', wedged = mode === 'wedged';
  let proofPath;
  const rex = (args, opts) => command(process.env.CEL_REX_BIN || 'rex', ['--autostart=false', ...args], opts);
  // the pane the receipt names: the row's, unless the receipt followed its block (followReceipt)
  let receiptPane = pane;
  let followed = null; // the receipt as followReceipt reads it there: the identity proofs use it; nothing writes it
  const gh = () => {
    const bin = githubBinary(ghBin);
    let token;
    if (githubUser) token = command(bin, ['auth', 'token', '--user', githubUser], { json: false, env: githubEnv(toolPath) }).trim();
    requireProof(!githubUser || token, 'github_account_unavailable');
    const result = spawnSync(bin, ['pr', 'view', number, '--repo', slug, '--json', 'state,headRefOid,headRefName'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 15000, maxBuffer: 1048576, env: githubEnv(toolPath, token) });
    requireProof(!result.error && result.status === 0, 'github_unavailable');
    const value = JSON.parse(result.stdout);
    requireProof(['OPEN', 'MERGED', 'CLOSED'].includes(value.state) && /^[a-f0-9]{40}$/.test(value.headRefOid) && typeof value.headRefName === 'string' && value.headRefName, 'unknown_remote_pr');
    return value;
  };
  // A Forgejo repo's PR is read from its own forge, never GitHub (a GitHub
  // mirror numbers other PRs the same): `cel pr view` as the workspace,
  // with lib/forge.sh's token and host rules. Its answer must name exactly
  // this PR of the slug the bash side resolved (forge_repo), and is kept in
  // GitHub's words, which the round and the evidence already speak.
  const forgejo = () => {
    const result = spawnSync('bash', [path.join(process.env.CEL_ROOT, 'bin/cel'), 'pr', 'view', `${repo}#${number}`, '--json', '--workspace', wsname], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 30000, maxBuffer: 1048576 });
    requireProof(!result.error && result.status === 0, 'forge_unavailable');
    const value = JSON.parse(result.stdout);
    requireProof(object(value) && value.number === Number(number) && ['open', 'merged', 'closed'].includes(value.state) && /^[a-f0-9]{40}$/.test(value.head_sha) && typeof value.head_ref === 'string' && value.head_ref && typeof value.url === 'string' && value.url.endsWith(`/${slug}/pulls/${number}`), 'unknown_remote_pr');
    return { state: value.state.toUpperCase(), headRefOid: value.head_sha, headRefName: value.head_ref };
  };
  const remotePullRequest = () => forge === 'forgejo' ? forgejo() : gh();
  // b230 `--wedged`: a reviewer stuck 'working' cannot answer the native protocol, so its runtime is
  // ended by closing its own Rex block - with the proofs taken immediately before that close - and the
  // cel-gc reconcile then drops only its row: receipt, checkout, native session and verdicts stay. The
  // evidence is saved first, owner-only, beside the retirement proofs.
  const wedgedRetirement = async () => {
    const minutes = wedgedMinutes(process.env.CEL_REVIEWER_WEDGED_MIN);
    const saved = jsonFile(receipt, true);
    const r = followed ?? saved.value;
    requireProof(object(r) && r.name === agent && r.repo === repo && String(r.pr) === number && r.pane_id === receiptPane && r.pane_id === `rex/${r.rex_session}/${r.rex_block}` && r.backend === 'rex' && r.role === 'reviewer', 'receipt_identity_mismatch');
    receiptScope(r);
    requireProof(r.agent === 'pi', 'unsupported_native_runtime', 'protected');
    requireProof(Number.isInteger(r.pid) && r.pid > 1 && typeof r.pid_start === 'string' && path.isAbsolute(r.agent_session?.value || ''), 'incomplete_runtime_receipt');
    requireProof(!['idle', 'done'].includes(r.agent_status), 'reviewer_idle_not_wedged', 'protected');
    requireProof(r.agent_status === 'working', 'reviewer_not_working', 'protected');
    requireProof(liveGeneration({ pid: r.pid, start: r.pid_start }), 'runtime_generation_exited');
    const remote = pullRequestNow({ open: true });
    requireProof(remote.state !== 'OPEN', 'pull_request_open', 'protected');
    const tree = descendants(r.pid), root = tree[0];
    requireProof(root.start === r.pid_start && ['pi', 'pi-coding-agent'].includes(root.argv[0]) && ['node', 'pi', 'bun'].some(name => path.basename(root.exe).startsWith(name)), 'runtime_generation_mismatch');
    const env = root.env;
    requireProof(env.CEL_AGENT_NAME === agent && env.CEL_ROLE === 'reviewer' && env.CEL_REX_RECORD === receipt && path.isAbsolute(env.PI_CODING_AGENT_DIR || ''), 'runtime_launch_identity_mismatch');
    const topology = containerTopology(rex, r);
    requireProof(holdsOnlyItsTerminal(topology, r), 'extra_or_unknown_rex_terminals', 'protected');
    const nativePath = r.agent_session.value;
    requireProof(nativePath.startsWith(`${env.PI_CODING_AGENT_DIR}/sessions/`), 'native_path_outside_launch_root');
    // what is known of it, or a refusal when its session log moved within the threshold
    const stalled = () => {
      const progress = wedgedProgress(nativePath, path.join(env.PI_CODING_AGENT_DIR, 'sessions'));
      const seen = {
        pullRequest: { state: remote.state, headRefOid: remote.headRefOid, headRefName: remote.headRefName },
        progress: { at: new Date(progress.at).toISOString(), source: progress.source, path: progress.path, unwritableSessionLog: progress.unwritable, thresholdMinutes: minutes },
        receiptRewritten: new Date(fs.statSync(receipt).mtimeMs).toISOString(),
      };
      if (Date.now() - progress.at < minutes * 60000) throw Object.assign(new Refusal('recent_progress', 'protected'), { wedged: seen });
      return seen;
    };
    const detail = stalled();
    if (dry) return { status: 'eligible', reason: 'wedged_runtime', receipt, wedged: detail };
    const evidence = { version: 1, type: 'cel-reviewer-wedged-evidence', at: new Date().toISOString(), identity: { name: agent, repo, pr: Number(number), pane_id: receiptPane, pid: r.pid, pid_start: r.pid_start, rex_session: r.rex_session, rex_window: r.rex_window ?? null, rex_block: r.rex_block }, receipt: { path: receipt, hash: saved.hash, copy: saved.value }, ...detail, rule: 'the receipt\'s own rewrite is not progress' };
    const proofDir = path.join(path.dirname(receipt), 'retirements');
    if (!fs.existsSync(proofDir)) fs.mkdirSync(proofDir, { mode: 0o700 });
    noSymlinks(proofDir);
    const proofStat = fs.lstatSync(proofDir);
    requireProof(proofStat.isDirectory() && proofStat.uid === uid && (proofStat.mode & 0o077) === 0, 'unsafe_retirement_proof_directory');
    const evidencePath = path.join(proofDir, `wedged-${agent}-${r.pid}-${r.pid_start}-${crypto.randomUUID()}.json`);
    saveProof(evidencePath, evidence);
    // The same proofs once more, immediately before the close: nothing may have moved since.
    requireProof(jsonFile(receipt, true).hash === saved.hash, 'identity_or_native_tail_changed', 'protected');
    requireProof(liveGeneration({ pid: r.pid, start: r.pid_start }) && descendants(r.pid)[0].start === r.pid_start, 'runtime_generation_exited');
    const now = containerTopology(rex, r);
    requireProof(JSON.stringify(now) === JSON.stringify(topology) && holdsOnlyItsTerminal(now, r), 'rex_terminal_changed', 'protected');
    const again = pullRequestNow({ open: true });
    requireProof(again.state === remote.state && again.headRefOid === remote.headRefOid, 'pull_request_changed', 'protected');
    const window = receiptScope(r) === 'window' ? r.rex_window : topology.windows[0].id;
    // Last of all: a reviewer that resumed while the forge answered moves its log, not its receipt.
    stalled();
    try { rex(['block', 'close', '-s', r.rex_session, '-w', window, r.rex_block], { json: false }); }
    catch { throw new Refusal('wedged_close_failed'); }
    // Only the exact generation's exit is awaited, bounded; nothing here signals a process.
    const deadline = Date.now() + PROTOCOL_TTL;
    while (Date.now() < deadline && liveGeneration({ pid: r.pid, start: r.pid_start })) await new Promise(resolve => setTimeout(resolve, 100));
    requireProof(!liveGeneration({ pid: r.pid, start: r.pid_start }), 'wedged_generation_still_live');
    return { status: 'unknown', reason: 'wedged_runtime_closed', receipt, wedged: { ...detail, evidence: evidencePath } };
  };
  // A reviewer exists for one pull request. While it is open, a new push or
  // a re-review request can still arrive: only a merged or closed PR ends it.
  const pullRequestNow = ({ open = false } = {}) => {
    const remote = remotePullRequest();
    requireProof(remote.state !== 'OPEN' || open, 'pull_request_open', 'protected');
    return remote;
  };
  // The basis read again once the mail and API calls are done: the round's
  // own ledger entry, or - for an ended PR - the forge again (still not open,
  // the same state and head) and this reviewer's own rounds.
  const basisCurrent = (r, basis) => isPullRequestBasis(basis)
    ? JSON.stringify(retirementBasis(r, pullRequestNow({ open: basis.kind === PULL_REQUEST_OPEN_DELIBERATE }), { openPr: basis.kind === PULL_REQUEST_OPEN_DELIBERATE })) === JSON.stringify(basis)
    : currentRoundHash(basis) === basis.hash;
  const snapshot = inspect => {
    const saved = jsonFile(receipt, true), r = followed ?? saved.value;
    const parent = fs.lstatSync(path.dirname(receipt));
    requireProof(parent.isDirectory() && parent.uid === uid && (parent.mode & 0o077) === 0, 'unsafe_receipt_directory');
    requireProof(object(r) && r.name === agent && r.repo === repo && String(r.pr) === number && r.pane_id === receiptPane && r.pane_id === `rex/${r.rex_session}/${r.rex_block}` && r.backend === 'rex' && r.role === 'reviewer', 'receipt_identity_mismatch');
    receiptScope(r);
    requireProof(r.agent === 'pi', 'unsupported_native_runtime', 'protected');
    requireProof(['idle', 'done'].includes(r.agent_status), 'reviewer_not_idle', 'protected');
    requireProof(Number.isInteger(r.pid) && r.pid > 1 && typeof r.pid_start === 'string' && path.isAbsolute(r.cwd) && path.isAbsolute(r.workspace) && path.isAbsolute(r.agent_session?.value || ''), 'incomplete_runtime_receipt');
    requireProof(!repodir || path.resolve(repodir) === path.join(r.workspace, 'repos', repo), 'requested_workspace_repository_mismatch');
    // An exited generation has nothing to retire; it is never asked of its forge.
    requireProof(liveGeneration({ pid: r.pid, start: r.pid_start }), 'runtime_generation_exited');
    const remote = pullRequestNow({ open: openPr });
    const tree = descendants(r.pid), root = tree[0];
    requireProof(root.start === r.pid_start && ['pi', 'pi-coding-agent'].includes(root.argv[0]) && ['node', 'pi', 'bun'].some(name => path.basename(root.exe).startsWith(name)), 'runtime_generation_mismatch');
    const env = root.env;
    requireProof(env.CEL_AGENT_NAME === agent && env.CEL_ROLE === 'reviewer' && env.CEL_REX_RECORD === receipt && env.CEL_WORKSPACE === r.workspace && env.CEL_ROOT === process.env.CEL_ROOT && reviewerRoleFile(env.CEL_ROLE_FILE, r.workspace, number) && path.isAbsolute(env.PI_CODING_AGENT_DIR || ''), 'runtime_launch_identity_mismatch');
    requireProof(root.cwd === r.cwd || root.cwd === `${r.cwd} (deleted)`, 'runtime_cwd_mismatch');
    const capability = nativeCapability(receipt, r);
    if (inspect) {
      requireProof(protocolIdentity(inspect.response, r), 'native_attestation_receipt_changed', 'protected');
      validateNativeResponse(inspect.response, inspect.request);
    }
    const role = ownedFile(env.CEL_ROLE_FILE, 1024 * 1024);
    const processes = validatedProcessEvidence(tree, r, declared, env.CEL_ROOT);
    // Only target topology participates in freshness, not global clients/revision
    // nor - for a window-scoped reviewer - the rest of its product's session.
    const topology = containerTopology(rex, r);
    requireProof(holdsOnlyItsTerminal(topology, r), 'extra_or_unknown_rex_terminals', 'protected');
    const processInfo = rex(['block', 'call', 'process', '{}', ...blockTarget(r)]);
    requireProof(processInfo.child?.pid === r.pid && processInfo.foreground?.pid === r.pid, 'rex_foreground_repurposed', 'protected');
    const capture = rex(['block', 'call', 'format', '{"format":"text","trim":true,"unwrap":true,"max_bytes":983040}', ...blockTarget(r)]);
    const idleProof = inspect ? inspect.response : NATIVE_INSPECT_FOLLOWS;
    emptyComposer(capture, r.cwd, idleProof);
    const round = retirementBasis(r, remote, { openPr });
    const nativePath = r.agent_session.value;
    requireProof(nativePath.startsWith(`${env.PI_CODING_AGENT_DIR}/sessions/`), 'native_path_outside_launch_root');
    const native = ownedFile(nativePath);
    const parsed = inspect ? parseNative(native.bytes, r.cwd, verdictTime(round), inspect.response.live_leaf) : { id: nativeStructure(native.bytes, r.cwd).header.id };
    const taskCutoff = inspect ? parsed.finalAt : Date.now();
    if (root.cwd.endsWith(' (deleted)')) requireProof(fs.readdirSync(`/proc/${r.pid}/cwd`).length === 0, 'deleted_cwd_contains_untracked_evidence');
    const tasks = taskMetadata(r.cwd, parsed, r.pid, taskCutoff);
    const latestProcess = rex(['block', 'call', 'process', '{}', ...blockTarget(r)]);
    requireProof(latestProcess.child?.pid === r.pid && latestProcess.foreground?.pid === r.pid, 'rex_foreground_repurposed', 'protected');
    emptyComposer(rex(['block', 'call', 'format', '{"format":"text","trim":true,"unwrap":true,"max_bytes":983040}', ...blockTarget(r)]), r.cwd, idleProof);
    const count = command('bash', [path.join(env.CEL_ROOT, 'bin/cel'), 'inbox', 'count', '--for', agent, '--all-workspaces', '--workspace', wsname], { json: false }).trim();
    requireProof(/^\d+$/.test(count), 'unknown_mailbox_count');
    requireProof(count === '0', 'pending_reviewer_mail', 'protected');
    const evidence = { receipt: { path: receipt, hash: saved.hash, dev: saved.dev, ino: saved.ino }, identity: r, role: { path: env.CEL_ROLE_FILE, hash: role.hash, size: role.size, encoding: 'base64', contentBase64: role.bytes.toString('base64') }, native: { path: nativePath, hash: native.hash, size: native.size, dev: native.dev, ino: native.ino, ...parsed }, round, remote, tasks, session: topology, ...processes, checkout: { path: r.cwd, kernelCwd: root.cwd, deletedKernelCwd: root.cwd.endsWith(' (deleted)'), repodir } };
    evidence.mail = { alias: agent, workspace: wsname, count: 0 };
    evidence.capability = capability;
    if (inspect) evidence.handshake = { inspect };
    // Mail/API calls can take time. Reject tail, descendants, or terminal writes
    // during those observations; a launch lock is not an idle-state oracle.
    requireProof(ownedFile(receipt, MAX_NATIVE, true).hash === saved.hash && ownedFile(nativePath).hash === native.hash && liveGeneration(root), 'identity_or_native_tail_changed', 'protected');
    requireProof(basisCurrent(r, round) && JSON.stringify(taskMetadata(r.cwd, parsed, r.pid, taskCutoff)) === JSON.stringify(tasks), 'round_or_background_state_changed', 'protected');
    requireProof(JSON.stringify(validatedProcessEvidence(descendants(r.pid), r, declared, env.CEL_ROOT)) === JSON.stringify(processes), 'descendant_tree_changed', 'protected');
    requireProof(JSON.stringify(containerTopology(rex, r)) === JSON.stringify(topology), 'rex_terminal_changed', 'protected');
    return evidence;
  };
  // What a completed retirement says of an open PR's kept checkout: `cel agent start reviewer` finds it by this.
  const keptOpen = packet => ({ openPr: packet.round.kind === PULL_REQUEST_OPEN_DELIBERATE, repo, pr: Number(number), checkout: packet.checkout.path });
  try {
    requireProof(/^[A-Za-z0-9][A-Za-z0-9_.-]*$/.test(repo) && /^[1-9][0-9]*$/.test(number) && /^[A-Za-z0-9][A-Za-z0-9_.-]*$/.test(agent) && /^rex\/[^/]+\/[^/]+$/.test(pane), 'invalid_arguments');
    requireProof(['', 'open-pr', 'wedged'].includes(mode), 'invalid_arguments');
    const following = followReceipt(rex, receipt, pane);
    receiptPane = following.pane;
    followed = following.record;
    if (wedged) return await wedgedRetirement();
    const proofDir = path.join(path.dirname(receipt), 'retirements');
    const completed = path.join(proofDir, `${agent}-${sha(JSON.stringify([repo, number, pane, agent]))}.retired.json`);
    let completion;
    const completedAlreadyRecorded = fs.existsSync(completed);
    if (completedAlreadyRecorded) {
      // A refusal still names the proof: its holder is retirement debt, not a stale row.
      proofPath = completed;
      completion = jsonFile(completed, true).value;
      requireProof(completion.version === 1 && completion.stage === 'retired' && completion.processesExited === true && (completion.sessionAbsent === true || (completion.container === 'window' && completion.containerAbsent === true)) && completion.nativePrefixPreserved === true && (completion.artifactsPreserved === true || completion.recoveredFromPrepared === true) && path.dirname(completion.prepared) === proofDir, 'unknown_retirement_proof');
    } else if (fs.existsSync(proofDir)) {
      noSymlinks(proofDir);
      const directory = fs.lstatSync(proofDir), files = fs.readdirSync(proofDir);
      requireProof(directory.isDirectory() && directory.uid === uid && (directory.mode & 0o077) === 0 && files.length <= 10000, 'unsafe_retirement_proof_directory');
      for (const filename of files.sort()) {
        if (!filename.endsWith('.json') || filename.endsWith('.retired.json')) continue;
        const candidatePath = path.join(proofDir, filename);
        let saved;
        try { saved = jsonFile(candidatePath, true); } catch { continue; }
        const candidate = saved.value, identity = candidate.identity;
        if (!preparedVersion(candidate.version) || candidate.stage !== 'prepared' || identity?.name !== agent || identity.repo !== repo || String(identity.pr) !== number || identity.pane_id !== receiptPane || candidate.receipt?.path !== receipt || !Array.isArray(candidate.processes) || !candidate.processes.length) continue;
        // Interrupted post-close verification must not need a second close.
        // A still-live prepared attempt is NOT retirement authority.
        if (retirementProcessesPresent(candidate)) continue;
        proofPath = candidatePath;
        let nativeExit;
        try { nativeExit = savedExitCommitment(candidatePath, candidate, !dry); } catch { continue; }
        completion = { prepared: candidatePath, preparedHash: saved.hash, recoveredFromPrepared: true, nativeExit: nativeExit.path, nativeExitHash: nativeExit.hash };
        break;
      }
    }
    if (completion) {
      const prepared = jsonFile(completion.prepared, true), original = prepared.value;
      requireProof(prepared.hash === completion.preparedHash && preparedVersion(original.version) && original.stage === 'prepared' && original.identity?.name === agent && original.identity.repo === repo && String(original.identity.pr) === number && original.identity.pane_id === receiptPane && original.receipt.path === receipt && original.processes?.length > 0 && original.processes[0].pid === original.identity.pid && original.processes[0].start === original.identity.pid_start, 'retirement_proof_identity_mismatch');
      requireProof(!repodir || path.resolve(repodir) === path.join(original.identity.workspace, 'repos', repo), 'requested_workspace_repository_mismatch');
      proofPath = completion.prepared;
      const nativeExit = savedExitCommitment(proofPath, original, !dry);
      requireProof(completion.nativeExit === nativeExit.path && completion.nativeExitHash === nativeExit.hash, 'native_exit_commitment_changed');
      requireProof(!retirementProcessesPresent(original), 'process_survived_rex_close');
      const containerVisible = containerPresent(rex, original.identity);
      let nativeLengthAfter = nativePrefixPreserved(original), artifactsPreserved = false;
      archivedInstructionsPreserved(original);
      if (containerVisible) {
        requireProof(!completedAlreadyRecorded, 'completed_rex_session_reappeared', 'protected');
        // Resume only this previously accepted native EXIT's empty container.
        // No new native request, verdict, mailbox read, or live-program kill.
        requireProof(JSON.stringify(artifacts(original.checkout.path, original.version)) === JSON.stringify(original.artifacts), 'checkout_artifacts_changed', 'protected');
        nativePrefixPreserved(original);
        emptyRexContainer(rex, original);
        requireProof(!retirementProcessesPresent(original), 'native_generation_reappeared');
        if (dry) return { status: 'eligible', reason: 'admitted_empty_rex_container_debt', receipt, proof: proofPath, native: original.native.path, checkout: original.checkout.path, verdict: verdictFile(original.round) };
        closeContainer(rex, original.identity);
        nativeLengthAfter = preservedEvidence(original, original.artifacts);
        artifactsPreserved = true;
      }
      if (completion.recoveredFromPrepared && !dry && !fs.existsSync(completed)) {
        saveProof(completed, { version: 1, stage: 'retired', at: new Date().toISOString(), prepared: proofPath, preparedHash: prepared.hash, nativeExit: nativeExit.path, nativeExitHash: nativeExit.hash, processesExited: true, ...containerAbsence(original.identity), nativePrefixPreserved: true, artifactsPreserved, containerRemovalFinished: containerVisible, recoveredFromPrepared: true, nativeLengthAfter, ...keptOpen(original) });
      }
      // This is settlement of an ALREADY stopped exact pane, not a new round
      // grant. New verdicts/mail/native suffixes must not strand the old row.
      let receiptState = 'absent';
      if (fs.existsSync(receipt)) {
        let current;
        try { current = jsonFile(receipt, true); } catch { receiptState = 'unreadable_retained'; }
        if (current) {
          const same = current.hash === original.receipt.hash && current.dev === original.receipt.dev && current.ino === original.receipt.ino;
          receiptState = same ? (dry ? 'original_retained_dry_run' : 'original_removed') : 'replacement_retained';
          if (same && !dry) fs.unlinkSync(receipt);
        }
      }
      if (!dry && original.handshake?.inspect?.request?.nonce) clearSettledRequest(receipt, original.handshake.inspect.request.nonce);
      return { status: 'retired', reason: containerVisible ? 'admitted_empty_rex_container_debt_retired' : completion.recoveredFromPrepared ? 'prepared_retirement_physically_reverified' : 'retirement_reverified', receipt, receiptState, proof: completion.recoveredFromPrepared && dry ? proofPath : completed, prepared: proofPath, native: original.native.path, nativePrefixPreserved: true, nativeLengthAfter, checkout: original.checkout.path, verdict: verdictFile(original.round), openPr: keptOpen(original).openPr };
    }
    requireProof(!proofPath, 'native_exit_commitment_unavailable');
    requireProof(fs.existsSync(receipt), 'receipt_and_retirement_proof_unavailable');
    requireProof(['github', 'forgejo'].includes(forge) && /^[^/\s]+\/[^/\s]+$/.test(slug) && wsname, 'invalid_workspace_arguments');
    const preflight = snapshot();
    const nonce = crypto.randomUUID();
    const inspect = await nativeHandshake(receipt, preflight.identity, 'inspect', nonce);
    const first = snapshot(inspect);
    requireProof(first.receipt.hash === preflight.receipt.hash && first.native.hash === preflight.native.hash && JSON.stringify(first.round) === JSON.stringify(preflight.round) && JSON.stringify(first.remote) === JSON.stringify(preflight.remote), 'identity_or_round_changed_during_native_inspection', 'protected');
    // The inventory comes before a dry run answers: one the real run would
    // refuse (too many files, too many bytes) is refused here too.
    const inventory = artifacts(first.checkout.path);
    if (dry) return { status: 'eligible', reason: first.round.kind === PULL_REQUEST_OPEN_DELIBERATE ? PULL_REQUEST_OPEN_DELIBERATE : first.round.kind === PULL_REQUEST_ENDED ? PULL_REQUEST_ENDED : 'completed_settled_round', receipt, native: first.native.path, checkout: first.checkout.path, verdict: verdictFile(first.round) };
    // The prepared immutable packet is durable BEFORE any irreversible close.
    if (!fs.existsSync(proofDir)) fs.mkdirSync(proofDir, { mode: 0o700 });
    noSymlinks(proofDir);
    const proofStat = fs.lstatSync(proofDir);
    requireProof(proofStat.isDirectory() && proofStat.uid === uid && (proofStat.mode & 0o077) === 0, 'unsafe_retirement_proof_directory');
    const proofStem = path.join(proofDir, `${agent}-${first.identity.pid}-${first.identity.pid_start}-${crypto.randomUUID()}`);
    proofPath = `${proofStem}.json`;
    saveProof(proofPath, { version: PREPARED_VERSION, stage: 'prepared', at: new Date().toISOString(), ...first, artifacts: inventory });
    requireProof(JSON.stringify(artifacts(first.checkout.path)) === JSON.stringify(inventory), 'checkout_artifacts_changed', 'protected');
    const fresh = snapshot(inspect);
    requireProof(JSON.stringify(fresh) === JSON.stringify(first), 'retirement_identity_or_round_changed', 'protected');
    // The native hook commits a graceful SDK shutdown only after checking its
    // actual live leaf, mailbox and in-memory SDK/inbox debt a final time.
    const exit = await nativeHandshake(receipt, first.identity, 'exit', nonce, first.native.leaf);
    const exitProof = `${proofStem}.exit.json`;
    saveProof(exitProof, { version: 1, stage: 'native-exit-committed', prepared: proofPath, ...exit });
    const deadline = Date.now() + PROTOCOL_TTL;
    while (Date.now() < deadline && retirementProcessesPresent(first)) await new Promise(resolve => setTimeout(resolve, 100));
    requireProof(!retirementProcessesPresent(first), 'native_shutdown_not_observed');
    requireProof(JSON.stringify(protocolFile(ownedProtocolPaths(receipt).response).value) === JSON.stringify(exit.response), 'native_exit_commitment_changed');
    // Only the proven empty Rex container may now be removed. No live native
    // process is ever killed by this backend, even after an exit acknowledgment.
    emptyRexContainer(rex, first);
    requireProof(!retirementProcessesPresent(first), 'native_generation_reappeared');
    closeContainer(rex, first.identity);
    const nativeLengthAfter = preservedEvidence(first, inventory);
    const current = jsonFile(receipt, true);
    requireProof(current.hash === first.receipt.hash && current.dev === first.receipt.dev && current.ino === first.receipt.ino, 'receipt_rebound_during_close');
    saveProof(completed, { version: 1, stage: 'retired', at: new Date().toISOString(), prepared: proofPath, preparedHash: ownedFile(proofPath, MAX_NATIVE, true).hash, nativeExit: exitProof, nativeExitHash: ownedFile(exitProof, MAX_NATIVE, true).hash, processesExited: true, ...containerAbsence(first.identity), nativePrefixPreserved: true, nativeLengthAfter, artifactsPreserved: true, ...keptOpen(first) });
    // No broad receipt cleanup: only this exact still-owned generation expires.
    fs.unlinkSync(receipt);
    clearSettledRequest(receipt, nonce);
    return { status: 'retired', reason: first.round.kind === PULL_REQUEST_OPEN_DELIBERATE ? PULL_REQUEST_OPEN_DELIBERATE : 'runtime_exited_session_absent_evidence_preserved', receipt, proof: completed, prepared: proofPath, native: first.native.path, checkout: first.checkout.path, verdict: verdictFile(first.round), openPr: keptOpen(first).openPr };
  } catch (error) {
    if (error instanceof Refusal) return { status: error.status, reason: error.message, receipt, ...(error.wedged ? { wedged: error.wedged } : {}), ...(proofPath ? { proof: proofPath } : {}) };
    // Name the failure: an unexplained "malformed" verdict cannot be told
    // apart from a race when it is seen once, in CI, after the fact.
    const detail = [error?.code || error?.name, String(error?.stack || '').split('\n')[1]?.trim()].filter(Boolean).join(' ');
    return { status: 'unknown', reason: 'unreadable_or_malformed_retirement_evidence', detail, receipt, ...(proofPath ? { proof: proofPath } : {}) };
  }
}

// A prepared packet whose retirement completed (a .retired.json names it) and
// whose PR has ended no longer needs its checkout kept: the evidence the
// packet inventories there is tasks.files (pi background-task metadata). gc
// copies those files beside the packet (<stem>.files/), byte-capped, checks
// each copy against the inventory's hash, and records it in <stem>.settled.json.
// Only then is the checkout no longer cited. A checkout already gone, or task
// files already removed, are recorded the same way, as removed and by what, so
// no record claims files are kept that are not. The packet and its .retired.json
// are never rewritten (the retirement pins their hashes).
export const SETTLED_FILES_CAP = 16 * 1024 * 1024;
// A real call settles at most this many packets: a first pass over hundreds must not run past
// the deadline of the service or the tool that calls it. What it wrote persists; the next call
// carries on. A dry run writes nothing and so is not limited.
export const SETTLE_PER_CALL = 50;
// What the passes did, for tests: settle passes started, directory fsyncs made.
export const settleStats = { passes: 0, directoryFsyncs: 0 };
const PR_ENDED_STATES = ['MERGED', 'CLOSED'];
const packetEnded = packet => PR_ENDED_STATES.includes(packet.remote?.state) || packet.round?.kind === PULL_REQUEST_ENDED;
const isReviewerPacket = (packet, state) => {
  const r = packet.identity, checkout = packet.checkout?.path;
  return preparedVersion(packet.version) && packet.stage === 'prepared' && r?.backend === 'rex' && r.role === 'reviewer' && r.agent === 'pi' && typeof checkout === 'string' && r.cwd === checkout && packet.artifacts?.cwd === checkout && packet.receipt?.path === path.join(state, `${r.name}.json`);
};
function safeDirectory(state, { maxPackets = MAX_PACKETS } = {}) {
  requireProof(path.isAbsolute(state), 'invalid_preservation_lookup');
  const directory = path.join(state, 'retirements');
  noSymlinks(directory);
  const stat = fs.lstatSync(directory);
  requireProof(stat.isDirectory() && stat.uid === uid && (stat.mode & 0o077) === 0, 'unsafe_preservation_directory');
  const files = fs.readdirSync(directory);
  // THE SAME LIMITS AS THE SCAN (preservedScan): entries and PACKETS, not one number of
  // entries - settling adds a .settled.json (and a .files folder) to a packet, so a limit on
  // entries would stop the settle that makes room, and the scan would call the folder whole.
  requireProof(files.length <= MAX_ENTRIES, 'preservation_lookup_too_large');
  requireProof(files.filter(isPacketName).length <= maxPackets, 'preservation_lookup_too_large');
  return { directory, files };
}
// THE CITE INDEX: the cost of a lookup must not grow with packet BYTES. A packet is hundreds
// of KiB (503 live ones were 286 MiB), and gc looks at all of them on every pass and every
// reviewer drop, each time in a new process. What the lookup needs of a packet is small - its
// hash, whether it is a reviewer's, the checkout it names, whether its PR ended - so those are
// kept in <retirements>/.cite-index beside the packets, each under the STAMP of the file they
// came from (device, inode, size, mtime and ctime to the nanosecond, mode, owner). The stamp
// is taken before the read and again after it; an entry is recorded only if the two agree.
//
// The index is never believed beyond what it can vouch for. An entry is used only when the
// file's stamp is exactly the one recorded AND the file was already older than RACY_MS when it
// was read (a rewrite inside the clock's granularity would leave the stamp alone). Anything
// else - no entry, another stamp, a young file, an index that is missing, unreadable, from
// another version or state, or not ours - is read in full, as before. A dry run reads the index
// and writes nothing. Stamps detect changed packets, not edits to the index. The guard
// refuses agent edit tools, common shell writers and inline interpreters naming this folder.
// It is a tripwire, not isolation: removing or moving the parent can still replace the tree.
// The index is a cache: deleting it costs one full read.
const INDEX_NAME = '.cite-index';
const INDEX_VERSION = 1;
const INDEX_LIMIT = 256 * 1024 * 1024;
const warnedIndexes = new Set();
function warnOversize(directory) {
  if (warnedIndexes.has(directory)) return;
  warnedIndexes.add(directory);
  console.warn(`${path.join(directory, INDEX_NAME)} exceeds ${INDEX_LIMIT / 1024 / 1024} MiB. Checks may need to read the original packets again.`);
}
function cleanIndexTemps(directory) {
  for (const name of fs.readdirSync(directory)) {
    const match = /^\.cite-index\.([1-9]\d*)\.tmp$/.exec(name);
    if (!match) continue;
    const pid = Number(match[1]);
    // Saves are synchronous. Our own name is left over from an earlier process.
    if (pid !== process.pid) {
      try { process.kill(pid, 0); continue; } catch (e) { if (e.code !== 'ESRCH') continue; }
    }
    try { fs.unlinkSync(path.join(directory, name)); } catch { /* already gone or not ours */ }
  }
}
const racyFromEnv = () => { const v = process.env.CEL_RETIRE_RACY_MS; return v !== undefined && v !== '' && Number.isFinite(Number(v)) && Number(v) >= 0 ? Number(v) : 2000; };
const stampOf = st => `${st.dev}:${st.ino}:${st.size}:${st.mtimeNs}:${st.ctimeNs}:${st.mode}:${st.uid}`;
// Whether the file is one ownedFile would read at all: a regular file of ours, private, not too big.
const readable = (st, limit) => st.isFile() && Number(st.uid) === uid && st.size <= BigInt(limit) && (Number(st.mode) & 0o077) === 0;
class CiteIndex {
  constructor(directory, state, { readOnly = false, racyMs = racyFromEnv() } = {}) {
    this.directory = directory; this.state = state; this.readOnly = readOnly; this.racyMs = racyMs;
    this.entries = new Map(); this.touched = new Set(); this.dirty = false;
    try {
      const target = path.join(directory, INDEX_NAME);
      if (fs.lstatSync(target).size > INDEX_LIMIT) warnOversize(directory);
      const file = jsonFile(target, true, INDEX_LIMIT);
      const v = file.value;
      if (object(v) && v.version === INDEX_VERSION && v.state === state && object(v.entries)) {
        for (const [k, e] of Object.entries(v.entries)) if (object(e) && typeof e.stamp === 'string' && Number.isFinite(e.seen)) this.entries.set(k, e);
      } else this.dirty = true;
    } catch (error) { if (error?.code !== 'ENOENT') this.dirty = true; }
  }
  // the entry for `key` when this stamp is the one it was recorded under and was not racy
  vouch(key, st) {
    this.touched.add(key);
    const e = this.entries.get(key);
    if (!e || e.stamp !== stampOf(st)) return null;
    const changed = Math.max(Number(st.mtimeNs), Number(st.ctimeNs)) / 1e6;
    return e.seen - changed > this.racyMs ? e : null;
  }
  // `after` is the stamp taken once the file was read: the entry is kept only if it is the same
  record(key, before, after, facts) {
    this.touched.add(key);
    if (stampOf(before) !== stampOf(after)) { this.drop(key); return; }
    this.entries.set(key, { stamp: stampOf(before), seen: Date.now(), ...facts });
    this.dirty = true;
  }
  drop(key) { if (this.entries.delete(key)) this.dirty = true; }
  save({ prune = false } = {}) {
    if (prune) for (const key of [...this.entries.keys()]) if (!this.touched.has(key)) this.drop(key);
    if (this.readOnly) return;
    try { cleanIndexTemps(this.directory); } catch { /* best effort */ }
    if (!this.dirty) return;
    const target = path.join(this.directory, INDEX_NAME), temporary = `${target}.${process.pid}.tmp`;
    let created = false;
    try {
      // Never publish a cache too large for the next reader. Missing entries are safe misses.
      const entries = Object.fromEntries(this.entries);
      let body = JSON.stringify({ version: INDEX_VERSION, state: this.state, entries });
      if (Buffer.byteLength(body) > INDEX_LIMIT) {
        warnOversize(this.directory);
        let excess = Buffer.byteLength(body) - INDEX_LIMIT;
        for (const key of Object.keys(entries)) {
          excess -= Buffer.byteLength(JSON.stringify({ [key]: entries[key] })) - 2;
          delete entries[key];
          if (excess <= 0) break;
        }
        body = JSON.stringify({ version: INDEX_VERSION, state: this.state, entries });
      }
      const fd = fs.openSync(temporary, fs.constants.O_WRONLY | fs.constants.O_CREAT | fs.constants.O_EXCL, 0o600);
      created = true;
      try { fs.writeFileSync(fd, body); } finally { fs.closeSync(fd); }
      fs.renameSync(temporary, target);
      this.dirty = false;
    } catch { if (created) try { fs.unlinkSync(temporary); } catch { /* best effort */ } }
  }
}
// What a lookup needs of one packet file, from the index when it can vouch for the file, else
// from reading it in full (which the index then remembers). Throws what jsonFile throws.
function packetFacts(directory, filename, state, index) {
  const full = path.join(directory, filename);
  const before = fs.lstatSync(full, { bigint: true });
  const usable = readable(before, MAX_NATIVE);
  if (usable) { const hit = index.vouch(filename, before); if (hit) return hit; }
  let saved;
  try { saved = jsonFile(full, true); } catch (error) {
    if (usable && error instanceof SyntaxError) {
      const facts = { skip: 'syntax', message: error.message };
      index.record(filename, before, fs.lstatSync(full, { bigint: true }), facts);
      return facts;
    }
    index.drop(filename);
    throw error;
  }
  const packet = saved.value;
  const facts = packet === null || typeof packet !== 'object' ? { skip: 'not_an_object' } : isReviewerPacket(packet, state)
    ? { hash: saved.hash, reviewer: true, checkout: packet.checkout.path, ended: packetEnded(packet) } : { hash: saved.hash, reviewer: false };
  if (usable) index.record(filename, before, fs.lstatSync(full, { bigint: true }), facts);
  return facts;
}
// The hash of a copy settleCompleted kept, from the index when it can vouch for the file.
function copyHash(directory, file, limit, index) {
  const key = path.relative(directory, file);
  let before = null;
  try { before = fs.lstatSync(file, { bigint: true }); } catch { /* ownedFile says why */ }
  const usable = before && readable(before, limit);
  if (usable) { const hit = index.vouch(key, before); if (hit) return hit.hash; }
  const read = ownedFile(file, limit, true);
  if (usable) index.record(key, before, fs.lstatSync(file, { bigint: true }), { hash: read.hash });
  return read.hash;
}
const settledPath = prepared => `${prepared.slice(0, -'.json'.length)}.settled.json`;
// The settled record of a packet, when it is whole: it names this packet's
// hash and every copy it lists is still there with its hash.
function settledRecord(prepared, preparedHash, index) {
  let record;
  try { record = jsonFile(settledPath(prepared), true).value; } catch { return null; }
  if (!object(record) || record.version !== 1 || record.stage !== 'files-settled' || record.prepared !== prepared || record.preparedHash !== preparedHash || !Array.isArray(record.copied) || !Array.isArray(record.removed)) return null;
  try {
    const dir = path.resolve(`${prepared.slice(0, -'.json'.length)}.files`);
    for (const c of record.copied) {
      if (typeof c.copy !== 'string' || !path.resolve(dir, c.copy).startsWith(dir + path.sep)) return null;
      if (copyHash(path.dirname(prepared), path.join(dir, c.copy), SETTLED_FILES_CAP + 1, index) !== c.hash) return null;
    }
  } catch { return null; }
  return record;
}
export function settleCompleted(state, { cap = SETTLED_FILES_CAP, now = () => new Date(), dry = false, limit = SETTLE_PER_CALL, maxPackets = MAX_PACKETS, index: shared = null, racyMs } = {}) {
  settleStats.passes++;
  const result = { settled: [], kept: [], more: false };
  let wrote = 0;
  let listing;
  try { listing = safeDirectory(state, { maxPackets }); } catch { return result; }
  const { directory, files } = listing;
  const index = shared ?? new CiteIndex(directory, state, { readOnly: dry, racyMs });
  try {
  const completedFor = new Set();
  for (const filename of files.sort()) {
    if (!filename.endsWith('.retired.json')) continue;
    try {
      const c = jsonFile(path.join(directory, filename), true).value;
      if (object(c) && c.version === 1 && c.stage === 'retired' && c.processesExited === true && typeof c.prepared === 'string' && path.dirname(c.prepared) === directory) completedFor.add(c.prepared);
    } catch { /* an unreadable completion completes nothing */ }
  }
  // EVERY prepared reviewer packet is looked at, whatever its retirement's state: a checkout
  // that is gone is recorded as gone (nothing is kept for it, and no record may claim there is);
  // one that stands is settled only when its retirement completed and its PR ended.
  for (const filename of files) {
    if (!isPacketName(filename)) continue;
    const prepared = path.join(directory, filename);
    try {
      // What the index knows of the packet decides whether it is looked at at all; only a
      // packet that is to be settled (or held) is read in full.
      const facts = packetFacts(directory, filename, state, index);
      if (facts.skip === 'syntax') { result.kept.push({ prepared, reason: facts.message }); continue; }
      if (!facts.reviewer || settledRecord(prepared, facts.hash, index)) continue;
      const checkoutGone = !fs.existsSync(facts.checkout);
      if (!checkoutGone && !completedFor.has(prepared)) continue; // a retirement not completed keeps its checkout
      if (!checkoutGone && !facts.ended) { result.kept.push({ checkout: facts.checkout, reason: 'pull_request_not_ended' }); continue; }
      if (!dry && wrote >= limit) { result.more = true; continue; } // the next call carries on
      const saved = jsonFile(prepared, true), packet = saved.value;
      if (!isReviewerPacket(packet, state)) continue; // changed since the index saw it
      const checkout = packet.checkout.path, inventory = Array.isArray(packet.tasks?.files) ? packet.tasks.files : [];
      if (!dry && fs.existsSync(settledPath(prepared))) fs.unlinkSync(settledPath(prepared)); // no longer whole: settle again
      const copyDir = `${prepared.slice(0, -'.json'.length)}.files`;
      const copied = [], removed = [], plan = [];
      let total = 0, hold = null;
      for (const item of inventory) {
        const rel = typeof item?.path === 'string' ? path.relative(checkout, item.path) : '';
        if (!rel || rel.startsWith('..') || path.isAbsolute(rel) || typeof item.hash !== 'string') { hold = 'inventory_entry_outside_checkout'; break; }
        let file = null;
        if (!checkoutGone) {
          try { file = ownedFile(item.path, cap); } catch (error) {
            if (error.code !== 'ENOENT') { hold = 'task_file_unreadable_or_over_cap'; break; }
          }
        }
        if (!file) { removed.push({ path: item.path, hash: item.hash, size: item.size }); continue; }
        if (file.hash !== item.hash) { hold = 'task_file_differs_from_inventory'; break; }
        total += file.size;
        if (total > cap) { hold = 'task_files_over_cap'; break; }
        plan.push({ rel, item, file });
      }
      if (hold) { result.kept.push({ checkout, reason: hold }); continue; }
      // A DRY RUN WRITES NOTHING: it says what it would settle, and creates no folder or file.
      if (dry) { result.settled.push({ checkout, copied: plan.length, removed: removed.length }); continue; }
      if (plan.length) {
        fs.mkdirSync(copyDir, { recursive: true, mode: 0o700 });
        for (const { rel, item, file } of plan) {
          const target = path.join(copyDir, rel);
          fs.mkdirSync(path.dirname(target), { recursive: true, mode: 0o700 });
          const fd = fs.openSync(target, fs.constants.O_WRONLY | fs.constants.O_CREAT | fs.constants.O_TRUNC, 0o600);
          try { fs.writeFileSync(fd, file.bytes); fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
          requireProof(ownedFile(target, cap + 1, true).hash === item.hash, 'task_file_copy_differs');
          copied.push({ path: item.path, copy: rel, hash: item.hash, size: file.size });
        }
      }
      // recordedBy is who wrote this record; removedBy is who removed the files it lists (gc did
      // not: they were gone, or their checkout was, before it looked).
      saveProof(settledPath(prepared), { version: 1, stage: 'files-settled', at: now().toISOString(), recordedBy: 'cel gc (retire.mjs settleCompleted)', removedBy: removed.length || checkoutGone ? 'unknown - gone before gc looked' : 'nothing removed them: all are kept', prepared, preparedHash: saved.hash, checkout, checkoutGone, pullRequestEnded: packetEnded(packet), copyDir, cap, copied, removed, note: 'Files in removed were already gone when gc settled this packet; nothing is kept for them. The retired record\'s artifactsPreserved does not cover them.' }, { syncDirectory: false });
      wrote++;
      result.settled.push({ checkout, copied: copied.length, removed: removed.length });
    } catch (error) { result.kept.push({ prepared, reason: error?.message ?? 'unknown' }); }
  }
  // one directory fsync for the call, not one per record
  if (wrote > 0) fsyncDirectory(directory);
  return result;
  } finally { if (!shared) index.save(); }
}

// The checkouts a retained prepared packet cites: its checkout, its
// identity's cwd and its artifacts' cwd all one path, and its receipt this
// state's. One read of the packets answers a whole gc pass (rather than one
// read per checkout); the one-checkout CLI asks the same scan about one.
//
// A LOOKUP THAT CANNOT READ THE FOLDER IN FULL IS NOT "NOTHING IS CITED". preservedScan says
// whether it read everything (complete) and why not; the callers that decide a removal (the
// CLI below, which gc asks) keep EVERY checkout when it did not. A file that is not a packet
// of ours (wrong mode, not JSON, JSON that is not an object) is read in full and cites
// nothing, so it is passed over, as it always was; anything else that stops the scan - the
// folder unsafe, too many packets, a listing or a read that fails - leaves it incomplete.
//
// A packet whose retirement completed and whose files are settled (settleCompleted), or whose
// checkout is gone and recorded so, no longer cites its checkout.
//
// The limit counts PACKETS (the prepared files), not entries: a settled packet is four or
// five entries (.json, .retired.json, .exit.json, .settled.json, .files/), and the folder
// grows with them. Names are listed once and the rest of the work is per packet.
export const MAX_PACKETS = 50000;
const MAX_ENTRIES = 1000000;
const isPacketName = filename => filename.endsWith('.json') && !/\.(retired|exit|settled)\.json$/.test(filename);
export function preservedScan(state, { maxPackets = MAX_PACKETS, index: shared = null, readOnly = false, racyMs } = {}) {
  const cited = new Set();
  let reason = null, index = shared;
  try {
    requireProof(path.isAbsolute(state), 'invalid_preservation_lookup');
    const directory = path.join(state, 'retirements');
    try { fs.lstatSync(directory); } catch (error) {
      if (error.code === 'ENOENT') return { cited, complete: true, reason }; // no packets yet: nothing to cite
      throw error;
    }
    noSymlinks(directory);
    const stat = fs.lstatSync(directory);
    requireProof(stat.isDirectory() && stat.uid === uid && (stat.mode & 0o077) === 0, 'unsafe_preservation_directory');
    const files = fs.readdirSync(directory);
    requireProof(files.length <= MAX_ENTRIES, 'preservation_lookup_too_large');
    const packets = files.filter(isPacketName);
    requireProof(packets.length <= maxPackets, 'preservation_lookup_too_large');
    index ??= new CiteIndex(directory, state, { readOnly, racyMs });
    // the retirements that completed (their packet may stop citing its checkout once settled)
    const completed = new Set();
    for (const filename of files) {
      if (!filename.endsWith('.retired.json')) continue;
      try {
        const c = jsonFile(path.join(directory, filename), true).value;
        if (object(c) && c.version === 1 && c.stage === 'retired' && c.processesExited === true && typeof c.prepared === 'string') completed.add(c.prepared);
      } catch { /* not a completion */ }
    }
    for (const filename of packets) {
      let facts;
      try { facts = packetFacts(directory, filename, state, index); } catch (error) {
        // a packet mid-rewrite could be one of ours: it was not read, so the scan is not whole
        if (error instanceof Refusal && error.message === 'evidence_changed_during_read') throw error;
        if (error instanceof Refusal || error instanceof SyntaxError) continue; // not a packet of ours (wrong mode, too large, not JSON)
        throw error; // a read that failed
      }
      if (facts.skip) continue; // read in full, and no packet of ours (not JSON, or JSON that is no object)
      if (facts.reviewer) {
        const full = path.join(directory, filename);
        const record = settledRecord(full, facts.hash, index);
        if (record && (completed.has(full) || record.checkoutGone === true)) continue;
        cited.add(facts.checkout);
      }
    }
  } catch (error) { reason = error?.message || error?.code || 'unreadable'; }
  // what was not looked at this time (packets and copies that are gone) leaves the index - only
  // after a whole scan, which looked at everything
  if (index && !shared) index.save({ prune: reason === null });
  return { cited, complete: reason === null, reason };
}
// What it found, whether or not it was whole (the library's view; gc asks preservedScan).
export function preservedCheckouts(state) {
  return preservedScan(state).cited;
}

// ONE settle pass per call, whatever is asked, then ONE scan. In a dry run what the pass
// would settle is not cited (the real run will have settled it). The answer is the scan's:
// {cited, complete, reason} - a folder the pass could not read in full is `complete: false`
// (the settle wrote nothing: it refuses the same folders), and gc keeps every checkout.
export function lookupScan(state, dry = false, { racyMs } = {}) {
  // one index for the whole lookup: the settle pass and the scan read it (and the packets it
  // cannot vouch for) once between them
  let index = null;
  try { if (path.isAbsolute(state) && fs.lstatSync(path.join(state, 'retirements')).isDirectory()) index = new CiteIndex(path.join(state, 'retirements'), state, { readOnly: dry, racyMs }); } catch { /* the scan says why */ }
  let would = [];
  try { would = settleCompleted(state, { dry, index, racyMs }).settled.map(x => x.checkout); } catch { /* settling is best effort */ }
  const scan = preservedScan(state, { index, racyMs });
  if (index) index.save({ prune: scan.complete });
  if (dry) for (const c of would) scan.cited.delete(c);
  return scan;
}
export const lookupCited = (state, dry = false) => lookupScan(state, dry).cited;

// A CHECKOUT WHOSE GIT ENTRY IS LOST. Git cannot say whose it is (its record is gone), so the retained reviewer packets
// that name its path do. retiredCheckout answers for that one path with each such packet's identity (workspace, repo,
// PR), the head its retirement recorded, and whether that retirement completed: a .retired.json that names the packet by
// its path and its hash. Only the packets that name the path are read in full. {blocked: <why>} when an unreadable packet
// may name this path: only this checkout is kept for it. {unknown: <why>} when the folder as a whole cannot be
// read in full, so the caller keeps the checkout. A dry run writes nothing.
const retirementCompleted = (directory, files, prepared, preparedHash) => files.some(filename => {
  if (!filename.endsWith('.retired.json')) return false;
  try {
    const c = jsonFile(path.join(directory, filename), true).value;
    return object(c) && c.version === 1 && c.stage === 'retired' && c.processesExited === true && typeof c.prepared === 'string'
      && path.resolve(c.prepared) === path.resolve(prepared) && c.preparedHash === preparedHash;
  } catch { return false; } // an unreadable completion completes nothing
});
// The repo and PR a checkout or packet name marks as a review: the text before the first -pr-<n>, and <n>.
const PR_MARK = /-pr-(\d+)(?=[-.]|$)/;
const reviewMark = name => { const m = PR_MARK.exec(name); return m ? { repo: name.slice(0, m.index), pr: m[1] } : null; };
export function retiredCheckout(state, checkout, { readOnly = false, racyMs } = {}) {
  try {
    requireProof(path.isAbsolute(state) && path.isAbsolute(checkout), 'invalid_preservation_lookup');
    try { fs.lstatSync(path.join(state, 'retirements')); } catch (error) {
      if (error.code === 'ENOENT') return { records: [] }; // no packets yet, so none names it
      throw error;
    }
    const { directory, files } = safeDirectory(state);
    const index = new CiteIndex(directory, state, { readOnly, racyMs });
    const records = [];
    // A packet that cannot be read names no checkout, so it cannot be ruled out as this one's record. It is
    // about another checkout only when its own file name says so: the reviewer's alias carries <repo>-pr-<n>.
    const own = reviewMark(path.basename(checkout));
    const aboutAnother = name => { const m = reviewMark(name); return !!(m && own && (m.repo !== own.repo || m.pr !== own.pr)); };
    const unreadable = [];
    for (const filename of files) {
      if (!isPacketName(filename)) continue;
      let facts;
      try { facts = packetFacts(directory, filename, state, index); } catch (error) {
        // a packet mid-rewrite could be one of ours: it was not read, so the answer is not whole
        if (error instanceof Refusal && error.message === 'evidence_changed_during_read') throw error;
        if (error instanceof Refusal || error instanceof SyntaxError) { unreadable.push(filename); continue; }
        throw error;
      }
      // a readable file that does not parse to an object names nothing; bad JSON is unreadable, as above
      if (facts.skip === 'syntax') { unreadable.push(filename); continue; }
      if (facts.skip || !facts.reviewer || facts.checkout !== checkout) continue;
      const prepared = path.join(directory, filename), saved = jsonFile(prepared, true), packet = saved.value;
      records.push({
        prepared, workspace: packet.identity.workspace, repo: packet.identity.repo, pr: String(packet.identity.pr),
        head: packet.remote?.headRefOid ?? '', completed: retirementCompleted(directory, files, prepared, saved.hash),
      });
    }
    const named = unreadable.find(name => !aboutAnother(name));
    if (!readOnly) index.save();
    // blocked is this checkout's alone: the folder as a whole was read, and only this checkout is kept for it
    if (named !== undefined) return { blocked: `retirement packet ${named} cannot be read, and it may name this checkout` };
    return { records };
  } catch (error) {
    return { unknown: error?.message || error?.code || 'unreadable' };
  }
}

// WHETHER A CHECKOUT WHOSE GIT ENTRY IS LOST HOLDS EXACTLY A COMMIT'S FILES, AND NOTHING ELSE. Its files are compared with
// that commit's tree in the repository (the repo's main checkout), by git's own object ids: a regular file's mode and
// content, a link's target. The regenerable folders gc already ignores (cacheDirectory) are not compared. Each file that
// differs, is extra or is missing is named. A commit the repository does not have is 'no-commit'. Nothing is written.
const BLOB_LIMIT = 1024 * 1024 * 1024;
const ENTRY_LIMIT = 200000;
const gitBlobId = bytes => crypto.createHash('sha1').update(`blob ${bytes.length}\0`).update(bytes).digest('hex');
export function checkoutMatchesHead(checkout, repodir, head) {
  try {
    requireProof(path.isAbsolute(checkout) && path.isAbsolute(repodir), 'invalid_checkout_comparison');
    if (!/^[0-9a-f]{40}$/.test(head)) return { status: 'no-commit' };
    const git = args => spawnSync('git', ['-C', repodir, ...args], { stdio: ['ignore', 'pipe', 'pipe'], timeout: 60000, maxBuffer: BLOB_LIMIT, env: fixedGitEnv() });
    const commit = git(['rev-parse', '--verify', '--quiet', `${head}^{commit}`]);
    if (commit.error || commit.status !== 0) return { status: 'no-commit' };
    const gitdir = git(['rev-parse', '--absolute-git-dir']), listed = git(['ls-tree', '-r', '-z', '--full-tree', head]);
    requireProof(!gitdir.error && gitdir.status === 0 && !listed.error && listed.status === 0, 'commit_tree_unreadable');
    const tree = new Map();
    for (const entry of listed.stdout.toString('utf8').split('\0')) {
      const match = /^(\d{6}) (\w+) ([0-9a-f]{40})\t([\s\S]+)$/.exec(entry);
      if (match) tree.set(match[4], { mode: match[1], type: match[2], oid: match[3] });
    }
    const gitIgnoring = ['--git-dir', gitdir.stdout.toString('utf8').trim(), '--work-tree', checkout];
    const differences = [];
    const compare = (rel, mode, content) => {
      const want = tree.get(rel);
      if (!want) { differences.push({ path: rel, kind: 'extra' }); return; }
      tree.delete(rel);
      if (want.type !== 'blob' || want.mode !== mode || want.oid !== gitBlobId(content)) differences.push({ path: rel, kind: 'changed' });
    };
    let entries = 0, bytes = 0;
    const queue = [''];
    while (queue.length) {
      const dir = queue.pop();
      for (const name of fs.readdirSync(path.join(checkout, dir)).sort()) {
        const rel = dir ? `${dir}/${name}` : name;
        if (rel === '.git') continue; // the checkout's own git entry, the one that is lost
        requireProof(++entries <= ENTRY_LIMIT, 'checkout_too_large');
        const filename = path.join(checkout, rel), stat = fs.lstatSync(filename);
        if (stat.isDirectory()) {
          if (!cacheDirectory(checkout, rel, PREPARED_VERSION, gitIgnoring)) queue.push(rel);
        } else if (stat.isSymbolicLink()) {
          compare(rel, '120000', Buffer.from(fs.readlinkSync(filename)));
        } else if (stat.isFile()) {
          requireProof((bytes += stat.size) <= BLOB_LIMIT, 'checkout_too_large');
          compare(rel, (stat.mode & 0o111) ? '100755' : '100644', fs.readFileSync(filename));
        } else {
          differences.push({ path: rel, kind: 'special' });
        }
      }
    }
    for (const rel of tree.keys()) differences.push({ path: rel, kind: 'missing' });
    return differences.length ? { status: 'differs', differences } : { status: 'match' };
  } catch (error) {
    return { status: 'unreadable', reason: error?.message || error?.code || 'unreadable' };
  }
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  if (process.argv[2] === '--checkout-preserved') {
    // "NOT CITED" IS A POSITIVE ANSWER. Only a complete scan that does not cite the checkout
    // prints `clear` on stdout; a folder not read in full prints `unknown <why>` (gc says it
    // once); anything else - cited, or this script failing to run at all (exit 1, 127, killed:
    // nothing on stdout) - is "kept" to every caller, which compares the output, never the status.
    const scan = lookupScan(process.argv[4], process.argv[5] === '--dry');
    if (!scan.complete) {
      process.stderr.write(`gc: the retirement packets could not be read in full (${scan.reason}); every checkout is kept\n`);
      process.stdout.write(`unknown ${scan.reason}\n`);
    } else if (path.isAbsolute(process.argv[3] ?? '') && !scan.cited.has(process.argv[3])) process.stdout.write('clear\n');
  } else if (process.argv[2] === '--checkouts-preserved') {
    // a JSON array of the cited checkouts; an object {"unknown": <why>} when it could not read in full
    const scan = lookupScan(process.argv[3], process.argv[4] === '--dry');
    process.stdout.write(`${JSON.stringify(scan.complete ? [...scan.cited] : { unknown: scan.reason })}\n`);
  } else if (process.argv[2] === '--retired-checkout') {
    // {"records": [...]} for the retained reviewer packets that name this checkout, or {"unknown": <why>}; a dry run writes nothing
    process.stdout.write(`${JSON.stringify(retiredCheckout(process.argv[3], process.argv[4], { readOnly: process.argv[5] === '--dry' }))}\n`);
  } else if (process.argv[2] === '--checkout-matches-head') {
    // {"status": "match"|"differs"|"no-commit"|"unreadable", ...} for a checkout whose git entry is lost; writes nothing
    process.stdout.write(`${JSON.stringify(checkoutMatchesHead(process.argv[3], process.argv[4], process.argv[5]))}\n`);
  } else if (process.argv[2] === '--settle-completed') {
    process.stdout.write(`${JSON.stringify(settleCompleted(process.argv[3], { dry: process.argv[4] === '--dry' }))}\n`);
  } else {
    const [repo, pr, pane, agent, dry, receipt, wsname, slug, helpers = '', githubUser = '', repodir = '', ghBin = '', toolPath = '', forge = '', mode = ''] = process.argv.slice(2);
    const result = await retire({ repo, pr, pane, agent, dry: dry === '1', receipt, wsname, slug, forge, declared: helpers.split('\n').filter(Boolean).map(line => line.split('\t')), githubUser, repodir, ghBin, toolPath, mode });
    process.stdout.write(`${JSON.stringify(result)}\n`);
    process.exitCode = result.status === 'retired' || (dry === '1' && result.status === 'eligible') ? 0 : result.status === 'protected' ? 3 : 2;
  }
}
