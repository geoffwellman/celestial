# shellcheck shell=bash
# Exercise the real retirement policy and GC integration. Only external Rex,
# GitHub and inbox boundaries are fixtures; native history, /proc generations,
# descendants, receipts, verdicts and registry updates are real private files.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
source "$CEL_ROOT/lib/common.sh"
source "$CEL_ROOT/tests/lib/needs.sh"
source "$CEL_ROOT/lib/registry.sh"
for _l in registry solo manifest orphans box run memory; do source "$CEL_ROOT/lib/$_l.sh"; done # the libraries cel gc's bridge loads
source "$CEL_ROOT/lib/reviewer-retirement.sh"
source "$CEL_ROOT/lib/solo.sh"
RR_SOURCE_ROOT="$CEL_ROOT"
RR_NODE="$(node -p process.execPath)"

_rr_fixture() {
  umask 077
  RR_T="$(mktemp -d)"
  RR_PID=""
  trap '_rr_cleanup' EXIT
  export HOME="$RR_T/home" CEL_REGISTRY="$RR_T/registry.yaml"
  export CEL_REX_STATE="$RR_T/rex" CEL_REVIEWERS_STATE="$RR_T/reviewers.json"
  export CEL_GC_REVIEWER_STOP_STATE="$RR_T/stop.json" CEL_GC_RETIRE_STATE="$RR_T/retire.json" RR_T \
    XDG_STATE_HOME="$RR_T/state"
  RR_STATUS=idle
  export CEL_ROOT="$RR_T/root"
  RR_WS="$RR_T/workspace" RR_CO="$RR_T/workspace/.cel/reviewers/widget/71"
  # RR_KEPT=1: the reviewer's checkout is the canonical review path, a git worktree (see _rr_kept_worktree),
  # so the receipt, the runtime's cwd and the retirement's proof all name the path a fresh start looks in.
  # RR_ROUND=.round.<x>: a round checkout beside that path.
  [ "${RR_KEPT:-0}" = 1 ] && RR_CO="$RR_T/state/cel/reviews/widget-pr-71${RR_ROUND:-}"
  RR_ALIAS=widget-pr-71-review RR_PANE=rex/widget-review/terminal
  RR_HEAD=1111111111111111111111111111111111111111
  export RR_NATIVE="$RR_T/pi/sessions/widget/native.jsonl"
  RR_RECEIPT="$CEL_REX_STATE/$RR_ALIAS.json"
  mkdir -p "$HOME" "$CEL_REX_STATE" "$RR_WS/repos/widget" "$RR_T/bin" "$CEL_ROOT/bin" "$(dirname "$RR_NATIVE")"
  if [ "${RR_KEPT:-0}" = 1 ]; then _rr_kept_worktree; else mkdir -p "$RR_CO/artifacts"; fi
  local protocol_paths
  protocol_paths="$("$RR_NODE" --input-type=module - "$RR_SOURCE_ROOT/tools/reviewers/retirement-protocol.mjs" "$RR_RECEIPT" <<'NODE'
import {pathToFileURL} from 'node:url';
const [module,receipt]=process.argv.slice(2);
const {reviewerRetirementPaths}=await import(pathToFileURL(module));
console.log(JSON.stringify(reviewerRetirementPaths(receipt)));
NODE
  )" || return
  RR_PROTOCOL_DIRECTORY="$(printf '%s' "$protocol_paths" | jq -er .directory)" || return
  RR_CAPABILITY="$(printf '%s' "$protocol_paths" | jq -er .capability)" || return
  mkdir -m 700 "$RR_PROTOCOL_DIRECTORY"
  ln -s "$RR_SOURCE_ROOT/lib" "$CEL_ROOT/lib"
  ln -s "$RR_SOURCE_ROOT/tools" "$CEL_ROOT/tools"
  # the agent manifest `cel gc`'s bridge reads the runtime's helpers from
  ln -s "$RR_SOURCE_ROOT/agents.yaml" "$CEL_ROOT/agents.yaml"
  mkdir -p "$RR_WS/.cel/reviews/pr-71"
  printf 'Reviewer fixture role\n' > "$RR_WS/.cel/reviews/pr-71/role-reviewer.md"
  export PI_CODING_AGENT_DIR="$RR_T/pi"
  chmod 700 "$CEL_REX_STATE"
  # The repo's declared url names its forge (forge_repo): GitHub by default,
  # Forgejo when the test sets RR_FORGE=forgejo.
  if [ "${RR_FORGE:-github}" = forgejo ]; then
    printf 'name: bundle\nrepos:\n  - name: widget\n    url: git@forgejo.example:acme/widget.git\n    forge: forgejo\n    host: http://forgejo.example\n' > "$RR_WS/workspace.yaml"
  else
    printf 'name: bundle\nrepos:\n  - name: widget\n    url: git@github.com:acme/widget.git\n' > "$RR_WS/workspace.yaml"
  fi
  printf 'review evidence\n' > "$RR_CO/artifacts/result.txt"
  registry_add bundle "$RR_WS" ""
  cat > "$RR_T/runtime.mjs" <<'NODE'
