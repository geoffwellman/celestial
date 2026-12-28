# shellcheck shell=bash
# Every box-level check `cel doctor` runs. Prints a report; `cmd_doctor`
# returns non-zero if anything is wrong.
[ -n "${_CEL_DOCTOR:-}" ] && return 0
_CEL_DOCTOR=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/manifest.sh
. "${BASH_SOURCE[0]%/*}/manifest.sh"
# shellcheck source=lib/daytona-keys.sh
. "${BASH_SOURCE[0]%/*}/daytona-keys.sh"
# shellcheck source=lib/externals.sh
. "${BASH_SOURCE[0]%/*}/externals.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/install.sh
. "${BASH_SOURCE[0]%/*}/install.sh"   # extensions_missing
# shellcheck source=lib/run.sh
. "${BASH_SOURCE[0]%/*}/run.sh"   # run_stale_orchestrators and the launch helpers
# shellcheck source=lib/boxguard.sh
. "${BASH_SOURCE[0]%/*}/boxguard.sh"
# shellcheck source=lib/box.sh
. "${BASH_SOURCE[0]%/*}/box.sh"   # box_doctor_line, for the floor check
# shellcheck source=lib/orphans.sh
. "${BASH_SOURCE[0]%/*}/orphans.sh"   # orphans_doctor_line
# shellcheck source=lib/dash.sh
. "${BASH_SOURCE[0]%/*}/dash.sh"   # dash_doctor_line
# shellcheck source=lib/gateway.sh
. "${BASH_SOURCE[0]%/*}/gateway.sh"   # gateway_doctor_line
# shellcheck source=lib/services.sh
. "${BASH_SOURCE[0]%/*}/services.sh"   # _svc_box, for the box services line
# shellcheck source=lib/wslife.sh
. "${BASH_SOURCE[0]%/*}/wslife.sh"   # wslife_doctor_lines, for the nameless agent
# shellcheck source=lib/fleet.sh
. "${BASH_SOURCE[0]%/*}/fleet.sh"   # fleet_mail_doctor_line, for root's mailbox
# shellcheck source=lib/steward_timer.sh
# shellcheck source=lib/serve.sh
. "${BASH_SOURCE[0]%/*}/serve.sh"
. "${BASH_SOURCE[0]%/*}/steward_timer.sh"   # steward_timer_health, steward_timer_upgrade
# shellcheck source=lib/people.sh
. "${BASH_SOURCE[0]%/*}/people.sh"   # people_forge_login, for the me: check

# One line for the services this box runs on nobody's behalf in particular:
# how many it declares and how many are actually answering. The second half is
# the part that matters - a gateway configured in cel.yaml with nothing in
# services.d is a gateway no sweep is watching, so nothing notices if it stops.
doctor_box_services_line() {
  local rows n healthy e url health hauth port
  rows="$(_svc_box)"
  n="$(printf '%s' "$rows" | grep -c . || true)"
  healthy=0
  while IFS= read -r e; do
    [ -n "$e" ] || continue
    url="$(printf '%s' "$e" | jq -r '.url')"
    health="$(printf '%s' "$e" | jq -r '.health // ""')"
    hauth="$(printf '%s' "$e" | jq -r '.health_auth // ""')"
    port="$(svc_port_of_url "$url")"
    svc_listening "$port" || continue
    if [ -n "$health" ] && ! svc_health_ok "$port" "$health" "$hauth"; then continue; fi
    healthy=$((healthy + 1))
  done <<< "$rows"
  printf '  box services: %s declared, %s healthy\n' "${n:-0}" "$healthy"
  if gateway_installed && ! svc_box_declared cel-auth-gateway; then
    printf '  gateway not supervised - cel gateway install\n'
  fi
  return 0
}

# One count line: the inventory itself is what `cel serve list` (ledgered) and
# `cel serve adopt` (unledgered) are for, and a list here buries the findings.
doctor_serve_line() {
  local managed untracked
  managed="$(serve_list_json 2>/dev/null || printf '[]')"
  untracked="$(serve_adopt_json 2>/dev/null || printf '[]')"
  printf '  preview servers: %s ledgered, %s unledgered - see cel serve list (cel serve adopt for the unledgered)\n' \
    "$(printf '%s' "$managed" | jq 'length')" "$(printf '%s' "$untracked" | jq 'length')"
}

# HOW FAR BEHIND THE TREE YOU ARE READING IS. Every conclusion drawn from a
# stale checkout - a benchmark, a review - is truthful about the wrong tree,
# and nothing else says the checkout is stale.
#
# ONLY A CHECKOUT ON ITS DEFAULT BRANCH IS ASKED. A feature branch (or a
# detached head) is behind the default branch by design, and no pull on it
# would change that, so it says nothing - and touches no network: which branch
# is checked out and which is the default (refs/remotes/origin/HEAD) are both
# read locally, before any fetch. The cost: a default branch that has fallen
# behind is not reported while the checkout sits on a feature branch.
#
# A CHECKOUT THAT CANNOT BE ASKED IS UNKNOWN. No remote, no local record of
# the default branch, no network, a remote that refuses - all of them say so
# out loud, because silence here reads as "up to date", which is exactly the
# failure being guarded.
doctor_checkout_behind_line() { # <dir> <label> -> one line, or nothing
  local dir="$1" label="$2" br cur n
  git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || return 0
  if ! git -C "$dir" remote get-url origin >/dev/null 2>&1; then
    printf '%s: UNKNOWN - no origin remote, so how current it is cannot be asked\n' "$label"
    return 0
  fi
  cur="$(git -C "$dir" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
  [ -n "$cur" ] || return 0
  br="$(git -C "$dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)"
  br="${br#origin/}"
  [ -n "$br" ] || {
    printf '%s: UNKNOWN - origin/HEAD is not set locally, so the default branch is unknown - git -C %s remote set-head origin --auto\n' "$label" "$dir"
    return 0; }
  [ "$cur" = "$br" ] || return 0
  if ! git -C "$dir" fetch -q origin "$br" 2>/dev/null; then
    printf '%s: UNKNOWN - origin/%s could not be fetched (offline?), so staleness is unknown\n' "$label" "$br"
    return 0
  fi
  n="$(git -C "$dir" rev-list --count HEAD..FETCH_HEAD 2>/dev/null || true)"
  case "$n" in ''|*[!0-9]*) printf '%s: UNKNOWN - HEAD and origin/%s cannot be compared\n' "$label" "$br"; return 0;; esac
  [ "$n" -gt 0 ] || return 0
  # Remote and branch named: a bare pull follows whatever upstream the branch
  # happens to track, which need not be the default branch counted here.
  printf '%s: %s commits behind origin/%s - git -C %s pull --ff-only origin %s\n' "$label" "$n" "$br" "$dir" "$br"
}

check_roles_and_runtimes() {
  local fail=0 a ad l target strat
  c_hd "Roles and runtimes"

  # A role body in an agents dir is registered as a globally dispatchable
  # subagent in every session on this box, carrying a prompt that references
  # panes, worktrees and .agent/result.md - none of which a subagent has.
  for a in $(agent_names); do
    ad="$(agent_agents_dir "$a")"
    [ -z "$ad" ] || [ ! -d "$ad" ] && continue
    for l in "$ad"/*.md; do
      [ -L "$l" ] || continue
      target="$(readlink -f "$l" 2>/dev/null || true)"
      case "$target" in
        */core/roles/*|*/fleet-agents/agents/*)
          c_err "role body linked as a subagent: $l -> $target"; fail=1 ;;
      esac
    done
  done
  [ "$fail" = 0 ] && c_ok "no role bodies exposed as subagents"

  for a in $(agent_names); do
    strat="$(agent_injection "$a" strategy)"
    case "$strat" in
      append_flag|append_flag_file|agent_file|prompt_arg) ;;
      "") c_err "$a declares no role_injection.strategy"; fail=1 ;;
      *)  c_err "$a has an unknown role_injection.strategy: $strat"; fail=1 ;;
    esac
  done

  # Every managed worktree belongs to herdr, so doctor can find it.
  # An agent-created tree outside herdr is not supervised by the plane.
  if [ -d "$HOME/.omp/wt" ] && [ -n "$(ls -A "$HOME/.omp/wt" 2>/dev/null)" ]; then
    c_err "~/.omp/wt is not empty - a worker created its own worktree outside herdr"
    fail=1
  else
    c_ok "no omp-owned worktrees"
  fi

  return "$fail"
}

# THE WORKSPACE'S OWN GITHUB ACCOUNT. A declared `github.user` that
# is not logged in makes every launch and every plane call for that workspace
# refuse, so doctor says it first, with the fix. `gh auth status` lists every
# logged-in account per host; only whether ours is among them is read here -
# its output is never printed, so no token (masked or not) reaches the report.
doctor_github_account() { # <name> <wsdir>
  local n="$1" wsdir="$2" user host rc=0
  user="$(ws_github_user "$wsdir")"
  [ -n "$user" ] || return 0
  if gh auth status 2>&1 | grep -qE "account ${user}([^A-Za-z0-9-]|\$)"; then
    c_ok "$n: gh account $user logged in"
  else
    c_err "$n: $(ws_github_fix "$user")"; rc=1
  fi
  host="$(ws_github_ssh_host "$wsdir")"
  [ -n "$host" ] || return "$rc"
  # A LITERAL, standalone Host token, never a regex: a dot must not match any
  # character, and a wildcard `Host gh.*` names no key for this account.
  # Case-insensitive, as ssh itself matches Host patterns.
  if awk -v h="$host" 'tolower($1) == "host" {
        for (i = 2; i <= NF; i++) if (tolower($i) == tolower(h)) found = 1 }
      END { exit !found }' "$HOME/.ssh/config" 2>/dev/null; then
    c_ok "$n: ssh alias $host is in ~/.ssh/config"
  else
    c_err "$n: ssh_host '$host' has no Host entry in ~/.ssh/config - add 'Host $host' with 'HostName github.com' and 'IdentityFile <$user's key>' (and add that key to $user on GitHub)"; rc=1
  fi
  return "$rc"
}

# A WORKSPACE IS JUDGED WITH ITS OWN ENV LOADED. A `setup:` check such as
# `test -n "$WIDGET_KEY"` reads a value that lives in the workspace's
# gitignored env.local; run in a bare login shell it would fail on a box that
# is configured correctly and teach a newcomer to distrust the tool.
#
# The env is loaded the way the rest of the tree loads it (ws_env_exports),
# inside a subshell, so one workspace's values cannot reach the next workspace
# or leak back into doctor itself.
#
# A MISSING VALUE AND AN UNREADABLE ENV ARE DIFFERENT FINDINGS. Reporting the
# second as the first sends somebody off to add a key they already added.
doctor_setup_step_status() { # <wsdir> <check> -> ok | unmet | unreadable
  local wsdir="$1" check="$2" exports
  exports="$(ws_env_exports "$wsdir" 2>/dev/null)" || { printf 'unreadable'; return 0; }
  # Loadable at all? env.local is SOURCED, so an unreadable file or a syntax
  # error in it aborts under `set -e` - which is the distinction we need.
  if ! ( set -e; eval "$exports" ) >/dev/null 2>&1; then printf 'unreadable'; return 0; fi
  # bash -l so a check that looks for a BINARY still sees the login-shell PATH;
  # the workspace's exports are inherited through the environment.
  if ( eval "$exports" >/dev/null 2>&1; bash -lc "$check" ) >/dev/null 2>&1; then
    printf 'ok'
  else
    printf 'unmet'
  fi
}

# Zero or more warning lines for one workspace's declared human setup steps.
# Warn only: the walkthrough is /celestial:setup's job, doctor just surfaces
# the drift.
doctor_setup_lines() { # <wsdir> <name>
  local wsdir="$1" n="$2" s_name s_check
  [ -f "$wsdir/workspace.yaml" ] || return 0
  while IFS=$'\t' read -r s_name s_check; do
    [ -n "$s_name" ] && [ -n "$s_check" ] || continue
    case "$(doctor_setup_step_status "$wsdir" "$s_check")" in
      ok) ;;
      unreadable)
        printf "%s: setup step '%s' NOT CHECKED - this workspace's env could not be read (%s/env.local is unreadable or does not parse), so the step may well be done; fix that file and re-run\n" "$n" "$s_name" "$wsdir" ;;
      *)
        printf "%s: setup step '%s' unmet - the value it checks is missing; it belongs in %s/env.local (/celestial:setup walks through it)\n" "$n" "$s_name" "$wsdir" ;;
    esac
  done < <(yq -r '.setup[]? | [.name, .check] | @tsv' "$wsdir/workspace.yaml" 2>/dev/null)
  return 0
}

# pi's auth file stores the Anthropic OAuth expiry alongside its access token.
# Do not inspect or print the token: an absent expiry is unknown, not valid.
# Review-only profiles are excluded: cel agent start reviewer always routes them
# through the gateway (a QA agent's `qa` binding too: it runs as a reviewer),
# so their availability does not depend on pi's login.
doctor_pi_anthropic_lines() { # <wsdir> <workspace name> -> one status line or nothing
  local wsdir="$1" name="$2" profile authfile expires now
  profile="$(_yqr_ws -r '
    . as $ws
    | [
        ($ws | ((.worker_profiles // {}) + (.profiles // {})) | to_entries[]) as $p
        | select($p.value.runtime == "pi")
        | select(($p.value.model // "") | test("^claude"))
        | select($p.value.via != "gateway")
        | ([
            ($ws.role_profiles // {} | to_entries[]?),
            ($ws.repos // [] | .[]? | .role_profiles // {} | to_entries[]?),
            ($ws.products // [] | .[]? | .role_profiles // {} | to_entries[]?)
          ] | map(select(.value == $p.key)) | map(.key)) as $roles
        | select(($roles | length) == 0 or any($roles[]; . != "reviewer" and . != "qa"))
      ]
    | length > 0
    ' "$wsdir")" || return 0
  [ "$profile" = true ] || return 0
  authfile="$(gateway_pi_dir)/auth.json"
  [ -r "$authfile" ] || {
    printf '%s: pi Anthropic credential unknown (auth.json unavailable) - run pi /login, or switch the worker profile to via: gateway\n' "$name"
    return 0
  }
  if [ "$(jq -r '(.anthropic.access // "") != ""' "$authfile" 2>/dev/null || printf false)" != true ]; then
    printf '%s: pi Anthropic credential unknown (access token unavailable) - run pi /login, or switch the worker profile to via: gateway\n' "$name"
    return 0
  fi
  expires="$(jq -r '.anthropic.expires // empty' "$authfile" 2>/dev/null || true)"
  if ! [[ "$expires" =~ ^[0-9]+$ ]]; then
    printf '%s: pi Anthropic credential unknown (expiry unavailable) - run pi /login, or switch the worker profile to via: gateway\n' "$name"
    return 0
  fi
  # pi stores expires in milliseconds since epoch.
  [ "${#expires}" -gt 10 ] && expires="${expires:0:${#expires}-3}"
  now="$(date +%s)"
  if [ "$expires" -le "$now" ]; then
    printf '%s: pi Anthropic credential expired - run pi /login, or switch the worker profile to via: gateway\n' "$name"
  else
    printf '%s: pi Anthropic credential valid until %s\n' "$name" "$(date -d "@$expires" '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || printf 'timestamp %s' "$expires")"
  fi
}

# `review.post` once let a reviewer post its verdict as a GitHub review. No
# agent posts a verdict to a forge any more (lib/guard.sh refuses it in every
# role), so a workspace still setting it is told it does nothing.
doctor_review_post_line() { # <wsdir> <workspace name> -> one warning line or nothing
  local p; p="$(ws_review "$1" post 2>/dev/null)"
  [ -n "$p" ] || return 0
  printf '%s: review.post: %s no longer posts verdicts - a reviewer records its verdict with cel pr review and reports it by inbox; on the forge an agent only comments. Remove review.post\n' "$2" "$p"
}

# THE WORKSPACE'S DEAD KEYS, one warning line each, with the line to delete.
# review.runtime is ignored, reviewers always run on pi. review.post is named
# by doctor_review_post_line and dash.port by lib/dash.sh. A top-level tools:
# is live: cel ws sync warns for each listed tool not on PATH.
doctor_dead_workspace_lines() { # <wsdir> <workspace name> -> warning lines, or nothing
  local f="$1/workspace.yaml" n="$2"
  [ -f "$f" ] || return 0
  if _doctor_cfg_has "$f" review.runtime; then
    printf '%s: review.runtime is ignored - reviewers always run on pi. Remove the review.runtime line\n' "$n"
  fi
  return 0
}

# `worker_profiles:` is now `profiles:` (lib/renames.sh). Both are read for
# one release - profiles: wins a name both declare - so a file still holding
# the old key is told to rename it.
doctor_worker_profiles_line() { # <wsdir> <workspace name> -> one warning line or nothing
  local f
  for f in "$1/workspace.yaml" "$1/workspace.local.yaml"; do
    [ -f "$f" ] || continue
    [ "$(_yqr -r 'has("worker_profiles")' "$f" 2>/dev/null)" = true ] || continue
    printf '%s: %s still has worker_profiles: - it is now profiles: (rename it; worker_profiles: is read until %s, and profiles: wins a name both declare)\n' "$2" "${f##*/}" "$CEL_RENAMES_UNTIL"
  done
}

