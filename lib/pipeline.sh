# shellcheck shell=bash
# THE RUN ENGINE'S HANDS (docs/pipelines.md "Running steps";
# rust/crates/cel-pipeline/src/hands.rs calls these): what running a step
# does outside its run's record, each through cel's own commands - no
# launcher, mailer or sandbox of its own.
#
#   pipeline_launch <ws> <product> <lane> <profile|""> <provider|""> [--sandbox-image <digest>] [--sandbox-size <size>] [--repo <name>] [--base-ref <branch>] [--sandbox-branch <branch>] [--restart --fresh]
#       a one-time step's agent: a lane of the product's agent, `cel agent
#       start solo --lane`, on this host or in a sandbox (--sandbox, whose
#       capped model token may use the profile's model), made from the
#       product's image when the step starts from one (--sandbox-image),
#       at the size its runs_on names (--sandbox-size, where the provider
#       sets one at create);
#       its checkout is the repo the step names (--repo) at the base its run
#       names (--base-ref), as cel agent start --sandbox takes them;
#       with --restart --fresh, a recurring job's agent in a fresh session
#   pipeline_review_launch <ws> <product> <job> <repo> <pr> <profile|"">
#       the repo reviewer's fresh session for one PR's review (`cel agent
#       start reviewer --job`)
#   pipeline_image <product> <variant>
#       the product's current image of that variant, the one a one-time
#       step in host Docker starts from: nothing when it has none
#   pipeline_daytona_image
#       the agent snapshot a one-time step on Daytona starts from: nothing
#       when none is registered
#   pipeline_detach <unit> <dir> <cwd> exact <cmd> [K=V...]
#   pipeline_detach <unit> <dir> <cwd> cel <cmd>
#   pipeline_detach <unit> <dir> <cwd> dispatch <provider> <product> <max-usd> <ref|""> <timeout-secs> <cmd> [K=V...]
#       a step's command, detached from the steward's tick
#   pipeline_detach <unit> <dir> <cwd> launch <secs> <product> <lane> <profile|""> <provider|""> [pipeline_launch's options]
#   pipeline_detach <unit> <dir> <cwd> review <secs> <product> <job> <repo> <pr> <profile|"">
#   pipeline_detach <unit> <dir> <cwd> end <secs> <product> <lane>
#       an agent started (pipeline_launch, pipeline_review_launch), or a
#       one-time step's agent shut down (pipeline_end_agent), detached the
#       same way and stopped after <secs>
#   pipeline_stop <unit> <dir>   a step's command stopped: its timeout passed
#   pipeline_agent_gone <ws> <product> <lane> <provider|"">
#       why a one-time step's agent is gone, or nothing while it is not
#   pipeline_end_agent <ws> <product> <lane> [--keep-sandbox]
#       a one-time step's agent shut down: its session closed, its sandbox
#       destroyed once its work is saved, its folder and worktrees removed,
#       and no record of it kept for a launch to come back into
#   pipeline_bring_out <ws> <product> <agent> <repo|""> <branch> <base|""> <title> <body-file> <allow>...
#       a sandboxed step's run branch, bundled in its sandbox and brought out: pushed, its PR opened or updated
#   pipeline_key_dir <ws>   where this workspace's step keys are kept
#   pipeline_give_key <ws> <agent> <key-file> <name>
#       a step key into its agent's sandbox, when it has one running
#   pipeline_touches <ws> <repo>#<n> <glob>...   the first glob a PR touches
#   pipeline_spent owner <agent> | id <sandbox-id>   USD its sandboxes spent
#   pipeline_adopt_products <ws>             every product, with its repos
#   pipeline_adopt_open <ws> <repo>          the repo's open PRs, every one
#   pipeline_adopt_pr <ws> <repo> <n>        one PR
#   pipeline_adopt_review <ws> <repo> <n> <head>
#       the verdict recorded for the PR, and its forge's review decision
#   pipeline_adopt_checks <ws> <repo> <n>    the PR's checks
#       what `cel pipeline adopt` reads (adopt.rs calls these): reads only
#   pipeline_job_heads <ws> <product>        its open PRs ready for review, with their heads, bases and titles
#   pipeline_job_issues <ws> <product>       its open issues
#   pipeline_job_agent <ws> <product> <lane> <provider|""> <pid|""> <pid-start|"">
#       how a recurring job's agent is now: running (idle, working), never
#       started, died, or stopped by the owner
#   pipeline_job_runtime <ws> <product> <lane>   its running runtime: pid, start, mailbox, session
#   pipeline_job_reviewed <ws> <repo> <n> <head> <base> <since>
#       what a repo reviewer's review left: the PR's verdict recorded since,
#       and the lines of its diff, which its memory file may not copy
#       what a recurring job reads (recurring.rs calls these): reads only
[ -n "${_CEL_PIPELINE:-}" ] && return 0
_CEL_PIPELINE=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/profiles.sh
. "${BASH_SOURCE[0]%/*}/profiles.sh"
# shellcheck source=lib/review-policy.sh
. "${BASH_SOURCE[0]%/*}/review-policy.sh"   # forge_pr_files, review_extra_match
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/rex.sh
. "${BASH_SOURCE[0]%/*}/rex.sh"
# shellcheck source=lib/rt.sh
. "${BASH_SOURCE[0]%/*}/rt.sh"   # cmd_inbox: where the mailbox is

# A ONE-TIME STEP'S AGENT is a lane of the product's own agent: started by
# the launcher every lane is started by, with its mailbox and session -
# always a Rex session (--session-backend rex), whatever the workspace's
# session backend, as that is the session its shutdown can prove its own and
# close (pipeline_end_agent). In a sandbox the launcher keeps every host key
# out (the sandbox
# gets its own capped model token, and reaches models through its model
# link); that token may use the step's profile's model - the step's
# profile, else the one the product's agent starts on - named as the
# sandbox's proxy serves it. A STEP STARTED FROM ITS PRODUCT'S IMAGE
# (docs/agent-images.md "Steps start from it") passes --sandbox-image with
# that image's digest: its sandbox is made from it, and refused when its
# provider says it runs another. A RECURRING JOB'S AGENT is started the
# same way, with --restart --fresh (src/recurring.rs): a fresh session each
# job.
pipeline_launch() { # <ws> <product> <lane> <profile|""> <provider|""> [--sandbox-image <digest>] [--sandbox-size <size>] [--repo <name>] [--base-ref <branch>] [--restart --fresh]
  local ws="$1" product="$2" lane="$3" profile="$4" provider="$5" p m sm rt via
  local -a args=(agent start solo --product "$product" --lane "$lane" --session-backend rex "${@:6}")
  [ -z "$profile" ] || args+=(--profile "$profile")
  if [ -n "$provider" ]; then
    p="${profile:-$(role_profile_for "$ws" orchestrator "$product")}"
    [ -n "$p" ] || { echo "a step in a sandbox needs a profile whose model its capped model token may use: give the step a profile, or the product's agent one (role_profiles.orchestrator)"; return 1; }
    profile_exists "$ws" "$p" || { echo "there is no profile '$p' in workspace.yaml"; return 1; }
    m="$(profile_get "$ws" "$p" model)"
    [ -n "$m" ] || { echo "profile '$p' names no model, so the sandbox's capped model token could use none"; return 1; }
    # once gateway pools are applied the gateway serves a Claude id only as
    # <pool>/<id> (the profile's pool:, else the box default). A claude profile takes its pool only through via: gateway, and its launch
    # refuses the other (lib/run.sh _run_box_login_refuse). A PI profile takes it whatever its via: says, when its model reaches the
    # gateway from a sandbox as a Claude id (gateway_sandbox_claude_p): the launch puts the same pool on it (lib/run.sh). Any other
    # provider's model keeps the launch it has. NEVER a --model here: the lane remembers one, so it would outlive an undo.
    sm="${m##*/}"
    rt="$(profile_get "$ws" "$p" runtime)"; [ -n "$rt" ] || rt="$(ws_runtime "$ws" orchestrator)"
    via="$(profile_get "$ws" "$p" via)"
    if gateway_pools_applied && [[ "$sm" == claude-* ]] && { [ "$via" = gateway ] || { [ "$rt" = pi ] && gateway_sandbox_claude_p "$m"; }; }; then
      gateway_pool_for "$(ws_name "$ws")" "$m" "$(profile_get "$ws" "$p" pool)" "$(profile_get "$ws" "$p" overflow)" "profile $p pool:" \
        || { echo "profile '$p': $GATEWAY_POOL_VETO"; return 1; }
      sm="$GATEWAY_POOL/$sm"
    fi
    args+=(--sandbox "$provider" --sandbox-models "$sm")
  fi
  ( cd "$ws" && "$CEL_ROOT/bin/cel" "${args[@]}" ) </dev/null 2>&1
}

