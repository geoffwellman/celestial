// omp / pi extension: celestial inbox delivery without touching the composer.
//
// Claude's hooks only run at turn boundaries; OMP needs this extension to
// watch mail while idle and inject unread items into the next turn, without
// ever typing into the composer's human draft.
//   - session_start: run `cel inbox watch --parent <pid>` in its own process
//     group; each line becomes ctx.ui.notify - out of band, composer untouched.
//     The watch never moves the cursor.
//   - before_agent_start: `cel inbox read` (advances this reader's cursor) and
//     inject what it returns as a context message - delivered exactly once,
//     like tools/hooks/inbox-drain.sh.
//   - session_shutdown: kill the watcher's whole group (one tail | jq | while
//     over every mailbox, and at most one per pid and reader), so no tail
//     outlives the session; --parent is the backstop.
// Recipient and workspace come from the launch context: `cel` derives the
// reader from cwd/CEL_ROLE, and CEL_WORKSPACE names the mailbox when set.
// Fails open everywhere: an inbox problem must never take the agent down.
//
// IN A SANDBOX (CEL_IN_SANDBOX=1, docs/sandboxes.md "Mail") this same file
// is written by cel-agent (`cel hooks write pi`) and its `cel` is cel-agent,
// a binary run as it is, whose inbox knows its reader: no workspace flags,
// no `cel here` commands (host commands), and the wake says how it is
// (`cel agent wake`) for the host's steward to see.
// @ts-nocheck
import { execFile, execFileSync, spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
// static import; inside a sandbox cel-agent writes a stub sibling
import { startReviewerRetirement } from "./reviewer-retirement.mjs";

function celRoot(): string {
  if (process.env.CEL_ROOT) return process.env.CEL_ROOT;
  return path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
}
function celBin(): string { return path.join(celRoot(), "bin", "cel"); }
const SANDBOX = process.env.CEL_IN_SANDBOX === "1";
// The command that runs `cel <args>`: the host's cel is a bash script,
// cel-agent in a sandbox a binary.
function celCmd(args: string[]): [string, string[]] {
  return SANDBOX ? [celBin(), args] : ["bash", [celBin(), ...args]];
}
// The in-sandbox wake's state, for the relay to bring up; nothing on the host.
function wakeNote(state: string): void {
  if (!SANDBOX) return;
  try {
    execFileSync(celBin(), ["agent", "wake", String(process.pid), state], { timeout: 3000, stdio: "ignore" });
  } catch { /* the wake works on without its report */ }
}
// THE TURN'S STATE, WRITTEN AGAIN UNTIL IT IS WRITTEN (b303). A note that times out,
// is refused or cannot start is kept and tried again, after 2 seconds and then a
// doubling wait up to a minute; a newer state replaces the one kept. The writes are
// asynchronous, so the runtime never waits for one, and the retry timer is unref'd:
// a runtime that exits takes its owed note with it.
let owedNote = null;
let noteTimer = null;
let noteBusy = false;
let noteTries = 0;
function flushNote(): void {
  if (noteBusy || noteTimer || !owedNote) return;
  noteBusy = true;
  const mine = owedNote;
  const finish = (ok: boolean) => {
    noteBusy = false;
    if (ok && owedNote === mine) owedNote = null;
    if (owedNote && ok) { noteTries = 0; flushNote(); }
    else if (owedNote) scheduleNote();
    else noteTries = 0;
  };
  try {
    execFile(celBin(), mine, { timeout: 10000 }, (err) => finish(!err));
  } catch { finish(false); }
}
function scheduleNote(): void {
  if (noteTimer || !owedNote) return;
  const wait = Math.min(2000 * 2 ** noteTries, 60000);
  noteTries++;
  noteTimer = setTimeout(() => { noteTimer = null; flushNote(); }, wait);
  try { noteTimer.unref(); } catch {}
}
function writeNote(args: string[]): void {
  owedNote = args;
  noteTries = 0;
  if (noteTimer) { clearTimeout(noteTimer); noteTimer = null; }
  flushNote();
}
// Rex hosts the runtime directly rather than through Herdr's integration.
// Report only state observed by the runtime, never guessed from screen text.
// In a sandbox it is reported too: the relay brings it up, and the sandbox
// lifecycle stops only a runtime idle at its prompt (docs/sandboxes.md).
function rexNote(state, ctx, error = ""): void {
  if (process.env.CEL_SESSION_BACKEND !== "rex" && !SANDBOX) return;
  if (!SANDBOX) {
    if (state !== "error") errorHold = null;
    const native = ctx?.sessionManager?.getSessionFile?.() || "";
    const args = ["agent", "note", String(process.pid), state, native];
    if (error) args.push(error);
    writeNote(args);
    return;
  }
  try {
    const native = ctx?.sessionManager?.getSessionFile?.() || "";
    const args = ["agent", "note", String(process.pid), state, native];
    if (error) args.push(error);
    execFileSync(celBin(), args, { timeout: 3000, stdio: "ignore" });
  } catch { /* status observation must not break the runtime or inbox */ }
}
// The table's numbers the hook needs itself, read when they are needed. A table that cannot be
// read gives the values the table holds (the settling time, and the first pause).
function tablePolicy(): Record<string, any> {
  try {
    return JSON.parse(readFileSync(path.join(path.dirname(fileURLToPath(import.meta.url)), "turn-errors.json"), "utf8"));
  } catch { return {}; }
}
function firstPauseSeconds(): number { return (Number(tablePolicy().pause_minutes?.[0]) || 10) * 60; }
// A failed turn is provisional until omp settles it. Its error is written at once, but it is
// counted, told to core and planned from only when settled: a retry omp announces (auto_retry_start)
// or a start keeps it open, and the final failure (auto_retry_end, success false) or the settling
// time with no start settles it. `attempt` moves on every start, so a late answer for an older turn is dropped.
let provisional = null;   // {reason, model, back, native, prior, at}
let settleTimer = null;
let retryPending = false; // omp has announced its own retry of this turn
let finalFailure = false; // omp has reported its last try failed
let attempt = 0;
let errorCtx = null;
// The error a turn ended on: its reason and the refusal's time, from the one table. When the table
// cannot run, the error is still written, as unknown, and planned from the first pause.
function errorNote(ctx, message: string): void {
  if (process.env.CEL_SESSION_BACKEND !== "rex") return;
  const native = ctx?.sessionManager?.getSessionFile?.() || "";
  const mine = attempt;
  const prior = receiptErrorCount();
  const at = Math.floor(Date.now() / 1000);
  errorCtx = ctx;
  // Held from now, not from the settling: mail in between would send the agent straight back in, and its start
  // would take the error back uncounted. Only the owner's mail goes through.
  errorHold = { until: 0, kind: "passes", reason: "unknown", model: "" };
  turnPython(["reason-text", message], (out) => {
    if (mine !== attempt) return;
    let shown = { reason: "unknown", until: null, model: null };
    try { if (out) shown = { ...shown, ...JSON.parse(out) }; } catch {}
    const reason = shown.reason || "unknown";
    const back = typeof shown.until === "number" ? shown.until : null;
    const model = shown.model || "";
    provisional = { reason, model, back, native, prior, at };
    if (errorHold) { errorHold.reason = reason; errorHold.model = model; }
    writeNote(["agent", "note", String(process.pid), "error", native, reason, back === null ? "" : String(back), model, String(prior)]);
    if (finalFailure) settleFailure(); else armSettle();
  });
}
function armSettle(): void {
  clearTimeout(settleTimer); settleTimer = null;
  if (retryPending || !provisional) return;
  settleTimer = setTimeout(() => { settleTimer = null; settleFailure(); }, (Number(tablePolicy().settle_seconds) || 120) * 1000);
  try { settleTimer.unref(); } catch {}
}
// A start, or a turn that ends well, takes a provisional error back: it was never counted.
function dropProvisional(): void {
  clearTimeout(settleTimer); settleTimer = null;
  provisional = null; retryPending = false; finalFailure = false;
}
// A settled failed turn: counted once, planned from when it ended, and told to core when it does not pass.
function settleFailure(): void {
  const p = provisional;
  if (!p) return;
  dropProvisional();
  const count = p.prior + 1;
  const name = process.env.CEL_INBOX_ME || "agent";
  const backAbs = p.back === null ? "" : String(p.at + p.back);
  writeNote(["agent", "note", String(process.pid), "error", p.native, p.reason, p.back === null ? "" : String(p.back), p.model, String(count)]);
  turnPython(["plan", String(p.at), String(count), name, backAbs, p.reason], (out) => {
    let plan = null;
    try { plan = JSON.parse(out || ""); } catch {}
    if (!plan || !Number.isFinite(Number(plan.next))) {
      errorHold = { until: p.at + firstPauseSeconds(), kind: "passes", reason: p.reason, model: p.model };
      armErrorTimer(errorHold.until);
      return;
    }
    const since = Number(receiptState().error_since) || p.at;
    const kind = plan.kind === "stops" ? "stops" : p.at - since >= (Number(tablePolicy().stuck_minutes) || 60) * 60 ? "stuck" : "";
    if (kind && toldSince !== since) { toldSince = since; tellCore(kind, p, name, since); }
    errorHold = { until: Number(plan.next), kind: plan.kind, reason: p.reason, model: p.model };
    armErrorTimer(errorHold.until);
  });
}
// Core hears of one run of errors once: `toldSince` is the start of the run it was told of.
let toldSince = 0;
function tellCore(kind: string, p, name: string, since: number): void {
  turnPython(["tell-core", celRoot(), kind, name, process.env.CEL_INBOX_WS || "", p.reason, p.model, String(since)], () => {}, 15000);
}
// The one table (tools/hooks/turn_errors.py) beside this hook in both places it runs. Asynchronous:
// the runtime does not wait for python. cb gets the stdout, or null when python fails or is slow.
function turnPython(args: string[], cb: (out: string | null) => void, timeout = 3000): void {
  const script = path.join(path.dirname(fileURLToPath(import.meta.url)), "turn_errors.py");
  try {
    execFile("python3", [script, ...args], { timeout }, (err, out) => cb(err ? null : String(out)));
  } catch { cb(null); }
}
let errorHold = null;   // {until, kind, reason, model}: when a turn that ended on an error may be tried again
let errorTimer = null;
function armErrorTimer(untilSeconds: number): void {
  clearTimeout(errorTimer);
  errorTimer = setTimeout(() => { errorTimer = null; errorDue(errorCtx); }, Math.max(0, untilSeconds * 1000 - Date.now()));
  try { errorTimer.unref(); } catch {}
  errorArmedHook?.(errorCtx);
}
function armErrorHold(ctx, reason: string, count: number, last: number, backAbs: number | null, model: string): void {
  errorCtx = ctx;
  const name = process.env.CEL_INBOX_ME || "agent";
  turnPython(["plan", String(last), String(count), name, backAbs ? String(backAbs) : "", reason], (out) => {
    let plan = null;
    try { plan = JSON.parse(out || ""); } catch {}
    if (!plan || !Number.isFinite(Number(plan.next))) {
      errorHold = { until: last + firstPauseSeconds(), kind: "passes", reason, model };
    } else {
      errorHold = { until: Number(plan.next), kind: plan.kind, reason, model };
    }
    armErrorTimer(errorHold.until);
  });
}
// The try is due: the session wakes itself (a passing error is tried on its own; a stopping
// one only with mail). Set by the session, which owns the wake.
let errorDueHook = null;
// A new hold is armed: mail that already waits is looked at once more, since it may be the owner's.
let errorArmedHook = null;
function errorDue(ctx): void { errorDueHook?.(ctx); }
// The receipt (or, in a sandbox, the session's own state file): read fresh, never cached.
function receiptState(): Record<string, unknown> {
  try {
    return JSON.parse(readFileSync(process.env.CEL_REX_RECORD || "", "utf8"));
  } catch { return {}; }
}
// The count of settled error turns in a row (0 until one is settled). The receipt keeps it through the turn that
// follows, whose status is `working`; a turn that ends well removes it.
function receiptErrorCount(): number { return Number(receiptState().error_count) || 0; }
// A session that starts again inside an error keeps it: its try comes from the same table.
function armErrorFromReceipt(ctx): void {
  const r = receiptState();
  if (r.agent_status !== "error") return;
  armErrorHold(ctx, String(r.agent_error || "unknown"), receiptErrorCount(), Number(r.ts) || Math.floor(Date.now() / 1000),
    typeof r.error_until === "number" ? r.error_until : null, String(r.error_model || ""));
}
// Mail from the owner is his own word: it is never held back by a pause (mail from root is). Asked
// of cel in the background, one ask at a time; a request that comes meanwhile is asked after it.
// null: cel could not say. That is not "none of his", and is asked again.
let ownerAsking = false;
let ownerQueued = null;
function askOwnerMail(ctx, then: (owner: boolean | null) => void): void {
  if (ownerAsking) { ownerQueued = { ctx, then }; return; }
  ownerAsking = true;
  const done = (owner: boolean | null) => {
    ownerAsking = false;
    then(owner);
    if (ownerQueued) { const next = ownerQueued; ownerQueued = null; askOwnerMail(next.ctx, next.then); }
  };
  try {
    execFile(...celCmd(["inbox", "count", "--json", ...wsArgs()]), {
      cwd: (ctx && ctx.cwd) || process.cwd(), encoding: "utf8", timeout: 5000, stdio: ["ignore", "pipe", "ignore"],
    }, (err, out) => {
      let owner: boolean | null = null;
      try {
        const answer = JSON.parse(String(out));
        if (!err && Array.isArray(answer.items)) owner = answer.items.some((row) => row && row.from === "owner");
      } catch {}
      done(owner);
    });
  } catch { done(null); }
}
// What a turn that ended on an error is told when it is woken again.
function errorWakeText(reason: string, mail: string): string {
  return "Your last turn ended in an error (" + reason + ") and may have been cut in the middle. " +
    "Before you go on, look at what you had done, so that a half-finished step is not done twice. " +
    (mail ? "New messages in your celestial inbox:\n" + mail + "\nAct on them, or say why not." : "Then continue the work you were doing.");
}
// The error a turn ended on, or "": the last assistant message's stop reason
// is pi's "error", and its message says what failed. A sandbox reports it as
// its turn's state, so the host can tell a lost link from a turn that finished.
function turnError(e): string {
  const msgs = Array.isArray(e?.messages) ? e.messages : [];
  const last = msgs.findLast((m) => m && m.role === "assistant");
  if (!last || last.stopReason !== "error") return "";
  return String(last.errorMessage || "the turn ended on an error");
}
// CEL_INBOX_WS/CEL_INBOX_ME are exported by `cel agent start` for core and orchestrators;
// CEL_WORKSPACE is a directory, so it is never passed as a mailbox name.
//
// An EXPLICIT identity (CEL_INBOX_ME, which `cel agent start` sets only for core and
// orchestrators) is reached in every registered workspace, so mail sent from
// another workspace is never stranded. Still filtered to that one recipient, so
// nobody else's mail - root's included - is read or has its cursor moved.
// --workspace rides along so a launch workspace the registry lacks stays in
// the sweep. CEL_INBOX_ALL_WS=0 restores single-workspace scope. Workers get
// no CEL_INBOX_ME and keep cwd-derived single-workspace scoping.
function wsArgs(): string[] {
  const a = [];
  if (SANDBOX) return a;
  const me = process.env.CEL_INBOX_ME;
  if (me && process.env.CEL_INBOX_ALL_WS !== "0") a.push("--all-workspaces");
  if (process.env.CEL_INBOX_WS) a.push("--workspace", process.env.CEL_INBOX_WS);
  if (me) a.push("--for", me);
  return a;
}
const envMs = (k, d) => { const n = Number(process.env[k]); return Number.isFinite(n) && n > 0 ? n : d; };

// Only a test observer lives outside the factory; OMP reuses this module's
// prepared factory for in-process task sessions, each with a different API.
const watcherPidByApi = new WeakMap();
export function __watcherPid(api): number | undefined { return watcherPidByApi.get(api)?.(); }

export default function celestialInbox(pi): void {
  if (process.env.CEL_INBOX_HOOK === "0") return;
  let watcher = null;
  // Wake an idle orchestrator (nobody at the keyboard) for new mail.
  // Coalesced: one timer per burst, and no second wake until agent_end.
  const api = pi;
  let wakeTimer = null;
  let waking = false;
  // Mail drained for a wake whose sendMessage failed: the cursor already moved,
  // so it is held here and handed to the next wake or before_agent_start.
  let pending = "";
  // Mail is OWED when a watcher line or a backlog count said something arrived
  // that no wake or turn has delivered yet. While owed, a wake withheld for an
  // active turn or a non-empty composer is retried on a slow timer - never typed
  // into the draft, never a busy loop - instead of waiting for a human to type.
  let owed = false;
  let retryTimer = null;
  let wakeSince = 0;
  let stopped = false;
  // A reviewer retirement in progress (prepareExit until a failed exit is
  // restored) and the process exiting: states a gone watcher stays gone in.
  let retiring = false;
  let exiting = false;
  // session_shutdown happened and nothing since proves the session went on.
  // A turn that was already ending reports agent_end AFTER shutdown, so
  // agent_end is no proof; a new session_start, or a new turn starting, is.
  let shutDown = false;
  let lastCtx = null;
  let reviewerRetirement = null;
  let nativeTurnActive = false;
  let idleCheck = null;
  let exitHandlerInstalled = false;

  function startRetirement(ctx): void {
    try { reviewerRetirement?.dispose(); } catch {}
    reviewerRetirement = startReviewerRetirement({
      getContext: () => lastCtx,
      getInboxDebt: () => ({ owed, pending: pending.length > 0, waking }),
      getNativeTurnActive: () => nativeTurnActive,
      // Retirement cannot turn a failed/malformed count into an empty mailbox.
      countUnread: () => {
        const value = execFileSync(...celCmd(["inbox", "count", ...wsArgs()]), {
          cwd: lastCtx.cwd, encoding: "utf8", timeout: 5000,
          stdio: ["ignore", "pipe", "ignore"],
        }).trim();
        if (!/^(0|[1-9][0-9]*)$/.test(value)) throw new Error("inbox_count_unknown");
        const count = Number(value);
        if (!Number.isSafeInteger(count)) throw new Error("inbox_count_unknown");
        return count;
      },
      prepareExit: () => { retiring = true; stopped = true; stopWatcher(); },
      restoreAfterFailedExit: () => {
        retiring = false;
        stopped = false;
        startWatcher(lastCtx);
        owed = true;
        scheduleWake(lastCtx);
      },
    });
  }
  function takeMail(ctx): string {
    const fresh = drain(ctx); // null = the drain itself failed, not "no mail"
    const all = [pending, fresh].filter(Boolean).join("\n");
    pending = "";
    if (fresh === null) { owed = true; if (!all) scheduleRetry(ctx); } else owed = false;
    return all;
  }

  function scheduleWake(ctx): void {
    if (stopped || wakeTimer || !api) return;
    if (waking && Date.now() - wakeSince < envMs("CEL_INBOX_WAKE_STUCK_MS", 120000)) { scheduleRetry(ctx); return; }
    // A wake whose turn never reported agent_end (rejected, dropped, aborted)
    // must not hold the gate shut forever: past the stuck window it reopens.
    waking = false;
    wakeTimer = setTimeout(() => { wakeTimer = null; tryWake(ctx); }, envMs("CEL_INBOX_WAKE_MS", 3000));
    try { wakeTimer.unref(); } catch {}
  }

  function scheduleRetry(ctx): void {
    if (stopped || retryTimer || !owed) return;
    retryTimer = setTimeout(() => { retryTimer = null; if (owed) scheduleWake(ctx); }, envMs("CEL_INBOX_RETRY_MS", 15000));
    try { retryTimer.unref(); } catch {}
  }

  function tryWake(ctx): void {
    if (stopped || waking || !api) return;
    try {
      if (!ctx || typeof ctx.isIdle !== "function" || !ctx.isIdle()) { scheduleRetry(ctx); return; }
      const draft = ctx.ui && typeof ctx.ui.getEditorText === "function" ? ctx.ui.getEditorText() : null;
      if (typeof draft !== "string") return; // no way to see the composer: notify-only
      if (draft.trim() !== "") { scheduleRetry(ctx); return; }
      // A turn that ended on an error waits for its try (the one table). Only mail from the owner does not wait.
      const held = errorHold;
      const due = held !== null && held.due === true;
      if (held !== null && !due && !held.owner) {
        askOwnerMail(ctx, (owner) => {
          if (errorHold !== held) return;
          if (owner === null) { owed = true; scheduleRetry(ctx); return; }
          if (owner) { held.owner = true; scheduleWake(ctx); }
        });
        return;
      }
      const mail = takeMail(ctx); // advances the cursor: before_agent_start won't see it again
      if (held !== null) held.owner = false; // one owner ask answers one wake
      if (!mail && !(due && held.kind === "passes")) return;
      const reason = held !== null ? held.reason : "";
      if (due) errorHold = null;
      waking = true; wakeSince = Date.now();
      const fail = () => {
        pending = [mail, pending].filter(Boolean).join("\n"); owed = true; waking = false;
        if (held !== null) { held.due = true; errorHold = held; } // this wake was allowed: its retry is too
        scheduleRetry(ctx);
      };
      let r;
      try {
        r = api.sendMessage({
          customType: "cel-inbox", display: true,
          content: held !== null ? errorWakeText(reason, mail) : "New messages in your celestial inbox (delivered once, woke you while idle):\n" + mail +
            "\nAct on them, or say why not.",
        }, { triggerTurn: true });
      } catch { fail(); return; }
      if (r && typeof r.then === "function") r.then(undefined, fail);
    } catch { /* fail open: notify already happened */ }
  }

  // WATCHER RECOVERY. A watcher can die (killed, OOM, a `cel` upgrade under it),
  // and without one the session sits on unread mail. The hook owns the
  // lifecycle, so it restarts it - one at a time, backoff doubling to 60s and
  // reset once a watcher has lived a minute, never after shutdown - and then
  // counts what arrived while nobody was tailing, through the same coalesced wake.
  //
  // The exit event is not the only way a watcher goes: a spawn the kernel
  // refuses (EAGAIN in a fork storm, EMFILE, ENOENT) emits 'error' and NEVER
  // 'exit' - in node and in bun - so the old variable held a pid-less child
  // forever and nothing restarted it. So liveness is the child PROCESS, and it
  // is re-checked where the session is known to be alive: every agent_end, and
  // a slow idle check for a session that sits without turns.
  let restartTimer = null;
  let restartDelay = 0;
  let watcherStarted = 0;
  // A pid is not an identity: once the watcher is reaped, the kernel can hand
  // its pid to any other child of this process - a bash tool, say - with the
  // same parent. The kernel's identity is the pair (pid, starttime: field 22
  // of /proc/<pid>/stat), recorded at spawn and compared on every look.
  const PROCFS = (() => { try { readFileSync("/proc/self/stat"); return true; } catch { return false; } })();
  function procStat(pid) { // -> { state, ppid, start } or throws
    const s = readFileSync(`/proc/${pid}/stat`, "utf8");
    const f = s.slice(s.lastIndexOf(")") + 2).split(" ");
    return { state: f[0], ppid: f[1], start: f[19] };
  }
  // Still the process this hook spawned (alive or an unreaped zombie), so its
  // pid - and the process group it leads - cannot belong to anyone else.
  function ownsPid(w): boolean {
    if (!w || !w.pid) return false;
    if (!PROCFS) return w.exitCode == null && w.signalCode == null; // unreaped: the pid is still held
    try {
      const st = procStat(w.pid);
      return w.celStart != null && st.start === w.celStart && st.ppid === String(process.pid);
    } catch { return false; }
  }
  function watcherAlive(w): boolean {
    if (!w || !w.pid || w.exitCode != null || w.signalCode != null) return false;
    if (!PROCFS) {
      try { process.kill(w.pid, 0); return true; } catch (e) { return !!e && e.code === "EPERM"; }
    }
    if (!ownsPid(w)) return false;
    try { const { state } = procStat(w.pid); return state !== "Z" && state !== "X"; } catch { return false; }
  }
  function scheduleRestart(ctx): void {
    if (stopped || restartTimer) return;
    const base = envMs("CEL_INBOX_RESTART_MS", 2000);
    if (Date.now() - watcherStarted > 60000) restartDelay = 0;
    restartDelay = restartDelay ? Math.min(restartDelay * 2, 60000) : base;
    restartTimer = setTimeout(() => {
      restartTimer = null;
      if (stopped || watcherAlive(watcher)) return;
      startWatcher(ctx);
      wakeForBacklog(ctx);
    }, restartDelay);
    try { restartTimer.unref(); } catch {}
  }
  // Respawn now when no live watcher exists. A pending backoff restart is
  // superseded: a turn ending is not a crash loop.
  function ensureWatcher(ctx): void {
    if (stopped || retiring || exiting || !ctx || watcherAlive(watcher)) return;
    if (restartTimer) { clearTimeout(restartTimer); restartTimer = null; }
    startWatcher(ctx);
    wakeForBacklog(ctx);
  }

  // The wake's state as it is now (in a sandbox only).
  function heartbeat(): void { wakeNote(stopped ? "off" : watcherAlive(watcher) ? "watching" : "deaf"); }

  function stopWatcher(): void {
    if (idleCheck) { clearInterval(idleCheck); idleCheck = null; }
    if (wakeTimer) { clearTimeout(wakeTimer); wakeTimer = null; }
    if (retryTimer) { clearTimeout(retryTimer); retryTimer = null; }
    if (restartTimer) { clearTimeout(restartTimer); restartTimer = null; }
    const w = watcher; watcher = null;
    if (!ownsPid(w)) return; // a reused pid's group is someone else's
    try { process.kill(-w.pid, "SIGTERM"); } catch { try { w.kill("SIGTERM"); } catch {} }
  }

  function startWatcher(ctx): void {
    if (stopped) return;
    // Native main-session lifetime, not a task's managed timer scope. Arm
    // only after a main event; ignored child factories own no timers/listeners.
    if (!idleCheck) {
      idleCheck = setInterval(() => { if (!restartTimer) ensureWatcher(lastCtx); heartbeat(); }, envMs("CEL_INBOX_WATCH_CHECK_MS", 60000));
      try { idleCheck.unref(); } catch {}
    }
    if (!exitHandlerInstalled) {
      exitHandlerInstalled = true;
      process.once("exit", () => { exiting = true; reviewerRetirement?.dispose(); reviewerRetirement = null; stopped = true; stopWatcher(); });
    }
    const w0 = watcher; watcher = null;
    if (ownsPid(w0)) { try { process.kill(-w0.pid, "SIGTERM"); } catch {} }
    try {
      const w = spawn(...celCmd(["inbox", "watch", ...wsArgs(), "--parent", String(process.pid)]), {
        cwd: (ctx && ctx.cwd) || process.cwd(),
        detached: true, // own process group, so shutdown can kill the pipeline
        stdio: ["ignore", "pipe", "ignore"],
        env: { ...process.env, CEL_INBOX_NOTIFY: process.env.CEL_INBOX_NOTIFY ?? "0" },
      });
      // Read before this tick ends: nothing reaps it until the event loop runs,
      // so the pid is still this child's.
      if (w.pid && PROCFS) { try { w.celStart = procStat(w.pid).start; } catch {} }
      w.unref();
      // A refused spawn reports here and never through 'exit'.
      w.on("error", () => { if (watcher === w && !watcherAlive(w)) { watcher = null; scheduleRestart(ctx); } });
      w.on("exit", () => { if (watcher === w) { watcher = null; scheduleRestart(ctx); } });
      let buf = "";
      w.stdout.setEncoding("utf8");
      w.stdout.on("data", (chunk) => {
        buf += chunk;
        let i;
        while ((i = buf.indexOf("\n")) >= 0) {
          const line = buf.slice(0, i).trim(); buf = buf.slice(i + 1);
          if (!line) continue;
          try { ctx && ctx.ui && ctx.ui.notify(line, /INBOX (escalation|decision|blocked) /.test(line) ? "warning" : "info"); } catch {}
          owed = true;
          scheduleWake(ctx);
        }
      });
      watcher = w; watcherStarted = Date.now();
    } catch { watcher = null; scheduleRestart(ctx); }
  }

  // The watcher tails from the end, so mail already waiting when the session
  // starts never produces a line. Count it (the count does not move the cursor),
  // say so out of band, and arm the SAME coalesced wake new mail uses: its
  // idle/empty-composer rules decide, nothing else delivers. -1 is a count that
  // FAILED (a corrupt mailbox exits 1 with only a floor on stdout): unknown is
  // not empty, so the wake still reads, and the read says what is wrong.
  function unreadCount(ctx): number {
    try {
      const n = execFileSync(...celCmd(["inbox", "count", ...wsArgs()]), {
        cwd: (ctx && ctx.cwd) || process.cwd(),
        encoding: "utf8", timeout: 15000, stdio: ["ignore", "pipe", "ignore"],
      }).trim();
      return Number(n) || 0;
    } catch { return -1; }
  }

  function wakeForBacklog(ctx): void {
    const n = unreadCount(ctx);
    if (n === 0) return;
    const note = n > 0 ? `INBOX ${n} unread message(s) waiting` : "INBOX could not be counted - reading it";
    try { ctx && ctx.ui && ctx.ui.notify(note, "info"); } catch {}
    owed = true;
    scheduleWake(ctx);
  }

  // A MAILBOX THAT DOES NOT PARSE is reported by the read as {state: corrupt},
  // said once per file in this session: its mail is unknown, and repeating
  // that every turn tells nobody anything new.
  const corruptSaid = new Set<string>();
  function corruptNotice(ws: string, file: string): string {
    if (corruptSaid.has(file)) return "";
    corruptSaid.add(file);
    return `${ws}celestial inbox: mailbox ${file} is corrupt (a line does not parse) - its mail is unknown, not empty, and nothing was marked read. Tell the owner.`;
  }

  // Every delivered item carries `[<id>]` so `cel inbox receipt` can
  // prove the message reached the conversation by matching the session file
  // exactly, not fuzzily. Read as --json and rendered here; a line that is not
  // an item (a sweep prefix aside) is passed through as text.
  function renderItem(line: string): string {
    const m = /^(\[[^\]]+\] )?(\{.*\})$/.exec(line);
    if (!m) return line;
    let o; try { o = JSON.parse(m[2]); } catch { return line; }
    if (!o || !o.id) return o && o.state === "corrupt" ? corruptNotice(m[1] || "", String(o.file || "")) : ""; // an empty-mailbox report, not mail
    const ws = m[1] || "";
    if (o.kind === "update") return `[${o.id}] ${ws}\u21bb ${o.from} (${o.said || `\u00d7${o.count || 2}`}): ${o.message}`;
    return `[${o.id}] ${ws}[${String(o.ts || "").slice(11, 16)} ${o.kind} from ${o.from}] ${o.message}`;
  }
  function drain(ctx): string {
    let out;
    try {
      out = execFileSync(...celCmd(["inbox", "read", "--json", ...wsArgs()]), {
        cwd: (ctx && ctx.cwd) || process.cwd(),
        encoding: "utf8", timeout: 15000, stdio: ["ignore", "pipe", "ignore"],
      });
    } catch (e) {
      // A corrupt mailbox fails the read with its report on stdout: that is
      // an answer to deliver, not a failed drain to retry forever.
      out = String((e && e.stdout) || "");
      if (!/"state":"corrupt"/.test(out)) return null;
    }
    return out.split("\n").map((l) => l.trim()).filter(Boolean).map(renderItem).filter(Boolean).join("\n");
  }

  // THE IN-AGENT COMMANDS (lib/here.sh). Each /cel-<verb> runs `cel here <verb>`
  // - itself a thin wrapper over one `cel` command - and posts what it printed
  // into the conversation without starting a turn, so the agent sees what its
  // owner ran. Registered for the agents that own a product or the box (core,
  // orchestrators, solo agents); reviewers get none. The
  // `cel-` prefix: omp has built-in /review and /restart.
  const HERE_VERBS = {
    mode: "Show this product's mode, or set it to solo: /cel-mode [product] [solo]",
    status: "cel fleet for this product's workspace (core: the whole box)",
    inbox: "Read unread celestial mail now",
    decide: "Open owner questions (core: all; others: your own)",
    review: "Start a reviewer pane: /cel-review [repo#]<pr>",
    land: "Merge a PR through this mode's checked path: /cel-land [repo#]<pr>",
    restart: "Restart this agent on its own session once this turn ends",
  };
  const HERE_CORE_VERBS = { focus: "Bring a product's agent forward: /cel-focus <product>" };
  // A BOUNDED CAPTURE. A land can run a noisy gate for most of an hour and all
  // of it would otherwise sit in this agent's memory: the first quarter of the
  // cap (how it started) and the last three quarters (how it ended) are kept,
  // and the middle is counted and said to be gone.
  function boundedOutput(max: number) {
    const headMax = Math.floor(max / 4), tailMax = max - headMax;
    let head = "", tail = "", dropped = 0;
    return {
      add(c: string): void {
        if (head.length < headMax) { const take = c.slice(0, headMax - head.length); head += take; c = c.slice(take.length); }
        if (!c) return;
        tail += c;
        if (tail.length > tailMax) { dropped += tail.length - tailMax; tail = tail.slice(tail.length - tailMax); }
      },
      text(): string { return dropped ? `${head}\n... (${dropped} characters of output dropped) ...\n${tail}` : head + tail; },
    };
  }
  function runHere(verb: string, args: string, ctx): Promise<string> {
    const { promise, resolve } = Promise.withResolvers<string>();
    const out = boundedOutput(envMs("CEL_HERE_OUTPUT_MAX", 64 * 1024));
    let child;
    try {
      child = spawn(...celCmd(["here", verb, ...args.split(/\s+/).filter(Boolean)]), {
        cwd: (ctx && ctx.cwd) || process.cwd(), stdio: ["ignore", "pipe", "pipe"], env: process.env,
      });
    } catch (e) { resolve(`cel here ${verb}: could not start (${e})`); return promise; }
    // land may run the local gate; everything else answers in seconds.
    const limit = verb === "land" ? envMs("CEL_HERE_LAND_MS", 45 * 60000) : envMs("CEL_HERE_MS", 120000);
    const timer = setTimeout(() => { try { child.kill("SIGTERM"); } catch {} out.add(`\n(cel here ${verb} timed out)`); }, limit);
    child.stdout.setEncoding("utf8"); child.stderr.setEncoding("utf8");
    child.stdout.on("data", (c) => { out.add(c); });
    child.stderr.on("data", (c) => { out.add(c); });
    child.on("error", (e) => { out.add(`\n${e}`); });
    child.on("close", (code) => {
      clearTimeout(timer);
      // Colour codes are for a terminal; the conversation gets plain text.
      const text = out.text().replace(/\x1b\[[0-9;]*m/g, "").trim() || "(no output)";
      resolve(code === 0 ? text : `${text}\n(exit ${code})`);
    });
    return promise;
  }
  function registerHereCommands(pi): void {
    const role = process.env.CEL_ROLE || "";
    if (SANDBOX) return; // `cel here` is the host's
    if (!["core", "orchestrator", "solo"].includes(role)) return;
    if (typeof pi.registerCommand !== "function") return;
    const verbs = role === "core" ? { ...HERE_VERBS, ...HERE_CORE_VERBS } : HERE_VERBS;
    for (const [verb, description] of Object.entries(verbs)) {
      try {
        pi.registerCommand(`cel-${verb}`, {
          description,
          handler: async (args, ctx) => {
            try { ctx && ctx.ui && ctx.ui.notify(`cel here ${verb} ${args || ""}`.trim() + " ...", "info"); } catch {}
            const text = await runHere(verb, args || "", ctx);
            try {
              await pi.sendMessage({
                customType: "cel-command", display: true,
                content: `/cel-${verb}${args ? " " + args : ""} (run by the owner):\n${text}`,
              }, { triggerTurn: false });
            } catch { try { ctx && ctx.ui && ctx.ui.notify(text.slice(0, 500), "info"); } catch {} }
          },
        });
      } catch { /* fail open: a command that cannot register must not take the inbox down */ }
    }
  }

  // Owed, though no mail may wait: a composer with a draft in it, or a busy session, puts the try off and does not lose it.
  errorDueHook = (c) => { if (!errorHold || stopped) return; errorHold.due = true; owed = true; scheduleWake(c); };
  errorArmedHook = (c) => { if (owed && !stopped) scheduleWake(c); };
  watcherPidByApi.set(pi, () => watcher?.pid);
  registerHereCommands(pi);
  // OMP's prepared factory is rebound for task sessions in this same process.
  // Only the terminal's main session owns its mailbox, native status and debt.
  // Pi contexts without agent metadata retain their existing behavior.
  const onMain = (event, handler) => pi.on(event, (e, ctx) => {
    if (ctx?.agent?.kind === "sub") return;
    return handler(e, ctx);
  });
  // agent_end of a running session: a gone watcher comes back. Not after
  // session_shutdown - the turn that was ending when it came is not proof.
  // So does a retirement session_start could not arm: it needs the native
  // session in the launch receipt, which only the `cel agent note` there
  // records, and that note can miss its 3s (a loaded box) - the reviewer
  // then never publishes its capability and is never retired. This turn's
  // note has just recorded it.
  onMain("agent_end", (e, ctx) => {
    lastCtx = ctx; nativeTurnActive = false;
    const failed = turnError(e);
    if (SANDBOX) { if (failed) rexNote("error", ctx, failed); else rexNote("idle", ctx); }
    else if (failed) errorNote(ctx, failed); else { dropProvisional(); errorHold = null; rexNote("idle", ctx); }
    waking = false;
    if (!shutDown) ensureWatcher(ctx);
    if (!shutDown && !reviewerRetirement) startRetirement(ctx);
    if (owed && lastCtx) scheduleWake(lastCtx);
    heartbeat();
  });
  // A turn STARTING after session_shutdown proves the session resumed.
  const resumed = (ctx) => {
    if (!shutDown || retiring || exiting) return;
    shutDown = false; stopped = false; ensureWatcher(ctx);
  };
  onMain("session_start", (_e, ctx) => { if (!SANDBOX && receiptState().agent_status === "error") armErrorFromReceipt(ctx); else rexNote("idle", ctx); shutDown = false; stopped = false; nativeTurnActive = false; lastCtx = ctx; startWatcher(ctx); heartbeat(); wakeForBacklog(ctx); startRetirement(ctx); });
  onMain("session_tree", (_e, ctx) => { lastCtx = ctx; });
  // A retry is started by pi itself (agent.continue), which fires agent_start but not before_agent_start: it is working too.
  onMain("agent_start", (_e, ctx) => { lastCtx = ctx; nativeTurnActive = true; attempt++; dropProvisional(); resumed(ctx); rexNote("working", ctx); });
  // omp's own tries: a retry it announces keeps a failed turn open; its last failure settles it.
  onMain("auto_retry_start", () => { retryPending = true; clearTimeout(settleTimer); settleTimer = null; });
  onMain("auto_retry_end", (e) => {
    retryPending = false;
    if (e && e.success === false) { finalFailure = true; if (provisional) settleFailure(); }
  });
  onMain("before_agent_start", (_e, ctx) => {
    nativeTurnActive = true;
    lastCtx = ctx;
    resumed(ctx);
    rexNote("working", ctx);
    const mail = takeMail(ctx);
    if (!mail) return;
    return {
      message: {
        customType: "celestial-inbox",
        display: true,
        content: "Messages waiting in your celestial inbox (delivered once):\n" + mail +
          "\nAct on them as part of this turn, or say why not.",
      },
    };
  });
  onMain("session_shutdown", () => { reviewerRetirement?.dispose(); reviewerRetirement = null; shutDown = true; stopped = true; stopWatcher(); heartbeat(); clearTimeout(errorTimer); errorTimer = null; dropProvisional(); });
}
