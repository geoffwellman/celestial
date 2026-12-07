# shellcheck shell=bash
# THE RUN ENGINE'S HANDS (docs/pipelines.md "Running steps";
# rust/crates/cel-pipeline/src/hands.rs calls these): what running a step
# does outside its run's record, each through cel's own commands - no
# launcher, mailer or sandbox of its own.
#
#   pipeline_launch <ws> <product> <lane> <profile|""> <provider|"">
#       a one-time step's agent: a lane of the product's agent, `cel agent
#       start solo --lane`, on this host or in a sandbox (--sandbox, whose
#       capped model token may use the profile's model)
#   pipeline_detach <unit> <dir> <cwd> exact <cmd> [K=V...]
#   pipeline_detach <unit> <dir> <cwd> cel <cmd>
#   pipeline_detach <unit> <dir> <cwd> dispatch <provider> <product> <max-usd> <ref|""> <cmd> [K=V...]
#       a step's command, detached from the steward's tick
#   pipeline_handovers    the handover mail in this workspace's mailbox
#   pipeline_key_dir <ws>   where this workspace's step keys are kept
#   pipeline_give_key <ws> <agent> <key-file> <name>
#       a step key into its agent's sandbox, when it has one running
#   pipeline_touches <ws> <repo>#<n> <glob>...   the first glob a PR touches
#   pipeline_spent owner <agent> | id <sandbox-id>   USD its sandboxes spent
[ -n "${_CEL_PIPELINE:-}" ] && return 0
_CEL_PIPELINE=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/profiles.sh
. "${BASH_SOURCE[0]%/*}/profiles.sh"
# shellcheck source=lib/review-policy.sh
. "${BASH_SOURCE[0]%/*}/review-policy.sh"   # forge_pr_files, review_extra_match
# shellcheck source=lib/inbox.sh
. "${BASH_SOURCE[0]%/*}/inbox.sh"

# A ONE-TIME STEP'S AGENT is a lane of the product's own agent: started by
# the launcher every lane is started by, with its pane, mailbox and
# session. In a sandbox the launcher keeps every host key out (the sandbox
# gets its own capped model token, and reaches models through its model
# link); that token may use the step's profile's model - the step's
# profile, else the one the product's agent starts on - named as the
# sandbox's proxy serves it.
pipeline_launch() { # <ws> <product> <lane> <profile|""> <provider|"">
  local ws="$1" product="$2" lane="$3" profile="$4" provider="$5" p m
  local -a args=(agent start solo --product "$product" --lane "$lane")
  [ -z "$profile" ] || args+=(--profile "$profile")
  if [ -n "$provider" ]; then
    p="${profile:-$(role_profile_for "$ws" orchestrator "$product")}"
    [ -n "$p" ] || { echo "a step in a sandbox needs a profile whose model its capped model token may use: give the step a profile, or the product's agent one (role_profiles.orchestrator)"; return 1; }
    profile_exists "$ws" "$p" || { echo "there is no profile '$p' in workspace.yaml"; return 1; }
    m="$(profile_get "$ws" "$p" model)"
    [ -n "$m" ] || { echo "profile '$p' names no model, so the sandbox's capped model token could use none"; return 1; }
    args+=(--sandbox "$provider" --sandbox-models "${m##*/}")
  fi
  ( cd "$ws" && "$CEL_ROOT/bin/cel" "${args[@]}" ) </dev/null 2>&1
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
#             <max-usd>, the commit put in <ref> (else the checkout's HEAD)
pipeline_detach() {
  local unit="$1" dir="$2" cwd="$3" mode="$4" bash_bin cmd
  shift 4
  bash_bin="$(command -v bash)" || { echo "no bash on PATH"; return 1; }
  local -a run=()
  case "$mode" in
    exact) cmd="$1"; shift
           run=(env -i "$@" "$bash_bin" -c "$_PIPELINE_WRAP" cel-step "$dir" "$cwd" "$cmd") ;;
    cel)   run=("$bash_bin" -c "$_PIPELINE_WRAP" cel-step "$dir" "$cwd" "$1") ;;
    dispatch)
      local provider="$1" product="$2" max="$3" ref="$4" inner kv repo
      cmd="$5"; shift 5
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
    systemd-run --user --quiet --collect --unit "$unit" "${envs[@]}" "${run[@]}" >/dev/null 2>&1 && return 0
    echo "systemd-run could not start $unit"; return 1
  fi
  setsid "${run[@]}" >/dev/null 2>&1 </dev/null &
  return 0
}

# Every handover in this workspace's mailbox - mail whose condition key is
# a step's (pipeline:<product>:<run>:<step>:<round>:<step key>) - one JSON
# line each, oldest first: {id, fp, from, to, message}. Which of them is the
# step's agent's is the run engine's to judge, by the step key.
pipeline_handovers() {
  local ws f
  ws="$(_inbox_ws_here "")" || { echo "this folder names no workspace"; return 1; }
  f="$(_inbox_file "$ws")"
  [ -f "$f" ] || return 0
  jq -cR 'fromjson? | select(((.fp // "") | tostring | startswith("pipeline:")) and .kind != "update" and .kind != "resolution")
    | {id, fp, from, to, message}' "$f"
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