# A REFUSAL'S KEPT SANDBOX (pipeline_bring_out): the sandbox its branch is in is
# kept with its work, and nothing but the owner destroys it. Every refusal says
# which sandbox that is, and the owner's two ways out: bring it out by hand with
# cel sandbox collect, or throw its work away with cel sandbox destroy --discard.
_pipeline_bo_kept() { # <id> <branch> [<checkout>] [<base commit>] [<forge repo>] [<base branch>]
  # --pr-base names the branch the PR goes into: without it collect would take --base, a commit, as the PR's base
  printf 'sandbox %s is kept with its work: to bring it out by hand, cel sandbox collect %s --repo %s --branch %s --base %s --allow <glob>... --pr --forge-repo %s --pr-base %s --title <title>; to throw its work away, cel sandbox destroy %s --discard' \
    "$1" "$1" "${3:-<checkout>}" "$2" "${4:-<base commit>}" "${5:-<forge repo>}" "${6:-<base branch>}" "$1"
}

# A SANDBOXED STEP'S RUN BRANCH, BROUGHT OUT (docs/pipelines.md "Taking a
# step's handover in"; steps.rs bring_out_step calls this). The ENGINE
# bundles the run's branch inside the step's sandbox - so no step depends on
# an agent following text - then `cel sandbox collect --pr` checks it against
# the product's allow-list (the run's owned files) and the base commit the
# branch was cut from (recorded when its sandbox was made: _run_sandbox_up),
# pushes it, and opens its PR, or updates the PR an earlier round opened on the
# same branch. A round counts its commits from where it started: origin's head
# of the branch when an earlier round pushed it, else that base commit.
# Prints {"pr": "<repo>#<n>", "head": "<commit>"}, and drops the local ref
# collect made of the branch (it is on origin and in its PR now). A refusal
# prints cel's words as its one-line reason, naming the kept sandbox; nothing
# is destroyed: the step's shutdown keeps the sandbox with its work.
pipeline_bring_out() { # <ws> <product> <agent> <repo|""> <branch> <base|""> <title> <body-file> <allow>...
  local ws="$1" product="$2" agent="$3" repo="$4" branch="$5" base="$6" title="$7" body="$8"
  local id st dir rname base_branch base_origin base_commit start startlbl kept probe own others out head num e why g
  local -a allow aa=()
  shift 8
  allow=("$@")
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  # its sandbox: the newest of its agent's, running or stopped
  id="$("$CEL_ROOT/bin/cel" sandbox list --owner "$agent" 2>/dev/null \
    | jq -r --arg w "$(ws_name "$ws")" --arg a "$agent" \
      '[.[] | select(.purpose == "agent" and .workspace == $w and .agent == $a and (.state == "running" or .state == "stopped"))] | sort_by(.created_at) | last | .id // empty')"
  [ -n "$id" ] || { echo "no sandbox of its agent $agent is left, so its work is in no sandbox to bring out"; return 1; }
  dir="$(_run_sandbox_repo "$ws" "$product" "$repo")" || { echo "$dir; $(_pipeline_bo_kept "$id" "$branch")"; return 1; }
  rname="${dir##*/}"
  if [ -z "$base" ]; then
    base="$(repo_default_ref "$dir")" \
      || { echo "$rname has no default branch on its origin, and the run names no base; $(_pipeline_bo_kept "$id" "$branch" "$dir" "" "$rname" "$base_branch")"; return 1; }
  fi
  base_branch="${base#origin/}"
  base_origin="origin/$base_branch"
  # THE BASE COMMIT the branch was cut from, as recorded when its sandbox was made
  # (_run_sandbox_up): origin/<base> moving on, a fetch of the repo, never changes
  # it. No record is a refusal, never a guess from origin/<base>.
  base_commit="$(git -C "$dir" rev-parse --verify -q "refs/cel-sandbox/bases/$branch^{commit}")" \
    || { echo "$rname keeps no record of the base commit $branch was cut from, so it is not guessed from $base_origin; $(_pipeline_bo_kept "$id" "$branch" "$dir" "" "$rname" "$base_branch")"; return 1; }
  kept="$(_pipeline_bo_kept "$id" "$branch" "$dir" "$base_commit" "$rname" "$base_branch")"
  [ "${#allow[@]}" -gt 0 ] \
    || { echo "no allow-list: its takes name no owned_files, so the paths its change may touch are not named; $kept"; return 1; }
  st="$("$CEL_ROOT/bin/cel" sandbox status "$id")" || { echo "sandbox $id could not be read; $kept"; return 1; }
  if [ "$(jq -r .state <<<"$st")" = stopped ]; then
    why="$("$CEL_ROOT/bin/cel" sandbox resume "$id" 2>&1 >/dev/null)" \
      || { echo "sandbox $id is stopped, and would not resume: $(tr '\n' ' ' <<<"$why"); $kept"; return 1; }
  fi
  # THE ROUND'S START: origin's head of the branch when an earlier round pushed
  # it, else the base commit it was cut from.
  start="$(git -C "$dir" rev-parse --verify -q "refs/remotes/origin/$branch^{commit}")" || start=""
  if [ -n "$start" ]; then startlbl="origin/$branch"; else start="$base_commit"; startlbl="$base_origin"; fi
  # its branches: the run's (own: its commits beyond the round's start, or
  # missing), and the others with commits beyond the base (the work on a wrong branch)
  probe="$("$CEL_ROOT/bin/cel" sandbox exec "$id" --workdir /cel/work -- sh -c '
    b="$1" start="$2" base="$3"
    git rev-parse --verify -q "$start^{commit}" >/dev/null || { echo "start missing"; exit 0; }
    if git rev-parse --verify -q "refs/heads/$b" >/dev/null; then
      echo "own $(git rev-list --count "$start..refs/heads/$b")"
    else
      echo "own missing"
    fi
    git for-each-ref --format="%(refname:short)" refs/heads | while read -r o; do
      [ "$o" = "$b" ] && continue
      n="$(git rev-list --count "$base..refs/heads/$o" 2>/dev/null)"
      [ "${n:-0}" = 0 ] || echo "other $o"
    done
    exit 0' sh "$branch" "$start" "$base_commit")"
  probe="$(jq -r '.stdout // empty' <<<"$probe" 2>/dev/null)"
  [ -n "$probe" ] || { echo "the branches of sandbox $id could not be read; $kept"; return 1; }
  grep -qx 'start missing' <<<"$probe" \
    && { echo "$startlbl ($start) is not in sandbox $id, so the work beyond it cannot be counted; $kept"; return 1; }
  own="$(awk '$1 == "own" {print $2}' <<<"$probe")"
  others="$(awk '$1 == "other" {print $2}' <<<"$probe" | paste -sd, - | sed 's/,/, /g')"
  if [ "$own" = missing ] || [ -z "$own" ] || [ "$own" = 0 ]; then
    if [ -n "$others" ]; then
      echo "wrong branch: sandbox $id's work is on $others, not $branch, the run's branch; $kept"
    else
      echo "no commits: $branch has none beyond $startlbl in sandbox $id; $kept"
    fi
    return 1
  fi
  out="$("$CEL_ROOT/bin/cel" sandbox exec "$id" --workdir /cel -- sh -c \
    'mkdir -p "$PWD/out" && git -C "$PWD/work" bundle create -q "$PWD/out/branch.bundle" "refs/heads/$1" "^$2"' \
    sh "$branch" "$base_commit")" \
    || { echo "its bundle could not be made in sandbox $id: $(jq -r '.stderr // ""' <<<"$out" 2>/dev/null | tr '\n' ' '); $kept"; return 1; }
  for g in "${allow[@]}"; do aa+=(--allow "$g"); done
  e="$(mktemp)"
  out="$(cd "$dir" && "$CEL_ROOT/bin/cel" sandbox collect "$id" --repo "$dir" --branch "$branch" --base "$base_commit" "${aa[@]}" \
    --pr --forge-repo "$rname" --title "$title" --body-file "$body" --pr-base "$base_branch" 2>"$e")" \
    || { why="$(tr '\n' ' ' <"$e")"; rm -f "$e"; echo "${why% }; $kept"; return 1; }
  rm -f "$e"
  num="$(jq -r '.pr.number // empty' <<<"$out")"
  head="$(jq -r '.commit // empty' <<<"$out")"
  [ -n "$num" ] && [ -n "$head" ] \
    || { echo "cel sandbox collect answered without its PR: $(tr '\n' ' ' <<<"$out"); $kept"; return 1; }
  # collect's local ref of the branch: the push's source, and now on origin and
  # in its PR. Dropped unless it is the repo's checked-out branch.
  if [ "$(git -C "$dir" symbolic-ref -q HEAD)" != "refs/heads/$branch" ]; then
    git -C "$dir" update-ref -d "refs/heads/$branch" >/dev/null 2>&1 || true
  fi
  jq -nc --arg pr "$rname#$num" --arg head "$head" '{pr: $pr, head: $head}'
}