# THE BOX CONFIG'S DEAD AND LEGACY NAMES, one warning line each. A dead key
# (nothing reads it) is named with the line to delete; a legacy name still read
# is named with the release it stops being read in. Only key names are printed:
# a provider key sits beside some of these, and no value ever leaves here.
# `host:` was `box:` for one day; `gateway.gateway_port` is `gateway.port`; the
# `console:` section is copied to `classifier:` by cel update (lib/update.sh).
doctor_box_config_lines() { # -> one warning line per dead or legacy name, or nothing
  local f k; f="$(cel_config_file)"
  [ -f "$f" ] || return 0
  for k in classifier.provider classifier.model classifier.router.min_confidence console.router.min_confidence gateway.broker_port; do
    if _doctor_cfg_has "$f" "$k"; then
      printf 'config: %s sets %s - nothing reads it, so it does nothing. Remove %s\n' "$f" "$k" "$k"
    fi
  done
  if _doctor_cfg_has "$f" host; then
    printf 'config: %s has a host: section - the name is box: (rename it; host: is read until %s, and box: wins where both set a key)\n' "$f" "$CEL_RENAMES_UNTIL"
  fi
  if _doctor_cfg_has "$f" gateway.gateway_port; then
    printf 'config: %s sets gateway.gateway_port - the name is gateway.port (rename it; gateway_port is read until %s, and gateway.port wins where both set it)\n' "$f" "$CEL_RENAMES_UNTIL"
  fi
  # Before cel update has moved the provider key, console: is a rename still
  # to make; after it (classifier: exists, console: holds no key) it is kept
  # only for a rollback, and the owner is told when it is safe to remove.
  if _doctor_cfg_has "$f" console; then
    if _doctor_cfg_has "$f" classifier && ! _doctor_cfg_has "$f" console.key; then
      printf 'config: %s keeps a console: section only for a rollback to code from before the rename to classifier:, which holds the key now. Remove console: once you will not roll back that far (it is read until %s)\n' "$f" "$CEL_RENAMES_UNTIL"
    else
      printf 'config: %s has a console: section - the name is classifier: (cel update copies it to classifier: once and moves its provider key there; console: is read until %s, for a rollback to code that reads it)\n' "$f" "$CEL_RENAMES_UNTIL"
    fi
  fi
  return 0
}

# Is <dotted.key> in <file> present with a value? Absent and null are both "no".
_doctor_cfg_has() { # <file> <dotted.key> -> 0 when present with a value
  [ "$(_yqr -r --arg k "$2" 'getpath($k | split(".")) != null' "$1" 2>/dev/null)" = true ]
}

# A REPO A LANE OWNS (repos[].lane, lib/workspace.sh ws_repo_pr_owner) has to
# name a lane that is real. One warning per repo whose declared lane is not:
#   - a value no lane can have (not a string, not a name `cel agent start solo --lane`
#     accepts, or one whose mailbox would be cut at 32 characters): ignored,
#     so the repo's PRs stay with the product's agent;
#   - a lane with no lane-state record on this box. `cel agent start solo --lane`
#     makes .cel/solo/<product>/lane-<lane> (its role file, its remembered
#     choices) at its first launch, so a name without one was never started
#     here - a typo, or a lane still to start - and the steward hands the
#     repo's PR nudges back to the product's agent, with a note.
# Never a failure: the PRs still reach someone.
doctor_repo_lane_lines() { # <wsdir> <workspace name> -> warning lines, or nothing
  local wsdir="$1" n="$2" r raw lane p
  for r in $(ws_repo_names "$wsdir"); do
    raw="$(_yqr -r --arg n "$r" '.repos // [] | map(select(.name == $n))[0].lane // empty
      | if type == "string" then . else tojson end' "$wsdir/workspace.yaml" 2>/dev/null)" || raw=""
    [ -n "$raw" ] || continue
    p="$(ws_product_of_repo "$wsdir" "$r")"
    lane="$(ws_repo_lane "$wsdir" "$r")"
    if [ -z "$p" ]; then
      printf "%s/%s: repos[].lane '%s' is ignored: %s belongs to no product (a product of that name lists other repos), so no lane can own its PRs. Rename the repo or list it in a product\n" \
        "$n" "$r" "$raw" "$r"
      continue
    fi
    if [ -z "$lane" ]; then
      if [ "$raw" != orch ] && [[ "$raw" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
        printf "%s/%s: repos[].lane '%s' makes the mailbox %s, not %s-%s (names are cut to 32 characters), so no lane can have it - ignored: %s's PRs stay with %s-orch. Use a shorter lane name\n" \
          "$n" "$r" "$raw" "$(cel_alias_norm "$p/$raw")" "$p" "$raw" "$r" "$p"
      else
        printf "%s/%s: repos[].lane '%s' is not a lane name (lowercase letters and digits, single dashes between them; not orch) - ignored: %s's PRs stay with %s-orch\n" \
          "$n" "$r" "$raw" "$r" "$p"
      fi
      continue
    fi
    [ ! -d "$(ws_solo_dir "$wsdir" "$p")/lane-$lane" ] || continue
    printf "%s/%s: repos[].lane '%s' is not a lane of %s this box has ever started (no %s) - until it runs, the steward hands %s's PR nudges to %s-orch with a note. Fix the name, or start it: cel agent start solo --product %s --lane %s\n" \
      "$n" "$r" "$lane" "$p" "$(ws_solo_dir "$wsdir" "$p")/lane-$lane" "$r" "$p" "$p" "$lane"
  done
}

# EXTRA PR AUTHORS (repos[].pr_authors, lib/workspace.sh ws_repo_pr_authors)
# widen whose PRs `cel pr land` merges, so a malformed one is an error: a
# value that is not a list, or an entry that is not a login-shaped string
# (_WS_LOGIN_RE), names nobody and is ignored - and the owner meant someone.
# One line per repo with a problem.
doctor_repo_pr_authors_lines() { # <wsdir> <workspace name> -> error lines, or nothing
  local wsdir="$1" n="$2" r bad
  for r in $(ws_repo_names "$wsdir"); do
    bad="$(_yqr -r --arg n "$r" --arg re "$_WS_LOGIN_RE" '.repos // [] | map(select(.name == $n))[0]
      | if has("pr_authors") | not then empty
        elif (.pr_authors | type) != "array" then "is not a list (\(.pr_authors | tojson))"
        else [.pr_authors[] | select((type != "string") or (test($re) | not)) | tojson] as $b
          | if $b == [] then empty else "has entries that are not forge logins: \($b | join(", "))" end end' \
      "$wsdir/workspace.yaml" 2>/dev/null)" || bad=""
    [ -z "$bad" ] || printf '%s/%s: repos[].pr_authors %s - ignored; list login-shaped strings, e.g. pr_authors: [example-bot]\n' "$n" "$r" "$bad"
  done
}

# repos[].read_only must be a boolean. Anything else is treated as read-only (fail closed), so it is an error to say so.
doctor_repo_read_only_lines() { # <wsdir> <workspace name> -> error lines, or nothing
  local wsdir="$1" n="$2" r bad
  for r in $(ws_repo_names "$wsdir"); do
    bad="$(_yqr -r --arg n "$r" '.repos // [] | map(select(.name == $n))[0]
      | if has("read_only") and (.read_only | type) != "boolean" then (.read_only | tojson) else empty end' "$wsdir/workspace.yaml" 2>/dev/null)" || bad=""
    [ -z "$bad" ] || printf '%s/%s: repos[].read_only is %s, not true or false - the repo is treated as READ-ONLY until it is a boolean\n' "$n" "$r" "$bad"
  done
}

# A REPO'S preview: BLOCK that cel would refuse: a key it does not read, with the keys that may stand there, and a
# sign-in it cannot run. A warning: only that repo's previews and recordings are refused, and they say the same.
doctor_repo_preview_lines() { # <wsdir> <workspace name> -> warning lines, or nothing
  local wsdir="$1" n="$2" r line
  for r in $(ws_repo_names "$wsdir"); do
    while IFS= read -r line; do
      [ -z "$line" ] || printf '%s/%s: cel does not read %s - previews and recordings of %s are refused until workspace.yaml is fixed\n' "$n" "$r" "$line" "$r"
    done < <(ws_repo_preview_unknown "$wsdir" "$r" say 2>/dev/null)
    while IFS= read -r line; do
      [ -z "$line" ] || printf '%s/%s: %s - recordings of %s are refused until workspace.yaml is fixed\n' "$n" "$r" "$line" "$r"
    done < <(ws_repo_preview_signin_faults "$wsdir" "$r" 2>/dev/null)
  done
}

# A REPO'S owns_paths (lib/workspace.sh ws_owns_glob) that claims the whole
# home dir - ~, ~/, / or a glob the home dir, one of its parents, or every
# name directly in one of them matches (~/*, ~/**, /*, /**) - or the whole
# workspace (a relative *, **) sends every unledgered server and idle build
# daemon under it to that repo's owner. A warning, one line per such glob: it
# still routes somewhere.
doctor_repo_owns_paths_lines() { # <wsdir> <workspace name> -> warning lines, or nothing
  local wsdir="$1" n="$2" r g p a broad what
  for r in $(ws_repo_names "$wsdir"); do
    while IFS= read -r g; do
      [ -n "$g" ] || continue
      p="$(ws_owns_glob "$wsdir" "$g")"; broad=''; what='home dir'
      case "$g" in "~"|"~/"|/) broad=1 ;; esac
      a="$HOME"
      # "@" stands for any name: a glob that matches it under a dir claims
      # everything there, not a named few
      while [ -z "$broad" ] && [ -n "$p" ] && [ -n "$a" ]; do
        # shellcheck disable=SC2053 # the glob is a pattern on purpose
        [[ "$a" == $p || "$a/@" == $p ]] && broad=1
        a="${a%/*}"
      done
      # shellcheck disable=SC2053 # the glob is a pattern on purpose
      [ -n "$broad" ] || [[ "$wsdir/@" != $p ]] || { broad=1; what='workspace'; }
      [ -z "$broad" ] || printf "%s/%s: repos[].owns_paths glob '%s' claims the whole %s - every unledgered server under it would go to %s; list the dirs the repo owns, e.g. ~/code/%s-scratch*\n" \
        "$n" "$r" "$g" "$what" "$(ws_repo_pr_owner "$wsdir" "$r")" "$r"
    done < <(_yqr -r --arg n "$r" '.repos // [] | map(select(.name == $n))[0].owns_paths // []
      | if type == "array" then .[] | strings else empty end' "$wsdir/workspace.yaml" 2>/dev/null)
  done
}

# workspace.local.yaml is allowed to override role_profiles, add
# profiles, override env: keys, name me: and set a product's
# orchestrator: manual (see lib/yaml.sh:_ws_effective_json; the allowed keys
# are _WS_LOCAL_KEYS there).
# Everything else it might contain is silently ignored by the merge, on
# purpose - but silent is wrong for a hand-written, per-box, uncovered-by-CI
# file, so doctor says out loud what the merge would otherwise just drop.
doctor_ws_local_lines() { # <wsdir> <name> -> a red line for each, for each fails doctor; 1 if any
  local wsdir="$1" n="$2" localf="$1/workspace.local.yaml" fail=0
  [ -f "$localf" ] || return 0
  if ! yq . "$localf" >/dev/null 2>&1; then
    c_err "$n: workspace.local.yaml does not parse - falling back to workspace.yaml alone"
    return 1
  fi
  local k
  for k in $(yq -r 'keys_unsorted[]' "$localf" 2>/dev/null); do
    case " $_WS_LOCAL_KEYS " in
      *" $k "*) ;;
      *) c_err "$n: workspace.local.yaml declares '$k' - only ${_WS_LOCAL_KEYS// /, } are read from this file (the rest is team-only, from workspace.yaml), so this is silently ignored"; fail=1 ;;
    esac
  done
  local kind name
  for kind in products repos; do
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      if ! yq -e --arg n "$name" ".${kind}[]? | select(.name == \$n)" "$wsdir/workspace.yaml" >/dev/null 2>&1; then
        c_err "$n: workspace.local.yaml names $kind '$name', which workspace.yaml does not declare - this override is silently ignored"
        fail=1
      fi
    done < <(yq -r ".${kind}[]?.name // empty" "$localf" 2>/dev/null)
    # Inside an entry only routing is personal - plus, on a product, the
    # one-way `orchestrator: manual` (lib/yaml.sh); a local `policy:` or
    # `gate:` on a product/repo is dropped by the merge, so say so.
    local allowed='. != "name" and . != "role_profiles"'
    [ "$kind" = products ] && allowed="$allowed and . != \"orchestrator\""
    while IFS=$'\t' read -r name k; do
      [ -n "$k" ] || continue
      c_err "$n: workspace.local.yaml $kind '$name' declares '$k' - only role_profiles$([ "$kind" = products ] && printf ' and orchestrator: manual are' || printf ' is') read inside an entry, so this is silently ignored"
      fail=1
    done < <(yq -r ".${kind}[]? | .name as \$e | keys_unsorted[] | select($allowed) | [\$e, .] | @tsv" "$localf" 2>/dev/null)
  done
  # orchestrator: is honoured locally in ONE direction only: manual turns this
  # box's agent off. Anything else - above all a local auto over a teammate's
  # committed manual - is dropped, and that must not be silent.
  local v
  while IFS=$'\t' read -r name v; do
    [ -n "$name" ] || continue
    [ "$v" = manual ] && continue
    c_err "$n: workspace.local.yaml product '$name' declares orchestrator: $v - ignored: locally only orchestrator: manual is honoured (it can turn this box's agent off, never on), so $name stays $(ws_orchestrator_mode "$wsdir" "$name" | cut -f1) as workspace.yaml says"
    fail=1
  done < <(yq -r '.products[]? | select(has("orchestrator")) | [.name, (.orchestrator | tostring)] | @tsv' "$localf" 2>/dev/null)
  [ "$fail" -eq 0 ]
}

