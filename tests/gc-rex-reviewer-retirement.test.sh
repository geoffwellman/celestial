# shellcheck shell=bash
# Exercise the real retirement policy and GC integration. Only external Rex,
# GitHub and inbox boundaries are fixtures; native history, /proc generations,
# descendants, receipts, verdicts and registry updates are real private files.
source "$CEL_ROOT/lib/common.sh"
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

# Only an APPROVED round of the current head ends a reviewer's job: once its
# PR is merged or closed, that reviewer retires with its evidence kept.
test_gc_rex_completed_exact_head_approved_rounds_retire_and_preserve_evidence() {
  local state
  for state in MERGED CLOSED; do
    _rr_fixture
    _rr_set ".prState=\"$state\""
    # one of the two also proves a stop record carrying nulls still retires
    if [ "$state" = CLOSED ]; then _rr_set '.stoppedNulls=true'; fi
    local rounds; rounds="$(jq '."widget#71".verdict="approved"' "$RR_WS/.cel/solo-reviews.json")"
    printf '%s\n' "$rounds" > "$RR_WS/.cel/solo-reviews.json"
    RR_VERDICT_BEFORE="$(sha256sum "$RR_WS/.cel/solo-reviews.json")"
    _rr_gc
    _rr_exited || return
    [ ! -e "$RR_RECEIPT" ] || return 1
    assert_eq "$(reviewers_rows | jq length)" 0 || return
    assert_eq "$(_rr_closed)" 1 || return
    assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
    _rr_preserved || return
    jq -se 'map(.type) as $events | ($events|index("inbox-stopped"))!=null and ($events|index("sdk-shutdown"))!=null and ($events|index("inbox-stopped"))<($events|index("sdk-shutdown"))' "$RR_T/producer-events.jsonl" >/dev/null || return
    assert_eq "$(jq -r '.nativeLiveAtKill // false' "$RR_T/boundary.json")" false || return
    # Mailbox queries must bind the exact alias and receipt's workspace.
    jq -se --arg a "$RR_ALIAS" 'any(.[]; .cmd=="cel" and (.args|index($a))!=null and (.args|index("--all-workspaces"))!=null and (.args|index("bundle"))!=null)' "$RR_T/calls.jsonl" >/dev/null || return
    # A GitHub repo's PR is read from GitHub, by the declared url's slug.
    jq -se 'any(.[]; .cmd=="gh" and (.args|index("acme/widget"))!=null) and all(.[]; .cmd!="cel" or .args[0]!="pr")' "$RR_T/calls.jsonl" >/dev/null || return
    jq -se '
      [to_entries[] | select(.value.cmd=="rex" and (.value.args|index("kill"))!=null)] as $close |
      ($close|length)==1 and
      ($close[0].value.args|index("--autostart=false"))!=null and
      ($close[0].value.args|index("widget-review"))!=null and
      any(to_entries[]; .key>$close[0].key and .value.cmd=="rex" and (.value.args|index("ls"))!=null)
    ' "$RR_T/calls.jsonl" >/dev/null || return
    _rr_cleanup
  done
}

