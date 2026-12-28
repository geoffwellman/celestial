# shellcheck shell=bash
# cel serve preview: run an open pull request's head on this box so someone can try
# it before it merges - any agent, any repo that declares how it previews.
#
#   cel serve preview <repo>#<pr> [--port N] [--ttl 8h] [--workspace W] [--no-wait]
#               [--qa <focus>] [--head <sha>]
#   cel serve preview <repo>#<pr> [--qa <focus>] --stop
#   cel serve preview --list [--json]
#
# The repo says how in workspace.yaml, in a `preview:` block with two
# optional steps:
#
#   repos:
#     - name: widget
#       preview:
#         setup: "bun install --frozen-lockfile"     # in the checkout, every start
#         seed:  "cp -a ~/widget-data {data}"         # fills the preview's own data dir
#         cmd:   "bun run dev -- --mock --host {host} --port {port} --data {data}"
#         env:   { MODE: mock }
#         url:   "http://{host}:{port}"
#         pages: [{ name: home, path: / }]           # optional: the pages `cel qa record` shoots (lib/qa-record.sh)
#         signin: { ... }                            # optional: how a recording signs in (lib/qa-record.sh); a preview never does
#
# {port}, {port+N}, {host} (the box's tailnet address) and {data} are
# substituted in all of them.
#
# WHOSE PR. On Forgejo a preview runs the PR head's own code only when the PR is this workspace's own (solo_pr_author_ok):
# opened by the workspace's account, or by a login repos[].pr_authors lists; a stranger's PR is refused before its head is
# fetched. GitHub is unchanged. The PR is read through the forge (forge_pr_view), GitHub or Forgejo, and its head is fetched
# from the workspace's own remote as refs/pull/<n>/head and must be the head the forge named. A key the preview: block does
# not read is refused before any forge call.
# NO SPEND BY CONSTRUCTION. Every step runs under `env -i`: the caller's
# environment - provider keys, gateway tokens, GH_TOKEN, the workspace env -
# never reaches it; only PATH, HOME, LANG and the block's own env do. A
# checkout that TRACKS a .env or .dev.vars file is refused, because the app
# would load its keys from disk instead. This is environment containment, not
# network isolation: a repo whose cmd reaches a paid API with no key in its
# environment must say --mock (or its equivalent) in that cmd.
#
# Each preview is a `cel serve` server (a systemd unit, memory-accounted, TTL
# and idle reaping by the steward), so it is never one of the "unledgered"
# servers. The steward also stops a preview whose PR is closed or merged, and
# removes its checkout.
#
# A QA AGENT'S PREVIEW (`--qa <focus>`, core/roles/pr-qa.md) is its own: its
# name, unit, checkout and record carry the focus, so it never shares or
# stops anyone's plain preview of the same PR, and `--head <sha>` refuses to
# run any head but the one the agent was started for. Retiring the agent
# (`cel gc`, reviewer_checkout_release in lib/run.sh) stops it and removes
# its checkout through preview_qa_stop.
[ -n "${_CEL_PREVIEW:-}" ] && return 0
_CEL_PREVIEW=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/serve.sh
. "${BASH_SOURCE[0]%/*}/serve.sh"
# shellcheck source=lib/review-policy.sh
. "${BASH_SOURCE[0]%/*}/review-policy.sh"   # review_focus_valid: a QA agent's focus
. "${BASH_SOURCE[0]%/*}/forge.sh"          # forge_pr_view, forge_whoami, forge_repo: the PR, through GitHub or Forgejo

