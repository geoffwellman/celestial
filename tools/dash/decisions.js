// The decisions panel: two-click confirm, refresh-safe typing and "closed
// elsewhere". The v2 page loads this file before v2.js, which supplies the
// host globals it uses:
//   $(id), esc(s), post(path, body) -> {ok, text}, toast(text, ok),
//   refreshTabs() (v2.js's declaration replaces the fallback below),
//   LAST ({needsYou, needsYouGroups}), the #needsyou host element and the
//   #alerts-h count in its card.
// ---- needs you ------------------------------------------------------------
// The choice, not the chrome: each option is a button with its tradeoff
// printed under it (a hover title is invisible on a phone), the recommended
// one is primary, and free text / drop hide behind one "other…" per card.
// No browser confirm dialog: a first click arms the button ("send: <label>?") for
// a few seconds and a second click sends - one step, still deliberate.
var NYF=localStorage.getItem('cel-ny-filter')||'';
var NYC=JSON.parse(localStorage.getItem('cel-ny-collapsed')||'{}');
var NYERR={};          // id -> reason the last send failed; stays on screen
var NYBULK=null;       // workspace whose "accept all" list is open
// WHAT THE OWNER IS DOING SURVIVES A REFRESH. The panel is rebuilt from
// innerHTML whenever its data changes, and a new decision arriving anywhere
// would close "other…" and drop typed text, focus and an armed button. So the
// rebuild snapshots each card's state by decision id and puts it back, armed
// buttons live here rather than on an element the rebuild throws away, and a
// card the owner was working on that closed elsewhere stays on screen marked
// "closed elsewhere" instead of vanishing mid-sentence.
var NYARM={};          // id|key -> {label, timer}: an armed button, by identity
var NYGONE={};         // id -> decision closed elsewhere while being worked on
var NYDONE={};         // id -> 1: closed from this page, never "elsewhere"
var NYSEEN={};         // id -> the decision as last drawn
function nyAge(s){s=s||0;return s<3600?Math.round(s/60)+'m':s<86400?Math.round(s/3600)+'h':Math.round(s/86400)+'d'}
// a question this login may not answer has nothing to accept, singly or in bulk
function nyRec(d){var n=d.recommended;return d.answerable!==false&&n&&d.options&&d.options[n-1]?{n:n,label:d.options[n-1].label}:null}
// THE BOARD: decisions sit in columns, grouped the way the owner picks - urgency by
// default - and the pick is remembered per browser. A room keeps its plain
// list: it holds one orchestrator's few questions. Each grouping is a column
// list (fixed ones keep their empty columns, so "nothing urgent" is visible)
// and the column a decision falls in.
var NYDAY=86400;
var NYBYS={
  urgency:{label:'urgency',cols:[['urgent','Urgent','live risk, money or stopped work'],['blocks','Blocks work','something waits on it'],['wait','Can wait','nothing named waits on it']],
    of:function(d){return d.urgent?'urgent':d.blocks?'blocks':'wait'}},
  status:{label:'status',cols:[['new','Not yet confirmed','the asker has not re-checked it'],['confirmed','Confirmed still needed','the asker re-checked it']],
    of:function(d){return d.confirmed?'confirmed':'new'}},
  workspace:{label:'workspace',of:function(d){return d.workspace||'-'}},
  asker:{label:'asked by',of:function(d){return d.asker||'-'}},
  age:{label:'age',cols:[['today','Today',''],['week','This week',''],['older','Older','may be stale: answer or withdraw']],
    of:function(d){var s=d.age_secs||0;return s<NYDAY?'today':s<7*NYDAY?'week':'older'}},
  // the role a question is routed to (cel decide ask --topic); unrouted is owner
  topic:{label:'topic',of:function(d){return d.topic||'owner'}},
  // a question (a choice) or an owner to-do (cel decide todo: his to do)
  kind:{label:'kind',cols:[['question','Questions','a choice to make'],['todo','To-dos','only you can do it']],
    of:function(d){return d.routine?'notice':d.todo?'todo':'question'}}};