# A reviewer opened as a WINDOW in its product agent's session retires by
# closing that window only: the same native handshake and evidence, every
# Rex call scoped to its window, and the session - the product agent's - is
# never killed. Its completion proof says a window went, not the session.
test_gc_rex_window_scoped_reviewer_retires_only_its_window() {
  export RR_WINDOW=1
  _rr_fixture
  _rr_set '.windowScope=true'
  _rr_gc
  _rr_exited || return
  [ ! -e "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  _rr_preserved || return
  assert_eq "$(jq -r '.sessionKilled // false' "$RR_T/boundary.json")" false || return
  assert_eq "$(jq -r '.windowAbsent // false' "$RR_T/boundary.json")" true || return
  assert_eq "$(jq -r '.nativeLiveAtKill // false' "$RR_T/boundary.json")" false || return
  # calls.jsonl logs argv as given, --autostart=false first
  jq -se '
    def a: .args - ["--autostart=false"];
    [to_entries[] | select(.value.cmd=="rex" and (.value|a)[0:2]==["window","close"])] as $close |
    ($close|length)==1 and ($close[0].value|a)==["window","close","-s","widget-review","reviewer-window"] and
    ([.[] | select(.cmd=="rex" and (a|index("kill"))!=null)] | length)==0 and
    ([.[] | select(.cmd=="rex" and (a)[0]=="session")] | length)==0 and
    ([.[] | select(.cmd=="rex" and (a)[0]=="block")] | all(a | index("-w") != null)) and
    any(to_entries[]; .key>$close[0].key and .value.cmd=="rex" and (.value|a)[0:2]==["window","ls"])
  ' "$RR_T/calls.jsonl" >/dev/null || return
  jq -e '.container=="window" and .containerAbsent==true and .sessionAbsent==false' \
    "$CEL_REX_STATE"/retirements/*.retired.json >/dev/null || return
  unset RR_WINDOW
  _rr_cleanup
}

# A terminal the owner added to the reviewer's window makes it not only the
# reviewer's: protected, nothing closed. A receipt claiming a window without
# naming it is no identity at all.
test_gc_rex_window_scoped_reviewer_with_an_added_terminal_is_protected() {
  export RR_WINDOW=1
  _rr_fixture
  _rr_set '.windowScope=true | .extraBlock=true'
  _rr_gc
  _rr_kept || return
  assert_eq "$(jq -s '[.[] | select(.cmd=="rex" and (.args - ["--autostart=false"])[0:2]==["window","close"])] | length' "$RR_T/calls.jsonl")" 0 || return
  # it was the window proof that refused, not an unreachable fixture
  assert_eq "$(jq -s '[.[] | select(.cmd=="rex" and (.args - ["--autostart=false"])[0:2]==["window","inspect"])] | length > 0' "$RR_T/calls.jsonl")" true || return
  _rr_cleanup
  _rr_fixture
  _rr_set '.windowScope=true'
  _rr_receipt_set 'del(.rex_window)'
  _rr_gc
  kill -0 "$RR_PID" && [ -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(jq -s '[.[] | select(.cmd=="rex" and ((.args - ["--autostart=false"])[0]=="window" or (.args|index("kill"))!=null))] | length' "$RR_T/calls.jsonl")" 0 || return
  unset RR_WINDOW
  _rr_cleanup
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

# ONCE ITS PR IS MERGED OR CLOSED A REVIEWER IS RETIRABLE WHATEVER ITS
# ROUNDS: no push or re-review request can come. With no approved round of
# the final head - none at all, a changes round, an approval of an older
# head, a round another alias signed - the retirement rests on the ended PR:
# the prepared packet records its state and head as the forge gave them, and
# this reviewer's own last verdict when it has one. Every verdict on record
# stays as it was.
test_gc_rex_ended_pr_retires_its_reviewer_without_an_approved_round() {
  local run state rounds last
  for run in MERGED:none:null CLOSED:none:null MERGED:changes:'"changes"' CLOSED:changes:'"changes"' MERGED:stale:'"approved"' MERGED:other:null; do
    IFS=: read -r state rounds last <<< "$run"
    _rr_fixture
    _rr_set ".prState=\"$state\""
    _rr_rounds "$rounds" || return
    _rr_gc
    _rr_exited || { echo "$run: not retired"; return 1; }
    [ ! -e "$RR_RECEIPT" ] || return 1
    assert_eq "$(reviewers_rows | jq length)" 0 || return
    assert_eq "$(_rr_closed)" 1 || return
    assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
    _rr_preserved || return
    jq -se --arg s "$state" --arg h "$RR_HEAD" --argjson last "$last" '
      [.[] | select(.stage=="prepared")] as $p | ($p|length)==1 and ($p[0].round |
        .kind=="pull_request_ended" and .state==$s and .headRefOid==$h and (.lastVerdict.round.verdict // null)==$last)
      and any(.[]; .stage=="retired")' "$CEL_REX_STATE"/retirements/*.json >/dev/null || { echo "$run: no ended-PR proof"; return 1; }
    _rr_cleanup
  done
}

# `cel agent stop reviewer --dry-run` says so: eligible because its PR ended;
# then the real run retires it.
test_targeted_rex_reviewer_of_an_ended_pr_without_a_round_dry_runs_then_retires() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_rounds none || return
  local out rc=0
  out="$(_rr_target "$RR_WS" widget 71 1)" || rc=$?
  assert_eq "$rc $(printf '%s' "$out" | jq -r '[.status, .reason] | join(" ")')" '0 eligible pull_request_ended' || { echo "$out"; return 1; }
  _rr_kept || return
  rc=0; out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc $(printf '%s' "$out" | jq -r '[.status, .pane] | join(" ")')" "0 retired $RR_PANE" || { echo "$out"; return 1; }
  _rr_exited || return
  [ ! -e "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  _rr_preserved
}

# ...and every other protection holds for it: mail it has not read, a draft
# in its composer (on screen, or only in the runtime's memory), and its own
# verdict recorded after its last finished turn each keep it, touching nothing.
test_targeted_rex_reviewer_of_an_ended_pr_without_a_round_keeps_every_other_protection() {
  local run condition rounds reason
  for run in '.mail=1@none@pending_reviewer_mail' \
    '.capture|=sub("─\n\n─"; "─\nUnsent user draft\n─")@none@unsent_composer_draft' \
    '.editorDraft="Unsent in-memory draft"@none@composer_not_empty' \
    '.@late@native_stop_not_after_verdict'; do
    IFS=@ read -r condition rounds reason <<< "$run"
    _rr_fixture
    cel_agent_list() { _rr_agents; }
    _rr_set "$condition"
    _rr_rounds "$rounds" || return
    local out rc=0
    out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
    assert_eq "$rc $(printf '%s' "$out" | jq -r '[.status, .reason] | join(" ")')" "3 protected $reason" || { echo "$run: $out"; return 1; }
    _rr_kept || return
    _rr_cleanup
  done
}

# An open PR can still take a push or a re-review request, so its reviewer
# keeps running whatever its round - approved, changes or none at all. It is
# refused before any terminal, native handshake or inbox is touched.
test_gc_rex_open_pr_keeps_its_reviewer_untouched_whatever_its_round() {
  local verdict
  for verdict in approved changes none; do
    _rr_fixture
    _rr_set '.prState="OPEN"'
    if [ "$verdict" = none ]; then _rr_rounds none || return
    else
      local rounds; rounds="$(jq --arg v "$verdict" '."widget#71".verdict=$v' "$RR_WS/.cel/solo-reviews.json")"
      printf '%s\n' "$rounds" > "$RR_WS/.cel/solo-reviews.json"
      RR_VERDICT_BEFORE="$(sha256sum "$RR_WS/.cel/solo-reviews.json")"
    fi
    _rr_gc; _rr_kept || return
    ! grep -q 'retirement incomplete' "$RR_T/gc.out" || return 1
    assert_eq "$(jq -s '[.[] | select(.cmd=="rex" or .cmd=="cel")] | length' "$RR_T/calls.jsonl")" 0 || return
    [ ! -e "$RR_PROTOCOL_DIRECTORY/request.json" ] || return 1
    [ ! -e "$RR_T/producer-events.jsonl" ] || return 1
    _rr_cleanup
  done
}

# `cel agent stop reviewer` and `cel pr land` share one targeted path.
test_targeted_rex_reviewer_retirement_dry_run_then_retires() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  local out rc=0
  out="$(_rr_target "$RR_WS" widget 71 1)" || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(printf '%s' "$out" | jq -r .status)" eligible || return
  _rr_kept || return
  rc=0; out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(printf '%s' "$out" | jq -r '[.status, .pane] | join(" ")')" "retired $RR_PANE" || return
  _rr_exited || return
  [ ! -e "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  _rr_preserved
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
test_targeted_rex_reviewer_retirement_counts_a_tagged_cargo_target_as_one_cache_entry() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_cargo_target valid
  local out rc=0 packet
  out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r .status)" retired || return
  _rr_exited || return
  _rr_preserved || return
  packet="$(printf '%s' "$out" | jq -r .prepared)"
  assert_eq "$(jq -c '[.version, [.artifacts.entries[] | select(.kind == "cache")]]' "$packet")" \
    "[3,[{\"path\":\"rust/target\",\"kind\":\"cache\",\"bytes\":$((1536 * 1024 * 1024 + $(stat -c %s "$RR_CO/rust/target/CACHEDIR.TAG")))}]]" || return
  assert_eq "$(jq '[.artifacts.entries[] | select(.path | startswith("rust/target/"))] | length' "$packet")" 0 || return
  _rr_cleanup
}
test_targeted_rex_reviewer_retirement_inventories_an_untrusted_cargo_tag_and_refuses_past_the_cap() {
  local kind out rc
  for kind in bad symlink; do
    _rr_fixture
    cel_agent_list() { _rr_agents; }
    _rr_cargo_target "$kind"
    rc=0; out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
    [ "$rc" -ne 0 ] || { echo "$kind: retired"; return 1; }
    assert_eq "$(printf '%s' "$out" | jq -r .reason)" artifact_byte_inventory_too_large || { echo "$kind: $out"; return 1; }
    _rr_kept || return
    _rr_cleanup
  done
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
test_targeted_rex_reviewer_retirement_counts_a_locked_node_modules_as_one_cache_entry() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_node_modules with
  local out rc=0 packet
  out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 0 || { echo "$out"; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r .status)" retired || return
  _rr_exited || return
  _rr_preserved || return
  packet="$(printf '%s' "$out" | jq -r .prepared)"
  assert_eq "$(jq -c '[.version, [.artifacts.entries[] | select(.kind == "cache") | [.path, .bytes]]]' "$packet")" '[3,[["node_modules",25000]]]' || return
  _rr_cleanup
}
test_targeted_rex_reviewer_retirement_walks_a_node_modules_with_no_lockfile_and_refuses_past_the_cap() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_node_modules without
  local out rc=0
  out="$(_rr_target "$RR_WS" widget 71 1)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "the dry run said eligible: $out"; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r .reason)" artifact_inventory_too_large || { echo "$out"; return 1; }
  rc=0; out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "retired"; return 1; }
  assert_eq "$(printf '%s' "$out" | jq -r .reason)" artifact_inventory_too_large || { echo "$out"; return 1; }
  _rr_kept || return
  _rr_cleanup
}

test_targeted_rex_reviewer_retirement_refuses_open_absent_and_herdr_targets() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  local out rc=0
  _rr_set '.prState="OPEN"'
  out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 3 || return
  assert_eq "$(printf '%s' "$out" | jq -r '[.status, .reason] | join(" ")')" 'protected pull_request_open' || return
  rc=0; out="$(_rr_target "$RR_WS" widget 72 0)" || rc=$?
  assert_eq "$rc" 4 || return
  reviewers_write "$(reviewers_rows | jq 'map(.pane="window:pane" | .backend="herdr")')"
  cel_agent_list() { printf '%s' '{"result":{"agents":[{"pane_id":"window:pane","name":"widget-pr-71-review","agent_status":"idle","cwd":"/fixture","backend":"herdr"}]}}'; }
  rc=0; out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 4 || return
  assert_eq "$(printf '%s' "$out" | jq -r .reason)" herdr_reviewer_keeps_gc_path || return
  cel_agent_list() { return 1; }
  rc=0; out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 2 || return
  kill -0 "$RR_PID" && [ -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 0 || return
  _rr_preserved
}

# After its merge, `cel pr land` retires the PR's reviewer through the same
# proof; a reviewer that must be kept is reported, and the land still succeeds.
test_solo_land_retirement_uses_the_shared_proof_and_never_fails_the_land() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  local out rc=0
  _rr_set '.mail=1'
  out="$(_solo_land_retire_reviewer "$RR_WS" widget 71 2>&1)" || rc=$?
  assert_eq "$rc" 0 || return
  assert_contains "$out" 'kept the reviewer for widget#71: pending_reviewer_mail' || return
  _rr_kept || return
  _rr_set '.mail=0'
  rc=0; out="$(_solo_land_retire_reviewer "$RR_WS" widget 71 2>&1)" || rc=$?
  assert_eq "$rc" 0 || return
  assert_contains "$out" "retired the Rex reviewer for widget#71 (pane $RR_PANE)" || return
  _rr_exited || return
  [ ! -e "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  _rr_preserved
}

# `cel pr land` RUNS AS THE PRODUCT'S AGENT, and an agent reads only its own
# mail - so the count retirement asks of the reviewer's mailbox is the one
# exception the real `cel inbox count` makes: the agent owning the PR counts
# its reviewer's backlog (unread: kept, pending_reviewer_mail; read: retired),
# and moves no cursor doing it. Any other agent's land is refused that count,
# and the result names the command and why.
test_solo_land_as_the_product_agent_counts_its_reviewers_mail() {
  [ -x "${CEL_SUITE_RT_BIN:-}" ] || { echo "no built runtime"; return 1; }
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  local out rc=0
  # the fixture is not the suite's own root, so the inbox is this test's
  # box inbox (the suite's per-test XDG_DATA_HOME), not a scratch one
  export CEL_INBOX_DIR="$XDG_DATA_HOME/cel/inbox"; mkdir -p "$CEL_INBOX_DIR"
  out="$("$CEL_SUITE_RT_BIN" inbox send "$RR_ALIAS" "re-review the new head" --workspace bundle --from widget-orch:p1 2>&1)" || { echo "send: $out"; return 1; }
  out="$(RR_REAL_INBOX=1 CEL_ROLE=solo CEL_WORKSPACE="$RR_WS" CEL_INBOX_ME=widget-orch _solo_land_retire_reviewer "$RR_WS" widget 71 2>&1)" || rc=$?
  assert_eq "$rc" 0 || return
  assert_contains "$out" 'kept the reviewer for widget#71: pending_reviewer_mail' || return
  _rr_kept || { echo "not kept after the pending count"; return 1; }
  [ -z "$(find "$CEL_INBOX_DIR" -name '*.cursor')" ] || { echo "the count moved a cursor"; return 1; }
  # another agent's land is refused the count, and says so
  rc=0; out="$(RR_REAL_INBOX=1 CEL_ROLE=solo CEL_WORKSPACE="$RR_WS" CEL_INBOX_ME=other-orch _solo_land_retire_reviewer "$RR_WS" widget 71 2>&1)" || rc=$?
  assert_contains "$out" "reviewer retirement for widget#71 is incomplete: command_failed: cel inbox count: mailbox $RR_ALIAS is not this agent's (other-orch)" || return
  _rr_kept || { echo "not kept after the refused count"; return 1; }
  # the reviewer reads its own mail (as its launch: the read's parent carries
  # its marks, as the land's does): nothing pending, retired
  out="$(CEL_ROLE=reviewer CEL_INBOX_ME="$RR_ALIAS" bash -c '"$0" inbox read --workspace bundle; exit $?' "$CEL_SUITE_RT_BIN" 2>&1)" || { echo "read: $out"; return 1; }
  rc=0; out="$(RR_REAL_INBOX=1 CEL_ROLE=solo CEL_WORKSPACE="$RR_WS" CEL_INBOX_ME=widget-orch _solo_land_retire_reviewer "$RR_WS" widget 71 2>&1)" || rc=$?
  assert_eq "$rc" 0 || return
  assert_contains "$out" "retired the Rex reviewer for widget#71 (pane $RR_PANE)" || return
  _rr_exited || return
  _rr_preserved
}

# A REFUSAL THAT DOES NOT CLEAR IS SAID, ONCE. Every tick retries a reviewer
# whose retirement came back unknown and counts the attempt; at the Nth
# attempt its product agent hears about it - once - naming the reviewer and
# the reason. A retirement that then goes through clears the count.
_rr_unknown_footer() { _rr_set '.capture="Review complete.\n────────────────────\n\n────────────────────\n/elsewhere (main)\n1.0%/200k (auto)  fixture-model\n"'; }
_rr_key() { printf '%s' "$RR_PANE $RR_ALIAS widget#71"; }
_rr_attempts() { jq -r --arg k "$(_rr_key)" '.[$k].attempts // 0' "$CEL_GC_RETIRE_STATE" 2>/dev/null || printf 0; }
test_gc_rex_unknown_retirement_is_counted_and_reported_once_to_its_product() {
  _rr_fixture
  export CEL_GC_RETIRE_ALERT_ATTEMPTS=3
  cmd_inbox() { printf '%s\n' "$*" >> "$RR_T/mail"; }
  _rr_unknown_footer
  local tick
  for tick in 1 2; do
    _rr_gc; _rr_kept || return
    assert_contains "$(cat "$RR_T/gc.out")" 'retirement incomplete for widget#71: unknown_pi_footer' || return
    assert_eq "$(_rr_attempts)" "$tick" || return
    [ ! -s "$RR_T/mail" ] || return 1
  done
  _rr_gc; _rr_kept || return
  assert_eq "$(_rr_attempts)" 3 || return
  assert_eq "$(grep -c . "$RR_T/mail")" 1 || return
  local mail; mail="$(cat "$RR_T/mail")"
  assert_contains "$mail" "send widget-orch " || return
  assert_contains "$mail" "$RR_ALIAS" || return
  assert_contains "$mail" 'widget#71' || return
  assert_contains "$mail" 'unknown_pi_footer' || return
  assert_contains "$mail" '--workspace bundle' || return
  assert_contains "$mail" "--fp gc-reviewer-retire-$RR_ALIAS" || return
  _rr_gc; _rr_kept || return
  assert_eq "$(_rr_attempts)" 4 || return
  assert_eq "$(grep -c . "$RR_T/mail")" 1 || return
  # the cause fixed, the next tick retires it and the count goes with it
  jq --arg c "$RR_CO" '.capture=("Review complete.\n────────────────────\n\n────────────────────\n"+$c+" (review-widget)\n23.4%/200k (auto)  fixture-model\n")' "$RR_T/boundary.json" > "$RR_T/boundary.next" && mv "$RR_T/boundary.next" "$RR_T/boundary.json"
  _rr_gc
  _rr_exited || return
  assert_eq "$(jq -r --arg k "$(_rr_key)" 'has($k)' "$CEL_GC_RETIRE_STATE")" false || return
  unset CEL_GC_RETIRE_ALERT_ATTEMPTS
  _rr_cleanup
}

# A day after the first failed attempt is enough, however few ticks ran; a
# report that did not go out was not made, and the next tick sends it.
test_gc_rex_unknown_retirement_is_reported_after_a_day_and_a_failed_send_retries() {
  _rr_fixture
  _rr_unknown_footer
  jq -n --arg k "$(_rr_key)" --arg p "$RR_PANE" --arg a "$RR_ALIAS" --argjson t "$(( $(date +%s) - 90000 ))" \
    '{($k):{pane:$p, agent:$a, repo:"widget", pr:"71", since:$t, attempts:1, reason:"unknown_pi_footer", reported:false}}' > "$CEL_GC_RETIRE_STATE"
  cmd_inbox() { printf '%s\n' "$*" >> "$RR_T/mail"; return 1; }
  _rr_gc; _rr_kept || return
  assert_eq "$(grep -c . "$RR_T/mail")" 1 || return
  assert_eq "$(jq -r --arg k "$(_rr_key)" '.[$k].reported' "$CEL_GC_RETIRE_STATE")" false || return
  cmd_inbox() { printf '%s\n' "$*" >> "$RR_T/mail"; }
  _rr_gc; _rr_kept || return
  assert_eq "$(grep -c . "$RR_T/mail")" 2 || return
  assert_eq "$(jq -r --arg k "$(_rr_key)" '.[$k].reported' "$CEL_GC_RETIRE_STATE")" true || return
  _rr_gc; _rr_kept || return
  assert_eq "$(grep -c . "$RR_T/mail")" 2 || return
  _rr_cleanup
}

# A protected reviewer is waiting on something real (mail owed, a turn under
# way) that gc retires it after: that is no failed attempt, and it ends a run
# of them. A dry run counts nothing.
test_gc_rex_protected_or_dry_retirement_is_not_a_failed_attempt() {
  _rr_fixture
  cmd_inbox() { printf '%s\n' "$*" >> "$RR_T/mail"; }
  local footer; footer="$(jq -c .capture "$RR_T/boundary.json")"
  _rr_unknown_footer
  _rr_gc 1; _rr_kept || return
  assert_eq "$(_rr_attempts)" 0 || return
  _rr_gc; assert_eq "$(_rr_attempts)" 1 || return
  # its own footer back, but mail owed: protected
  _rr_set ".capture=$footer | .mail=1"
  _rr_gc; _rr_kept || return
  assert_eq "$(_rr_attempts)" 0 || return
  [ ! -s "$RR_T/mail" ] || return 1
  _rr_cleanup
}

# A PROTECTED REVIEWER IS NEVER SILENT. gc names why it kept it - in its log,
# in its summary line, and in the state cel doctor reads - so a reason that
# never clears (a reviewer kept for good) is seen. `cel pr land`'s protected
# attempt records its reason the same way.
test_gc_rex_protected_retirement_reports_its_reason_in_summary_and_doctor() {
  _rr_fixture
  cmd_inbox() { printf '%s\n' "$*" >> "$RR_T/mail"; }
  _rr_set '.mail=1'
  local out
  _rr_gc; _rr_kept || return
  assert_contains "$(cat "$RR_T/gc.out")" "kept the native reviewer for widget#71: pending_reviewer_mail" || return
  assert_contains "$(cat "$RR_T/gc.out")" ', 1 reviewer kept (widget#71: pending_reviewer_mail)' || return
  assert_eq "$(jq -r --arg k "$(_rr_key)" '.[$k] | [.status, .reason] | join(" ")' "$CEL_GC_RETIRE_STATE")" 'protected pending_reviewer_mail' || return
  assert_eq "$(_rr_attempts)" 0 || return
  out="$(_rr_doctor)"
  assert_contains "$out" "Rex reviewer $RR_ALIAS for widget#71 kept since" || return
  assert_contains "$out" 'pending_reviewer_mail' || return
  [ ! -s "$RR_T/mail" ] || return 1
  # land's protected attempt keeps its reason too
  rm -f "$CEL_GC_RETIRE_STATE"
  cel_agent_list() { _rr_agents; }
  _solo_land_retire_reviewer "$RR_WS" widget 71 >/dev/null 2>&1
  assert_eq "$(jq -r --arg k "$(_rr_key)" '.[$k].reason' "$CEL_GC_RETIRE_STATE")" pending_reviewer_mail || return
  # retired: nothing left to report
  _rr_set '.mail=0'
  _rr_gc; _rr_exited || return
  ! _rr_doctor | grep -q 'Rex reviewer' || return 1
  _rr_cleanup
}

# `cel pr land`'s own attempt is the first of the count gc carries on, and
# its warning says what gc will do - retry every tick, and tell the product.
test_solo_land_unknown_retirement_starts_the_count_gc_continues() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  cmd_inbox() { printf '%s\n' "$*" >> "$RR_T/mail"; }
  _rr_unknown_footer
  local out rc=0
  out="$(_solo_land_retire_reviewer "$RR_WS" widget 71 2>&1)" || rc=$?
  assert_eq "$rc" 0 || return
  assert_contains "$out" 'reviewer retirement for widget#71 is incomplete: unknown_pi_footer - `cel gc` retries it every tick and tells widget-orch if it keeps failing' || return
  assert_eq "$(_rr_attempts)" 1 || return
  _rr_gc; _rr_kept || return
  assert_eq "$(_rr_attempts)" 2 || return
  _rr_cleanup
}

# An unknown answer before the retirement ran - here the roster cannot be
# read, so neither pane nor alias is known - is counted by the same note, so
# land's "tells widget-orch if it keeps failing" holds; the retirement that
# later goes through ends that count too.
test_solo_land_early_unknown_retirement_is_counted_and_reported() {
  _rr_fixture
  export CEL_GC_RETIRE_ALERT_ATTEMPTS=2
  cmd_inbox() { printf '%s\n' "$*" >> "$RR_T/mail"; }
  cel_agent_list() { return 1; }
  local out rc=0 k="- - widget#71"
  out="$(_solo_land_retire_reviewer "$RR_WS" widget 71 2>&1)" || rc=$?
  assert_eq "$rc" 0 || return
  assert_contains "$out" 'native_inventory_unreadable - `cel gc` retries it every tick and tells widget-orch if it keeps failing' || return
  assert_eq "$(jq -r --arg k "$k" '.[$k].attempts' "$CEL_GC_RETIRE_STATE")" 1 || return
  [ ! -s "$RR_T/mail" ] || return 1
  _solo_land_retire_reviewer "$RR_WS" widget 71 >/dev/null 2>&1
  assert_eq "$(jq -r --arg k "$k" '.[$k].attempts' "$CEL_GC_RETIRE_STATE")" 2 || return
  assert_eq "$(grep -c . "$RR_T/mail")" 1 || return
  assert_contains "$(cat "$RR_T/mail")" 'send widget-orch ' || return
  assert_contains "$(cat "$RR_T/mail")" 'native_inventory_unreadable' || return
  cel_agent_list() { _rr_agents; }
  out="$(_solo_land_retire_reviewer "$RR_WS" widget 71 2>&1)" || return
  assert_contains "$out" "retired the Rex reviewer for widget#71" || return
  assert_eq "$(jq -c . "$CEL_GC_RETIRE_STATE")" '{}' || return
  unset CEL_GC_RETIRE_ALERT_ATTEMPTS
  _rr_cleanup
}

# A count belongs to one reviewer: pane, alias and PR. A reviewer that went
# some other way (on neither registry nor roster) loses its entry at the next
# gc pass, and a pane id that now carries another reviewer does not inherit
# the old one's count or its `reported` (the note alone: cel-gc retire.rs,
# a_pane_carrying_another_reviewer_starts_afresh).
test_gc_retire_counts_are_pruned_and_reset_with_the_reviewer() {
  _rr_fixture
  cmd_inbox() { printf '%s\n' "$*" >> "$RR_T/mail"; }
  jq -n --arg p "$RR_PANE" '{
      "rex/gone/terminal widget-pr-9-review widget#9": {pane:"rex/gone/terminal", agent:"widget-pr-9-review", repo:"widget", pr:"9", since:1, attempts:9, reason:"x", reported:true},
      "- - widget#9": {pane:"-", agent:"", repo:"widget", pr:"9", since:1, attempts:2, reason:"x", reported:false},
      ($p + " widget-pr-70-review widget#70"): {pane:$p, agent:"widget-pr-70-review", repo:"widget", pr:"70", since:1, attempts:9, reason:"x", reported:true},
      ($p + " widget#71"): {agent:"widget-pr-71-review", since:1, attempts:9, reason:"x", reported:true}
    }' > "$CEL_GC_RETIRE_STATE"
  _rr_unknown_footer
  _rr_gc; _rr_kept || return
  assert_eq "$(jq -c 'keys' "$CEL_GC_RETIRE_STATE")" "$(jq -nc --arg k "$(_rr_key)" '[$k]')" || return
  assert_eq "$(_rr_attempts)" 1 || return
  assert_eq "$(jq -r --arg k "$(_rr_key)" '.[$k].reported' "$CEL_GC_RETIRE_STATE")" false || return
  [ ! -s "$RR_T/mail" ] || return 1
  _rr_cleanup
}

# An empty roster is no proof that a reviewer is gone (Rex restarting, a
# roster read mid-relaunch): the pass keeps every count, so a 24h clock is
# not reset. A roster that does list agents prunes as before.
test_gc_retire_prune_skips_an_empty_roster() {
  _rr_fixture
  reviewers_write '[]'
  jq -n '{"rex/gone/terminal widget-pr-9-review widget#9": {pane:"rex/gone/terminal", agent:"widget-pr-9-review", repo:"widget", pr:"9", since:1, attempts:3, reason:"x", reported:false}}' > "$CEL_GC_RETIRE_STATE"
  _rr_gc 0 '{"result":{"agents":[]}}' 2>/dev/null
  assert_eq "$(jq 'keys | length' "$CEL_GC_RETIRE_STATE")" 1 || return
  _rr_gc 0 '{"result":{"agents":[{"pane_id":"w:1","name":"widget-orch","agent_status":"idle","cwd":"/nowhere"}]}}' 2>/dev/null
  assert_eq "$(jq 'keys | length' "$CEL_GC_RETIRE_STATE")" 0 || return
  _rr_cleanup
}

test_gc_rex_active_pending_tools_and_later_user_work_keep_registry() {
  local mode
  for mode in active pendingtools lateuser background; do
    _rr_fixture; _rr_native "$mode"
    _rr_gc; _rr_kept || return
    _rr_cleanup
  done
}

test_gc_rex_pending_mail_and_boundary_unknowns_keep_registry() {
  local condition
  for condition in '.mail=1' '.mailFailure=true' '.ghFailure=true' '.ghMalformed=true' '.inspectFailure=true' '.incompleteCapture=true'; do
    _rr_fixture; _rr_set "$condition"
    _rr_gc; _rr_kept || return
    _rr_cleanup
  done
}

# The head moving under a retirement in flight is protected; a merged PR's
# final head this reviewer never approved is not (it retires on the ended PR).
test_gc_rex_changed_head_identity_native_and_user_terminal_are_protected() {
  local condition
  for condition in '.foreignPid=1' '.extraBlock=true' '.extraWindow=true' '.capture="Unsent user draft"' '.changeHead=true' '.changeIdentity=true' '.changeNative=true'; do
    _rr_fixture; _rr_set "$condition"
    _rr_gc; _rr_kept || return
    _rr_cleanup
  done
}

test_gc_rex_malformed_native_and_pid_reuse_keep_registry() {
  local condition
  for condition in malformed nativeabsent reusedpid working unsupported unsafemode symlink; do
    _rr_fixture
    case "$condition" in
      malformed) printf '{"type":' >> "$RR_NATIVE" ;;
      nativeabsent) rm "$RR_NATIVE" ;;
      reusedpid) _rr_receipt_set '.pid_start="0"' ;;
      working) _rr_receipt_set '.agent_status="working"'; RR_STATUS=working ;;
      unsupported) _rr_receipt_set '.agent="unknown-runtime"' ;;
      unsafemode) chmod 666 "$RR_RECEIPT" ;;
      symlink) mv "$RR_RECEIPT" "$RR_T/retained-receipt.json"; ln -s "$RR_T/retained-receipt.json" "$RR_RECEIPT" ;;
    esac
    _rr_gc; _rr_kept || return
    _rr_cleanup
  done
}

# A REVIEWER LAUNCHED UNDER UMASK 002 left its evidence group-writable: its
# .cel/reviews/pr-<n> directory, and the native session Pi created (0664),
# which retire.mjs refuses (unsafe_evidence_permissions) - every sweep, for
# good. gc tightens them first - each one this user's, no symlink in its path,
# under the workspace's .cel/reviews or the launch's own Pi sessions - says
# so, and the unchanged check then retires the reviewer.
test_gc_rex_group_writable_evidence_is_tightened_then_retired() {
  _rr_fixture
  chmod 775 "$RR_WS/.cel/reviews" "$RR_WS/.cel/reviews/pr-71" "$(dirname "$RR_NATIVE")"
  chmod 664 "$RR_WS/.cel/reviews/pr-71/role-reviewer.md" "$RR_NATIVE"
  _rr_gc 1
  assert_contains "$(cat "$RR_T/gc.out")" unsafe_evidence_permissions || return
  assert_eq "$(stat -c %a "$RR_NATIVE")" 664 || { echo "a dry run changed a mode"; return 1; }
  _rr_gc
  _rr_exited || return
  [ ! -e "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(stat -c %a "$RR_WS/.cel/reviews")" 700 || return
  assert_eq "$(stat -c %a "$RR_WS/.cel/reviews/pr-71")" 700 || return
  assert_eq "$(stat -c %a "$RR_WS/.cel/reviews/pr-71/role-reviewer.md")" 600 || return
  assert_eq "$(stat -c %a "$(dirname "$RR_NATIVE")")" 700 || return
  assert_eq "$(stat -c %a "$RR_NATIVE")" 600 || return
  assert_contains "$(cat "$RR_T/gc.out")" "tightened review evidence $RR_WS/.cel/reviews/pr-71 from 0775 to 0700" || return
  assert_contains "$(cat "$RR_T/gc.out")" "tightened review evidence $RR_NATIVE from 0664 to 0600" || return
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  _rr_preserved
}
# ...and so is the Pi task metadata in its checkout (<checkout>/.pi/tasks),
# which retire.mjs reads with the same mask: an old reviewer's settled 0664
# task is tightened and the reviewer retires.
test_gc_rex_group_writable_task_metadata_is_tightened_then_retired() {
  _rr_fixture
  local tasks="$RR_CO/.pi/tasks/aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee-$RR_PID"
  mkdir -p "$tasks"
  jq -n --arg cwd "$RR_CO" --arg output "$tasks/job.output" \
    '{id:"job",command:"true",status:"completed",outputPath:$output,cwd:$cwd,startTime:1767225600000,endTime:1767225670000,notified:true,notifyOnCompletion:true,triggerOnCompletion:false}' > "$tasks/job.json"
  chmod 775 "$RR_CO/.pi" "$RR_CO/.pi/tasks" "$tasks"; chmod 664 "$tasks/job.json"
  _rr_gc 1
  assert_contains "$(cat "$RR_T/gc.out")" unsafe_evidence_permissions || return
  _rr_gc
  _rr_exited || return
  [ ! -e "$RR_RECEIPT" ] || return 1
  assert_eq "$(stat -c %a "$RR_CO/.pi/tasks") $(stat -c %a "$tasks") $(stat -c %a "$tasks/job.json") $(stat -c %a "$RR_CO/.pi")" "700 700 600 775" || return
  assert_contains "$(cat "$RR_T/gc.out")" "tightened review evidence $tasks/job.json from 0664 to 0600" || return
  _rr_preserved
}
# ...but never through a symlink: a symlinked native session (or one in a
# symlinked session directory) keeps its mode and the reviewer still refuses.
test_gc_rex_symlinked_group_writable_evidence_is_left_and_still_refuses() {
  local condition kept
  for condition in file directory; do
    _rr_fixture
    mkdir -p "$RR_T/elsewhere"
    if [ "$condition" = file ]; then
      mv "$RR_NATIVE" "$RR_T/elsewhere/native.jsonl"; ln -s "$RR_T/elsewhere/native.jsonl" "$RR_NATIVE"
      kept="$RR_T/elsewhere/native.jsonl"
    else
      mv "$(dirname "$RR_NATIVE")" "$RR_T/elsewhere/widget"; ln -s "$RR_T/elsewhere/widget" "$(dirname "$RR_NATIVE")"
      kept="$RR_T/elsewhere/widget/native.jsonl"
    fi
    chmod 664 "$kept"
    _rr_gc; _rr_kept || return
    assert_eq "$(stat -c %a "$kept")" 664 || { echo "$condition: a symlinked native session was changed"; return 1; }
    assert_contains "$(cat "$RR_T/gc.out")" symlinked_evidence_path || return
    _rr_cleanup
  done
}

test_gc_rex_real_descendant_job_vetoes_close() {
  export RR_JOB=1
  _rr_fixture
  _rr_gc; _rr_kept
}

test_gc_rex_unsettled_durable_background_tasks_keep_registry() {
  local status
  for status in running completed failed killed; do
    _rr_fixture
    local tasks="$RR_CO/.pi/tasks/aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee-$RR_PID"
    mkdir -p "$tasks"
    jq -n --arg status "$status" --arg cwd "$RR_CO" --arg output "$tasks/job.output" \
      '{id:"job",command:"true",status:$status,outputPath:$output,cwd:$cwd,startTime:1767225600000,endTime:1767225670000,notified:false,notifyOnCompletion:true,triggerOnCompletion:false}' > "$tasks/job.json"
    _rr_gc; _rr_kept || return
    _rr_cleanup
  done
}

test_gc_rex_failed_close_and_surviving_process_never_drop_registry() {
  local condition
  for condition in '.closeFailure=true' '.processSurvives=true' '.listFailure=true'; do
    _rr_fixture; _rr_set "$condition"
    _rr_gc
    [ -f "$RR_RECEIPT" ] || return 1
    assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
    assert_eq "$(_rr_closed)" 0 || return
    _rr_preserved || return
    if [ "$condition" = '.processSurvives=true' ]; then
      kill -0 "$RR_PID" || return 1
      assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 0 || return
    else
      _rr_exited || return
    fi
    _rr_cleanup
  done
}

test_gc_rex_dry_run_keeps_runtime_receipt_registry_and_checkout() {
  _rr_fixture
  _rr_gc 1
  _rr_kept
}

# A repo on Forgejo (declared forge: forgejo) has its reviewer retired by the
# same proofs, its PR read from its own forge (`cel pr view`, as the
# workspace) - never from GitHub, where a mirror numbers other PRs the same.
test_gc_rex_forgejo_repo_reviewer_retires_from_its_forge() {
  local state
  export RR_FORGE=forgejo
  for state in MERGED CLOSED; do
    _rr_fixture
    _rr_set ".prState=\"$state\""
    _rr_gc
    _rr_exited || return
    [ ! -e "$RR_RECEIPT" ] || return 1
    assert_eq "$(reviewers_rows | jq length)" 0 || return
    assert_eq "$(_rr_closed)" 1 || return
    assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
    _rr_preserved || return
    assert_eq "$(jq -s '[.[] | select(.cmd=="gh")] | length' "$RR_T/calls.jsonl")" 0 || return
    jq -se 'any(.[]; .cmd=="cel" and .args==["pr","view","widget#71","--json","--workspace","bundle"])' "$RR_T/calls.jsonl" >/dev/null || return
    # the proof packet keeps the forge's answer in the round's own words
    jq -se --arg h "$RR_HEAD" --arg s "$state" 'any(.[]; .stage=="prepared" and .remote==({state:$s,headRefOid:$h,headRefName:"review-widget"}))' \
      "$CEL_REX_STATE"/retirements/*.json >/dev/null || return
    _rr_cleanup
  done
  unset RR_FORGE
}

# Fail-closed as on GitHub: an open PR, an unreadable forge, or an answer for
# another repository or PR keeps the reviewer, before any inbox is asked.
test_gc_rex_forgejo_open_or_unproven_pr_keeps_the_reviewer() {
  local condition reason
  export RR_FORGE=forgejo
  for condition in '.prState="OPEN"|' '.forgeFailure=true|forge_unavailable' \
    '.forgeUrl="http://forgejo.example/other/widget/pulls/71"|unknown_remote_pr' '.forgeNumber=72|unknown_remote_pr'; do
    reason="${condition#*|}"
    _rr_fixture; _rr_set "${condition%%|*}"
    _rr_gc; _rr_kept || return
    if [ -n "$reason" ]; then assert_contains "$(cat "$RR_T/gc.out")" "retirement incomplete for widget#71: $reason" || return
    else ! grep -q 'retirement incomplete' "$RR_T/gc.out" || return 1; fi
    assert_eq "$(jq -s '[.[] | select(.cmd=="gh" or (.cmd=="cel" and .args[0]!="pr"))] | length' "$RR_T/calls.jsonl")" 0 || return
    _rr_cleanup
  done
  unset RR_FORGE
}

# A repo whose forge cannot be resolved has no slug, and a slug or forge that
# is not exactly owner/name on github or forgejo is refused before anything
# is asked of a forge, Rex or the inbox.
test_gc_rex_unresolved_or_malformed_forge_slug_is_refused() {
  _rr_fixture
  printf 'name: bundle\nrepos:\n  - name: widget\n    url: git@forgejo-alias:acme/widget.git\n    forge: forgejo\n' > "$RR_WS/workspace.yaml"
  _rr_gc; _rr_kept || return
  assert_contains "$(cat "$RR_T/gc.out")" "retirement incomplete for widget#71: invalid_workspace_arguments" || return
  local args out rc
  for args in 'acme/widget/x|forgejo' 'forgejo.example/acme/widget|forgejo' '|forgejo' 'acme widget|forgejo' 'acme/widget|' 'acme/widget|gitlab'; do
    rc=0; out="$("$RR_NODE" "$CEL_ROOT/tools/reviewers/retire.mjs" widget 71 "$RR_PANE" "$RR_ALIAS" 1 "$RR_RECEIPT" bundle "${args%%|*}" '' '' "$RR_WS/repos/widget" "$GH" "$PATH" "${args#*|}")" || rc=$?
    assert_eq "$rc $(printf '%s' "$out" | jq -r '[.status, .reason] | join(" ")')" "2 unknown invalid_workspace_arguments" || { echo "$args: $out"; return 1; }
  done
  assert_eq "$(jq -s '[.[] | select(.cmd=="gh" or .cmd=="cel" or .cmd=="rex")] | length' "$RR_T/calls.jsonl")" 0 || return
  _rr_preserved
}

# A pane off the roster whose PID generation exited, with no retirement proof
# of ours, is a stale row: only the row goes. Receipt, checkout, verdict and
# native log stay, and nothing is closed.
test_gc_gone_rex_row_is_dropped_but_its_evidence_is_kept() {
  _rr_fixture
  kill "$RR_PID"; wait "$RR_PID" 2>/dev/null || true
  _rr_gc 1 '{"result":{"agents":[]}}'
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  _rr_gc 0 '{"result":{"agents":[]}}'
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  [ -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  assert_eq "$(jq -s '[.[] | select(.cmd=="rex" or .cmd=="gh")] | length' "$RR_T/calls.jsonl")" 0 || return
  _rr_preserved
}

# Absent from one roster read is not gone: a live generation keeps its row.
test_gc_rex_row_with_a_live_generation_is_kept_when_its_pane_is_unlisted() {
  _rr_fixture
  _rr_set '.prState="OPEN"'
  _rr_gc 0 '{"result":{"agents":[]}}'
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  kill -0 "$RR_PID" && [ -f "$RR_RECEIPT" ] || return 1
  _rr_preserved
}

# `cel agent stop reviewer widget#71 --workspace bundle [args]` as the command
# runs (its refusals exit): its JSON in stop.out, what it says in stop.err.
_rr_stop() { CEL_BRIDGE_TEST_STUBS="$(_rr_stubs)" "$CEL_SUITE_RT_BIN" gc retire-reviewer widget#71 --workspace bundle "$@" > "$RR_T/stop.out" 2> "$RR_T/stop.err"; }
_rr_end_runtime() { kill "$RR_PID"; wait "$RR_PID" 2>/dev/null || true; }
_rr_no_roster() { cel_agent_list() { printf '%s\n' '{"result":{"agents":[]}}'; }; }

# A REVIEWER WHOSE RUNTIME ALREADY ENDED - here, with its Rex server - has
# nothing left to retire: its PID generation has exited and its terminal is
# gone. `cel agent stop reviewer` used to answer unknown
# (runtime_generation_exited) and keep the row that refused every relaunch
# for the PR; it reconciles it now: the row goes, the evidence stays.
test_stop_reviewer_reconciles_a_reviewer_whose_runtime_and_terminal_are_gone() {
  _rr_fixture
  _rr_no_roster
  _rr_end_runtime
  _rr_set '.sessionGone=true'
  local rc=0
  _rr_stop --dry-run || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(jq -r '[.status, .reason, .terminal] | join(" ")' "$RR_T/stop.out")" 'eligible runtime_already_ended gone' || return
  assert_contains "$(cat "$RR_T/stop.err")" 'would reconcile: runtime already ended' || return
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  rc=0; _rr_stop || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(jq -r '[.status, .reason, .pane] | join(" ")' "$RR_T/stop.out")" "reconciled runtime_already_ended $RR_PANE" || return
  assert_contains "$(cat "$RR_T/stop.err")" 'reconciled: runtime already ended' || return
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  [ -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  # nothing was closed, and its forge was not asked: there was nothing to retire
  assert_eq "$(jq -s '[.[] | select((.cmd == "rex" and (.args | index("kill"))) or .cmd == "gh")] | length' "$RR_T/calls.jsonl")" 0 || return
  _rr_preserved
}

# A REVIEWER THAT DIED WITH THE BOX: its PID generation exited, and the
# terminal a restarted Rex server restored in its place is still shown -
# holding only the finished program (Rex omits child and foreground and
# records the last exit). `cel agent stop reviewer` (`cel gc
# retire-reviewer`) answered unknown (runtime_generation_exited) and kept the
# row that refused every relaunch; it reconciles it now, its PR still open:
# only the row goes, the receipt, native session and verdict stay, nothing is
# closed, its forge is not asked, and the reconcile is recorded beside the
# retirement proofs.
test_stop_reviewer_reconciles_a_reviewer_whose_runtime_died_with_its_terminal_still_shown() {
  export RR_WINDOW=1
  _rr_fixture
  _rr_set '.windowScope=true | .prState="OPEN"'
  _rr_no_roster
  _rr_end_runtime
  local rc=0 record
  _rr_stop --dry-run || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_eq "$(jq -r '[.status, .reason, .terminal] | join(" ")' "$RR_T/stop.out")" 'eligible runtime_already_ended finished 0' || return
  assert_contains "$(cat "$RR_T/stop.err")" 'would reconcile: runtime already ended' || return
  assert_contains "$(cat "$RR_T/stop.err")" 'its terminal shows only its finished program (exit 0)' || return
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  ! compgen -G "$CEL_REX_STATE/retirements/*" >/dev/null || { echo 'a dry run recorded a reconcile'; return 1; }
  rc=0; _rr_stop || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_eq "$(jq -r '[.status, .reason, .terminal, .pane] | join(" ")' "$RR_T/stop.out")" "reconciled runtime_already_ended finished 0 $RR_PANE" || return
  assert_contains "$(cat "$RR_T/stop.err")" 'reconciled: runtime already ended' || return
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  [ -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  record="$(jq -r .evidence "$RR_T/stop.out")"
  assert_eq "$record" "$CEL_REX_STATE/retirements/reconciled/$RR_ALIAS-$RR_PID-$RR_PID_START.json" || return
  jq -e --arg n "$RR_NATIVE" --arg h "${RR_NATIVE_BEFORE%% *}" --argjson pid "$RR_PID" \
    '.stage == "reconciled" and .reason == "runtime_already_ended" and .terminal == "finished 0" and .pr == "71"
     and .receipt.identity.pid == $pid and .native.path == $n and .native.sha256 == $h' "$record" >/dev/null || { cat "$record"; return 1; }
  # nothing closed or killed, its forge never asked
  assert_eq "$(jq -s '[.[] | select((.cmd == "rex" and ((.args | index("kill")) or (.args | index("close")))) or .cmd == "gh")] | length' "$RR_T/calls.jsonl")" 0 || return
  _rr_preserved || return
  unset RR_WINDOW
}

# A REVIEWER WHOSE TERMINAL A REX RESTART RESTORED AS A SHELL: its runtime
# ended with the server, and the restarted server shows its terminal running
# a fresh login shell (last exit null, child and foreground that same shell,
# as seen on the box). `cel agent stop reviewer` reconciles it, recording
# `terminal: restored-shell`. That shell with a program in front of it, or
# with a background job of its own, is not idle: the answer stays unknown and
# the row stays.
test_stop_reviewer_reconciles_a_reviewer_whose_terminal_rex_restored_as_a_shell() {
  export RR_WINDOW=1 CEL_REX_LOGIN_SHELL=zsh
  _rr_fixture
  _rr_set '.windowScope=true | .prState="OPEN"'
  _rr_no_roster
  _rr_end_runtime
  local idle job rc=0 i
  idle="$(env -u CEL_REX_RECORD sleep 300 >/dev/null 2>&1 & printf '%s' "$!")"
  job="$(env -u CEL_REX_RECORD /bin/sh -c 'sleep 300 & wait' >/dev/null 2>&1 & printf '%s' "$!")"
  for ((i = 0; i < 100; i++)); do [ -z "$(cat /proc/"$job"/task/*/children 2>/dev/null)" ] || break; sleep .05; done
  _rr_restored_shell_reconciles "$idle" "$job" || rc=$?
  { pkill -P "$job"; kill "$idle" "$job"; } 2>/dev/null || true
  unset RR_WINDOW CEL_REX_LOGIN_SHELL
  return "$rc"
}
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