# One line, always: is a personal override in effect here, and over what. A
# teammate's agent that routes differently from yours is the first thing to
# rule in or out, and "which file won" is not visible anywhere else.
doctor_ws_local_summary() { # <wsdir> <name>
  local localf="$1/workspace.local.yaml" keys
  if [ ! -f "$localf" ]; then
    c_ok "$2: no workspace.local.yaml - routing is workspace.yaml's alone"
    return 0
  fi
  keys="$(yq -r 'keys_unsorted | join(", ")' "$localf" 2>/dev/null || true)"
  c_ok "$2: workspace.local.yaml in effect - overrides: ${keys:-nothing}"
}

# workspace.yaml IS the team contract - policy, merge rules, review flow,
# repos, gates - rendered into every agent's instructions. Left untracked or
# gitignored (the "commit an example, copy it locally" pattern), every clone
# drifts on its own copy and a policy change reaches nobody. So this fails.
doctor_ws_contract_lines() { # <wsdir> <name> -> 1 if the contract is not committed
  local d="$1" n="$2"
  git -C "$d" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  if git -C "$d" check-ignore -q workspace.yaml 2>/dev/null; then
    c_err "$n: workspace.yaml is gitignored - it is the team contract and has to be committed; put personal routing in workspace.local.yaml"
    return 1
  fi
  if ! git -C "$d" ls-files --error-unmatch workspace.yaml >/dev/null 2>&1; then
    c_err "$n: workspace.yaml is not tracked by git - it is the team contract and has to be committed; put personal routing in workspace.local.yaml"
    return 1
  fi
}

