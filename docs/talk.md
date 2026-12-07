# Talk

Talk lets the owner talk an idea through with a product's lead by voice, on
the dashboard's **Talk** screen (`/talk`). The voice reads that product's
backlog, its plan and spec pages and its open pull requests, and drafts items
as the owner settles on them. When the talk ends, the transcript and every
draft go to `<product>-lead` in one inbox message. The lead turns the drafts
into proposed items, ranks them and replies, and the reply shows on the Talk
screen beside the talk.

The voice only reads and drafts. Adding, ranking, signing off and dropping
items stays with the lead (`core/roles/lead.md`, "A talk from the owner").

## Using it

1. Open the dashboard's Talk screen and pick a product. A product needs a lead
   (`lead: true` in `workspace.yaml`, see [backlog.md](backlog.md)) to take a
   talk.
2. Press **Start talking** and allow the microphone. Speak; the transcript and
   the drafts fill in as you go.
3. Press **End talk**, or leave the screen. A talk also ends on its own after
   its minutes (10 by default).
4. The screen says where the talk went. The lead's answer appears under
   "Talks about <product> and the lead's replies" when it arrives, and you
   get one routine notice in Decisions (kind `talk`, grouped per product).

**Check the connection** opens a short real voice session and waits for a
reply. This is the only check that proves the key can talk: a model list and
a token mint both succeed on a key whose credit is used up.

## What the voice can do

| Tool | What it does |
|---|---|
| `list_backlog` | the product's items in rank order (`cel backlog list --product <p>`) |
| `show_item` | one item whole (`cel backlog show <id> --product <p>`) |
| `list_pages`, `read_page` | the product's plan and spec pages (below) |
| `list_open_prs` | the open PRs in the product's repos |
| `draft_item` | collects a draft (title, why, criteria) for the lead; writes nothing |

Every tool call is answered by the dashboard server, for the product the talk
was started for. The browser holds the voice session, so it passes each call
to `POST /api/talk/tool`. The server never takes the product from the call:
a call that names another product, an item id that is not `b<n>`, or a page
the product does not have is refused.

A product's plan and spec pages are the `.md`, `.html` and `.txt` files in
`<ws>/.cel/products/<p>/pages/`. In a workspace that builds only this
product, they also include `<ws>/.cel/pages/` and `<ws>/.cel/specs/`.

## Who started a talk

Only a talk the owner starts on the dashboard reaches the lead. The server
decides this once, when it grants the talk, from the grant request itself,
never from anything the page or the model says later. A talk counts as the
owner's only when all of these hold:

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

## The key

Talk uses Gemini Live. The Google key is `GEMINI_API_KEY`, set in a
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

With no key, the screen says so in one line and offers no talk. A key Google
refuses, or one with no credit left, ends the attempt with one plain line
saying what to fix.

## Spend

Spend is counted against a monthly cap. A talk is counted at its full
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

A connection check counts as two minutes, reserved the same way. The month
is the calendar month in UTC. Past the cap, Talk is refused with one line
saying the month's spend, the cap and the day it resets.

The rate is Gemini 4 Live's audio rate from Google's pricing page,
<https://ai.google.dev/gemini-api/docs/pricing>, read 2026-12-07: audio in
USD 0.005 a minute plus audio out USD 0.018 a minute, so USD 0.023 for each
minute of talk. Text the model reads (the system prompt, tool results) is
billed by Google per token on top of that and is not in the figure.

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

When a talk ends:

- The owner's transcript (`Owner` and `Voice` lines) and drafts are written to
  `<ws>/.cel/products/<p>/lead/talks/<date>-<id>.md`.
- One message goes to `<p>-lead` from `talk`. It starts `TALK <id>:` and
  holds the drafts, the transcript (cut at 60,000 characters, with the
  rest in the file) and how to answer.
- If nothing was said and nothing was drafted, nothing is sent.

A talk is marked ended before it is handed over, so a second End (another
tab, a retry) sends nothing, and a draft the voice makes after the end is
not kept. An owner's talk that never reached End is handed over once by the
sweep (see Spend), with its drafts and the transcript as the page last sent
it (with each alive beat), and the message and file say it ended without End.

The lead answers with `cel talk reply <id> --file answer.md` (or `--text`).
Only the product's lead seat may, as for `cel backlog add`, and only for a
talk of its own product. The answer is kept beside the transcript as
`<date>-<id>.reply.json`, and the Talk screen shows it for that talk. The
owner is told by one routine notice (`cel inbox notice talk`, group key
`talk:<product>`): it never asks him to choose and never counts as needing
him. A second answer to the same talk replaces the first.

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
`tools/dash/talk-gemini.mjs`). In the browser it is an entry in `PROVIDERS` in
`tools/dash/app/src/voice.ts`. Adding a provider adds one of each. The Talk
screen, the tools, the spend and the handoff do not change. `talk.provider`
in the box config picks it.