# Everything else gets the answer it got before, and the row stays: a runtime
# that still runs (the answer of its PR; or, with Rex not answering, never a
# reconcile), and - its runtime ended - a terminal running something after
# it, a terminal whose exit Rex did not record, a Rex that does not answer,
# a receipt that cannot be read.
test_stop_reviewer_keeps_its_answer_while_the_runtime_lives_or_its_end_is_unproven() {
  _rr_fixture
  local rc=0 condition
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN" | .sessionGone=true'
  _rr_stop || rc=$?
  assert_eq "$rc" 3 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'protected pull_request_open' || return
  _rr_kept || return
  _rr_no_roster
  _rr_set '.prState="MERGED" | .sessionGone=false | .inspectFailure=true | .listFailure=true'
  rc=0; _rr_stop || rc=$?
  [ "$rc" != 0 ] || { cat "$RR_T/stop.out"; return 1; }
  [ "$(jq -r .status "$RR_T/stop.out")" != reconciled ] || return 1
  _rr_kept || return
  _rr_end_runtime
  for condition in '.replacementAfterExit=true' '.unknownLastExit=true' '.inspectFailure=true | .listFailure=true'; do
    _rr_set '.inspectFailure=false | .listFailure=false | .replacementAfterExit=false | .unknownLastExit=false'
    _rr_set "$condition"
    rc=0; _rr_stop || rc=$?
    assert_eq "$rc" 2 || { echo "$condition"; return 1; }
    assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'unknown runtime_generation_exited' || { echo "$condition"; return 1; }
    assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || { echo "$condition"; return 1; }
    ! grep -q reconcile "$RR_T/stop.err" || { echo "$condition"; return 1; }
  done
  _rr_set '.inspectFailure=false | .listFailure=false'
  printf 'not json\n' > "$RR_RECEIPT"
  rc=0; _rr_stop || rc=$?
  assert_eq "$rc" 2 || return
  [ "$(jq -r .status "$RR_T/stop.out")" = unknown ] || return 1
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  ! compgen -G "$CEL_REX_STATE/retirements/reconciled/*" >/dev/null || return 1
  _rr_preserved
}