import fs from 'node:fs';
import {spawn,spawnSync} from 'node:child_process';
import {pathToFileURL} from 'node:url';
const root=process.env.RR_T, receipt=process.env.CEL_REX_RECORD;
const {reviewerRetirementPaths}=await import(pathToFileURL(process.env.CEL_ROOT+'/tools/reviewers/retirement-protocol.mjs'));
const protocol=reviewerRetirementPaths(receipt);
process.title = 'pi';
fs.writeFileSync(root+'/ready', String(process.pid));
let child, producer, interrupted=false;
const keepalive=setInterval(()=>{},1000);
if (process.env.RR_JOB === '1') {
  child=spawn(process.execPath,['-e','setInterval(()=>{},1000)'],{stdio:'ignore'});
  fs.writeFileSync(root+'/job.pid',String(child.pid));
}
process.on('SIGTERM',()=>{ interrupted=true; producer?.dispose(); clearInterval(keepalive); if(child) child.kill(); });
while(!fs.existsSync(root+'/receipt-ready')&&!interrupted) await new Promise(resolve=>setTimeout(resolve,10));
if(!interrupted) {
const state=()=>JSON.parse(fs.readFileSync(root+'/boundary.json','utf8'));
const exiting=()=>{
  try{return JSON.parse(fs.readFileSync(protocol.request,'utf8')).phase==='exit';}
  catch{return false;}
};
const event=type=>fs.appendFileSync(root+'/producer-events.jsonl',JSON.stringify({type})+'\n');
const ctx={
  mode:'tui',hasUI:true,cwd:process.cwd(),
  isIdle:()=>!state().sdkBusy,
  hasPendingMessages:()=>Boolean(state().sdkPending),
  sessionManager:{
    getSessionFile:()=>process.env.RR_NATIVE,
    getLeafId:()=>exiting()&&state().exitLeaf?state().exitLeaf:(state().liveLeaf||JSON.parse(fs.readFileSync(process.env.RR_NATIVE,'utf8').trim().split('\n').at(-1)).id),
  },
  ui:{getEditorText:()=>state().editorDraft||''},
  shutdown:()=>{
    event('sdk-shutdown');
    if(state().shutdownThrows) throw new Error('fixture SDK shutdown refused');
    if(state().processSurvives) return;
    producer?.dispose(); clearInterval(keepalive);
  },
};
if(process.env.RR_UNSUPPORTED_SDK==='1') delete ctx.shutdown;
const {startReviewerRetirement}=await import(pathToFileURL(process.env.CEL_ROOT+'/tools/hooks/reviewer-retirement.mjs'));
producer=startReviewerRetirement({
  getContext:()=>ctx,
  getNativeTurnActive:()=>Boolean(state().nativeTurnActive)||(exiting()&&Boolean(state().exitTurnActive)),
  getInboxDebt:()=>({owed:Boolean(state().inboxOwed)||(exiting()&&Boolean(state().exitDebt)),pending:Boolean(state().inboxPending),waking:Boolean(state().inboxWaking)}),
  countUnread:()=>{
    const result=spawnSync('bash',[process.env.CEL_ROOT+'/bin/cel','inbox','count','--for',process.env.CEL_AGENT_NAME,'--all-workspaces','--workspace','bundle'],{encoding:'utf8'});
    if(result.error||result.status!==0||!/^\d+\s*$/.test(result.stdout)) throw new Error('fixture unread count unavailable');
    return Number(result.stdout.trim());
  },
  prepareExit:()=>event('inbox-stopped'),
  restoreAfterFailedExit:()=>event('inbox-restored'),
});
fs.writeFileSync(root+'/producer-started',producer?'supported':'unsupported');
}
NODE
  cat > "$RR_T/bin/boundary" <<'NODE'