# PEOPLE, ME AND HOME (lib/workspace.sh: ws_people_json, ws_me,
# ws_product_home). Errors are declarations that break something: a malformed
# people: entry, a committed me: (it would name the same person on every
# teammate's box), a me: naming nobody, a home naming nobody (every login
# would refuse that product). Warnings are things that may be right: this
# login's forge account is not its me:'s login (doctor cannot always ask the
# right account), no me: where products have a home (this login starts none
# of them), and a team workspace with auto products and no home (every
# teammate's steward starts them). Says nothing for a workspace with none of
# these keys.
doctor_people_lines() { # <wsdir> <name> -> 1 when the declaration is broken
  local wsdir="$1" n="$2" f="$1/workspace.yaml" fail=0 line me people prods p home homes=""
  if [ -n "$(_wsy "$wsdir" '.me')" ]; then
    c_err "$n: workspace.yaml declares me: - it says which person a login is, so it belongs in that login's own workspace.local.yaml (gitignored); remove it from workspace.yaml"
    fail=1
  fi
  prods="$(ws_product_names "$wsdir" | jq -R . | jq -sc .)"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    c_err "$n: people: $line"; fail=1
  done < <(_yqr -r --argjson prods "$prods" --arg roles "$_WS_PERSON_ROLES" '
    ($roles | split(" ")) as $R
    | def badroles($who; $for):
        if type != "array" then "\($who): roles\($for) must be a list"
        else .[] | select((type != "string") or ((. as $r | $R | index($r)) == null))
             | "\($who): role '"'"'\(.)'"'"'\($for) is not one of \($roles)" end;
    if .people == null then empty
    elif (.people | type) != "array" then "must be a list"
    else
      (.people | to_entries[] | .key as $i | .value as $p
       | if ($p | type) != "object" then "entry \($i + 1) is not a mapping"
         else ("person \($p.id // "#\($i + 1)")") as $who
         | (if (($p.id // "") | tostring | test("^[a-z][a-z0-9-]{0,30}$")) then empty
            else "\($who): id '"'"'\($p.id // "")'"'"' - want [a-z][a-z0-9-]{0,30}" end),
           (if $p.login == null or (($p.login | tostring) | test("^[A-Za-z0-9][A-Za-z0-9._-]{0,38}$")) then empty
            else "\($who): login '"'"'\($p.login)'"'"' is not a forge login" end),
           ($p.roles // [] | badroles($who; "")),
           (if ($p.products // {} | type) != "object" then "\($who): products must map a product to its roles"
            else ($p.products // {}) | to_entries[] | .key as $k
              | (if ($prods | index($k)) == null then "\($who): product '"'"'\($k)'"'"' is not in this workspace" else empty end),
                (.value | badroles($who; " for \($k)"))
            end)
         end),
      ([.people[] | objects | .id // empty] | group_by(.) | map(select(length > 1) | .[0])[]
       | "person id '"'"'\(.)'"'"' is declared more than once")
    end' "$f")
  people="$(ws_people_json "$wsdir")"
  me="$(ws_me "$wsdir")"
  for p in $(ws_product_names "$wsdir"); do
    home="$(ws_product_home "$wsdir" "$p")"
    if [ -z "$home" ]; then
      # C1: with no home, every teammate's `cel ws up` and steward start it.
      if [ "$(ws_kind "$wsdir")" = team ] && [ "$(ws_orchestrator_mode "$wsdir" "$p" | cut -f1)" = auto ]; then
        c_warn "$n/$p: orchestrator: auto in a team workspace and no home - every teammate's steward starts $p's agent, and two builders work the same repos; name the login that runs it with home: <people id> (products[].home, or repos[].home for a repo in no product)"
      fi
      continue
    fi
    homes="$homes${homes:+, }$p → $home"
    if ! jq -e --arg h "$home" 'any(.[]; .id == $h)' <<< "$people" >/dev/null; then
      c_err "$n/$p: home: $home names no person in people: - every login refuses to start $p"
      fail=1
    fi
  done
  if [ -n "$me" ]; then
    local login actual
    if ! jq -e --arg m "$me" 'any(.[]; .id == $m)' <<< "$people" >/dev/null; then
      c_err "$n: workspace.local.yaml me: $me names no person in workspace.yaml's people: - fix the id, or add the person"
      fail=1
    else
      login="$(jq -r --arg m "$me" 'first(.[] | select(.id == $m)) | .login // ""' <<< "$people")"
      if [ -z "$login" ]; then
        c_ok "$n: this login is $me (no forge login declared to check it against)"
      else
        actual="$(people_forge_login "$wsdir")"
        if [ -z "$actual" ]; then
          c_warn "$n: this login is $me (login $login), but doctor could not tell this login's own forge account to check it"
        elif [ "$actual" = "$login" ]; then
          c_ok "$n: this login is $me ($login)"
        else
          c_warn "$n: workspace.local.yaml says this login is $me, whose login is $login, but this login's own forge account is $actual - fix me:, or log in as $login"
        fi
      fi
    fi
  elif [ -n "$homes" ]; then
    c_warn "$n: this login names no person (no me: in workspace.local.yaml), so it starts none of the products with a home ($homes) - add me: <your people id>"
  fi
  [ -z "$homes" ] || [ -z "$me" ] || c_ok "$n: product homes: $homes"
  return "$fail"
}

# A workspace whose mail is in its store has an hourly copy (docs/inbox.md, "The copy of a store"). A quiet store's copy is old
# and good, so the line has both times: when the copy was last checked against the store, which must be recent, and when it changed.
# A mailbox file its owner may not write is sealed, so there is or was a store, though none is there now.
doctor_store_copy_line() { # <ws> -> its line, or nothing when files hold its mail; 1 when the check is old, or the copy bad or gone
  local d="${CEL_INBOX_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/inbox}"
  [ -e "$d/$1.db" ] || { [ -e "$d/$1.jsonl" ] && [ ! -w "$d/$1.jsonl" ]; } || return 0
  "$CEL_ROOT/bin/cel" store copies "$1" 2>&1
}

# Per-registered-workspace audit. Warnings (local-only, uncloned
# repos, missing gate binaries) never fail the pass; only c_err findings do.
check_workspaces() {
  local fail=0 n path remote r url gate first role rt bin_

  # Every managed worktree belongs to herdr. A worker-created one here is drift
  # from the same bug class check_roles_and_runtimes guards at the box level.
  if [ -d "$HOME/.omp/wt" ] && [ -n "$(ls -A "$HOME/.omp/wt" 2>/dev/null)" ]; then
    c_err "worker-created worktrees found under ~/.omp/wt (worktrees must belong to herdr)"
    fail=1
  fi

  for n in $(registry_names); do
    c_hd "Workspace: $n"
    path="$(registry_path "$n")"
    if [ -z "$path" ] || [ ! -d "$path" ]; then
      c_err "$n: registered path missing: ${path:-<empty>}"
      fail=1
      continue
    fi
    if ! yq . "$path/workspace.yaml" >/dev/null 2>&1; then
      c_err "$n: workspace.yaml does not parse"
      fail=1
      continue
    fi

    remote="$(registry_remote "$n")"
    [ -n "$remote" ] || c_warn "$n is local-only (cel ws push $n to publish)"
    doctor_github_account "$n" "$path" || fail=1
    # The review policy, read exactly as `cel pr land` reads it: an error
    # here is a land that refuses (lib/review-policy.sh).
    local rp_line rp_out
    rp_out="$(. "$CEL_ROOT/lib/review-policy.sh" && review_policy_problems "$path")"
    while IFS= read -r rp_line; do
      [ -n "$rp_line" ] || continue
      c_err "$n: $rp_line - cel pr land refuses its PRs until it is fixed"; fail=1
    done <<<"$rp_out"

    # A MAILBOX WITH NO READER IS A FAULT, NOT SILENCE. `root` is a name - the
    # top, whoever is listening - and a core that is not running listens to
    # nothing.
    # A root mailbox that cannot be read is red and fails the pass: root is then the only
    # reader left, and the steward cannot tell core through it. A corrupt one and an unread
    # count stay warnings (fleet_mail_doctor_line says which by its words).
    local mailline; mailline="$(fleet_mail_doctor_line "$n" 2>/dev/null || true)"
    case "$mailline" in
      "") ;;
      *"cannot be read - "*) c_err "${mailline#  }"; fail=1 ;;
      *) c_warn "${mailline#  }" ;;
    esac

    local copyline
    if copyline="$(doctor_store_copy_line "$n")"; then [ -z "$copyline" ] || c_ok "$copyline"
    else c_err "$copyline"; fail=1; fi

    local pi_authline
    pi_authline="$(doctor_pi_anthropic_lines "$path" "$n")"
    [ -z "$pi_authline" ] || c_warn "$pi_authline"

    for r in $(ws_repo_names "$path"); do
      url="$(ws_repo_get "$path" "$r" url)"
      [ -z "$url" ] || [ -d "$path/repos/$r/.git" ] \
        || c_warn "$n/$r: not cloned - run cel ws sync"
      # ...and if it IS cloned, whether what it holds is current. A reviewer
      # or a benchmark reading a stale checkout answers about the wrong tree.
      local behind
      behind="$(doctor_checkout_behind_line "$path/repos/$r" "$n/$r" 2>/dev/null || true)"
      [ -z "$behind" ] || c_warn "$behind"
      gate="$(ws_repo_get "$path" "$r" gate)"
      if [ -z "$gate" ] || [ "$gate" = null ]; then
        # Without a gate the only verification is a reviewer's prose, and
        # `cel pr land` has nothing to refuse on. Said every doctor run
        # until someone declares one.
        c_warn "$n/$r: no test gate declared - verification here is prose; set repos[].gate to a command that fails when the code is wrong"
      elif [ -n "$gate" ]; then
        first="${gate%% *}"
        have "$first" || c_warn "$n/$r: gate command '$first' not on PATH (repo-local bins are invisible here)"
      fi
    done

    if grep -qxF 'repos/' "$path/.gitignore" 2>/dev/null \
      && grep -qxF 'spikes/' "$path/.gitignore" 2>/dev/null \
      && grep -qxF '.cel/' "$path/.gitignore" 2>/dev/null; then
      :
    else
      c_err "$n: .gitignore must contain repos/, spikes/ and .cel/"
      fail=1
    fi

    for r in "$path"/repos/*/.claude/skills/*; do
      [ -L "$r" ] || continue
      [ -e "$r" ] && continue
      c_err "$n: dangling skill symlink: $r"
      fail=1
    done

    # Declared human setup steps (workspace.yaml `setup:` - tokens, logins),
    # each judged with that workspace's own env loaded. See doctor_setup_lines.
    local setupline
    while IFS= read -r setupline; do
      [ -z "$setupline" ] || c_warn "$setupline"
    done < <(doctor_setup_lines "$path" "$n")
    setupline="$(doctor_review_post_line "$path" "$n")"
    [ -z "$setupline" ] || c_warn "$setupline"
    while IFS= read -r setupline; do
      [ -z "$setupline" ] || c_warn "$setupline"
    done < <(doctor_dead_workspace_lines "$path" "$n")
    while IFS= read -r setupline; do
      [ -z "$setupline" ] || c_warn "$setupline"
    done < <(doctor_worker_profiles_line "$path" "$n")
    while IFS= read -r setupline; do
      [ -z "$setupline" ] || c_warn "$setupline"
    done < <(doctor_repo_lane_lines "$path" "$n")
    while IFS= read -r setupline; do
      [ -z "$setupline" ] || { c_err "$setupline"; fail=1; }
    done < <(doctor_repo_pr_authors_lines "$path" "$n")
    while IFS= read -r setupline; do
      [ -z "$setupline" ] || { c_err "$setupline"; fail=1; }
    done < <(doctor_repo_read_only_lines "$path" "$n")
    while IFS= read -r setupline; do
      [ -z "$setupline" ] || c_warn "$setupline"
    done < <(doctor_repo_owns_paths_lines "$path" "$n")
    while IFS= read -r setupline; do
      [ -z "$setupline" ] || c_warn "$setupline"
    done < <(doctor_repo_preview_lines "$path" "$n")

    doctor_ws_local_summary "$path" "$n"
    doctor_ws_local_lines "$path" "$n" || fail=1
    doctor_ws_contract_lines "$path" "$n" || fail=1
    doctor_people_lines "$path" "$n" || fail=1

    for role in orchestrator; do
      rt="$(ws_runtime "$path" "$role")"
      bin_="$(agent_get "$rt" bin)"
      if [ -z "$bin_" ] || ! have "$bin_"; then
        c_err "$n: runtime $role='$rt' has no installed agent bin"
        fail=1
      fi
    done

  done

  return "$fail"
}

check_externals() {
  local base="$CEL_ROOT/externals.yaml"
  c_hd "Externals"
  [ -f "$base" ] || { c_warn "no externals.yaml"; return 0; }
  if externals_conflicts "$base"; then
    c_ok "$(externals_merge "$base" | wc -l) externals declared, no source/ref conflicts"
    return 0
  fi
  c_err "externals source/ref conflict"
  return 1
}

# A LEAKED SUITE LOCK IS A BOX-WIDE OUTAGE AND NOTHING ELSE SAYS SO: every
# gate on the box queues behind it. A child that inherited the runner's lock
# descriptor (a stray `sleep` reparented to pid 1) keeps the lock alive after
# the runner is gone; tests/run.sh and cel-verify close the descriptor in every
# child, but an operator staring at a queue needs to be told which it is.
# Held by a live suite is normal and silent; held by a process running
# somewhere that is not a checkout is a leak - a suite runs from inside a
# checkout, a stray `sleep` does not. The holder is the process the kernel
# says holds the lock (suite_lock_live_holder), never the pid the file still
# names: anything can hold it without writing a word there.
#
# The path is resolved the same way tests/run.sh resolves it; doctor takes no
# lock of its own, it only asks whether one can be taken.
_doctor_suite_lock_path() {
  if [ -n "${CEL_SUITE_LOCK:-}" ]; then printf '%s' "$CEL_SUITE_LOCK"; return 0; fi
  if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR" ]; then
    printf '%s/cel-suite.lock' "$XDG_RUNTIME_DIR"; return 0
  fi
  printf '%s/cel-suite-%s.lock' "${TMPDIR:-/tmp}" "${UID:-0}"
}

# THE BOX'S EXEC RATE, COUNTED. Leaked `cel inbox watch` processes and the
# fork rate they drive stay invisible until something counts them.
#
# ONE WATCHER PER PARENT. `pgrep -cf 'cel inbox watch'` counted processes, and
# a bash watcher's pipeline subshells carry its argv, so one watcher counted
# two or three times. A watcher is any argv with the words `inbox watch`,
# whatever argv[0] is - bash (`bash <root>/bin/cel inbox watch …`) or Rust
# (`<bin dir>/cel inbox watch …`, one process) - counted once per distinct
# parent: its `--parent N`, or its real parent when it names none, where a
# process whose real parent is itself a watcher is that watcher's element.
# The bash ones are counted the same way: the mixed-version window is closed
# when none is left. One pass over /proc with builtins, no fork per pid; the
# suite points it at a fixture tree (CEL_PROC_DIR, honoured only under
# tests/run.sh, as lib/identity.sh reads it).
_doctor_watch_counts() { # -> "<watchers> <bash watchers>"
  local proc=/proc d pid i w key stat comm
  local -a a=()
  local -A ppid_of=() key_of=() bash_of=() all=() bash_keys=()
  if [ -n "${CEL_PROC_DIR:-}" ] && cel_under_suite; then proc="$CEL_PROC_DIR"; fi
  for d in "$proc"/[0-9]*; do
    a=(); { mapfile -d '' -t a <"$d/cmdline"; } 2>/dev/null || continue
    w=-1
    for ((i=0; i+1<${#a[@]}; i++)); do
      if [ "${a[$i]}" = inbox ] && [ "${a[$((i+1))]}" = watch ]; then w=$i; break; fi
    done
    [ "$w" -ge 0 ] || continue
    pid="${d##*/}"; stat=""
    { IFS= read -r stat <"$d/stat"; } 2>/dev/null || continue
    comm="${stat#*(}"; comm="${comm%) *}"
    stat="${stat##*) }"; read -r _ "ppid_of[$pid]" _ <<<"$stat"
    key=""
    for ((i=w+2; i+1<${#a[@]}; i++)); do
      [ "${a[$i]}" = --parent ] && key="${a[$((i+1))]}"
    done
    key_of[$pid]="$key"
    case "${a[0]##*/}" in bash|sh) bash_of[$pid]=1 ;; esac
    [ "$comm" = bash ] && bash_of[$pid]=1
    if [ "$w" -ge 2 ] && [ "${a[$((w-1))]%/bin/cel}" != "${a[$((w-1))]}" ]; then
      for ((i=0; i<w-1; i++)); do
        case "${a[$i]##*/}" in bash|sh) bash_of[$pid]=1 ;; esac
      done
    fi
  done
  for pid in "${!key_of[@]}"; do
    key="${key_of[$pid]}"
    if [ -z "$key" ]; then
      key="${ppid_of[$pid]:-0}"
      [ -z "${key_of[$key]+x}" ] || continue
    fi
    all[$key]=1
    [ -z "${bash_of[$pid]:-}" ] || bash_keys[$key]=1
  done
  printf '%s %s' "${#all[@]}" "${#bash_keys[@]}"
}
doctor_exec_load_line() { # -> two lines (the watchers, then the bash ones left); 1 when over the bound
  local w b wmax="${CEL_DOCTOR_WATCH_MAX:-60}"
  read -r w b <<<"$(_doctor_watch_counts)"
  printf 'inbox watchers: %s (bound %s)\n' "$w" "$wmax"
  printf 'bash watchers still running: %s\n' "$b"
  [ "$w" -le "$wmax" ]
}
# THE WATCHES OF EVERY WORKSPACE THAT FOLLOW FEWER THAN THE REGISTRY (b306). A watch of every
# workspace (cel inbox watch --all-workspaces --for <who> --parent <pid>) keeps what it follows in
# its lock under $XDG_RUNTIME_DIR/cel-inbox-watch/: a line `follows`, then one workspace a line,
# rewritten on each change. Doctor reads that and nothing else. A lock with no `follows` line (a
# watch from before that record) is not judged; nor is a watch with no --parent, which keeps no lock.
# A registry changed after the lock is not judged for a look interval: an idle watch sleeps up to
# _DOCTOR_WATCH_LOOK_SECS (the longest sleep of Notices::next in rust/crates/cel-inbox/src/watch.rs)
# before it looks at the registry, so a registration a minute old is not a fault yet.
_DOCTOR_WATCH_LOOK_SECS=3600
doctor_watch_follow_lines() { # -> one red line per such watch; 1 when there is one
  local proc=/proc d pid i w who parent lock n g found reg_out reg_t rt="${XDG_RUNTIME_DIR:-}"
  local every nreg bad=0
  local -a a=() reg=() ls=() miss=()
  [ -n "$rt" ] || rt="${TMPDIR:-/tmp}"
  if [ -n "${CEL_PROC_DIR:-}" ] && cel_under_suite; then proc="$CEL_PROC_DIR"; fi
  reg_out="$(registry_names 2>/dev/null)" || return 0
  [ -n "$reg_out" ] || return 0
  mapfile -t reg <<<"$reg_out"
  nreg=${#reg[@]}
  for d in "$proc"/[0-9]*; do
    a=(); { mapfile -d '' -t a <"$d/cmdline"; } 2>/dev/null || continue
    w=-1
    for ((i=0; i+1<${#a[@]}; i++)); do
      if [ "${a[$i]}" = inbox ] && [ "${a[$((i+1))]}" = watch ]; then w=$i; break; fi
    done
    [ "$w" -ge 0 ] || continue
    every=0; who=""; parent=""
    for ((i=w+2; i<${#a[@]}; i++)); do
      case "${a[$i]}" in
        --all-workspaces) every=1 ;;
        --for) who="${a[$((i+1))]-}" ;;
        --parent) parent="${a[$((i+1))]-}" ;;
      esac
    done
    [ "$every" = 1 ] && [ -n "$parent" ] || continue
    # The lock's name is the reader's normalised name: a name that is not already normalised is not guessed at.
    [[ "$who" =~ ^[a-z][a-z0-9_-]{0,31}$ && "$parent" =~ ^[0-9]+$ ]] || continue
    lock="$rt/cel-inbox-watch/$who.$parent.lock"
    { mapfile -t ls <"$lock"; } 2>/dev/null || continue
    [ "${ls[0]-}" = follows ] || continue
    miss=()
    for n in "${reg[@]}"; do
      found=0
      for g in "${ls[@]:1}"; do [ "$g" = "$n" ] && { found=1; break; }; done
      [ "$found" = 1 ] || miss+=("$n")
    done
    [ "${#miss[@]}" -gt 0 ] || continue
    # A registry changed after the lock and within the look interval: the watch has not had to look yet.
    if [ "$CEL_REGISTRY" -nt "$lock" ]; then
      reg_t="$(stat -c %Y "$CEL_REGISTRY" 2>/dev/null)" || reg_t=0
      [ $(( $(printf '%(%s)T' -1) - reg_t )) -ge "$_DOCTOR_WATCH_LOOK_SECS" ] || continue
    fi
    pid="${d##*/}"
    printf 'inbox watch of every workspace for %s (pid %s) follows %s of %s registered workspaces; not following %s\n' \
      "$who" "$pid" "$((nreg - ${#miss[@]}))" "$nreg" "${miss[*]}"
    bad=1
  done
  return "$bad"
}
# THE RATE IS JUDGED OVER 10 TO 30 MINUTES, never over a moment (b262): the
# kernel's count of processes started since boot, at each of the steward's
# samples (cel-steward, steps/small.rs), against the oldest sample 10 to 30
# minutes older. One burst of a steward pass cannot move it.
# THE DAY (b268): the same rate at each sample of the last day, whose median is
# "usual here" and whose highest is "highest in a day"; and each service whose
# look, kept in the samples, started over $1 a second in each of the last three
# samples of the last twenty minutes. Those three are of this boot, dated no later
# than now (two seconds' grace), and span at least eight minutes from the first to
# the last: three runs one after another are not three passes. A sample dated in
# the future, or from before a boot, is no evidence either way. The last 300 lines: a day at the steward's
# five-minute tick is 288, and the 30 minutes behind its oldest sample six more.
# A sample's partner is looked for among the 40 samples before it: 200 minutes at
# the five-minute tick, so the 10-to-30-minute window is always inside it.
# -> one line each: "R <per second> <minutes>" for the rate now, nothing when no
# sample is 10 to 30 minutes old; "U <usual> <highest> <span minutes>", with
# "U - - 0" when no sample has a rate; "S <service> <per second> <minutes>" for
# each red service, most first. Nothing at all when the box has no count.
_doctor_started_since() { # [service bound, a second]
  local proc=/proc now boot f="${CEL_SAMPLES_FILE:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/samples.jsonl}"
  cel_under_suite && proc="${CEL_PROC_DIR:-/proc}"
  read -r now boot <<<"$(awk '/^processes /{p = $2} /^btime /{b = $2} END{print p, b}' "$proc/stat" 2>/dev/null)"
  [ -n "$boot" ] && [ -r "$f" ] || return 0
  tail -n 300 "$f" | jq -Rrn --argjson n "$now" --argjson b "$boot" --argjson t "$(date +%s)" --argjson svc "${1:-60}" '
    def near: (. - $b) as $d | $d >= -2 and $d <= 2; # a clock step can move the boot time by a second
    def median: sort | length as $k | if $k % 2 == 1 then .[($k - 1) / 2 | floor] else (.[$k / 2 - 1 | floor] + .[$k / 2 | floor]) / 2 end;
    [inputs | fromjson? | select(type == "object")] as $all
    | [$all[] | select((.boot | type) == "number" and (.boot | near) and (.started | type) == "number"
          and .started <= $n and (.ts | type) == "string")
        | {s: .started, at: ((.ts | fromdateiso8601?) // empty)}
        | select(($t - .at) >= -2)] | sort_by(.at) as $S
    | (([$S[] | {s, age: ($t - .at)} | select(.age >= 600 and .age <= 1800)] | max_by(.age) // empty) as $now
        | "R \((($n - $now.s) / $now.age) | floor) \(($now.age / 60) | round)"),
      ([range(0; $S | length) as $i | $S[$i] as $x
          | select($t - $x.at <= 86400)
          | [$S[([0, $i - 40] | max):$i][] | select(($x.at - .at) >= 600 and ($x.at - .at) <= 1800)] as $c
          | select($c | length > 0)
          | ($c | max_by($x.at - .at)) as $p
          | select($x.s >= $p.s)
          | {at: $x.at, r: (($x.s - $p.s) / ($x.at - $p.at))}] as $P
        | if ($P | length) == 0 then "U - - 0"
          else "U \($P | map(.r) | median | floor) \($P | map(.r) | max | floor) \(((($t - ($P | map(.at) | min)) / 60) | floor))" end),
      ([$all[] | select((.watch | type) == "object" and (.watch.services | type) == "object"
          and (.watch.secs | type) == "number" and .watch.secs > 0 and (.ts | type) == "string"
          and (.boot | type) == "number" and (.boot | near))
        | {at: ((.ts | fromdateiso8601?) // empty), secs: .watch.secs, svc: .watch.services}
        | select(($t - .at) >= -2 and ($t - .at) <= 1200)] | sort_by(.at) as $W
        | if ($W | length) < 3 then empty
          else $W[-3:] as $L
            | if ($L[2].at - $L[0].at) < 480 then empty
              else
                [$L[2].svc | keys[] as $name
                  | [$L[] | ((.svc[$name] // 0) / .secs)] as $r
                  | select(all($r[]; . > $svc))
                  | {name: $name, now: ($r[2] | floor), mins: ((($t - $L[0].at) / 60) | round)}]
                | sort_by(-.now) | .[] | "S \(.name) \(.now) \(.mins)"
              end
          end)' 2>/dev/null || true
}
# WHO STARTS THE MOST, by service or agent: ten seconds of watching, asked only
# once the rate is over its bound. A process that ends between two looks is in
# the total alone. Nothing when the runtime cannot say.
_doctor_started_by() {
  local out bin; bin="$(rt_bin_dir)/cel"
  [ -x "$bin" ] && out="$("$bin" processes-started 10 2>/dev/null)" || return 0
  awk 'NR == 1 { if ($0 !~ /^[0-9]+ [0-9]+$/) exit; all = $1; secs = $2; next }
    { n = $1; sub(/^[0-9]+ /, ""); seen += n; if (NR <= 4) top = top (top == "" ? "" : ", ") $0 " " n }
    END { if (top != "") printf "most now from %s (of %d whose starter was seen, %d started in %d s)", top, seen, all, secs }' <<<"$out"
}
# Its first words, `processes started:`, are how cel update tells box load from
# what an install can break (_update_judge, lib/update.sh).
# 1,000 a second: 29 hours of ordinary work here (24 to 26 December: suites, a backup,
# an install) had a 10-to-30-minute rate with a median of 339, 99% under 698, highest 764.
doctor_started_line() { # one line; 1 when the total is over its bound or a service is red
  local max="${CEL_DOCTOR_FORK_MAX:-1000}" svcmax=60 kind a b c r="" m="" usual="-" hi="-" span=0
  local red=0 who usual_txt joined="" sep="" p s
  local -a parts=()
  while read -r kind a b c; do
    case "$kind" in
      R) r=$a m=$b ;;
      U) usual=$a hi=$b span=$c ;;
      S) parts+=("$a has started over $svcmax a second for $c min (now $b), a service that should start few"); red=1 ;;
    esac
  done <<<"$(_doctor_started_since "$svcmax")"
  if [ -z "$r" ]; then
    s="processes started: not judged yet - the steward has no sample from 10 to 30 minutes ago"
  else
    if [ "$usual" = - ]; then usual_txt="usual here not known yet"
    elif [ "$span" -lt 180 ]; then usual_txt="usual here $usual over only $span min of samples; highest in them $hi"
    else usual_txt="usual here $usual, highest in a day $hi"
    fi
    if [ "$r" -gt "$max" ]; then
      red=1; who="$(_doctor_started_by)"
      [ -z "$who" ] || parts=("$who" ${parts[@]+"${parts[@]}"})
    fi
    s="processes started: $r/sec over the last $m min ($usual_txt; red over $max)"
  fi
  for p in ${parts[@]+"${parts[@]}"}; do joined="$joined$sep$p"; sep="; "; done
  printf '%s%s' "$s" "${joined:+ - $joined}"
  [ "$red" -eq 0 ]
}

doctor_suite_lock_line() { # -> one line when the box's suite lock has leaked
  local path live pid cwd cmd
  path="$(_doctor_suite_lock_path)"
  [ "$path" = none ] && return 0
  [ -f "$path" ] || return 0
  have flock || return 0
  # Nobody is holding it: there is nothing to report, stale contents or not.
  flock -n "$path" -c true >/dev/null 2>&1 && return 0
  live="$(suite_lock_live_holder "$path")" \
    || { printf 'suite lock held but no process found holding it (%s) - see /proc/locks, or run cel gc --orphans\n' "$path"; return 0; }
  pid="${live%% *}"
  cwd="$(readlink "/proc/$pid/cwd" 2>/dev/null || true)"
  # A checkout is where a suite runs from. Anything else holding this lock
  # inherited it rather than took it.
  [ -n "$cwd" ] && [ -e "$cwd/.git" ] && return 0
  cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | cut -c1-40)"
  [ -n "$cmd" ] || cmd="gone"
  printf 'suite lock leaked (pid %s, %s) - kill it or run cel gc --orphans\n' "$pid" "${cmd% }"
}

# AWAY FROM KEYBOARD, AND FOR HOW MUCH LONGER. An AFK mode that stays on
# because nobody turned it off is how a fortnight of unattended merges happens,
# so the one state doctor must never leave unsaid is "on, past the hour you
# gave it". Silent when AFK was never armed: a permanent "AFK off" row is a row
# that teaches an operator to stop reading the section.
doctor_afk_line() { # -> one line about AFK, or nothing
  # shellcheck source=lib/afk.sh
  . "$CEL_ROOT/lib/afk.sh"
  local s; s="$(afk_state_json)"
  [ "$(printf '%s' "$s" | jq -r '.on')" = true ] || return 0
  local until_t; until_t="$(printf '%s' "$s" | jq -r '(.until // "") | if . == "" then "no declared hour" else . end')"
  if [ "$(printf '%s' "$s" | jq -r '.expired')" = true ]; then
    printf 'AFK expired at %s and is still on - the factory reads it as off, so nothing is acting, but say so: cel afk off\n' "$until_t"
    return 0
  fi
  printf 'AFK on until %s%s - solo agents may land, rebase and resolve bot threads on their own (cel afk log)\n' \
    "$until_t" "$(printf '%s' "$s" | jq -r 'if (.reason // "") == "" then "" else " (" + .reason + ")" end')"
}

# GC'S LINES (`cel gc doctor-lines`), from the last sweep's state, not a sweep
# of its own - doctor must not take the registry lock to run: a GC that can
# identify nothing, which is invisible otherwise (it prints the same summary
# as one with nothing to do); each Rex reviewer gc keeps as protected, with
# its reason; and per registered repo, wherever its clone lives, its
# worktrees, what the last sweep removed and why it kept the rest. When they
# cannot be had - no runtime built, or one that is not the checkout's - one
# warning says why: the command's first line on stderr.
doctor_gc_lines() { # -> gc's lines, or one warning why there are none
  local err rc=0
  { err="$("$CEL_ROOT/bin/cel" gc doctor-lines 2>&1 >&3 3>&-)" || rc=$?; } 3>&1
  [ "$rc" -ne 0 ] || return 0
  err="${err%%$'\n'*}"
  c_warn "gc: no gc lines - ${err:-the runtime is not built for this checkout}"
}

# WORKTREES WHOSE GIT ENTRY IS LOST (worktree_entries_lost, lib/workspace.sh), in every place cel keeps worktrees:
# each folder named once, with the command that re-attaches it in place. A warning, not a failure: its files are all
# there, and nothing here moves or removes them. Read from the folders now rather than from gc's last sweep: it runs
# no git and takes no lock.
doctor_lost_entry_lines() { # -> a warning per folder whose entry is lost, or one line saying none is
  local d line n=0
  while IFS=$'\t' read -r d line; do
    [ -n "$d" ] || continue
    c_warn "$line"
    n=$((n + 1))
  done < <(worktree_entries_lost)
  [ "$n" -gt 0 ] || c_ok "worktrees: none in the places cel keeps them has lost its git entry"
}

doctor_stale_orchestrator_lines() {
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  local rows name ws pane status since model launch detail cmd role product current=0 all_current=1
  rows="$(run_orchestrator_rows)"
  if [ -z "$rows" ]; then c_warn "no live orchestrator launch evidence is available"; return 0; fi
  while IFS=$'\t' read -r name ws pane status since model launch detail cmd role product; do
    [ -n "$name" ] || continue
    case "$launch" in
      current) current=$((current+1)) ;;
      stale)
        all_current=0
        c_warn "$name ($ws) runs an older launch line ($detail) - $cmd" ;;
      unknown)
        all_current=0
        # b302: a read the launch line needs failed - said as such, with the read; nothing is restarted for it.
        case "$detail" in
          "could not be judged:"*) c_warn "$name ($ws) $detail; nothing is restarted until its launch line can be read" ;;
          *) c_warn "$name ($ws) launch line unknown: $detail; inspect native evidence without restarting on a guess" ;;
        esac ;;
      *)
        all_current=0
        c_warn "$name ($ws) launch evidence $launch: $detail" ;;
    esac
  done <<<"$rows"
  if [ "$all_current" = 1 ] && [ "$current" -gt 0 ]; then
    c_ok "every live orchestrator runs the current launch line"
  fi
  return 0
}

# WHAT CORE LAUNCHES WITH, and from where: agents.yaml `defaults.core`, or
# this box's own `core:` block in the box config over it. An override core
# cannot launch with is a failure - the next `cel agent start core` would refuse.
doctor_core_line() { # -> 1 when core's settings cannot launch
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  local line
  if line="$(run_core_settings_line)"; then c_ok "$line"; else c_err "$line"; return 1; fi
}

# AN ORCHESTRATOR THAT CANNOT HEAR ITS MAIL. A FAILURE, unlike an older
# launch line: a herdr restart can bring orchestrators back without their
# inbox hook, and a session can keep its hook but lose the watcher the hook
# runs (deaf); either way mail then piles up with nothing to wake it.
# AN AGENT IN A SANDBOX has no host hook by design (docs/sandboxes.md "No host
# hooks"): it is judged by its own mail path instead (lib/run.sh
# _run_sandbox_mail) - a relay that does not pass, or an in-sandbox wake that
# is not watching, is a failure; mail it has not read is a warning (a prompt or
# a draft may hold it). Healthy, stopped or just started, it is said so, and
# never offered a restart.
doctor_inbox_hook_lines() { # -> 1 when any live orchestrator or lane is stripped or deaf, or a sandboxed one's mail cannot reach or wake it
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  local name ws p pane status state cmd lane sbx why bad=0
  while IFS=$'\t' read -r name ws p pane status state cmd lane sbx why; do
    case "$state" in
      unknown)
        c_warn "$name ($ws) native inbox evidence is unverified; inspect its exact session and owned watcher. Rewritten argv is not proof of missing hooks; no automatic restart." ;;
      stripped)
        c_err "$name ($ws) is running without its inbox hook - mail will not reach it (probably a herdr restart): $cmd"
        bad=1 ;;
      deaf)
        c_err "$name ($ws) has its inbox hook but no live inbox watcher (no cel inbox watch --parent child) - mail will not wake it: $cmd"
        bad=1 ;;
      sandbox-ok)
        c_ok "$name ($ws) runs in sandbox $sbx, where host inbox hooks never go: its own mail path is healthy - $why" ;;
      sandbox-stopped|sandbox-starting)
        c_ok "$name ($ws) runs in sandbox $sbx: $why" ;;
      sandbox-foreign)
        c_warn "$name ($ws) runs in sandbox $sbx: $why" ;;
      sandbox-relay)
        c_err "$name ($ws) runs in sandbox $sbx and mail does not reach it: $why - the sandbox lifecycle unit carries its mail: systemctl --user status cel-sandbox-lifecycle"
        bad=1 ;;
      sandbox-hooks)
        c_err "$name ($ws) runs in sandbox $sbx and mail does not wake it: $why. To start only its runtime again, in the same sandbox: close its Rex window (that only detaches; the sandbox keeps running with its files), then run: $cmd"
        bad=1 ;;
      sandbox-mail)
        c_warn "$name ($ws) runs in sandbox $sbx and has not read its mail: $why - look at its Rex window: a prompt or a draft in its composer holds the wake" ;;
    esac
  done < <(run_stripped_orchestrators)
  return "$bad"
}