# THE REPO REVIEWER'S SESSION FOR ONE PR (docs/pipelines.md "The repo
# reviewer"): a fresh reviewer session of the product's repo reviewer, for
# <repo>#<pr> at the head its job record is starting - `cel agent start
# reviewer --job`, which refuses any other - always in Rex, as a step's agent
# is (its receipt binds the session to the PR, and its runtime is replaced
# whole by the next review).
pipeline_review_launch() { # <ws> <product> <job> <repo> <pr> <profile|"">
  local ws="$1" product="$2" job="$3" repo="$4" pr="$5" profile="$6"
  local -a args=(agent start reviewer --repo "$repo" --pr "$pr" --job "$job" --session-backend rex)
  [ -z "$profile" ] || args+=(--profile "$profile")
  [ "$(ws_product_of_repo "$ws" "$repo")" = "$product" ] \
    || { echo "$repo is not a repo of $product, so its repo reviewer does not review it"; return 1; }
  ( cd "$ws" && "$CEL_ROOT/bin/cel" "${args[@]}" ) </dev/null 2>&1
}

# A SHARED AGENT'S JOB'S SESSION (docs/shared-agents.md "How a job runs"):
# `cel agent start reviewer --shared <name>` (a QA agent's with --qa
# <focus>) in the product's workspace, for <repo>#<pr> at the head that
# product's record of the agent is launching - which it refuses any other -
# always in Rex. The box's dispatcher (cel shared tick) starts it detached.
pipeline_shared_launch() { # <ws> <product> <name> <repo> <pr> <focus|"">
  local ws="$1" product="$2" name="$3" repo="$4" pr="$5" focus="$6"
  local -a args=(agent start reviewer --repo "$repo" --pr "$pr" --shared "$name" --session-backend rex)
  [ -z "$focus" ] || args+=(--qa "$focus")
  [ "$(ws_product_of_repo "$ws" "$repo")" = "$product" ] \
    || { echo "$repo is not a repo of $product, so no job of $product's takes it"; return 1; }
  ( cd "$ws" && "$CEL_ROOT/bin/cel" "${args[@]}" ) </dev/null 2>&1
}

# The image a one-time step in host Docker starts from (docs/agent-images.md
# "Steps start from it"): the product's current image of <variant>, as
# `cel image build` promoted it - one JSON object with its tag, digest,
# repo, commit and setup_sha256 - or nothing when it has none.
pipeline_image() { # <product> <variant>
  ( . "$CEL_ROOT/lib/image.sh" && image_current "$1" "$2" )
}

# A STEP ON DAYTONA STARTS FROM ITS AGENT SNAPSHOT (docs/agent-images.md
# "Steps start from it"): the default one there, as `cel sandbox image push`
# or `refresh` made it. One JSON object, as pipeline_image's: tag (the
# snapshot's name), digest (the sha256 of the recipe the name carries -
# Daytona reports a snapshot by its name alone), repo and commit (the cel
# checkout the recipe was read at), setup_sha256 (docker/sandbox-base's files,
# by name and content) and api (v0, or v2 where the agent image is an image).
# The commit and the hash are what the default was built from, as its state
# file kept them. A default recorded before the state file kept them gets the
# checkout's only while it is the installed recipe's (`current`); otherwise
# they are null, which says unknown. Nothing when no snapshot is registered;
# refused, naming its file, when the state file cannot be read.
pipeline_daytona_image() {
  local st err name sha api commit setup
  st="$("$CEL_ROOT/bin/cel" sandbox image status --provider daytona)" || return 1
  err="$(jq -r '.default_error // empty' <<<"$st")"
  if [ -n "$err" ]; then printf '%s\n' "$err" >&2; return 1; fi
  name="$(jq -r '.default.name // empty' <<<"$st")"
  sha="$(jq -r '.default.sha256 // empty' <<<"$st")"
  [ -n "$name" ] && [ -n "$sha" ] || return 0
  api="$(jq -r '.api' <<<"$st")"
  if jq -e '.default | has("commit") and has("setup_sha256")' <<<"$st" >/dev/null; then
    commit="$(jq -r '.default.commit // empty' <<<"$st")"
    setup="$(jq -r '.default.setup_sha256 // empty' <<<"$st")"
  elif [ "$(jq -r '.current' <<<"$st")" = true ]; then
    commit="$(git -C "$CEL_ROOT" rev-parse HEAD 2>/dev/null)" || commit=""
    setup="$(cd "$CEL_ROOT/docker/sandbox-base" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-64)"
  else
    commit=""; setup=""
  fi
  jq -nc --arg t "$name" --arg d "sha256:$sha" --arg a "$api" --arg c "$commit" --arg s "$setup" \
    '{tag: $t, digest: $d, repo: "celestial", commit: ($c | if . == "" then null else . end),
      setup_sha256: ($s | if . == "" then null else . end), api: $a}'
}

# '...', for any sh (a sandbox's sh may be dash, which has no $'...').
_pipeline_q() { local s="$1"; printf "'%s'" "${s//\'/\'\\\'\'}"; }

# What a step's command runs inside: its pid, its output and, when it ends,
# its exit code, in its round's folder (rust/crates/cel-pipeline steps.rs
# reads them).
# shellcheck disable=SC2016
_PIPELINE_WRAP='d="$1"; cd "$2" || exit 1
printf "%s\n" "$$" >"$d/pid"
bash -c "$3" >"$d/stdout" 2>"$d/stderr" </dev/null
r=$?
printf "%s\n" "$r" >"$d/.exit" && mv -f "$d/.exit" "$d/exit"'

