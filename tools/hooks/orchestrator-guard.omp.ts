// omp / pi extension: orchestrators are read-only over repositories.
//
// Loaded on root, product-agent and team-member launches (agents.yaml guard_hook, via
// cel agent start). Fires before every tool call; asks the plane's classifier
// (tools/hooks/guard-classify.sh) whether this pane's role may do this, and
// blocks with the reason when it may not: the shell, edit, write and read
// tools, the runtime's own search and list tools (searchArgs below) and REA's.
// The rules live in lib/guard.sh and nowhere else - this file is an adapter,
// not a policy.
//
// Fails OPEN on any error of its own: a guard that cannot run must never take
// an agent down with it - except a team member's (CEL_ROLE=member), whose
// scope IS this guard, a shell command that looks like a forge review
// verdict (VERDICT_SHAPED: no agent posts one, so refusing it - or a
// lookalike - while the guard is down costs little), and a classifier that
// RAN but did not finish in time (CEL_GUARD_TIMEOUT seconds, default 10): a
// command long enough to outrun the guard is refused, never waved through.
// A call to a REA tool (mcp__rea_<tool> in omp, mcp__rea__<tool> in pi -
// codemode, tool_search and omp's tool commands reach here under the same
// names) is refused too when the classifier cannot run: only a working guard
// tells one that runs a program (judged as a shell line) from one that does
// not. All of those fail closed, as does a shell call whose command, or a
// search, read, edit or write whose path, is not one string (JUDGED_FIELDS).
// The event contract is pi's ToolCallEvent / ToolCallEventResult
// ({ block, reason }).
// @ts-nocheck
import { execFileSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

function celRoot(): string {
  if (process.env.CEL_ROOT) return process.env.CEL_ROOT;
  // tools/hooks/<this file> -> repo root
  return path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
}

// The same text in every adapter (orchestrator-guard.sh, tools/opencode/runtime.mjs).
const VERDICT_SHAPED = /pr\s+review\b|eviews|pullrequestreview|reviewmutation|approve\b|lgtm|reject|\bgh\s+alias\b|\btea\b|graphql/i;

// How long the classifier may take before the call is refused.
function timeoutMs(): number {
  const s = Number(process.env.CEL_GUARD_TIMEOUT);
  return (Number.isFinite(s) && s > 0 ? s : 10) * 1000;
}

function classify(mode: "command" | "path" | "read" | "search" | "mcp", args: string[]): string {
  try {
    return execFileSync("bash", [path.join(celRoot(), "tools/hooks/guard-classify.sh"), mode, process.cwd(), ...args], {
      encoding: "utf8",
      timeout: timeoutMs(),
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
  } catch (error) {
    if (error?.code === "ETIMEDOUT" || error?.signal)
      return "deny the guard did not finish classifying this call in time, so nothing ran - split it into smaller calls";
    if (process.env.CEL_ROLE === "member")
      return "deny the guard could not classify this call, and a team member's scope is the guard - nothing ran";
    if (process.env.CEL_ROLE === "lead")
      return "deny the guard could not classify this call, and a product lead's scope is the guard - nothing ran";
    if (mode === "command" && VERDICT_SHAPED.test(args[0]))
      return "deny the guard could not classify this call, and it looks like a forge review verdict, which no agent posts (cel pr review records one) - nothing ran. No CEL_GUARD_ALLOW_ONCE override covers this";
    if (mode === "mcp")
      return "deny the guard could not classify this REA call, and one that runs a program is judged as a shell line - nothing ran. No CEL_GUARD_ALLOW_ONCE override covers a REA call";
    return "allow";
  }
}

// THE RUNTIMES' OWN SEARCH AND LIST TOOLS, as guard-classify.sh search takes
// them: what they read (file contents, or names only), how deep, their roots
// and the patterns that narrow them (lib/guard.sh guard_classify_search). Read
// in omp 19.4.9 (packages/coding-agent/src/tools/{grep,glob,ast-grep}.ts and
// search-approval-targets.ts in its binary) and pi 1.8.0
// (dist/core/tools/{grep,find,ls}.js):
//   grep      omp {pattern, path, glob?}: path a `;`/`,`/space list of files,
//             folders and globs, the workspace root when absent; pi {pattern,
//             path?, glob?}. `pattern` is a regex over contents, not a path.
//   glob      omp {path, pattern?}: names; pattern joined onto each path
//   find      omp {query, path}: reads whole files; pi {pattern, path?}: a
//             glob over names. Both judged as reading contents.
//   ast_grep, ast_edit   omp {path, paths?}: read (and rewrite) what matches
//   ls        pi {path?}: names, one folder
// Every piece of a list is judged as well as the whole text, so a split the
// guard does not make the way the tool does is judged both ways.
function pieces(value: unknown): string[] {
  const all = (Array.isArray(value) ? value : [value]).filter((v) => typeof v === "string" && v.length > 0) as string[];
  return [...new Set(all.flatMap((v) => [v, ...v.split(/[;,\s]+/).filter((p) => p.length > 0)]))];
}
// The fields this adapter judges for each tool: a shell's command and every
// path-bearing field. Each must be one string when given, and `paths` a list
// of strings; anything else (a list where a string is expected, a number, an
// object, null) is refused rather than read as left out (for a search, the
// session's folder; for a command, an empty one), and so is an input that is
// not an object. read, edit and write are judged on one path, so a call
// giving more than one of path, file_path and filePath is refused too. A
// field left out keeps its old meaning. The same check as
// orchestrator-guard.sh's for Claude's tools.
const JUDGED_FIELDS: Record<string, string[]> = {
  bash: ["command"],
  powershell: ["command"],
  grep: ["path", "glob"],
  glob: ["path", "pattern"],
  find: ["path", "pattern"],
  ast_grep: ["path", "paths"],
  ast_edit: ["path", "paths"],
  ls: ["path"],
  read: ["path", "file_path", "filePath"],
  edit: ["path", "file_path", "filePath"],
  write: ["path", "file_path", "filePath"],
};
function notJudgeable(tool: string, input: unknown): string | undefined {
  const fields = JUDGED_FIELDS[tool];
  if (!fields) return undefined;
  if (input === null || typeof input !== "object" || Array.isArray(input)) return "input is not an object";
  const given = fields.filter((f) => Object.hasOwn(input, f) && input[f] !== undefined);
  const bad = given.flatMap((f) => {
    const v = input[f];
    if (f === "paths") return Array.isArray(v) && v.every((p) => typeof p === "string") ? [] : ["paths is not a list of strings"];
    return typeof v === "string" ? [] : [f + " is not a string"];
  });
  if (fields.includes("file_path") && given.length > 1) bad.push(`path is given more than once (${given.join(", ")})`);
  return bad.length > 0 ? bad.join(", ") : undefined;
}
function searchArgs(tool: string, input): string[] | undefined {
  let what = "contents", depth = "all", roots: string[], patterns: string[] = [];
  switch (tool) {
    case "grep": roots = pieces(input.path); patterns = pieces(input.glob); break;
    case "glob": what = "names"; roots = pieces(input.path); patterns = pieces(input.pattern); break;
    case "find": roots = pieces(input.path); patterns = pieces(input.pattern); break;
    case "ast_grep": case "ast_edit": roots = pieces([input.path, ...(input.paths ?? [])]); break;
    case "ls": what = "names"; depth = "1"; roots = pieces(input.path); break;
    default: return undefined;
  }
  return [what, depth, String(roots.length), ...roots, ...patterns];
}

export default function celestialGuard(pi): void {
  // per-pane opt-out for sessions that live in a workspace dir but are not orchestrators
  if (process.env.CEL_GUARD === "0") return;
  // A team member's scope is the guard, and so is a product lead's: if the
  // classifier cannot run, its call is refused rather than waved through,
  // and no one-off is offered.
  const member = process.env.CEL_ROLE === "member" || process.env.CEL_ROLE === "lead";
  pi.on("tool_call", (event) => {
    const tool = event && event.toolName;
    const wrong = typeof tool === "string" ? notJudgeable(tool, event.input) : undefined;
    if (wrong)
      return {
        block: true,
        reason: `celestial guard: ${tool}'s ${wrong}, so the guard cannot judge it and nothing ran - give each as one string`,
      };
    const input = (event && event.input) || {};
    let mode: "command" | "path" | "read" | "search" | "mcp";
    let args: string[];
    switch (event.toolName) {
      case "bash":
      case "powershell":
        mode = "command";
        args = [String(input.command ?? "")];
        // the human-approved one-off (CEL_GUARD_ALLOW_ONCE=1 <command>) is the
        // classifier's to honour: never for a member, never for a forge verdict
        break;
      case "edit":
      case "write":
        mode = "path";
        args = [String(input.path ?? input.file_path ?? input.filePath ?? "")];
        break;
      case "read":
        mode = "read";
        args = [String(input.path ?? input.file_path ?? input.filePath ?? "")];
        break;
      default: {
        // the runtime's own search and list tools, judged by the read tool's rules
        const search = typeof event.toolName === "string" ? searchArgs(event.toolName, input) : undefined;
        if (search) { mode = "search"; args = search; break; }
        // REA's tools: the classifier judges the ones that run a program
        if (typeof event.toolName !== "string" || !event.toolName.startsWith("mcp__rea_")) return;
        mode = "mcp";
        args = [event.toolName, JSON.stringify(event.input === undefined ? {} : event.input)];
      }
    }
    const verdict = classify(mode, args);
    if (verdict.startsWith("deny")) {
      return {
        block: true,
        reason:
          "celestial guard: " + verdict.slice(5).trim() +
          (member || verdict.includes("CEL_GUARD_ALLOW_ONCE") ? "" : " If a human has approved this exact call, prefix it: CEL_GUARD_ALLOW_ONCE=1 <command>"),
      };
    }
  });
}