# PI AND OMP ON ONE AGENT ROOT. omp's startup renames pi's session directories
# out from under live pi processes; a failure, read from the same resolvers the
# launchers use (gateway_pi_dir / gateway_omp_dir).
doctor_agent_roots_lines() { # -> 1 when the pi and omp roots overlap
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  if [ -n "${PI_CODING_AGENT_DIR:-}" ] \
     && [ "$(_agent_root_real "$PI_CODING_AGENT_DIR")" != "$(_agent_root_real "$(gateway_pi_dir)")" ]; then
    c_warn "this shell exports PI_CODING_AGENT_DIR=$PI_CODING_AGENT_DIR: launches ignore it and pin pi to $(gateway_pi_dir). For a custom pi-only root set CEL_PI_AGENT_DIR; unset the export so it cannot mislead a manual pi/omp start"
  fi
  agent_roots_check >/dev/null 2>&1 && return 0
  c_err "pi and omp agent roots overlap (pi $(gateway_pi_dir), omp $(gateway_omp_dir)): omp renames pi's session directories when it starts. Unset CEL_PI_AGENT_DIR / CEL_OMP_AGENT_DIR or separate them"
  return 1
}

# A LIVE AGENT WHOSE SHELLS CARRY PI'S ROOT (b229), one launched before cel
# stopped exporting it: omp started from its shell takes that root for its own
# and renames pi's session folders under every live pi agent.
doctor_pi_root_carriers_lines() {
  local root f pid name names=""
  root="$(gateway_pi_dir)"
  while IFS= read -r f; do
    pid="${f#/proc/}"; pid="${pid%%/*}"
    # a process may name neither, or end between the two reads
    name="$(grep -azs -m1 '^CEL_AGENT_NAME=' "$f" | tr -d '\0')" || true
    [ -n "$name" ] || name="$(grep -azs -m1 '^CEL_INBOX_ME=' "$f" | tr -d '\0')" || true
    name="${name#*=}"
    names="$names${name:-pid $pid}"$'\n'
  done < <(grep -lazsxF -- "PI_CODING_AGENT_DIR=$root" /proc/[0-9]*/environ 2>/dev/null)
  [ -n "$names" ] || return 0
  names="$(printf '%s' "$names" | LC_ALL=C sort -u | paste -sd, | sed 's/,/, /g')"
  c_warn "pi's root $root is in the shells of: $names - omp started from one renames pi's session folders under every live pi agent. Restart each; until then run omp there as: env -u PI_CODING_AGENT_DIR omp"
}