# A process the dead runtime started that outlived it (a tool's job) still
# carries its launch: the row stays until that ends too, then it reconciles.
test_stop_reviewer_keeps_a_dead_reviewer_while_a_process_it_started_runs_on() {
  export RR_JOB=1
  _rr_fixture
  _rr_no_roster
  local job rc=0 i
  job="$(cat "$RR_T/job.pid")"
  kill -9 "$RR_PID"; wait "$RR_PID" 2>/dev/null || true
  kill -0 "$job" || return 1
  _rr_stop || rc=$?
  assert_eq "$rc" 2 || { kill "$job"; return 1; }
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'unknown runtime_generation_exited' || { kill "$job"; return 1; }
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || { kill "$job"; return 1; }
  kill "$job"
  for ((i = 0; i < 100; i++)); do [ -e "/proc/$job" ] || break; sleep .05; done
  rc=0; _rr_stop || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out"; return 1; }
  assert_eq "$(jq -r '[.status, .terminal] | join(" ")' "$RR_T/stop.out")" 'reconciled finished 0' || return
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  unset RR_JOB
  _rr_preserved
}

test_gc_rex_retirement_does_not_drop_a_concurrently_rebound_registry_row() {
  _rr_fixture
  _rr_set '.rebindRegistry=true'
  _rr_gc
  _rr_exited || return
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" rex/replacement/terminal || return
  _rr_preserved
}

