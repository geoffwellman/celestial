#!/bin/bash
# WHAT THE HOST SAYS ABOUT A BOT'S WORKSPACE (tools/bots/session.mjs reads it; docs/bots-contract.md host slice 1).
# cel's own code answers, sourced as bin/cel sources it, so a bot is held to exactly what a launch is held to:
#
#   host.sh pool <workspace>
#       {set, ok, applied, faults: [line], workspace: {name, pool, from} | null,
#        pool: {name, usable, size} | null, door_url, token_file, models: {class: model}}
#       gateway_pools_json (b89/b90: the pool a workspace pays with, its usable accounts, whether pools apply), the
#       door the pool is fenced at (gateway_door_url) and the workspace's door token FILE - never the token - and the
#       workspace's task-class models (subagent_models_for: `cheapest` is its scout class).
#   host.sh workspace <workspace> [product]
#       {name, dir, repos: [{name, dir, read_only, pr, default_branch, origin}], product_repos: [name]}
#       the registry's checkout and workspace.yaml as cel reads them: read_only (ws_repo_read_only), whether work goes
#       through a PR (ws_repo_pr), the default branch from the checkout's origin/HEAD, and the product's repos
#       (ws_product_repos) when a product is named.
#   host.sh workspaces
#       [name] - every workspace in the registry (registry_names).
#   host.sh products <workspace>
#       {repo: product | null} - the product that owns each repo (ws_product_of_repo, the one rule every caller asks).
#
# Prints one JSON object on success. On failure: rc 1, the reason on stderr, nothing on stdout.
set -euo pipefail
CEL_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.." && pwd)"
export CEL_ROOT
# shellcheck source=lib/common.sh
. "$CEL_ROOT/lib/common.sh"
# shellcheck source=lib/registry.sh
. "$CEL_ROOT/lib/registry.sh"
# shellcheck source=lib/workspace.sh
. "$CEL_ROOT/lib/workspace.sh"

_host_fail() { printf 'host: %s\n' "$*" >&2; exit 1; }
# A step's answer is its stdout. cel's die() prints to stdout too, so a step that fails is said by its last line, from
# stdout or stderr, colours and marks taken off.
_host_run() { # <var> <cmd...>
  local __v="$1" __o __e __rc=0; shift
  __e="$(mktemp)" || _host_fail "no temporary file"
  __o="$("$@" 2>"$__e")" || __rc=$?
  if [ "$__rc" -ne 0 ]; then
    __o="$(printf '%s\n%s' "$__o" "$(cat "$__e")" | sed 's/\x1b\[[0-9;]*m//g; s/^ *✗ *//' | grep -v '^[[:space:]]*$' | tail -n 1)"
    rm -f "$__e"; _host_fail "${__o:-$1 failed}"
  fi
  rm -f "$__e"
  printf -v "$__v" '%s' "$__o"
}
_host_ws_name_ok() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || _host_fail "'$1' is not a workspace name"; }