# TWO LIVE PROCESSES ON ONE SESSION FILE. Each answers the same
# mail separately and the owner gets contradicting replies. A failure.
doctor_shared_session_lines() { # -> 1 when any session file has two resumers
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  local rows dup bad=0
  rows="$(run_session_resumers)"
  [ -n "$rows" ] || return 0
  while IFS= read -r dup; do
    [ -n "$dup" ] || continue
    c_err "two live processes resume $dup: $(printf '%s\n' "$rows" | awk -F '\t' -v s="$dup" '$1 == s { printf "pane %s (pid %s)  ", $3, $2 }')- close one"
    bad=1
  done < <(printf '%s\n' "$rows" | cut -f1 | sort | uniq -d)
  return "$bad"
}

# AN AGENT THAT RUNS TWICE: a runtime the plane did not start in a managed
# agent's directory beside its registered one (run_lane_duplicates). A failure.
doctor_lane_duplicate_lines() { # -> 1 when any managed agent has a second runtime
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  local rows name cwd reg pid pane argv bad=0
  if ! rows="$(run_lane_duplicates)"; then
    c_warn "a Rex receipt is unreadable - could not check for agents running twice"; return 0
  fi
  while IFS=$'\t' read -r name cwd reg pid pane argv; do
    [ -n "$name" ] || continue
    c_err "$name runs twice: registered pid $reg, and pid $pid ($argv) in ${pane:--}, which Celestial did not start, in $cwd - check it has nothing in flight and close it, never the registered one"
    bad=1
  done <<<"$rows"
  return "$bad"
}

# AN OMP AGENT WHOSE MODEL CALLS FAIL (b223): its models.yml did not load (every
# custom provider is off) or a model call found no API key, per its own log
# (run_omp_failures). One line per agent, with the restart in place on its saved
# session and model. A failure.
doctor_omp_failure_lines() { # -> 1 when any omp agent's model calls fail
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  local name role cause restart bad=0 rows
  if ! rows="$(run_omp_failures)"; then
    c_warn "a Rex receipt is unreadable - could not check omp agents' model calls"; return 0
  fi
  while IFS=$'\t' read -r name role cause restart; do
    [ -n "$name" ] || continue
    c_err "$name ($role) is failing its model calls: $cause - restart it in place on its saved session and model: $restart"
    bad=1
  done <<<"$rows"
  return "$bad"
}

# AN AGENT THE STEWARD COULD NOT BRING BACK after a Rex restart, whose resume
# it still owes and retries (lib/rex.sh rex_resume_owed). A failure.
doctor_rex_owed_lines() { # -> 1 when any resume is owed
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  local name ws since last attempts reason line bad=0
  while IFS=$'\t' read -r name ws since last attempts reason line; do
    [ -n "$name" ] || continue
    c_err "$name is down since a Rex restart ($(date -d "@$since" '+%d %b %H:%M' 2>/dev/null || printf '%s' "$since"), $attempts tries): $reason - the steward keeps retrying; by hand: cel $line; meant to stay down: cel agent owed --drop $name"
    bad=1
  done < <(rex_resume_owed)
  return "$bad"
}

# THE BOX'S EXTRA REX LISTENERS (config.yaml rex.extra_listen), each checked
# against the running server's `listener:` lines. One it lacks is a warning
# naming the restart that applies it; a value cel would refuse to start a
# server with is a failure.
doctor_rex_extra_listen_lines() { # -> 1 when rex.extra_listen refuses every server start
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  local eps status ep line ts=off w restart=""
  if ! eps="$(rex_extra_listen 2>/dev/null)"; then
    c_err "$(rex_extra_listen 2>&1 >/dev/null) - cel starts no Rex server until it is fixed"
    return 1
  fi
  [ -n "$eps" ] || return 0
  if ! status="$(_rex_server_status_text)" || [ -z "$status" ]; then
    c_warn "Rex extra listeners $(paste -sd' ' <<<"$eps") are configured, but no Rex server answers to check them - the next server cel starts listens there"
    return 0
  fi
  ! grep -qE '^tailscale: running( |$)' <<<"$status" || ts=running
  while IFS= read -r ep; do
    line="$(awk -v ep="$ep" '$1 == "listener:" && $2 == ep { sub(/^listener: /, ""); print; exit }' <<<"$status")"
    if [ -n "$line" ]; then
      c_ok "Rex extra listener: $line"
      continue
    fi
    if [ -z "$restart" ]; then
      restart="$(printf '%q' "${CEL_REX_BIN:-rex}") server stop &&"
      while IFS= read -r w; do
        # shellcheck disable=SC2016 # printed for a person to run, expanded there
        case "$w" in cel-rex-server-*) w='cel-rex-server-$(date +%s)' ;; *) w="$(printf '%q' "$w")" ;; esac
        restart+=" $w"
      done < <(_rex_server_start_argv "$ts")
    fi
    c_warn "the Rex server is not listening on $ep (rex.extra_listen) - it listens there from its next restart by cel (a managed Rex upgrade, or none answering); to apply it now, which ends every Rex session: $restart"
  done <<<"$eps"
  return 0
}

# THE RUNNING REX SERVER'S LOG LEVEL (b253). A server whose command line names
# no --log-level warn or error logs every control request at info, into syslog.
# Named as a warning with the state of the unit: Rex reads the level only at its
# next start, which the managed Rex upgrade or core's restart makes, so nothing
# here restarts it. Never fails doctor; a server that does not answer is not
# named.
doctor_rex_log_level_lines() {
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  local s pid cmd level out unit_note
  # Under the suite a real rex is never asked: only a named stand-in is.
  if [ -n "${CEL_TESTING:-}" ] && [ -z "${CEL_REX_BIN:-}" ]; then return 0; fi
  s="$(_rex_server_status)" || return 0
  pid="$(jq -r '.pid // empty' <<<"$s")"
  [ -n "$pid" ] || return 0
  if ! cmd="$(_rex_server_cmdline "$pid")"; then
    c_warn "cannot read the command line of the Rex server (pid $pid), so its log level is unknown"
    return 0
  fi
  level="$(_rex_cmdline_log_level <<<"$cmd")"
  case "$level" in
    warn|error) c_ok "Rex server (pid $pid) logs at $level"; return 0 ;;
  esac
  if [ "$(_rex_log_level_wanted 2>/dev/null)" = keep ]; then
    c_ok "Rex server (pid $pid) keeps the owner's level ($level): rex.log_level is keep, so cel leaves the unit as it is"
    return 0
  fi
  out="$(rex_log_level_units --dry-run 2>&1 || true)"
  local named; named="$(sed -n 's/^would change nothing: the unit already names --log-level //p' <<<"$out")"
  case "$named" in
    warn|error) unit_note="its unit already names --log-level $named, so the next restart applies it" ;;
    ?*) unit_note="its unit names --log-level $named, which cel leaves as it is" ;;
    *) if grep -qE '^would (edit|create|rewrite) ' <<<"$out"; then
         unit_note="cel setup writes --log-level $REX_LOG_LEVEL into its unit, and the next restart applies it"
       else unit_note="cel leaves its unit as it is; cel setup --preview-rex-log says why"; fi ;;
  esac
  c_warn "Rex server (pid $pid) logs at $level, so every control request's INFO line reaches syslog - $unit_note. Rex reads the level only at its next start (the managed Rex upgrade, or core's restart, which ends every Rex session); nothing restarts it for you."
  return 0
}

# AN AGENT ON PATH THAT DOES NOT RUN IS NOT INSTALLED. A dead mise shim - its
# npm package under a node that is no longer active (mise's `lts` alias moved)
# - and a bin whose --version fails are named with the command that fixes
# them, never shown as a version. 1 when the agent does not run.
# Asked in the global mise context (shim_global_dir: $HOME), the node agents
# get unless a workspace's own mise config selects another - so the answer
# is the same whichever directory doctor runs from; cel agent start checks the
# launch's own directory. A check that timed out is a warning, not a verdict.
doctor_agent_bin_line() { # <agent>
  local a="$1" bin out pkg old g sd=0
  bin="$(agent_get "$a" bin)"
  g="$(shim_global_dir)"
  shim_dead "$bin" "$g" || sd=$?
  if [ "$sd" = 2 ]; then
    c_warn "$a: could not tell whether $bin runs ($SHIM_ERR) - not checked further"
    return 0
  fi
  if [ "$sd" = 0 ]; then
    pkg="$(agent_get "$a" npm_package)"
    old=""; [ -z "$pkg" ] || old="$(npm_stranded "$pkg")"
    if [ -n "$old" ]; then
      c_err "$a: $bin is a dead mise shim ($SHIM_ERR, checked in the global mise context from $g) - $pkg ${old%%$'\t'*} is installed under node ${old##*$'\t'} only. Fix: cel setup --agents $a (reinstalls $pkg@$(_install_agent_version "$a") under the active node)"
    else
      c_err "$a: $bin is a dead mise shim ($SHIM_ERR, checked in the global mise context from $g). Fix: cel setup --agents $a"
    fi
    return 1
  fi
  local vcmd; vcmd="$(agent_get "$a" version_cmd)"; [ -n "$vcmd" ] || vcmd="$(printf '%q --version' "$bin")"
  # the same context the shim check used
  if ! out="$(cd "$g" 2>/dev/null; bash -c "$vcmd" 2>&1 </dev/null)"; then
    c_err "$a: $vcmd exits non-zero ($(printf '%s\n' "$out" | head -1 | cut -c1-80)). Fix: cel setup --agents $a"
    return 1
  fi
  # Setup retains working binaries, and `cel update` takes each runtime past its
  # pin on purpose, so only a runtime OLDER than agents.yaml is drift to fix;
  # a newer one is named, with no downgrade offered.
  case "$a" in
    omp|claude|pi)
      local pin installed fix
      pin="$(agent_get "$a" version)"
      if [[ -n "$pin" && "$out" =~ ([0-9]+\.[0-9]+\.[0-9]+(-[[:alnum:].-]+)?) ]]; then
        installed="${BASH_REMATCH[1]}"
        if [ "$installed" != "$pin" ]; then
          if [ "$(printf '%s\n%s\n' "$installed" "$pin" | sort -V | tail -1)" = "$installed" ]; then
            c_ok "$a ($installed): newer than agents.yaml's $pin (cel update went past it; bump the pin to keep them in step)"
            return 0
          fi
          case "$a" in
            pi) printf -v fix '%q install %q' "$CEL_ROOT/tools/pi/install.sh" "$pin" ;;
            claude) printf -v fix 'claude install %q' "$pin" ;;
            omp) printf -v fix "/bin/bash -c '. \"\$1\" && install_pinned_binary agents omp' _ %q" "$CEL_ROOT/lib/install.sh" ;;
          esac
          c_warn "$a ($installed): older than agents.yaml's $pin. Fix: $fix"
          return 0
        fi
      fi ;;
  esac
  c_ok "$a ($(printf '%s\n' "$out" | head -1 | cut -c1-30))"
}

doctor_base_tool_lines() { # -> 1 when one is missing, or not one cel runs on
  local b rc=0
  for b in git jq yq gh node herdr cargo bun lazygit; do
    if ! have "$b"; then c_err "$b MISSING"; rc=1
    elif [ "$b" = jq ] && jq_trouble >/dev/null; then
      c_err "$(jq_trouble). Fix: cel setup (it puts a newer one in /usr/local/bin)"; rc=1
    else c_ok "$b $($b --version 2>/dev/null | head -1 | cut -c1-40)"; fi
  done
  yq_ok || { c_err "yq is the Go build - scripts need the Python one (jq syntax)"; rc=1; }
  return "$rc"
}

# EVERY OTHER DEAD MISE SHIM, by the npm package that put it there: an npm
# tool the plane installs (externals.yaml npm_tools) is a failure fixed by
# `cel setup`; any other (graphite's gt, say) a warning naming the exact
# install that puts it back under the active node. Agent bins are the Agents
# section's. Nothing is installed here.
doctor_shim_lines() { # -> 1 when a plane npm tool's shim is dead
  local dir="${MISE_DATA_DIR:-$HOME/.local/share/mise}/shims" s n plane="" tools="" a fail=0 owner pkg ver node key g sd
  local checked=0 unchecked="" why=""
  [ -d "$dir" ] || return 0
  g="$(shim_global_dir)"
  for a in $(agent_names); do plane="$plane $(agent_get "$a" bin) "; done
  tools=" $(_npm_tools_rows 2>/dev/null | cut -f5 | tr '\n' ' ') "
  local -A bins=() err=() fix=()
  local -a order=()
  for s in "$dir"/*; do
    n="${s##*/}"
    [ -e "$s" ] || [ -L "$s" ] || continue
    case "$plane" in *" $n "*) continue ;; esac
    checked=$((checked + 1))
    # the shim itself, wherever PATH puts it, in the global mise context. A
    # timed-out check is this shim unchecked; once mise itself hung here the
    # rest answer at once (shim_dead), and each is counted.
    sd=0; PATH="$dir:$PATH" shim_dead "$n" "$g" || sd=$?
    if [ "$sd" = 2 ]; then
      unchecked="$unchecked $n"; [ -n "$why" ] || why="$SHIM_ERR"
      continue
    fi
    [ "$sd" = 0 ] || continue
    owner="$(npm_bin_owner "$n")"
    if [ -n "$owner" ]; then
      IFS=$'\t' read -r pkg ver node <<< "$owner"
      key="$pkg"
      fix[$key]="$pkg $ver is installed under node $node only. Fix: npm install -g $pkg@$ver"
    else
      key="$n"
      fix[$key]="no installed node holds it. Fix: reinstall the tool that provides it, or mise reshim to drop the shim"
    fi
    case "$tools" in *" $n "*) key="plane:$key"; fix[$key]="${fix[${key#plane:}]%%Fix:*}Fix: cel setup (installs it under the active node at its verified pin)" ;; esac
    [ -n "${bins[$key]:-}" ] || order+=("$key")
    bins[$key]="${bins[$key]:+${bins[$key]}, }$n"
    [ -n "${err[$key]:-}" ] || err[$key]="$SHIM_ERR"
  done
  for key in ${order[@]+"${order[@]}"}; do
    case "$key" in
      plane:*) c_err "${bins[$key]}: dead mise shim (${err[$key]}) - ${fix[$key]}"; fail=1 ;;
      *) c_warn "${bins[$key]}: dead mise shim (${err[$key]}) - ${fix[$key]}" ;;
    esac
  done
  if [ -n "$unchecked" ]; then
    set -- $unchecked
    c_warn "$# of $checked mise shims not checked ($why):$unchecked"
  fi
  return "$fail"
}