# A STEP'S COMMAND, DETACHED FROM THE STEWARD'S TICK: the tick is a oneshot
# unit whose end ends everything left in its cgroup, so the command runs as
# a user unit of its own (systemd-run), else in a session of its own
# (setsid). Under the test suite always the latter: the suite starts no
# units.
#   exact     the step's own command, with EXACTLY the K=V given (env -i):
#             nothing of the steward's environment reaches it
#   cel       cel's own command (the checkpoint's), with the steward's
#   dispatch  the step's command in a fresh sandbox (`cel sandbox
#             dispatch`, cel's own, with the steward's), there with exactly
#             PATH, HOME, CEL_HANDOVER and the K=V given; capped at
#             <max-usd>, stopped there after <timeout-secs>, the commit put
#             in <ref> (else the checkout's HEAD)
#   launch    a one-time step's agent started (pipeline_launch), so a slow
#   review    `cel agent start` never holds the tick - or the repo
#   shared    reviewer's session for one PR (pipeline_review_launch), or a
#   end       shared agent's job's (pipeline_shared_launch); and shut down
#   endjob    when its step ends (pipeline_end_agent, pipeline_end_job).
#             Each is cel's own, stopped - with everything in its process
#             group - after <secs>, and runs with the environment the
#             steward's own unit has (a login shell's, as
#             lib/steward_timer.sh starts the tick)
pipeline_detach() {
  local unit="$1" dir="$2" cwd="$3" mode="$4" bash_bin cmd login=""
  shift 4
  bash_bin="$(command -v bash)" || { echo "no bash on PATH"; return 1; }
  local -a run=()
  case "$mode" in
    exact) cmd="$1"; shift
           run=(env -i "$@" "$bash_bin" -c "$_PIPELINE_WRAP" cel-step "$dir" "$cwd" "$cmd") ;;
    cel)   run=("$bash_bin" -c "$_PIPELINE_WRAP" cel-step "$dir" "$cwd" "$1") ;;
    dispatch)
      local provider="$1" product="$2" max="$3" ref="$4" secs="$5" inner kv repo
      cmd="$6"; shift 6
      repo="$(ws_product_repos "$cwd" "$product" | head -1)"
      [ -n "$repo" ] || { echo "product $product has no repo to run its command on"; return 1; }
      inner='env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$HOME" CEL_HANDOVER=/cel/work/.cel-handover.json'
      for kv in "$@"; do inner+=" $(_pipeline_q "$kv")"; done
      inner+=" bash -c $(_pipeline_q "$cmd")"
      cmd="$(_pipeline_q "$CEL_ROOT/bin/cel") sandbox dispatch --provider $(_pipeline_q "$provider")"
      cmd+=" --repo $(_pipeline_q "$cwd/repos/$repo") --to $(_pipeline_q "$product-orch")"
      cmd+=" --workspace $(_pipeline_q "$(ws_name "$cwd")") --max-usd $(_pipeline_q "$max")"
      cmd+=" --result .cel-handover.json --cmd $(_pipeline_q "$inner")"
      [ -z "$ref" ] || cmd+=" --ref $(_pipeline_q "$ref")"
      [[ ! "$secs" =~ ^[1-9][0-9]*$ ]] || cmd+=" --timeout $(_pipeline_q "$secs")"
      run=("$bash_bin" -c "$_PIPELINE_WRAP" cel-step "$dir" "$cwd" "$cmd") ;;
    launch|review|shared|end|endjob)
      local secs="$1" f=pipeline_launch a
      shift
      case "$mode" in
        review) f=pipeline_review_launch ;;
        shared) f=pipeline_shared_launch ;;
        end) f=pipeline_end_agent ;;
        endjob) f=pipeline_end_job ;;
      esac
      [[ "$secs" =~ ^[1-9][0-9]*$ ]] || { echo "pipeline_detach $mode: '$secs' is not a number of seconds"; return 2; }
      cmd="CEL_ROOT=$(_pipeline_q "$CEL_ROOT") exec timeout --kill-after=10 $secs $(_pipeline_q "$bash_bin") -c"
      cmd+=" $(_pipeline_q ". \"\$CEL_ROOT/lib/pipeline.sh\" && $f \"\$@\"") cel-$mode $(_pipeline_q "$cwd")"
      for a in "$@"; do cmd+=" $(_pipeline_q "$a")"; done
      login=1
      run=("$bash_bin" -c "$_PIPELINE_WRAP" cel-step "$dir" "$cwd" "$cmd") ;;
    *) echo "pipeline_detach: no mode '$mode'"; return 2 ;;
  esac
  mkdir -p "$dir" || return 1
  if ! cel_under_suite && have systemd-run && systemctl --user show-environment >/dev/null 2>&1; then
    local -a envs=()
    local v
    if [ "$mode" != exact ]; then
      for v in PATH HOME CEL_ROOT CEL_REGISTRY CEL_INBOX_DIR XDG_DATA_HOME XDG_STATE_HOME XDG_CONFIG_HOME XDG_RUNTIME_DIR; do
        [ -z "${!v:-}" ] || envs+=(--setenv="$v=${!v}")
      done
    fi
    # shellcheck disable=SC2016 # expanded by the login shell the unit runs
    [ -z "$login" ] || run=("$bash_bin" -lc 'export PATH="$0"; exec "$@"' "$PATH" "${run[@]}")
    systemd-run --user --quiet --collect --unit "$unit" "${envs[@]}" "${run[@]}" >/dev/null 2>&1 && return 0
    echo "systemd-run could not start $unit"; return 1
  fi
  setsid "${run[@]}" >/dev/null 2>&1 </dev/null &
  return 0
}

# Is <pid> still the wrapper of the command whose round folder is <dir>
# (_PIPELINE_WRAP: that folder is one of its arguments)? A pid the box has
# since given to another process is not.
_pipeline_is_step() { # <pid> <dir>
  [ -r "/proc/$1/cmdline" ] && tr '\0' '\n' <"/proc/$1/cmdline" 2>/dev/null | grep -qxF -- "$2"
}

# A STEP'S COMMAND, STOPPED (its timeout has passed): its user unit, with
# everything in it; else its wrapper's process group - it leads a session of
# its own (pipeline_detach) - asked to end, then killed. Only while the pid
# its folder names is still that wrapper. Fails, saying so, when it is still
# there afterwards.
pipeline_stop() { # <unit> <dir>
  local unit="$1" dir="$2" pid i
  if ! cel_under_suite && have systemctl && systemctl --user show-environment >/dev/null 2>&1; then
    systemctl --user stop "$unit" >/dev/null 2>&1 || true
  fi
  pid="$(cat "$dir/pid" 2>/dev/null)" || pid=""
  [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] || return 0
  _pipeline_is_step "$pid" "$dir" || return 0
  kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  for i in $(seq 1 30); do
    _pipeline_is_step "$pid" "$dir" || return 0
    [ "$i" != 20 ] || kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    sleep 0.1
  done
  echo "its process $pid did not end"; return 1
}

# IS A ONE-TIME STEP'S AGENT GONE? Prints why when it is, and nothing while
# it runs or when that cannot be told: a roster or a listing that cannot be
# read proves nothing either way.
#   in a sandbox  no sandbox of it is being made, running or stopped (a
#                 stopped one is resumed by its mail; one the owner stopped
#                 is his to resume, and the step's timeout is what ends it)
#   on this host  no agent of its name stands in its own folder (as `cel
#                 mode` reads a lane: lib/run.sh run_lane_running) - and
#                 nothing of cel's is bringing it back: no launch or restart
#                 of it holds its record's lock, no resume is owed to it, and
#                 no Rex server is coming back with its sessions
pipeline_agent_gone() { # <ws> <product> <lane> <provider|"">
  local ws="$1" product="$2" lane="$3" provider="$4" name list last roster rc=0 f
  name="$(cel_alias_norm "$product/$lane")"
  if [ -n "$provider" ]; then
    list="$("$CEL_ROOT/bin/cel" sandbox list --owner "$name" --all 2>/dev/null)" || return 0
    list="$(jq -ce --arg w "$(ws_name "$ws")" --arg a "$name" \
      'if type == "array" then [.[] | select(.purpose == "agent" and .workspace == $w and .agent == $a)] | sort_by(.created_at)
       else error("not a list") end' <<<"$list" 2>/dev/null)" || return 0
    ! jq -e 'any(.[]; .state == "creating" or .state == "running" or .state == "stopped")' <<<"$list" >/dev/null 2>&1 || return 0
    last="$(jq -r 'last | if . == null then "" else "\(.id) is \(.state)" end' <<<"$list" 2>/dev/null)"
    printf 'it has no sandbox any more%s\n' "${last:+ (its sandbox $last)}"
    return 0
  fi
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  roster="$(cel_agent_list 2>/dev/null)" || return 0
  run_lane_running "$ws" "$product" "$lane" "$roster" || rc=$?
  [ "$rc" = 1 ] || return 0
  f="$(_rex_file "$name")"
  ! suite_lock_live_holder "$f.lock" >/dev/null 2>&1 || return 0
  [ ! -f "$(_rex_owed_dir)/$name.json" ] || return 0
  ! suite_lock_live_holder "$(_rex_generation_file).lock" >/dev/null 2>&1 || return 0
  echo "no process of it runs on this host any more (its runtime ended, or the box restarted)"
}

