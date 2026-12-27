# shellcheck shell=bash
# Reads workspace.yaml and renders everything derived from it: the policy block
# injected into agents, the CLAUDE.md block rendered into repos, and the
# per-repo skill symlinks. A "wsdir" is the directory holding workspace.yaml.
[ -n "${_CEL_WORKSPACE:-}" ] && return 0
_CEL_WORKSPACE=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"

# shellcheck source=lib/yaml.sh
. "${BASH_SOURCE[0]%/*}/yaml.sh"


_wsy() { # _wsy <wsdir> <program>  - yq over the workspace file, "" for absent
  _yqr -r "$2 // \"\" | tostring" "$1/workspace.yaml"
}

ws_current() {
  local d; d="$(cd "${1:-$PWD}" 2>/dev/null && pwd)" || return 1
  # no process a level: a deep folder would start as many as it is deep
  while [ "$d" != "/" ]; do
    [ -f "$d/workspace.yaml" ] && { printf '%s' "$d"; return 0; }
    d="${d%/*}"; d="${d:-/}"
  done
  return 1
}

ws_name()   { _wsy "$1" '.name'; }
ws_kind()   { _wsy "$1" '.kind'; }
ws_org()    { _wsy "$1" '.org'; }
# THE LAYOUT: a map declaring what should be running in the workspace:
#
#   layout:
#     orchestrators: auto      # auto | manual | none
#     panes:
#       - { label: dash, cwd: ., cmd: cel dash --ensure }
#
# A scalar `layout: <id>` (a herdr workspace-manager layout, once applied by
# the retired root pane) declares no shape and reads as no layout at all.

# WHAT SILENCE MEANS, IN ONE PLACE. A workspace with no `layout:` block behaves
# as `orchestrators: manual` and no extra panes. The default lives here so
# `up`, `status`, the steward and the doctor line agree. A string layout, an
# object layout without the key, and no layout at all all answer this same
# word - and a product's own `orchestrator:` can still overrule it.
ws_orchestrators_default() { printf 'manual'; }