# PI RUNS THROUGH ITS LAUNCHER (tools/pi/install.sh, docs/requirements.md):
# a `pi` found first anywhere else - on this shell's PATH, or on the PATH a
# cel user unit gives what it starts (the steward resumes agents) - is a copy
# an upgrade can replace under the sessions it runs. Warnings, with the fix;
# nothing is changed here.
doctor_pi_launcher_lines() {
  have pi || return 0
  local launcher="$HOME/.local/bin/pi" here lreal f path found
  here="$(command -v pi)"
  if ! grep -qF '# cel pi launcher' "$launcher" 2>/dev/null; then
    c_warn "pi runs from $here, not cel's launcher $launcher: an upgrade there replaces files running sessions still load. Fix: cel setup --agents pi (installs the same version side by side)"
    return 0
  fi
  lreal="$(readlink -f "$launcher")"
  [ "$(readlink -f "$here")" = "$lreal" ] \
    || c_warn "pi on this PATH is $here, not cel's launcher $launcher: launches from here run that copy. Fix: remove $here, or put ${launcher%/*} ahead of ${here%/*}"
  for f in "${CEL_SYSTEMD_DIR:-$HOME/.config/systemd/user}"/cel*.service; do
    [ -f "$f" ] || continue
    path="$(_doctor_unit_path "$f")" || continue
    found="$(_doctor_path_lookup pi "$path")" || continue
    [ "$(readlink -f "$found")" = "$lreal" ] \
      || c_warn "${f##*/}: pi on its PATH is $found, not cel's launcher $launcher: what the unit starts runs that copy. Fix: remove $found, or put ${launcher%/*} ahead of ${found%/*} in the unit"
  done
  return 0
}

# A BOX UNIT RUNS THE INSTALLED CEL. A cel-* user unit - its drop-ins included
# - that runs any other cel, or runs under another checkout's CEL_ROOT or bin
# directory on its PATH (a worktree's, written from there), keeps running that
# checkout's code through every update. A warning per unit and path, with
# what rewrites it; nothing is changed here. Silent when the installed plane
# cannot be told, and under the suite unless a fixture unit directory is set.
doctor_unit_roots_lines() {
  local d f u kind p inst fix what
  local -A seen=()
  if [ -z "${CEL_SYSTEMD_DIR:-}" ] && cel_under_suite; then return 0; fi
  inst="$(cel_installed_root)" || return 0
  d="${CEL_SYSTEMD_DIR:-$HOME/.config/systemd/user}"
  for f in "$d"/cel-*.service "$d"/cel-*.service.d; do
    f="${f%.d}"; u="${f##*/}"
    [ -e "$f" ] || [ -d "$f.d" ] || continue
    [ -z "${seen[$u]:-}" ] || continue
    seen[$u]=1
    case "$u" in
      cel-steward*) fix="the installed cel rewrites it: cel doctor" ;;
      cel-dash.service) fix="the installed cel rewrites it: cel dash --ensure" ;;
      cel-pages-public.service) fix="the installed cel rewrites it: cel pages --public --restart" ;;
      cel-pages.service) fix="the installed cel rewrites it: cel pages --restart" ;;
      cel-decide-bridge.service|cel-disk-*) fix="the installed cel rewrites it: cel update" ;;
      *) fix="point it at $inst/bin/cel" ;;
    esac
    while IFS=$'\t' read -r kind p; do
      case "$kind" in
        exec) what="runs $p" ;;
        root) what="sets CEL_ROOT=$p" ;;
        *) what="puts $p on its PATH" ;;
      esac
      c_warn "$u $what, outside the installed cel ($inst/bin/cel) - $fix"
    done < <(cel_unit_foreign_refs "$f" | sort -u)
  done
  return 0
}

# The PATH a unit sets: its last `Environment=PATH=` or `export PATH="..."` in
# ExecStart, drop-ins after the unit; $HOME expanded and the inherited $PATH
# left out (the user manager's own, without cel's directories).
_doctor_unit_path() { # <unit file>
  local x line v=""
  for x in "$1" "$1.d"/*.conf; do
    [ -f "$x" ] || continue
    while IFS= read -r line; do
      case "$line" in
        'Environment="PATH='*) v="${line#Environment=\"PATH=}"; v="${v%%\"*}" ;;
        'Environment=PATH='*) v="${line#Environment=PATH=}"; v="${v%% *}" ;;
        ExecStart=*'export PATH="'*) v="${line#*export PATH=\"}"; v="${v%%\"*}" ;;
      esac
    done < "$x"
  done
  [ -n "$v" ] || return 1
  v="${v//\$HOME/$HOME}"; v="${v//:\$PATH/}"; v="${v//\$PATH:/}"
  printf '%s' "$v"
}

_doctor_path_lookup() { # <bin> <PATH> -> the first executable of that name
  local d IFS=:
  for d in $2; do
    [ -n "$d" ] && [ -f "$d/$1" ] && [ -x "$d/$1" ] && { printf '%s/%s' "$d" "$1"; return 0; }
  done
  return 1
}

# DAYTONA'S TWO APIS (docs/sandboxes.md "Daytona"): which API each key in the
# lifecycle unit's key file (or this shell's environment, which the runtime
# reads first) reaches, where a new sandbox is made, and the live sandboxes
# each API still holds - a v0 one stays on v0 until it ends, so its key is
# needed until then. The owner's DAYTONA_API_KEY alone reaches v2 too, and
# CEL_SANDBOX_DAYTONA_API=v0 pins new sandboxes to v0 (daytona.rs new_api).
# Read from the files alone: no call to Daytona, and never a key's value.
_doctor_daytona_keys() { # <sandbox dir>
  local d="$1" kf="$1/keys/lifecycle.env" v0=0 v2=0 own2=0 live0=0 live2=0 f src0 src2 url0 url2 new pin
  if [ -e "$kf" ] && [ ! -r "$kf" ]; then
    c_warn "daytona: $kf cannot be read - the daytona provider refuses until it can (no key is assumed)"
    return 0
  fi
  # As systemd reads the unit's EnvironmentFile, and the runtime with it
  # (daytona.rs key_in): lib/daytona-keys.sh, the one check the Settings screen shares.
  _dk_src() { daytona_key_source "$1" "$kf"; } # <var> -> where its key is, or nothing
  src0="$(_dk_src DAYTONA_API_KEY)"; src2="$(_dk_src DAYTONA_V2_API_KEY)"
  [ -z "$src0" ] || v0=1
  [ -z "$src2" ] || own2=1
  # v2's key is its own, else the v0 key (daytona.rs key_of).
  if [ "$own2" = 1 ] || [ "$v0" = 1 ]; then v2=1; fi
  for f in "$d"/receipts/*.json; do
    [ -f "$f" ] || continue
    grep -q '"provider":"daytona"' "$f" || continue
    ! grep -qE '"state":"(destroyed|failed)"' "$f" || continue
    if grep -q '"api":"v2"' "$f"; then live2=$((live2 + 1)); else live0=$((live0 + 1)); fi
  done
  url0="${DAYTONA_API_URL:-https://app.daytona.io/api}"; url2="${DAYTONA_V2_API_URL:-https://api.daytona.com}"
  pin="${CEL_SANDBOX_DAYTONA_API:-}"
  # Where a new sandbox is made (daytona.rs new_api): v0 when pinned, else v2 once a key is there.
  new=v0
  if [ "$v2" = 1 ]; then new=v2; fi
  if [ "$pin" = v0 ]; then new=v0; fi
  if [ "$v0$v2" = 00 ]; then
    c_ok "daytona: no key (DAYTONA_V2_API_KEY or DAYTONA_API_KEY in $kf) - the daytona provider is off"
  fi
  if [ "$v0" = 1 ] && [ "$own2" = 0 ] && [ "$new" = v2 ]; then
    c_ok "daytona key DAYTONA_API_KEY ($src0) is used for Daytona v2 at $url2: new sandboxes are made there ($live2 live); it also reaches v0 at $url0 for the $live0 v0 sandboxes still live"
  elif [ "$v0" = 1 ] && [ "$own2" = 0 ]; then
    c_ok "daytona key DAYTONA_API_KEY ($src0) reaches Daytona v0 at $url0: new sandboxes are made there ($live0 live), pinned there by CEL_SANDBOX_DAYTONA_API=v0; it also reaches v2 at $url2 for the $live2 v2 sandboxes still live"
  elif [ "$v0" = 1 ] && [ "$new" = v2 ]; then
    c_ok "daytona key DAYTONA_API_KEY ($src0) reaches Daytona v0 at $url0: only the $live0 v0 sandboxes still live - keep it until they end"
  elif [ "$v0" = 1 ]; then
    c_ok "daytona key DAYTONA_API_KEY ($src0) reaches Daytona v0 at $url0: new sandboxes are made there ($live0 live), pinned there by CEL_SANDBOX_DAYTONA_API=v0"
  fi
  if [ "$own2" = 1 ] && [ "$new" = v2 ]; then
    c_ok "daytona key DAYTONA_V2_API_KEY ($src2) reaches Daytona v2 at $url2: new sandboxes are made there ($live2 live)"
  elif [ "$own2" = 1 ]; then
    c_ok "daytona key DAYTONA_V2_API_KEY ($src2) reaches Daytona v2 at $url2: only the $live2 v2 sandboxes still live - keep it until they end"
  fi
  if [ "$v0" = 0 ] && [ "$live0" -gt 0 ]; then
    c_warn "daytona: $live0 sandboxes live on Daytona v0 and no DAYTONA_API_KEY - they cannot be reached or reaped until it is back in $kf"
  fi
  if [ "$v2" = 0 ] && [ "$live2" -gt 0 ]; then
    c_warn "daytona: $live2 sandboxes live on Daytona v2 and no key for it (DAYTONA_V2_API_KEY or DAYTONA_API_KEY) - they cannot be reached or reaped until it is back in $kf"
  fi
  if [ "$pin" = v0 ] && [ "$v0" = 0 ]; then
    c_warn "daytona: CEL_SANDBOX_DAYTONA_API=v0 pins new sandboxes to v0, which has no DAYTONA_API_KEY - new sandboxes are refused until it is in $kf"
  fi
  case "$pin" in
    ""|v0|v2) ;;
    *) c_warn "daytona: CEL_SANDBOX_DAYTONA_API=$pin is not v0 or v2 - new sandboxes are refused until it is corrected" ;;
  esac
  return 0
}

# SANDBOXES (docs/sandboxes.md): both units (active, heartbeat age), live
# sandboxes, month-to-date spend and keep-and-alert records. Read straight
# from the files, so it works whether or not the runtime is built.
_doctor_sandbox_lines() {
  local d u st hb age live=0 f usd alerts month now
  d="${XDG_DATA_HOME:-$HOME/.local/share}/cel/sandbox"
  [ -f "$CEL_ROOT/systemd/cel-sandbox-proxy.service" ] || return 0
  c_hd "Sandboxes"
  now="$(date +%s)"
  for u in cel-sandbox-proxy cel-sandbox-lifecycle; do
    st="$(systemctl --user is-active "$u.service" 2>/dev/null || true)"
    hb="$(cat "$d/$u.heartbeat" 2>/dev/null || true)"
    if [[ "$hb" =~ ^[0-9]+$ ]]; then age="$((now - hb))s ago"; else age="never"; fi
    if [ "$st" = active ] && [[ "$hb" =~ ^[0-9]+$ ]] && [ $((now - hb)) -le 120 ]; then
      c_ok "$u: active, heartbeat $age"
    else
      c_warn "$u: ${st:-unknown}, heartbeat $age - run: cel update (installs and starts it)"
    fi
  done
  # Where the proxy forwards: its environment file, else an Environment= of
  # the unit's (a drop-in), else its built-in default. It must be the
  # gateway gateway.port names.
  local fwd gw
  fwd="$(sed -n 's/^CEL_SANDBOX_GATEWAY=//p' "$(_sandbox_proxy_gateway_env)" 2>/dev/null | tail -1 || true)"
  [ -n "$fwd" ] || fwd="$(systemctl --user show -p Environment cel-sandbox-proxy.service 2>/dev/null \
    | tr ' ' '\n' | sed -n 's/^\(Environment=\)\{0,1\}CEL_SANDBOX_GATEWAY=//p' | tail -1 || true)"
  fwd="${fwd:-http://127.0.0.1:8317}"
  gw="$(gateway_url)"
  if [ "$fwd" = "$gw" ]; then
    c_ok "cel-sandbox-proxy: forwards to the gateway at $gw"
  else
    c_warn "cel-sandbox-proxy: forwards to $fwd, not the gateway at $gw - run: cel update"
  fi
  for f in "$d"/receipts/*.json; do
    [ -f "$f" ] || continue
    grep -qE '"state":"(destroyed|failed)"' "$f" || live=$((live + 1))
  done
  month="$(date -u +%Y-%m)"
  # No spend.jsonl yet (or no row this month) makes grep fail; under pipefail
  # that would fail the assignment and set -e would end doctor here.
  usd="$({ grep -F "\"month\":\"$month\"" "$d/spend.jsonl" 2>/dev/null || true; } \
    | sed -n 's/.*"usd":\([0-9.eE+-]*\).*/\1/p' | awk '{s+=$1} END {printf "%.2f", s+0}')"
  c_ok "sandboxes: $live live, USD ${usd:-0.00} spent in $month"
  alerts="$(grep -c . "$d/alerts.jsonl" 2>/dev/null || true)"
  [ "${alerts:-0}" -eq 0 ] || c_warn "sandbox alerts: ${alerts} kept-and-alerted records in $d/alerts.jsonl - inspect them"
  _doctor_daytona_keys "$d"
  local room
  room="$(sandbox_image_room)" || true
  case "$(sandbox_image_state)" in
    current) c_ok "sandbox image: $SANDBOX_BASE_IMAGE present and current" ;;
    stale) c_warn "sandbox image: $SANDBOX_BASE_IMAGE built from an older Dockerfile - $([ -n "$room" ] && printf 'not rebuilt: %s; free space, then ' "$room")run: cel update (builds $SANDBOX_BASE_IMAGE)" ;;
    missing) c_warn "sandbox image: $SANDBOX_BASE_IMAGE missing - $([ -n "$room" ] && printf 'not built: %s; free space, then ' "$room")run: cel update (builds $SANDBOX_BASE_IMAGE)" ;;
    no-docker) c_ok "sandbox image: no usable Docker here (only the local-docker provider needs it)" ;;
  esac
  return 0
}