# THE RACE BEHIND THAT TEST'S CI FLAKE. The native side publishes each
# response by rename, over the previous one (the exit answer replaces the
# inspect answer). A poll that opens the old file and re-checks the name after
# the rename must read again, not refuse the whole retirement with
# evidence_changed_during_read. A separate process replaces stale responses
# back to back while the handshake polls, then publishes the real answer.
test_rex_retirement_handshake_reads_through_a_response_replaced_mid_read() {
  local T; T="$(mktemp -d)"; chmod 700 "$T"
  local rc=0 out
  # A script file, not stdin: retire.mjs runs as a CLI when argv[1] is "-".
  cat > "$T/handshake.mjs" <<'NODE'
import fs from 'node:fs'; import path from 'node:path'; import {spawn} from 'node:child_process'; import {pathToFileURL} from 'node:url';
const [root, dir, node] = process.argv.slice(2);
const {nativeHandshake} = await import(pathToFileURL(path.join(root, 'tools/reviewers/retire.mjs')));
const receipt = path.join(dir, 'reviewer.json'), protocol = `${receipt}.retirement`;
fs.mkdirSync(protocol, {mode: 0o700});
const identity = {name: 'widget-pr-71-review', pid: 4242, pid_start: '7', agent_session: {value: '/native.jsonl'}};
const churner = spawn(node, ['--input-type=module', '-e', `
import fs from 'node:fs';
const [protocol, identity] = [process.argv[1], JSON.parse(process.argv[2])];
const response = protocol + '/response.json';
let n = 0;
const publish = value => { const t = response + '.' + (n++) + '.tmp'; fs.writeFileSync(t, JSON.stringify(value) + '\\n', {mode: 0o600}); fs.renameSync(t, response); };
const stale = {version: 1, type: 'cel-reviewer-retirement-response', phase: 'inspect', nonce: 'stale', pad: 'x'.repeat(60000)};
const until = Date.now() + 2500;
while (Date.now() < until) publish(stale);
const request = JSON.parse(fs.readFileSync(protocol + '/request.json', 'utf8'));
publish({version: 1, type: 'cel-reviewer-retirement-response', phase: request.phase, nonce: request.nonce,
  name: identity.name, pid: identity.pid, pid_start: identity.pid_start, native_session: identity.agent_session.value,
  observed_at: Date.now(), status: 'ready', reason: '', live_leaf: 'leaf', is_idle: true, sdk_pending: false,
  native_turn_active: false, inbox_owed: false, inbox_pending: false, inbox_waking: false, composer_empty: true, exit_committed: false});
`, protocol, JSON.stringify(identity)], {stdio: 'inherit'});
const exited = new Promise(resolve => churner.on('exit', resolve));
try {
  const {response} = await nativeHandshake(receipt, identity, 'inspect', 'the-nonce');
  console.log(`answered ${response.nonce}`);
} catch (error) { console.log(`refused ${error.message}`); }
await exited;
NODE
  out="$("$RR_NODE" "$T/handshake.mjs" "$RR_SOURCE_ROOT" "$T" "$RR_NODE" 2>&1)" || rc=$?
  rm -rf "$T"
  [ "$rc" = 0 ] || { echo "$out"; return 1; }
  assert_eq "$out" 'answered the-nonce'
}