#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import {spawnSync} from 'node:child_process';
const root = process.env.RR_T;
let args = process.argv.slice(2);
const cmd = path.basename(process.argv[1]);
const state = JSON.parse(fs.readFileSync(root + '/boundary.json'));
fs.appendFileSync(root + '/calls.jsonl', JSON.stringify({cmd,args}) + '\n');
if (cmd === 'rex') args = args.filter(arg => arg !== '--autostart=false');
const emit = x => console.log(JSON.stringify(x));
const save = () => fs.writeFileSync(root + '/boundary.json', JSON.stringify(state));
if (cmd === 'gh') {
  // the reviewer resumes while the forge answers its second read
  if (state.resumesAtSecondRead && fs.readFileSync(root + '/calls.jsonl', 'utf8').split('\n').filter(line => line.startsWith('{"cmd":"gh"')).length === 2)
    fs.appendFileSync(process.env.RR_NATIVE, JSON.stringify({type:'message',id:'fresh',parentId:'final',timestamp:new Date().toISOString(),message:{role:'assistant',content:[{type:'text',text:'still reading'}],stopReason:'toolUse'}}) + '\n');
  if (state.ghFailure) process.exit(1);
  if (state.ghMalformed) { console.log('{}'); process.exit(0); }
  emit({state:state.prState,headRefOid:state.head,headRefName:'review-widget',number:71,url:'https://github.com/acme/widget/pull/71'});
} else if (cmd === 'cel' && args[0] === 'pr') {
  // `cel pr view <repo>#<n> --json --workspace <name>`: lib/forge.sh's
  // normalised answer, as Forgejo's pull request reads in Celestial's words.
  if (args[1] !== 'view') process.exit(90);
  if (state.forgeFailure) process.exit(1);
  emit({number:state.forgeNumber||71,state:state.prState.toLowerCase(),head_sha:state.head,head_ref:'review-widget',base_ref:'main',author:'acme',draft:false,mergeable:'unknown',merged_at:null,url:state.forgeUrl||'http://forgejo.example/acme/widget/pulls/71',labels:[]});
} else if (cmd === 'cel' && process.env.RR_REAL_INBOX === '1' && args[0] === 'inbox' && args[1] === 'count') {
  // the real `cel inbox count`, its agent check and all, for a caller that
  // set RR_REAL_INBOX (never the reviewer, launched before it was)
  const real = spawnSync(process.env.CEL_SUITE_RT_BIN, args, {stdio:'inherit'});
  process.exit(real.status ?? 1);
} else if (cmd === 'cel') {
  if (args[0] !== 'inbox' || args[1] !== 'count') process.exit(91);
  if (state.mailFailure) process.exit(1);
  console.log(state.mail);
} else if (cmd === 'rex') {
  // windowScope: the reviewer is a window (reviewer-window) in its product
  // agent's session, beside the product's own window; only window-scoped
  // calls may touch it, and killing the session is never allowed.
  const flag = name => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : undefined; };
  // movedBlock: the reviewer's window moved by hand into the product's session (its id kept) and the session it left is closed
  const S = state.movedBlock ? 'widget-moved' : 'widget-review';
  if (state.windowScope && args[0] === 'block' && flag('-w') !== 'reviewer-window') process.exit(97);
  if (state.windowScope && args[0] === 'window' && args[1] === 'inspect') {
    if (state.inspectFailure || state.windowAbsent || args[2] !== 'reviewer-window' || flag('-s') !== S) process.exit(3);
    const blocks = [{block_id:'terminal',type:'terminal'}];
    if (state.extraBlock) blocks.push({block_id:'user-terminal',type:'terminal'});
    emit({session_id:S,window_id:'reviewer-window',label:'widget-pr-71-review',focused_block_id:'terminal',layers:[{layer_id:'layer',kind:'tiled',blocks}]});
    process.exit(0);
  }
  if (state.windowScope && args[0] === 'window' && args[1] === 'ls') {
    emit({session_id:S,label:'widget-orch',windows:[{window_id:'product-window'},...(state.windowAbsent?[]:[{window_id:'reviewer-window'}])]});
    process.exit(0);
  }
  if (state.windowScope && args[0] === 'window' && args[1] === 'close') {
    if (state.sessionGone) process.exit(3);
    if (flag('-s') !== S || args.at(-1) !== 'reviewer-window') process.exit(96);
    const pid=Number(fs.readFileSync(root+'/ready','utf8'));
    try {
      const stat=fs.readFileSync(`/proc/${pid}/stat`,'utf8');
      if (!/^\d+ \(.*\) Z /.test(stat)) { state.nativeLiveAtKill=true; save(); process.exit(94); }
    } catch {}
    if (state.closeFailure) process.exit(1);
    state.windowAbsent=true; save();
    process.exit(0);
  }
  if (state.windowScope && args.includes('kill')) { state.sessionKilled=true; save(); process.exit(95); }
  if (args[0] === 'block' && args[1] === 'close') {
    // Rex closes the block and the program in it: the reviewer's runtime dies with it.
    if (state.blockCloseFailure) process.exit(1);
    state.sessionGone = true; save();
    try { process.kill(Number(fs.readFileSync(root + '/ready', 'utf8')), 'SIGKILL'); } catch {}
    process.exit(0);
  }
  if (args[0] === 'session' && args[1] === 'inspect') {
    if (state.inspectFailure || state.sessionGone || (state.movedBlock && args[2] !== 'widget-moved')) process.exit(1);
    state.observations=(state.observations||0)+1;
    save();
    if(state.unrelatedRoundChurn) {
      const file=root+'/workspace/.cel/solo-reviews.json';
      const rounds=JSON.parse(fs.readFileSync(file,'utf8'));
      rounds['widget#99']={verdict:'changes',by:'widget-pr-99-review',head:'9999999999999999999999999999999999999999',at:'2026-01-01T00:01:00Z',note:'Other reviewer update '+state.observations};
      fs.writeFileSync(file,JSON.stringify(rounds));
    }
    const blocks = [{block_id:'terminal',type:'terminal'}];
    if (state.extraBlock) blocks.push({block_id:'user-terminal',type:'terminal'});
    const windows=state.movedBlock||state.windowScope?[{window_id:'reviewer-window',layers:[{blocks}]}]:[{window_id:'window',layers:[{blocks}]}];
    if (state.extraWindow) windows.push({window_id:'user-window',layers:[{blocks:[{block_id:'user-block'}]}]});
    emit({revision:state.revisionChurn?state.observations:1,session_id:S,label:'widget-pr-71-review',active_window_id:'window',windows,clients:state.revisionChurn?[{client_id:'fixture-'+state.observations}]:[]});
  } else if (args[0] === 'block' && args[1] === 'call' && args[2] === 'process') {
    const pid = state.foreignPid || Number(fs.readFileSync(root + '/ready','utf8'));
    let alive=false;
    try { alive=!/^\d+ \(.*\) Z /.test(fs.readFileSync(`/proc/${pid}/stat`,'utf8')); } catch {}
    if(alive) emit({child:{pid,name:'pi',cwd:state.cwd},foreground:{pid,name:'pi',cwd:state.cwd},ancestors:[],last_exit:null,home:process.env.HOME});
    // restoredShell <pid>: what a restarted Rex server shows in the terminal
    // it restored - a fresh login shell, last exit null; restoredBusy puts a
    // program in front of it
    else if(state.restoredShell) {
      const proc=(pid,name)=>({pid,user_id:process.getuid(),user:os.userInfo().username,name,path:'/usr/bin/'+name,invoked_path:'/usr/bin/'+name,argv0:'/usr/bin/'+name,cwd:state.cwd});
      const sh=proc(state.restoredShell,'zsh');
      emit({last_exit:null,child:sh,foreground:state.restoredBusy?proc(state.restoredShell+1,'vim'):sh,home:process.env.HOME});
    }
    else {
      const stopped={home:process.env.HOME};
      if(!state.unknownLastExit) stopped.last_exit={exit_code:state.failedLastExit?1:0};
      if(state.stoppedNulls) { stopped.child=null; stopped.foreground=null; }
      if(state.replacementAfterExit) { stopped.child={pid:1,name:'replacement',cwd:state.cwd}; stopped.foreground=stopped.child; }
      emit(stopped);
    }
  } else if (args[0] === 'block' && args[1] === 'call' && args[2] === 'format') {
    emit({content:state.capture,eof:!state.incompleteCapture,total:Buffer.byteLength(state.capture)});
    if (state.changeHead) { state.head='2222222222222222222222222222222222222222'; save(); }
    if (state.changeIdentity) {
      const file=process.env.CEL_REX_STATE + '/widget-pr-71-review.json';
      const receipt=JSON.parse(fs.readFileSync(file)); receipt.pid_start='0';
      fs.writeFileSync(file,JSON.stringify(receipt),{mode:0o600});
    }
    if (state.changeNative) fs.appendFileSync(process.env.RR_NATIVE,JSON.stringify({type:'message',id:'late-user',parentId:'final',timestamp:'2026-01-01T00:03:00Z',message:{role:'user',content:[{type:'text',text:'New review work'}],timestamp:1767225780000}})+'\n');
  } else if (args.includes('kill')) {
    const pid=Number(fs.readFileSync(root+'/ready','utf8'));
    try {
      const stat=fs.readFileSync(`/proc/${pid}/stat`,'utf8');
      if (!/^\d+ \(.*\) Z /.test(stat)) { state.nativeLiveAtKill=true; save(); process.exit(94); }
    } catch {}
    if (state.closeFailure) process.exit(1);
    if (state.rebindRegistry) {
      const file=process.env.CEL_REVIEWERS_STATE;
      const rows=JSON.parse(fs.readFileSync(file));
      for (const row of rows) if (row.repo==='widget' && String(row.pr)==='71') row.pane='rex/replacement/terminal';
      fs.writeFileSync(file,JSON.stringify(rows));
    }
    state.absent=true; save();
  } else if (args[0] === 'ls') {
    if (state.listFailure) process.exit(1);
    emit({sessions:state.absent || state.sessionGone ? [] : [{session_id:S,label:'widget-pr-71-review'}]});
  } else process.exit(92);
} else process.exit(93);
NODE
  chmod 700 "$RR_T/bin/boundary"
  # An extensionless executable must be parsed as ESM on all supported Node versions.
  printf '{"type":"module"}\n' > "$RR_T/bin/package.json"
  ln -s boundary "$RR_T/bin/rex"; ln -s boundary "$RR_T/bin/gh"; ln -s boundary "$RR_T/bin/cel"
  # herdr for `cel gc`: no workspace and no pane of its own; a close of the
  # Herdr reviewer test's pane is recorded, any other control is forbidden.
  cat > "$RR_T/bin/herdr" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "workspace list") printf '{"result":{"workspaces":[]}}';;
  "pane list") printf '{"result":{"panes":[]}}';;
  "agent list") cat "$RR_T/agents.json";;
  *) if [ "$1 $2 $3" = 'pane close window:pane' ]; then printf close > "$RR_T/herdr-close"; exit 0; fi
     printf 'herdr %s\n' "$*" >> "$RR_T/forbidden"; exit 1;;