# The DECLARED value of a layout key, or "" when the block is absent, is a
# scalar layout id, or simply does not say. No default: a caller that needs to
# tell "declared manual" from "said nothing" has to be able to see the silence.
ws_layout_declared() { # <wsdir> <key>
  _yqr -r --arg k "$2" '.layout as $l
    | (if ($l | type) == "object" then ($l[$k] // "") else "" end) | tostring' "$1/workspace.yaml"
}

# One declared pane per line as `label\tcwd\tcmd`, IN FILE ORDER: the order is
# the declaration - a dashboard above its notes - and a set would lose it.
# `cwd` defaults to the workspace dir itself; an absent `cmd` is an empty pane.
ws_layout_panes() { # <wsdir>
  _yqr -r '.layout as $l
    | (if ($l | type) == "object" then ($l.panes // []) else [] end)
    | .[] | [(.label // ""), (.cwd // "."), (.cmd // "")] | @tsv' "$1/workspace.yaml"
}
ws_ticket() { _yqr -r --arg k "$2" '.tickets[$k] // "" | tostring' "$1/workspace.yaml"; }
ws_policy() { _yqr -r --arg k "$2" '.policy[$k]  // "" | tostring' "$1/workspace.yaml"; }

# Default runtime: claude, unless workspace.yaml's `runtime:` names one per role.
ws_runtime() {
  local r
  r="$(_yqr -r --arg k "$2" '.runtime[$k] // ""' "$1/workspace.yaml")"
  printf '%s' "${r:-claude}"
}

# Read through the merge: workspace.local.yaml may override env: per box.
ws_env_names() { _yqr_ws -r '.env // {} | keys[]' "$1"; }
ws_env_get()   { _yqr_ws -r --arg k "$2" '.env[$k] // "" | tostring' "$1"; }

# Workspace env as eval-able shell: the committed `env:` map first, then a
# source of the gitignored env.local so secrets and per-box overrides win.
# Values are single-quoted and keys validated, so a stray yaml entry can never
# inject shell into the caller's eval.
ws_env_exports() { # <wsdir>
  local d="$1" k v
  for k in $(ws_env_names "$d"); do
    if ! printf '%s' "$k" | grep -Eq '^[A-Za-z_][A-Za-z0-9_]*$'; then
      # stdout is eval'd by the caller, so the warning must ride stderr
      c_warn "workspace env: skipping invalid variable name '$k'" >&2
      continue
    fi
    v="$(ws_env_get "$d" "$k")"
    v=${v//"'"/"'\\''"}
    printf "export %s='%s'\n" "$k" "$v"
  done
  if [ -f "$d/env.local" ]; then
    # `set -a` around the source so a plain `KEY=value` line is exported too.
    # env.local is SOURCED, and without export an assignment makes a shell
    # variable that child processes do not inherit - so the key would be
    # visible to your shell and invisible to every agent launched from it.
    # That failure is silent and looks like a bad key rather than a missing
    # export, so the file is treated as what it is: an environment file.
    # Restored rather than left on, so nothing after this is auto-exported.
    local p="$d/env.local"; p=${p//"'"/"'\\''"}
    printf 'set -a; . %s; set +a\n' "'$p'"
  fi
}

# The `review:` block configures local PR reviewer panes (cel agent start reviewer).
ws_review() { _yqr -r --arg k "$2" '.review[$k] // "" | tostring' "$1/workspace.yaml"; }
# THE REVIEW BLOCK IS DECLARED when workspace.yaml has a non-empty `review:` map.
# review.runtime is ignored (reviewers always run on pi), so no single key decides
# it: a block holding only a dead key still starts reviewers.
ws_review_declared() { # <wsdir> -> 0 when the review: block is a non-empty map
  [ "$(_yqr -r '(.review | type == "object") and ((.review | length) > 0)' "$1/workspace.yaml" 2>/dev/null)" = true ]
}

# THE SANDBOX SWITCH (docs/sandboxes.md "Workspaces"). Sandboxes, paid
# providers included, are ON for every workspace (owner, 2026-12-03); a
# workspace turns them off in its workspace.yaml:
#   sandbox: { allowed: false }             no sandbox of any provider
#   sandbox: { providers: [local-docker] }  only the providers listed
# `cel sandbox create` asks here before anything is recorded. Refused: the
# reason on stdout, status 1. A block it cannot read refuses too (status 1):
# a typo must not quietly send code to a provider the workspace turned off.
ws_sandbox_allows() { # <wsdir> <provider>
  local v
  v="$(_yqr -r --arg p "$2" '
    .sandbox as $s
    | if $s == null then "ok"
      elif ($s | type) != "object" then "bad:sandbox: must be a map (allowed: false, or providers: [...])"
      elif ($s | has("allowed")) and (($s.allowed | type) != "boolean") then "bad:sandbox.allowed must be true or false"
      elif ($s | has("providers")) and ((($s.providers | type) != "array") or ($s.providers | any(type != "string"))) then "bad:sandbox.providers must be a list of provider names"
      elif (($s | keys) - ["allowed", "providers"]) != [] then "bad:sandbox: unknown key(s) \(($s | keys) - ["allowed", "providers"] | join(", ")) - it takes allowed and providers"
      elif $s.allowed == false then "off"
      elif ($s | has("providers")) and (($s.providers | any(. == $p)) | not) then "list:\($s.providers | join(", "))"
      else "ok" end' "$1/workspace.yaml")" || v="bad:its workspace.yaml cannot be read"
  case "$v" in
    ok) return 0 ;;
    off) printf 'sandboxes are turned off for this workspace (sandbox: {allowed: false} in %s/workspace.yaml)\n' "$1" ;;
    list:*) printf "this workspace allows sandboxes only on: %s (sandbox.providers in %s/workspace.yaml), not on %s\n" "${v#list:}" "$1" "$2" ;;
    *) printf 'refused: %s (%s/workspace.yaml)\n' "${v#bad:}" "$1" ;;
  esac
  return 1
}

# Every ticket prefix this repo answers to, CURRENT ONE FIRST then any
# `prefix_aliases`. Aliases exist because a Linear team can be re-keyed
# (ABC -> ABCD) without renumbering its issues: Linear still resolves the old
# identifiers, but branches and worktrees cut before the rename keep their old
# names forever. Without the alias every in-flight branch would suddenly read
# as unticketed and be nagged by the steward.
ws_repo_prefixes() { # <wsdir> <repo>
  _yqr -r --arg n "$2" '.repos // [] | map(select(.name == $n))[0] as $r
    | ([$r.prefix // empty] + ($r.prefix_aliases // [])) | .[]' "$1/workspace.yaml"
}

ws_repo_names() { _yqr -r '.repos // [] | .[].name' "$1/workspace.yaml"; }
ws_repo_get() {
  _yqr -r --arg n "$2" --arg k "$3" \
    '.repos // [] | map(select(.name == $n))[0][$k] // "" | tostring' \
    "$1/workspace.yaml"
}

# A READ-ONLY REPO (repos[].read_only: true, committed workspace.yaml): a client repo the workspace only reads. cel
# still clones, fetches and reads it (ws sync, scouts); no agent writes to it - no push, PR open, comment, close, ready,
# land - and the dashboard lists none of its PRs. The value is a boolean. Anything else that is not false (a string, a
# number, a list) FAILS CLOSED: the repo is read-only, and cel doctor says the value is wrong, because a typo must never
# open a client repo to writes. So does a workspace.yaml that cannot be read.
ws_repo_read_only() { # <wsdir> <repo> -> 0 when read-only
  local v
  v="$(_yqr -r --arg n "$2" '.repos // [] | map(select(.name == $n)) | if length == 0 then "off"
    elif (.[0] | has("read_only")) then (.[0].read_only | if . == false then "off" else "on" end) else "off" end' \
    "$1/workspace.yaml" 2>/dev/null)" || v=on
  [ "$v" = on ]
}
# The refusal a write to a read-only repo gives an agent, naming the setting. A process with no agent mark (a person at
# their own shell) is not refused here: the other checks of each command still apply to it.
ws_repo_read_only_refuse() { # <verb words> <wsdir> <repo> -> 1 and a line on stderr when an agent asks to write it
  ws_repo_read_only "$2" "$3" || return 0
  declare -F cel_agent_marked >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/identity.sh"
  cel_agent_marked >/dev/null 2>&1 || return 0
  printf 'cel %s: %s is read_only in workspace.yaml - this workspace only reads it, and an agent writes nothing to it; nothing was written\n' "$1" "$3" >&2
  return 1
}

# Whether this repo's work goes through a PR. A repo entry's `pr:` overrides
# `policy.pr` for that repo alone. A value outside required|none is a config
# error - guessing would either open PRs nobody reviews or push unreviewed
# work to a repo that wanted review.
ws_repo_pr() { # <wsdir> <repo> -> required|none
  local v; v="$(ws_repo_get "$1" "$2" pr)"
  [ -n "$v" ] || v="$(ws_policy "$1" pr)"
  case "${v:-required}" in
    required|none) printf '%s' "${v:-required}" ;;
    *) die "workspace.yaml pr for repo $2 must be required or none (got: $v)" ;;
  esac
}

# THE ONE REMOTE-URL GRAMMAR. Every place that reads a repo's identity out of
# a remote url parses it here, so GitHub's slug and a Forgejo repo's
# descriptor can never disagree about what a url says. Three spellings, as
# git writes them:
#
#   <user>@<host>:<owner>/<name>[.git]                scp
#   ssh://<user>@<host>[:<port>]/<owner>/<name>[.git] ssh
#   https://<host>[:<port>]/<owner>/<name>[.git]      https
#
# Nothing is normalised: no case folding, no extra path segments, no userinfo
# on https, no plain http. The path must be exactly owner/name, so a lookalike
# such as https://gitlab.com/github.com/o/r has host gitlab.com, not a slug.
# Sets FORGE_URL_SCHEME, FORGE_URL_USER, FORGE_URL_HOST, FORGE_URL_PORT and
# FORGE_URL_PATH (owner/name, one trailing .git removed); a caller that wants
# them kept to itself declares them `local` first.
forge_url_parse() { # <url>
  FORGE_URL_SCHEME="" FORGE_URL_USER="" FORGE_URL_HOST="" FORGE_URL_PORT="" FORGE_URL_PATH=""
  local u="$1" path
  if [[ "$u" =~ ^https://([A-Za-z0-9.-]+)(:([0-9]+))?/(.*)$ ]]; then
    FORGE_URL_SCHEME=https FORGE_URL_HOST="${BASH_REMATCH[1]}" FORGE_URL_PORT="${BASH_REMATCH[3]}" path="${BASH_REMATCH[4]}"
  elif [[ "$u" =~ ^ssh://([A-Za-z0-9._-]+)@([A-Za-z0-9._-]+)(:([0-9]+))?/(.*)$ ]]; then
    FORGE_URL_SCHEME=ssh FORGE_URL_USER="${BASH_REMATCH[1]}" FORGE_URL_HOST="${BASH_REMATCH[2]}"
    FORGE_URL_PORT="${BASH_REMATCH[4]}" path="${BASH_REMATCH[5]}"
  elif [[ "$u" != *://* && "$u" =~ ^([A-Za-z0-9._-]+)@([A-Za-z0-9._-]+):(.*)$ ]]; then
    FORGE_URL_SCHEME=scp FORGE_URL_USER="${BASH_REMATCH[1]}" FORGE_URL_HOST="${BASH_REMATCH[2]}" path="${BASH_REMATCH[3]}"
  else
    return 1
  fi
  path="${path%.git}"
  [[ "$path" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  FORGE_URL_PATH="$path"
}

# `owner/name` from a GitHub remote url - SSH (git@github.com:o/r.git,
# ssh://git@github.com/o/r) or HTTPS. Fails on anything that is not GitHub,
# so a caller that needs `gh --repo` refuses rather than guesses.
github_slug_from_url() { # <url> [ssh-alias-host] -> owner/name
  # The host is matched EXACTLY: a substring match turned
  # git@evilgithub.com:o/r and https://evil.github.com/o/r into slugs.
  # A workspace's declared `github.ssh_host` is github.com under an
  # ~/.ssh/config alias, so `git@<alias>:o/r` is accepted - that exact host
  # only, passed by the caller that read the declaration. Never a pattern:
  # `github-*` would let any lookalike alias name a GitHub slug. No port and
  # no user other than git: github.com is reached exactly one way.
  local alias="${2:-}"
  local FORGE_URL_SCHEME FORGE_URL_USER FORGE_URL_HOST FORGE_URL_PORT FORGE_URL_PATH
  forge_url_parse "$1" || return 1
  case "$FORGE_URL_SCHEME" in
    scp)   [ "$FORGE_URL_USER" = git ] || return 1
           [ "$FORGE_URL_HOST" = github.com ] || { [ -n "$alias" ] && [ "$FORGE_URL_HOST" = "$alias" ]; } || return 1 ;;
    ssh)   [ "$FORGE_URL_USER" = git ] && [ "$FORGE_URL_HOST" = github.com ] && [ -z "$FORGE_URL_PORT" ] || return 1 ;;
    https) [ "$FORGE_URL_HOST" = github.com ] && [ -z "$FORGE_URL_PORT" ] || return 1 ;;
    *)     return 1 ;;
  esac
  printf '%s' "$FORGE_URL_PATH"
}

# A repo's GitHub identity: its declared url, else the checkout's origin.
# The workspace-local name is a nickname and is never used as a slug.
ws_repo_github_slug() { # <wsdir> <repo> [repodir] -> owner/name
  local url
  url="$(ws_repo_get "$1" "$2" url)"
  local alias; alias="$(ws_github_ssh_host "$1")"
  if [ -n "$url" ] && github_slug_from_url "$url" "$alias"; then return 0; fi
  [ -n "${3:-}" ] || return 1
  url="$(git -C "$3" remote get-url origin 2>/dev/null)" || return 1
  github_slug_from_url "$url" "$alias"
}

# THE WORKSPACE'S GITHUB ACCOUNT.
#
#   github:
#     user: acct-b              # the gh account this workspace acts as
#     ssh_host: github-acct-b   # optional ~/.ssh/config Host alias with its key
#
# gh keeps several accounts per host but only ONE is active, box-wide, in
# ~/.config/gh/hosts.yml. `gh auth switch` for one workspace would silently
# re-identify every agent, steward sweep and land in every other workspace,
# so nothing here ever switches: the override is GH_TOKEN,
# which beats hosts.yml for one process only. Absent block = box default.
ws_github_user()     { _wsy "$1" '.github.user'; }
ws_github_ssh_host() { _wsy "$1" '.github.ssh_host'; }

# The one fix text, so the refusal at launch, at a plane call and in doctor
# all tell the human the same two commands.
ws_github_fix() { # <user>
  printf "gh account '%s' is not logged in on this box - run: gh auth login (as %s), then check with: gh auth status" "$1" "$1"
}

# Is the declared account usable? True with no block. The token goes to
# /dev/null: this answers yes/no and never holds the value.
ws_github_ready() { # <wsdir> [gh-binary]
  local user; user="$(ws_github_user "$1")"
  [ -n "$user" ] || return 0
  "${2:-gh}" auth token --user "$user" >/dev/null 2>&1
}

# Every gh call the plane makes ON BEHALF OF a workspace goes through here.
# GH_TOKEN is set for this one invocation - never exported, never written, so
# the next workspace in the same steward tick starts clean. FAIL CLOSED: a
# declared account that cannot produce a token refuses the call rather than
# falling back to the active account, because acting as the wrong identity is
# the whole bug. THE BINARY IS THE BOX'S: gh is run with the account's token,
# so it is cel_gh_bin's (lib/common.sh: the system directories, then this
# user's ~/.local/bin, never the caller's PATH). A gh installed only under
# the home directory is the least-bad case - it cannot be told from one
# planted over it - and a gh found nowhere there refuses the call.
# CEL_WS_GH_BIN, the stub seam callers pass on (cel pr's CEL_FORGE_GH,
# land's GH, afk's CEL_AFK_GH), is honoured only under this checkout's own
# suite (cel_under_suite); anywhere else it names nothing. Every call runs
# through cel_gh_run: on the tool path, so the git and pager gh starts - which
# inherit GH_TOKEN - are the box's too.
ws_gh() { # <wsdir> <gh args...>
  local wsdir="$1"; shift
  local bin user tok
  bin="$(cel_gh_bin "${CEL_WS_GH_BIN:-}")" || { printf 'gh %s refused: no trusted gh\n' "$*" >&2; return 1; }
  user="$(ws_github_user "$wsdir")"
  if [ -z "$user" ]; then cel_gh_run "$bin" "$@"; return; fi
  tok="$(cel_gh_run "$bin" auth token --user "$user" 2>/dev/null)" || tok=""
  if [ -z "$tok" ]; then
    printf '%s refused: %s\n' "gh $*" "$(ws_github_fix "$user")" >&2
    return 1
  fi
  GH_TOKEN="$tok" cel_gh_run "$bin" "$@"
}

# What a pane evaluates for itself, in two halves: a GUARD typed at the head
# of the launch line and the env WORD beside the other launch variables. The
# token is produced by gh inside the pane and never passes through cel, a
# launch line, a log or scrollback (the OMP_GATEWAY_TOKEN pattern in
# lib/run.sh). FAIL CLOSED IN THE PANE: cel's own readiness check and this
# evaluation are separate moments, and auth can vanish between them - so the
# agent's start is CHAINED on the token command succeeding with a non-empty
# value. On failure the pane prints the fix and the agent never runs; an empty
# or placeholder GH_TOKEN would mean "the active account" or a silent 401.
# The value sits in an UNEXPORTED shell variable of the pane for the agent's
# `env` to pass on; it is never in the text typed or shown.
ws_github_launch_guard() { # <wsdir> -> `_cel_gh_tok=... || {fix; false;} && ` or nothing
  local user; user="$(ws_github_user "$1")"
  [ -n "$user" ] || return 0
  printf '{ _cel_gh_tok="$(gh auth token --user %q)" && [ -n "$_cel_gh_tok" ]; } || { printf "%%s\\n" %q >&2; false; } && ' \
    "$user" "cel: refusing to start: $(ws_github_fix "$user")"
}
ws_github_env_word() { # <wsdir> -> `GH_TOKEN="$_cel_gh_tok"` or nothing
  [ -n "$(ws_github_user "$1")" ] || return 0
  printf 'GH_TOKEN="$_cel_gh_tok"'
}

# Where git should reach a repo: the canonical url, rewritten onto the SSH
# alias when the workspace declares one. workspace.yaml keeps github.com.
ws_github_clone_url() { # <wsdir> <url>
  local host url="$2"; host="$(ws_github_ssh_host "$1")"
  case "$url" in
    git@github.com:*) [ -z "$host" ] || url="git@$host:${url#git@github.com:}" ;;
  esac
  printf '%s' "$url"
}

# A REPO'S FORGE: which provider serves it, at which host, and how git dials it.
#
#   repos:
#     - name: widget
#       url: git@code.example.net:acme/widget.git
#       forge: forgejo          # optional: github | forgejo
#       host: code.example.net  # optional: the web/API host, when the url's
#                               # host is an ~/.ssh/config alias; written
#                               # http://<host> when that forge serves plain
#                               # HTTP only (an internal box) - never implied
#
# The url - declared, else the checkout's origin - is the identity. GitHub is
# whatever github_slug_from_url accepts (github.com, or this workspace's
# github.ssh_host alias), so this and ws_repo_github_slug cannot disagree.
# Any other host is Forgejo only when the repo says so, by `forge: forgejo` or
# a `host:` of its own: an undeclared host is refused, never guessed, so
# git@evilgithub.com:o/r is nobody's repo. A declaration the url contradicts
# (forge: github on another host, an https url to a host other than `host:`,
# Forgejo behind the GitHub account's alias) is refused too.
#
# Prints one JSON object: provider, host (web/API host, no scheme), owner,
# repo, ssh_host (what git dials - the alias when one is declared), web_url,
# and api_url (the repository's API root). Both urls are https unless the
# repo's own `host:` says http://.
#
# KEPT FOR ONE STEWARD TICK (b263): a sweep asks this for every PR of a repo. The
# tick's own shell keeps what it found (forge_repo_keep), and with the tick's
# _SOLO_OWNED_REUSE=1 the same question is answered from that, by it and by every
# subshell it starts; the tick drops them all as it starts (solo_owned_prs_reset).
# An edit of workspace.yaml in the middle of a tick is seen by the next one: a tick that lists a repo's PRs in one
# place never acts on another. The provider and slug, which most calls want, are kept beside the JSON, read out once.
declare -gA _FORGE_REPO_KEPT=() _FORGE_REPO_KEPT_PARTS=()
# The provider and slug of forge_repo's own JSON (one line, names of the letters forge_url_parse lets through), with no process.
_forge_repo_parts() { # <forge_repo's JSON> -> 0 with _FORGE_PARTS="<provider>\t<owner>/<repo>"; 1, and it empty, when they are not there
  local re='^\{"provider":"([a-z]+)","host":"[^"]*","owner":"([A-Za-z0-9_.-]+)","repo":"([A-Za-z0-9_.-]+)"'
  _FORGE_PARTS=""
  [[ "$1" =~ $re ]] || return 1
  _FORGE_PARTS="${BASH_REMATCH[1]}"$'\t'"${BASH_REMATCH[2]}/${BASH_REMATCH[3]}"
}
_forge_repo_held() { # <wsdir> <repo> <repodir> -> 0 when this tick has its answer: _FORGE_HELD_DESC (the JSON), _FORGE_HELD_PARTS ("<provider>\t<owner>/<repo>")
  local k="$1|$2|$3"
  [ "${_SOLO_OWNED_REUSE:-0}" = 1 ] && [ -n "${_FORGE_REPO_KEPT[$k]+x}" ] || return 1
  _FORGE_HELD_DESC="${_FORGE_REPO_KEPT[$k]}" _FORGE_HELD_PARTS="${_FORGE_REPO_KEPT_PARTS[$k]}"
}
forge_repo_keep() { # <wsdir> <repo> <repodir> -> 0 kept, now or before; 1 it cannot be resolved (nothing kept)
  local k="$1|$2|$3" d
  [ -z "${_FORGE_REPO_KEPT[$k]+x}" ] || return 0
  d="$(forge_repo "$1" "$2" "$3" 2>/dev/null)" && _forge_repo_parts "$d" || return 1
  _FORGE_REPO_KEPT[$k]="$d" _FORGE_REPO_KEPT_PARTS[$k]="$_FORGE_PARTS"
}
# forge_repo_keep's answer for a repo the steward read in Rust (rust/crates/cel-steward/src/forge.rs,
# github_plain): <forge_repo's JSON> is what forge_repo prints for it, kept the same way. Assigned, never
# asked; a JSON that does not read as a forge_repo answer is not kept, and the caller asks forge_repo.
forge_repo_put() { # <wsdir> <repo> <repodir> <forge_repo JSON> -> 0 kept, now or before; 1 not kept
  local k="$1|$2|$3"
  [ -z "${_FORGE_REPO_KEPT[$k]+x}" ] || return 0
  _forge_repo_parts "$4" || return 1
  _FORGE_REPO_KEPT[$k]="$4" _FORGE_REPO_KEPT_PARTS[$k]="$_FORGE_PARTS"
}
forge_repo() { # <wsdir> <repo> [repodir]
  if _forge_repo_held "$1" "$2" "${3:-}"; then
    printf '%s\n' "$_FORGE_HELD_DESC"; return 0
  fi
  local wsdir="$1" repo="$2" repodir="${3:-}" url forge host gh_alias provider web_host ssh_host api url_web web_scheme=https
  local FORGE_URL_SCHEME FORGE_URL_USER FORGE_URL_HOST FORGE_URL_PORT FORGE_URL_PATH
  url="$(ws_repo_get "$wsdir" "$repo" url)" || return 1
  if [ -z "$url" ] && [ -n "$repodir" ]; then
    url="$(git -C "$repodir" remote get-url origin 2>/dev/null)" || url=""
  fi
  [ -n "$url" ] || { _forge_repo_no "$repo" "it declares no url and has no origin remote - nothing names its forge"; return 1; }
  forge_url_parse "$url" \
    || { _forge_repo_no "$repo" "'$url' is not a remote url this plane reads (git@host:owner/name, ssh://git@host[:port]/owner/name or https://host[:port]/owner/name)"; return 1; }
  forge="$(ws_repo_get "$wsdir" "$repo" forge)"
  host="$(ws_repo_get "$wsdir" "$repo" host)"
  gh_alias="$(ws_github_ssh_host "$wsdir")"
  case "$forge" in
    github|forgejo) provider="$forge" ;;
    "")
      if github_slug_from_url "$url" "$gh_alias" >/dev/null; then provider=github
      elif [ -n "$host" ]; then provider=forgejo
      else
        _forge_repo_no "$repo" "cannot tell which forge serves $FORGE_URL_HOST - declare forge: forgejo (and host: <web host> when $FORGE_URL_HOST is an ssh alias) on the repo"
        return 1
      fi ;;
    *) _forge_repo_no "$repo" "forge: must be github or forgejo (got: $forge)"; return 1 ;;
  esac

  if [ "$provider" = github ]; then
    github_slug_from_url "$url" "$gh_alias" >/dev/null \
      || { _forge_repo_no "$repo" "forge: github, but '$url' is not a github.com remote (or this workspace's github.ssh_host alias)"; return 1; }
    [ -z "$host" ] || [ "$host" = github.com ] \
      || { _forge_repo_no "$repo" "forge github is github.com - host: $host contradicts it"; return 1; }
    web_host=github.com ssh_host="${gh_alias:-github.com}"
    api="https://api.github.com/repos/$FORGE_URL_PATH"
  else
    [ "$FORGE_URL_HOST" != github.com ] \
      || { _forge_repo_no "$repo" "forge: forgejo, but '$url' is on github.com"; return 1; }
    [ -z "$gh_alias" ] || [ "$FORGE_URL_HOST" != "$gh_alias" ] \
      || { _forge_repo_no "$repo" "$FORGE_URL_HOST is this workspace's GitHub ssh alias (github.ssh_host), not a Forgejo host"; return 1; }
    url_web="$FORGE_URL_HOST${FORGE_URL_PORT:+:$FORGE_URL_PORT}"
    # Plain HTTP is a declaration, never a fallback: only `host: http://...`
    # on the repo itself, and only beside an ssh url (an https url already
    # says how its host is reached).
    case "$host" in
      http://*)  web_scheme=http; host="${host#http://}"
                 [ "$FORGE_URL_SCHEME" != https ] \
                   || { _forge_repo_no "$repo" "host: http://$host contradicts the https url '$url'"; return 1; } ;;
      https://*) host="${host#https://}" ;;
    esac
    host="${host%/}"
    if [ -n "$host" ]; then
      # An https url names the web host itself; only an ssh url may reach the
      # forge under another name (its alias).
      [ "$FORGE_URL_SCHEME" != https ] || [ "$url_web" = "$host" ] \
        || { _forge_repo_no "$repo" "host: $host contradicts the url's host $url_web"; return 1; }
      web_host="$host"
    elif [ "$FORGE_URL_SCHEME" = https ]; then web_host="$url_web"
    else web_host="$FORGE_URL_HOST"
    fi
    # A dotted host name: an undotted ssh host is an alias, and an alias
    # names no web or API endpoint.
    [[ "$web_host" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+(:[0-9]+)?$ ]] \
      || { _forge_repo_no "$repo" "'$web_host' is not a web host name (an ssh alias?) - declare host: <the Forgejo web host> on the repo"; return 1; }
    [ "${web_host%%:*}" != github.com ] \
      || { _forge_repo_no "$repo" "host: github.com is GitHub, not Forgejo"; return 1; }
    case "$FORGE_URL_SCHEME" in https) ssh_host="${web_host%%:*}" ;; *) ssh_host="$FORGE_URL_HOST" ;; esac
    api="$web_scheme://$web_host/api/v1/repos/$FORGE_URL_PATH"
  fi
  jq -nc --arg p "$provider" --arg h "$web_host" --arg o "${FORGE_URL_PATH%%/*}" --arg r "${FORGE_URL_PATH#*/}" \
    --arg s "$ssh_host" --arg w "$web_scheme://$web_host/$FORGE_URL_PATH" --arg a "$api" \
    '{provider:$p, host:$h, owner:$o, repo:$r, ssh_host:$s, web_url:$w, api_url:$a}'
}
_forge_repo_no() { # <repo> <reason>
  printf "forge: repo '%s': %s\n" "$1" "$2" >&2
}

# The workspace a checkout belongs to. A herdr worktree lives OUTSIDE its
# workspace (~/.herdr/worktrees/...), so ws_current finds nothing from it - but
# its common git dir is the workspace's repos/<r>/.git, which does.
ws_of_checkout() { # <dir> -> wsdir, or fail
  local c; c="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 1
  ws_current "$(dirname "$c")"
}

# RELEASE: how this repo is released, if it is at all.
#
#   release:
#     workflow: release.yaml     # file name in .github/workflows/
#     input: bump                # the dispatch input's NAME
#     accepts: [major, minor, patch]   # or the literal word `semver`
#     tag: "v{version}"          # how the resulting tag is named
#     version_file: VERSION      # what `status` reads as "current"
#     changelog: changelog.d/    # fragment dir, for --dry-run's pending section
#
# The plane owns none of these semantics on purpose: products release in
# different ways (a bump input deriving the version from the newest tag, an
# exact version with a VERSION file, plain tags, nothing at all), so none is
# assumed. A repo with no block is NOT releasable, and says so first.
#
# A list value (`accepts`) comes back space separated so `case` and `for` both
# work on it without the caller learning jq.
ws_repo_release() { # <wsdir> <repo> <key>
  _yqr -r --arg n "$2" --arg k "$3" \
    '.repos // [] | map(select(.name == $n))[0].release[$k] // ""
     | if type == "array" then map(tostring) | join(" ") else tostring end' \
    "$1/workspace.yaml"
}

# Releasable means there is something to dispatch. A block carrying everything
# but a `workflow` names no run, so it is not a release declaration however
# much else it holds.
ws_repo_releasable() { # <wsdir> <repo>
  [ -n "$(ws_repo_release "$1" "$2" workflow)" ]
}

# SEED: the gitignored local files a worktree needs before it can RUN. A
# worktree is a fresh checkout, so every file git was told to ignore - the keys
# file, a built wasm directory - is simply absent. Declared per repo:
#
#   seed:
#     - apps/builder/.dev.vars                  # symlinked (the common case)
#     - { path: apps/pf/src/wasm, copy: true }   # copied, for what a link cannot be
#
# One entry per line as `<path>\t<link|copy>`; absent prints nothing. A plain
# string is a link because that is what a shared secret wants: edit it once in
# the checkout and every worktree sees it. `copy` exists for directories a
# build rewrites in place, where a link would write back into the checkout.
ws_repo_seed() { # <wsdir> <repo>
  _yqr -r --arg n "$2" '.repos // [] | map(select(.name == $n))[0].seed // []
    | .[]
    | if type == "string" then . + "\tlink"
      else ((.path // "") + (if .copy then "\tcopy" else "\tlink" end)) end' \
    "$1/workspace.yaml"
}

# PREVIEW: how to run this repo from a worktree, on ports nobody else holds.
#
#   preview:
#     cmd: "pnpm --filter builder dev"
#     env: { API_PORT: "{port}", UI_PORT: "{port+1}" }
#     url: "http://localhost:{port+1}"
#
# `{port}` and `{port+N}` are substituted by `cel serve preview`, which allocates
# the block. Values are returned RAW, placeholders and all: substitution needs
# the allocated base, which only the caller has.
ws_repo_preview() { # <wsdir> <repo> <cmd|url>
  _yqr -r --arg n "$2" --arg k "$3" \
    '.repos // [] | map(select(.name == $n))[0].preview[$k] // "" | tostring' \
    "$1/workspace.yaml"
}

ws_repo_preview_env() { # <wsdir> <repo> - one KEY=VALUE per line, raw
  _yqr -r --arg n "$2" '.repos // [] | map(select(.name == $n))[0].preview.env // {}
    | to_entries[] | "\(.key)=\(.value)"' "$1/workspace.yaml"
}

# THE PREVIEW BLOCK'S KEYS, by where they stand: the one list `cel serve preview`, `cel qa record` and `cel doctor` read.
_WS_PREVIEW_KEYS='{
  "preview": ["cmd", "env", "pages", "seed", "setup", "signin", "url"],
  "preview.pages[]": ["default", "name", "path", "when"],
  "preview.signin": ["done", "env", "path", "seed", "steps"],
  "preview.signin.steps[]": ["click", "fill", "wait", "with"]}'
# Any other key is a typo that would drop the block without a word (`page:` for `pages:`), so each is named here and
# refused by its caller. One line each - `preview.<key>`, `preview.pages[].<key>`, `preview.signin.<key>` or
# `preview.signin.steps[].<key>`; nothing when the block is clean or absent; `preview` alone when the block is not a
# map. With `say`, each line also gives the keys that may stand there.
ws_repo_preview_unknown() { # <wsdir> <repo> [say]
  _yqr -r --arg n "$2" --arg say "${3:-}" --argjson may "$_WS_PREVIEW_KEYS" '
    def unknown($at): if type == "object" then (keys - $may[$at])[] | {at: $at, key: .} else empty end;
    def each_of: if type == "array" then .[] else empty end;
    .repos // [] | map(select(.name == $n))[0].preview
    | if . == null then empty
      elif type != "object" then "preview" + (if $say == "" then "" else " (it must be a map)" end)
      else
        (unknown("preview"), (.pages | each_of | unknown("preview.pages[]")), (.signin | unknown("preview.signin")),
         (.signin | if type == "object" then .steps else null end | each_of | unknown("preview.signin.steps[]")))
        | "\(.at).\(.key)" + (if $say == "" then "" else " (it may be: \($may[.at] | join(", ")))" end)
      end' "$1/workspace.yaml"
}

# THE SIGN-IN A RECORDING DOES (preview.signin, lib/qa-record.sh), as JSON; nothing when the block has none.
ws_repo_preview_signin() { # <wsdir> <repo>
  _yqr -c --arg n "$2" '.repos // [] | map(select(.name == $n))[0].preview.signin // empty | .path //= "/"' "$1/workspace.yaml"
}

ws_repo_preview_signin_env() { # <wsdir> <repo> - one KEY=VALUE per line, raw
  _yqr -r --arg n "$2" '.repos // [] | map(select(.name == $n))[0].preview.signin.env // {}
    | to_entries[] | "\(.key)=\(.value)"' "$1/workspace.yaml"
}

# WHAT IS WRONG WITH A SIGN-IN, one line each; nothing when it is sound or absent. Two of these are what keeps the test
# login the recorder's own: the steps must fill the login made for the recording ({secret}), never a fixed one, and the
# app must be given it. The last two keep real data out: a preview that signs in may name nothing in the home folder, nor
# set HOME.
ws_repo_preview_signin_faults() { # <wsdir> <repo>
  _yqr -r --arg n "$2" --arg home "$HOME" '
    def text: type == "string" and length > 0;
    def in_home: type == "string" and (test("(^|[\\s=:\"\u0027])~(/|\\s|$)") or test("\\$\\{?HOME\\b")
      or (split($home)[1:] | any(.[]; test("^[A-Za-z0-9._-]") | not)));
    .repos // [] | map(select(.name == $n))[0].preview as $p | $p.signin as $s
    | if ($p | type) != "object" or $s == null then empty
      elif ($s | type) != "object" then "preview.signin must be a map of path, steps, done, env and seed"
      else
        ($s.steps | if type == "array" then . else [] end) as $steps
        | (if ($steps | length) >= 1 and ($steps | length) <= 12 then empty else "preview.signin.steps must list 1 to 12 steps" end),
          ($steps | to_entries[] | select(.value | (type == "object"
              and ([.fill, .click, .wait] | map(select(. != null)) | length == 1 and all(.[]; text))
              and ((.with != null) == (.fill != null)) and (.with == null or (.with | text))) | not)
            | "preview.signin.steps, step \(.key + 1), must be one of { fill: <selector>, with: <text> }, { click: <selector> } or { wait: <selector> }"),
          (if any($steps[]; type == "object" and (.with | type) == "string" and (.with | contains("{secret}"))) then empty
           else "preview.signin.steps never fill {secret} - a sign-in uses the login cel makes for that one recording, never a fixed one" end),
          (if $s.done | text then empty else "preview.signin.done must name an element that only a signed-in page has" end),
          (if ($s.path // "/") | type == "string" and test("^/[A-Za-z0-9._~/?=&%+-]*(#[A-Za-z0-9._~/?=&%+-]*)?$") and (test("\\.\\.|%2e|^//"; "i") | not) then empty
           else "preview.signin.path must be a path from /" end),
          (if ($s.env // {}) | type == "object" then empty else "preview.signin.env must be a map" end),
          (if ([$s.env | if type == "object" then .[] else empty end | tostring | select(contains("{secret}"))] | length) > 0
              or ([$s.seed, $p.cmd] | any(.[]; type == "string" and contains("CEL_SIGNIN_SECRET"))) then empty
           else "nothing gives the app the test login - put {secret} in preview.signin.env, or read $CEL_SIGNIN_SECRET in preview.signin.seed" end),
          ([["preview.setup", $p.setup], ["preview.seed", $p.seed], ["preview.cmd", $p.cmd], ["preview.signin.seed", $s.seed]]
            + [$p.env, $s.env | if type == "object" then to_entries[] | ["the value of \(.key)", .value] else empty end]
            | .[] | select(.[1] | in_home) | "\(.[0]) names the home folder - a preview that signs in runs on test data only"),
          (if any($p.env, $s.env; type == "object" and has("HOME")) then "a preview that signs in may not set HOME - cel gives it an empty one" else empty end)
      end' "$1/workspace.yaml"
}

# PRODUCTS. A product is one or more repos with one orchestrator, so work that
# crosses repos of one system needs no extra hop. A repo named in no declared
# product is its own IMPLICIT product, in place, so a workspace without a
# `products:` block behaves as one orchestrator per repo.
#
# A repo named in two declared products is a config error that belongs to
# `cel doctor`, not here: these helpers just resolve the FIRST declaration so
# the same file always produces the same panes.

ws_product_names() { # <wsdir> - declared in file order, then implicit ones, each once
  # An undeclared repo named like a declared product is no implicit product (see
  # ws_product_of_repo), and a name is never listed twice.
  _yqr -r '(.products // []) as $ps
    | ([$ps[].repos // []] | flatten) as $used
    | (($ps | map(.name)) + ((.repos // [] | map(.name)) - $used))
    | reduce .[] as $n ([]; if index($n) then . else . + [$n] end) | .[]' \
    "$1/workspace.yaml"
}

ws_product_repos() { # <wsdir> <product> - an implicit product is its own repo
  local r
  r="$(_yqr -r --arg p "$2" '.products // [] | map(select(.name == $p))[0].repos // [] | .[]' \
    "$1/workspace.yaml")"
  [ -n "$r" ] && { printf '%s\n' "$r"; return 0; }
  printf '%s\n' "$2"
}

# THE ONE RULE FOR WHICH PRODUCT OWNS A REPO, for every caller (mail routing, regroup, the
# steward, forge, checkpoint, and the Rust gc and steward, which ask this function):
#   - the first declared product that lists the repo;
#   - else a declared product of the repo's name that lists no repos (it owns only that repo);
#   - else, when no declared product has the repo's name, the repo itself (its implicit product);
#   - else NOTHING: an undeclared repo named like a product that lists other repos belongs to no
#     product. Prints nothing and succeeds; a caller that needs a product handles the empty answer.
ws_product_of_repo() { # <wsdir> <repo> - its product, else the repo itself, else nothing
  _yqr -r --arg n "$2" '(.products // []) as $ps
    | ($ps | map(select((.repos // []) | index($n)))[0].name) as $d
    | if $d != null then $d | tostring
      elif ($ps | map(select(.name == $n))) == [] then $n
      elif ($ps | map(select(.name == $n and ((.repos // []) | length) == 0))) != [] then $n
      else empty end' \
    "$1/workspace.yaml"
}

# WHO OWNS A REPO'S PRS. The product's agent (`<product>-orch`), unless one
# solo lane owns the repo outright and workspace.yaml says so:
#   repos: [{name: slot-studio, lane: slot-builder}]
# - the name `cel agent start solo --product <p> --lane <name>` takes, so the owner is
# that lane's pane and mailbox, `<p>-<name>`. Every per-PR mail asks this one
# function: the steward's nudges (lib/steward.sh _steward_pr_nudge, which hands
# them back to the product agent while the lane is not running) and every
# reviewer's "send findings to" (lib/run.sh _run_reviewer_solo_brief).
#
# IT IS THE TEAM'S CONTRACT: read from workspace.yaml alone, never the
# workspace.local.yaml overlay (lib/yaml.sh merges only role_profiles inside a
# repos[] entry, and cel doctor names anything else there). A value no lane
# could have - not a string, not a name `cel agent start solo --lane` accepts, or one
# whose mailbox would be cut at 32 characters - names no lane; cel doctor
# (doctor_repo_lane_lines) warns about it, and about a lane never started.
ws_repo_lane() { # <wsdir> <repo> -> the declared lane's name, or nothing
  local l p
  l="$(_yqr -r --arg n "$2" '.repos // [] | map(select(.name == $n))[0].lane // ""
    | if type == "string" then . else "" end' "$1/workspace.yaml")"
  [ "$l" != orch ] && [[ "$l" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || return 0
  p="$(ws_product_of_repo "$1" "$2")"
  [ -n "$p" ] || return 0
  [ "$(cel_alias_norm "$p/$l")" = "$p-$l" ] || return 0
  printf '%s' "$l"
}
# [default] stands in for the product agent (a reviewer's: the solo agent that
# started it), never for a declared lane.
ws_repo_pr_owner() { # <wsdir> <repo> [default] -> the mailbox that owns <repo>'s PRs
  local lane product
  product="$(ws_product_of_repo "$1" "$2")"
  lane="$(ws_repo_lane "$1" "$2")"
  if [ -z "$product" ]; then printf '%s' "${3:-root}"   # no product owns it: [default], else the owner
  elif [ -n "$lane" ]; then printf '%s-%s' "$product" "$lane"
  elif [ -n "${3:-}" ]; then printf '%s' "$3"
  else printf '%s-orch' "$product"; fi
}

# WHOSE PRS A SOLO PRODUCT TREATS AS ITS OWN, BESIDES THE WORKSPACE'S ACCOUNT:
#   repos: [{name: widget, pr_authors: [example-bot]}]
# - forge logins (a bot that opens PRs for the product, say) whose PRs
# `cel pr review` records verdicts on, `cel pr land` lands (every other
# check unchanged, plus a `PR-author:` line in the squash body) and the
# steward nudges about (lib/solo.sh solo_pr_author_ok, solo_owned_prs).
# IT IS THE TEAM'S CONTRACT, like repos[].lane: read from workspace.yaml
# alone, never the workspace.local.yaml overlay (whose merge keeps only
# role_profiles inside a repos[] entry, and cel doctor names anything else
# there). Only login-shaped strings count (_WS_LOGIN_RE), in the shape the
# forge reports a PR's author, matched exactly: GitHub (gh) reports an App's
# PRs as `app/<name>` (never `<name>[bot]`, the REST shape) and an account's
# as its plain login; Forgejo reports a plain login. Anything else names
# nobody, and cel doctor (doctor_repo_pr_authors_lines) says so.
_WS_LOGIN_RE='^(app/)?[A-Za-z0-9][A-Za-z0-9._-]{0,38}$'
ws_repo_pr_authors() { # <wsdir> <repo> -> each listed login, one a line
  _yqr -r --arg n "$2" --arg re "$_WS_LOGIN_RE" '.repos // [] | map(select(.name == $n))[0].pr_authors // []
    | if type == "array" then .[] | strings | select(test($re)) else empty end' "$1/workspace.yaml"
}

# WHOSE PR THIS IS: the one answer to "is it ours to review, land, preview and record". `own` when the workspace's
# account on the forge (<me>) opened it, `listed` when its author is one repos[].pr_authors names for <repo> (committed
# workspace.yaml only, ws_repo_pr_authors); else nothing and status 1. EXACT MATCH, never normalised: GitHub reports an
# App's PRs as `app/<name>`, and a human whose login is `<name>` must not pass as the App. `cel pr review`, `cel pr
# land`, the steward's PR lists (solo_owned_prs), the risk checkpoint, and the preview and QA recorder (lib/preview.sh,
# lib/qa-record.sh) ask this on Forgejo, so the two forges' review, land and preview cannot disagree there: a stranger's PR
# is not ours. On GitHub the preview and the recorder do not ask.
solo_pr_author_ok() { # <wsdir> <repo> <author> <me> -> own|listed, or status 1
  [ -n "$3" ] || return 1
  if [ -n "$4" ] && [ "$3" = "$4" ]; then printf own; return 0; fi
  local listed; listed="$(ws_repo_pr_authors "$1" "$2" 2>/dev/null)" || return 1
  grep -qxF -- "$3" <<<"$listed" || return 1
  printf listed
}
# What an unlisted author's refusal says to do about it.
solo_pr_author_hint() { # <repo> <author>
  printf "if this workspace should review and land %s's PRs, list it in workspace.yaml under the repo: repos: [{name: %s, pr_authors: [%s]}]" \
    "${2:-that author}" "$1" "${2:-<login>}"
}

# WHAT ELSE A REPO'S OWNER RUNS (lib/serve.sh _serve_dir_owner, the
# unledgered-server report and the idle build-daemon note):
#   repos: [{name: widget, owns_paths: ["~/scratch/widget-*"]}]
# Globs read from the committed workspace.yaml only. ws_owns_glob turns one
# into the pattern a dir is matched against: ~ and ~/ are the home dir, a
# relative glob is under the workspace, a trailing / is dropped (so / alone is
# empty and matches nothing). A dir the pattern matches, or one under it, is
# the repo's; cel doctor (doctor_repo_owns_paths_lines) warns about a glob
# that claims the whole home dir.
ws_owns_glob() { # <wsdir> <glob> -> the pattern
  local g="$2"
  case "$g" in "~") g="$HOME" ;; "~/"*) g="$HOME/${g#"~/"}" ;; /*|"") ;; *) g="$1/$g" ;; esac
  printf '%s' "${g%/}"
}

ws_product_declared() { # <wsdir> <product> - 0 declared, 1 implicit or unknown
  [ "$(_yqr -r --arg p "$2" '(.products // []) | map(select(.name == $p)) | length' \
    "$1/workspace.yaml")" != "0" ]
}

ws_product_get() { # <wsdir> <product> <key>
  _yqr -r --arg p "$2" --arg k "$3" \
    '.products // [] | map(select(.name == $p))[0][$k] // "" | tostring' \
    "$1/workspace.yaml"
}

# THE EFFECTIVE ORCHESTRATOR MODE FOR EVERY PRODUCT, AND WHERE IT CAME FROM.
# `up`, `status`, the dry run, the steward and `cel fleet` all ask this (or
# ws_orchestrator_mode, its one-product form) and nothing else, so they cannot
# derive the mode by different routes and disagree.
#
# Precedence: products[].orchestrator, then layout.orchestrators, then the
# default. Any of auto|manual|none wins at each level - a product may opt IN,
# not only out. The source is returned beside the mode so a reader can tell
# which file said so.
#
# Then, ONE WAY ONLY: when that committed answer is auto, a
# workspace.local.yaml `products[].orchestrator: manual` turns this box's
# agent off (source `workspace.local.yaml`). The merge (lib/yaml.sh) carries
# only that value, so a local auto can never start what a teammate committed
# as manual; cel doctor names one that tries.
#
# ONE READ, ONE jq, HOWEVER MANY PRODUCTS: the committed JSON and the merged
# view (both cached by lib/yaml.sh) go through a single jq, so a caller that
# wants every product (`cel fleet`) pays the same as one that wants one.
# With [product], only that name is answered - declared or not, so an
# unknown name still falls through to the layout and the default.
ws_orchestrator_modes() { # <wsdir> [product] -> "<product>\t<mode>\t<product|layout|default|workspace.local.yaml>" per line
  local bf ef rc=0
  # the committed file and the merged view, each read through its descriptor (_yaml_pin)
  _yaml_pin _yaml_json "$1/workspace.yaml" || return 1
  bf="$_YAML_PIN_FD"
  _yaml_pin _ws_effective_json "$1" || { exec {bf}<&-; return 1; }
  ef="$_YAML_PIN_FD"
  jq -rn --slurpfile b "/dev/fd/$bf" --slurpfile e "/dev/fd/$ef" \
    --arg one "${2:-}" --arg deflt "$(ws_orchestrators_default)" '
    def modes: IN("auto", "manual", "none");
    def own($y; $p): first(($y.products // [])[] | select(.name == $p) | .orchestrator) // "" | tostring;
    $b[0] as $y
    | ($y.layout | if type == "object" then (.orchestrators // "") else "" end | tostring) as $lay
    | ($y.products // []) as $ps
    | (if $one != "" then [$one]
       else ($ps | map(.name)) + (($y.repos // [] | map(.name)) - ([$ps[].repos // []] | flatten)) end)[]
    | . as $p
    | own($y; $p) as $own
    | (if ($own | modes) then [$own, "product"]
       elif ($lay | modes) then [$lay, "layout"]
       else [$deflt, "default"] end)
    | if .[0] == "auto" and own($e[0]; $p) == "manual" then ["manual", "workspace.local.yaml"] else . end
    | [$p] + . | @tsv' || rc=$?
  exec {bf}<&- {ef}<&-
  return "$rc"
}

ws_orchestrator_mode() { # <wsdir> <product> -> "<mode>\t<source>" (ws_orchestrator_modes for one product)
  local line
  line="$(ws_orchestrator_modes "$1" "$2")" || return 1
  printf '%s' "${line#*$'\t'}"
}

# HOW A PRODUCT IS BUILT. `solo`: one agent that plans, builds and ships
# itself, with whatever its own runtime offers - its own worktrees and
# subagents included. Not to be confused with ws_orchestrator_mode above,
# which says whether `cel ws up` starts the product's agent at all.
#
# Declared on the product (`products[].mode`) or, for an implicit product, on
# its repo (`repos[].mode`). Absent means solo. Any other value is printed as
# written, for callers to refuse rather than guess.
ws_build_mode() { # <wsdir> <product> -> solo | <invalid value>
  local m
  if ws_product_declared "$1" "$2"; then
    m="$(ws_product_get "$1" "$2" mode)"
  else
    m="$(ws_repo_get "$1" "$2" mode)"
  fi
  printf '%s' "${m:-solo}"
}

# PEOPLE. A team workspace may name who is in it (workspace.yaml, committed):
#
#   people:
#     - id: sam                     # what homes, decisions and sign-offs name
#       login: sam-example          # their forge login (GitHub or Forgejo)
#       roles: [owner, approver]    # held for every product
#       products: { atlas: [qa] }   # held for one product
#
# Roles are a fixed list (_WS_PERSON_ROLES; cel doctor checks it). Which
# person THIS login is comes from `me: <id>` in its own workspace.local.yaml
# (lib/yaml.sh merges only the local one). It is self-asserted - doctor checks
# it against this login's forge account - and it decides who starts what,
# never who has signed something off. With no people: key nothing changes.
_WS_PERSON_ROLES="owner product-lead qa design release approver"
ws_people_json() { # <wsdir> -> the people: list as compact JSON, [] when absent
  _yqr -c '.people // [] | if type == "array" then . else [] end' "$1/workspace.yaml"
}
ws_me() { # <wsdir> -> this login's person id, or nothing
  # IDENTITY COMES FROM THIS LOGIN'S OWN FILE AND NOWHERE ELSE. Never the
  # merged view: when workspace.local.yaml parses but does not merge
  # (`role_profiles: []`), _ws_effective_json falls back to workspace.yaml
  # alone, and a committed me: would then name this login. No local file, one
  # that does not parse, or a me: that is not a string: no me.
  [ -f "$1/workspace.local.yaml" ] || return 0
  _yqr -r '.me | if type == "string" then . else "" end' "$1/workspace.local.yaml" 2>/dev/null || true
}
ws_person_holds() { # <wsdir> <id> <product> <role> -> 0 when held, workspace-wide or for that product
  [ "$(_yqr -r --arg i "$2" --arg p "$3" --arg r "$4" '
    [(.people // [])[]? | objects | select(.id == $i)
     | ((.roles // []) + ((.products // {})[$p] // []))[]?] | index($r) != null' "$1/workspace.yaml")" = true ]
}
ws_role_holders() { # <wsdir> <product> <role> -> the ids holding it, one per line
  _yqr -r --arg p "$2" --arg r "$3" '
    (.people // [])[]? | objects
    | select(((.roles // []) + ((.products // {})[$p] // [])) | index($r) != null) | .id' "$1/workspace.yaml"
}

# THE LOGIN THAT RUNS A PRODUCT'S AGENTS. Two teammates' boxes would otherwise
# each start `<product>-orch` on the same repos, with disjoint review state.
# Declared on the product (`products[].home`) or, for an implicit product, on
# its repo (`repos[].home`), as with mode:. Absent: any login, as before.
ws_product_home() { # <wsdir> <product> -> a people id, or nothing
  if ws_product_declared "$1" "$2"; then
    ws_product_get "$1" "$2" home
  else
    ws_repo_get "$1" "$2" home
  fi
}
# Is this login the one that runs <product>? 0 when the product has no home
# or this login's me: is its home. Otherwise 1, and the reason on stdout -
# FAIL CLOSED: a login that names no person is not the home of anything.
# `cel agent start` refuses with the reason; `cel ws up` and the steward skip the
# product without a word, because somebody else's product is not a fault.
ws_product_home_check() { # <wsdir> <product>
  local home me
  home="$(ws_product_home "$1" "$2")"
  [ -n "$home" ] || return 0
  me="$(ws_me "$1")"
  [ "$me" != "$home" ] || return 0
  if [ -z "$me" ]; then
    printf "%s runs on %s's login (products[].home: %s); this login names no person (no me: in workspace.local.yaml)" "$2" "$home" "$home"
  else
    printf "%s runs on %s's login (products[].home: %s); this login is %s" "$2" "$home" "$home" "$me"
  fi
  return 1
}

# A PRODUCT'S LEAD (core/roles/lead.md, docs/backlog.md): a standing agent,
# `<product>-lead`, that owns the product's backlog. A product opts in with
# `lead: true` (products[].lead, or repos[].lead for a repo in no product, as
# with home:), read from the committed workspace.yaml only - one login's
# workspace.local.yaml cannot give a product a lead. Absent or false: no
# lead, and nothing about the product changes. Prints `true`, `false`, or a
# value that is neither as written, for `cel agent start lead` to refuse.
ws_product_lead() { # <wsdir> <product> -> true | false | <the value as written>
  local v
  if ws_product_declared "$1" "$2"; then v="$(ws_product_get "$1" "$2" lead)"
  else v="$(ws_repo_get "$1" "$2" lead)"; fi
  printf '%s' "${v:-false}"
}
# Where a product's lead stands, and its role file beside it: under the
# product's own .cel/products/<p>/, declared product or implicit alike.
ws_lead_dir() { printf '%s/.cel/products/%s/lead' "$1" "$2"; }   # <wsdir> <product>
# Does `cel ws up` / the steward keep <product>'s lead up? Its lead is opted
# in, and its agent is one they start (orchestrator: auto, this login's to
# run): the lead starts with its product's agent and never without it.
ws_lead_wanted() { # <wsdir> <product> -> 0 when wanted
  local mode
  [ "$(ws_product_lead "$1" "$2")" = true ] || return 1
  IFS=$'\t' read -r mode _ <<< "$(ws_orchestrator_mode "$1" "$2")"
  [ "$mode" = auto ] || return 1
  ws_product_home_check "$1" "$2" >/dev/null
}

# THE PRODUCTS' HOME AND LEAD, ONE READ PER WORKSPACE (the steward's orchestrators
# step, b281). ws_product_home and ws_product_lead give these values for each
# product from the committed workspace.yaml alone; this gives them all in one jq:
# one line a product, in ws_product_names' order, `<product>\t<home>\t<lead>`. Home
# is "" when none is set; lead is "true", "false", or the value as written.
ws_product_facts() { # <wsdir>
  _yqr -r '. as $y
    | ($y.products // []) as $ps
    | ([$ps[].repos // []] | flatten) as $used
    | (($ps | map(.name)) + (($y.repos // [] | map(.name)) - $used))
    | reduce .[] as $n ([]; if index($n) then . else . + [$n] end) | .[]
    | . as $n
    | ($ps | map(select(.name == $n))) as $d
    | (if ($d | length) != 0 then $d[0] else ($y.repos // [] | map(select(.name == $n))[0]) end) as $o
    | [$n, ($o.home // "" | tostring), (if ($o.lead // "" | tostring) == "" then "false" else ($o.lead | tostring) end)]
    | @tsv' "$1/workspace.yaml"
}

# Where a solo agent keeps its own git worktrees (its role says so), and the
# ones that exist: a directory there is a worktree when it carries a `.git`
# file. Read by fleet (how many), and by gc (which may go).
ws_solo_dir() { printf '%s/.cel/solo/%s' "$1" "$2"; }   # <wsdir> <product>
ws_solo_worktrees() { # <wsdir> <product> -> one path per line
  local d
  for d in "$(ws_solo_dir "$1" "$2")"/*/; do
    [ -f "${d}.git" ] && printf '%s\n' "${d%/}"
  done
  return 0
}

# WORKTREES WHOSE GIT ENTRY IS LOST, wherever cel keeps worktrees: herdr's (~/.herdr/worktrees/<repo>/<name>), the
# review checkouts (_run_review_dir), and in every registered workspace a solo agent's own (.cel/solo/<product>/<name>),
# its lanes' and pipeline steps' (.cel/solo/<product>/lane-<lane>/<name>), the previews (.cel/previews/<name>), the team
# builders' (.cel/teams/<feature>/wt/<name>) and the shared agents' job checkouts
# (.cel/shared/<agent>/<product>/<seq>/job/<name>). A folder there whose .git names a record git no longer has is
# lost: its files are all there, but git no longer knows it is a checkout. One line per folder, each once:
# "<folder>\t<what to say, with the command that re-attaches it in place>". The command puts a fresh record behind the
# folder's own files and keeps every one of them, changed, untracked and ignored alike. Its branch is the one named
# like the folder, as cel names its worktrees, or the one branch named like it but for case (herdr's worktree folders
# are its branches' names in lower case); where none is, the commit the lost record held is not known, and the
# command says where it goes. Nothing is changed here and no git runs: each folder's .git is read and its record
# tested, and a repo's branches are read from its files, so `cel doctor` and every gc sweep can afford it.
worktree_entries_lost() { # -> "<folder>\t<line>" per folder whose record is gone
  local ws p d f rec common repo name br tmp add cmd how ref ng=0
  local -a wsdirs=() dirs=() like=()
  local -A seen=() read_refs=() branch=() lower=()
  while IFS= read -r ws; do
    [ -n "$ws" ] && p="$(registry_path "$ws")" && [ -n "$p" ] && wsdirs+=("$p")
  done < <(registry_names 2>/dev/null)
  shopt -q nullglob && ng=1
  shopt -s nullglob
  dirs=("$HOME"/.herdr/worktrees/*/* "$(_run_review_dir)"/*)
  for p in "${wsdirs[@]}"; do
    dirs+=("$p"/.cel/solo/*/* "$p"/.cel/solo/*/lane-*/* "$p"/.cel/previews/* "$p"/.cel/teams/*/wt/* "$p"/.cel/shared/*/*/*/job/*)
  done
  for d in "${dirs[@]}"; do
    [ -f "$d/.git" ] && [ -z "${seen[$d]:-}" ] || continue
    seen[$d]=1
    _worktree_entry_lost "$d" rec || continue
    common="${rec%/worktrees/*}" name="${d##*/}"
    if [ ! -d "$common" ]; then
      printf '%s\t%s lost its git worktree entry: %s is gone, and its repository %s with it. Its files are kept; there is no repository to re-attach it to\n' \
        "$d" "$d" "$rec" "$common"
      continue
    fi
    repo="$common"; [ "${common##*/}" != .git ] || repo="${common%/.git}"
    if [ -z "${read_refs[$common]:-}" ]; then
      read_refs[$common]=1
      while read -r ref; do
        [ -z "${branch[$common/$ref]:-}" ] || continue
        branch["$common/$ref"]=1; lower["${common,,}/${ref,,}"]+=" $ref"
      done < <(
        [ ! -f "$common/packed-refs" ] || while read -r _ ref; do
          case "$ref" in refs/heads/*) printf '%s\n' "${ref#refs/heads/}" ;; esac
        done < "$common/packed-refs"
        for f in "$common"/refs/heads/*; do [ ! -f "$f" ] || printf '%s\n' "${f##*/}"; done
      )
    fi
    br=""
    if [ -n "${branch[$common/$name]:-}" ] || [ -f "$common/refs/heads/$name" ]; then
      br="$name"
    else
      read -r -a like <<<"${lower[${common,,}/${name,,}]:-}"
      [ "${#like[@]}" != 1 ] || br="${like[0]}"
    fi
    printf -v tmp '%q' "$d.reattach"
    if [ -n "$br" ]; then
      printf -v add '%s %q' "$tmp" "$br"
      how="re-attach it in place, on its branch $br (if $br moved since, its files show as changes against the new tip - check git diff before committing)"
    else
      add="--detach $tmp <commit>"
      how="re-attach it in place at the commit it was on (the lost entry held that, and no branch is named $name; if <commit> is not the one its files came from, they show as changes against it - check git diff before committing)"
    fi
    printf -v cmd 'git -C %q worktree add --no-checkout %s && mv %s/.git %q/.git && rmdir %s && git -C %q worktree repair %q && git -C %q reset -q' \
      "$repo" "$add" "$tmp" "$d" "$tmp" "$repo" "$d" "$d"
    printf '%s\t%s lost its git worktree entry: %s is gone, so git no longer knows it is a checkout. Its files are kept; %s: %s\n' \
      "$d" "$d" "$rec" "$how" "$cmd"
  done
  [ "$ng" = 1 ] || shopt -u nullglob
  return 0
}

# Where that product's orchestrator stands. A declared product has no checkout
# of its own - it is the directory ABOVE its repos' worktrees - so it gets a
# products/ dir; an implicit one keeps standing in its repo, unchanged.
ws_product_dir() { # <wsdir> <product>
  if ws_product_declared "$1" "$2"; then
    printf '%s' "$1/products/$2"
  else
    printf '%s' "$1/repos/$2"
  fi
}

# The single source for every injection surface: cel agent start and the rendered
# CLAUDE.md block both call this, so policy is worded exactly once. Every
# product is built solo, so the block describes the solo build. The optional
# product argument names the product (repos, worktree dir, mailbox); without
# it the block is worded for whichever product's agent reads it.
ws_policy_block() { # <wsdir> [product]
  local d="$1" product="${2:-}" name kind org tsys tadhoc merge pr r
  local p="${product:-<product>}"
  name="$(ws_name "$d")"; kind="$(ws_kind "$d")"; org="$(ws_org "$d")"
  tsys="$(ws_ticket "$d" system)"; tadhoc="$(ws_ticket "$d" adhoc)"
  merge="$(ws_policy "$d" merge)"; pr="$(ws_policy "$d" pr)"
  printf '## Workspace policy\n'
  printf -- '- workspace: %s (kind: %s, org: %s)\n' "$name" "${kind:-unset}" "${org:-unset}"
  if [ -n "$product" ]; then
    printf -- '- product: %s (repos: %s) - cross-repo sequencing inside this product is yours; there is no tier above you for it\n' \
      "$product" "$(ws_product_repos "$d" "$product" | paste -sd, - | sed 's/,/, /g')"
  fi
  printf -- '- build mode: solo - you build and ship this product yourself. Your own runtime is yours to use in full - your own git worktrees (under %s/.cel/solo/%s/), your subagents in parallel, several branches and PRs at once\n' \
    "$d" "$p"
  if [ "$tsys" = "none" ]; then
    printf -- '- tickets: none - never invent ticket references; ad-hoc refs look like %s\n' "${tadhoc:-AH-<yymmdd>}"
  elif [ "$tsys" = "linear" ]; then
    printf -- '- tickets: linear (use the linear skill; MCP tools if present, else `cel-linear`). ONE ticket per work package, and SEARCH BEFORE CREATE - never start work on a ticket someone else has In Progress. THE BRANCH NAME CARRIES THE TICKET ID (`<PREFIX>-<n>-<slug>`): Linear links a PR to its ticket from the branch name alone. Nothing moves your tickets for you: set In Progress when you start, In Review when the PR opens, and Done when it merges (`cel-linear state`). Ad-hoc refs (%s) are for throwaway work only\n' "${tadhoc:-unset}"
  else
    printf -- '- tickets: %s; ad-hoc refs look like %s\n' "${tsys:-unset}" "${tadhoc:-unset}"
  fi
  if [ "$merge" = "self" ]; then
    printf -- '- merge: self - land your own PR with `cel pr land <repo>#<n>` once its review has approved the current head and the required checks are green (it checks both, and merges only that head); never `gh pr merge`\n'
  else
    printf -- '- merge: humans-only - open a PR and stop; only humans merge\n'
  fi
  local pr_open; pr_open="$(ws_policy "$d" pr_open)"
  if [ "${pr_open:-draft}" = "ready" ]; then
    printf -- '- pr: %s, opened READY FOR REVIEW (never draft; a draft is invisible to the reviewer)\n' "${pr:-required}"
  else
    printf -- '- pr: %s, opened as a draft\n' "${pr:-required}"
  fi
  # Reviewers always run on pi (lib/run.sh: idle inbox delivery), whatever
  # review.runtime says, so the policy names pi - not the ignored field. A
  # review block with no model starts no reviewer (the launch refuses), so no
  # agent is told to start one.
  local rmodel
  rmodel="$(ws_review "$d" model)"
  if [ -n "$rmodel" ]; then
    # A repo a lane owns (repos[].lane, ws_repo_pr_owner) sends its reviewers'
    # findings to that lane, whoever started them - said here, where every
    # agent reads where findings go. Nothing is added when no repo has one.
    local owned="" rl
    for r in $(ws_repo_names "$d"); do
      [ -n "$(ws_repo_lane "$d" "$r")" ] || continue
      rl="on $r, to lane \`$(ws_repo_pr_owner "$d" "$r")\`"
      owned="${owned:+$owned; }$rl"
    done
    printf -- '- pr review: after opening a PR, start its reviewer with `cel agent start reviewer --repo <repo> --pr <n>` (pi%s, one pane per PR); it sends findings to you (`%s-orch`)%s. Fix them on the same branch, push, and tell it the new head to re-review\n' \
      "${rmodel:+ model $rmodel}" "$p" "${owned:+ - except on a repo a lane owns, whoever started the reviewer: $owned}"
    # An agent's verdict is never posted to the forge (lib/guard.sh refuses it
    # in every role); `review.post` no longer does anything (cel doctor says so).
    printf -- '- review verdicts: recorded by the reviewer with `cel pr review <repo>#<n> <approved|changes> --head <reviewed-commit-sha> --by <reviewer-alias> --note "<one line>"` and reported by inbox; no agent posts a verdict to the forge (comments only)\n'
    # Said only when the workspace declares extra reviewers or QA agents
    # (review.extra, lib/review-policy.sh), so every other workspace's block
    # is unchanged.
    local extra
    extra="$(_yqr -r '[((.review // {}) | if type == "object" then (.extra // []) else [] end),
        ((.repos // [])[] | (.review // {}) | if type == "object" then (.extra // []) else [] end)]
      | [.[] | if type == "array" then .[] else empty end | select(type == "object" and (.focus | type) == "string")
         | (if .kind == "qa" then "qa " else "" end) + .focus] | unique | join(", ")' "$d/workspace.yaml" 2>/dev/null)" || extra=""
    [ -z "$extra" ] || printf -- '- extra reviewers: review.extra in workspace.yaml requires a specialist reviewer or QA agent (%s) for a PR that touches its paths; `cel agent start reviewer` starts them with the plain one and says why, and `cel pr land` needs each one'"'"'s approval of the head (a QA agent'"'"'s `blocked` is not one)\n' "$extra"
  fi
  local lt rpr rlane
  for r in $(ws_repo_names "$d"); do
    lt="$(ws_repo_get "$d" "$r" linear_team)"
    rpr=""
    [ "$(ws_repo_pr "$d" "$r")" != none ] \
      || rpr='; pr: none - commit on a branch, then rebase onto origin/main and push to main (fast-forward only, never force); no PR'
    # repos[].lane (ws_repo_pr_owner): said only for a repo a lane owns, so
    # every other line is unchanged.
    rlane=""
    [ -z "$(ws_repo_lane "$d" "$r")" ] \
      || rlane="; its PRs belong to lane \`$(ws_repo_pr_owner "$d" "$r")\` (repos[].lane) - it opens and lands them, and the steward's PR nudges and their reviewers' findings go to it"
    printf -- '- repo %s: branch prefix %s, gate `%s`%s%s%s\n' \
      "$r" "$(ws_repo_get "$d" "$r" prefix)" "$(ws_repo_get "$d" "$r" gate)" \
      "${lt:+, linear team $lt}" "$rpr" "$rlane"
  done
  # What this workspace has learned, budgeted (lib/learn.sh). Rendered by a
  # CHILD `cel learn render` rather than by sourcing learn.sh here: learn.sh
  # sources this file for ws_current, and a source cycle for a paragraph is a
  # bad trade. Empty output when there is nothing to say.
  local learned
  learned="$("$CEL_ROOT/bin/cel" learn render --dir "$d" 2>/dev/null || true)"
  [ -z "$learned" ] || printf '\n%s' "$learned"
}

ws_render_role() { # <wsdir> <rolefile> [product]
  [ -f "$2" ] || die "role file not found: $2"
  cat "$2"; printf '\n'; ws_policy_block "$1" "${3:-}"
}

# Replace-or-append the marked block. Body travels via the environment, not
# awk -v: -v would interpret backslash escapes inside the rendered text.
ws_render_claude_block() { # <wsdir> <targetdir>
  local f="$2/CLAUDE.md" block
  block="$(BODY="$(ws_policy_block "$1")" \
    awk '{ if ($0 == "{{POLICY_BLOCK}}") printf "%s\n", ENVIRON["BODY"]; else print }' \
    "$CEL_ROOT/templates/CLAUDE.md.tmpl")"
  if [ -f "$f" ] && grep -q 'cel:policy:begin' "$f"; then
    BLK="$block" awk '
      /cel:policy:begin/ { inblk=1; printf "%s\n", ENVIRON["BLK"]; next }
      /cel:policy:end/   { inblk=0; next }
      !inblk { print }' "$f" > "$f.cel-tmp" && mv "$f.cel-tmp" "$f"
  else
    { [ -f "$f" ] && cat "$f" && printf '\n'; printf '%s\n' "$block"; } \
      > "$f.cel-tmp" && mv "$f.cel-tmp" "$f"
  fi
}

# Workspace skills are scoped: linked into this workspace's checkouts only, and
# the links are gitignored - they point into $HOME and must never be committed.
ws_link_skills() { # <wsdir> <targetdir>
  local s t="$2/.claude/skills"
  mkdir -p "$t"
  # Self-heal: a skill deleted from the workspace must take its repo links
  # with it, or the dangling link keeps shadowing the plane copy of the same
  # name. Only links into THIS workspace's skills dir are ours to prune.
  for s in "$t"/*; do
    [ -L "$s" ] && [ ! -e "$s" ] || continue
    case "$(readlink "$s")" in "$1"/skills/*) rm -f "$s";; esac
  done
  for s in "$1"/skills/*/; do
    [ -f "$s/SKILL.md" ] || continue
    ln -sfn "${s%/}" "$t/$(basename "${s%/}")"
  done
  grep -qxF '.claude/skills' "$2/.gitignore" 2>/dev/null \
    || printf '.claude/skills\n' >> "$2/.gitignore"
}

# VENDORED SKILL SETS AND THE LAUNCH VIEWS. A launch names one directory of
# skills (lib/run.sh _run_workspace_skills, agents.yaml `workspace_skills`), and
# that directory is a VIEW: its skills/<name> link to the skills that launch's
# agents get, .claude/skills points at them (claude reads it), and opencode.json
# lists them (OpenCode reads it). Two kinds of view:
#   <ws>/.cel/skills                       the workspace's agents: the sets its
#                                          workspace.yaml names (vendored-skills.yaml
#                                          `set:`, core/workspace-skills/), and the
#                                          workspace's own skills (<ws>/skills/<name>,
#                                          cel skills scope workspace:<ws>)
#   <ws>/.cel/products/<p>/launch-skills   a product's agents, only when the product
#                                          has skills of its own (cel skills scope
#                                          product:<ws>/<p>): the workspace view's
#                                          links plus its own
# A product's skills reach no other product's agents and not the workspace's.
# Nothing is written into a product repo: no runtime finds skills above a
# repository's git root, and a reviewer's checkout is outside the workspace, so
# every launch names its view (lib/run.sh). Codex has no per-launch directory
# (lib/link.sh links its scoped skills disabled; a launch enables its own by
# name). Views are rebuilt by ws sync and by cel skills when a scope changes.
ws_skills_dir() { printf '%s/.cel/skills' "$1"; }
ws_product_view_dir() { printf '%s/.cel/products/%s/launch-skills' "$1" "$2"; }

# The directory a launch names: a product's view when the product has one (it
# has skills of its own), else the workspace's.
ws_launch_skills_dir() { # <wsdir> [product]
  local pv
  if [ -n "${2:-}" ]; then
    pv="$(ws_product_view_dir "$1" "$2")"
    if [ -d "$pv/skills" ]; then printf '%s' "$pv"; return 0; fi
  fi
  ws_skills_dir "$1"
}

# ONE PLACE'S OWN skills_off LIST, not the effective one ws_skills_off gives a launch: the workspace's top-level list,
# a product's products[] entry, or a repo's repos[] entry (the place the owner edits with cel skills off|on). One name
# per line; nothing when the place has none. The effective list adds the workspace's to a product's.
ws_skills_own() { # <wsdir> <workspace|product|repo> [name] -> the names, one per line
  [ -f "$1/workspace.yaml" ] || return 0
  _yqr -r --arg kind "$2" --arg n "${3:-}" '
    (if $kind == "workspace" then .skills_off
     elif $kind == "product" then ((.products // []) | map(select(type == "object" and .name == $n))[0].skills_off)
     else ((.repos // []) | map(select(type == "object" and .name == $n))[0].skills_off) end)
    // [] | .[]' "$1/workspace.yaml"
}

# THE SKILLS SWITCHED OFF for a launch of <wsdir> [product]: the workspace's skills_off list, and for a
# product that names it, the product's own skills_off list (docs/skills.md "Switching a skill off"). One
# name per line. A list that is not a list of skill names FAILS (status 1, the reason on stderr): a glob or
# a stray entry would switch off more, or less, than it names, so nothing is read as "none". A workspace
# with no workspace.yaml has none.
ws_skills_off() { # <wsdir> [product] -> the names, one per line
  local r bad
  [ -f "$1/workspace.yaml" ] || return 0
  r="$(_yqr -c --arg p "${2:-}" '
    def ok: type == "string" and test("^[a-z0-9]+(-[a-z0-9]+)*$") and length <= 64;
    def listed($where):
      if . == null then {names: [], bad: null}
      elif type != "array" then {names: [], bad: "\($where) must be a list of skill names"}
      elif all(.[]; ok) then {names: ., bad: null}
      else {names: [], bad: "\($where) names \(([.[] | select(ok | not)][0]) | tojson), which is not a skill name (lowercase letters, digits and hyphens)"} end;
    (.skills_off | listed("skills_off")) as $w
    | ((.products // []) | map(select(type == "object" and .name == $p)) | length) as $nprod
    | (if ($p == "") then {names: [], bad: null}
       elif $nprod > 0 then
         ((((.products // []) | map(select(type == "object" and .name == $p)))[0]) | .skills_off
          | listed("products[\($p)].skills_off"))
       else
         # a bare repo: no declared product is named $p, so its switch is on its repos[] entry
         ((((.repos // []) | map(select(type == "object" and .name == $p)))[0] // {}) | .skills_off
          | listed("repos[\($p)].skills_off"))
       end) as $d
    | {names: ($w.names + $d.names | unique), bad: ($w.bad // $d.bad)}' "$1/workspace.yaml")" \
    || { echo "workspace.yaml in $1 cannot be read for skills_off" >&2; return 1; }
  bad="$(jq -r '.bad // empty' <<< "$r")"
  [ -z "$bad" ] || { printf 'workspace.yaml %s\n' "$bad" >&2; return 1; }
  jq -r '.names[]' <<< "$r"
}

# "<name><TAB><folder>" for each skill folder (one with a SKILL.md) under <base>.
_ws_skill_lines() { # <base>
  local d
  for d in "$1"/*/; do
    [ -f "$d/SKILL.md" ] || continue
    d="${d%/}"; printf '%s\t%s\n' "${d##*/}" "$d"
  done
  return 0
}

# Writes one view: its skills/ links are exactly the "<name><TAB><target>" lines
# on stdin. A link of cel's into a set, a workspace's skills or a product's skills
# that is not among them goes; a link or file of the user's stays. A view with
# no skills goes entirely.
_ws_view_write() { # <dir> <wsdir>
  local dir="$1" wsdir="$2" n t l keep=" " lines tmp
  lines="$(cat)"
  if [ -n "$lines" ]; then
    mkdir -p "$dir/skills" || return 1
    while IFS=$'\t' read -r n t; do
      [ -n "$n" ] || continue
      ln -sfn "$t" "$dir/skills/$n" || return 1
      keep+="$n "
    done <<< "$lines"
  elif [ ! -d "$dir" ]; then
    return 0
  fi
  for l in "$dir"/skills/*; do
    [ -L "$l" ] || continue
    t="$(readlink "$l")"
    case "$t" in
      "$CEL_ROOT"/core/workspace-skills/*|"$wsdir"/skills/*|"$wsdir"/.cel/products/*/skills/*)
        case "$keep" in *" ${l##*/} "*) ;; *) rm -f "$l" ;; esac ;;
    esac
  done
  if [ "$keep" = " " ]; then
    rm -f "$dir/.claude/skills" "$dir/opencode.json"
    rmdir "$dir/.claude" "$dir/skills" "$dir" 2>/dev/null || true
    return 0
  fi
  mkdir -p "$dir/.claude" || return 1
  ln -sfn ../skills "$dir/.claude/skills" || return 1
  tmp="$(mktemp "$dir/.opencode.json.XXXXXX")" || return 1
  jq -n --arg s "$dir/skills" '{skills: [$s]}' > "$tmp" \
    && mv -f "$tmp" "$dir/opencode.json" || { rm -f "$tmp"; return 1; }
}

# Builds the workspace's view and each product's view (see above): the sets it
# declares (an unknown set changes nothing), its own skills, and each product's
# own skills in that product's view only.
ws_link_vendored_skills() { # <wsdir>
  local wsdir="$1" sets names="" n p plines set_lines="" own_lines
  [ -f "$CEL_ROOT/vendored-skills.yaml" ] || return 0
  sets="$(_wsy "$wsdir" '(.skill_sets // []) | join(" ")')" || return
  # shellcheck disable=SC2086  # set names are single words
  if [ -n "$sets" ] && ! names="$(python3 "$CEL_ROOT/tools/skills/vendor.py" set $sets 2>&1)"; then
    c_warn "workspace $(_wsy "$wsdir" .name): skill_sets not linked (${names##*vendor.py: })"
    return 0
  fi
  for n in $names; do set_lines+="$n"$'\t'"$CEL_ROOT/core/workspace-skills/$n"$'\n'; done
  own_lines="$(_ws_skill_lines "$wsdir/skills")"
  printf '%s\n' "$set_lines" "$own_lines" | _ws_view_write "$(ws_skills_dir "$wsdir")" "$wsdir" || return
  for p in "$wsdir"/.cel/products/*/; do
    [ -d "$p" ] || continue
    p="${p%/}"; p="${p##*/}"
    plines="$(_ws_skill_lines "$wsdir/.cel/products/$p/skills")"
    if [ -n "$plines" ]; then printf '%s\n' "$set_lines" "$own_lines" "$plines"; fi \
      | _ws_view_write "$(ws_product_view_dir "$wsdir" "$p")" "$wsdir" || return
  done
  [ -z "$set_lines$own_lines" ] || c_ok "workspace $(_wsy "$wsdir" .name) skills linked"
}
