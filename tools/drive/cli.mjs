#!/usr/bin/env node
// `cel agent list --orchestrators|tail|receipt`. `send` lives in lib/drive.sh: it is
// `cel inbox send` and nothing else, so the delivery rules stay in the omp
// inbox hook - the only code that can see isIdle() and the composer.
//
// Who is running comes from `cel agent list --json` - lib/rex.sh's
// cel_agent_list, Herdr's agents and every managed Rex session, the one
// inventory - with `herdr pane list` only for what a Herdr pane adds (its
// sidebar label, anything its agent row leaves out). Never `cel fleet`: a
// cold fleet read can take tens of seconds under load, and a chat view cannot
// wait on the whole fleet to show one conversation.
import fs from "node:fs";
import path from "node:path";
import { execFile } from "node:child_process";
import { fileURLToPath } from "node:url";
import { Tailer, Normaliser, parseLines, sessionPath } from "./transcript.mjs";

const die = (m, rc = 1) => { process.stderr.write(`cel agent: ${m}\n`); process.exit(rc); };
const CEL = path.join(process.env.CEL_ROOT || path.join(path.dirname(fileURLToPath(import.meta.url)), "..", ".."), "bin", "cel");
// `cel inbox <args>`, read through the runtime (its export and cursors): a read that fails rejects with what it said.
const inboxRead = (args) => new Promise((res, rej) => {
  execFile(CEL, ["inbox", ...args], { timeout: 30000, maxBuffer: 256 << 20 }, (err, out) => (err ? rej(new Error(String(out || err.message).trim())) : res(out)));
});
const readJson = (cmd, args, timeout) => new Promise((res) => {
  execFile(cmd, args, { timeout, maxBuffer: 64 << 20 }, (err, out) => {
    if (err) return res(null);
    try { res(JSON.parse(out)); } catch { res(null); }
  });
});

// CEL_DRIVE_WS: "name<TAB>path" lines from the registry, passed in by
// lib/drive.sh so this process does not parse YAML.
function workspaces() {
  return (process.env.CEL_DRIVE_WS || "").split("\n").map((l) => l.split("\t")).filter((p) => p[0] && p[1])
    .map(([name, p]) => ({ name, path: p.replace(/\/+$/, "") })).sort((a, b) => b.path.length - a.path.length);
}
function placeOf(cwd, wss) {
  if (!cwd) return { workspace: null, product: null };
  const w = wss.find((x) => cwd === x.path || cwd.startsWith(x.path + "/"));
  if (!w) return { workspace: null, product: null };
  const rest = cwd.slice(w.path.length).split("/").filter(Boolean);
  const i = rest.findIndex((s) => s === "repos" || s === "products");
  return { workspace: w.name, product: i >= 0 && rest[i + 1] ? rest[i + 1] : null };
}
// Only orchestrators are listed: an `-orch` name, or root.
const isOrch = (n) => typeof n === "string" && (/-orch$/.test(n) || n === "root");

async function list(all = false) { // every agent that has a conversation when all; the orchestrators otherwise
  const [agents, panes] = await Promise.all([readJson(CEL, ["agent", "list", "--json"], 30000), readJson("herdr", ["pane", "list"], 5000)]);
  const arr = agents && agents.result && Array.isArray(agents.result.agents) ? agents.result.agents : null;
  if (!arr) return null;
  const byPane = new Map(((panes && panes.result && panes.result.panes) || []).map((p) => [p.pane_id, p]));
  const wss = workspaces();
  return arr.filter((a) => a && (all || isOrch(a.name))).map((a) => {
    const backend = a.backend || "herdr";
    // a Rex block (rex/<session>/<block>) is no Herdr pane
    const p = (backend === "herdr" && byPane.get(a.pane_id)) || {};
    const runtime = a.agent || p.agent || null;
    const cwd = a.cwd || p.cwd || null;
    return {
      name: a.name, backend, pane: a.pane_id, runtime,
      status: a.agent_status || p.agent_status || null,
      session: sessionPath(a.agent_session || p.agent_session, cwd, runtime),
      cwd, label: p.label || null, ...placeOf(cwd, wss),
    };
  });
}
async function find(name) {
  const all = await list(true);
  if (!all) die("the agent inventory (cel agent list) did not answer - unknown, not empty", 3);
  const o = all.find((x) => x.name === name);
  if (!o) die(`no agent named '${name}' (cel agent list --all)`, 2);
  return o;
}

function fmt(e) {
  const t = e.ts ? String(e.ts).slice(11, 16) + " " : "";
  switch (e.kind) {
    case "user": return `${t}> ${e.text}`;
    case "assistant": return `${t}${e.text}`;
    case "thinking": return `${t}… (thinking)`;
    case "tool": return `${t}  ${e.tool.isError ? "✗" : "·"} ${e.tool.summary}`;
    case "system": return `${t}[${e.source || "system"}] ${e.text}`;
    case "compaction": return `${t}──── compacted ────\n${e.text}`;
    default: return `${t}${e.text || ""}`;
  }
}