esac
SH
  chmod 700 "$RR_T/bin/herdr"
  export PATH="$RR_T/bin:${RR_NODE%/*}:$PATH" CEL_REX_BIN="$RR_T/bin/rex" GH="$RR_T/bin/gh"
  # The capture is Pi 1.5's idle screen: an empty composer, then the footer -
  # the checkout and its branch, the stats line (tools/reviewers/fixtures).
  jq -n --arg head "$RR_HEAD" --arg cwd "$RR_CO" \
    '{head:$head,cwd:$cwd,prState:"MERGED",mail:0,capture:("Review complete; verdict recorded.\n────────────────────\n\n────────────────────\n"+$cwd+" (review-widget)\n↑12k ↓3.4k R1.2M W40k CH98.5% 23.4%/200k (auto)  (fixture-gate) fixture-model • medium\n")}' > "$RR_T/boundary.json"
  : > "$RR_T/calls.jsonl"
  _rr_native completed
  jq -n --arg head "$RR_HEAD" --arg by "$RR_ALIAS" \
    '{"widget#71":{verdict:"approved",by:$by,head:$head,at:"2026-01-01T00:01:00Z",note:"Fixture review"}}' > "$RR_WS/.cel/solo-reviews.json"
  _rr_start || { printf 'retirement fixture native protocol startup failed\n' >&2; exit 1; }
  reviewers_record "$RR_WS" widget 71 "$RR_PANE" "$RR_ALIAS"
  reviewers_write "$(reviewers_rows | jq --arg c "$RR_CO" --arg r "$RR_WS/repos/widget" 'map(.backend="rex" | .checkout=$c | .repodir=$r)')"
  RR_VERDICT_BEFORE="$(sha256sum "$RR_WS/.cel/solo-reviews.json")"
  RR_NATIVE_BEFORE="$(sha256sum "$RR_NATIVE")"
  # A Rex candidate must never fall through either destructive Herdr sink.
  herdr() { printf 'herdr %s\n' "$*" >> "$RR_T/forbidden"; return 1; }
  reviewer_checkout_release() { printf 'release %s\n' "$*" >> "$RR_T/forbidden"; return 1; }
}