test_gc_herdr_reviewer_closed_pr_behavior_is_unchanged() {
  _rr_fixture
  reviewers_write "$(reviewers_rows | jq 'map(.pane="window:pane" | .backend="herdr")')"
  _rr_set '.prState="MERGED"'
  # its herdr records the close of window:pane ($RR_T/herdr-close)
  reviewer_checkout_release() { printf '%s#%s' "$1" "$2" > "$RR_T/herdr-release"; }
  _rr_gc 0 '{"result":{"agents":[{"pane_id":"window:pane","name":"widget-pr-71-review","agent_status":"idle","cwd":"/fixture","backend":"herdr"}]}}'
  assert_eq "$(cat "$RR_T/herdr-close")" close || return
  assert_eq "$(cat "$RR_T/herdr-release")" widget#71 || return
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  kill -0 "$RR_PID"
}

test_gc_rex_completed_retirement_replay_clears_only_stale_registry() {
  _rr_fixture
  _rr_gc
  _rr_exited || return
  [ ! -f "$RR_RECEIPT" ] || return 1
  reviewers_record "$RR_WS" widget 71 "$RR_PANE" "$RR_ALIAS"
  reviewers_write "$(reviewers_rows | jq 'map(.backend="rex")')"
  _rr_gc 0 '{"result":{"agents":[]}}'
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 1 || return
  _rr_preserved
}