var NYBY=localStorage.getItem('cel-ny-board')||'urgency';
if(!NYBYS[NYBY])NYBY='urgency';
function nyColumns(items){
  var def=NYBYS[NYBY],cols=(def.cols||[]).map(function(c){return {key:c[0],title:c[1],sub:c[2],items:[]}}),at={};
  cols.forEach(function(c){at[c.key]=c});
  items.forEach(function(d){var k=def.of(d);
    if(!at[k]){at[k]={key:k,title:k,sub:'',items:[]};cols.push(at[k])}
    at[k].items.push(d)});
  return cols;
}
// MINE: when this login is a person (me: in its workspace.local.yaml), the
// board shows by default only what is routed to it, plus what is routed to
// nobody (`mine`, from cel decide list --json). The chip turns it off and the
// pick is remembered; with no me there is no chip and nothing is hidden.
function nyMinePref(){var v=localStorage.getItem('cel-ny-mine');return v===null?null:v==='1'}
var NYMINE=nyMinePref();
function nyMineOn(){return !!(LAST&&LAST.me)&&(NYMINE===null?true:NYMINE)}
function nyMineItems(items){return nyMineOn()?items.filter(function(d){return d.mine!==false}):items}
// "routed to qa for atlas (sam, jo)", or nothing for an unrouted question
function nyRoute(d){var r=d.route;if(!r||!r.people||!r.people.length)return '';
  return 'routed to '+r.role+(r.product?' for '+r.product:'')+' ('+r.people.join(', ')+')'}