_host_pool() { # <workspace>
  local ws="$1" js models door token
  _host_ws_name_ok "$ws"
  # shellcheck source=lib/gateway.sh
  . "$CEL_ROOT/lib/gateway.sh"
  # shellcheck source=lib/subagents.sh
  . "$CEL_ROOT/lib/subagents.sh"
  _host_run js gateway_pools_json
  _host_run models subagent_models_for "$ws"
  [ -n "$models" ] || models='{}'
  door="$(gateway_door_url)"
  token="$(gateway_door_token_file "$ws")"
  # an account whose sign-in cel could not read counts here, and a pool that has only such accounts is no fault: agents
  # launch on it too, and the door says if it is dead
  jq -nc --argjson js "$js" --argjson m "$models" --arg w "$ws" --arg door "$door" --arg tok "$token" '
    ([$js.workspaces[]? | select(.name == $w)][0] // null) as $row
    | (($js.faults // []) - ($js.unread // [])) as $faults
    | {set: ($js.set == true), ok: ($js.ok == true or ($js.ok == false and ($faults | length) == 0)), applied: ($js.applied == true),
       faults: [$faults[].line],
       workspace: (if $row == null then null else {name: $row.name, pool: $row.pool, from: $row.from} end),
       pool: (if $row == null or $row.pool == null then null
              else ([$js.pools[]? | select(.name == $row.pool)][0] // null)
                | if . == null then null else {name, usable: ([.accounts[] | select(.usable or .sign_in.state == "unknown")] | length), size: (.accounts | length)} end
              end),
       door_url: $door, token_file: $tok, models: $m}'
}

_host_workspace() { # <workspace> [product]
  local ws="$1" product="${2:-}" dir r rd ro pr def origin rows="" prepos="[]"
  _host_ws_name_ok "$ws"
  _host_run dir registry_require "$ws"
  [ -f "$dir/workspace.yaml" ] || _host_fail "workspace '$ws' has no workspace.yaml at $dir"
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    rd="$dir/repos/$r"
    ro=false; ws_repo_read_only "$dir" "$r" && ro=true
    _host_run pr ws_repo_pr "$dir" "$r"
    def=""; origin=""
    if [ -d "$rd" ]; then
      def="$(git -C "$rd" symbolic-ref --short -q refs/remotes/origin/HEAD 2>/dev/null)" || def=""
      def="${def#origin/}"
      origin="$(git -C "$rd" remote get-url origin 2>/dev/null)" || origin=""
    fi
    rows="$rows$(jq -nc --arg n "$r" --arg d "$rd" --argjson ro "$ro" --arg pr "$pr" --arg branch "$def" --arg o "$origin" \
      '{name: $n, dir: $d, read_only: $ro, pr: $pr, default_branch: (if $branch == "" then null else $branch end), origin: (if $o == "" then null else $o end)}')"$'\n'
  done < <(ws_repo_names "$dir")
  if [ -n "$product" ]; then
    _host_ws_name_ok "$product"
    ws_product_names "$dir" | grep -qxF -- "$product" || _host_fail "workspace '$ws' has no product '$product'"
    prepos="$(ws_product_repos "$dir" "$product" | jq -Rsc 'split("\n") | map(select(length > 0))')"
  fi
  jq -nc --arg n "$ws" --arg d "$dir" --argjson repos "$(printf '%s' "$rows" | jq -sc .)" --argjson pr "$prepos" \
    '{name: $n, dir: $d, repos: $repos, product_repos: $pr}'
}

_host_workspaces() {
  local names
  _host_run names registry_names
  printf '%s' "$names" | jq -Rsc 'split("\n") | map(select(length > 0))'
}

_host_products() { # <workspace>
  local ws="$1" dir r p rows=""
  _host_ws_name_ok "$ws"
  _host_run dir registry_require "$ws"
  [ -f "$dir/workspace.yaml" ] || _host_fail "workspace '$ws' has no workspace.yaml at $dir"
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    _host_run p ws_product_of_repo "$dir" "$r"
    rows="$rows$(jq -nc --arg r "$r" --arg p "$p" '{key: $r, value: (if $p == "" then null else $p end)}')"$'\n'
  done < <(ws_repo_names "$dir")
  printf '%s' "$rows" | jq -sc 'from_entries'
}

case "${1:-}" in
  pool) [ $# -eq 2 ] || _host_fail "usage: host.sh pool <workspace>"; _host_pool "$2" ;;
  workspace) [ $# -ge 2 ] && [ $# -le 3 ] || _host_fail "usage: host.sh workspace <workspace> [product]"; _host_workspace "$2" "${3:-}" ;;
  workspaces) [ $# -eq 1 ] || _host_fail "usage: host.sh workspaces"; _host_workspaces ;;
  products) [ $# -eq 2 ] || _host_fail "usage: host.sh products <workspace>"; _host_products "$2" ;;
  *) _host_fail "usage: host.sh pool <workspace> | workspace <workspace> [product] | workspaces | products <workspace>" ;;
esac