# Its terminal: the Rex session cel opened for it, proven its own
# (rex_agent_close: Rex shows that session holding its one terminal, running
# its runtime or nothing), closed whole. A session that holds more - a tab
# the owner added - keeps the rest: only the agent's own terminal closes
# (_rex_stop_receipt). One whose runtime is gone and that Rex no longer has
# leaves only its record, which goes. 0 once nothing of it is left running.
_pipeline_close_session() { # <receipt>
  local f="$1" rc prc try
  for try in 1 2 3; do
    [ -f "$f" ] || return 0
    rc=0; rex_agent_close "$f" >/dev/null 2>&1 || rc=$?
    [ "$rc" != 0 ] && [ -f "$f" ] || return 0
    if _rex_live "$f"; then
      ! _rex_stop_receipt "$f" >/dev/null 2>&1 || return 0
    else
      prc=0; _rex_container_present "$f" >/dev/null 2>&1 || prc=$?
      [ "$prc" != 1 ] || { rm -f -- "$f"; return 0; }
    fi
    [ "$try" = 3 ] || sleep 2
  done
  return 1
}

# A WORKTREE THE AGENT LEFT IN ITS FOLDER GOES, ITS WORK KEPT IN THE REPO. A
# branch it was on stays a branch of the repo. What is on no branch is kept
# under refs/cel-step/<agent>/: its changed and untracked files as one commit
# on top of its HEAD (<key>-wip), and a detached HEAD as it is (<key>-head).
# <key> is the worktree's own: its name, then 8 hex of the sha256 of its path
# under the agent's folder - so two worktrees of one name (a/wt, b/wt) each
# keep their work, neither over the other's. Only once those are written is
# the worktree removed. Kept instead, saying why, when its work cannot be
# kept so.
_pipeline_drop_worktree() { # <repodir> <worktree> <agent> <agent's folder>
  local repodir="$1" wt="$2" name="$3" rel key head dirty idx tree commit=""
  rel="$(realpath -m -- "$wt")"; rel="${rel#"$(realpath -m -- "$4")"/}"
  key="$(printf '%s' "$rel" | sha256sum | cut -c1-8)" && [ "${#key}" = 8 ] \
    || { echo "no key for its work could be made of its path"; return 1; }
  key="$(basename -- "$wt" | tr -c 'A-Za-z0-9._\n-' '-')-$key"
  [ -d "$wt" ] || { _worktree_record_drop "$repodir" "$wt"; return 0; }   # its folder is gone: its exact record goes, and no other
  dirty="$(git -C "$wt" status --porcelain 2>/dev/null)" || { echo "its state cannot be read"; return 1; }
  head="$(git -C "$wt" rev-parse -q --verify HEAD 2>/dev/null)" || head=""
  if [ -n "$head" ] && ! git -C "$wt" symbolic-ref -q HEAD >/dev/null 2>&1; then
    git -C "$repodir" update-ref "refs/cel-step/$name/$key-head" "$head" >/dev/null 2>&1 \
      || { echo "its detached HEAD could not be kept as a ref"; return 1; }
  fi
  if [ -n "$dirty" ]; then
    idx="$(mktemp -u)" || { echo "no temporary index for its uncommitted work"; return 1; }
    if GIT_INDEX_FILE="$idx" git -C "$wt" read-tree "${head:---empty}" >/dev/null 2>&1 \
      && GIT_INDEX_FILE="$idx" git -C "$wt" add -A >/dev/null 2>&1 \
      && tree="$(GIT_INDEX_FILE="$idx" git -C "$wt" write-tree 2>/dev/null)"; then
      commit="$(git -C "$wt" -c user.name=cel -c user.email=cel@localhost commit-tree "$tree" ${head:+-p "$head"} \
        -m "What $name left uncommitted in its worktree $rel when its step ended" 2>/dev/null)" || commit=""
    fi
    rm -f -- "$idx"
    [ -n "$commit" ] && git -C "$repodir" update-ref "refs/cel-step/$name/$key-wip" "$commit" >/dev/null 2>&1 \
      || { echo "its uncommitted work could not be kept as a commit"; return 1; }
  fi
  git -C "$repodir" worktree remove --force "$wt" >/dev/null 2>&1 || { echo "git worktree remove refused"; return 1; }
}

# A lock file nobody holds goes; one somebody holds stays (0 when it is gone).
_pipeline_drop_lock() { # <lock-file>
  local fd
  [ -e "$1" ] || return 0
  exec {fd}>>"$1" || return 1
  if flock -n "$fd"; then rm -f -- "$1"; exec {fd}>&-; return 0; fi
  exec {fd}>&-; return 1
}

# A LAUNCH THAT NEVER WROTE ITS RECEIPT left its pending markers (lib/rex.sh
# _rex_launch: `rex new` failed or was not answered, and a session it may
# have made was never seen): <receipt>.pending, naming its launch script, and
# <receipt>.pid. They go once Rex shows no session under the agent's name; a
# session under that name, or a Rex that does not answer, keeps them, saying
# so - nothing is closed by its label. 0 when nothing of that launch is left.
_pipeline_drop_pending() { # <receipt> <agent>
  local f="$1" name="$2" script j
  [ -e "$f.pending" ] || [ -e "$f.pid" ] || return 0
  j="$(_rex_cli --autostart=false ls --json 2>/dev/null)" \
    || { echo "Rex did not say whether a launch of it that never finished left a session"; return 1; }
  if jq -e --arg l "$name" 'any((.sessions? // .)[]?; .label == $l)' <<<"$j" >/dev/null 2>&1; then
    echo "a Rex session labelled $name, from a launch of it that never finished, is still there"; return 1
  fi
  script="$(head -n1 -- "$f.pending" 2>/dev/null)" || script=""
  case "$script" in "$(_rex_state)"/.launch.*) rm -f -- "$script" ;; esac
  rm -f -- "$f.pending" "$f.pid"
}