function nyCard(d,board){
  var gone=!!NYGONE[d.id];
  // the context is the card's body, not a link away - the owner decides
  // from it. Escaped first, then URLs inside it made clickable.
  var ctx=d.context?esc(d.context).replace(/https?:\/\/[^\s<>"']+/g,function(u){
    var t=u.replace(/[.,;:)]+$/,''),tail=u.slice(t.length);
    return '<a href="'+t+'" target="_blank" rel="noopener">'+t+'</a>'+tail}):'';
  var rec=nyRec(d);
  // a ROUTINE NOTICE (cel decide notice) asks nothing: no options, no
  // "other…", only the two one-click closes
  var note=d.routine===true;
  // an OWNER TO-DO (cel decide todo) has no choice in it: its three answers
  // are "made a task", "already done" and "not for me" (with a reason)
  var todo=d.todo===true;
  // a question this login may not answer (routed to other people, and this
  // login is not an owner - or names no person) is shown, never sent
  var ro=d.answerable===false,route=nyRoute(d);
  return '<article class="nycard'+(d.urgent?' urgent':'')+(note?' routine':'')+(todo?' todo':'')+(gone?' gone':'')+(ro?' readonly':'')+'" data-id="'+esc(d.id)+'" data-ws="'+esc(d.workspace||'')+'">'+
    (gone?'<div class="nygone">closed elsewhere \u2014 nothing here will be sent <button class="dismiss">dismiss</button></div>':'')+
    '<div class="nyhead">'+(d.urgent?'<span class="tag urgent">urgent</span>':'')+(note?'<span class="tag notice">'+esc(d.notice||'notice')+'</span>':'')+
      (todo?'<span class="tag todo">to-do</span>':'')+
      '<b class="nytitle">'+esc(d.title)+'</b></div>'+
    '<div class="nymeta">'+(board?'<span class="ws">'+esc(d.workspace||'')+'</span> ':'')+esc(d.asker||'')+' \u00b7 '+nyAge(d.age_secs)+
      (d.blocks?' \u00b7 <span class="blocks">blocks: '+esc(d.blocks)+'</span>':'')+
      (d.prs||[]).map(function(p){return ' \u00b7 '+(p.url?'<a class="pr" href="'+esc(p.url)+'" target="_blank" rel="noopener">'+esc(p.ref)+'</a>':'<span class="pr">'+esc(p.ref)+'</span>')}).join('')+
      (route?' \u00b7 <span class="route">'+esc(route)+'</span>':'')+'</div>'+
    (ro?'<div class="nyro">'+(d.me?'this login ('+esc(d.me)+') cannot answer it':'this login names no person (me:), so it cannot answer it')+
      ' \u2014 only they or an owner do</div>':'')+
    // on the board the long context folds behind "details" so a column stays
    // scannable; the options and "other…" stay visible
    (ctx?(board?'<details class="nyctxd"><summary>details</summary><div class="nyctx">'+ctx+'</div></details>':'<div class="nyctx">'+ctx+'</div>'):'')+
    (todo&&(d.action||d.link)?'<div class="nytodo">'+(d.action?'<b>to do:</b> '+esc(d.action):'')+
      (d.link?(d.action?' \u00b7 ':'')+'<a href="'+esc(d.link)+'" target="_blank" rel="noopener">'+esc(d.link)+'</a>':'')+'</div>':'')+
    '<div class="nyopts">'+(d.options||[]).map(function(o,i){
      var r=d.recommended===i+1;
      return '<button class="opt'+(r?' rec':'')+'" data-n="'+(i+1)+'" data-label="'+esc(o.label)+'">'+
        '<span class="lbl">'+esc(o.label)+(r?' <span class="tag">recommended</span>':'')+'</span>'+
        (o.tradeoff?'<span class="trade">'+esc(o.tradeoff)+'</span>':'')+'</button>'}).join('')+'</div>'+
    '<div class="nyact">'+(todo?'<button class="todo" data-outcome="task" data-why="made a task">made a task</button>'+
        '<button class="todo" data-outcome="done" data-why="already done">already done</button>'+
        '<details class="other"><summary>not for me\u2026</summary>'+
          '<div class="otherrow"><input class="why" placeholder="why it is not for you"><button class="nfm">not for me</button></div></details>':
      note?'<button class="close" data-why="already done">already done</button>'+
        '<button class="close" data-why="no longer needed">no longer needed</button>':
      (rec?'<button class="accept" data-n="'+rec.n+'" data-label="'+esc(rec.label)+'">accept recommended</button>':'')+
      '<details class="other"><summary>other\u2026</summary>'+
        '<div class="otherrow"><input class="free" placeholder="free-text answer"><button class="send">answer</button></div>'+
        '<div class="otherrow"><input class="why" placeholder="reason to drop"><button class="drop">drop</button></div>'+
        // most stale questions are stale for one of two reasons; saying
        // so should not need typing. Same arm-then-send, same guarded endpoint.
        '<div class="otherrow"><button class="close" data-why="already done">already done</button>'+
          '<button class="close" data-why="no longer needed">no longer needed</button></div></details>')+'</div>'+
    (NYERR[d.id]?'<div class="nyerr">not sent: '+esc(NYERR[d.id])+'</div>':'')+
    '</article>';
}
function nyLive(d){return !NYGONE[d.id]}
function nyBulkPanel(g){
  var list=g.items.filter(nyLive).filter(nyRec);
  return '<div class="nybulk"><p>Send these '+list.length+' answers?</p><ol>'+list.map(function(d){
    return '<li><b>'+esc(nyRec(d).label)+'</b> \u2190 '+esc(d.title)+'</li>'}).join('')+'</ol>'+
    '<button class="bulksend primary" data-ws="'+esc(g.workspace)+'">send '+list.length+'</button> '+
    '<button class="bulkcancel">cancel</button></div>';
}
// A button's identity across a rebuild: its card and what it is.
function nyKey(btn){
  var card=btn.closest('.nycard');
  // the label is part of the identity: an option renamed while armed must
  // disarm, never confirm one text and send another
  return (card?card.dataset.id:'')+'|'+btn.className.replace(' armed','')+'|'+(btn.dataset.n||'')+'|'+(btn.dataset.label||btn.dataset.why||'');
}
function nyFind(key){
  var host=$('needsyou'),all=host.querySelectorAll('.nycard button');
  for(var i=0;i<all.length;i++)if(nyKey(all[i])===key)return all[i];
  return null;
}
function nyShowArmed(btn,label){
  if(!btn.dataset.orig)btn.dataset.orig=btn.innerHTML;
  btn.classList.add('armed');btn.textContent='send: '+label+'?';
}
function arm(btn,label,fn){
  var key=nyKey(btn);
  if(NYARM[key]){clearTimeout(NYARM[key].timer);delete NYARM[key];btn.classList.remove('armed');fn();return}
  nyShowArmed(btn,label);
  NYARM[key]={label:label,timer:setTimeout(function(){
    delete NYARM[key];var b=nyFind(key);
    if(b){b.classList.remove('armed');if(b.dataset.orig){b.innerHTML=b.dataset.orig;delete b.dataset.orig}}},4000)};
}
// Everything the owner has open, typed or focused, per decision id.
function nySnap(host){
  var snap={},a=document.activeElement;
  Array.prototype.forEach.call(host.querySelectorAll('.nycard'),function(card){
    var o=card.querySelector('details.other'),fr=card.querySelector('.free'),wh=card.querySelector('.why'),cd=card.querySelector('details.nyctxd');
    var x={open:!!(o&&o.open),ctx:!!(cd&&cd.open),free:fr?fr.value:'',why:wh?wh.value:'',focus:null,s:0,e:0};
    [['free',fr],['why',wh]].forEach(function(p){if(p[1]&&a===p[1]){x.focus=p[0];x.s=p[1].selectionStart;x.e=p[1].selectionEnd}});
    x.busy=x.open||!!x.free||!!x.why||!!x.focus||Object.keys(NYARM).some(function(k){return k.indexOf(card.dataset.id+'|')===0})
      // listed in an open bulk preview is being worked on too
      ||!!(NYBULK&&card.dataset.ws===NYBULK&&card.querySelector('button.accept'));
    snap[card.dataset.id]=x;
  });
  return snap;
}
function nyRestore(host,snap){
  Array.prototype.forEach.call(host.querySelectorAll('.nycard'),function(card){
    var x=snap[card.dataset.id];if(!x)return;
    var o=card.querySelector('details.other');if(o&&x.open)o.open=true;
    var cd=card.querySelector('details.nyctxd');if(cd&&x.ctx)cd.open=true;
    var fr=card.querySelector('.free'),wh=card.querySelector('.why');
    if(fr)fr.value=x.free;if(wh)wh.value=x.why;
    var f=x.focus==='free'?fr:x.focus==='why'?wh:null;
    if(f){f.focus();try{f.setSelectionRange(x.s,x.e)}catch(e){}}
  });
  Object.keys(NYARM).forEach(function(k){var b=nyFind(k);
    if(b)nyShowArmed(b,NYARM[k].label);else{clearTimeout(NYARM[k].timer);delete NYARM[k]}});
}
function nyDrop(id){
  LAST.needsYou=(LAST.needsYou||[]).filter(function(d){return d.id!==id});
  LAST.notices=(LAST.notices||[]).filter(function(d){return d.id!==id});
  (LAST.needsYouGroups||[]).forEach(function(g){g.items=g.items.filter(function(d){return d.id!==id});g.count=g.items.length});
  delete NYERR[id];delete NYGONE[id];NYDONE[id]=1;
}
// ROUTINE NOTICES: below the decisions, folded, their own count - never in
// the decisions' count or the tab's. Open or folded is remembered.
var NYRO=localStorage.getItem('cel-ny-routine')==='1';
function nyNotes(notes,board){
  if(!notes.length)return '';
  return '<details class="nyroutine"'+(NYRO?' open':'')+'><summary>routine notices <span class="n">'+notes.length+'</span></summary>'+
    notes.map(function(d){return nyCard(d,board)}).join('')+'</details>';
}
async function nySend(card,body){
  var ctl=card.querySelectorAll('button,input');
  Array.prototype.forEach.call(ctl,function(c){c.disabled=true});
  var r;
  try{r=await post('/api/decide',body)}catch(e){r={ok:false,text:(e&&e.message)||String(e)}}
  toast(r.ok?(body.action==='drop'?'dropped':'answered'):r.text,r.ok);
  if(r.ok)nyDrop(body.id);else NYERR[body.id]=r.text;
  renderNeedsYou(true);refreshTabs();
}
function refreshTabs(){if(LAST)renderTabs(LAST)}
function renderNeedsYou(force){
  if(!LAST)return;
  var host=$('needsyou');
  // a card being worked on that is no longer open was closed elsewhere: keep
  // it, marked, in its group until the owner dismisses it
  var live={};(LAST.needsYou||[]).forEach(function(d){live[d.id]=1});
  var snap0=nySnap(host);
  Object.keys(snap0).forEach(function(id){
    if(snap0[id].busy&&!live[id]&&!NYDONE[id]&&NYSEEN[id]&&!NYGONE[id])NYGONE[id]=NYSEEN[id]});
  Object.keys(NYGONE).forEach(function(id){if(live[id])delete NYGONE[id]});
  var groups=(LAST.needsYouGroups||[]).map(function(g){return {workspace:g.workspace,urgent:g.urgent,items:nyMineItems(g.items)}});
  Object.keys(NYGONE).forEach(function(id){
    var d=NYGONE[id],g=groups.filter(function(x){return x.workspace===d.workspace})[0];
    if(!g){g={workspace:d.workspace,urgent:0,items:[]};groups.push(g)}
    g.items.push(d)});
  groups=groups.filter(function(g){return g.items.length});
  if(NYF&&!groups.some(function(g){return g.workspace===NYF}))NYF='';
  var notes=(LAST.notices||[]).filter(function(d){return !NYF||d.workspace===NYF});
  var board=!host.closest('#room');
  var sig=JSON.stringify([board,NYBY,NYF,NYBULK,NYC,NYERR,nyMineOn(),Object.keys(NYGONE),groups.map(function(g){return g.items.map(function(d){return [d.id,d.updated||'',d.urgent]})}),
    notes.map(function(d){return [d.id,d.updated||'']})]);
  // a refresh every few seconds must not close an open "other…" or disarm a
  // button mid-confirm: repaint only when something actually changed, and
  // then put back what the owner had open (nyRestore below)
  if(!force&&host.dataset.sig===sig)return;
  host.dataset.sig=sig;
  groups.forEach(function(g){g.items.forEach(function(d){if(!NYGONE[d.id])NYSEEN[d.id]=d})});
  var total=groups.reduce(function(a,g){return a+g.items.filter(function(d){return !NYGONE[d.id]}).length},0);
  if(!total&&!Object.keys(NYGONE).length&&!notes.length){host.innerHTML='';$('alerts-h').style.display='none';return}
  $('alerts-h').style.display='';
  // the Mine chip sits with what the page always shows: the group-by row on
  // the board (the v2 grid card hides the workspace chips), the chips in a list
  var mine=LAST.me?'<button class="chipbtn mine'+(nyMineOn()?' on':'')+'" data-mine="1" title="only what is routed to '+esc(LAST.me)+', or to nobody">mine</button>':'';
  var chips='<div class="nychips"><button class="chipbtn'+(NYF?'':' on')+'" data-ws="">all <b>'+total+'</b></button>'+
    groups.map(function(g){return '<button class="chipbtn'+(NYF===g.workspace?' on':'')+'" data-ws="'+esc(g.workspace)+'">'+
      esc(g.workspace)+' <b>'+g.items.filter(nyLive).length+'</b>'+(g.urgent?' <i class="u">!</i>':'')+'</button>'}).join('')+
    (board?'':mine)+'</div>';
  var shown=groups.filter(function(g){return !NYF||g.workspace===NYF});
  var head='<h2>decisions <span class="n">'+total+'</span></h2>'+chips;
  if(board){
    var items=[];shown.forEach(function(g){items=items.concat(g.items)});
    var bulk=shown.map(function(g){var nrec=g.items.filter(nyLive).filter(nyRec).length;
      return nrec?'<button class="bulk" data-ws="'+esc(g.workspace)+'">'+esc(g.workspace)+': accept all recommended ('+nrec+')</button>':''}).join('');
    var open=NYBULK&&shown.filter(function(g){return g.workspace===NYBULK})[0];
    host.innerHTML=head+
      '<div class="nyby">'+mine+' group by '+Object.keys(NYBYS).map(function(k){
        return '<button class="chipbtn'+(k===NYBY?' on':'')+'" data-by="'+k+'">'+esc(NYBYS[k].label)+'</button>'}).join('')+
        (bulk?'<span class="nybulks">'+bulk+'</span>':'')+'</div>'+
      (open?nyBulkPanel(open):'')+
      '<div class="nyboard">'+nyColumns(items).map(function(c){var n=c.items.filter(nyLive).length;
        return '<section class="nycol" data-col="'+esc(c.key)+'"><h4>'+esc(c.title)+(c.sub?' <span class="sub">\u00b7 '+esc(c.sub)+'</span>':'')+
          '<span class="n">'+n+'</span></h4>'+(c.items.length?c.items.map(function(d){return nyCard(d,true)}).join(''):'<div class="nyempty">nothing here</div>')+'</section>'}).join('')+'</div>';
    Array.prototype.forEach.call(host.querySelectorAll('.nyby button[data-by]'),function(b){
      b.onclick=function(){NYBY=b.dataset.by;localStorage.setItem('cel-ny-board',NYBY);renderNeedsYou(true)}});
  }else host.innerHTML=head+shown.map(function(g){
    var nrec=g.items.filter(nyLive).filter(nyRec).length;
    return '<details class="nygroup" data-ws="'+esc(g.workspace)+'"'+(NYC[g.workspace]?'':' open')+'>'+
      '<summary><span class="ws">'+esc(g.workspace)+'</span><span class="n">'+g.items.filter(nyLive).length+'</span>'+
      (nrec?'<button class="bulk" data-ws="'+esc(g.workspace)+'">accept all recommended ('+nrec+')</button>':'')+'</summary>'+
      (NYBULK===g.workspace?nyBulkPanel(g):'')+
      g.items.map(function(d){return nyCard(d,false)}).join('')+'</details>';
  }).join('');
  host.insertAdjacentHTML('beforeend',nyNotes(notes,board));
  var nr=host.querySelector('details.nyroutine');
  if(nr)nr.ontoggle=function(){if(nr.open===NYRO)return;NYRO=nr.open;localStorage.setItem('cel-ny-routine',NYRO?'1':'0');host.dataset.sig=''};
  var mb=host.querySelector('.chipbtn[data-mine]');
  if(mb)mb.onclick=function(){NYMINE=!nyMineOn();localStorage.setItem('cel-ny-mine',NYMINE?'1':'0');renderNeedsYou(true)};
  Array.prototype.forEach.call(host.querySelectorAll('.nychips .chipbtn[data-ws]'),function(b){
    b.onclick=function(){NYF=b.dataset.ws;localStorage.setItem('cel-ny-filter',NYF);renderNeedsYou(true)}});
  Array.prototype.forEach.call(host.querySelectorAll('details.nygroup'),function(dt){
    // a group drawn open fires a toggle of its own; only the owner's toggles
    // count, or every repaint would clear the signature and the next refresh
    // repaint again, losing typed text every few seconds
    dt.ontoggle=function(){if(dt.open===!NYC[dt.dataset.ws])return;
      if(dt.open)delete NYC[dt.dataset.ws];else NYC[dt.dataset.ws]=1;
      localStorage.setItem('cel-ny-collapsed',JSON.stringify(NYC));host.dataset.sig=''}});
  Array.prototype.forEach.call(host.querySelectorAll('button.bulk'),function(b){
    b.onclick=function(e){e.preventDefault();e.stopPropagation();NYBULK=NYBULK===b.dataset.ws?null:b.dataset.ws;renderNeedsYou(true)}});
  var cancel=host.querySelector('button.bulkcancel');
  if(cancel)cancel.onclick=function(){NYBULK=null;renderNeedsYou(true)};
  var bsend=host.querySelector('button.bulksend');
  if(bsend)bsend.onclick=async function(){
    var g=groups.filter(function(x){return x.workspace===bsend.dataset.ws})[0];
    // the ids, options and labels sent are exactly the ones the list above showed
    var items=g.items.filter(nyLive).filter(nyRec).map(function(d){var r=nyRec(d);return {id:d.id,option:r.n,label:r.label}});
    bsend.disabled=true;bsend.textContent='sending\u2026';
    var r,res=[];
    try{r=await post('/api/decide-bulk',{items:items});res=r.ok?JSON.parse(r.text).results:[]}catch(e){r={ok:false,text:(e&&e.message)||String(e)}}
    if(!r.ok)items.forEach(function(it){NYERR[it.id]=r.text});
    var ok=0;res.forEach(function(x){if(x.ok){ok++;nyDrop(x.id)}else NYERR[x.id]=x.error||'refused'});
    toast(ok+' of '+items.length+' answered',ok===items.length);
    NYBULK=null;renderNeedsYou(true);refreshTabs();
  };
  Array.prototype.forEach.call(host.querySelectorAll('.nycard'),function(card){
    var id=card.dataset.id;
    if(NYGONE[id]||card.classList.contains('readonly')){
      // closed elsewhere, or not this login's to answer: the text stays
      // readable, nothing here can send
      Array.prototype.forEach.call(card.querySelectorAll('.nyopts button,.nyact button,.nyact input'),function(b){b.disabled=true});
      var dm=card.querySelector('button.dismiss');
      if(dm)dm.onclick=function(){delete NYGONE[id];NYDONE[id]=1;renderNeedsYou(true)};
      return;
    }
    Array.prototype.forEach.call(card.querySelectorAll('button.close'),function(b){
      b.onclick=function(){arm(b,b.dataset.why,function(){nySend(card,{id:id,action:'drop',value:b.dataset.why})})}});
    Array.prototype.forEach.call(card.querySelectorAll('button.todo'),function(b){
      b.onclick=function(){arm(b,b.dataset.why,function(){nySend(card,{id:id,action:'todo',outcome:b.dataset.outcome})})}});
    var nfm=card.querySelector('button.nfm');
    if(nfm)nfm.onclick=function(){
      var v=card.querySelector('.why').value.trim();if(!v){toast('say why it is not for you',false);return}
      arm(this,'not for me',function(){nySend(card,{id:id,action:'todo',outcome:'not_for_me',value:v})})};
    Array.prototype.forEach.call(card.querySelectorAll('button.opt,button.accept'),function(b){
      b.onclick=function(){arm(b,b.dataset.label,function(){nySend(card,{id:id,action:'answer',option:+b.dataset.n,label:b.dataset.label})})}});
    var sb=card.querySelector('button.send');
    if(sb)sb.onclick=function(){
      var v=card.querySelector('.free').value.trim();if(!v){toast('type an answer',false);return}
      arm(this,v,function(){nySend(card,{id:id,action:'answer',value:v})})};
    var db=card.querySelector('button.drop');
    if(db)db.onclick=function(){
      var v=card.querySelector('.why').value.trim();if(!v){toast('give a reason',false);return}
      arm(this,'drop',function(){nySend(card,{id:id,action:'drop',value:v})})};
  });
  nyRestore(host,snap0);
  // optional host hook after each repaint (v2.js does not define one)
  if(typeof nyAfterRender==='function')nyAfterRender(host);
}