# THE DECIDE BRIDGE (lib/decide_bridge.sh): configured or not, its last pass
# and its last error, a warning at worst - the decisions are all still in cel
# decide list and on the dashboard. A question or a to-do that Focus Flow
# refuses is a failure (1): the owner never sees it on his phone.
doctor_decide_bridge_lines() {
  # shellcheck source=lib/decide_bridge.sh
  . "${BASH_SOURCE[0]%/*}/decide_bridge.sh"
  local line rc=0
  if line="$(decide_bridge_doctor_line)"; then c_ok "$line"; else c_warn "$line"; fi
  while IFS= read -r line; do
    [ -z "$line" ] || { c_err "$line"; rc=1; }
  done < <(decide_bridge_refused_lines)
  return "$rc"
}

# THE MAILBOXES NO WORKSPACE HOLDS, WITH UNREAD MAIL (cel inbox strays): one warning per mailbox - its count, when its
# earliest unread mail was filed, the main recipients, and the command that reads it. The warning goes once that mail
# is read. One process answers for every mailbox. A warning only: the exit status does not change for it. A mailbox
# that cannot be read is named as one too.
doctor_strays_lines() { # -> warning lines, or nothing
  local json
  json="$(cmd_inbox strays --json 2>/dev/null || true)"
  [ -n "$json" ] || return 0
  jq -r '.strays[]? | "\(.workspace)\t\(.unread)\t\(.since // "an unknown time")\t\([.recipients[:3][] | "\(.recipient) (\(.unread))"] | join(", "))\t\(.recipients[0].recipient)"' <<<"$json" 2>/dev/null \
    | while IFS=$'\t' read -r ws n since who reader; do
        c_warn "$ws: $n unread since $since, for $who - no workspace is registered under $ws, so no reader lists it; cel inbox read --for $reader --workspace $ws reads it, and this warning goes once it is read"
      done
  jq -r '.unreadable[]? | "\(.workspace)\t\(.reason)"' <<<"$json" 2>/dev/null \
    | while IFS=$'\t' read -r ws why; do
        c_warn "$ws: its mail cannot be read ($why) - cel inbox strays names it"
      done
  return 0
}

cmd_doctor() {
  local fail=0
  # one private shim-check record for the whole run (lib/common.sh)
  shim_record_open || true
  c_hd "celestial"
  # shellcheck source=lib/version.sh
  . "$CEL_ROOT/lib/version.sh"
  # shellcheck source=lib/config.sh
  . "$CEL_ROOT/lib/config.sh"
  local _v _latest _chan _n
  _v="$(cel_version)"; _latest="$(cel_latest_remote_version)"
  if [ -n "$_latest" ] && cel_version_lt "$_v" "$_latest"; then
    c_warn "v$_v installed, v$_latest available - run: cel update"
  else
    c_ok "v$_v$([ -z "$_latest" ] && printf ' (offline - update check skipped)')"
  fi
  # The version alone hides the distance: a box on the main channel can be
  # many merges past its tag, so it is told how far behind origin/main it is.
  _chan="$(cel_config_get update channel)"
  case "$_chan" in main) ;; *) _chan=release ;; esac
  if [ "$_chan" = main ]; then
    _n="$(cel_commits_behind_main)"
    if [ "$_n" -gt 0 ] 2>/dev/null; then
      c_warn "build v$(cel_build_version) ($(cel_build_sha)) · channel main · $_n commits behind origin/main"
    else
      c_ok "build v$(cel_build_version) ($(cel_build_sha)) · channel main · up to date"
    fi
  else
    c_ok "build v$(cel_build_version) ($(cel_build_sha)) · release channel: newest tag v${_latest:-unknown}"
  fi
  # THE UPDATE HOLD (lib/update-hold.sh): a warning while one stands, or while its file cannot be read.
  . "$CEL_ROOT/lib/update-hold.sh"; _uh_doctor_line
  # shellcheck source=lib/rt.sh
  . "$CEL_ROOT/lib/rt.sh"
  rt_doctor_lines
  _doctor_sandbox_lines

  c_hd "Base tools"
  doctor_base_tool_lines || fail=1

  c_hd "Agents"
  for a in $(agent_names); do
    local bin; bin="$(agent_get "$a" bin)"
    if have "$bin"; then doctor_agent_bin_line "$a" || fail=1
    elif [ "$(agent_get "$a" required)" = "true" ]; then c_err "$a MISSING (required)"; fail=1
    else c_warn "$a not installed (optional)"; fi
    # Declared but unloaded extensions are a silent capability gap - pi
    # without its auth extension cannot reach a Claude subscription, and looks
    # identical to pi that can until a worker fails to start.
    local missing; missing="$(extensions_missing "$a" 2>/dev/null || true)"
    if [ -n "$missing" ]; then
      c_warn "$a extensions not loaded: $(printf '%s' "$missing" | tr '\n' ' ')- run: cel setup --agents $a"
    fi
  done
  doctor_shim_lines || fail=1
  doctor_pi_launcher_lines

  c_hd "Authentication"
  if have gh; then
    gh auth status >/dev/null 2>&1 && c_ok "gh authenticated" || { c_err "gh NOT authenticated - run: gh auth login"; fail=1; }
  fi
  if have claude; then
    if claude auth status 2>/dev/null | grep -q '"loggedIn": *true'; then c_ok "claude authenticated"
    else c_err "claude NOT logged in - run: claude setup-token"; fail=1; fi
  fi

  c_hd "Login-shell PATH"
  # Tools that resolve in the current shell but not in a fresh login shell,
  # because a dotfile replaces PATH instead of appending.
  local sh_missing=""
  for b in $(for a in $(agent_names); do agent_get "$a" bin; done) herdr node; do
    have "$b" || continue
    "$SHELL" -l -c "command -v $b" >/dev/null 2>&1 || sh_missing="$sh_missing $b"
  done
  if [ -n "$sh_missing" ]; then
    c_err "present now but NOT in a login shell:$sh_missing"
    echo "      a dotfile is replacing PATH rather than appending. Add: eval \"\$(cel shellenv)\""
    fail=1
  else c_ok "all tools resolve in a login shell"; fi

  c_hd "herdr"
  if have herdr; then
    local cv sv
    # `|| true`: herdr status exits non-zero while the server reloads plugins,
    # and under set -e a failing substitution would kill doctor with no message.
    cv="$(herdr status 2>/dev/null | awk '/^client:/{f=1} f&&/version:/{print $2; exit}' || true)"
    sv="$(herdr status 2>/dev/null | awk '/^server:/{f=1} f&&/version:/{print $2; exit}' || true)"
    if [ -n "$sv" ] && [ "$cv" != "$sv" ]; then
      c_err "herdr client $cv != server $sv - a --remote attach can downgrade one side"; fail=1
    else c_ok "herdr $cv"; fi
  fi

  c_hd "Registry"
  if [ -f "$CEL_ROOT/registry.yaml" ] && [ -f "$CEL_REGISTRY" ] && [ "$CEL_REGISTRY" != "$CEL_ROOT/registry.yaml" ]; then
    # migration deliberately refuses to overwrite an existing new-location file
    c_err "two registries: $CEL_ROOT/registry.yaml is IGNORED - merge it into $CEL_REGISTRY and delete it"
    fail=1
  elif [ -f "$CEL_REGISTRY" ]; then
    c_ok "registry: $CEL_REGISTRY"
  else
    c_warn "no registry yet ($CEL_REGISTRY) - created on first cel ws new/add"
  fi
  doctor_strays_lines
  # A stale launch line is a warning: the orchestrator works, it is just
  # missing what the last update added. A stripped inbox hook, a shared
  # session file, an agent running twice, an agent the steward could not
  # bring back or overlapping agent roots are failures.
  c_hd "Orchestrators"
  doctor_core_line || fail=1
  doctor_stale_orchestrator_lines
  doctor_inbox_hook_lines || fail=1
  doctor_shared_session_lines || fail=1
  doctor_lane_duplicate_lines || fail=1
  doctor_omp_failure_lines || fail=1
  doctor_rex_owed_lines || fail=1
  doctor_rex_extra_listen_lines || fail=1
  doctor_rex_log_level_lines || fail=1
  doctor_agent_roots_lines || fail=1
  doctor_pi_root_carriers_lines
  # One line, never a failure: most boxes have no gateway, and a red doctor
  # for an optional door teaches people to ignore a red doctor.
  c_hd "Gateway"
  gateway_doctor_line
  doctor_box_services_line
  doctor_serve_line
  dash_doctor_line
  check_roles_and_runtimes || fail=1
  check_workspaces || fail=1
  check_externals || fail=1

  # THE STEWARD IS WHAT RUNS GC - its tick, or gc's own timer beside it. A
  # timer can lose its next trigger after a user-manager restart, leaving the
  # box without a tick while every other line here stays green. An old unit
  # is rewritten in place, and gc's own units written beside an installed
  # tick (this is also how `cel update` repairs them, since it ends in
  # doctor); a stale tick or gc run is a failure carrying the repair command.
  # Only the installed plane rewrites them: a doctor run from any other
  # checkout says so (2), a warning.
  local stline strc stwhich
  strc=0; stline="$(steward_timer_upgrade)" || strc=$?
  case "$strc" in
    0) [ -z "$stline" ] || c_ok "$stline" ;;
    2) c_warn "$stline" ;;
    *) c_err "$stline"; fail=1 ;;
  esac
  # the bots' own timer, beside an installed tick (lib/steward_timer.sh): written the same way
  strc=0; stline="$(steward_bots_timer_upgrade)" || strc=$?
  case "$strc" in
    0) [ -z "$stline" ] || c_ok "$stline" ;;
    2) c_warn "$stline" ;;
    *) c_err "$stline"; fail=1 ;;
  esac
  doctor_unit_roots_lines
  # unknown (systemd answered nothing about the timer) is a warning
  for stwhich in tick gc labels; do
    strc=0; stline="$(steward_timer_health "${stwhich#tick}")" || strc=$?
    case "$strc" in
      0) [ -z "$stline" ] || c_ok "$stline" ;;
      2) c_warn "$stline" ;;
      *) c_err "$stline"; fail=1 ;;
    esac
  done

  doctor_decide_bridge_lines || fail=1

  doctor_gc_lines
  doctor_lost_entry_lines

  # Exec load is always one line, a failure over its bound. The suite lock is
  # one line only when the box-wide lock is held by something that is not
  # running tests - which blocks every gate on the box until it dies.
  local execline
  if execline="$(doctor_exec_load_line)"; then c_ok "${execline%%$'\n'*}"; else c_err "${execline%%$'\n'*}"; fail=1; fi
  c_ok "${execline#*$'\n'}"
  if execline="$(doctor_started_line)"; then c_ok "$execline"; else c_err "$execline"; fail=1; fi
  local wfl line
  if ! wfl="$(doctor_watch_follow_lines)"; then
    while IFS= read -r line; do c_err "$line"; done <<<"$wfl"
    fail=1
  fi
  local lockline; lockline="$(doctor_suite_lock_line)"
  [ -z "$lockline" ] || c_warn "$lockline"

  # And the processes with no owner at all. A warning, never a failure: they
  # cost memory, not correctness, and the cure is one command - which is why
  # the line names it rather than describing the problem.
  local orphline; orphline="$(orphans_doctor_line)"
  [ -z "$orphline" ] || c_warn "$orphline"

  # Who is deciding right now. An operator who thinks they are driving must not
  # be surprised by an agent acting, and one returning must not have to ask.
  local afkline; afkline="$(doctor_afk_line)"
  if [ -n "$afkline" ]; then
    case "$afkline" in *expired*) c_warn "$afkline" ;; *) c_ok "$afkline" ;; esac
  fi

  # AND THE FLOOR SPACE. Unmeasured, a full disk first shows up as a failing
  # build. A warning rather than a failure, and it names the largest
  # reclaimable class and the command that clears it.
  local boxline; boxline="$(box_doctor_line)"
  [ -z "$boxline" ] || c_warn "$boxline"
  local boxcfg
  while IFS= read -r boxcfg; do
    [ -z "$boxcfg" ] || c_warn "$boxcfg"
  done < <(doctor_box_config_lines)

  # MEMORY AND WHO HOLDS IT, and whether anything will restart the
  # user manager if the OOM-killer takes it. Warnings: neither is a defect.
  local memline top="" mb dir
  memline="$(boxguard_doctor_line)"
  while IFS=$'\t' read -r mb dir; do
    [ -n "$dir" ] && top="$top${top:+, }${dir##*/} ${mb}M"
  done < <(boxguard_top_trees 3 2>/dev/null || true)
  memline="$memline${top:+ - top: $top}"
  if boxguard_pressure; then c_warn "$memline"; else c_ok "$memline"; fi
  # root's watchdog: its commit and whether it is the binary this checkout
  # builds (lib/boxguard.sh, boxguard_wd_doctor_line)
  local wdline
  if wdline="$(boxguard_wd_doctor_line "$(rt_bin_dir)/cel-watchdog" "$(rt_checkout_commit 2>/dev/null || true)")"; then
    c_ok "$wdline"
  else
    c_warn "$wdline"
  fi

  # A LIVE AGENT WITH NO HERDR NAME. Not a failure - the agent is working -
  # but it is invisible to everything that resolves an orchestrator by its
  # alias, so `cel fleet` reads its product as dead and the next act is a
  # second orchestrator on top of it. One line, and the cure is in it.
  local wsline
  while IFS= read -r wsline; do
    [ -z "$wsline" ] || c_warn "$wsline"
  done < <(wslife_doctor_lines 2>/dev/null || true)

  echo
  [ "$fail" = 0 ] && printf '\033[32mdoctor: OK\033[0m\n' || printf '\033[31mdoctor: problems found\033[0m\n'
  return "$fail"
}