test_gc_rex_retirement_replay_rejects_unknown_session_and_changed_evidence() {
  local condition
  for condition in listfailure nativeprefix proofidentity; do
    _rr_fixture
    _rr_gc
    _rr_exited || return
    [ ! -f "$RR_RECEIPT" ] || return 1
    reviewers_record "$RR_WS" widget 71 "$RR_PANE" "$RR_ALIAS"
    reviewers_write "$(reviewers_rows | jq 'map(.backend="rex")')"
    case "$condition" in
      listfailure) _rr_set '.listFailure=true' ;;
      nativeprefix) printf 'corrupted prefix\n' > "$RR_NATIVE" ;;
      proofidentity)
        local completed prepared value
        for completed in "$CEL_REX_STATE"/retirements/*.retired.json; do
          [ -f "$completed" ] || return 1
          prepared="$(jq -er .prepared "$completed")" || return
          value="$(jq '.identity.name="widget-other-review"' "$prepared")" || return
          printf '%s\n' "$value" > "$prepared"
        done ;;
    esac
    _rr_gc 0 '{"result":{"agents":[]}}'
    assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
    assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 1 || return
    _rr_preserved || return
    _rr_cleanup
  done
}

test_gc_rex_native_in_memory_work_vetoes_retirement_with_empty_mailbox() {
  local condition
  for condition in '.nativeTurnActive=true' '.exitTurnActive=true' '.sdkPending=true' '.sdkBusy=true' '.editorDraft="Unsent in-memory draft"' '.inboxOwed=true' '.inboxPending=true' '.inboxWaking=true' '.liveLeaf="tool"' '.liveLeaf="unpersisted-leaf"' '.exitLeaf="request"' '.exitDebt=true'; do
    _rr_fixture
    _rr_set "$condition | .mail=0"
    _rr_gc; _rr_kept || return
    _rr_cleanup
  done
}

test_gc_rex_legacy_runtime_without_native_capability_is_protected() {
  _rr_fixture
  rm "$RR_CAPABILITY"
  _rr_gc
  _rr_kept
}

# An ended PR's retirement rests on the same packet whatever it records - an
# approved round, or the ended PR with no round at all: its close confirmed
# on the next sweep from the packet alone, never closed twice.
test_gc_rex_prepared_only_verification_debt_recovers_without_second_close() {
  local rounds
  for rounds in approved none; do
    _rr_fixture
    [ "$rounds" = approved ] || _rr_rounds "$rounds" || return
    _rr_set '.listFailure=true'
    _rr_gc
    _rr_exited || return
    [ -f "$RR_RECEIPT" ] || return 1
    assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
    local completed
    for completed in "$CEL_REX_STATE"/retirements/*.retired.json; do [ ! -e "$completed" ] || return 1; done
    _rr_set '.listFailure=false'
    _rr_gc 0 '{"result":{"agents":[]}}'
    [ ! -f "$RR_RECEIPT" ] || { echo "$rounds: not settled"; return 1; }
    assert_eq "$(reviewers_rows | jq length)" 0 || return
    assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 1 || return
    _rr_preserved || return
    _rr_cleanup
  done
}

test_gc_rex_unsupported_native_sdk_never_publishes_retirement_capability() {
  export RR_UNSUPPORTED_SDK=1
  _rr_fixture
  assert_eq "$(cat "$RR_T/producer-started")" unsupported || return
  [ ! -f "$RR_CAPABILITY" ] || return 1
  _rr_gc
  _rr_kept
}

test_gc_rex_native_shutdown_failure_preserves_runtime_and_restores_inbox() {
  _rr_fixture
  _rr_set '.shutdownThrows=true'
  _rr_gc
  _rr_kept || return
  jq -se 'any(.[]; .type=="inbox-stopped") and any(.[]; .type=="sdk-shutdown") and any(.[]; .type=="inbox-restored")' "$RR_T/producer-events.jsonl" >/dev/null
}

test_gc_rex_unknown_exit_or_replacement_terminal_keeps_retirement_debt() {
  local condition
  for condition in '.unknownLastExit=true' '.failedLastExit=true' '.replacementAfterExit=true'; do
    _rr_fixture
    _rr_set "$condition"
    _rr_gc
    _rr_exited || return
    [ -f "$RR_RECEIPT" ] || return 1
    assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
    assert_eq "$(_rr_closed)" 0 || return
    assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 0 || return
    _rr_preserved || return
    _rr_cleanup
  done
}

test_gc_rex_session_metadata_and_unrelated_review_churn_do_not_veto_retirement() {
  _rr_fixture
  _rr_set '.revisionChurn=true | .unrelatedRoundChurn=true'
  local own_round
  own_round="$(jq -c '."widget#71"' "$RR_WS/.cel/solo-reviews.json")"
  _rr_gc
  _rr_exited || return
  [ ! -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(jq -c '."widget#71"' "$RR_WS/.cel/solo-reviews.json")" "$own_round" || return
  jq -e 'has("widget#99")' "$RR_WS/.cel/solo-reviews.json" >/dev/null || return
  # Only the unrelated reviewer intentionally changes the aggregate ledger.
  RR_VERDICT_BEFORE="$(sha256sum "$RR_WS/.cel/solo-reviews.json")"
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  _rr_preserved
}

test_gc_rex_accepted_native_exit_recovers_missing_controller_sidecar() {
  _rr_fixture
  _rr_set '.listFailure=true'
  _rr_gc
  _rr_exited || return
  local exit_proof
  for exit_proof in "$CEL_REX_STATE"/retirements/*.exit.json; do
    [ -f "$exit_proof" ] || return 1
    rm "$exit_proof"
  done
  _rr_set '.listFailure=false'
  _rr_gc 1 '{"result":{"agents":[]}}'
  [ -f "$RR_RECEIPT" ] && [ ! -e "$exit_proof" ] || return 1
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  _rr_gc 0 '{"result":{"agents":[]}}'
  [ ! -f "$RR_RECEIPT" ] && [ -f "$exit_proof" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 1 || return
  _rr_preserved
}

test_gc_rex_prepared_debt_without_valid_native_exit_proof_cannot_settle() {
  local condition
  for condition in missing uncommitted expired; do
    _rr_fixture
    _rr_set '.listFailure=true'
    _rr_gc
    _rr_exited || return
    [ -f "$RR_RECEIPT" ] || return 1
    local exit_proof value found=0
    for exit_proof in "$CEL_REX_STATE"/retirements/*.exit.json; do
      [ -f "$exit_proof" ] || continue
      found=$((found+1))
      case "$condition" in
        missing) rm "$exit_proof" "$RR_PROTOCOL_DIRECTORY/response.json" ;;
        uncommitted)
          value="$(jq '.response.exit_committed=false' "$exit_proof")" || return
          printf '%s\n' "$value" > "$exit_proof" ;;
        expired)
          value="$(jq '.response.observed_at=0' "$exit_proof")" || return
          printf '%s\n' "$value" > "$exit_proof" ;;
      esac
    done
    [ "$found" -gt 0 ] || return 1
    _rr_set '.listFailure=false'
    _rr_gc 0 '{"result":{"agents":[]}}'
    [ -f "$RR_RECEIPT" ] || return 1
    assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
    assert_eq "$(_rr_closed)" 0 || return
    assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 1 || return
    _rr_preserved || return
    _rr_cleanup
  done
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

# b231 `--open-pr`: an IDLE reviewer of an OPEN PR is retired on purpose once
# its own verdict is on record. The transcript, the verdict ledger and the
# checkout (uncommitted files included) stay; the row and the receipt go.
test_stop_open_pr_retires_deliberately_and_keeps_transcript_verdicts_and_dirty_checkout() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  _rr_rounds stale || return # its own approval of an older head is still on record
  printf 'uncommitted fix in progress\n' > "$RR_CO/uncommitted-fix.txt"
  local rc=0
  _rr_stop --open-pr || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_eq "$(jq -r '[.status, .reason, .pane] | join(" ")' "$RR_T/stop.out")" "retired pull_request_open_deliberate $RR_PANE" || return
  _rr_exited || return
  [ ! -e "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  assert_eq "$(cat "$RR_CO/uncommitted-fix.txt")" 'uncommitted fix in progress' || return
  _rr_preserved || return
  assert_contains "$(cat "$RR_T/stop.err")" "$RR_NATIVE" || return
  assert_contains "$(cat "$RR_T/stop.err")" "$RR_WS/.cel/solo-reviews.json" || return
  assert_contains "$(cat "$RR_T/stop.err")" "$RR_CO" || return
  _rr_cleanup
}

# Each refusal names its own condition, and closes nothing: not idle, unread
# mail, and no verdict of its own on record for any head.
test_stop_open_pr_refuses_a_working_reviewer_unread_mail_and_an_unrecorded_verdict() {
  local run condition reason rc
  for run in 'receipt@reviewer_not_idle' 'mail@pending_reviewer_mail' 'rounds@no_recorded_verdict'; do
    IFS=@ read -r condition reason <<< "$run"
    _rr_fixture
    cel_agent_list() { _rr_agents; }
    _rr_set '.prState="OPEN"'
    case "$condition" in
      receipt) _rr_receipt_set '.agent_status="working"' ;;
      mail) _rr_set '.mail=1' ;;
      rounds) _rr_rounds none || return ;;
    esac
    rc=0; _rr_stop --open-pr || rc=$?
    assert_eq "$rc" 3 || { echo "$run: $(cat "$RR_T/stop.out")"; return 1; }
    assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" "protected $reason" || { echo "$run: $(cat "$RR_T/stop.out")"; return 1; }
    _rr_kept || return
    _rr_no_close || return
    _rr_cleanup
  done
}

# Without the flag an open PR is refused as before, and what is printed names the option.
test_stop_without_the_flag_refuses_an_open_pr_and_names_the_option() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  local rc=0
  _rr_stop || rc=$?
  assert_eq "$rc" 3 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'protected pull_request_open' || return
  assert_contains "$(cat "$RR_T/stop.err")" '--open-pr' || return
  _rr_kept || return
  _rr_cleanup
}

# A dry run of the deliberate retirement says so, and changes nothing.
test_stop_open_pr_dry_run_changes_nothing() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  local rc=0
  _rr_stop --open-pr --dry-run || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'eligible pull_request_open_deliberate' || return
  _rr_kept || return
  _rr_no_close || return
  _rr_cleanup
}

# --open-pr and --wedged are two different retirements: asked together, the
# command refuses and nothing runs.
test_stop_open_pr_and_wedged_are_mutually_exclusive() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  local rc=0
  _rr_stop --open-pr --wedged || rc=$?
  assert_eq "$rc" 1 || return
  assert_contains "$(cat "$RR_T/stop.err")" 'at most one of --open-pr and --wedged' || return
  _rr_kept || return
  _rr_cleanup
}

# THE KEPT CHECKOUT SURVIVES A LATER SWEEP: after a deliberate retirement of its
# reviewer while the PR is still open, the sweep (with no row for it) removes
# nothing, the uncommitted work included.
test_open_pr_kept_checkout_survives_a_later_sweep_while_its_pr_is_open() {
  RR_KEPT=1 _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  local rc=0
  _rr_stop --open-pr || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  _rr_exited || return
  _rr_gc 0 '{"result":{"agents":[]}}'
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  [ -f "$RR_CO/uncommitted-fix.txt" ] || { echo 'the sweep took the uncommitted work'; return 1; }
  git -C "$RR_CO" rev-parse --git-dir >/dev/null 2>&1 || { echo 'the sweep removed the checkout'; return 1; }
  _rr_preserved || return
  _rr_cleanup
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
test_start_after_an_open_pr_retirement_uses_the_configured_model_in_the_kept_checkout() {
  RR_KEPT=1 _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  local rc=0
  _rr_stop --open-pr || rc=$?
  assert_eq "$rc" 0 || return
  _rr_exited || return
  _rr_start_stubs
  rc=0; cmd_run reviewer --repo widget --pr 71 --workspace bundle --session-backend rex >"$RR_T/start.out" 2>&1 || rc=$?
  assert_contains "$(cat "$RR_T/launch.txt" 2>/dev/null)" 'claude-opus-5-6' || { echo "start rc $rc: $(cat "$RR_T/start.out")"; return 1; }
  assert_contains "$(cat "$RR_T/launch.txt")" "$RR_CO" || return
  [ "$(find "$RR_T/state/cel/reviews" -mindepth 1 -maxdepth 1 | wc -l)" = 1 ] || { echo 'a sibling round checkout was cut'; return 1; }
  [ -f "$RR_CO/uncommitted-fix.txt" ] || return 1
  local brief; brief="$(cat "$RR_WS/.cel/reviews/pr-71/role-reviewer.md")"
  assert_contains "$brief" 'Earlier verdicts on this PR' || return
  assert_contains "$brief" 'Fixture review' || return
  # the fixture's checkout is at another commit than the PR's head, with a file of the earlier reviewer's
  assert_contains "$brief" "It is at \`$(git -C "$RR_CO" rev-parse HEAD)\`, NOT at the head" || return
  assert_contains "$brief" 'uncommitted-fix.txt' || return
  # somebody standing in the kept checkout: nothing starts beside them
  cel_agent_list() { jq -cn --arg c "$RR_CO" '{result:{agents:[{pane_id:"rex/other/1",name:"someone",cwd:$c}]}}'; }
  : > "$RR_T/launch.txt"; rc=0
  ( cmd_run reviewer --repo widget --pr 71 --workspace bundle --session-backend rex ) >"$RR_T/start2.out" 2>&1 || rc=$?
  [ "$rc" != 0 ] && [ ! -s "$RR_T/launch.txt" ] || { echo "started in an occupied checkout: $(cat "$RR_T/start2.out")"; return 1; }
  _rr_cleanup
}

# The retired reviewer read a ROUND checkout, and an older retirement kept the plain path: the start goes
# to the round, the one kept last, with its files and the earlier verdicts.
test_start_after_an_open_pr_retirement_goes_to_the_round_checkout_kept_last() {
  RR_KEPT=1 RR_ROUND=.round.Ab12Cd _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  local rc=0 base="${RR_CO%.round.*}"
  _rr_stop --open-pr || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  _rr_exited || return
  git -C "$RR_WS/repos/widget" worktree add -q --detach "$base" HEAD
  jq -n --arg c "$base" '{at:"2026-01-01T00:00:00.000Z",openPr:true,repo:"widget",pr:71,checkout:$c}' > "$CEL_REX_STATE/retirements/older.retired.json"
  _rr_start_stubs
  assert_eq "$(_run_reviewer_kept_checkout widget 71 "" review)" "$RR_CO" || return
  rc=0; cmd_run reviewer --repo widget --pr 71 --workspace bundle --session-backend rex >"$RR_T/start.out" 2>&1 || rc=$?
  assert_contains "$(cat "$RR_T/launch.txt" 2>/dev/null)" "$RR_CO" || { echo "start rc $rc: $(cat "$RR_T/start.out")"; return 1; }
  assert_eq "$(find "$RR_T/state/cel/reviews" -mindepth 1 -maxdepth 1 | wc -l)" 2 || { echo 'another round checkout was cut'; return 1; }
  assert_contains "$(cat "$RR_WS/.cel/reviews/pr-71/role-reviewer.md")" 'Earlier verdicts on this PR' || return
  # the round gone, the older one is what is left
  rm -rf "$RR_CO"
  assert_eq "$(_run_reviewer_kept_checkout widget 71 "" review)" "$base" || return
  _rr_cleanup
}

# An --open-pr retirement interrupted before its last proof, and finished by a second run, is still found
# as a kept checkout.
test_stop_open_pr_finished_on_a_rerun_still_names_the_kept_checkout() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_set '.prState="OPEN"'
  cp -p "$RR_RECEIPT" "$RR_T/receipt.kept"; cp -p "$CEL_REVIEWERS_STATE" "$RR_T/rows.kept"
  local rc=0 f
  _rr_stop --open-pr || rc=$?
  assert_eq "$rc" 0 || return
  _rr_exited || return
  f="$(ls "$CEL_REX_STATE"/retirements/*.retired.json)"
  rm "$f"; cp -p "$RR_T/receipt.kept" "$RR_RECEIPT"; cp -p "$RR_T/rows.kept" "$CEL_REVIEWERS_STATE"
  rc=0; _rr_stop --open-pr || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_eq "$(jq -c '[.recoveredFromPrepared, .openPr, .repo, .pr, .checkout]' "$f")" "[true,true,\"widget\",71,\"$RR_CO\"]" || return
  assert_eq "$(jq -r .openPr "$RR_T/stop.out")" true || return
  _rr_cleanup
}

# A clean kept checkout moves to the PR's head before its new reviewer reads it; one with files stays put.
test_kept_checkout_moves_to_the_head_only_when_nothing_is_uncommitted() {
  source "$CEL_ROOT/lib/run.sh"
  local T old new; T="$(mktemp -d)"
  git init -q "$T/r"; g() { git -C "$T/r" -c user.email=f@example.invalid -c user.name=F "$@"; }
  g commit -q --allow-empty -m one; old="$(g rev-parse HEAD)"
  g commit -q --allow-empty -m two; new="$(g rev-parse HEAD)"
  g worktree add -q --detach "$T/k" "$old"
  echo mine > "$T/k/note.txt"
  _run_reviewer_kept_sync "$T/k" 71 "$new"
  assert_eq "$(git -C "$T/k" rev-parse HEAD) $(cat "$T/k/note.txt")" "$old mine" || { rm -rf "$T"; return 1; }
  assert_contains "$(_run_reviewer_kept_brief "$T/k" "$new")" "$old" || { rm -rf "$T"; return 1; }
  rm "$T/k/note.txt"
  _run_reviewer_kept_sync "$T/k" 71 "$new"
  assert_eq "$(git -C "$T/k" rev-parse HEAD)" "$new" || { rm -rf "$T"; return 1; }
  assert_eq "$(_run_reviewer_kept_brief "$T/k" "$new")" "" || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}

# b230 `--wedged`: a reviewer stuck 'working' on a PR that merged is ended by
# closing its own Rex block, and the existing reconcile drops only its row.
# Its receipt, checkout, native session and verdicts stay; the evidence is
# saved first, owner-only, with the PR's state and head and the last progress.
test_stop_wedged_merged_pr_closes_its_block_keeps_session_and_names_evidence() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  local rc=0 ev
  _rr_stop --wedged || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'reconciled runtime_already_ended' || return
  _rr_exited || return
  [ -f "$RR_RECEIPT" ] || { echo 'the receipt was removed'; return 1; }
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(sha256sum "$RR_NATIVE")" "$RR_NATIVE_BEFORE" || return
  _rr_preserved || return
  assert_eq "$(jq -s '[.[] | select(.cmd=="rex" and (.args|index("block")) != null and (.args|index("close")) != null)] | length' "$RR_T/calls.jsonl")" 1 || return
  assert_eq "$(jq -s '[.[] | select(.cmd=="rex" and (.args|index("kill")) != null)] | length' "$RR_T/calls.jsonl")" 0 || return
  ev="$(ls "$CEL_REX_STATE"/retirements/wedged-*.json 2>/dev/null | head -1)"
  [ -n "$ev" ] || { echo 'no wedged evidence was saved'; return 1; }
  assert_eq "$(stat -c %a "$ev")" 600 || return
  assert_eq "$(jq -r '[.pullRequest.state, .pullRequest.headRefOid, .receipt.copy.name] | join(" ")' "$ev")" "MERGED $RR_HEAD $RR_ALIAS" || return
  jq -e '.progress.at == "2026-01-01T00:02:00.000Z" and (.progress.source | type == "string" and length > 0)' "$ev" >/dev/null || { echo "progress not recorded: $(cat "$ev")"; return 1; }
  assert_contains "$(cat "$RR_T/stop.err")" 'MERGED' || return
  assert_contains "$(cat "$RR_T/stop.err")" '2026-01-01' || return
  _rr_cleanup
}

# Recent progress - an entry written just now - keeps it: refused, and nothing is closed.
test_stop_wedged_refuses_recent_progress_and_closes_nothing() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  jq -nc --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{type:"message",id:"fresh",parentId:"final",timestamp:$t,message:{role:"assistant",content:[{type:"text",text:"still reading"}],stopReason:"toolUse"}}' >> "$RR_NATIVE"
  local rc=0
  _rr_stop --wedged || rc=$?
  assert_eq "$rc" 3 || { cat "$RR_T/stop.out"; return 1; }
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'protected recent_progress' || return
  _rr_no_close || return
  _rr_kept || return
  _rr_cleanup
}

# It resumes after the first look, while the forge is asked again: its log moved, its receipt did not.
test_stop_wedged_refuses_a_reviewer_that_resumed_just_before_the_close() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  _rr_set '.resumesAtSecondRead=true'
  local rc=0
  _rr_stop --wedged || rc=$?
  assert_eq "$rc" 3 || { cat "$RR_T/stop.out"; return 1; }
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'protected recent_progress' || return
  _rr_no_close || return
  _rr_cleanup
}

# An open PR is refused for --wedged too.
test_stop_wedged_refuses_an_open_pr() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge OPEN
  local rc=0
  _rr_stop --wedged || rc=$?
  assert_eq "$rc" 3 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'protected pull_request_open' || return
  _rr_no_close || return
  _rr_kept || return
  _rr_cleanup
}

# An idle reviewer is not wedged: refused, and the refusal points at the plain stop.
test_stop_wedged_refuses_an_idle_reviewer_and_points_at_the_plain_stop() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  _rr_receipt_set '.agent_status="idle"'
  local rc=0
  _rr_stop --wedged || rc=$?
  assert_eq "$rc" 3 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'protected reviewer_idle_not_wedged' || return
  assert_contains "$(cat "$RR_T/stop.err")" 'retire it with the plain command: cel agent stop reviewer widget#71' || return
  _rr_no_close || return
  _rr_kept || return
  _rr_cleanup
}

# A dry run of --wedged answers from the same proofs and writes nothing: no
# evidence record, no close, the receipt byte-identical.
test_stop_wedged_dry_run_changes_nothing() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  local before rc=0
  before="$(sha256sum "$RR_RECEIPT")"
  _rr_stop --wedged --dry-run || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'eligible wedged_runtime' || return
  assert_eq "$(sha256sum "$RR_RECEIPT")" "$before" || return
  _rr_no_close || return
  _rr_no_wedge_evidence || return
  _rr_kept || return
  _rr_cleanup
}

# THE SESSION LOG MOVED: its folder is gone, so the log found under the
# sessions root by its session id is read, its last entry counts, and the
# answer says the log is unwritable at the place the receipt records.
test_stop_wedged_reads_a_moved_session_log_under_the_sessions_root_and_says_so() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  mkdir -p "$RR_T/pi/sessions/moved" && mv "$RR_NATIVE" "$RR_T/pi/sessions/moved/native.jsonl" && rmdir "$(dirname "$RR_NATIVE")"
  local rc=0 ev
  _rr_stop --wedged || rc=$?
  assert_eq "$rc" 0 || { cat "$RR_T/stop.out" "$RR_T/stop.err"; return 1; }
  assert_contains "$(cat "$RR_T/stop.err")" 'unwritable session log' || return
  ev="$(ls "$CEL_REX_STATE"/retirements/wedged-*.json 2>/dev/null | head -1)"
  [ -n "$ev" ] || { echo 'no wedged evidence was saved'; return 1; }
  assert_eq "$(jq -r '[.progress.unwritableSessionLog, .progress.path] | join(" ")' "$ev")" "true $RR_T/pi/sessions/moved/native.jsonl" || return
  _rr_exited || return
  _rr_cleanup
}

# A threshold that is not digits refuses before anything is read or closed.
test_stop_wedged_refuses_an_invalid_threshold() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  local rc=0
  CEL_REVIEWER_WEDGED_MIN=2x _rr_stop --wedged || rc=$?
  [ "$rc" != 0 ] || { echo 'accepted a threshold of 2x'; return 1; }
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/stop.out")" 'unknown wedged_threshold_invalid' || return
  _rr_no_close || return
  _rr_kept || return
  _rr_cleanup
}

# The plain sweep and `cel pr land` still refuse a wedged-looking reviewer: a
# reviewer that is working is never retired by either, and --wedged is not on
# their path.
test_wedged_shape_is_still_refused_by_gc_and_pr_land() {
  _rr_fixture
  cel_agent_list() { _rr_agents; }
  _rr_wedge MERGED
  _rr_gc
  _rr_kept || return
  local rc=0
  _rr_target "$RR_WS" widget 71 0 >"$RR_T/land.out" 2>/dev/null || rc=$?
  assert_eq "$rc" 3 || return
  assert_eq "$(jq -r '[.status, .reason] | join(" ")' "$RR_T/land.out")" 'protected reviewer_not_idle' || return
  _rr_no_close || return
  _rr_kept || return
  _rr_cleanup
}

test_gc_rex_failed_empty_session_close_retries_without_native_shutdown_again() {
  _rr_fixture
  _rr_set '.closeFailure=true'
  _rr_gc
  _rr_exited || return
  [ -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  assert_eq "$(_rr_closed)" 0 || return
  assert_eq "$(jq -s '[.[]|select(.type=="sdk-shutdown")]|length' "$RR_T/producer-events.jsonl")" 1 || return
  assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 1 || return
  _rr_set '.closeFailure=false'
  _rr_gc 1 '{"result":{"agents":[]}}'
  [ -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  assert_eq "$(jq -s '[.[]|select(.type=="sdk-shutdown")]|length' "$RR_T/producer-events.jsonl")" 1 || return
  assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 1 || return
  _rr_gc 0 '{"result":{"agents":[]}}'
  [ ! -f "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(jq -s '[.[]|select(.type=="sdk-shutdown")]|length' "$RR_T/producer-events.jsonl")" 1 || return
  assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 2 || return
  assert_eq "$(jq -r '.nativeLiveAtKill // false' "$RR_T/boundary.json")" false || return
  _rr_preserved
}

test_gc_rex_failed_close_retry_protects_changed_or_unknown_terminal() {
  local condition
  for condition in '.extraBlock=true' '.extraWindow=true' '.replacementAfterExit=true' '.unknownLastExit=true' '.failedLastExit=true'; do
    _rr_fixture
    _rr_set '.closeFailure=true'
    _rr_gc
    _rr_exited || return
    [ -f "$RR_RECEIPT" ] || return 1
    _rr_set ".closeFailure=false | $condition"
    _rr_gc 0 '{"result":{"agents":[]}}'
    [ -f "$RR_RECEIPT" ] || return 1
    assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
    assert_eq "$(_rr_closed)" 0 || return
    assert_eq "$(jq -s '[.[]|select(.type=="sdk-shutdown")]|length' "$RR_T/producer-events.jsonl")" 1 || return
    assert_eq "$(jq -s '[.[]|select(.cmd=="rex" and (.args|index("kill"))!=null)]|length' "$RR_T/calls.jsonl")" 1 || return
    _rr_preserved || return
    _rr_cleanup
  done
}

# A reviewer's window moved by hand into the product's session (its id and block
# kept), and the session it left closed: its receipt and row still name that
# session. Rex has its block, so the reviewer retires that block.
test_targeted_rex_reviewer_follows_its_window_when_its_session_was_closed() {
  export RR_WINDOW=1
  _rr_fixture
  _rr_set '.windowScope=true | .movedBlock=true'
  cel_agent_list() { _rr_agents; }
  local out rc=0
  out="$(_rr_target "$RR_WS" widget 71 0)" || rc=$?
  assert_eq "$rc" 0 || return
  assert_eq "$(printf '%s' "$out" | jq -r '[.status, .pane] | join(" ")')" "retired $RR_PANE" || return
  _rr_exited || return
  [ ! -e "$RR_RECEIPT" ] || return 1
  assert_eq "$(reviewers_rows | jq length)" 0 || return
  assert_eq "$(jq -r '.windowAbsent // false' "$RR_T/boundary.json")" true || return
  _rr_preserved || return
  unset RR_WINDOW
  _rr_cleanup
}

# A reviewer whose block Rex holds in no session at all is refused, named, and
# nothing is closed or rewritten: the follow finds no block to move to, and Rex
# refuses the close of a session it no longer has.
test_targeted_rex_reviewer_whose_block_is_in_no_session_is_refused_and_named() {
  export RR_WINDOW=1
  _rr_fixture
  _rr_set '.windowScope=true | .sessionGone=true'
  cel_agent_list() { _rr_agents; }
  local out rc=0 before
  before="$(sha256sum "$RR_RECEIPT")"
  out="$(_rr_target "$RR_WS" widget 71 0 2>/dev/null)" || rc=$?
  [ "$rc" != 0 ] || { echo 'a reviewer whose block is in no session was retired'; return 1; }
  printf '%s' "$out" | jq -e '.status != "retired" and (.reason | type == "string" and length > 0)' >/dev/null \
    || { echo "refusal is not named: $out"; return 1; }
  assert_eq "$(sha256sum "$RR_RECEIPT")" "$before" || return
  assert_eq "$(jq -r '.windowAbsent // false' "$RR_T/boundary.json")" false || return
  assert_eq "$(reviewers_find "$RR_WS" widget 71 | jq -r .pane)" "$RR_PANE" || return
  [ "$(jq -s '[.[] | select(.cmd=="rex" and (.args|index("kill")))] | length' "$RR_T/calls.jsonl")" = 0 ] || return 1
  _rr_preserved || return
  unset RR_WINDOW
  _rr_cleanup
}

# A DRY RUN WRITES NOTHING. A reviewer whose window moved by hand is followed to
# its block for the dry run's answer only: its receipt stays byte-identical.
test_targeted_rex_reviewer_dry_run_of_a_moved_window_leaves_its_receipt_as_it_was() {
  export RR_WINDOW=1
  _rr_fixture
  _rr_set '.windowScope=true | .movedBlock=true'
  cel_agent_list() { _rr_agents; }
  local before
  before="$(sha256sum "$RR_RECEIPT")"
  _rr_target "$RR_WS" widget 71 1 >/dev/null 2>&1 || true
  assert_eq "$(sha256sum "$RR_RECEIPT")" "$before" || return
  unset RR_WINDOW
  _rr_cleanup
}

# A MOVED REVIEWER THAT FAILS A LATER PROOF KEEPS ITS RECEIPT AS IT WAS. An extra
# terminal in its window refuses the retirement after the block has been
# followed: the refusal leaves the receipt byte-identical and the reviewer running.
test_targeted_rex_reviewer_refused_after_its_window_moved_keeps_its_receipt() {
  export RR_WINDOW=1
  _rr_fixture
  _rr_set '.windowScope=true | .movedBlock=true | .extraBlock=true'
  cel_agent_list() { _rr_agents; }
  local before out
  before="$(sha256sum "$RR_RECEIPT")"
  out="$(_rr_target "$RR_WS" widget 71 0 2>/dev/null)" || true
  printf '%s' "$out" | jq -e '.status != "retired"' >/dev/null || { echo "retired past an extra terminal: $out"; return 1; }
  assert_eq "$(sha256sum "$RR_RECEIPT")" "$before" || return
  _rr_kept || return
  unset RR_WINDOW
  _rr_cleanup
}