_rr_start() {
  (cd "$RR_CO" && exec env -u PI_CODING_AGENT_DIR CEL_AGENT_NAME="$RR_ALIAS" CEL_ROLE=reviewer CEL_REX_RECORD="$RR_RECEIPT" CEL_SESSION_BACKEND=rex \
    CEL_WORKSPACE_DIR="$RR_WS" CEL_WORKSPACE="$RR_WS" CEL_REPO=widget CEL_PR=71 \
    CEL_ROLE_FILE="$RR_WS/.cel/reviews/pr-71/role-reviewer.md" CEL_ROOT="$CEL_ROOT" CEL_PI_ROOT="$PI_CODING_AGENT_DIR" \
    "$RR_NODE" "$RR_T/runtime.mjs") &
  RR_PID=$!
  RR_PID_START="$(_rex_pid_start "$RR_PID")"
  printf '#!/usr/bin/env bash\nexec %q %q "$@"\n' "$RR_NODE" "$RR_T/bin/cel" > "$CEL_ROOT/bin/cel"
  ws_name() { printf bundle; }
  local i
  for ((i=0;i<100;i++)); do [ -s "$RR_T/ready" ] && break; sleep .02; done
  [ -s "$RR_T/ready" ] || return 1
  if [ "${RR_JOB:-0}" = 1 ]; then
    for ((i=0;i<100;i++)); do [ -s "$RR_T/job.pid" ] && break; sleep .02; done
    [ -s "$RR_T/job.pid" ] || return 1
  fi
  jq -n --arg name "$RR_ALIAS" --arg cwd "$RR_CO" --arg workspace "$RR_WS" \
    --arg pane "$RR_PANE" --argjson pid "$RR_PID" --arg start "$RR_PID_START" --arg native "$RR_NATIVE" \
    '{name:$name,agent:"pi",cwd:$cwd,role:"reviewer",workspace:$workspace,repo:"widget",pr:"71",pane_id:$pane,backend:"rex",rex_session:"widget-review",rex_block:"terminal",pid:$pid,pid_start:$start,agent_status:"idle",agent_session:{value:$native}}
     | if env.RR_WINDOW == "1" then .rex_scope="window" | .rex_window="reviewer-window" | .rex_host="widget-orch" else . end' > "$RR_RECEIPT"
  chmod 600 "$RR_RECEIPT"
  : > "$RR_T/receipt-ready"
  for ((i=0;i<200;i++)); do [ -s "$RR_T/producer-started" ] && break; sleep .02; done
  [ -s "$RR_T/producer-started" ] || return 1
  if [ "${RR_UNSUPPORTED_SDK:-0}" != 1 ]; then [ -f "$RR_CAPABILITY" ] || return 1; fi
}

_rr_native() { # actual Pi session entry graph, not copied provider API blobs
  "$RR_NODE" - "$RR_NATIVE" "$RR_CO" "$1" <<'NODE'
const fs=require('node:fs');
const [file,cwd,mode]=process.argv.slice(2);
const rows=[{type:'session',version:3,id:'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee',timestamp:'2026-01-01T00:00:00Z',cwd}];
const msg=(id,parentId,role,content,stopReason,timestamp)=>({type:'message',id,parentId,timestamp,message:{role,content,...(stopReason?{stopReason}:{}),timestamp:Date.parse(timestamp),api:'anthropic-messages',provider:'fixture',model:'fixture'}});
rows.push(msg('request',null,'user',[{type:'text',text:'Review widget pull request 71'}],null,'2026-01-01T00:00:01Z'));
rows.push(msg('tool','request','assistant',[{type:'toolCall',id:'review-tool',name:'read',arguments:{path:'widget.txt'}}],'toolUse','2026-01-01T00:00:02Z'));
if(mode!=='pendingtools') rows.push({...msg('result','tool','toolResult',[{type:'text',text:'widget source'}],null,'2026-01-01T00:00:03Z'),message:{role:'toolResult',toolCallId:'review-tool',toolName:'read',content:[{type:'text',text:'widget source'}],isError:false,timestamp:1767225603000}});
if(mode!=='active') rows.push(msg('final',mode==='pendingtools'?'tool':'result','assistant',[{type:'text',text:'Review complete; verdict recorded.'}],'stop','2026-01-01T00:02:00Z'));
if(mode==='lateuser') rows.push(msg('late-user','final','user',[{type:'text',text:'Please review the new patch'}],null,'2026-01-01T00:03:00Z'));
if(mode==='background') rows.push({type:'custom',id:'job',parentId:'final',timestamp:'2026-01-01T00:03:00Z',customType:'background-task',data:{id:'build',status:'running',pid:123}});
fs.writeFileSync(file,rows.map(x=>JSON.stringify(x)).join('\n')+'\n',{mode:0o600});
NODE
}