# A ONE-TIME STEP'S AGENT, SHUT DOWN WHEN ITS STEP ENDS (docs/pipelines.md
# "When a step ends"): nothing of it is left running, and no session, sandbox,
# worktree or record of it is left behind. In this order:
#   its sandbox   destroyed by `cel sandbox destroy`, which saves its work to
#                 the host first and keeps, stopped, a sandbox whose work
#                 cannot be saved (docs/sandboxes.md "Saved before it stops
#                 or goes") - never --discard, which is the owner's. First,
#                 while its session's record still says which checkout its
#                 work came from
#   its session   closed (_pipeline_close_session), and no resume owed to it;
#                 then its Rex record's lock files, once nothing holds them
#   its folder    .cel/solo/<product>/lane-<lane>, with every worktree of the
#                 product's repos in it, each one's work kept in its repo
#                 first (_pipeline_drop_worktree). EVERYTHING ELSE IN IT GOES
#                 WITH IT, kept nowhere: a file the agent wrote beside its
#                 worktrees is in no repo, and its task says so
#   its session's row in the map `cel agent start` resumes from (lib/run.sh
#                 _run_sessions_record): no launch can come back into it
# Only ever a step's own lane (CEL_STEP_LANE_RE: <run's 4 hex>-<step>-r<round>):
# the product's agent, its lead and a recurring job's agent outlive every
# run, and no name of theirs is one. Safe to run again. Exits 0 when nothing
# is left; else 1, saying on stderr, in one line, what is left and why.
pipeline_end_agent() { # <ws> <product> <lane>
  local ws="$1" product="$2" lane="$3" keep="" name f id why dir real repo repodir wt out lk kept_ids=""
  local -a left=()
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  [[ "$lane" =~ $CEL_STEP_LANE_RE ]] \
    || { echo "'$lane' is not a one-time step's lane, so nothing is shut down" >&2; return 2; }
  name="$(cel_alias_norm "$product/$lane")"
  [ "$name" = "$product-$lane" ] || { echo "'$lane' makes the agent name $name, not $product-$lane" >&2; return 2; }
  if [ "${4:-}" = --keep-sandbox ]; then keep=1; fi

  # its sandboxes: destroyed, saving their work first; with --keep-sandbox (its
  # step's branch could not be brought out) kept with their work, and named
  if out="$("$CEL_ROOT/bin/cel" sandbox list --owner "$name" 2>/dev/null)" \
    && out="$(jq -r --arg w "$(ws_name "$ws")" --arg a "$name" \
      '.[] | select(.purpose == "agent" and .workspace == $w and .agent == $a) | .id' <<<"$out" 2>/dev/null)"; then
    for id in $out; do
      if [ -n "$keep" ]; then kept_ids+=" $id"; continue; fi
      why="$("$CEL_ROOT/bin/cel" sandbox destroy "$id" 2>&1 >/dev/null)" \
        || left+=("its sandbox $id is kept: $(printf '%s' "${why#cel sandbox destroy: }" | tr '\n' ' ')")
    done
  else
    left+=("its sandboxes could not be listed, so one may be left")
  fi

  rex_owed_cancel "$name" >/dev/null 2>&1 || true
  f="$(_rex_file "$name")"
  if _pipeline_close_session "$f"; then
    why="$(_pipeline_drop_pending "$f" "$name")" || left+=("its launch's markers are kept: $why")
    for lk in "$f.lock" "$f.note.lock"; do
      _pipeline_drop_lock "$lk" || left+=("its Rex record's lock $lk is held, so it stays")
    done
    rm -f -- "$(_rex_subagent_overlay "$f")"
  else
    left+=("its session could not be closed (close it by hand, then remove $f)")
  fi

  dir="$(ws_solo_dir "$ws" "$product")/lane-$lane"
  _run_sessions_forget "$dir" "$(realpath -m -- "$dir")" \
    || left+=("its session's row in $(_run_sessions_file) could not be removed")

  if [ -d "$dir" ]; then
    real="$(realpath -- "$dir")"
    for repo in $(ws_product_repos "$ws" "$product"); do
      repodir="$ws/repos/$repo"
      git -C "$repodir" rev-parse --git-dir >/dev/null 2>&1 || continue
      while IFS= read -r wt; do
        case "$(realpath -m -- "$wt")" in "$real"/*) ;; *) continue ;; esac
        why="$(_pipeline_drop_worktree "$repodir" "$wt" "$name" "$real")" || left+=("its worktree $wt is kept: $why")
      done < <(git -C "$repodir" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
    done
    if [ -n "$(find "$dir" -name .git -print -quit 2>/dev/null)" ]; then
      left+=("its folder $dir is kept: a checkout is still in it")
    else
      rm -rf -- "$dir" || left+=("its folder $dir could not be removed")
    fi
  fi

  if [ "${#left[@]}" = 0 ]; then
    if [ -n "$kept_ids" ]; then
      echo "$name is shut down: no session, worktree or record of it is left, but its sandbox${kept_ids} is kept with its work"
    else
      echo "$name is shut down: no session, sandbox, worktree or record of it is left"
    fi
    return 0
  fi
  ( IFS=';'; printf '%s\n' "${left[*]}" ) | sed 's/;/; /g' >&2
  return 1
}

# A SHARED AGENT'S JOB, SHUT DOWN WHEN ITS ROUND ENDS (docs/shared-agents.md
# "How a job runs"; src/steps.rs sweep): its session <name>-j<seq> closed
# whole, as a one-time agent's is - its Rex record, launch markers and locks
# gone - its checkout taken out of its repo's worktrees, and its job's
# folder <ws>/.cel/shared/<name>/<product>/<seq>/ removed with everything
# in it (pi's memory of the job among them). The product's memory file,
# above it, stays. Only ever a job's own folder and session: <name> is a
# shared agent's name and <seq> a job number. Safe to run again. Exits 0
# when nothing is left; else 1, saying on stderr, in one line, what is left
# and why.
pipeline_end_job() { # <ws> <product> <name> <seq>
  local ws="$1" product="$2" name="$3" seq="$4" agent f lk dir real repo repodir wt why
  local -a left=()
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,19}$ ]] && [[ "$seq" =~ ^[1-9][0-9]*$ ]] \
    || { echo "'$name' job '$seq' names no shared agent's job, so nothing is shut down" >&2; return 2; }
  agent="$(cel_alias_norm "$name/j$seq")"
  [ "$agent" = "$name-j$seq" ] || { echo "job $seq of $name makes the session name $agent, not $name-j$seq" >&2; return 2; }

  rex_owed_cancel "$agent" >/dev/null 2>&1 || true
  f="$(_rex_file "$agent")"
  if _pipeline_close_session "$f"; then
    why="$(_pipeline_drop_pending "$f" "$agent")" || left+=("its launch's markers are kept: $why")
    for lk in "$f.lock" "$f.note.lock"; do
      _pipeline_drop_lock "$lk" || left+=("its Rex record's lock $lk is held, so it stays")
    done
    rm -f -- "$(_rex_subagent_overlay "$f")"
  else
    left+=("its session could not be closed (close it by hand, then remove $f)")
  fi

  dir="$ws/.cel/shared/$name/$product/$seq"
  if [ -d "$dir" ]; then
    real="$(realpath -- "$dir")"
    for repo in $(ws_product_repos "$ws" "$product"); do
      repodir="$ws/repos/$repo"
      git -C "$repodir" rev-parse --git-dir >/dev/null 2>&1 || continue
      while IFS= read -r wt; do
        case "$(realpath -m -- "$wt")" in "$real"/*) ;; *) continue ;; esac
        # a job's checkout is read, never worked in: nothing of it is kept
        git -C "$repodir" worktree remove --force --force "$wt" >/dev/null 2>&1 \
          || left+=("its checkout $wt could not be removed from $repo's worktrees")
      done < <(git -C "$repodir" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
    done
    rm -rf -- "$dir" || left+=("its folder $dir could not be removed")
  fi

  if [ "${#left[@]}" = 0 ]; then
    echo "$agent is shut down: no session, checkout or folder of it is left"
    return 0
  fi
  ( IFS=';'; printf '%s\n' "${left[*]}" ) | sed 's/;/; /g' >&2
  return 1
}

# STEP KEYS (docs/pipelines.md "Step keys"): a secret for each round of an
# agent step, kept in a host-only folder (lib/guard.sh refuses it to every
# agent) and given to that step's agent alone - put into its sandbox here,
# or printed to it by `cel pipeline key`, which refuses any other agent.
pipeline_key_dir() { # <ws>
  printf '%s/cel/step-keys/%s\n' "${XDG_DATA_HOME:-$HOME/.local/share}" "$(ws_name "$1")"
}

# The key in <key-file> into the agent's sandbox - its newest running agent
# sandbox of this workspace - as /cel/state/step-key.<name> (0600): prints
# that path. Prints nothing when the agent has no running sandbox (it is on
# this host, and asks cel pipeline key).
pipeline_give_key() { # <ws> <agent> <key-file> <name>
  local ws="$1" agent="$2" file="$3" name="$4" id dest
  id="$("$CEL_ROOT/bin/cel" sandbox list --owner "$agent" \
    | jq -r --arg w "$(ws_name "$ws")" --arg a "$agent" \
      '[.[] | select(.purpose == "agent" and .workspace == $w and .agent == $a and .state == "running")]
       | sort_by(.created_at) | last | .id // empty')" \
    || { echo "cannot list the sandboxes of $agent"; return 1; }
  [ -n "$id" ] || return 0
  dest="/cel/state/step-key.$name"
  "$CEL_ROOT/bin/cel" sandbox put "$id" "$file" "$dest" --mode 0600 >/dev/null 2>&1 \
    || { echo "it could not be put into sandbox $id"; return 1; }
  printf '%s\n' "$dest"
}

# The first of <glob>s the PR touches, as {glob, file}; nothing when it
# touches none. Fails, saying why, when its files cannot be read.
pipeline_touches() { # <ws> <repo>#<n> <glob>...
  local ws="$1" pr="$2" files
  shift 2
  files="$(forge_pr_files "$ws" "${pr%#*}" "${pr##*#}")" \
    || { echo "cannot read the files $pr touches from its forge"; return 1; }
  review_extra_match "$(jq -cn '[{paths: $ARGS.positional}]' --args "$@")" "$(jq -c '.files' <<<"$files")" \
    | jq -c '.[0].because // empty'
}

# What sandboxes have spent, in USD: every one an agent owns, or one.
pipeline_spent() { # owner <agent> | id <sandbox-id>
  local ids id total=0 s
  case "$1" in
    owner) ids="$("$CEL_ROOT/bin/cel" sandbox list --owner "$2" --all | jq -r '.[].id')" || return 1 ;;
    id) ids="$2" ;;
    *) echo "pipeline_spent: owner or id"; return 2 ;;
  esac
  for id in $ids; do
    s="$("$CEL_ROOT/bin/cel" sandbox cost "$id" | jq -r '.spent_usd // 0')" || return 1
    total="$(jq -n --argjson a "$total" --argjson b "$s" '$a + $b')"
  done
  printf '%s\n' "$total"
}

# WHAT `cel pipeline adopt` READS (docs/pipelines.md "Adopting open PRs";
# rust/crates/cel-pipeline/src/adopt.rs calls these): a product's open PRs,
# and a PR's checks and review decision, from its forge through lib/forge.sh
# - its read operations only - and the plain reviewer's recorded verdict
# (lib/solo.sh, the record `cel pr review` writes). Nothing here writes, to
# the forge or to this host.

# Every product of the workspace with its repos, as {"<product>": [...]}.
pipeline_adopt_products() { # <ws>
  local ws="$1" p out='{}'
  local -a rs
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    mapfile -t rs < <(ws_product_repos "$ws" "$p" | grep -xFf <(ws_repo_names "$ws"))
    out="$(jq -c --arg p "$p" '. + {($p): $ARGS.positional}' --args "${rs[@]}" <<<"$out")" || return 1
  done < <(ws_product_names "$ws")
  printf '%s\n' "$out"
}

# The most open PRs of one repo adopt reads. A list as long as this may have
# been cut there, so it is refused: no PR is left out without a word.
_PIPELINE_ADOPT_MAX=500
pipeline_adopt_open() { # <ws> <repo> -> [<the forge_pr_view object>, ...]
  local out n
  out="$(forge_pr_list "$1" "$2" open --limit "$_PIPELINE_ADOPT_MAX")" || return 1
  n="$(jq 'length' <<<"$out")" || return 1
  [ "$n" -lt "$_PIPELINE_ADOPT_MAX" ] \
    || { echo "$2 has $_PIPELINE_ADOPT_MAX or more open PRs, more than are read at once: some would be left out, so none is read"; return 1; }
  printf '%s\n' "$out"
}

pipeline_adopt_pr() { forge_pr_view "$1" "$2" "$3"; } # <ws> <repo> <n>

pipeline_adopt_checks() { forge_pr_checks "$1" "$2" "$3"; } # <ws> <repo> <n>

# {recorded, decision}: the plain reviewer's recorded verdict on the PR (or
# null), and its forge's own review decision - null, unasked, when the
# recorded verdict already approves <head> (solo_plain_approval asks the
# forge only then, too).
pipeline_adopt_review() { # <ws> <repo> <n> <head>
  local rec decision=null
  # shellcheck source=lib/solo.sh
  . "${BASH_SOURCE[0]%/*}/solo.sh"
  rec="$(solo_review_get "$1" "$2" "$3")"
  [ -n "$rec" ] || rec=null
  if ! jq -e --arg h "$4" '.verdict == "approved" and .head == $h' <<<"$rec" >/dev/null 2>&1; then
    decision="$(forge_pr_reviews "$1" "$2" "$3")" || return 1
    decision="$(jq -c '.decision // "none"' <<<"$decision")" || return 1
  fi
  jq -cn --argjson r "$rec" --argjson d "$decision" '{recorded: $r, decision: $d}'
}

# WHAT A RECURRING JOB READS (docs/pipelines.md "Recurring jobs";
# rust/crates/cel-pipeline/src/recurring.rs calls these): its triggers from
# the product's repos' forges through lib/forge.sh - its read operations
# only - how its agent is, from the agent list, its Rex record and its
# sandbox, and what a repo reviewer's review left. Nothing here writes, to
# the forge or to this host.

# The product's repos that this workspace declares.
_pipeline_job_repos() { # <ws> <product>
  ws_product_repos "$1" "$2" | grep -xFf <(ws_repo_names "$1")
}

# Every open PR of <product>'s repos that is ready for review (not a draft),
# with its head, the branch it merges into and its title: [{pr:
# "<repo>#<n>", head, base, title}]. A repo with as many open PRs as are
# read at once is refused, as adopt's is.
pipeline_job_heads() { # <ws> <product>
  local ws="$1" repo out all='[]'
  for repo in $(_pipeline_job_repos "$ws" "$2"); do
    out="$(pipeline_adopt_open "$ws" "$repo")" || { [ -z "$out" ] || echo "$out"; return 1; }
    # A forge's whole list goes to jq on its stdin, never as one argument (a long list
    # is far past the 128 KiB a single argument may be: b105) and never through a
    # temporary file (a read killed by its time limit would leave it behind: b162).
    all="$({ printf '%s\n' "$all"; printf '%s\n' "$out"; } | jq -cs --arg r "$repo" \
      '.[0] + [.[1][] | select(.draft != true and (.head_sha // "") != "")
        | {pr: "\($r)#\(.number)", head: .head_sha, base: (.base_ref // ""), title: (.title // "")}]')" || return 1
  done
  printf '%s\n' "$all"
}

# Every open issue of <product>'s repos: [{issue: "<repo>#<n>", title}], each
# repo's read whole or refused, as its PRs are.
pipeline_job_issues() { # <ws> <product>
  local ws="$1" repo out all='[]'
  for repo in $(_pipeline_job_repos "$ws" "$2"); do
    out="$(forge_issue_list "$ws" "$repo" --limit "$_PIPELINE_ADOPT_MAX")" || return 1
    [ "$(jq 'length' <<<"$out")" -lt "$_PIPELINE_ADOPT_MAX" ] \
      || { echo "$repo has $_PIPELINE_ADOPT_MAX or more open issues, more than are read at once: some would be left out, so none is read"; return 1; }
    all="$({ printf '%s\n' "$all"; printf '%s\n' "$out"; } | jq -cs --arg r "$repo" \
      '.[0] + [.[1][] | {issue: "\($r)#\(.number)", title: (.title // "")}]')" || return 1
  done
  printf '%s\n' "$all"
}

# HOW A RECURRING JOB'S AGENT IS NOW, one line:
#   idle | working       running: its turn over, or in one (or blocked on a person). A turn that ended on an
#                        error is over when nothing tries it again (in a sandbox nothing does), and still its
#                        job's while the one table does (tools/hooks/turn_errors.py)
#   absent               not running, and no runtime of it is named: a fresh
#                        session may start
#   died<TAB><how>       not running: the runtime <pid> <pid-start> its last job
#                        started died (killed, crashed) - a fresh session may start
#   stopped<TAB><why>    the owner stopped it, and nothing starts it: on this
#                        host, that runtime was closed from its own terminal, its
#                        terminal was closed, or its Rex receipt is gone (`cel ws
#                        down`, a retirement) - lib/rex.sh rex_death_check; in a
#                        sandbox, its sandbox is his to resume (RUN_SANDBOX_OWNERS_JQ),
#                        whatever its terminal did, as cel stops an idle one itself
#   unknown<TAB><why>    it cannot be told now (asked again next tick)
pipeline_job_agent() { # <ws> <product> <lane> <provider|""> <pid|""> <pid-start|"">
  local ws="$1" product="$2" lane="$3" provider="$4" pid="$5" start="$6" name roster st id line
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  name="$(cel_alias_norm "$product/$lane")"
  roster="$(cel_agent_list 2>/dev/null)" || { printf 'unknown\tthe agent list is unreadable\n'; return 0; }
  st="$(jq -r --arg n "$name" 'first(.result.agents[] | select(.name == $n)
      | if .agent_status != "error" then (.agent_status // "unknown")
        elif (.sandbox // "") != "" then "error:stops" else "error:" + (.agent_error.kind? // "unknown") end) // ""' <<<"$roster")" \
    || { printf 'unknown\tthe agent list is unreadable\n'; return 0; }
  case "$st" in
    idle|error:stops) echo idle; return 0 ;;
    working|blocked|error:passes) echo working; return 0 ;;
    '') ;;
    *) printf 'unknown\tit is on the agent list as %s\n' "$st"; return 0 ;;
  esac
  if [ -n "$provider" ]; then
    id="$("$CEL_ROOT/bin/cel" sandbox list --owner "$name" --all 2>/dev/null)" \
      && id="$(jq -er --arg w "$(ws_name "$ws")" --arg a "$name" \
        'if type == "array" then [.[] | select(.purpose == "agent" and .workspace == $w and .agent == $a)] | sort_by(.created_at) | last | .id // ""
         else error("not a list") end' <<<"$id" 2>/dev/null)" \
      || { printf 'unknown\tits sandboxes could not be listed\n'; return 0; }
    if [ -n "$id" ]; then
      st="$("$CEL_ROOT/bin/cel" sandbox status "$id" 2>/dev/null)" || { printf 'unknown\tsandbox %s could not be read\n' "$id"; return 0; }
      if jq -e "$RUN_SANDBOX_OWNERS_JQ" <<<"$st" >/dev/null 2>&1; then
        printf 'stopped\tits sandbox %s is the owner'"'"'s to resume (he stopped it, or it was started at its provider and cel does not take it as his)\n' "$id"
        return 0
      fi
    fi
    echo absent; return 0
  fi
  [ -n "$pid" ] || { echo absent; return 0; }
  line="$(rex_death_check "$name" "$pid" "$start")"
  case "${line%%$'\t'*}" in
    stopped|gone) printf 'stopped\t%s\n' "$(cut -f2 <<<"$line")" ;;
    dead) printf 'died\t%s\n' "$(cut -f2 <<<"$line")" ;;
    *) printf 'unknown\t%s\n' "$(cut -f2 <<<"$line")" ;;
  esac
}

# Its running runtime, from its Rex record - its pid and start time, the
# mailbox it reads (a repo reviewer's session reads its PR's review alias,
# any other agent its own name) and the session its runtime has said it runs
# (none yet: empty) - one TSV line, or nothing while none runs.
pipeline_job_runtime() { # <ws> <product> <lane>
  local f
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  f="$(_rex_file "$(cel_alias_norm "$2/$3")")"
  [ -f "$f" ] && _rex_receipt_valid "$f" && _rex_live "$f" || return 0
  jq -r '[(.pid | tostring), .pid_start, (.inbox // .name), (.agent_session.value // "" | tostring)] | @tsv' "$f"
}

# WHAT A REPO REVIEWER'S REVIEW LEFT (docs/pipelines.md "The repo reviewer";
# recurring.rs screens its memory file with it): the verdict <repo>#<n>'s
# reviewer recorded since <since> (the record `cel pr review` writes, its
# plain slot: lib/solo.sh), and the PR's text its memory file may not copy -
# each line its diff adds or takes out, from the workspace's own clone:
# <head> against its merge base with origin/<base>, both commits, so nothing
# the review did to its checkout changes them - and each line of the mail
# its review alias sent since <since> (its findings). {verdict, head, note,
# text}. Fails, saying why, when that text cannot be read: then nothing the
# review added to its memory file is kept. <alias> is the mailbox whose mail
# counts as its findings: the PR's review alias unless named (a shared QA
# job's is its QA alias).
pipeline_job_reviewed() { # <ws> <repo> <n> <head> <base> <since> [<alias>]
  local ws="$1" repo="$2" n="$3" head="$4" base="$5" since="$6" alias="${7:-}" repodir rec at mb sent=""
  # shellcheck source=lib/solo.sh
  . "${BASH_SOURCE[0]%/*}/solo.sh"
  repodir="$ws/repos/$repo"
  [ -n "$base" ] || { echo "the branch $repo#$n merges into is not known"; return 1; }
  git -C "$repodir" cat-file -e "$head^{commit}" 2>/dev/null \
    || { echo "its head $head is not in $repodir"; return 1; }
  mb="$(git -C "$repodir" merge-base "refs/remotes/origin/$base" "$head" 2>/dev/null)" \
    || { echo "$head has no merge base with origin/$base in $repodir"; return 1; }
  rec="$(solo_review_get "$ws" "$repo" "$n")"
  at="$(jq -r '.at // ""' <<<"${rec:-null}" 2>/dev/null)"
  if [ -z "$rec" ] || [ -z "$at" ] || [ "$(date -d "$at" +%s 2>/dev/null || echo 0)" -lt "$since" ]; then rec=null; fi
  sent="$(set -o pipefail; cmd_inbox export --workspace "$(ws_name "$ws")" --if-exists 2>/dev/null \
    | jq -Rr --arg f "${alias:-$(cel_alias_norm "$repo/pr-$n-review")}" --arg s "$(date -u -d "@$since" +%Y-%m-%dT%H:%M:%S)" \
      'fromjson? | select(type == "object" and .from == $f and ((.ts // "") >= $s)) | .message // empty | strings' 2>/dev/null)" \
    || { echo "the mail its review alias sent cannot be read from the mailbox of $ws"; return 1; }
  { git -C "$repodir" diff --no-color --no-ext-diff -U0 "$mb" "$head" 2>/dev/null \
      | sed -n '/^\(+++\|---\) \(a\/\|b\/\|\/dev\/null\)/d; s/^[-+]//p'
    [ -z "$sent" ] || printf '%s\n' "$sent"; } \
    | jq -Rn --argjson r "$rec" \
      '{verdict: ($r.verdict // null), head: ($r.head // null), note: ($r.note // ""), text: [inputs]}'
}

# WHAT A SHARED JOB'S PR LEFT (src/jobs.rs screens the product's memory file
# with it when the job ends): as pipeline_job_reviewed, the branch the PR
# merges into read from its forge, the job's own mailbox <alias> (the PR's
# review or QA alias) its findings. Fails, saying why, when it cannot be.
pipeline_shared_reviewed() { # <ws> <repo> <n> <head> <since> <alias>
  local facts
  # shellcheck source=lib/run.sh
  . "${BASH_SOURCE[0]%/*}/run.sh"
  facts="$(_run_reviewer_pr_facts "$1" "$2" "$3")" \
    || { echo "$2#$3 cannot be read from its forge"; return 1; }
  pipeline_job_reviewed "$1" "$2" "$3" "$4" "${facts#*$'\t'}" "$5" "$6"
}