_preview_state() { printf '%s/previews' "$(_serve_state)"; }
# WHOSE PR'S CODE RUNS HERE, on Forgejo. A preview runs the PR head's own code, so on Forgejo it runs only a PR that is
# this workspace's own (solo_pr_author_ok, lib/workspace.sh): opened by its account, or by a login repos[].pr_authors
# lists. A stranger's PR is refused, the refusal cel pr land gives. GitHub is unchanged: its PRs run here as they always
# have, colleagues' included. <me> is the account (forge_whoami); when it cannot be read, only the listed authors pass.
_preview_me() { # <wsdir> <repo> -> the workspace's login on that repo's forge, or nothing
  forge_whoami "$1" "$2" 2>/dev/null | jq -r '.login // ""' 2>/dev/null || true
}
_preview_ours() { # <wsdir> <repo> <author> -> 0 when the PR may run here
  local desc
  desc="$(forge_repo "$1" "$2" "$1/repos/$2" 2>/dev/null)" || return 1
  [ "$(jq -r .provider <<<"$desc")" = forgejo ] || return 0
  solo_pr_author_ok "$1" "$2" "$3" "$(_preview_me "$1" "$2")" >/dev/null
}
# owner/name as the repo's forge names it (forge_repo); fails when no forge does.
_preview_slug() { # <wsdir> <repo>
  local d
  d="$(forge_repo "$1" "$2" "$1/repos/$2")" || return 1
  jq -r '"\(.owner)/\(.repo)"' <<<"$d"
}
# The PR's state as the steward's preview sweep reads it: OPEN, CLOSED or MERGED; nothing when the forge cannot say.
_preview_pr_state() { # <wsdir> <repo> <pr>
  forge_pr_view "$1" "$2" "$3" 2>/dev/null | jq -r '(.state // "") | ascii_upcase'
}
# A block with a key cel does not read is refused before any forge call: a typo such as `page:` would otherwise drop the
# block without a word (ws_repo_preview_unknown, lib/workspace.sh).
_preview_check_keys() { # <wsdir> <repo>
  local bad
  bad="$(ws_repo_preview_unknown "$1" "$2" say)" || die "cel serve preview: cannot read $2's preview block in workspace.yaml - nothing started"
  [ -z "$bad" ] || die "cel serve preview: $2's preview block has key(s) cel does not read: $(_preview_lines "$bad"). Fix workspace.yaml - nothing started"
}
_preview_lines() { local s="${1//$'\n'/; }"; printf '%s' "$s"; } # <lines> -> them on one line, "a; b"
_preview_host() { # the address a phone or laptop on the tailnet reaches
  if [ -n "${CEL_PREVIEW_HOST:-}" ]; then printf '%s' "$CEL_PREVIEW_HOST"; return; fi
  # shellcheck source=lib/dash.sh
  . "${BASH_SOURCE[0]%/*}/dash.sh"
  dash_host
}
_preview_port_free() { ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
# A block of ten from 4600 because a
# preview is often several processes ({port+N}).
_preview_alloc_port() {
  local base="${CEL_PREVIEW_PORT_BASE:-4600}" i ok
  while [ "$base" -le 65525 ]; do
    ok=1
    for i in 0 1 2 3 4 5 6 7 8 9; do _preview_port_free $((base + i)) || { ok=0; break; }; done
    [ "$ok" -eq 1 ] && { printf '%s' "$base"; return 0; }
    base=$((base + 10))
  done
  return 1
}
_preview_subst() { # <string> <port> <host> <data>
  local s="$1" n
  while [[ "$s" =~ \{port\+([0-9]+)\} ]]; do n="${BASH_REMATCH[1]}"; s="${s//\{port+$n\}/$(($2 + n))}"; done
  s="${s//\{port\}/$2}"; s="${s//\{host\}/$3}"
  printf '%s' "${s//\{data\}/$4}"
}
# A cel serve name (<=48 chars). A QA agent's carries `-qa-<focus>` whole;
# the repo part is cut to make room for it.
_preview_name() { # <repo> <pr> [qa-focus] -> a cel serve name
  local r suffix="-pr$2${3:+-qa-$3}" keep
  r="$(printf '%s' "$1" | tr -c 'A-Za-z0-9_.-' '-')"
  if [ -z "${3:-}" ]; then
    r="preview-${r:0:30}$suffix"
    printf '%s' "${r:0:48}"; return 0
  fi
  keep=$((48 - 8 - ${#suffix})); [ "$keep" -ge 1 ] || keep=1
  r="preview-${r:0:$keep}$suffix"
  printf '%s' "${r:0:48}"
}
_preview_meta() { printf '%s/%s.json' "$(_preview_state)" "$1"; }

_preview_wsdir() { # [workspace] -> wsdir, captured by the callers: its refusal is on stderr
  if [ -n "${1:-}" ]; then registry_require "$1"
  else ws_current || die_err "cel serve preview: not inside a workspace - cd into one, or pass --workspace <name>"
  fi
}

# Stop one preview and remove what it made: the server, its checkout, its
# data and the fetched ref. Quiet about pieces already gone. A record that is
# partial, empty or corrupt removes NOTHING on disk: the checkout path must be
# absolute and end in .cel/previews/<name>, and the repo absolute, before any
# rm or git runs - a missing key read as "null" or "" would otherwise be a
# path relative to wherever the caller stands. A server that will not stop
# keeps its record and checkout and fails the call (status 1): the next
# caller or steward sweep tries again, rather than leaving a server running
# with nothing on record.
_preview_teardown() { # <name>
  local name="$1" meta repodir wt rec
  meta="$(_preview_meta "$name")"
  # A permanent server is never a preview's to stop, whatever record shares
  # its name: only `cel serve stop` by its owner or a person ends it.
  if [ "$(jq -r '.permanent // false' "$(_serve_file "$name")" 2>/dev/null)" = true ]; then
    c_warn "cel serve preview: $name is a registered permanent server - not stopped; cel serve stop $name (its owner or a person) ends it"
    return 1
  fi
  if [ -f "$(_serve_file "$name")" ] && ! serve_stop "$name" >/dev/null 2>&1; then
    c_warn "cel serve preview: could not stop $name - its record and checkout are kept so the next sweep retries"
    return 1
  fi
  [ -f "$meta" ] || return 0
  repodir="$(jq -r '.repodir // empty' "$meta" 2>/dev/null || true)"
  wt="$(jq -r '.worktree // empty' "$meta" 2>/dev/null || true)"
  if [[ "$repodir" == /* ]] && [[ "$wt" == /*/.cel/previews/"$name" ]]; then
    if [ -d "$wt" ]; then
      git -C "$repodir" worktree remove --force "$wt" 2>/dev/null || rm -rf -- "$wt"
    fi
    _worktree_record_drop "$repodir" "$wt"
    rm -rf -- "$wt.state"
    git -C "$repodir" update-ref -d "refs/cel/preview/$name" 2>/dev/null || true
  else
    c_warn "cel serve preview: $name's record names no checkout of its own - removed the record only"
  fi
  rm -f -- "$meta"
}

# A QA agent's preview goes when the agent does: stopped, its checkout, data,
# private HOME and ref removed. Quiet when there is none; status 1 when its
# server would not stop (its record stays, and the steward's preview_sweep
# stops it once no agent of that name is live).
preview_qa_stop() { # <repo> <pr> <qa-focus>
  local name; name="$(_preview_name "$1" "$2" "$3")"
  [ -f "$(_preview_meta "$name")" ] || [ -f "$(_serve_file "$name")" ] || return 0
  _preview_teardown "$name" || return 1
  c_ok "stopped the $3 QA preview of $1#$2"
}

preview_start() { # <wsdir> <repo> <pr> <port|0> <ttl-seconds> <wait 0|1> [qa-focus] [head]
  local wsdir="$1" repo="$2" pr="$3" port="$4" ttl="$5" wait="$6" qa="${7:-}" want="${8:-}"
  local cmd; cmd="$(ws_repo_preview "$wsdir" "$repo" cmd)"
  _preview_check_keys "$wsdir" "$repo"
  [ -n "$cmd" ] || die "cel serve preview: repo '$repo' declares no preview.cmd in workspace.yaml - add
    preview: { cmd: \"<how to start it, with --mock>\", url: \"http://{host}:{port}\" }
  under that repo (optional: setup, seed, env)."
  local repodir="$wsdir/repos/$repo"
  [ -d "$repodir" ] || die "cel serve preview: no checkout of '$repo' at $repodir"
  local slug; slug="$(_preview_slug "$wsdir" "$repo")" \
    || die "cel serve preview: cannot tell which forge '$repo' is - nothing started"
  local view state head author shown
  view="$(forge_pr_view "$wsdir" "$repo" "$pr")" || die "cel serve preview: $slug#$pr not found"
  state="$(jq -r '.state // ""' <<<"$view")"; head="$(jq -r '.head_sha // ""' <<<"$view")"
  author="$(jq -r '.author // ""' <<<"$view")"; shown="$(jq -r '(.state // "unreadable") | ascii_upcase' <<<"$view")"
  [ "$state" = open ] || die "cel serve preview: $slug#$pr is $shown - only an open PR is previewed"
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || die "cel serve preview: $slug#$pr names no head commit - nothing started"
  _preview_ours "$wsdir" "$repo" "$author" \
    || die "cel serve preview: $slug#$pr was opened by '${author:-?}', not this workspace's account nor an author repos[].pr_authors lists - on Forgejo its code does not run on this box; $(solo_pr_author_hint "$repo" "$author"). Nothing started"
  [ -z "$want" ] || [ "$head" = "$want" ] \
    || die "cel serve preview: $slug#$pr is at ${head:0:12}, not ${want:0:12} - the PR moved since that head; run the head you were started for, or say so and ask for a new round. Nothing started"

  local name meta
  name="$(_preview_name "$repo" "$pr" "$qa")"; meta="$(_preview_meta "$name")"
  # The same head already running is the same preview: the answer is its url.
  if [ -f "$meta" ] && [ "$(jq -r .head "$meta")" = "$head" ] && [ -f "$(_serve_file "$name")" ]; then
    c_ok "$repo#$pr is already previewing ${head:0:12}"
    jq -r '.urls[]' "$meta"; return 0
  fi
  # A moved head (or a dead server) starts over from the new head.
  _preview_teardown "$name"

  # No maintenance from this fetch: it would race the worktree add below
  # (lib/run.sh reviewer_checkout_make).
  git -C "$repodir" -c maintenance.auto=false fetch -q origin "+refs/pull/$pr/head:refs/cel/preview/$name" \
    || die "cel serve preview: could not fetch $slug#$pr"
  [ "$(git -C "$repodir" rev-parse "refs/cel/preview/$name")" = "$head" ] \
    || die "cel serve preview: fetched head is not the PR's head ${head:0:12} - the PR moved; run it again"
  _preview_serve_at "$wsdir" "$repo" "$pr" "$slug" "$repodir" "$name" "$head" "$port" "$ttl" "$wait" "$qa"
}

# THE PREVIEW OF ONE COMMIT, once its commit is known: the worktree at that commit, its run script, its cel serve
# server and its record. <name> is the cel serve name, <commit> what runs, and <pr>/<slug> name the PR it is for. A QA
# focus makes it a QA agent's (its own HOME). Dies on refusal, so a caller that must survive that runs it in a subshell.
#
# A PREVIEW THAT IS SIGNED IN TO (<user> and <secret>, only ever given by a recording, lib/qa-record.sh) is kept from
# everyone else. It is told to listen on this machine only ({host} is 127.0.0.1), and its seed and cmd get a private, empty HOME
# (setup keeps the real one for its install cache, and is not given the login). The login reaches the app as
# CEL_SIGNIN_USER, CEL_SIGNIN_SECRET and the block's signin.env, through a file only this user can read that is removed
# as it is read, after setup. cel puts it on no command line, which any user of the box can list. The app's output is
# passed through tools/preview/mask.mjs, so the secret reaches no journal.
_preview_serve_at() { # <wsdir> <repo> <pr> <slug> <repodir> <name> <commit> <port|0> <ttl-seconds> <wait 0|1> [qa-focus] [user] [secret]
  local wsdir="$1" repo="$2" pr="$3" slug="$4" repodir="$5" name="$6" head="$7" port="$8" ttl="$9" wait="${10}" qa="${11:-}"
  local user="${12:-}" secret="${13:-}"
  local cmd meta wt data
  cmd="$(ws_repo_preview "$wsdir" "$repo" cmd)"
  meta="$(_preview_meta "$name")"; wt="$wsdir/.cel/previews/$name"; data="$wt.state/data"
  mkdir -p "$wsdir/.cel/previews"
  _worktree_record_drop "$repodir" "$wt"
  git -C "$repodir" worktree add -q --detach "$wt" "$head" \
    || die "cel serve preview: could not check out ${head:0:12} at $wt"
  # recorded now, so a refusal below (or a failed start) can find and remove it
  mkdir -p "$(_preview_state)"
  jq -n --arg name "$name" --arg repodir "$repodir" --arg worktree "$wt" \
    '{name:$name,repodir:$repodir,worktree:$worktree}' > "$meta"
  local secrets
  secrets="$(git -C "$wt" ls-files | grep -E '(^|/)(\.env(\..*)?|\.dev\.vars)$' | grep -vE '\.(example|sample|template)$' || true)"
  if [ -n "$secrets" ]; then
    _preview_teardown "$name"
    die "cel serve preview: $slug#$pr tracks $(printf '%s' "$secrets" | head -1) - the app would load keys from it; refusing"
  fi

  if [ "$port" = 0 ]; then
    port="$(_preview_alloc_port)" || die "cel serve preview: no free block of 10 ports from ${CEL_PREVIEW_PORT_BASE:-4600}"
  else
    _preview_port_free "$port" || die "cel serve preview: port $port is in use"
  fi
  local host login="$wt.state/signin.env"
  if [ -n "$secret" ]; then host=127.0.0.1; else host="$(_preview_host)"; fi
  mkdir -p "$wt.state"
  # THE RUN SCRIPT, written once and run by the unit: setup, seed, a
  # localhost forward when the app listens on the tailnet address (remote
  # clients such as Moshi reach the box's localhost through ssh), then the cmd.
  local run="$wt.state/run.sh" k v kv step
  if [ -n "$secret" ]; then
    (
      umask 077
      {
        printf 'export CEL_SIGNIN_USER=%q CEL_SIGNIN_SECRET=%q\n' "$user" "$secret"
        while IFS= read -r kv; do
          [ -n "$kv" ] || continue
          k="${kv%%=*}"; v="$(_preview_subst "${kv#*=}" "$port" "$host" "$data")"
          [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { c_warn "cel qa record: skipping preview.signin.env entry $k" >&2; continue; }
          v="${v//\{user\}/$user}"; printf 'export %s=%q\n' "$k" "${v//\{secret\}/$secret}"
        done < <(ws_repo_preview_signin_env "$wsdir" "$repo")
      } > "$login"
    ) || { _preview_teardown "$name"; die "cel qa record: could not write the test login for $slug#$pr - nothing started"; }
  fi
  {
    printf '#!/bin/bash\nset -e\ncd %q\n' "$wt"
    printf 'mkdir -p %q\n' "$data"
    # A QA agent's preview gets a private, empty HOME under its own state dir
    # (removed with it): the app it runs cannot read ~/.config tokens or a
    # CLI's saved login. A plain preview keeps the real HOME, as before.
    local phome="$HOME"
    if [ -n "$qa$secret" ]; then phome="$wt.state/home"; printf 'mkdir -p -m 700 %q\n' "$phome"; fi
    printf 'exec env -i PATH=%q HOME=%q LANG=C.UTF-8 TERM=dumb CEL_PREVIEW=1 PORT=%q' "$PATH" "$phome" "$port"
    while IFS= read -r kv; do
      [ -n "$kv" ] || continue
      k="${kv%%=*}"; v="${kv#*=}"
      [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { c_warn "cel serve preview: skipping preview.env entry $k"; continue; }
      printf ' %s=%q' "$k" "$(_preview_subst "$v" "$port" "$host" "$data")"
    done < <(ws_repo_preview_env "$wsdir" "$repo")
    printf ' bash -c %q\n' "$(
      for step in setup seed; do
        v="$(ws_repo_preview "$wsdir" "$repo" "$step")"
        if [ -n "$v" ]; then
          v="$(_preview_subst "$v" "$port" "$host" "$data")"
          # a caller that records (CEL_PREVIEW_SETUP_IN_SLOT=1) runs the step through the box's build slot: an install is a
          # build. The slot is the box's, so it is taken under the real HOME; a sign-in's seed still runs under its own.
          if [ "${CEL_PREVIEW_SETUP_IN_SLOT:-0}" != 1 ]; then printf '%s\n' "$v"
          elif [ -z "$secret" ]; then printf '%q box build-slot -- bash -c %q\n' "$CEL_ROOT/bin/cel" "$v"
          elif [ "$step" = setup ]; then printf 'HOME=%q %q box build-slot -- bash -c %q\n' "$HOME" "$CEL_ROOT/bin/cel" "$v"
          else printf 'HOME=%q %q box build-slot -- env HOME=%q bash -c %q\n' "$HOME" "$CEL_ROOT/bin/cel" "$phome" "$v"; fi
        fi
        if [ "$step" = setup ] && [ -n "$secret" ]; then
          printf '. %q; rm -f -- %q\nexec > >(exec node %q) 2>&1\n' "$login" "$login" "$CEL_ROOT/tools/preview/mask.mjs"
        fi
      done
      if [ -n "$secret" ]; then
        v="$(jq -r '.seed // ""' <<<"$(ws_repo_preview_signin "$wsdir" "$repo")")"
        [ -z "$v" ] || printf '%s\n' "$(_preview_subst "$v" "$port" "$host" "$data")"
      fi
      if [ "$host" != 127.0.0.1 ] && [ "$host" != localhost ]; then
        printf 'node %q %q %q &\n' "$CEL_ROOT/tools/preview/forward.mjs" "$port" "$host"
      fi
      # the last line, not exec'd: a cmd may be several statements
      printf '%s\n' "$(_preview_subst "$cmd" "$port" "$host" "$data")"
    )"
  } > "$run"
  chmod 700 "$run"

  local url; url="$(_preview_subst "$(ws_repo_preview "$wsdir" "$repo" url)" "$port" "$host" "$data")"
  [ -n "$url" ] || url="http://$host:$port"
  local -a urls=("$url")
  [ "$host" = 127.0.0.1 ] || [ "$host" = localhost ] || urls+=("http://localhost:$port")

  # in a subshell: serve_start refuses with `die`, which would exit before the
  # rollback, leaving a record with no server (running:false, url down)
  ( CEL_SERVE_WORKTREE="$wt" serve_start "$name" "${CEL_INBOX_ME:-$(id -un)}" "$(ws_name "$wsdir")" "$ttl" "$port" -- "$run" ) \
    || { _preview_teardown "$name"; die "cel serve preview: could not start the server - nothing is left running or recorded"; }
  jq -n --arg name "$name" --arg repo "$repo" --arg slug "$slug" --argjson pr "$pr" --arg head "$head" \
    --arg repodir "$repodir" --arg worktree "$wt" --arg wsdir "$wsdir" --argjson port "$port" --arg qa "$qa" \
    --args '{name:$name,repo:$repo,slug:$slug,pr:$pr,head:$head,repodir:$repodir,worktree:$worktree,wsdir:$wsdir,port:$port,urls:$ARGS.positional}
      + (if $qa != "" then {qa:$qa} else {} end)' \
    "${urls[@]}" > "$meta"

  if [ "$wait" = 1 ]; then
    local i code=000 limit="${CEL_PREVIEW_WAIT:-300}"
    for ((i = 0; i < limit; i += 2)); do
      code="$(curl -s -o /dev/null -m 3 -w '%{http_code}' "$url" 2>/dev/null || true)"
      case "$code" in 2*|3*|401|403|404) break ;; esac
      sleep 2
    done
    case "$code" in
      2*|3*|401|403|404) c_ok "$repo#$pr (${head:0:12}) is up" ;;
      *) c_warn "cel serve preview: $url did not answer in ${limit}s - journalctl --user -u cel-serve-$name" ;;
    esac
  else
    c_ok "$repo#$pr (${head:0:12}) starting - journalctl --user -u cel-serve-$name"
  fi
  # LAST LINES: the urls, which are the point of having run this.
  printf '%s\n' "${urls[@]}"
}

preview_list_json() {
  local f out='[]' name
  for f in "$(_preview_state)"/*.json; do
    [ -f "$f" ] || continue
    name="$(jq -r .name "$f")"
    out="$(jq --slurpfile m "$f" --arg up "$([ -f "$(_serve_file "$name")" ] && echo 1)" \
      '. + [$m[0] + {running: ($up == "1")}]' <<<"$out")"
  done
  printf '%s\n' "$out"
}

cmd_preview() {
  local target="" port=0 ttl=28800 ws="" stop=0 list=0 json=0 wait=1 qa="" want=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --port) port="${2:-}"; shift 2; [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -gt 0 ] && [ "$port" -le 65535 ] || die "cel serve preview: bad --port" ;;
      --ttl) ttl="${2:-}"; shift 2; ttl="${ttl%h}"; [[ "$ttl" =~ ^[1-9][0-9]*$ ]] || die "cel serve preview: --ttl wants hours (8h)"; ttl=$((ttl * 3600)) ;;
      --workspace) ws="${2:-}"; shift 2 ;;
      --qa) qa="${2:-}"; shift 2; review_focus_valid "$qa" qa || die "cel serve preview: $(review_focus_refusal "$qa" qa)" ;;
      --head) want="${2:-}"; shift 2; [[ "$want" =~ ^[0-9a-f]{40}$ ]] || die "cel serve preview: --head wants the full 40-character commit SHA" ;;
      --stop) stop=1; shift ;;
      --list) list=1; shift ;;
      --json) json=1; shift ;;
      --no-wait) wait=0; shift ;;
      -*) die "cel serve preview: unknown option $1" ;;
      *) [ -z "$target" ] || die "cel serve preview: one <repo>#<pr> at a time"; target="$1"; shift ;;
    esac
  done
  if [ "$list" -eq 1 ]; then
    if [ "$json" -eq 1 ]; then preview_list_json; return; fi
    preview_list_json | jq -r '.[] | [ "\(.repo)#\(.pr)\(if .qa then " qa " + .qa else "" end)", .head[0:12], (if .running then "running" else "stopped" end), .urls[0] ] | @tsv' \
      | while IFS=$'\t' read -r a b c d; do printf '%-28s %-13s %-8s %s\n' "$a" "$b" "$c" "$d"; done
    return
  fi
  [[ "$target" =~ ^([A-Za-z0-9_.-]+)#([0-9]+)$ ]] \
    || die "usage: cel serve preview <repo>#<pr> [--port N] [--ttl 8h] [--no-wait] [--qa <focus>] [--head <sha>] | <repo>#<pr> [--qa <focus>] --stop | --list"
  local repo="${BASH_REMATCH[1]}" pr="${BASH_REMATCH[2]}"
  if [ "$stop" -eq 1 ]; then
    if [ -n "$qa" ]; then
      local qname; qname="$(_preview_name "$repo" "$pr" "$qa")"
      [ -f "$(_preview_meta "$qname")" ] || [ -f "$(_serve_file "$qname")" ] || { c_warn "no $qa QA preview of $repo#$pr"; return 0; }
      preview_qa_stop "$repo" "$pr" "$qa"; return 0
    fi
    local name; name="$(_preview_name "$repo" "$pr")"
    [ -f "$(_preview_meta "$name")" ] || [ -f "$(_serve_file "$name")" ] || { c_warn "no preview of $repo#$pr"; return 0; }
    _preview_teardown "$name"; c_ok "stopped the preview of $repo#$pr"; return 0
  fi
  local wsdir; wsdir="$(_preview_wsdir "$ws")" || exit 1
  preview_start "$wsdir" "$repo" "$pr" "$port" "$ttl" "$wait" "$qa" "$want"
}