_rr_set() {
  local value; value="$(jq "$1" "$RR_T/boundary.json")" || return
  printf '%s\n' "$value" > "$RR_T/boundary.json"
}
_rr_receipt_set() {
  local value; value="$(jq "$1" "$RR_RECEIPT")" || return
  printf '%s\n' "$value" > "$RR_RECEIPT"
}
_rr_agents() {
  jq -n --arg p "$RR_PANE" --arg n "$RR_ALIAS" --arg c "$RR_CO" --arg s "${RR_STATUS:-idle}" \
    '{result:{agents:[{pane_id:$p,name:$n,cwd:$c,agent_status:$s,backend:"rex"}]}}'
}
# One `cel gc` sweep [dry 0|1] [roster]: the runtime itself, as the steward
# runs it (this fixture's bin/cel is the boundary, so the runtime is called
# directly, with this fixture's CEL_ROOT); the roster is <roster>, and the
# bash this test overrode (cmd_inbox, reviewer_checkout_release) is handed to
# its bridge (CEL_BRIDGE_TEST_STUBS, the suite's bridge seam).
_rr_gc() {
  local stubs="$RR_T/bridge-stubs.sh" dry=()
  [ "${1:-0}" = 0 ] || dry=(--dry-run)
  printf '%s' "${2:-$(_rr_agents)}" > "$RR_T/agents.json"
  { printf 'cel_agent_list() { cat %q; }\n' "$RR_T/agents.json"
    declare -f cmd_inbox reviewer_checkout_release || true; } > "$stubs"
  CEL_BRIDGE_TEST_STUBS="$stubs" "$CEL_SUITE_RT_BIN" gc "${dry[@]}" > "$RR_T/gc.out" 2>&1 \
    || printf 'cel gc exited %s\n' "$?" >> "$RR_T/gc.out"
  cat "$RR_T/gc.out" >&2
}
# The bash this test overrode, for the runtime's bridge as _rr_gc hands it:
# the roster as cel_agent_list answers now (or how it fails), cmd_inbox and
# reviewer_checkout_release. Prints the stubs file.
_rr_stubs() {
  local stubs="$RR_T/bridge-stubs.sh" rc=0
  cel_agent_list > "$RR_T/agents.next" 2>/dev/null || rc=$?
  mv -f "$RR_T/agents.next" "$RR_T/agents.json"
  { if [ "$rc" = 0 ]; then printf 'cel_agent_list() { cat %q; }\n' "$RR_T/agents.json"
    else printf 'cel_agent_list() { return %d; }\n' "$rc"; fi
    declare -f cmd_inbox reviewer_checkout_release || true; } > "$stubs"
  printf '%s' "$stubs"
}
# `cel gc retire-target <wsdir> <repo> <pr> <dry 0|1> [focus] [kind]` - the
# one targeted retirement `cel pr land` and the Rex restore ask - run as the
# runtime itself (this fixture's bin/cel is the boundary); land's own call of
# it (lib/solo.sh _solo_retire_target) goes the same way.
_rr_target() { CEL_BRIDGE_TEST_STUBS="$(_rr_stubs)" "$CEL_SUITE_RT_BIN" gc retire-target "$@"; }
_solo_retire_target() { _rr_target "$@"; }
# What `cel gc doctor-lines` says - cel doctor's gc lines.
_rr_doctor() { "$CEL_SUITE_RT_BIN" gc doctor-lines; }
_rr_closed() { # the last sweep's count of reviewers closed
  sed -n 's/^gc: [0-9]* worktrees removed, \([0-9]*\) reviewers closed.*/\1/p' "$RR_T/gc.out"
}
_rr_preserved() {
  [ -f "$RR_CO/artifacts/result.txt" ] || return 1
  assert_eq "$(cat "$RR_CO/artifacts/result.txt")" 'review evidence' || return
  assert_eq "$(sha256sum "$RR_WS/.cel/solo-reviews.json")" "$RR_VERDICT_BEFORE" || return
  [ ! -e "$RR_T/forbidden" ]
}
_rr_kept() {
  kill -0 "$RR_PID" || return 1
  [ -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  [ ! -e "$RR_T/gc.out" ] || assert_eq "$(_rr_closed)" 0 || return
  [ "$(jq -s '[.[] | select(.cmd=="rex" and (.args|index("kill")))] | length' "$RR_T/calls.jsonl")" = 0 ] || return 1
  _rr_preserved
}
_rr_exited() {
  local i
  for ((i=0;i<100;i++)); do
    if ! kill -0 "$RR_PID" 2>/dev/null; then wait "$RR_PID" 2>/dev/null || true; return 0; fi
    sleep .02
  done
  printf 'fixture reviewer survived retirement\n' >&2
  return 1
}
_rr_cleanup() {
  if [ -n "${RR_PID:-}" ] && [ "$(_rex_pid_start "$RR_PID" 2>/dev/null)" = "${RR_PID_START:-missing}" ]; then
    kill "$RR_PID" 2>/dev/null || true
    wait "$RR_PID" 2>/dev/null || true
  fi
  RR_PID=""
  rm -rf "$RR_T"
}




# This reviewer's rounds on record, set for a test: none (a PR `cel pr
# review` never took a verdict for), changes (its own round asked for
# changes), stale (its own approval of an older head), other (the round on
# record is another alias's) or late (its own changes verdict, recorded after
# its last finished turn).
_rr_rounds() {
  local rounds
  case "$1" in
    none) rounds='{}' ;;
    changes) rounds="$(jq '."widget#71".verdict="changes"' "$RR_WS/.cel/solo-reviews.json")" ;;
    stale) rounds="$(jq '."widget#71".head="2222222222222222222222222222222222222222"' "$RR_WS/.cel/solo-reviews.json")" ;;
    other) rounds="$(jq '."widget#71".by="widget-other-review"' "$RR_WS/.cel/solo-reviews.json")" ;;
    late) rounds="$(jq '."widget#71".verdict="changes" | ."widget#71".at="2026-01-01T00:05:00Z"' "$RR_WS/.cel/solo-reviews.json")" ;;
    *) return 1 ;;
  esac || return
  printf '%s\n' "$rounds" > "$RR_WS/.cel/solo-reviews.json"
  RR_VERDICT_BEFORE="$(sha256sum "$RR_WS/.cel/solo-reviews.json")"
}