async function tail(args) {
  const name = args.find((a) => !a.startsWith("--") && args[args.indexOf(a) - 1] !== "--since");
  if (!name) die("usage: cel agent tail <orch> [--json] [--follow] [--since <entry-id>]");
  const json = args.includes("--json"), follow = args.includes("--follow");
  const si = args.indexOf("--since"); let since = si >= 0 ? args[si + 1] : null;
  const emit = (e) => process.stdout.write((json ? JSON.stringify(e) : fmt(e)) + "\n");
  let o = await find(name);
  if (!o.session) die(`${name}: its inventory row names no session file`, 3);
  let t = new Tailer(o.session);
  const first = parseLines(t.poll(), o.runtime);
  let start = 0;
  if (since) { const i = first.map((e) => e.id).lastIndexOf(since); start = i >= 0 ? i + 1 : 0; }
  for (const e of first.slice(start)) emit(e);
  if (!follow) return;
  let n = new Normaliser(o.runtime);
  for (const e of first) if (e.kind === "tool") n.calls.set(e.id, e);
  const ms = Number(process.env.CEL_DRIVE_POLL_MS) || 1000;
  let tick = 0;
  for (;;) {
    await new Promise((r) => setTimeout(r, ms));
    // re-resolve the session every few ticks: a restart or /new swaps the file
    if (++tick % 2 === 0) {
      const all = await list(true).catch(() => null);
      const now = all && all.find((x) => x.name === name);
      if (now && now.session && now.session !== o.session) {
        o = now; t = new Tailer(o.session); n = new Normaliser(o.runtime);
        emit({ id: null, parentId: null, ts: new Date().toISOString(), kind: "system", source: "drive", text: `session changed: ${o.session}`, fold: false });
        for (const e of parseLines(t.poll(), o.runtime)) emit(e);
        continue;
      }
    }
    const lines = t.poll();
    if (t.reset) { n = new Normaliser(o.runtime); for (const e of parseLines(lines, o.runtime)) emit(e); continue; }
    for (const e of n.push(lines)) emit(e);
  }
}

// queued -> delivered (the recipient's cursor is at or past the id) ->
// in-conversation (the hook's `[<id>]` is in a delivered inbox message in
// the session file). Read-only: nothing here touches the agent.
async function receipt(args) {
  const id = args.find((a) => !a.startsWith("--"));
  if (!id || !/^\d+$/.test(id)) die("usage: cel inbox receipt <id> [--json]");
  // Every mailbox, one line each prefixed [ws]: the first workspace holding the id wins, and within it the last line.
  // Mail that prune moved to an archive is in no mailbox: its cursor says nothing about it, so it has no state here.
  let mail;
  try { mail = await inboxRead(["export", "--all-workspaces"]); }
  catch (e) { die(`the mailboxes cannot be read - unknown, not missing: ${e.message}`, 3); }
  // The mailboxes are tens of megabytes and one line of them is wanted, so the id is looked for, not each line taken apart.
  let item = null, ws = null;
  for (let at = mail.indexOf(`"${id}"`); at >= 0; at = mail.indexOf(`"${id}"`, at + 1)) {
    const end = mail.indexOf("\n", at);
    const m = /^\[([^\]]*)\] (.*)$/.exec(mail.slice(mail.lastIndexOf("\n", at) + 1, end < 0 ? undefined : end));
    if (!m) continue;
    try { const o = JSON.parse(m[2]); if (o.id === id && (ws === null || ws === m[1])) { item = o; ws = m[1]; } } catch {}
  }
  if (!item) die(`no message ${id} in any mailbox`, 2);
  // The recipient's cursors: its own, and any kept for a reader of it (<to>.<reader>).
  let cursors;
  try { cursors = await inboxRead(["cursors", "--workspace", ws, "--json"]); }
  catch (e) { die(`the cursors of ${ws} cannot be read - unknown, not unread: ${e.message}`, 3); }
  let cursor = "";
  for (const l of cursors.split("\n")) {
    if (!l.trim()) continue;
    const c = JSON.parse(l);
    if (c.cursor === item.to || c.cursor.startsWith(`${item.to}.`)) {
      if (c.mark.length > cursor.length || (c.mark.length === cursor.length && c.mark > cursor)) cursor = c.mark;
    }
  }
  const delivered = cursor !== "" && (cursor.length > id.length || (cursor.length === id.length && cursor >= id));
  let inConv = false;
  if (delivered) {
    const o = await list().then((a) => a && a.find((x) => x.name === item.to)).catch(() => null);
    if (o && o.session && fs.existsSync(o.session)) {
      const text = fs.readFileSync(o.session, "utf8");
      let i = -1;
      while (!inConv && (i = text.indexOf(`[${id}]`, i + 1)) >= 0) {
        const s = text.lastIndexOf("\n", i) + 1;
        const e = text.indexOf("\n", i);
        const line = text.slice(s, e < 0 ? text.length : e);
        if (/"custom_message"/.test(line) && /"(cel-inbox|celestial-inbox)"/.test(line)) inConv = true;
      }
    }
  }
  const state = inConv ? "in-conversation" : delivered ? "delivered" : "queued";
  const r = { id, to: item.to, workspace: ws, from: item.from, kind: item.kind, state };
  process.stdout.write(args.includes("--json") ? JSON.stringify(r) + "\n" : `${id} -> ${item.to} (${ws}): ${state}\n`);
}

const [cmd, ...rest] = process.argv.slice(2);
if (cmd === "list") {
  const all = await list(rest.includes("--all"));
  if (!all) die("the agent inventory (cel agent list) did not answer - unknown, not empty", 3);
  if (rest.includes("--json")) process.stdout.write(JSON.stringify(all) + "\n");
  else for (const o of all) process.stdout.write(`${o.name}\t${o.status}\t${o.runtime}\t${o.workspace || "-"}\t${o.session || "-"}\n`);
} else if (cmd === "find") {
  process.stdout.write(JSON.stringify(await find(rest[0])) + "\n");
} else if (cmd === "tail") await tail(rest);
else if (cmd === "receipt") await receipt(rest);
else die(`unknown subcommand '${cmd || ""}'`);
