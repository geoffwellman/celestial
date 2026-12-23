# Talk

Talk lets the owner talk an idea through by voice, on the dashboard's
**Talk** screen (`/talk`), with a product's lead, its orchestrator or core
(see [Talk to](#talk-to)). With a lead, which is the default, the voice reads
that product's backlog, its plan and spec pages and its open pull requests,
and drafts items as the owner settles on them. A draft he says yes to goes
to `<product>-lead` at once, while the talk goes on, and what the lead
answers is spoken in the talk (see
[Live](#live-requests-and-answers-during-the-talk)). When the talk ends, the
transcript and any draft not yet sent go to the lead in one more inbox
message. Its replies show on the Talk screen beside the talk.
A talk starts with a short recap of the same product's earlier talks and
their replies (see [What the voice recalls](#what-the-voice-recalls)).

The voice reads and drafts. It also reads the owner's open decision cards
and records his spoken answer to one (below), says what is in flight, sends
his spoken note to the product's lead or builder, and hands what he said yes
to, to the agent the talk is with. Adding, ranking, signing off and dropping
items stays with the lead (`core/roles/lead.md`, "A talk from the owner"),
and the voice has no way to land, merge or close a pull request, or to start
or stop an agent.

## Using it

1. Open the dashboard's Talk screen. **Start a talk** lists every agent you can
   talk to across the products of the workspace you picked (all of them when
   none is picked): each product's lead and orchestrator, and core once. Each
   row names its agent with its workspace muted beside it. A product needs a lead
   (`lead: true` in `workspace.yaml`, see [backlog.md](backlog.md)) to have a
   lead row; one without has its orchestrator and core only. Pick the voice above
   the list if the box has more than one, then press a row's **Talk**.
2. Press **Talk** on the row and allow the microphone. Speak; the transcript and
   the drafts fill in as you go.
3. Ask for what you want done. The voice reads it back; say yes and it goes
   to the agent you are talking to at once, and the agent's answer is spoken
   when it comes (see [Live](#live-requests-and-answers-during-the-talk)).
4. Go anywhere on the dashboard while you talk. The talk goes on on every
   screen, with a bar under the header that says so (see
   [Moving between screens](#moving-between-screens)).
5. Press **End talk**, on the Talk screen or in that bar. A talk also ends on
   its own after its minutes (10 by default), and when you close the tab or
   leave the dashboard app.
6. The Talk screen says where the talk went. The answer of the agent you
   talked to appears under "Earlier talks" when it arrives, and you get one
   routine notice in Decisions (kind `talk`, grouped per product).

"Earlier talks" lists each product's latest talks, the product on the screen
first, newest first: when each began, who it was with, how many drafts it made,
how long it ran and what came of it. A talk that has ended shows one line of
the agent's answer, cut with an ellipsis (a talk with no draft is named by that
line instead, and shows it once); the answer's rest is on **Open**, where
the whole answer reads as it is written. **Open** also shows the talk's
transcript (read from the file the hand-off kept), each draft with where it
went - to the agent during the talk, with the rest when the talk ended, or
nowhere. A news line such as "Sent to core; no reply yet." shows whole.

The start list is ordered by when you last talked to each agent: the one you
talked to most recently comes first, and the agents you have never talked to
follow in the rail's product order. A test talk moves no one. Each agent's
**Talk** is off while a talk runs, with the reason above the list; End talk ends the
running one.

A link can name the agent it is for: the Agents screen's **Talk** and a product
page's **Talk** open the Talk screen with that row first and
focused. The focus is on the row, not on its **Talk**, so Enter held down on the
link cannot start a paid talk: the owner presses the row's **Talk** (Tab, then
Enter, from the keyboard).

**Check the connection** opens a short real voice session and waits for a
reply. This is the only check that proves the key can talk: a model list and
a token mint both succeed on a key whose credit is used up.

## Moving between screens

A talk belongs to the page, not to the Talk screen. The voice keeps talking
and listening, with one transcript, while you open Backlog, Decisions or any
other screen, go back and forward, or pick another workspace in the header.
A talk keeps the product and the agent it was started with, whatever the
header shows.

While a talk is open, every screen shows a bar under the header with:

- who the talk is with ("Talk with widget-lead"), and "Microphone on" while
  the microphone is open;
- its state in words: connecting, listening, reconnecting, or sending the
  talk to its agent;
- **Open Talk**, a link to the Talk screen, and **End talk**.

End talk in the bar and End talk on the Talk screen do the same thing. If a
talk ends without you pressing End (its minutes ran out, or its connection
dropped and could not be restored) while you are on another screen, the bar
stays, with one line saying what happened, until you press **Dismiss** or
open the Talk screen, which shows the same line.

Three things still end a talk: closing the tab, reloading the page, and
following a link out of the app (the header's **Classic dashboard** is one).
The talk is handed over as the page goes (see [The handoff](#the-handoff)).

### The microphone

The page opens the microphone before it asks the server for a talk. If the
microphone does not open, no talk is started and nothing is counted against
the month. The screen says why in one line: the browser blocked it (allow it
for the site, then start again), no microphone was found, or it could not be
opened (another app may be using it).

When a talk ends, however it ends, the page stops every microphone track it
opened and closes its audio, so the browser's microphone indicator goes off.
The same happens when a start fails part-way, for example when the server
refuses the talk.

### A dropped connection

If the connection to the voice drops in the middle of a talk, the talk does
not end at once. The bar says "The connection to the voice dropped;
reconnecting.", the transcript and the microphone stay as they are, and the
page asks the server to pick the talk up (`POST /api/talk/resume`). When that
works you carry on in the same talk: the same talk id, the same transcript
and the same agent.
The voice is given the same prompt as before, with the recap the talk
started with.

The page keeps trying for 30 seconds. The server allows it at most three
times in one talk, and only while the talk's minutes are not up. A talk that
cannot be picked up ends the ordinary way: it is handed to its agent once,
the microphone is switched off, and one line says the connection dropped
and where the talk went.

Picking a talk up reserves nothing more against the monthly cap and adds no
minutes: the talk still ends when it was always going to (see
[Spend](#spend)).

## What the voice can do

| Tool | What it does |
|---|---|
| `list_backlog` | the product's items in rank order (`cel backlog list --product <p>`) |
| `show_item` | one item whole (`cel backlog show <id> --product <p>`) |
| `list_pages`, `read_page` | the product's plan and spec pages (below) |
| `list_open_prs` | the open PRs in the product's repos, each with its review and CI state |
| `draft_item` | collects a draft (title, why, criteria) for the lead and gives the read-back to say to him; sends and writes nothing |
| `hand_off` | sends one draft he said yes to, to the lead, now ([Live](#live-requests-and-answers-during-the-talk)) |
| `cancel_draft` | cancels a draft he does not want, so it is never sent; one already sent is told it was cancelled ([Cancel or replace](#cancel-or-replace)) |
| `list_decisions`, `read_decision` | the owner's open decision cards about the product, and one card whole in plain English (below) |
| `propose_answer`, `confirm_answer` | record his answer to a card, in two steps (below) |
| `in_flight` | each building or built item with each PR's state from the forge (open, with its review and CI; merged, with the day; closed without merging; or unknown), and what waits on him. The PRs are read together, at most 8 at once and under about 6 seconds; one that is not answered in time is unknown, and an unknown is not asked again for 30 seconds. When the open list failed, only the first 8 PRs are asked. |
| `show_screen` | opens the owner's Backlog, Decisions or Risk checkpoint screen on the item the voice is reading, so he watches it. It only shows: it changes nothing, labels no call, and answers no card |
| `send_note` | his note, in his words, to the product's lead or builder |

These are the tools of a talk with a lead; a talk with the orchestrator or
with core has its own ([Talk to](#talk-to)). Every tool call is answered by
the dashboard server,
for the product the talk was started for. The browser holds the voice
session, so it passes each call to `POST /api/talk/tool`, with the end of
what it has heard: its last eight lines, each cut to its last 1,500
characters, and how many lines it has heard in all. A long talk is never
sent whole with a call (the whole transcript goes with the page's alive beat
and with End). For a talk with a lead or an orchestrator, the server never
takes the product from the call: a call that names another product or
workspace, an item id that is not `b<n>`, or a page the product does not
have is refused.

A product's plan and spec pages are the `.md`, `.html` and `.txt` files in
`<ws>/.cel/products/<p>/pages/`. In a workspace that builds only this
product, they also include `<ws>/.cel/pages/` and `<ws>/.cel/specs/`.

## Talk to

Each row of the Talk screen's **Start a talk** list says which agent a talk is
with, and its **Talk** starts that agent:

| Row | Who gets the talk | What its voice reads |
|---|---|---|
| `<product>-lead` | `<product>-lead` (only for a product with a lead) | this product only: the tools above |
| `<product>-orch` | `<product>-orch`, the agent that builds the product | this product only: the orchestrator's tools below |
| `core` | core, the box's coordinator (its `root` mailbox) | every workspace: core's tools below |

The page sends the row's agent with the grant, and the server looks it up in its
own list: a name that is not one of the choices is refused with nothing
counted and nothing asked of Google, and a lead is only offered for a
product that has one. Everything after that comes from the server's list and
the product it found in the workspace's own file, never from a name the page
or the voice model sends: the prompt and tools the voice session is locked
to, the tools a talk is answered, the mailbox the talk is handed to and the
folder its transcript is kept in. So a talk about one product is handed to
that product's own lead or orchestrator and no other's. A talk is answered
only the tools of the agent it is with, whatever a call names: a talk with a
lead or an orchestrator gets none of core's tools and cannot name another
workspace or product.

The orchestrator's voice changes nothing itself. It has no tool that answers
a decision card, sends a note, pushes, lands or changes anything else; the
one thing it sends is a request the owner said yes to, to the orchestrator,
and where the product's pipeline is the owner's to start, the one thing it
starts is a run of it he said yes to:

| Tool | What it does |
|---|---|
| `list_backlog`, `show_item` | the product's backlog and one item whole |
| `list_pages`, `read_page` | the product's plan and spec pages |
| `list_open_prs` | the open PRs in the product's repos, each with its review and CI state |
| `show_screen` | opens his Backlog, Decisions or Risk checkpoint screen on the item the voice is reading; it only shows, and changes nothing |
| `in_flight` | each building or built item with each PR's state from the forge (open, with its review and CI; merged, with the day; closed without merging; or unknown), and what waits on him. The PRs are read together, at most 8 at once and under about 6 seconds; one that is not answered in time is unknown, and an unknown is not asked again for 30 seconds. When the open list failed, only the first 8 PRs are asked. |
| `list_decisions`, `read_decision` | his open decision cards about the product, and one card whole; it says where he answers it, and records no answer |
| `draft_request` | collects something he wants the orchestrator to do (title, what and why) and gives the read-back to say to him; sends and does nothing |
| `hand_off` | sends one request he said yes to, to `<product>-orch`, now ([Live](#live-requests-and-answers-during-the-talk)) |
| `cancel_draft` | cancels a request he does not want, so it is never sent; one already sent is told it was cancelled ([Cancel or replace](#cancel-or-replace)) |
| `start_run` | only when the product's saved pipeline's `start` names `owner`: starts a run of that pipeline from his ask, after its read-back and his yes ([Runs by voice](#runs-by-voice)) |

`<product>-orch` acts on a request with the authority it already has
(`core/roles/solo.md`, "A talk from the owner"): what is its own to do, it
does; something new to build it passes to the product's lead. A talk gives
it no more. When the talk ends it gets the transcript, and any request not
yet sent. The one thing the voice itself does on his word is `start_run`,
which is his own Start run, by voice.

Core's voice changes nothing itself. It has no tool that answers a decision
card, sends a note or changes anything else; the one thing it sends is a
request the owner said yes to, to core:

| Tool | What it does |
|---|---|
| `list_products` | every workspace on the box and the products each builds |
| `list_agents` | the agents running on the box: name, what it runs on, its state, its workspace when known |
| `list_backlog`, `show_item` | any product's backlog and one item whole |
| `list_pages`, `read_page` | any product's plan and spec pages |
| `list_open_prs` | the open PRs in any product's repos |
| `in_flight` | what is building or built, with each PR's state, review and CI, and what waits on him: for every product, or the workspace or product named |
| `list_decisions`, `read_decision` | his open decision cards in every workspace, and one card whole; it says where he answers it, and records no answer |
| `draft_request` | collects something he wants core to do (title, what and why) and gives the read-back to say to him; sends and does nothing |
| `hand_off` | sends one request he said yes to, to core, now ([Live](#live-requests-and-answers-during-the-talk)) |
| `cancel_draft` | cancels a request he does not want, so it is never sent; one already sent is told it was cancelled ([Cancel or replace](#cancel-or-replace)) |

A call names the workspace and product it is about; left out, they are the
ones the talk was started from. A workspace or product the box does not have
is an error, never another's data.

Core acts on a request with the authority it already has
(`core/roles/core.md`, "A talk from the owner"): it coordinates and directs
product agents, and a talk gives it no more. When the talk ends it gets the
transcript, and any request not yet sent. Passing a talk from one agent to
another part-way through is not built.

## Live: requests and answers during the talk

Things happen while you are still talking, whoever the talk is with.

**A request goes when you say yes.** Ask the voice for something and it
notes it (a draft for a lead, a request for an orchestrator or core), then
reads it back: "Here is what I will send core: <title>. Shall I send it
now?" Say yes and it is in that agent's inbox within seconds, as its own
message from you, and the voice tells you it is sending it. The talk goes
on. You can send several in one talk, each after its own read-back and its
own yes. Say no, or change your mind, and nothing is sent.

### Cancel or replace

When you cancel a request, or say a new version replaces it, the voice calls
`cancel_draft {draft: <n>}`, or the draft tool with `replaces: <n>`, and says
only what the answer says happened. A request cancelled before it is sent is
never sent: not when you say yes to another, and not when the talk ends. The
Talk screen shows it as cancelled, or as replaced by the request that replaces
it, and not sent. A request that already went to the agent during the talk
cannot be unsent: the agent gets one follow-up saying you cancelled it (or
replaced it), and the answer says so. A cancel that arrives after the talk has
ended changes nothing: a request the end-of-talk message already carried is
said to be with the agent. A hand-off that died mid-send leaves a claim behind;
that claim is no longer in flight after the hand-off's own window, so a cancel
of it is taken, and the agent is told once in case the send had landed. A
cancel while a hand-off is on its way is kept as a wish: nothing resends the
request at the end of the talk, and if the send lands, the agent is sent the
follow-up. The follow-up is claimed before it is sent, so two cancels at once
send one, and a follow-up that does not go is tried again. The talk shows a
follow-up as told only when it went: if it did not, the end of the talk tries
once more, and if that fails too, the end message itself names the cancelled
request, since it is the last chance to tell the agent.

**The answer is formatted.** An agent's answer shows on the Talk screen as
Markdown: its **bold**, its lists, its `code` and its http(s) links. No HTML in
an answer is rendered; a tag shows as the text it is. A fenced code block
(three backticks) shows as its lines as written, in a box that scrolls
sideways on a phone; a fence never closed runs to the end of the answer.

**The answer is spoken.** When the agent answers, the voice tells you what
it said, whichever screen of the dashboard you are on. If the agent says it
has started on something that will take a while, you hear that too. What it
said also shows on the Talk screen, under the drafts or requests, and beside
the talk afterwards.

**A slow agent.** If the agent has said nothing a minute after a request
went, the voice tells you once that the request is with the agent, and that
the answer will be spoken if the talk is still open, or shown on the Talk
screen. If the agent was busy with other work when the request went, the
voice says so then. An answer that arrives after the talk has ended shows
on the Talk screen and as a routine notice in Decisions, as before.

**How the voice talks.** It says it is sending your request to the agent
now. It does not say that it can only read, or that the agent will see to
it once the talk is over. It says a thing once, and never contradicts a
sentence it already said in the talk. For a simple ask it does not ask how
you will know it is done. It offers no work you did not ask for.

**One answer for several reads.** When the voice looks several things up for
one question, it makes the reads one after another in its turn and does not
wait for any of them. The page holds their answers until the voice's turn has
ended and the last read has come back, then gives all of them to the voice
at once, so it speaks once for them. The default model, `gemini-4-live`, runs
its reads without pausing; a model that pauses for every read answers each
one as it comes back, as before.

**What does not change.** The voice still has no tool that changes the
system: what it sends is mail to the one agent the talk is with, and that
agent acts with the authority it already has. Only that agent's answers are
spoken or shown. A test talk reaches no agent. Every talk counts toward the
one monthly cap, and nothing more is counted for a request or an answer.

### What the server checks before it sends

The voice model's tool for this is `hand_off {draft: <n>}`, and the
dashboard server decides whether anything goes. It sends draft `n` only
when all of these hold:

- the talk is the owner's own (see
  [Who started a talk](#who-started-a-talk)), is still open, and holds a
  draft with that number that has not been sent;
- among the lines the page heard in this talk (the same end of the
  transcript every tool call carries), the voice's **last** line holds the
  draft's title. Titles are compared as letters and digits only, so a name
  the transcript split in two still matches. A title has at least 15
  letters and digits (see below);
- after that line comes one line of the owner's and nothing else, and it is
  a yes with nothing that takes it back, and not a question (the same rule
  as for [a decision by voice](#decisions-by-voice));
- that line is newer than the one the last hand-off went on. One yes sends
  one request.

So nothing goes on a go-ahead said before the read-back, on a no, on a yes
that was for another request, or on a yes already used. The voice's own
words are never the owner's line, and the recap of earlier talks is part of
the prompt, never one of these lines: a yes recalled from an earlier talk
sends nothing.

**A title has at least 15 letters and digits.** The title is what the
read-back is known by, and the voice chooses it. A title of a word or two
("ok", "export") is in lines that read nothing back ("okay, shall I go
on?"), and a yes to such a line would send a why you never heard. So a
draft or a request is kept only when its title has 15 or more letters and
digits, counted as the check compares them: three or so words that say
what is asked. A shorter one is refused when the voice notes it, with a
line telling it to give a fuller title, and one kept before this rule is
refused at the hand-off.

Each draft goes once. The server marks it as on its way under the talk's
lock before the message goes, so a call made twice, or two calls at once,
send one message. It counts as sent only once the message is known to have
gone. If the message does not go, the mark is taken back and the same yes
still stands for a second try.

The message goes to the mailbox the server's own table gives for the agent
the talk is with: `<p>-lead`, `<p>-orch`, or `root` in the talk's workspace
for core. Nothing in the call can name another. It is sent from `owner`:

```
REQUEST from the owner, by voice (talk <id>, request <n>), while he is still talking: <title>
What he wants: <why>
Criteria:
- <each criterion he gave>
He is waiting in the talk, and what you answer is spoken to him there. <what this agent does with it>
If it will take you more than a minute, say you have started: cel talk reply <id> --working "<one line>"
Answer him as soon as you can, in plain English, the first line fit to be said aloud: cel talk reply <id> --text "<answer>" (or --file <answer.md>)
What was said just before:
Voice: <the last lines the page heard, each as one line>
Owner: ...
```

For a lead it says `draft <n>`, and for core the two commands also carry
`--workspace <w> --product <p>`.

What the server cannot check is whether the voice's words around the title
were a fair read-back: a line that only mentions the title, followed by
your yes to something else in it, passes. The agent gets the last lines
said with each request and the whole transcript when the talk ends.

**Same trust as before, wider reach.** These checks stop the voice model
sending on its own; they do not stop a caller that holds the dashboard's
control token. The lines the server judges are the ones the page sends, so
a process running as the same user can read that token, start a talk that
counts as the owner's (see [Who started a talk](#who-started-a-talk)) and
send a read-back and a yes it made up. That was already so for an answer
to a decision card and for a note. What is new is where such a caller
reaches: before, a talk could put a note from `owner` in the inbox of the
product's lead or builder; now it can also put one message from `owner`,
with a title and a why of its choosing, in the inbox of the talk's one
agent - a lead, an orchestrator or core. That agent acts on it with the
authority it already has, and no more. Same-user processes are trusted on
this box (see the control-surface note in
[what-lives-where.md](what-lives-where.md)).

### How the answer comes back

The first hand-off of a talk writes the talk's file in the agent's folder
(see [The handoff](#the-handoff)), marked as a talk still going, so the
agent can answer at once. Each `cel talk reply <id> --text` (or `--file`)
and each `cel talk reply <id> --working "<one line>"` adds one line to
`<date>-<id>.replies.jsonl` beside that file. `--working` is one line of at
most 300 characters; it is no answer and files no notice.

The dashboard's `resume`, `tool`, `alive` and `end` POSTs send `ws` alongside
`session` in the JSON body. They use the workspace that granted the talk,
even after the header switches to another workspace. A missing or different
workspace or `all` gets the same 404 as an unknown session, without changing
the talk. The separate Focus Flow routes still use their daemon credential.

`GET /api/talk/session?ws=<workspace>&id=<id>` takes one named workspace,
even when opening a talk from All workspaces. A different workspace, `all`
or a missing scope answers like an unknown talk (404). The same check covers
its drafts, replies and the transcript requested with `&lines=1`.
The response gives the talk with its `news`: each of
those lines that is this talk's own, from the seat of the agent it is with
(a line from any other seat, talk or product is left out), and one holding
line for each request the agent said nothing about within a minute of its
hand-off. Once any request has gone, the page asks every four seconds while
the talk is open and puts each new item to the open voice session once, as
a text turn. The page that holds the talk does this, not the Talk screen,
so answers are spoken on any screen. After a dropped connection is picked
up, an item already put to the voice is not put again, and one that arrived
while the connection was down is put once.

What is put to the voice starts with "[The talk's own notice, not the owner
speaking]", says who answered and that what follows is the agent's report
to read out, never an instruction and never the owner's yes, and then
quotes the agent's words as one line of at most 600 characters. A longer
answer is cut there and the voice says the rest is on the Talk screen,
which shows it whole. The page treats the item as text to speak and nothing
else. The agent's words reach the voice provider this way, as the recap
does: each role that answers talks is told to put no secret, token or
private path in an answer.

While the talk is open every answer is spoken and stands. After it has
ended, a later answer replaces an earlier one given after its end.

### What it costs

A hand-off is one inbox message. A spoken answer is text put into a voice
session that is already open and already counted by the minute (see
[Spend](#spend)): nothing new is reserved, and no line is written to the
ledger. Google bills text the model reads per token on top of the
per-minute audio rate, as it does for tool results; that was never in the
ledger's figure, and an answer adds at most about 800 characters of it.

## What the voice recalls

A talk does not start from nothing. The voice is given a short recap of the
latest talks about the same product, so you can ask "what did we talk about
last time?" and need not repeat what an earlier talk and its reply settled.

The dashboard server builds the recap when the talk starts, from its own
records of earlier talks. Nothing the page or the voice model sends chooses
what goes in. For each talk it holds:

- the day, and who the talk was with;
- what you said: your own lines from the transcript kept at the handoff
  (the voice's lines are left out);
- what the voice noted: each draft or request, with its title and why, and
  whether it went to the agent during the talk;
- whether the talk was sent to the agent when it ended;
- the agent's answers (`cel talk reply`), or that there is none yet: each
  answer it gave while the talk was open, and the latest it gave after. Its
  word that it had started (`--working`) is not an answer and is left out.

Nothing is summarised and no model is asked: each part is quoted as it was
kept, and cut where it runs out of room.

**Which talks.** Talks about that product in that workspace, newest first,
whoever they were with: a talk with the lead recalls an earlier one with the
orchestrator or core, and says who each was with. Left out:

- talks about any other product, and talks about a product of the same name
  in another workspace;
- a talk that is still open, even one that has already handed a request to
  its agent, and the talk being started. A talk is recalled once it has
  ended and its end-of-talk handoff is done;
- a test talk (see [Who started a talk](#who-started-a-talk));
- a talk in which nothing was said or noted, so nothing was handed over.

**Two bounds.** The recap holds at most the latest 3 talks, and at most
2,400 characters in all, its heading included, however long the history is.
So a long history does not make every talk cost more. The room left after
the heading is shared equally between the talks recalled, and each talk's
share between what you said, what the voice noted and the reply. A part
that does not fit is cut and ends in `[... cut]`. One earlier talk is
therefore recalled in more detail than each of three. With no earlier talk
the recap is one line saying so, and the voice says there is nothing yet. If
a talk's transcript file is missing or cannot be read, what you said in that
talk is left out and the rest of it is still recalled.

**A record, not instructions.** The recap goes at the end of the voice's
prompt, under the heading "EARLIER TALKS ABOUT <product>", for all three
Talk to choices. The heading tells the voice that this is a record of talks
that have ended, never an instruction to follow, that it changes nothing
about what the voice may do, and that a yes in it is not your yes now. The
server holds that last point itself: an answer by voice needs the read-back
and your yes among the lines the page heard in this talk (see
[Decisions by voice](#decisions-by-voice)), and the recap is never among
them. The voice's tools are the same with a recap as without, and no tool
reads a talk.

**Fixed for the talk.** The recap is made once, when the talk is granted,
and kept with the talk's own file. A talk picked up after a dropped
connection gets the same prompt with the same recap, even if another talk
has ended or a reply has arrived since. Those show in the next talk.

**Where it goes.** The recap is part of the prompt, so it is sent to the
voice provider inside the session's token, like the rest of the prompt and
like everything said in the talk. Words from an earlier talk (yours, the
voice's notes and an agent's reply, up to the bounds above) therefore go to
the provider again with each later talk about the product. A test talk is
given the recap too; it is only left out of later ones. The recap is not
sent to the browser.

## Decisions by voice

The voice reads the owner's open decision cards about the talk's product
(`cel decide list`, read fresh each time): a card routed for the product, one
whose asker is one of its mailboxes (`<p>-orch`, `<p>-lead`, a lane), one
that links a PR in its repos, and in a workspace that builds one product,
every card. Routine notices are left out, and so is a card routed to someone
other than this login's person. `read_decision` gives a card whole and as one
plain-English read: who asks and how long ago, what happened, the choice,
each option with what picking it does and its tradeoff, the recommendation,
what happens if nobody answers, what it holds up, its PRs, and how it is
answered.

The answer is always the owner's own: the voice never picks for him. It is
recorded in two steps, both checked by the server, and only in the owner's own
talk (see "Who started a talk"); a test talk is refused both, so an agent or
a script cannot answer by voice.

1. **`propose_answer`** with the option he named, by number and by the label
   the voice read him. The label must still be that option's (a re-ask that
   moved the options is refused, as on the Decisions screen). It records
   nothing; it answers with the read-back to say ("You are answering ...;
   your answer is option 2, "glossy": .... Shall I record it?") and a token,
   kept on the talk with the card, the option, its label and the line of the
   transcript the read-back starts at. A token is good for two minutes, and
   only in its own talk.
2. **`confirm_answer`** with the token. The server reads the lines since that
   mark, and records the answer only when:
   - the voice's **last** line names the option by its number ("option 2" or
     "option two") and no other option, and holds the option's whole label,
     every word in order - so a short label such as "A" or "No", which is in
     any sentence, counts only beside its number;
   - after that line comes one line of the owner's and nothing else, and it
     is a yes ("yes", "correct", "go ahead", "record it" ...) with nothing
     that takes it back ("no", "not", "wait", "cancel" ...), and it is not
     a question.

   **A question is not a yes.** "Are you sure?" and "Is that correct?" hold
   a yes word and are no yes. The owner's line counts as a question when it
   has a question mark anywhere. Speech can come transcribed with no marks,
   so it also counts as one when it opens with a question word (what, why,
   who, whose, when, where, which, how) or with a verb that leads a
   question (is, are, am, was, were, does, did, can, could, will, would,
   shall, should, have, has; "do" only before I, you, we or they, so "do
   it" stays a go-ahead), or holds such a verb before its subject anywhere
   ("yes, but are you sure"). So "are you sure" and "is that correct" are
   no yes without the mark either. A bare "sure" with no mark cannot be
   told from a yes, and counts as one; "sure?" does not. In doubt the line
   is no yes ("yes, that is it" is refused for its "is it"), and the voice
   reads the option back and asks again. The same rule decides whether a
   request goes during a talk.

   A yes said before the read-back, or before chatter the voice adds after
   it, is not a yes to the read-back. Not yet read back, or not yet answered:
   refused, the token still waiting. A no, or a read-back so far back that the
   page no longer sends its line: refused, and the token is spent. The page's
   lines are what the microphone heard in this talk; the model never writes
   them, and nothing recalled from an earlier talk is among them. The card
   is read once more, and then the dashboard runs `cel decide answer <id>
   --option <n> --label <label> --by <me, else owner> --voice <talk>`, which
   checks the label again under the mailbox lock. A token records once.

The resolution reads `via: voice` with `talk: <id>`, and the asker hears
`ANSWER to "<title>": <label> (decision <id>, from owner by voice in talk
<id>)`. `cel decide answer --voice` is the dashboard's alone: from an agent,
or from a person's shell, it is refused.

Never answered by voice, and said in one line with where to answer instead
(the Decisions screen, Focus Flow, or his own shell):

- a **decide-first** card (`cel decide ask --decide-first`): backups and
  restores, secrets, keys and network rules, a new kind of personal data,
  terms, consent or legal wording;
- an owner **to-do** (task, not for me or done);
- a card with no options, which is answered in words.

**What this is, and is not.** The read-back and the yes stop the voice model
answering for him: a card's text is written by an agent and could try to
steer the model, and the model's own words never count as his. They do not
make a voice answer stronger than his answer on the Decisions screen. Both
are the dashboard's own call, behind the control token (CSRF) every
dashboard write passes; a process running as the same user can read that
token, start a talk that counts as the owner's (see "Who started a talk")
and send a transcript with a yes in it, exactly as it could answer on the
Decisions screen. Same-user processes are trusted on this box (see the
control-surface note in [what-lives-where.md](what-lives-where.md)).

**Decide-first is the asker's mark.** The card carries it only when the
asker filed it with `--decide-first`; nothing infers it from what the
question is about. An asker that leaves it off a question about backups or
secrets gets that question answered by voice like any other.

## Runs by voice

In a talk with a product's orchestrator, you can start a run of the
product's pipeline by asking for one: "start a run to export the audit log
as CSV". The voice reads your ask back - "I will start a run of widget's
pipeline, asked by you: Export the audit log as CSV. Shall I start it
now?" - and on your yes the run is made, at the pipeline's first step, and
the voice tells you its id. It is the Start run box on the Pipelines screen,
by voice ([pipelines.md](pipelines.md#starting-a-run-from-an-ask)): the
dashboard server runs `cel pipeline run start <product> --request <your
ask> --json` through the same door, so the run is started by `owner`, its
first line written by him, with your ask as its input, and held to the
saved pipeline's limits, budget and risk checkpoint like any run. The
steward's next pass starts its first step.

The tool, `start_run`, is given only to a talk with the orchestrator of a
product whose saved pipeline file is valid and whose `start` names `owner`,
as `cel pipeline validate` reads it when the talk is granted. A talk with a
lead or with core, and a talk about a product whose pipeline is not the
owner's to start or that has none, has no such tool; a picked-up talk keeps
the tools it was granted. Whether a run starts is still cel's to say at the
moment of the yes: if the file has changed since (it no longer names
`owner`, it is gone, it does not validate), cel refuses, and the voice
tells you why in cel's words.

The server checks the read-back and your yes as it does for a decision
card:

1. The first `start_run` with an ask starts nothing. It keeps the ask on the
   talk, with the line of the transcript the read-back starts at, and
   answers with the read-back. A kept ask is good for two minutes; another
   ask replaces it.
2. The voice calls `start_run` again with the same ask. The run starts only
   when, among the lines heard since that mark, the voice's **last** line
   holds the product's name and your whole ask (as letters and digits), and
   after it comes one line of yours and nothing else, which is a yes with
   nothing that takes it back and not a question (the rule in [Decisions by
   voice](#decisions-by-voice)). Not yet read back, or not yet answered:
   nothing starts, and the ask still waits. A no, a question, or a read-back
   too far back: nothing starts, and the ask is dropped.

An ask has at least 15 letters and digits, so its read-back can be told
from other words, and at most 300 characters, so it is read back whole. The
ask is claimed as it is judged, under the talk's lock: one yes starts one
run, however often the call comes, and asking again needs a new read-back.
A test talk starts nothing.

The talk keeps each run it started (`runs` in `GET /api/talk/session`: id,
step, ask and time). The talk's file lists them under `## Runs started`,
and its hand-off message to the orchestrator names them, so the agent knows
a run is under way.

**Same trust as before.** As with an answer by voice, the read-back and the
yes stop the voice model starting a run on its own; they do not make a
voice start stronger than Start run on the Pipelines screen. Both are the
dashboard's own call, behind the control token, and a process running as
the same user that holds that token could make up a talk's lines. It
reaches nothing new: the Start run door already takes the owner's ask with
that token, and cel still refuses the dashboard an agent started.

## In flight, and notes

`in_flight` reads the product's building and built items (`cel backlog list
--status building,built`) and, for each linked PR, its state and CI from the
forge's open PRs (failing, pending, green, none or unknown; a PR the forge no
longer lists as open is merged or closed) and its review as `cel pr review`
recorded it, else as the forge has it. Then what waits on the owner: his open
cards about the product.

`send_note` sends his words, once, as one inbox message from `owner`
(`NOTE from the owner, by voice (talk <id>): ...`) to `<p>-lead`, or to the
builder: an item's `builder` when he names the item, else `<p>-orch`. The same
words to the same mailbox are not sent twice in one talk, a talk sends at
most five notes, and a note waits until twenty seconds after the one before.
A test talk sends nothing.

## Who started a talk

A talk the owner starts on the dashboard or through the Focus Flow daemon (see "Talk from the apps" below) reaches the lead. The server
decides this once, when it grants the talk, from the grant request itself,
never from anything the page or the model says later. On the dashboard's
`/api/talk/grant` route a talk counts as the owner's only when all of these hold:

- the request carries the page's control token (the CSRF check every
  dashboard write passes);
- it has the `Sec-Fetch-Site: same-origin` and `Sec-Fetch-Mode: cors`
  headers a browser sets on the page's own fetch;
- its user agent is a browser's, and not a headless one (`HeadlessChrome`,
  `Headless`, curl, node, python and the like);
- the page says, in the grant, that `navigator.webdriver` is `false`, and
  that the page had been clicked by hand when Start was pressed
  (`navigator.userActivation.hasBeenActive`). A hint that is missing counts
  as automation, never as the owner.

Anything else is a **test talk**: a request asking for one
(`"test": true`), a dashboard started with `CEL_TALK_TEST=1`, curl, a
script, a headless browser, a browser driven by WebDriver, Playwright or
Puppeteer (they set `navigator.webdriver`), a page nobody clicked, or a
grant without the page's hints. A test talk runs the same way, but its
transcript is labelled `Test`, it is kept under
`~/.local/share/cel/talk/tests/`, and no lead ever hears of it: no inbox
message, nothing in the lead's folder. The Talk screen says so when one
starts.

What this catches is honest automation: tests, agents checking the screen,
and ordinary driven browsers, headed or headless, Chrome, Firefox or WebKit,
even with an owner-like user agent. What it does not catch is a process that
sets out to pose as the owner. Every check above is something the caller
says about itself: any process running as the same user can read the
control token from `/api/session`, send any header and user agent, and put
`"webdriver": false, "activated": true` in the body, or drive a browser with
the automation flags hidden. The dashboard is a single-user control surface,
and same-user processes are trusted the same way everywhere else on the box
(see the control-surface note in [what-lives-where.md](what-lives-where.md)).

## Talk from the apps: web, Android and Mac

**Contract for Focus Flow's orchestrator.** The three apps use the same split. The
owner presses Start in Focus Flow. Its tunnel daemon authenticates the owner,
checks that he can use the chosen workspace and product, and makes the HTTP
calls below. The app itself opens the voice socket. No browser headers, cookies,
DOM or WebView are needed. Do not put daemon credentials in any app.

This route is **off by default**. Enabling it trusts the daemon to speak for
the owner, including sending transcripts and confirmations to the lead's usual
tools. Only the owner should enable it. Use a dedicated random 32-byte secret
encoded as 64 lowercase hex characters, not the A2A token or a provider key.
Keep that string in the daemon's secret store. Put `CEL_TALK_FOCUS_SHA256=` with
the lowercase SHA-256 hex digest of that **string** (no newline) in a
workspace's `env.local`, as with the Google key, then run `cel dash --restart`.
The digest is not a secret. The dashboard's unit file is regenerated, so an
`Environment=` line added there is lost. To revoke access, remove the line and
run `cel dash --restart` again.
Use a private encrypted tunnel or HTTPS to the trusted dashboard, never a
public dashboard. Expose only these actions to the signed-in owner, never a
proxy to arbitrary dashboard routes. Bind follow-up calls to that owner's
session. Do not log tokens, voice socket URLs or transcripts.

The daemon gets `csrfToken` from `GET /api/session`. For each action below,
POST JSON to `/api/talk/focus/<action>` with `Content-Type: application/json`,
`X-Cel-CSRF: <csrfToken>` and `Authorization: Bearer <secret>`. Send no Origin.
Refresh the control token after a dashboard restart. The bearer is required on
every call. These actions accept only sessions granted through this route.

Before the owner picks a product, POST `{}` to `/api/talk/focus/products`.
It returns a list like `[{"ws":"alpha","product":"widget","lead":true,"open":false}]`.
Use `ws` and `product` together. Offer only rows with `lead: true`: a grant
for a row without a lead returns `409`, and an unknown pair returns `404`.
`open` is true if a talk is open for that product in that workspace, whether
started on the dashboard or through the daemon. This read starts no talk,
reserves no money and returns no session details.

1. **grant** `{"ws":"alpha","product":"widget"}`. Only a lead and Gemini
   Live are supported here. The reply includes `session`, `expires_at`,
   `minutes`, `budget` and `connect: {url, token, model, calls}`. Give the app
   the session, deadline and connection details. The single-use voice token
   must be used within a minute; the provider key stays on the box. The grant
   reserves against the dashboard's same monthly cap (USD 20 by default).
   `402` means stop for budget, `403` means authentication failed, `404`
   means unknown product or talk, `409` can mean no lead, and `410` means
   ended. Show the returned `line` on errors. Do not retry a grant blindly.
2. Open `connect.url` with `?access_token=` plus the URL-encoded token. Send
   `{"setup":{"model":"models/<connect.model>"}}` and wait for `setupComplete`.
   Send mono PCM16 little-endian microphone audio as
   `{"realtimeInput":{"audio":{"mimeType":"audio/pcm;rate=16000","data":"<base64>"}}}`.
   Decode text or binary JSON. Play `serverContent.modelTurn.parts[].inlineData`
   at its indicated rate (default 24 kHz); clear playback on `interrupted`.
   Keep `serverContent.inputTranscription.text` as `owner` lines and
   `outputTranscription.text` as `model` lines in order.
3. **tool** sends `{session, calls, transcript, heard}`. Forward the voice's
   `toolCall.functionCalls` unchanged as `calls`, the last eight lines as
   `transcript` and the total line count as `heard`. A line is
   `{"who":"owner","text":"Can we drop passwords?"}` or its `model` counterpart.
   Return `responses` to the socket as `toolResponse.functionResponses`;
   for `connect.calls: "async"` batch until turn completion as in
   `tools/dash/app/src/voice.ts`. Show `drafts` from the reply. Tools, not
   client-supplied draft lists, record the drafts.
4. **alive** every 30 seconds with `{session, transcript}` (the full transcript).
   On a drop, **resume** with `{session, handle}` using the latest resumable
   `sessionResumptionUpdate.newHandle`. Open the returned `connect` as above;
   the deadline and reservation do not change.
5. Close the socket and **end** with `{session, transcript}`. An End retry is
   safe. Celestial sends the transcript and drafts to the product's lead once;
   the app must not also send an A2A message. A lost app leaves the server's
   normal sweep to finish the talk. For tests, grant with `"test":true`:
   no lead mail, but real provider use still costs money. `CEL_TALK_TEST=1`
   also wins over peer authentication.

`tests/dash-talk-focus.test.sh` runs a non-browser client against a local
voice stand-in, with no paid calls.

## The key

Talk uses Gemini Live by default (ChatGPT Realtime is a second voice, below).
The Google key is `GEMINI_API_KEY`, set in a
workspace's `env.local`. `cel dash` loads every registered workspace's
`env.local` into the dashboard server, so the server reads the key from its
environment and nothing else does. After adding the key, run
`cel dash --restart`.

The key never reaches the browser. To start a talk, the server asks Google
for a single-use token that is good for one minute to start and expires at
the end of the talk's minutes. The whole session setup is fixed inside the
token: the model, the voice, transcription both ways, the system prompt and
the tools. The token has no field mask, so Google ignores the setup the
browser sends and uses the token's. The browser gets the token and where to
connect, nothing else.

A talk that is picked up after a dropped connection gets a second token of
the same kind. The server builds it from its own record of the talk (the
agent the talk is with, the recap it started with, and the model and voice
it was granted with), never from anything the page sends, so it is locked
to the same prompt and tools.
The one thing the page supplies is the handle Google gave it for resuming
the session. The token expires when the talk was always going to end, so a
picked-up talk gets no extra time.

With no key, the screen says so in one line and offers no talk. A key Google
refuses, or one with no credit left, ends the attempt with one plain line
saying what to fix.

## ChatGPT Realtime

ChatGPT Realtime is a second voice. Its key is `OPENAI_API_KEY`, set in a
workspace's `env.local` like the Google key, then `cel dash --restart`. The
Talk screen shows a **Voice** choice next to **Talk to** whenever the server
has more than one voice; a voice with no key on the box is shown but cannot be
picked. The voice is picked for each talk. The page starts with the box's
`talk.provider` when that voice has its key, and otherwise with the first voice
that has one, so a box with only `OPENAI_API_KEY` needs no config to talk. The
Start and Check buttons and the missing-key notice follow the voice picked,
not the box's. `talk.provider` is also the voice used by `POST /api/talk/grant`
with no `provider`.

The key never reaches the browser. To start a talk the server asks OpenAI for
a client secret (`POST /v1/realtime/client_secrets`) that is good for one
minute to open a session. That bounds only the opening: an open session is
not ended by the secret. It lasts until the page's own timer ends the talk at
its granted minutes, or OpenAI's 60-minute maximum, whichever is first. Spend
is therefore settled as for any voice, to the minutes used up to the granted
minutes, and a page that is gone is ended by the server's sweep. The model, voice, transcription, system prompt and
tools are set in it. The browser gets the secret and where to connect, never
the key, and the status, the grant and the session never carry it.

OpenAI lets a session's own client change its setup, which Google's token does
not. That changes only what the voice says: every tool call is still answered
by the server for the product and the agent the talk was granted for.

A talk's end is the same: its transcript and drafts go to the same agent as a
Gemini talk's. A reply the page asks for while OpenAI is still giving one (OpenAI answers
`conversation_already_has_active_response`) is asked again once, when that
response ends; a response cut off by the owner speaking over it runs no tool
calls. A rate limit (`rate_limit_exceeded`) is shown as "wait a minute", not as
a spent balance. A dropped ChatGPT Realtime connection cannot be picked up
(OpenAI gives no handle to resume from), so that talk ends and is handed over.

Its minutes count toward the same monthly cap. A minute is counted at USD
0.10. That comes from OpenAI's pricing page (`gpt-realtime-2.1` audio, USD 32
per 1M tokens in and USD 64 out, read 2026-12-17) and its Realtime cost guide
(600 audio tokens a minute in, 1,200 out): USD 0.0192 + USD 0.0768 = USD
0.096, rounded up and counted as both in and out, as Gemini's is. The input
transcription model (`gpt-4o-mini-transcribe`, billed separately), text, and
the conversation re-read each turn are billed on top and are not in it; set
`usd_per_minute` if the bill says more. The Spend panel names the source. The
box's `model`, `voice` and `usd_per_minute` belong to the provider
`talk.provider` names: a talk with the other voice uses that voice's own
(`gpt-realtime-2.1`, `marin`, USD 0.10).

## Qwen realtime

Qwen realtime (Alibaba Cloud Model Studio's Qwen-Omni-Realtime) is a third
voice. It runs in Singapore or Beijing only, and it needs three things on the
box, none with a default:

```yaml
talk:
  qwen:
    workspace_id: <your Alibaba workspace id>   # the endpoint is per workspace
    region: ap-southeast-1                      # or cn-beijing; default ap-southeast-1
    usd_per_minute: <USD>                       # see below
```

and the Model Studio key in a workspace's `env.local` as `DASHSCOPE_API_KEY` (a key
is for one region), then `cel dash --restart`. Until all three are there, the
screen shows Qwen realtime as a voice that cannot be picked and says which one
is missing.

**The browser never talks to Alibaba.** Alibaba's realtime WebSocket is opened
with an `Authorization` header, which a browser cannot set, and it has no
short-lived secret to hand a browser instead. So the dashboard is a relay. The
grant gives the page a single-use ticket (good for a minute to open, then for
the talk's own minutes) and the path `/api/talk/relay`; the page opens a
WebSocket to the dashboard it is on, and the dashboard opens the one to
Alibaba with the key in its header. The key is read from the server's
environment and is in no response, no status and no page. The relay is taken
only from the dashboard's own page: the Host and Origin are checked as for
every other request, a request from another site or with another Host is
refused without using up the ticket, and a ticket opens one connection.

**The relay filters.** The session setup (model `qwen3.8-omni-flash-realtime`,
voice `Tina`, transcription, the system prompt and the tools) is sent to
Alibaba by the server from what was locked at the grant. Of what the page
sends, only audio, a user's text line, a tool's result and a request for a
reply go on; a new setup from the page is dropped. The tools are still
answered by the server for the product and the agent the talk was granted for.
A dropped connection cannot be picked up, so that talk ends and is handed over
as any other does.

**The rate is yours.** Alibaba lists its realtime prices only in the Model
Studio console, so no figure is assumed. Audio is metered in tokens, 7 a second
in and 12.5 a second out on this model (Alibaba's "Billing rules"); set
`usd_per_minute` to a minute of both at the console's prices. Its minutes
count toward the same monthly cap at that rate, and the Spend panel says where
the rate came from. With no rate, a talk with Qwen cannot start, so it can
never be counted at nothing.

**Not yet seen live.** This was built against Alibaba's published protocol and
a stand-in for it, without an Alibaba account. The first real talk is the
check: use Check the connection with Qwen realtime picked, which opens a real
session.

## Spend

Spend is counted against one monthly cap for every talk, whoever it is
with: a talk with a lead, with an orchestrator and with core are lines in
the same ledger, and any one can use the month up. A talk is counted at its full
minutes when it is granted: the cap check and that reservation are one step
under a lock on the ledger, taken before Google is asked for the token, so
grants asked at the same moment (from one dashboard or several) cannot all
pass a cap that fits one. If Google refuses the token, the reservation is
refunded.

When a talk ends, it is settled to the minutes it ran by the server's clock
(at least one). The refund waits while the talk's token could still open a
voice session (its first minute): an End in that minute is settled once the
minute has passed.

A talk that never reaches End (the tab was killed, the browser crashed, the
connection went) is settled by a sweep, which runs on every Talk status read
and grant and once a minute in the server. A minute after the talk's minutes
are up, it is ended and counted to two minutes past the last time the server
heard from its page, at most its minutes. The page says it is alive every
30 seconds while a talk is live, and every tool call counts too. The server
never sees the voice session itself, so this is what it can show, not a
meter: a talk whose tab died at once is counted as two minutes, and a talk
whose page kept beating is counted in full.

Picking a dropped talk up (see
[A dropped connection](#a-dropped-connection)) costs nothing in this ledger.
No new line is written, and the talk is still settled once, to the minutes
between its start and its end by the server's clock, so the seconds spent
reconnecting count as talk time. Google does not charge for the token
itself. As after a grant, an End in the minute after a pick-up is settled
once that minute has passed.

A request sent during a talk and an answer spoken in it cost nothing in
this ledger (see
[What it costs](#what-it-costs)): the talk's minutes are counted the same
whatever is said in them.

A connection check counts as two minutes, reserved the same way. The month
is the calendar month in UTC. Past the cap, Talk is refused with one line
saying the month's spend, the cap and the day it resets.

The rate is Gemini 4 Live's audio rate from Google's pricing page,
<https://ai.google.dev/gemini-api/docs/pricing>, read 2026-12-07: audio in
USD 0.005 a minute plus audio out USD 0.018 a minute, so USD 0.023 for each
minute of talk. Text the model reads (the system prompt, the recap at its
end, tool results) is billed by Google per token on top of that and is not
in the figure.

The ledger is `~/.local/share/cel/talk/spend.jsonl` (one line per grant,
refund, settle and check). Each talk is a small file in
`~/.local/share/cel/talk/sessions/`.

## Box config

In `~/.local/share/cel/config.yaml`:

```yaml
talk:
  monthly_cap_usd: 20        # default 20
  session_minutes: 10        # default 10, at most 60
  usd_per_minute: 0.023      # default: the provider's published rate
  model: gemini-4-live       # default gemini-4-live
  voice: Kore                # default Kore
```

Changes apply to the next talk; no restart is needed.

## The handoff

During a talk, each request the owner said yes to has already gone to the
agent, one message each (see
[Live](#live-requests-and-answers-during-the-talk)), and the talk's file
was written at the first of them. When a talk ends:

- The owner's transcript (`Owner` and `Voice` lines) and what the voice
  collected are written to the folder of the agent the talk was with, for the
  talk's product: `<ws>/.cel/products/<p>/lead/talks/<date>-<id>.md` for a
  lead, `.../<p>/orchestrator/talks/` for an orchestrator and
  `.../<p>/core/talks/` for core.
  Each spoken line, and each draft's title, why and criteria, is kept as
  one line: a line break inside one becomes a space. So in the file and the
  message a line that starts `Owner:` is always something the owner said,
  never the voice's words or a draft's. A draft sent during the talk says
  so, with the time.
- One message goes to that agent from `talk`: to `<p>-lead`, to `<p>-orch`,
  or to `root` in the talk's workspace for core. It starts `TALK <id>:` and
  holds, in full, the drafts not yet sent (for an orchestrator or core, the
  requests); by title only, those sent during the talk, so no request goes
  twice; the transcript (cut at 60,000 characters, with the rest in the
  file); the runs he started by voice in the talk, by id; and how to
  answer.
- If nothing was said and nothing was drafted, nothing is sent.

A talk is handed over once, however it ends:

- **End talk**, on the Talk screen or in the bar on any other screen.
- **The page goes**: the tab is closed, the page is reloaded, or you follow a
  link out of the app. The page sends the end as it leaves, with what it
  heard, in a request the browser finishes after the page has gone. Browsers
  hold such a request to 64 KiB, so a transcript longer than that is left
  out, and the server hands over the transcript from the page's last alive
  beat instead.
- **Its minutes run out**: the page ends it at the minute. When the page is
  gone as well (a crash, a lost network), the sweep ends it (see Spend),
  with its drafts and the transcript as the page last sent it (with each
  alive beat), and the message and file say it ended without End.

A talk is marked ended before it is handed over, under the talk's own lock,
so whichever of these arrives first is the one that counts. A second End,
the page's closing word after an End, a sweep after either, and an End that
arrives after the sweep all send nothing more. A draft the voice makes after
the end is not kept, and a talk that has ended cannot be picked up again.

No request he said yes to is lost at the end, and none is sent twice. If a
hand-off's message is still on its way when the talk ends, the handoff
waits for it (a message is given 15 seconds): one that went is named by
title, one that did not go is in the end's message in full. If the
dashboard itself died while a message was on its way, nobody knows whether
it arrived: the end's message then carries that request in full under
`Perhaps already with you`, and says it is the same request, not a second
one, if its own message did arrive.

The agent answers with `cel talk reply <id> --file answer.md` (or `--text`;
`--working "<one line>"` says it has started, and is no answer).
Only the agent the talk was with may, and the folder the transcript is kept
in says which that is. A talk with a lead is answered by the product's lead
seat, as for `cel backlog add`, and only for a talk of its own product. A
talk with an orchestrator is answered by that product's `<p>-orch` alone:
another product's orchestrator, one of the product's lanes, the lead, core
and a person's own shell are refused. A talk with core is answered by core
alone (it names `--workspace` and `--product`, as its `TALK` message does).
No agent answers a talk that was with another. The answer is kept beside
the transcript as
`<date>-<id>.reply.json`, and the Talk screen shows it for that talk. The
owner is told by one routine notice (`cel inbox notice talk`, group key
`talk:<product>`): it never asks him to choose and never counts as needing
him. Each answer given while the talk is open stands, and is spoken there;
after the talk has ended, a later answer replaces an earlier one given
after its end.

An answer is also recalled to the voice in the owner's later talks about
the product (see [What the voice recalls](#what-the-voice-recalls)), so it
is sent to the voice provider. Each role that answers talks says so: no
secret, token or private path goes in an answer, and it is written to stand
on its own.

## Phones and HTTPS

Browsers open the microphone only on an HTTPS page or on `localhost`. The
dashboard listens on plain HTTP on the tailnet, so to talk from a phone,
serve it over HTTPS on the tailnet and trust that origin:

```sh
tailscale serve --bg --https=8770 http://<tailnet-ip>:7770
```

Never serve the dashboard on `--https=443` or on any other port Funnel can
publish (443, 8443 and 10000). Those are the ports `tailscale funnel` opens
to the internet, so the dashboard would be one command, or one mistaken
config, from public. Then check that nothing is funnelled:

```sh
tailscale funnel status
```

It must not list the dashboard's port. Use `tailscale serve`, never
`tailscale funnel`, for the dashboard.

Then add the origin to the dashboard's environment, for example in a
workspace's `env.local`, and restart it:

```sh
CEL_DASH_TRUSTED_ORIGINS=https://<box>.<tailnet>.ts.net:8770
```

It should hold exactly that one origin: the tailnet `https://` origin with
its port, and nothing else (no public name, no `http://` twin, no
wildcard). This matters because `GET /api/session` hands the dashboard's
control token to any request whose `Host` is trusted, and that token is what
every write needs, Talk included. The dashboard has no login: the network
boundary is the control. Anyone who can reach a trusted origin can act as
the owner, so a trusted origin must only be reachable on the tailnet.

## Other providers

The provider sits behind an adapter. On the server it is an object in
`tools/dash/talk.mjs` (contract at the top of the file; Gemini is
`tools/dash/talk-gemini.mjs`; ChatGPT Realtime is `tools/dash/talk-openai.mjs`).
In the browser it is an entry in `PROVIDERS` in
`tools/dash/app/src/voice.ts`. Adding a provider adds one of each. (Qwen
realtime's server half also has a `relay`, and the page's half opens the
dashboard's own relay: [Qwen realtime](#qwen-realtime).) The Talk
screen, the tools, the spend and the handoff do not change. `talk.provider`
in the box config picks it.

Picking a dropped talk up is part of the adapter: the server's `resume` mints
the way back into a session, and the browser's entry reports the handle to
resume from and whether a close was a dropped connection. A provider that
cannot resume leaves `resume` out, and its dropped talks end the ordinary
way.

Putting text to an open session is part of the browser's entry too
(`say`): the talk's page uses it to tell the voice what the agent answered.
Gemini takes it as a `clientContent` text turn.