# A cargo target dir in the checkout is regenerable cache, not evidence: with
# a valid CACHEDIR.TAG it is one inventory entry and past the 1 GiB evidence
# cap it still retires. The 1.5 GiB in it is one sparse file.
_rr_cargo_target() { # valid|bad|symlink
  local t="$RR_CO/rust/target" sig='Signature: 8a477f597d28d172789f06886806bc55'
  # a checkout that ignores its cargo target, as celestial's does
  git init -q "$RR_CO"; printf 'target/\n' > "$RR_CO/.gitignore"
  mkdir -p "$t/debug/deps"
  truncate -s 1536M "$t/debug/deps/libbig.rlib"
  case "$1" in
    valid) printf '%s\n# This file is a cache directory tag created by cargo.\n' "$sig" > "$t/CACHEDIR.TAG" ;;
    bad) printf 'Signature: 00000000000000000000000000000000\n' > "$t/CACHEDIR.TAG" ;;
    symlink) printf '%s\n' "$sig" > "$RR_T/elsewhere.tag"; ln -s "$RR_T/elsewhere.tag" "$t/CACHEDIR.TAG" ;;
  esac
}

# A reviewer that ran `bun install` in its checkout: 25000 files in
# node_modules, past the 20000-entry inventory cap. Beside package.json and
# bun.lock, and gitignored, it is one cache entry and the reviewer retires.
# Without the lockfile it is walked: the dry run already refuses, as the
# real run does, and nothing is touched.
_rr_node_modules() { # with|without (bun.lock)
  git init -q "$RR_CO"; printf 'node_modules/\n' > "$RR_CO/.gitignore"
  printf '{"name":"widget"}\n' > "$RR_CO/package.json"
  [ "$1" = without ] || printf 'lock\n' > "$RR_CO/bun.lock"
  python3 -c 'import os, sys
for i in range(25000):
    d = os.path.join(sys.argv[1], "node_modules", "pkg-%d" % (i // 100))
    if i % 100 == 0: os.makedirs(d)
    open(os.path.join(d, "f%d.js" % (i % 100)), "w").write("x")' "$RR_CO"
}




# A REFUSAL THAT DOES NOT CLEAR IS SAID, ONCE. Every tick retries a reviewer
# whose retirement came back unknown and counts the attempt; at the Nth
# attempt its product agent hears about it - once - naming the reviewer and
# the reason. A retirement that then goes through clears the count.
_rr_unknown_footer() { _rr_set '.capture="Review complete.\n────────────────────\n\n────────────────────\n/elsewhere (main)\n1.0%/200k (auto)  fixture-model\n"'; }
_rr_key() { printf '%s' "$RR_PANE $RR_ALIAS widget#71"; }
_rr_attempts() { jq -r --arg k "$(_rr_key)" '.[$k].attempts // 0' "$CEL_GC_RETIRE_STATE" 2>/dev/null || printf 0; }






















# `cel agent stop reviewer widget#71 --workspace bundle [args]` as the command
# runs (its refusals exit): its JSON in stop.out, what it says in stop.err.
_rr_stop() { CEL_BRIDGE_TEST_STUBS="$(_rr_stubs)" "$CEL_SUITE_RT_BIN" gc retire-reviewer widget#71 --workspace bundle "$@" > "$RR_T/stop.out" 2> "$RR_T/stop.err"; }
_rr_end_runtime() { kill "$RR_PID"; wait "$RR_PID" 2>/dev/null || true; }
_rr_no_roster() { cel_agent_list() { printf '%s\n' '{"result":{"agents":[]}}'; }; }



_rr_restored_shell_reconciles() { # <idle shell pid> <shell-with-a-job pid>
  local condition rc record
  for condition in ".restoredShell=$1 | .restoredBusy=true" ".restoredShell=$2 | .restoredBusy=false"; do
    _rr_set "$condition"
    rc=0; _rr_stop || rc=$?
    assert_eq "$rc" 2 || { echo "$condition"; cat "$RR_T/stop.out"; return 1; }
    assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'unknown runtime_generation_exited' || { echo "$condition"; return 1; }
    assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || { echo "$condition"; return 1; }
  done
  _rr_set ".restoredShell=$1 | .restoredBusy=false"
  rc=0; _rr_stop --dry-run || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_eq "$(jq -r '[.status, .reason, .terminal] | join(" ")' "$RR_T/stop.out")" 'eligible runtime_already_ended restored-shell' || return
  assert_contains "$(cat "$RR_T/stop.err")" 'its terminal shows only the idle shell a Rex restart restored there' || return
  rc=0; _rr_stop || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_eq "$(jq -r '[.status, .reason, .terminal, .pane] | join(" ")' "$RR_T/stop.out")" "reconciled runtime_already_ended restored-shell $RR_PANE" || return
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  [ -f "$RR_RECEIPT" ] || return 1
  record="$(jq -r .evidence "$RR_T/stop.out")"
  jq -e '.stage == "reconciled" and .terminal == "restored-shell"' "$record" >/dev/null || { cat "$record"; return 1; }
  # nothing closed or killed, its forge never asked
  assert_eq "$(jq -s '[.[] | select((.cmd == "rex" and ((.args | index("kill")) or (.args | index("close")))) or .cmd == "gh")] | length' "$RR_T/calls.jsonl")" 0 || return
  _rr_preserved
}

















# A reviewer stuck 'working' for hours on the PR in $1 (default MERGED): its
# receipt was rewritten just now (a spinner does that), its session log was
# last written and last entered in January.
_rr_wedge() {
  _rr_set ".prState=\"${1:-MERGED}\""
  _rr_receipt_set '.agent_status="working"'
  touch -d '2026-01-01T00:02:00Z' "$RR_NATIVE"
}
# The command closed no Rex block.
_rr_no_close() { [ "$(jq -s '[.[] | select(.cmd=="rex" and (.args|index("block")) != null and (.args|index("close")) != null)] | length' "$RR_T/calls.jsonl")" = 0 ]; }
# No wedged-evidence record was written.
_rr_no_wedge_evidence() { ! compgen -G "$CEL_REX_STATE/retirements/wedged-*.json" >/dev/null; }
# The reviewer's checkout as a real git worktree at RR_CO, with an uncommitted file in it: what a
# deliberate retirement keeps. Started by RR_KEPT=1 _rr_fixture, before the receipt and runtime name RR_CO.
_rr_kept_worktree() {
  git -C "$RR_WS/repos/widget" init -q
  printf 'source\n' > "$RR_WS/repos/widget/source.txt"
  git -C "$RR_WS/repos/widget" add source.txt
  git -C "$RR_WS/repos/widget" -c user.email=fixture@example.invalid -c user.name=Fixture commit -qm base
  git -C "$RR_WS/repos/widget" worktree add -q --detach "$RR_CO" HEAD
  mkdir -p "$RR_CO/artifacts"
  printf 'review evidence\n' > "$RR_CO/artifacts/result.txt"
  printf 'uncommitted fix in progress\n' > "$RR_CO/uncommitted-fix.txt"
}







# `cel agent start reviewer` for that PR after it: a fresh reviewer, on the
# review model the workspace names now, in the SAME kept checkout (no sibling
# round checkout is cut beside it), whose brief names the earlier verdicts.
_rr_start_stubs() {
  printf 'review:\n  runtime: pi\n  model: claude-opus-5-6\nprofiles:\n  reviewer-now: { runtime: pi, via: gateway, model: claude-opus-5-6 }\nrole_profiles: { reviewer: reviewer-now }\n' >> "$RR_WS/workspace.yaml"
  cel_agent_list() { printf '%s' '{"result":{"agents":[]}}'; }
  source "$CEL_ROOT/lib/run.sh"
  # The gateway the claude model routes through is up here; this test is about the model and the checkout.
  gateway_installed() { return 0; }
  gateway_ready() { return 0; }
  gateway_pools_applied() { return 1; }
  gateway_usable_count() { printf 1; }
  printf 'fixture-key\n' > "$RR_T/gateway-key"
  _gateway_key_file() { printf '%s' "$RR_T/gateway-key"; }
  gateway_pi_models_write() { return 0; }
  gateway_pi_registered() { return 0; }
  gateway_models_json() { printf '{"data":[{"id":"claude-opus-5-6"}]}'; }
  _run_reviewer_catalog_model() { printf 'claude-opus-5-6'; }
  _run_reviewer_pr_facts() { printf '%s\t%s\n' "$RR_HEAD" main; }
  _rex_launch() { printf '%s\n' "$*" >> "$RR_T/launch.txt"; }
}
