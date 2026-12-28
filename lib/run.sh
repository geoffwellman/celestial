# shellcheck shell=bash
# cel agent start - start an agent pane for a role, wired to a workspace via herdr.
# Architecture and trust boundaries: docs/architecture.md.
[ -n "${_CEL_RUN:-}" ] && return 0
_CEL_RUN=1
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/forge.sh
. "${BASH_SOURCE[0]%/*}/forge.sh"   # forge_pr_view: a reviewer's PR facts, on either forge
# shellcheck source=lib/rustenv.sh
. "${BASH_SOURCE[0]%/*}/rustenv.sh"   # rust_cargo_home: a reviewer's PATH names the cargo home its launch runs with
# shellcheck source=lib/manifest.sh
. "${BASH_SOURCE[0]%/*}/manifest.sh"
# shellcheck source=lib/profiles.sh
. "${BASH_SOURCE[0]%/*}/profiles.sh"
# shellcheck source=lib/gateway.sh
. "${BASH_SOURCE[0]%/*}/gateway.sh"
# shellcheck source=lib/config.sh
. "${BASH_SOURCE[0]%/*}/config.sh"     # cel_config_get: the box's own core: settings
# shellcheck source=lib/boxguard.sh
. "${BASH_SOURCE[0]%/*}/boxguard.sh"
# shellcheck source=lib/rex.sh
. "${BASH_SOURCE[0]%/*}/rex.sh"
# shellcheck source=lib/opencode.sh
. "${BASH_SOURCE[0]%/*}/opencode.sh"
# shellcheck source=lib/agy.sh
. "${BASH_SOURCE[0]%/*}/agy.sh"
# shellcheck source=lib/run-evidence.sh
. "${BASH_SOURCE[0]%/*}/run-evidence.sh"
# shellcheck source=lib/reviewer-retirement.sh
. "${BASH_SOURCE[0]%/*}/reviewer-retirement.sh"
# shellcheck source=lib/budget.sh
. "${BASH_SOURCE[0]%/*}/budget.sh"     # budget_admit: the box-wide live agent budget
# shellcheck source=lib/review-policy.sh
. "${BASH_SOURCE[0]%/*}/review-policy.sh"   # review.extra: the extra reviewers a PR needs
# shellcheck source=lib/preview.sh
. "${BASH_SOURCE[0]%/*}/preview.sh"   # preview_qa_stop: a retired QA agent's preview goes with it

# PANE LABELS. The agent name is sanitised and cut to 32 characters, which
# is unreadable in the sidebar, so every pane the plane starts also gets
# herdr's free-text label. The cap is for readability, not a herdr limit.
CEL_PANE_LABEL_MAX=40

_pane_label_cap() { # <label> -> label cut on a word boundary with an ellipsis
  local LC_ALL=C.UTF-8 s="$1" max="$CEL_PANE_LABEL_MAX"
  if [ "${#s}" -le "$max" ]; then printf '%s' "$s"; return 0; fi
  local cut="${s:0:$((max - 1))}"
  # Back off to the last whole word, unless that leaves nothing to read.
  case "${s:$((max - 1)):1}" in
    " ") ;;
    *) [ "${cut% *}" = "$cut" ] || cut="${cut% *}" ;;
  esac
  cut="${cut%"${cut##*[! ]}"}"
  printf '%s…' "${cut% ·}"
}

pane_label() { # <reviewer|solo|direct> <args...>
  local kind="$1"; shift
  local l
  case "$kind" in
    reviewer)    l="review · $1 #$2" ;;
    *)           l="$1 $kind" ;;
  esac
  _pane_label_cap "$l"
}

# After the pane exists and before the agent starts. A label is a nicety: a
# failed rename warns and the launch goes on.
pane_label_set() { # <pane> <label> [herdr-command...]
  local pane="$1" label="$2"; shift 2
  [ $# -gt 0 ] || set -- herdr
  "$@" pane rename "$pane" "$label" >/dev/null 2>&1 \
    || c_warn "could not label pane $pane '$label' - it starts unlabelled"
  return 0
}

# TABS TOO: herdr names a tab with a bare number, so a tab that holds one
# agent carries the same text as its pane. Not for a reviewer: its tab is
# shared and keeps "PR reviewer". Same rule as the pane: warn, go on.
tab_label_set() { # <pane> <label> [herdr-command...]
  local pane="$1" label="$2" tab; shift 2
  [ $# -gt 0 ] || set -- herdr
  tab="$("$@" pane get "$pane" 2>/dev/null | jq -r '.result.pane.tab_id // empty' 2>/dev/null || true)"
  if [ -z "$tab" ] || ! "$@" tab rename "$tab" "$label" >/dev/null 2>&1; then
    c_warn "could not label the tab of pane $pane '$label' - it keeps its number"
  fi
  return 0
}

# Where a role's body is written for a runtime that injects it from a file.
# A DECLARED product gets its own directory so two products' orchestrators
# never overwrite each other's role body; an implicit one keeps the original
# path so nothing about an existing workspace moves.
#
# The filename must keep ending in `role-orchestrator.md`: `cel gc` tells a
# long-lived agent from a stray one by that substring in the cmdline, and a
# renamed file would have the reaper collecting orchestrators.
_run_role_file() { # <wsdir> <tag> [product]
  local wsdir="$1" tag="$2" p="${3:-}"
  if [ -n "$p" ] && ws_product_declared "$wsdir" "$p"; then
    printf '%s' "$wsdir/.cel/products/$p/role-$tag.md"
  else
    printf '%s' "$wsdir/.cel/role-$tag.md"
  fi
}

# A PRODUCT LISTS A REPO (a launch's check). A product that lists no repos owns the repo of
# its name, as ws_product_repos reads it - the rule an implicit product has for its own repo.
_run_product_lists_repo() { # <wsdir> <product> <repo> -> 0 when <product> lists <repo>
  grep -qxF -- "$3" <<< "$(ws_product_repos "$1" "$2")"
}
# THE PRODUCT OF A REPO WHEN --product NAMES NONE (a launch, and the repo reviewer's ask): the
# declared product that lists it. Else the product of its name (ws_product_of_repo), which is
# the repo's only if that product lists the repo: an undeclared repo is its own implicit product,
# and a declared product that lists other repos does not own a repo of its name. Nothing otherwise.
_run_repo_product() { # <wsdir> <repo> -> the product, or nothing
  ws_product_of_repo "$1" "$2"
}

# KEEP THE MODEL THE LAUNCH NAMED: omp prewalk would swap to the box's `smol`
# model after the first write, and the session's model provenance would lie.
# Every omp launch goes through here; prepends --no-prewalk to AGENT_ARGS.
_run_keep_model_args() { # <runtime>
  [ "$1" != omp ] || AGENT_ARGS=(--no-prewalk "${AGENT_ARGS[@]}")
}

# THE WORKSPACE'S AND THE PRODUCT'S SCOPED SKILLS reach this launch and no
# other's (agents.yaml workspace_skills; the views lib/workspace.sh builds:
# ws_link_vendored_skills). A product's agents name the product's view, which
# holds the workspace's skills plus the product's own; everyone else names the
# workspace's. Ahead of every other arg, so claude's variadic --add-dir ends at
# the next flag. Nothing when none are linked; a launch that cannot scope the
# ones that are is REFUSED, never started without them.
_run_workspace_skills() { # <runtime> <wsdir> [product] [dry 0|1] [sandbox 1|""] -> AGENT_ARGS, LAUNCH_ENV_EXTRA
  local rt="$1" d s n names=() strategy path list="" p off offs sb="${5:-}"
  d="$(ws_launch_skills_dir "$2" "${3:-}")"
  for s in "$d"/skills/*/; do
    [ -f "$s/SKILL.md" ] || continue
    n="${s%/}"; names+=("${n##*/}")
  done
  # The skills this place switched off (docs/skills.md "Switching a skill off"). A list that is not a list of
  # skill names refuses the launch: nothing is started that would load what the owner switched off.
  off="$(ws_skills_off "$2" "${3:-}")" \
    || die "cel agent start: $2/workspace.yaml's skills_off is not a list of skill names - nothing was launched"
  offs=" ${off//$'\n'/ } "
  [ "${#names[@]}" -gt 0 ] || [ -n "$off" ] || return 0
  strategy="$(agent_workspace_skills "$rt" strategy)"
  path="$(agent_workspace_skills "$rt" path)"
  case "$path" in .|"") path="$d" ;; *) path="$d/$path" ;; esac
  case "$strategy" in
    flag) [ "${#names[@]}" -eq 0 ] || AGENT_ARGS=("$(agent_workspace_skills "$rt" flag)" "$path" "${AGENT_ARGS[@]}") ;;
    env) [ "${#names[@]}" -eq 0 ] || LAUNCH_ENV_EXTRA+=("$(agent_workspace_skills "$rt" env)=$(printf '%q' "$path")") ;;
    codex_config)
      # The resolved SKILL.md, as lib/link.sh writes the disabled entry: codex matches an entry by the
      # skill's resolved path. A switched-off skill is listed disabled, never enabled.
      for n in "${names[@]}"; do
        case "$offs" in *" $n "*) continue ;; esac
        p="$(readlink -f -- "$d/skills/$n/SKILL.md")"; p="${p//\\/\\\\}"; p="${p//\"/\\\"}"
        list+="${list:+,}{path=\"$p\",enabled=true}"
      done
      # a sandbox has no host folder for codex's skill paths: the switch is left out there, and says so
      if [ -n "$sb" ] && [ -n "$off" ]; then
        _run_sandbox_left_out "codex's skills.config entries that switch off $(printf '%s\n' "$off" | paste -sd, - | sed 's/,/, /g') (host paths)"
      else
        for n in $off; do
          p="$(_run_codex_skill_path "$d" "$n")" || continue
          list+="${list:+,}{path=\"$p\",enabled=false}"
        done
      fi
      [ -z "$list" ] || AGENT_ARGS=(-c "skills.config=[$list]" "${AGENT_ARGS[@]}") ;;
    # The role's agent file already lists them (_run_agent_args); proved here.
    agent_file)
      [ "${#names[@]}" -eq 0 ] || [ "${AGENT_FILE_SKILLS-}" = "${names[*]}" ] \
        || die "cel agent start: $rt's agent file does not carry this workspace's skills (${names[*]}) - nothing was launched" ;;
    *) [ "${#names[@]}" -eq 0 ] || die "cel agent start: runtime $rt cannot scope this workspace's skills (${names[*]}; agents.yaml workspace_skills) - nothing was launched" ;;
  esac
  _run_skills_off_args "$rt" "$2" "${3:-}" "${4:-0}" "$d" "$off" "${5:-}"
}

# codex's resolved SKILL.md for one skill, as its skills.config entry names it: the launch view's copy when the
# view holds the skill, else codex's own folder's link to it. Nothing when codex does not carry the skill.
_run_codex_skill_path() { # <view dir> <name> -> the resolved path, escaped for a TOML string
  local f p
  if [ -f "$1/skills/$2/SKILL.md" ]; then f="$1/skills/$2/SKILL.md"; else f="$(agent_skills_dir codex)/$2/SKILL.md"; fi
  [ -f "$f" ] || return 1
  p="$(readlink -f -- "$f")"; p="${p//\\/\\\\}"; p="${p//\"/\\\"}"
  printf '%s' "$p"
}

# THE SWITCH OFF, RUNTIME BY RUNTIME (docs/skills.md "Switching a skill off"). Each runtime that can leave one
# skill out of a launch gets it here, for this place's launch only:
#   claude    skillOverrides {name: "off"} in its --settings. claude reads only the last --settings it is
#             given, so the switch joins the one a launch carries (its hooks), or is the one when none is.
#   omp       skills.ignoredSkills in a --config overlay written for the place: omp leaves those names out.
#   opencode  a skill permission deny per name, in the config OPENCODE_CONFIG names (the launch view's skills
#             stay in it).
# codex is done in _run_workspace_skills, in its skills.config list. pi and agy have no switch for a skill they
# load: nothing is passed to them, and `cel skills list` says which runtimes keep loading a switched-off skill.
_run_skills_off_args() { # <runtime> <wsdir> <product> <dry 0|1> <view dir> <off names, one per line> [sandbox 1|""]
  local rt="$1" wsdir="$2" product="$3" dry="$4" view="$5" off="$6" sandbox="${7:-}" f names_json yaml json has e
  local -a kept=()
  [ -n "$off" ] || return 0
  names_json="$(printf '%s\n' "$off" | jq -Rsc 'split("\n") | map(select(length > 0))')"
  case "$rt" in
    claude) _run_claude_skill_overrides "$names_json" ;;
    omp)
      # a sandbox has no host folder for this overlay: the launch leaves the switch out and says so
      if [ -n "$sandbox" ]; then _run_sandbox_left_out "--config $(_run_skills_off_file "$wsdir" "$product" omp.yml) (skills.ignoredSkills: the switched-off skills)"; return 0; fi
      # omp's --config REPLACES skills.ignoredSkills of its own config, not merges with it (probed: a switch of
      # box-one in the overlay brought box-two, ignored in config.yml, back on). So the overlay carries the union
      # of omp's own list and this place's switch; a list the config cannot be read for refuses the launch.
      # the config the launch reads, as _run_subagent_overlay_args does (gateway_omp_dir); an empty or comment-only
      # file has no skills key, which is an empty list
      local omp_user="$(gateway_omp_dir)/config.yml" own='[]'
      if [ -f "$omp_user" ]; then
        own="$(yq -c '.skills.ignoredSkills // []' "$omp_user" 2>/dev/null)" \
          || die "cel agent start: $omp_user cannot be read for skills.ignoredSkills - nothing was launched"
        [ -n "$own" ] || own='[]'
        jq -e 'type == "array"' <<< "$own" >/dev/null \
          || die "cel agent start: $omp_user's skills.ignoredSkills is not a list - nothing was launched"
      fi
      names_json="$(jq -c --argjson own "$own" '(. + $own) | unique' <<< "$names_json")"
      f="$(_run_skills_off_file "$wsdir" "$product" omp.yml)"
      yaml="$(printf 'skills:\n  ignoredSkills:\n'; jq -r '.[] | "    - " + tojson' <<< "$names_json")"
      _run_skills_off_write "$dry" "$f" "$yaml"
      AGENT_ARGS=("--config=$f" "${AGENT_ARGS[@]}") ;;
    opencode)
      # a sandbox has no host config or host skills folder: the launch leaves the switch out and says so
      if [ -n "$sandbox" ]; then _run_sandbox_left_out "OPENCODE_CONFIG $(_run_skills_off_file "$wsdir" "$product" opencode.json) (its skill deny rules for the switched-off skills)"; return 0; fi
      f="$(_run_skills_off_file "$wsdir" "$product" opencode.json)"
      has=false; [ -d "$view/skills" ] && has=true
      json="$(jq -n --argjson n "$names_json" --arg s "$view/skills" --argjson has "$has" '
        (if $has then {skills: [$s]} else {} end)
        + {permissions: ($n | map({action: "skill", resource: ., effect: "deny"}))}')"
      _run_skills_off_write "$dry" "$f" "$json"
      for e in "${LAUNCH_ENV_EXTRA[@]+"${LAUNCH_ENV_EXTRA[@]}"}"; do
        case "$e" in OPENCODE_CONFIG=*) ;; *) kept+=("$e") ;; esac
      done
      LAUNCH_ENV_EXTRA=(${kept[@]+"${kept[@]}"} "OPENCODE_CONFIG=$(printf '%q' "$f")") ;;
  esac
}

# claude's skillOverrides, in the one --settings the launch carries (a sandbox strips the hooks' --settings, so
# then the switch is the only one).
_run_claude_skill_overrides() { # <names as a JSON array>
  local names_json="$1" i n=0 at=-1 overrides cur new
  for i in "${!AGENT_ARGS[@]}"; do
    if [ "${AGENT_ARGS[$i]}" = --settings ]; then n=$((n + 1)); at=$i; fi
  done
  [ "$n" -le 1 ] || die "cel agent start: claude's launch carries $n --settings flags, not one - nothing was launched"
  overrides="$(jq -nc --argjson n "$names_json" '$n | map({(.): "off"}) | add')"
  if [ "$n" = 1 ]; then
    cur="${AGENT_ARGS[$((at + 1))]}"
    new="$(jq -c --argjson o "$overrides" '. + {skillOverrides: ((.skillOverrides // {}) + $o)}' <<< "$cur")" \
      || die "cel agent start: claude's --settings is not JSON, so the skills switched off cannot go in it - nothing was launched"
    AGENT_ARGS[$((at + 1))]="$new"
  else
    AGENT_ARGS=(--settings "$(jq -nc --argjson o "$overrides" '{skillOverrides: $o}')" "${AGENT_ARGS[@]}")
  fi
}

# The per-place files a switch needs (omp's overlay, opencode's config) live under the state folder, one per
# place: ws.<ext> for a workspace, product-<p>.<ext> for a product. A dry run names them and writes none.
_run_skills_off_file() { # <wsdir> <product> <file name> -> the file
  local ws; ws="$(ws_name "$1")"
  local leaf="ws"; [ -z "$2" ] || leaf="product-$2"
  printf '%s/.local/state/cel/skills-off/%s/%s.%s' "$HOME" "${ws//[^A-Za-z0-9._-]/_}" "${leaf//[^A-Za-z0-9._-]/_}" "$3"
}
_run_skills_off_write() { # <dry 0|1> <file> <content>
  [ "$1" = 0 ] || return 0
  mkdir -p "$(dirname "$2")" || die "cel agent start: cannot make $(dirname "$2") - nothing was launched"
  local tmp; tmp="$(mktemp "$(dirname "$2")/.skills-off.XXXXXX")" \
    || die "cel agent start: cannot write the skills switch beside $2 - nothing was launched"
  printf '%s\n' "$3" > "$tmp" && chmod 600 "$tmp" && mv -f -- "$tmp" "$2" \
    || { rm -f -- "$tmp"; die "cel agent start: could not write $2 - nothing was launched"; }
}

# WAIT OUT A SPENT BUDGET: a pool-wide 429 asks for a retry longer than omp's
# default retry.maxDelayMs, so core and the orchestrators get a --config
# overlay that waits in-process. Workers do not: one asleep for hours holds a slot.
_run_retry_overlay_args() { # <runtime> <role>
  [ "$1" = omp ] || return 0
  case "$2" in core|orchestrator) ;; *) return 0 ;; esac
  AGENT_ARGS=("--config=$CEL_ROOT/core/omp-orchestrator.yml" "${AGENT_ARGS[@]}")
}

# THE SUBAGENTS OF AN OMP AGENT take their models from modelRoles in the box's
# omp config, which is box-wide. Once gateway pools apply the gateway serves a
# Claude id only as <pool>/<id>, so every omp launch names its subagents' roles
# in its own pool: a per-launch --config overlay, 0600, beside the agent's Rex
# receipt (_rex_subagent_overlay). Each Claude role becomes celgw/<pool>/<bare
# id> with its thinking suffix kept; every other role keeps the box's value
# (Codex is not pooled yet). omp deep-merges the overlay over the box's map, so
# a role it does not name keeps the box's value. Before apply nothing is written
# and no argument is added: the launch line is the one it was before pools.
# A launch whose pool does not resolve is refused by name, before a pane spawns.
_run_subagent_overlay_args() { # <runtime> <agent> <workspace|-> <model> <pool> <overflow> <where> <dry 0|1> [sandboxed 1]
  local rt="$1" agent="$2" ws="$3" model="$4" want="$5" over="$6" where="$7" dry="$8" sandboxed="${9:-}"
  [ "$rt" = omp ] || return 0
  # THE TASK CLASSES (cel subagents): the box's `subagents:` models for this workspace, each written
  # into the omp role that class maps to. They take the place of the box's own value for that role.
  declare -F subagent_models_for >/dev/null || . "${BASH_SOURCE[0]%/*}/subagents.sh"
  local classes class cmodel crole; classes="$(subagent_models_for "$ws")"
  local applied=0; gateway_pools_applied && applied=1
  if [ "$applied" = 0 ]; then
    # Before pools apply only the owner's class models are written, on omp's own route; with none
    # set, nothing is written and the launch line is the one it was before.
    [ "$(jq length <<<"$classes")" -gt 0 ] || return 0
    if [ -n "$sandboxed" ]; then
      printf "cel agent start --sandbox: the subagent models (%s) are not carried into a sandbox before gateway pools apply; subagents use the runtime's own models\n" "$(jq -r 'keys_unsorted | join(", ")' <<<"$classes")" >&2
      return 0
    fi
  fi
  # An omp agent's subagent roles are not carried into a sandbox: a sandbox has no
  # omp provider for a pool, and its model token names only --sandbox-models.
  [ -z "$sandboxed" ] || die "cel agent start --sandbox: $agent is an omp agent with pools applied, and its subagents' pool roles cannot be carried into a sandbox yet - nothing was made"
  local pool="" box="$(gateway_omp_dir)/config.yml" map="{}" role value base suffix bare roles="" file tmp models claude=() pair
  if [ "$applied" = 1 ]; then
    gateway_pool_for "$ws" "$model" "$want" "$over" "$where" \
      || die "cel agent start: the subagents of $agent need a pool: $GATEWAY_POOL_VETO - nothing was launched"
    pool="$GATEWAY_POOL"
  else
    pool=omp
  fi
  if [ "$applied" = 1 ] && [ -f "$box" ]; then
    map="$(yq -c '.modelRoles // {}' "$box" 2>/dev/null)" \
      && jq -e 'type == "object" and all(.[]; type == "string")' <<<"$map" >/dev/null \
      || die "cel agent start: $box: modelRoles must map each role to a model - nothing was launched"
  fi
  # Before apply the box's own roles are left alone: only the class models are written.
  [ "$applied" = 1 ] || map="{}"
  # a class model replaces the box's value for the role it maps to
  while IFS=$'\t' read -r class cmodel; do
    [ -n "$class" ] || continue
    crole="$(subagent_omp_role "$class")" || continue
    map="$(jq -c --arg r "$crole" --arg v "$cmodel" '. + {($r): $v}' <<<"$map")"
  done < <(jq -r 'to_entries[] | "\(.key)\t\(.value)"' <<<"$classes")
  [ "$(jq length <<<"$map")" -gt 0 ] || return 0
  # Only the Claude roles are pool-served: omp deep-merges the overlay, so a role
  # it does not name (the Codex ones) keeps the box's own model, unchanged.
  while IFS=$'\t' read -r role value; do
    bare="$(gateway_model_bare_id "${value%%:*}")"
    case "$bare" in claude-*) claude+=("$role"$'\t'"$value") ;; esac
  done < <(jq -r 'to_entries[] | "\(.key)\t\(.value)"' <<<"$map")
  # No Claude role: no overlay is written and the launch passes no --config.
  [ "${#claude[@]}" -gt 0 ] || return 0
  # Every Claude role the overlay names must be one the pool serves: a missing
  # one is refused here by name, not at the subagent's first call.
  models="$(_gateway_models_json_raw)" || { [ "$applied" = 0 ] && models='{"data":[]}' || die "cel agent start: the subagent roles of $agent: the gateway's models could not be read - nothing was launched"; }
  for pair in "${claude[@]}"; do
    IFS=$'\t' read -r role value <<<"$pair"
    base="${value%%:*}"; suffix=""
    [ "$base" = "$value" ] || suffix=":${value#*:}"
    bare="$(gateway_model_bare_id "$base")"
    [ "$applied" = 1 ] || { value="$GATEWAY_OMP_PROVIDER/omp/$bare$suffix"; roles+="  $role: $(jq -Rn --arg v "$value" '$v')"$'\n'; continue; }
    jq -e --arg m "$pool/$bare" '[.data[]? | select(.id == $m)] | length > 0' <<<"$models" >/dev/null 2>&1 \
      || die "cel agent start: the subagent role $role of $agent is $pool/$bare, which the gateway does not serve in pool $pool (cel gateway status) - nothing was launched"
    value="$GATEWAY_OMP_PROVIDER/$pool/$bare$suffix"
    roles+="  $role: $(jq -Rn --arg v "$value" '$v')"$'\n'
  done
  file="$(_rex_subagent_overlay "$(_rex_file "$agent")")"
  if [ "$dry" -eq 0 ]; then
    mkdir -p "$(dirname "$file")" || die "cel agent start: cannot make $(dirname "$file") - nothing was launched"
    tmp="$(mktemp "$(dirname "$file")/.subagents.XXXXXX")" \
      && printf 'modelRoles:\n%s' "$roles" > "$tmp" && chmod 600 "$tmp" && mv -f -- "$tmp" "$file" \
      || { rm -f -- "$tmp"; die "cel agent start: could not write $file - nothing was launched"; }
  fi
  AGENT_ARGS=("--config=$file" "${AGENT_ARGS[@]}")
}

# AN OMP AGENT'S SHELL IS INSIDE ITS OWN PROCESS, and a bare `bash` or `sh`
# runs there too: the script's memory is the agent's and never given back
# (0.6 to 3.3 GiB in two minutes on 2026-12-08; three agents killed). No omp
# setting moves the built-in shell out, so every role an omp runtime is
# handed - core, a product's agent, a lane, a lead, a reviewer, a team member -
# ends with the rule: this text is appended where the role is written
# (_run_agent_args), on omp only. The launch switches omp's built-in `timeout`
# off (_run_launch_env) and the guard refuses the bare words
# (lib/guard.sh guard_omp_own_process).
_run_omp_shell_brief() {
  cat <<'EOF'
## Your shell on omp: a heavy command runs as its own process

Your bash tool is a shell built into your own omp process. It runs a bare
`bash` or `sh` itself - first on a line, under `time`, `timeout`, `command`
or `env`, in `( )`, `$( )`, a pipe, or with `&`: no child process starts, the
memory the script uses is charged to you and never given back, and omp agents
have been killed for it. A program named by its path always starts a real
process. So:

- Type `/bin/bash script.sh` and `/bin/bash -c '...'` (`/bin/sh` likewise),
  never a bare `bash` or `sh`.
- Type `/usr/bin/timeout N <command>` and `/usr/bin/time <command>`, never a
  bare `timeout` or `time`.
- A gate, a doc or a role that says `bash tests/run.sh` or `timeout 60 x`
  means that command: you type it with the path (`/bin/bash tests/run.sh`).
- Send long output to a file (`> out.txt 2>&1`) and read the part you need.

The guard refuses a bare `timeout`, `time`, `bash` or `sh` at the start of a
command and names the path to type; the same words inside quoted text (a
message, a commit subject) are never read as a command. `source` and `eval`
still run in your process: keep them for small things.
EOF
}

# Fills the global AGENT_ARGS array per the runtime's role_injection strategy
# in agents.yaml. File writes are real side effects, so they are skipped on a dry
# run - only the herdr command line is ever a preview.
#
# AGENT_ROLE_FILE is set to the path the role travelled as, or emptied: the
# launch environment below carries it, and `cel gc` proves ownership with it.
_run_agent_args() { # <runtime> <tag> <body> <dry-run 0|1> <wsdir> [rolefile] [agent-name] [product]
  local rt="$1" tag="$2" body="$3" dry="$4" wsdir="$5" rolefile="${6:-}" agent="${7:-}" product="${8:-}" strategy
  [ "$rt" != omp ] || body="$body"$'\n\n'"$(_run_omp_shell_brief)"
  AGENT_ROLE_FILE=""
  strategy="$(agent_injection "$rt" strategy)"
  case "$strategy" in
    append_flag)
      AGENT_ARGS=("$(agent_injection "$rt" flag)" "$body")
      ;;
    append_flag_file)
      # herdr agent start types the launch line into a shell pane and refuses
      # any argument it cannot encode on one line (newlines, control chars),
      # so a multi-line role body travels as a file and only its path goes on
      # the command line.
      local file="${rolefile:-$wsdir/.cel/role-$tag.md}" temporary
      if [ "$dry" -eq 0 ]; then
        mkdir -p "$(dirname "$file")" || return 1
        temporary="$(mktemp "$(dirname "$file")/.role.XXXXXX")" || return 1
        if ! printf '%s\n' "$body" > "$temporary" || ! mv -f -- "$temporary" "$file"; then
          rm -f -- "$temporary"; return 1
        fi
      fi
      AGENT_ARGS=("$(agent_injection "$rt" flag)" "$file")
      AGENT_ROLE_FILE="$file"
      ;;
    prompt_arg)
      c_warn "runtime $rt injects the role as a prompt argument - it may not survive compaction"
      AGENT_ARGS=("$body")
      ;;
    agent_file)
      if [ "$rt" = opencode ]; then
        [ "${PROFILE_VIA:-}" = gateway ] || die 'cel agent start: OpenCode requires the prepared scoped gateway configuration'
        local scoped="${rolefile:-$wsdir/.cel/opencode/role-$tag.md}"
        opencode_agent_args "$tag" "$body" "$dry" "$scoped" "${scoped%.md}.opencode.json" \
          || die 'cel agent start: scoped OpenCode role/config is not prepared'
        return 0
      fi
      # agy: one agent file per agent name, carrying the scoped skills too.
      if [ "$rt" = agy ]; then
        agy_agent_args "${agent:-$tag}" "$body" "$dry" "$wsdir" "$product" || die 'cel agent start: could not write the agy agent file'
        return 0
      fi
      local dir file
      dir="$(expand "$(agent_injection "$rt" dir)")"
      file="$dir/cel-$tag.md"
      if [ "$dry" -eq 0 ]; then
        mkdir -p "$dir"
        { printf -- '---\ndescription: celestial plane %s (materialised by cel agent start)\n---\n' "$tag"
          printf '%s\n' "$body"; } > "$file"
      fi
      AGENT_ARGS=(--agent "cel-$tag")
      AGENT_ROLE_FILE="$file"
      ;;
    *)
      die "cel agent start: runtime '$rt' has no known role_injection strategy"
      ;;
  esac
}

# Prepend the runtime's inbox hook (agents.yaml inbox_hook) to AGENT_ARGS, if
# it has one, so every role launched gets the same delivery - except in a
# sandbox, where cel-agent carries the mail (_run_sandbox_left_out).
_run_inbox_hook_args() { # <runtime> [sandbox provider]  (mutates caller's AGENT_ARGS)
  local hflag hfile
  hflag="$(agent_inbox_hook "$1" flag)"; hfile="$(agent_inbox_hook "$1" file)"
  if [ -n "$hflag" ] && [ -n "$hfile" ]; then
    if [ -n "${2:-}" ]; then _run_sandbox_left_out "$hflag $CEL_ROOT/$hfile"; return 0; fi
    AGENT_ARGS=("$hflag" "$CEL_ROOT/$hfile" "${AGENT_ARGS[@]}")
  fi
}

# A HELPER STARTS CLEAN. A reviewer or team member inherits its pane's shell
# (the caller's environment, plus the workspace's env and env.local that the
# shell or a Rex launch script loads), and a reviewer pane once ran with the
# owner's CLOUDFLARE_API_TOKEN in it for a debug trace to print. So their
# launch line ends in a scrub, run in the pane after every K=V word and
# before the runtime: each inherited variable whose NAME looks like a
# credential is unset, except the names this launch line sets itself (the
# gateway key and session id when gateway-routed, the workspace account's
# GH_TOKEN, the role marks) and LAUNCH_ENV_KEEP (the provider key a direct
# profile authenticates with - _run_provider_key_env). Values never pass
# through the scrub: its argv holds names only. Matched case-insensitively.
# Product agents and core are not scrubbed (docs/architecture.md, "Launch
# environment by role").
_RUN_SECRET_NAMES='*_TOKEN|*_TOKENS|*_API_KEY|*_KEY|*_KEYS|*_SECRET|*_SECRETS|*_PASSWORD|*_PASSWD|*_PASS|*_CREDENTIAL|*_CREDENTIALS|*_PAT|*_DSN|DATABASE_URL|*_DATABASE_URL|AWS_*|CLOUDFLARE_*|CF_API_*|OPENROUTER_*'
#
# --private (a reviewer's): the runtime also starts under umask 077, so what
# it creates - Pi's native session and task metadata, a QA agent's
# screenshots - is 0600/0700 whatever the box's umask. retire.mjs refuses
# group-writable evidence; under umask 002 every Pi session was 0664.
_run_launch_scrub() { # [--private] <keep-name...> -> ` bash -c '<scrub>' cel-launch-clean '<keep>'` for the end of an env prefix
  local n keep="" private=""
  [ "${1:-}" != --private ] || { private='umask 077; '; shift; }
  for n in "$@"; do
    [[ "$n" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && keep="$keep $n"
  done
  # No single quote inside: the whole program is one single-quoted word in the
  # pane, whatever its shell.
  printf "bash -c '%sk=\" \$1 \"; shift; for n in \$(compgen -e); do case \$k in *\" \$n \"*) continue ;; esac; shopt -s nocasematch; case \$n in %s) unset \"\$n\" ;; esac; shopt -u nocasematch; done; exec \"\$@\"' cel-launch-clean '%s'" \
    "$private" "$_RUN_SECRET_NAMES" "${keep# }"
}

# A REVIEWER'S GIT IS PINNED AT LAUNCH. The guard (lib/guard.sh
# _guard_reviewer_git) reads the words of a git command; git also reads its
# environment and every repository config it finds. So, after the scrub, a
# reviewer's runtime starts without the variables that name a program, a
# repository or config (env -u: git takes an empty GIT_EXTERNAL_DIFF as a
# program to run), with cat as its pager, and with config in the environment
# (GIT_CONFIG_COUNT - command-line scope, above any repository's own):
# safe.bareRepository=explicit, so a bare-repository-shaped directory a PR
# commits is never discovered from the cwd and its config never read;
# core.fsmonitor=false; core.pager=cat. diff.external is not set: an empty
# value is a program named "" and breaks every git diff, and the only config
# a reviewer's git can read is its own checkout's and the owner's.
_RUN_REVIEWER_GIT_UNSET='GIT_EXTERNAL_DIFF GIT_SSH GIT_SSH_COMMAND GIT_PROXY_COMMAND GIT_EXEC_PATH GIT_DIR GIT_WORK_TREE GIT_NAMESPACE GIT_CONFIG_PARAMETERS GIT_CONFIG'
_run_reviewer_git_env() { # -> `env -u ... K=V ...` for the end of a reviewer's prefix
  local n out=env
  for n in $_RUN_REVIEWER_GIT_UNSET; do out="$out -u $n"; done
  printf '%s GIT_PAGER=cat PAGER=cat GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=explicit GIT_CONFIG_KEY_1=core.fsmonitor GIT_CONFIG_VALUE_1=false GIT_CONFIG_KEY_2=core.pager GIT_CONFIG_VALUE_2=cat' "$out"
}

# A REVIEWER BUILDS OUTSIDE ITS CHECKOUT. A `cargo test` in a checkout left
# 1.4G of rust/target there, past what retirement inventories
# (tools/reviewers/retire.mjs), and every review of the repo rebuilt it from
# nothing. So every reviewer launch, Herdr or Rex, sets CARGO_TARGET_DIR to one
# folder per repo that its reviewers share. Cargo locks a target dir while it
# builds, so two reviewers at once wait for each other rather than collide.
# It is not ~/.cache/cel/target, the runtime's own build cache that `cel gc`
# prunes (lib/rt.sh rt_gc_target). `cel gc` removes this folder only once its
# repo has no open review and it is a day untouched (rust/crates/cel-gc/src/caches.rs).
# ONE FOLDER, ONE PR'S CRATES AT A TIME. Cargo would take a crate another PR's
# checkout compiled there as this one's whenever this checkout's files are
# older, so a reviewer's `cargo` is the plane's tools/reviewers/bin/cargo,
# first on its PATH (_run_launch_path_lead): it runs the real one through
# rt_cargo (lib/rt.sh), which recompiles the workspace's crates when another
# checkout or commit built there last. A folder per PR would build every
# review's dependencies from nothing again and leave one unswept folder per PR.
_run_reviewer_cargo_target() { # <repo>
  printf '%s/cel/target-review-%s' "${XDG_CACHE_HOME:-$HOME/.cache}" "$1"
}

# THE AGENT'S PATH IS THE PLANE'S, whoever launched it. An agent runs `cel`
# and the tools in ~/.local/bin by bare name. A login shell finds them because
# the owner's rc evaluates `cel shellenv`; a launch gets its caller's PATH
# instead (a Rex launch script exports it, a Herdr pane has its own shell's),
# and the steward is a systemd user unit whose shell never reads that rc. On
# 2026-11-16 it resumed every Rex agent after the managed upgrade without
# $CEL_ROOT/bin: `cel: command not found` in all of them. So every launch line
# (_run_launch_env) runs this step after its K=V words: in the pane or the Rex
# script, where the runtime starts, it builds the PATH as
#   $CEL_ROOT/bin, its Linear skill bin   leading: `cel` must be the plane's
#                                         (a reviewer's: tools/reviewers/bin
#                                         first, for its `cargo`, and rustup's
#                                         ${CARGO_HOME:-~/.cargo}/bin last, for
#                                         the real one - a launch's PATH need
#                                         not hold it)
#   the PATH the runtime would otherwise have had, in its own order
#   mise shims, ~/.local/bin              appended, only when absent
# each directory once (its first place), and execs the rest of the line under
# it. The caller's own directories keep their precedence: a pinned toolchain,
# a workspace's PATH or a test's fake stays ahead of ~/.local/bin, which holds
# runtimes (claude, omp, herdr) the line names bare. Nothing else of the
# caller's environment is taken or dropped. No single quote inside: the
# program is one single-quoted word in the pane. A CEL_ROOT or HOME holding a
# ':' is not supported (PATH cannot hold one either); spaces are.
_run_launch_path_lead() { # [role]
  [ "${1:-}" != reviewer ] || printf '%s/tools/reviewers/bin:' "$CEL_ROOT"
  printf '%s/bin:%s/core/skills/linear/bin' "$CEL_ROOT" "$CEL_ROOT"
  [ "${1:-}" != reviewer ] || printf ':%s/bin' "$(rust_cargo_home)"
}
_run_launch_path_tail() {
  [ ! -d "$HOME/.local/share/mise/shims" ] || printf '%s/.local/share/mise/shims:' "$HOME"
  printf '%s/.local/bin' "$HOME"
}
_run_launch_path() { # [role] -> `/bin/bash -c '<build>' cel-launch-path <lead> <tail>` for an env prefix
  printf "/bin/bash -c 'set -f; IFS=:; p=; for d in \$1 \$PATH \$2; do [ -n \"\$d\" ] || continue; case :\$p: in *:\"\$d\":*) ;; *) p=\$p\${p:+:}\$d ;; esac; done; export PATH=\"\$p\"; shift 2; exec \"\$@\"' cel-launch-path %q %q" \
    "$(_run_launch_path_lead "${1:-}")" "$(_run_launch_path_tail)"
}

# The one credential a direct (non-gateway) profile authenticates with: its
# model's provider `key_env` (agents.yaml providers). Nothing for a gateway
# route, a provider signed in through its CLI, or a model naming no provider
# (the runtime's own sign-in decides).
_run_provider_key_env() { # <model> <via> -> KEY_ENV name, or nothing
  [ "$2" != gateway ] || return 0
  local prov; prov="$(profile_provider "$1")"
  [ -n "$prov" ] || return 0
  [ "$(provider_get "$prov" auth)" != cli ] || return 0
  provider_get "$prov" key_env
}

# THE LAUNCHER MARKS ITS CHILDREN in /proc/<pid>/environ, fixed at exec, which
# `cel gc` reads to prove ownership (pi rewrites its argv). As an `env K=V ...`
# prefix, not an `export`: an export would outlive the agent in the pane's shell.
# A reviewer's or member's prefix ends in the scrub above (_run_launch_scrub).
_run_launch_env() { # <role> <wsdir> [rolefile] [inbox-me] [runtime] -> `env K=V K=V K=V `
  local role="$1" wsdir="$2" file="${3:-}" me="${4:-}" runtime="${5:-}" out
  printf -v out 'env CEL_ROLE=%q CEL_WORKSPACE=%q' "$role" "$wsdir"
  # THE AGENT ROOT IS PINNED, never inherited. pi and omp both read
  # PI_CODING_AGENT_DIR, so whichever value the pane's shell happens to carry
  # would otherwise decide where a harness keeps its sessions, and omp renames
  # pi's. The resolved root of THIS runtime is the only value either gets.
  # OMP'S OWN DEFAULT ROOT IS NOT EXPORTED. A value in omp's environment is in
  # every child it starts - its bash tool, MCP servers, the inbox watcher - so a
  # `pi` or `rea setup --client pi` run from core's shell took omp's root for
  # pi's. omp needs none for ~/.omp/agent, its own default: an inherited value
  # is removed after the PATH step (`env -u`), so neither omp nor its children
  # carry one. Only a custom CEL_OMP_AGENT_DIR (omp has no flag for it) is
  # still pinned by value, and its children inherit that root.
  # NOR IS PI'S (b229). omp started from a pi agent's shell took pi's root from
  # it and renamed 1,852 of pi's session folders under live agents (2026-12-22).
  # CEL_PI_ROOT, which neither harness reads, says which root the agent was
  # given (tools/reviewers/retire.mjs proves a reviewer's session by it).
  local root_unset=""
  case "$runtime" in
    pi)  printf -v out '%s CEL_PI_ROOT=%q' "$out" "$(gateway_pi_dir)"
         if [ "$(gateway_pi_dir)" = "$HOME/.pi/agent" ]; then root_unset=" env -u PI_CODING_AGENT_DIR"
         else printf -v out '%s PI_CODING_AGENT_DIR=%q' "$out" "$(gateway_pi_dir)"; fi ;;
    # ITS BUILT-IN `timeout` IS OFF: omp reads PI_DISABLE_TIMEOUT_BUILTIN once,
    # from the environment it starts with (no config key sets it), and with
    # it `timeout N bash x` starts the real timeout and a real bash instead of
    # running the script inside the agent (_run_omp_shell_brief).
    omp) printf -v out '%s PI_DISABLE_TIMEOUT_BUILTIN=1' "$out"
         if [ "$(gateway_omp_dir)" = "$HOME/.omp/agent" ]; then root_unset=" env -u PI_CODING_AGENT_DIR"
         else printf -v out '%s PI_CODING_AGENT_DIR=%q' "$out" "$(gateway_omp_dir)"; fi ;;
  esac
  # Gateway credentials and the per-agent session key (_run_profile_gateway_setup
  # fills GATEWAY_ENV in the caller): the same launch-scoped K=V words, so they
  # exist only in the launched process and never in the pane's shell.
  local gw sets=""
  for gw in ${GATEWAY_ENV[@]+"${GATEWAY_ENV[@]}"} ${LAUNCH_ENV_EXTRA[@]+"${LAUNCH_ENV_EXTRA[@]}"}; do
    out="$out $gw"; sets="$sets ${gw%%=*}"
  done
  # WHOSE MAILBOX: `cel inbox` derives the reader from cwd, which an agent can
  # leave; core and orchestrators carry their identity from the launch instead.
  [ -z "$me" ] || printf -v out '%s CEL_INBOX_ME=%q CEL_INBOX_WS=%q' "$out" "$me" "$(ws_name "$wsdir")"
  # A runtime whose role is injected as a prompt argument has no file to name;
  # the other two still say whose the process is.
  [ -z "$file" ] || printf -v out '%s CEL_ROLE_FILE=%q' "$out" "$file"
  # ...and, for a workspace with `github.user`, the account it acts as: the
  # token is a substitution the PANE evaluates (lib/workspace.sh), never a value.
  # The guard goes AHEAD of `env`, so the agent's start is chained on it.
  local ghw="" ghg=""
  if [ -f "$wsdir/workspace.yaml" ]; then
    ghw="$(ws_github_env_word "$wsdir")"; ghg="$(ws_github_launch_guard "$wsdir")"
  fi
  [ -z "$ghw" ] || { out="$ghg$out $ghw"; sets="$sets ${ghw%%=*}"; }
  local oc_cmd=""
  if [ "$runtime" = opencode ] && [ -n "${CEL_OPENCODE_CONFIG_FILE:-}" ]; then
    out="$(opencode_launch_guard "$CEL_OPENCODE_CONFIG_FILE")$out $(opencode_launch_env)"
    [ "${session_backend:-herdr}" = rex ] || oc_cmd="$(opencode_launch_command)"
  fi
  out="$out $(_run_launch_path "$role")$root_unset"
  case "$role" in
    reviewer)
      # shellcheck disable=SC2086  # $sets is a word list on purpose
      out="$out $(_run_launch_scrub --private $sets ${LAUNCH_ENV_KEEP[@]+"${LAUNCH_ENV_KEEP[@]}"})" ;;
    member)
      # shellcheck disable=SC2086  # $sets is a word list on purpose
      out="$out $(_run_launch_scrub $sets ${LAUNCH_ENV_KEEP[@]+"${LAUNCH_ENV_KEEP[@]}"})" ;;
  esac
  [ "$role" != reviewer ] || out="$out $(_run_reviewer_git_env)"
  [ -z "$oc_cmd" ] || out="$out $oc_cmd"
  printf '%s ' "$out"
}

# THE PANE PROBES AND THE LAUNCH'S TYPING CALL HERDR THROUGH _RUN_HERDR, which a
# test points at a program. Under the suite a program there is judged by
# cel_suite_fence like every agent host (a test's own fake passes; the box's herdr
# is refused, recorded and failing the test). A shell function is a test's fake, as
# _run_agent_start below takes one. A refused call returns 97.
_run_herdr() { # <herdr args...> -> herdr's status
  local h="${_RUN_HERDR:-herdr}"
  if ! declare -F "$h" >/dev/null; then cel_suite_fence "$h" || return 97; fi
  "$h" "$@"
}

# WHEN IS A PANE SAFE TO TYPE INTO. `herdr agent start` needs an "available
# shell": the pane's interactive shell owns the foreground. A fresh pane is still
# reading its rc files, and text typed then is never submitted. So nothing is
# typed until CEL_PANE_READY_STABLE consecutive probes inside CEL_PANE_READY_MS
# see no agent, the same terminal and shell, and a foreground of the shell alone
# (its process group, no other process). A terminal or shell that changes under
# us is somebody else's pane now: refuse, never wait it out.
# Probe output is one line: "<terminal_id>:<shell_pid>\t<verdict>", verdict one of
# ready | agent | busy | unavailable. Pane text is never read.
_run_pane_probe() { # <pane>
  local pane="$1" g p
  g="$(_run_herdr pane get "$pane" 2>/dev/null)" && p="$(_run_herdr pane process-info --pane "$pane" 2>/dev/null)" \
    || { printf ':\tunavailable\n'; return 0; }
  printf '%s\n%s\n' "$g" "$p" | jq -rs --arg pane "$pane" '
    (.[0].result.pane // {}) as $g | (.[1].result.process_info // {}) as $p
    | (($g.terminal_id // "") + ":" + (($p.shell_pid // "") | tostring)) as $id
    | (if ($g.pane_id // "") != $pane or ($p.pane_id // "") != $pane
          or ($g.terminal_id // "") == "" or ($p.shell_pid | type) != "number"
          or ($p.foreground_process_group_id | type) != "number"
          or (($p.foreground_processes // []) | length) == 0 then "unavailable"
       elif ($g.agent // null) != null then "agent"
       elif $p.foreground_process_group_id != $p.shell_pid
            or any($p.foreground_processes[]; .pid != $p.shell_pid) then "busy"
       else "ready" end) as $v
    | $id + "\t" + $v' 2>/dev/null || printf ':\tunavailable\n'
}

_run_ms_sleep() { local ms="$1" s; printf -v s '%d.%03d' $((ms / 1000)) $((ms % 1000)); sleep "$s"; }

_RUN_PANE_IDENT=""
_run_pane_await_shell() { # <pane> [expected-ident]: returns only for a stable ready shell, else dies
  local pane="$1" total="${CEL_PANE_READY_MS:-30000}" poll="${CEL_PANE_READY_POLL_MS:-250}"
  local need="${CEL_PANE_READY_STABLE:-3}" t0 out ident verdict base="${2:-}" streak=0 why=unavailable
  t0=$((${EPOCHREALTIME/./} / 1000))
  while :; do
    out="$(_run_pane_probe "$pane")"; ident="${out%%$'\t'*}"; verdict="${out#*$'\t'}"
    case "$verdict" in
      ready|agent|busy)
        if [ -z "$base" ]; then base="$ident"
        elif [ "$ident" != "$base" ]; then
          die "cel agent start: pane $pane changed owner while waiting for its shell (terminal or shell replaced) - nothing was typed and no agent was started; check the pane and re-run"
        fi ;;
    esac
    if [ "$verdict" = ready ]; then
      streak=$((streak + 1))
      if [ "$streak" -ge "$need" ]; then _RUN_PANE_IDENT="$base"; return 0; fi
    else
      streak=0; why="$verdict"
    fi
    if [ $(( ${EPOCHREALTIME/./} / 1000 - t0 )) -ge "$total" ]; then
      case "$why" in
        agent) why="an agent already runs in it" ;;
        busy)  why="a command other than the shell holds its foreground" ;;
        *)     why="herdr did not report its terminal and process state" ;;
      esac
      die "cel agent start: pane $pane shell does not own the foreground after $((total / 1000))s ($why) - nothing was typed, no agent was started, no launch was recorded. Re-run once the pane is idle"
    fi
    _run_ms_sleep "$poll"
  done
}

# Gateway credentials and role markers share one typed shell prefix;
# `pane run` executes in a child context, so its exports disappear before
# agent start. The prefix is staged only into a pane proven to be an available
# shell, and the pane is re-checked afterwards: anything that moved while the
# text was going in leaves it UNSUBMITTED and fails the launch. Ordinary role
# marks stay best effort when herdr refuses the text itself; gateway
# credentials are required.
_RUN_STAGED=0
_run_mark_launch() { # <pane> <env-prefix> [required]
  local pane="$1" prefix="$2" required="${3:-0}" out
  _RUN_STAGED=0
  [ -n "$pane" ] && [ -n "$prefix" ] || return 0
  _run_pane_await_shell "$pane"
  local ident="$_RUN_PANE_IDENT"
  if ! _run_herdr pane send-text "$pane" "$prefix" >/dev/null 2>&1; then
    [ "$required" != 1 ] || die "cel agent start: could not stage gateway credentials in pane $pane"
    c_warn "could not mark $pane with its role environment - cel gc will not recognise it"
    return 0
  fi
  _RUN_STAGED=1
  _run_pane_recheck "$pane" "$ident"
}

_run_pane_recheck() { # <pane> <ident>: the pane is still the same ready shell after typing
  [ "$(_run_pane_probe "$1")" = "$2"$'\t'ready ] && return 0
  die "cel agent start: pane $1 changed after the launch line was typed into it - no agent was started and nothing was submitted or retried. The typed text (contents withheld) is still pending at that pane's prompt: close the pane, or clear its line yourself"
}

# One agent start, never retried. A failure after the prefix was staged must
# not look like a launch: say where the unsubmitted text is and stop - no Enter,
# no second attempt, no clearing of input that may by now be somebody else's.
_run_agent_start() { # <pane> <name> <kind> <agent-args...>
  local pane="$1" name="$2" kind="$3" out; shift 3
  # Under the suite only a fake herdr starts an agent (cel_suite_fence); a
  # function is one unless a spawn prefix makes the call an exec.
  if [ -n "${_RUN_AGENT_SPAWN:-}" ] || ! declare -F "${_RUN_HERDR:-herdr}" >/dev/null; then
    cel_suite_fence "${_RUN_HERDR:-herdr}" || die "cel agent start: refused to start $name - the test suite's fence (lib/common.sh cel_suite_fence)"
  fi
  if out="$(${_RUN_AGENT_SPAWN:-} "${_RUN_HERDR:-herdr}" agent start "$name" --kind "$kind" --pane "$pane" -- "$@" 2>&1)"; then
    [ -n "${_RUN_AGENT_QUIET:-}" ] || printf '%s\n' "$out"
    return 0
  fi
  out="$(printf '%s' "$out" | head -1 | cut -c1-200 | sed -E 's/(OMP_GATEWAY_TOKEN|CEL_SESSION_ID)=[^ ]*/\1=****/g')"
  if [ "$_RUN_STAGED" -eq 1 ]; then
    die "cel agent start: herdr could not start $name in pane $pane (${out:-no detail}) - NOT retried, nothing recorded. The launch line (contents withheld) was typed into that pane but never submitted; it is still pending at the prompt. Close the pane or clear its line, then re-run"
  fi
  die "cel agent start: herdr could not start $name in pane $pane (${out:-no detail}) - not retried, nothing recorded"
}

# Reviewer and team-member panes live in the CALLER's herdr view (the product
# agent runs `cel agent start reviewer` / `cel team add` from its own pane), in tabs
# with one label per kind: "PR reviewer", or "team <feature>" - one per
# feature. Panes are smart-sized: each new pane splits the tab's current
# largest pane along its longer visual edge. Six panes fill a tab; the seventh
# opens a fresh tab with the same label and the count restarts. No new
# workspace: the pane opens in <cwd>, the agent's own directory.
_RUN_REVIEW_TAB_CAP=6
_run_tab_pane() { # <tab-label> <cwd> <who: reviewer|member> -> pane id
  local label="$1" cwd="$2" who="$3" ws="${HERDR_WORKSPACE_ID:-}" tab pane resp n first
  [ -n "$ws" ] || die "cel agent start $who: not inside a herdr pane (no HERDR_WORKSPACE_ID)"
  # newest tab with the label: earlier ones are already full
  tab="$(herdr tab list --workspace "$ws" \
         | jq -r --arg l "$label" '.result.tabs[] | select(.label == $l) | .tab_id' | tail -1)"
  n=0
  if [ -n "$tab" ]; then
    read -r n first < <(herdr pane list --workspace "$ws" \
      | jq -r --arg t "$tab" '[.result.panes[] | select(.tab_id == $t)]
                              | "\(length) \(.[0].pane_id // "")"')
  fi
  if [ -z "$tab" ] || [ "$n" -ge "$_RUN_REVIEW_TAB_CAP" ]; then
    resp="$(herdr tab create --workspace "$ws" --label "$label" --cwd "$cwd" --no-focus)" \
      || die "cel agent start $who: tab create failed"
    pane="$(printf '%s' "$resp" | jq -r '.result.root_pane.pane_id // empty')"
  else
    # Largest pane by area gets the split, along its longer visual edge - a
    # terminal cell is roughly twice as tall as it is wide, hence the 2x.
    local target dir
    read -r target dir < <(herdr pane layout --pane "$first" \
      | jq -r '.result.layout.panes | max_by(.rect.width * .rect.height)
               | "\(.pane_id) \(if .rect.width >= 2 * .rect.height then "right" else "down" end)"')
    [ -n "$target" ] || die "cel agent start $who: could not read the $label tab layout"
    resp="$(herdr pane split --pane "$target" --direction "$dir" --cwd "$cwd" --no-focus)" \
      || die "cel agent start $who: pane split failed"
    pane="$(printf '%s' "$resp" | jq -r '.result.pane.pane_id // empty')"
  fi
  [ -n "$pane" ] || die "cel agent start $who: no pane id in herdr response"
  printf '%s' "$pane"
}

# THE TREE A REVIEWER READS is a checkout of its own, DETACHED at the PR's head:
# the orchestrator's checkout has no relationship to the PR and drifts. A linked
# worktree of the orchestrator's clone costs a fetch, not a clone; detached, it
# has no branch to push.
_run_review_dir() { printf '%s' "${CEL_REVIEW_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/cel/reviews}"; }

# <ws>/.cel/reviews/pr-<n>: created 0700 (and .cel/reviews with it) whatever the
# umask; what an earlier launch left group-writable there is tightened when it
# is this user's and not a symlink (tools/reviewers/private-evidence.mjs, which
# says what it changed on stderr). The role files in it are mktemp's, 0600.
_run_review_evidence_dir() { # <wsdir> <pr>
  mkdir -p -- "$1/.cel" && (umask 077 && mkdir -p -- "$1/.cel/reviews/pr-$2") \
    || die "cel agent start reviewer: could not create $1/.cel/reviews/pr-$2"
  node "$CEL_ROOT/tools/reviewers/private-evidence.mjs" launch "$1" "$2" \
    || c_warn "could not check the permissions of $1/.cel/reviews/pr-$2 - a reviewer whose evidence a group can write cannot be retired"
}

# An extra agent (--focus, --qa) has a checkout of its own beside the plain
# reviewer's: <repo>-pr-<n>-<kind>-<focus>, the slot its alias ends in.
reviewer_checkout_path() { # <repo> <pr> [focus] [kind]
  printf '%s/%s-pr-%s%s' "$(_run_review_dir)" "$1" "$2" "${3:+-${4:-review}-$3}"
}

# What the repo's forge says this PR is, asked once at launch: the head we
# are about to check out and the base branch the diff is against. Both
# travel into the brief, because a review whose "main" is a directory is not
# a review. GitHub or Forgejo alike (lib/forge.sh), as the workspace's own
# account there; the forge's reason for a refusal goes to stderr.
_run_reviewer_pr_facts() { # <wsdir> <repo> <pr> -> head<TAB>base
  local out
  out="$(forge_pr_view "$1" "$2" "$3")" || return 1
  printf '%s' "$out" | jq -re 'if (.head_sha | type) == "string" and .head_sha != "" then [.head_sha, (.base_ref // "")] | @tsv else error("no head") end' 2>/dev/null
}

# THE KEPT CHECKOUT OF A DELIBERATE RETIREMENT. `cel agent stop reviewer --open-pr` keeps the checkout
# of an idle reviewer whose PR is still open, uncommitted files included, and its retirement proof names
# that checkout: the review's own path, or a round checkout beside it (<path>.round.*). A fresh start for
# the PR starts its reviewer in that same worktree (no other round is cut beside it) while it is still a git
# worktree; with several on record, in the one kept last.
_run_reviewer_kept_checkout() { # <repo> <pr> <focus> <kind> -> the checkout a deliberate retirement kept, or 1
  local base path proofs p
  base="$(reviewer_checkout_path "$1" "$2" "$3" "$4")"
  proofs="$(_rex_state)/retirements"
  [ -d "$proofs" ] || return 1
  while IFS=$'\t' read -r _ path; do
    [ -d "$path" ] && [ ! -L "$path" ] && git -C "$path" rev-parse --git-dir >/dev/null 2>&1 || continue
    printf '%s' "$path"
    return 0
  done < <(grep -lE '"openPr": ?true' "$proofs"/*.retired.json 2>/dev/null | while IFS= read -r p; do
    jq -r --arg c "$base" --arg r "$1" --argjson n "$2" \
      'select(.openPr == true and .repo == $r and .pr == $n and (.checkout | type == "string")
        and (.checkout == $c or ((.checkout | startswith($c + ".round.")) and (.checkout | ltrimstr($c + ".round.") | test("^[A-Za-z0-9]+$")))))
        | [.at, .checkout] | @tsv' "$p" 2>/dev/null
  done | sort -r)
  return 1
}

# A kept checkout is at the head its last reviewer read. With nothing uncommitted in it, it moves to the
# PR's head now, as a new checkout would be cut there. With files in it nothing moves: they are the earlier
# reviewer's, and the brief says which commit it is at.
_run_reviewer_kept_sync() { # <checkout> <pr> <head>
  local dirty
  dirty="$(git -C "$1" status --porcelain 2>/dev/null)" && [ -z "$dirty" ] || return 0
  [ "$(git -C "$1" rev-parse HEAD 2>/dev/null)" != "$3" ] || return 0
  git -C "$1" fetch -q origin "pull/$2/head" 2>/dev/null || true
  git -C "$1" switch -q --detach "$3" 2>/dev/null || true
}

# What a reviewer started in a kept checkout is told of it: the commit it is really at, and its files.
_run_reviewer_kept_brief() { # <checkout> <head>
  local at dirty
  at="$(git -C "$1" rev-parse HEAD 2>/dev/null)" || at="an unreadable commit"
  dirty="$(git -C "$1" status --porcelain 2>/dev/null | head -n 20)"
  [ "$at" != "$2" ] || [ -n "$dirty" ] || return 0
  printf '\n## This checkout was kept from an earlier review\n'
  [ "$at" = "$2" ] || printf 'It is at `%s`, NOT at the head named above (`%s`): move it with `cel review sync` before you review.\n' "$at" "$2"
  [ -z "$dirty" ] || printf 'It holds the earlier reviewer'\''s uncommitted files, which `cel review sync` will not move over:\n```\n%s\n```\nThey are not part of the pull request. Copy any you need to a folder outside the checkout before you remove them from it.\n' "$dirty"
}

# THE EARLIER VERDICTS OF A PULL REQUEST, told to a reviewer that starts again in its kept checkout: each
# verdict on record for the PR (its own key and any extra reviewer's) with its head, its reviewer and when.
# Nothing is printed when none is on record.
_run_reviewer_earlier_verdicts() { # <wsdir> <repo> <pr>
  local f="$1/.cel/solo-reviews.json" lines
  [ -f "$f" ] || return 0
  lines="$(jq -r --arg k "$2#$3" '[to_entries[] | select(.key == $k or (.key | startswith($k + "/")))
    | .value | select(type == "object")
    | "- \(.verdict // "unrecorded") on \((.head // "?")[0:12]), by \(.by // "?") at \(.at // "?")\(if (.note // "") == "" then "" else ": " + .note end)"] | .[]' "$f" 2>/dev/null)" || return 0
  [ -n "$lines" ] || return 0
  printf '\n## Earlier verdicts on this PR\nThis PR was reviewed before, and its earlier reviewer was retired while the PR stayed open.\nThese verdicts are on record:\n%s\n\nA verdict on an older head does not carry over to this one. The transcript and this checkout,\nuncommitted files included, were kept by that retirement: they belong to the earlier review.\n' "$lines"
}

# The PR head reaches a fork's commits too, which is why this fetches
# `pull/<n>/head` rather than the branch name: a contributor's branch does not
# exist in origin at all. GitHub and Forgejo both serve that ref.
# A FETCH RIGHT BEFORE `git worktree add` STARTS NO MAINTENANCE. A fetch ends
# by starting `git maintenance run --auto` in the background, which since git
# 2.54 prunes worktrees: it can take the new worktree's half-made entry in
# .git/worktrees for a stale one and delete it under `worktree add` ("could
# not open .../locked for writing"). The repo's own commands still maintain it.
reviewer_checkout_make() { # <repodir> <repo> <pr> <head> [focus] [kind] -> path
  local repodir="$1" repo="$2" pr="$3" head="$4" path reserved=0 who
  path="$(reviewer_checkout_path "$repo" "$pr" "${5:-}" "${6:-}")"
  # A new pathname is not duplicate admission. Check the whole retained
  # round namespace even when the original checkout no longer exists.
  if who="$(_reviewer_checkout_occupant "$path")"; then
    c_warn "kept $path: pane ${who%%$'\t'*} is standing in it"
    return 1
  fi
  mkdir -p "$(dirname "$path")" || return 1
  if [ -e "$path" ]; then
    path="$(mktemp -d "$path.round.XXXXXX")" || return 1
    reserved=1
  fi
  git -C "$repodir" -c maintenance.auto=false fetch -q origin "pull/$pr/head" 2>/dev/null || true
  _worktree_record_drop "$repodir" "$path"
  if ! git -C "$repodir" worktree add -q --detach "$path" "$head" 2>/dev/null; then
    [ "$reserved" = 0 ] || rmdir -- "$path" 2>/dev/null || true
    return 1
  fi
  printf '%s' "$path"
}

# WHO IS STANDING IN THIS CHECKOUT, asked of the herdr roster at the moment
# it matters. The reviewer registry says who was recorded; only the roster
# says who is there, so no delete is ever decided from the registry.
#
# A roster that cannot be read is an occupied directory: deleting someone's
# working tree is not a risk worth taking to save a few megabytes until the
# next sweep. No herdr at all means no panes, so nothing can stand there.
_reviewer_checkout_occupant() { # path -> pane<TAB>name<TAB>managed-checkout; 0 = occupied/unknown
  local path="${1%/}" roster match rc=0
  roster="$(cel_agent_list 2>/dev/null)" || { printf 'unknown\troster unreadable'; return 0; }
  [ -n "$roster" ] || { printf 'unknown\troster unreadable'; return 0; }
  # A reply that parses but is not a roster is as unreadable as no reply.
  printf '%s' "$roster" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 \
    || { printf 'unknown\troster unreadable'; return 0; }
  match="$(printf '%s' "$roster" | jq -er --arg c "$path" '
      if any(.result.agents[]?; (.cwd | type) != "string" or .cwd == "") then error("unknown native cwd") else . end
      | [.result.agents[]? | . as $a | ((.cwd // "") | sub(" \\(deleted\\)$"; "")) as $d
       | select($d == $c or ($d | startswith($c + "/")) or ($d | startswith($c + ".round.")))
       | {pane_id: $a.pane_id, name: $a.name,
          cwd: (if $d == $c or ($d | startswith($c + "/")) then $c
                else $c + ".round." + ($d | ltrimstr($c + ".round.") | split("/")[0]) end)}]
      | if length > 1 then [{pane_id:"unknown",name:"multiple native occupants",cwd:$c}] else . end
      | .[0] // empty
      | [((.pane_id // "") | if . == "" then "unknown" else . end), ((.name // "") | if . == "" then "-" else . end), .cwd] | @tsv' 2>/dev/null)" || rc=$?
  case "$rc" in
    0) printf '%s' "$match" ;;
    4) return 1 ;;
    *) printf 'unknown\troster unreadable' ;;
  esac
}

_reviewer_worktree_drop() { # <repodir> <path>; fails, deleting nothing, while a pane stands in it
  [ -n "${2:-}" ] || return 0
  local who repodir="${1:-}"
  # a row cel gc adopted may have no repo folder: the checkout names its own repo while it is there
  [ -n "$repodir" ] || ! [ -e "$2" ] || repodir="$(git -C "$2" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || repodir=""
  [ -e "$2" ] || [ -n "$repodir" ] || return 0
  # kept unless the lookup said, out loud, that no packet cites it (status alone is not trusted)
  if [ -e "$2" ] && [ "$(rex_reviewer_checkout_preserved "$2" 2>/dev/null)" != clear ]; then
    c_warn "kept $2: retained native reviewer evidence"
    return 1
  fi
  if [ -e "$2" ] && who="$(_reviewer_checkout_occupant "$2")"; then
    c_warn "kept $2: pane ${who%%$'\t'*} is standing in it"
    return 1
  fi
  git -C "$repodir" worktree remove --force "$2" >/dev/null 2>&1 || rm -rf -- "$2"
  _worktree_record_drop "$repodir" "$2"
  return 0
}

# A reviewer's checkout goes with its pane: whatever closes the reviewer calls
# this - `cel gc` does, right after the pane goes, naming the pane so the row
# is the one it closed whichever workspace recorded it. More than one row
# answering is not a checkout anyone can name, so nothing is dropped.
# A QA AGENT'S PREVIEW GOES WITH IT TOO: the server it ran the PR's head in
# is stopped and that preview's own checkout removed (lib/preview.sh
# preview_qa_stop) - a preview nobody drives any more is memory and disk.
reviewer_checkout_release() { # <repo> <pr> [pane] [focus] [kind]
  local rows row path repodir kind
  rows="$(reviewers_rows)" || return 0
  row="$(printf '%s' "$rows" | jq -c --arg r "$1" --arg p "$2" --arg pane "${3:-}" --arg f "${4:-}" --arg k "${5:-review}" \
    '[.[] | select(.repo == $r and ((.pr | tostring) == $p) and ($pane == "" or .pane == $pane)
                   and ($pane != "" or ((.focus // "") == $f and (.kind // "review") == $k)))]
     | if length == 1 then .[0] else empty end')" || return 0
  [ -n "$row" ] || return 0
  kind="$(printf '%s' "$row" | jq -r '.kind // "review"')"
  # A preview that will not stop keeps its record; the steward's preview_sweep
  # stops it once no live agent bears this one's name (lib/preview.sh).
  [ "$kind" != qa ] || preview_qa_stop "$1" "$2" "$(printf '%s' "$row" | jq -r '.focus // ""')" \
    || c_warn "the QA preview of $1#$2 did not stop - its record is kept and the steward's preview sweep stops it once $(printf '%s' "$row" | jq -r '.agent // "its agent"') is gone"
  path="$(printf '%s' "$row" | jq -r '.checkout // ""')"
  repodir="$(printf '%s' "$row" | jq -r '.repodir // ""')"
  # A row `cel gc` adopted carries no checkout; the path is derived from repo,
  # PR, focus and kind alone. Retained Rex evidence and occupants still veto
  # the drop.
  [ -n "$path" ] || path="$(reviewer_checkout_path "$1" "$2" "$(printf '%s' "$row" | jq -r '.focus // ""')" "$kind")"
  [ -e "$path" ] || return 0
  # Kept while anything stands in it; the next sweep releases it once the
  # pane has gone. The row may already be dropped by then - the gone-pane
  # pass drops it - so a kept checkout's path is not lost: a live pane in it
  # is a reviewer the next sweep adopts and records again.
  _reviewer_worktree_drop "$repodir" "$path" || return 0
  rm -rf -- "$path"
  return 0
}

# WHAT THE REVIEWER IS TOLD IT IS READING. Appended to the role body so the
# facts arrive with the agent rather than in whatever an orchestrator happens
# to type: the head SHA, the base it compares against, the command that
# tells it the head has moved - reviewing an older head is fine, silently is
# not - and the one that moves its checkout to the new head (lib/review.sh).
_run_reviewer_brief() { # <repo> <pr> <head> <base> <path>
  cat <<EOF

## This review
You are reading a checkout of your own, detached at this pull request's head.
It is not the orchestrator's working copy and nothing moves it under you:
only you move it, with \`cel review sync\` run in it.

- repo: \`$1\`, pull request: #$2
- head you are reading: \`$3\` (in \`$5\`)
- base you compare against: \`origin/$4\` - say "origin/$4", never "main" as a
  directory, and anchor every claim about the base to that ref.

Before you conclude anything, check the head has not moved:
\`cel pr view $1#$2 --json\` (its \`head_sha\`). If it differs from the head
your checkout is at, run \`cel review sync\` in \`$5\` before you review or test
again - it fetches the PR's current head, checks out exactly that commit,
detached, and prints it; that is the head you now review and pass as
\`--head\`. It refuses while the checkout has uncommitted changes. A head you
did not move to is an older head: say so in your verdict, which is a fact
about the review, not a detail. Nothing here is a branch, so there is
nothing to push.
EOF
}

# THE REPO REVIEWER (docs/pipelines.md "The repo reviewer"): its product's
# recurring job with role: reviewer, whose agent <product>-job-<id> reviews
# each PR in a session of its own. These are the launch's halves of it; the
# job's record is the run engine's (rust/crates/cel-pipeline/src/recurring.rs).

# The job a record (rust/crates/cel-pipeline/src/recurring.rs's Record: a
# repo reviewer's job record, or a product's record of a shared agent) is
# launching now - the key `<repo>#<n>@<head>` of a `launching` event no later
# event of that key has followed - its job number (`seq`, `-` when it has
# none), and the agent whose PR it is when that agent asked for it (the
# latest `author` its record holds for that PR; empty, so last), one TSV
# line; nothing when none is. A line of the record that does not parse is
# skipped: the record is appended under its lock, and a line read
# half-written is a later one's.
_run_record_launching() { # <events.jsonl> -> key<TAB>seq<TAB>author, or nothing
  local f="$1"
  [ -f "$f" ] || return 0
  jq -Rrn '[inputs | fromjson? | select(type == "object")] as $e
    | ([range($e | length) | select($e[.].event == "launching")] | last) as $i
    | if $i == null then empty else $e[$i] as $l
      | if any($e[$i + 1:][]; .key == $l.key and (.event | IN("started", "done", "failed", "ended", "cancelled"))) then empty
        else ($l.key | sub("@[^@]*$"; "")) as $pr
          | [$l.key, ($l.seq // "-" | tostring),
             ([$e[] | select(.event == "queued" and ((.key // "") | sub("@[^@]*$"; "")) == $pr and (.author // "") != "") | .author] | last // "")]
          | @tsv end end' "$f"
}

# Its checkout: `review` in its job's folder, detached at the head of the
# one PR this session reviews and made new for it. The last review's
# checkout - of whatever PR, and whichever repo's - is removed first, so no
# other PR's tree is there to read; only the memory file beside it carries
# over. Fails, saying why, when the old one cannot go or the head cannot be
# checked out.
_run_repo_review_folder() { # <repodir> <path> <pr> <head>
  local repodir="$1" path="$2" pr="$3" head="$4"
  mkdir -p -- "$(dirname -- "$path")" || { echo "cannot make its folder $(dirname -- "$path")"; return 1; }
  if [ -e "$path" ] || [ -L "$path" ]; then
    rm -rf -- "$path"
    [ ! -e "$path" ] || { echo "the last review's checkout $path could not be removed"; return 1; }
  fi
  _worktree_record_drop "$repodir" "$path"
  git -C "$repodir" -c maintenance.auto=false fetch -q origin "pull/$pr/head" 2>/dev/null || true
  git -C "$repodir" worktree add -q --detach "$path" "$head" 2>/dev/null \
    || { echo "$head of #$pr could not be checked out in $path"; return 1; }
}

# What its session is told it is reading, in place of _run_reviewer_brief:
# the same facts, and that a newer head is a job of its own, so its
# checkout never moves.
_run_repo_review_brief() { # <repo> <pr> <head> <base> <path> <agent>
  cat <<EOF

## This review
You are $6, the repo reviewer of \`$1\`, in a fresh session for pull request
#$2 alone: no conversation, checkout or mail of another PR's review reaches
it. You are reading a checkout of your own, detached at its head, made new
for this review; nothing moves it.

- repo: \`$1\`, pull request: #$2
- head you are reading: \`$3\` (in \`$5\`)
- base you compare against: \`origin/$4\` - say "origin/$4", never "main" as a
  directory, and anchor every claim about the base to that ref.

Before you conclude anything, check the head has not moved:
\`cel pr view $1#$2 --json\` (its \`head_sha\`). If it has, review the head you
were given and say in your verdict that it is an older head - the newer one
is a review of its own, in a session of its own, which the steward starts.
Nothing here is a branch, so there is nothing to push.
EOF
}

# A SHARED AGENT'S JOB (docs/shared-agents.md "A job's session"): one round
# of one run's step, in a fresh session of the product's own workspace. These
# are the launch's halves of it; the declaration is the owner's box file
# (rust/crates/cel-pipeline/src/shared.rs), and each product's record of the
# agent is <ws>/.cel/shared/<name>/<product>/events.jsonl.
_run_shared_dir() { # <wsdir> <name> <product> -> that product's folder of the agent
  printf '%s/.cel/shared/%s/%s' "$1" "$2" "$3"
}
# What the box declares <name> to be, as `cel shared validate --json` reads
# its file: kind<TAB>focus (`-` for none)<TAB>about, one line. Fails with the
# reason on stdout when the file cannot be checked, is not valid, or declares
# no such agent.
_run_shared_decl() { # <name> -> kind<TAB>focus<TAB>about
  local out line
  out="$("$CEL_ROOT/bin/cel" shared validate --json 2>/dev/null)"
  jq -e 'type == "object" and has("valid")' <<<"$out" >/dev/null 2>&1 \
    || { printf "the box's shared agents could not be read (cel shared validate)"; return 1; }
  jq -e .valid <<<"$out" >/dev/null \
    || { jq -r '"the box'"'"'s shared agents file \(.file) is not valid (\(.problems | length) problem\(if (.problems | length) == 1 then "" else "s" end), the first: \(.problems[0].field): \(.problems[0].reason)) - cel shared validate"' <<<"$out"; return 1; }
  line="$(jq -r --arg n "$1" 'first(.agents[] | select(.name == $n)) | [.kind, (.focus // "-"), ((.about // "") | gsub("[\t\n\r]"; " "))] | @tsv' <<<"$out")"
  [ -n "$line" ] \
    || { jq -r --arg n "$1" '"shared:\($n) is not a shared agent of this box (declared in \(.file): \(if (.agents | length) == 0 then "none" else [.agents[].name] | join(", ") end))"' <<<"$out"; return 1; }
  printf '%s\n' "$line"
}
# When the owner stopped <name>: the time of a `stopped` its box record
# (${XDG_DATA_HOME:-~/.local/share}/cel/shared/<name>/events.jsonl) holds
# with no `started` after it; nothing when it takes jobs.
_run_shared_stopped() { # <name> -> when, or nothing
  local f="${XDG_DATA_HOME:-$HOME/.local/share}/cel/shared/$1/events.jsonl"
  [ -f "$f" ] || return 0
  jq -Rrn '[inputs | fromjson? | select(type == "object" and (.event | IN("stopped", "started")))] | last
    | select(. != null and .event == "stopped") | (.at // "a time it does not say")' "$f"
}
# Its memory of a product, made when it has none - b32's three sections -
# and never written over: <ws>/.cel/shared/<name>/<product>/MEMORY.md, above
# every job's folder, so it outlives each job. The one template of it: the
# box's dispatcher makes it with this before each launch (src/hands.rs
# BoxHost), and the launch below does when it has none.
_run_shared_memory() { # <file> <name> <product>
  [ ! -e "$1" ] || return 0
  mkdir -p -- "${1%/*}" && cat >"$1" <<EOF
# Memory of shared:$2 for $3

shared:$2's, for $3 alone, kept across its jobs, each a fresh session for one
PR. Only what holds for $3's repos beyond any one PR, in your own words: never
a PR's diff, title, findings or its author's mail. When a job ends, cel takes
out each line it added that copies a line of that PR's diff, its verdict's
note or the findings it mailed. Keep it short.

## Conventions

## Recurring findings

## Known flakes
EOF
}
# What its session is told: what it is, whose job, the facts of this head,
# and the memory file that is all it keeps.
_run_shared_brief() { # <name> <product> <about> <memory> <repo> <pr> <head> <base> <path> <agent>
  cat <<EOF

## This job
You are ${10}, one job of the shared agent \`shared:$1\`, for the product
\`$2\`: a fresh session for pull request #$6 of \`$5\` at one head. No
conversation, checkout or mail of another job - this product's or another
product's - reaches it.${3:+

What shared:$1 does: $3}

- repo: \`$5\`, pull request: #$6
- head you are judging: \`$7\` (in \`$9\`, a checkout of your own, detached at
  it and made new for this job; nothing moves it)
- base you compare against: \`origin/$8\` - say "origin/$8", never "main" as a
  directory, and anchor every claim about the base to that ref.

Before you conclude anything, check the head has not moved:
\`cel pr view $5#$6 --json\` (its \`head_sha\`). If it has, judge the head you
were given and say in your verdict that it is an older head - the newer one
is a job of its own. Nothing here is a branch, so there is nothing to push.

## Your memory of $2
\`$4\` is the one memory shared:$1 keeps for $2, across its jobs. Read it
first. Keep there only what holds for $2's repos beyond any one PR, in your
own words - never a PR's diff, title, findings or its author's mail. Nothing
else of this session outlasts it. Read and write nothing of another
product's: its folders under \`.cel/shared/\` are refused to you.
EOF
}

# THE PLAIN REVIEW GOES TO THE REPO REVIEWER where its product declares one:
# `cel agent start reviewer --repo r --pr n` asks it for the PR at its head
# (`cel pipeline review`), a job of its own in a fresh session, and opens no
# pane. The agent whose PR it is, when that agent asks, is who its findings
# go to. Exit 3, having done nothing, when the product has no repo reviewer
# (no pipeline file, or none with a role: reviewer job), or when the PR's
# own reviewer is live - it reads the PR's review alias, which no repo
# reviewer's session may read beside it - so the PR's own reviewer starts,
# or is reused, as before. A dry run asks the forge nothing.
_run_repo_review_ask() { # <wsdir> <repo> <pr> <dry-run 0|1>
  local wsdir="$1" repo="$2" pr="$3" dry="$4" product out rc=0 view head base title author="" roster
  product="$(_run_repo_product "$wsdir" "$repo")"
  [ -n "$product" ] && [ -f "$wsdir/.cel/pipelines/$product.yaml" ] || return 3
  out="$(cd "$wsdir" && "$CEL_ROOT/bin/cel" pipeline review "$product" "$repo#$pr" --dry-run 2>&1)" || rc=$?
  case "$rc" in
    0) ;;
    3) return 3 ;;
    *) die "cel agent start reviewer: ${out#cel pipeline review: }" ;;
  esac
  roster="$(cel_agent_list 2>/dev/null)" \
    && printf '%s' "$roster" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 \
    || die "cel agent start reviewer: native inventory is unreadable - nothing queued"
  ! printf '%s' "$roster" | jq -e --arg n "$(_run_agent_name "$repo/pr-$pr-review")" 'any(.result.agents[]; .name == $n)' >/dev/null || return 3
  if [ "$dry" = 1 ]; then printf '%s\n' "$out"; return 0; fi
  have jq || die "cel agent start reviewer: jq is not on PATH"
  view="$(forge_pr_view "$wsdir" "$repo" "$pr")" \
    || die "cel agent start reviewer: cannot read $repo#$pr from its forge - nothing queued"
  IFS=$'\x1f' read -r head base title < <(jq -r '[(.head_sha // ""), (.base_ref // ""), ((.title // "") | gsub("[\u001f\t\n\r]"; " "))] | join("\u001f")' <<<"$view")
  [ -n "$head" ] || die "cel agent start reviewer: $repo#$pr has no head on its forge - nothing queued"
  [ "${CEL_ROLE:-}" = solo ] && [ -n "${CEL_INBOX_ME:-}" ] && author="$CEL_INBOX_ME"
  local -a args=(pipeline review "$product" "$repo#$pr" --head "$head" --base "$base" --title "$title")
  [ -z "$author" ] || args+=(--author "$author")
  out="$(cd "$wsdir" && "$CEL_ROOT/bin/cel" "${args[@]}" 2>&1)" \
    || die "cel agent start reviewer: ${out#cel pipeline review: }"
  c_ok "$out"
}

# IS A LANE RUNNING: its own name standing in its own directory
# (.cel/solo/<product>/lane-<lane>, or below it - never a deleted one), as
# `cel mode` reads it. 0 running, 1 not, 2 when the roster could not be read,
# which proves nothing either way. The steward's PR nudges
# (lib/steward.sh _steward_pr_nudge) and the reviewer brief below ask it.
run_lane_running() { # <wsdir> <product> <lane> <agents-json>
  printf '%s' "$4" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 || return 2
  printf '%s' "$4" | jq -e --arg n "$(_run_agent_name "$2/$3")" --arg d "$(ws_solo_dir "$1" "$2")/lane-$3" \
    'any(.result.agents[]; .name == $n and ((.pane_id // "") != "")
       and ((.cwd // "") as $c | $c == $d or ($c | startswith($d + "/"))))' >/dev/null 2>&1 || return 1
}

# WHOSE PR THIS IS AND HOW IT SHIPS: the product's solo agent wrote it, so
# the reviewer's verdict and findings go to that agent, and the PR lands with
# `cel pr land` on exactly the head that verdict approved.
#
# A LANE THAT IS DOWN AS THE REVIEW STARTS still gets the findings: they are
# its work, and its mailbox keeps them until it runs. Resolving to the
# product agent instead would move the whole review conversation away from
# the PR's owner for good - the brief is written once, at launch, while a
# lane comes back. So the reviewer also copies its verdict line to
# `<product>-orch` saying the lane is down - the steward's lane-down note,
# from the reviewer - and the PR is not stranded meanwhile. An unreadable
# roster proves nothing: no copy.
# THE REPO REVIEWER'S launch is not the asker's, so it names both: the agent
# that asked (its job record's author) and the alias it signs with.
_run_reviewer_solo_brief() { # <wsdir> <repo> <pr> [focus] [kind] [starter] [alias]
  local product; product="$(ws_product_of_repo "$1" "$2")"
  # Findings go to whoever owns the repo's PRs (ws_repo_pr_owner): the lane a
  # repo declares (repos[].lane), whoever started this reviewer; else the solo
  # agent that asked for it - the product's main agent, or the lane that
  # opened the PR.
  local starter="${6:-}" author me="${7:-<your alias>}" fflag="" verdicts="approved|changes" ev=""
  [ -n "$starter" ] || { [ "${CEL_ROLE:-}" = solo ] && [ -n "${CEL_INBOX_ME:-}" ] && starter="$CEL_INBOX_ME"; } || true
  author="$(ws_repo_pr_owner "$1" "$2" "$starter")"
  local lane down="" rc=0
  lane="$(ws_repo_lane "$1" "$2")"
  if [ -n "$lane" ]; then
    run_lane_running "$1" "$product" "$lane" "$(cel_agent_list 2>/dev/null)" || rc=$?
    [ "$rc" != 1 ] || down="
- \`$author\` is not running as this review starts (it owns $2's PRs,
  repos[].lane); your mail waits in its mailbox until it does. So also
  copy your verdict line to \`$product-orch\` by \`cel inbox send\`, with
  one line saying \`$author\` is down."
  fi
  if [ "${5:-review}" = qa ]; then
    me="$(review_alias "$2" "$3" "$4" qa)"; fflag=" --qa $4"; verdicts="approved|changes|blocked"
    ev=" --evidence <file> [--evidence <file>]..."
  elif [ -n "${4:-}" ]; then
    me="$(review_alias "$2" "$3" "$4")"; fflag=" --focus $4"
  fi
  if [ -z "$product" ]; then
    cat <<EOF

## Whose PR this is
No product owns $2: a product of that name lists other repos, so no solo agent is its builder.
- record your verdict with
  \`cel pr review $2#$3 <$verdicts> --head <reviewed-sha> --by $me$fflag$ev --note "<one line>"\`
  (the full 40-character SHA you read);
- send findings and your verdict to \`$author\` by \`cel inbox send\`.
EOF
    return 0
  fi
  cat <<EOF

## Whose PR this is
\`$product\` is built by its solo agents. This PR is \`$author\`'s. So:
- record your verdict with
  \`cel pr review $2#$3 <$verdicts> --head <reviewed-sha> --by $me$fflag$ev --note "<one line>"\`
  (the full 40-character SHA you read; an approval must equal
  the PR's current head);
- send findings and your verdict to \`$author\` by \`cel inbox send\`.$down
It merges with \`cel pr land $2#$3\`, which honours only your recorded
approval of the exact head it merges.
EOF
}

# AN EXTRA REVIEWER IS TOLD WHAT IT IS: one specialist beside the PR's plain
# reviewer, under its own alias, with its focus pack
# (core/roles/focus/reviewer/<focus>.md, front matter dropped).
_run_reviewer_focus_brief() { # <repo> <pr> <focus>
  local me plain
  me="$(review_alias "$1" "$2" "$3")"; plain="$(review_alias "$1" "$2")"
  cat <<EOF

## Focus: $3
You are an EXTRA reviewer of this pull request, started for one focus. The
PR's plain reviewer, \`$plain\`, reviews the whole change; you judge it through
the focus below, and your verdict is about that. Your alias is \`$me\`, not
\`$plain\`: sign with it, and record your verdict with \`--focus $3\` - land
counts it only from you, at the head you name.

EOF
  _run_focus_pack "$(review_focus_dir)/$3.md"
}
_run_focus_pack() { awk 'NR == 1 && $0 == "---" { fm = 1; next } fm && $0 == "---" { fm = 0; next } !fm' "$1"; }

# A QA AGENT IS TOLD EXACTLY HOW TO RUN THIS HEAD: the preview command pinned
# to the head it was started for (lib/preview.sh, `--qa` gives it a preview
# of its own), whether the repo declares a preview at all, where its
# screenshots go and how they are named, and its qa focus pack
# (core/roles/focus/qa/<focus>.md).
# Never stamp a shared folder in place: a new launch must not relabel
# the previous round's files. Flat files predate the head directories.
_run_qa_shots() { # <wsdir> <repo> <pr> <focus> <head>
  printf '%s/.cel/reviews/pr-%s/qa-review-%s-%s-%s.shots/%s' "$1" "$3" "${#2}" "$2" "$4" "$5"
}
_run_qa_shots_dir() {
  local shots
  [[ "$5" =~ ^[a-f0-9]{40}$ ]] || die 'cel agent start reviewer: QA evidence needs a full head SHA'
  shots="$(_run_qa_shots "$@")"
  [ ! -L "${shots%/*}" ] && [ ! -L "$shots" ] && (umask 077 && mkdir -p -- "$shots") \
    || die "cel agent start reviewer: cannot create a private QA evidence directory at $shots"
}

_run_qa_brief() { # <wsdir> <repo> <pr> <focus> <head>
  local wsdir="$1" repo="$2" pr="$3" focus="$4" head="$5" me plain shots preview
  me="$(review_alias "$repo" "$pr" "$focus" qa)"; plain="$(review_alias "$repo" "$pr")"
  shots="$(_run_qa_shots "$wsdir" "$repo" "$pr" "$focus" "$head")"
  preview="$(ws_repo_preview "$wsdir" "$repo" cmd 2>/dev/null || true)"
  cat <<EOF

## QA: $focus
You are the $focus QA agent of $repo#$pr, beside its code reviewer \`$plain\`.
Your alias is \`$me\`: sign with it, and record with \`--qa $focus\` - land
counts your verdict only from you, at the head you name.

Run THIS head, \`$head\`, and nothing else:
- start it: \`cel serve preview $repo#$pr --qa $focus --head $head --workspace $(ws_name "$wsdir")\`
  - its own server and its own detached checkout of that head, under
  \`$wsdir/.cel/previews/\`; the last lines it prints are the URLs. A refusal
  that the PR moved means a new head: say so to the author, do not test it.
- stop it when you are done: \`cel serve preview $repo#$pr --qa $focus --stop\`
  (retiring you stops it too).
EOF
  if [ -z "$preview" ]; then
    cat <<EOF
- $repo declares NO \`preview:\` block in workspace.yaml, so \`cel serve preview\`
  refuses. Do not start the app by hand outside it (a hand-started app gets
  your environment and keys). Record \`blocked\` with
  \`--note "$repo declares no preview: block - add preview: { cmd, url } to workspace.yaml"\`
  and tell the author.
EOF
  fi
  cat <<EOF

Evidence: save screenshots (or recordings, console logs) under
\`$shots/\`, each file named with the head, e.g. \`login-${head:0:12}.png\`, and
pass each one to \`cel pr review\` with \`--evidence\`. \`approved\` and
\`changes\` need at least one; \`blocked\` needs \`--note\` saying why.

EOF
  _run_focus_pack "$(review_focus_dir qa)/$focus.md"
}

# A PR'S REVIEWERS, PLAIN AND EXTRA. `cel agent start reviewer --repo r --pr n`
# starts (or reuses) the plain reviewer, then every extra agent the review
# policy requires for the files the PR touches now (lib/review-policy.sh) -
# extra reviewers (`--focus`) and QA agents (`--qa`) alike, each through the
# same single launch, so each is admitted against the box budget, reused
# when live and recorded like any reviewer - and says which extra ones it
# started and why. A malformed policy refuses before anything starts; a dry
# run asks the forge nothing, so it previews the plain reviewer and names
# what the policy could add.
_run_reviewer_set() { # <wsdir> <repo> <pr> <dry-run> <cel agent start reviewer args...>
  local wsdir="$1" repo="$2" pr="$3" dry="$4" entries req f k why rc=0
  shift 4
  entries="$(review_extra_entries "$wsdir" "$repo" 2>&1)" \
    || die "cel agent start reviewer: $entries - nothing started"
  ( _run_reviewer_one "$@" ) || return $?
  [ "$entries" != '[]' ] || return 0
  local names; names="$(jq -r '[.[] | (if .kind == "qa" then "qa " else "" end) + .focus] | join(", ")' <<<"$entries")"
  if [ "$dry" = 1 ]; then
    printf "extra reviewers: review.extra may add %s - which ones %s#%s needs is read from the files it touches at launch (a dry run asks the forge nothing)\n" \
      "$names" "$repo" "$pr"
    return 0
  fi
  req="$(review_extra_required "$wsdir" "$repo" "$pr" 2>&1)" \
    || die "cel agent start reviewer: the plain reviewer is up, but $req; start them with --focus or --qa once it answers"
  if [ "$req" = '[]' ]; then
    c_ok "no extra reviewer for $repo#$pr: no file it touches matches review.extra ($names)"
    return 0
  fi
  while IFS=$'\t' read -r k f why; do
    if [ "$k" = qa ]; then
      c_ok "$f QA agent for $repo#$pr: $why"
      ( _run_reviewer_one "$@" --qa "$f" ) || rc=$?
    else
      c_ok "$f reviewer for $repo#$pr: $why"
      ( _run_reviewer_one "$@" --focus "$f" ) || rc=$?
    fi
  done < <(jq -r "$_REVIEW_JQ_WHY"'.[] | [.kind, .focus, review_why] | @tsv' <<<"$req")
  return "$rc"
}
_run_reviewer_one() { local _run_review_one=1; _cmd_run reviewer "$@"; }

# A LANE'S NAME MUST BE ITS OWN. The pane name and mailbox are
# `<product>-<lane>` after cel_alias_norm, which truncates at 32 characters -
# so a long pair, or one that spells another agent's alias (`<q>-orch` of a
# product `<product>-<x>`, `<repo>-direct`, `<repo>-pr-<n>-review`), would
# share a pane name and mailbox with that agent while its directory differs,
# and nothing else would notice.
_run_lane_name_free() { # <wsdir> <product> <lane>
  local want="$2-$3" name q r
  name="$(_run_agent_name "$2/$3")"
  [ "$name" = "$want" ] || die "cel agent start solo --lane: '$3' makes the agent name '$name', not '$want' (names are cut to 32 characters) - use a shorter lane name"
  while IFS= read -r q; do
    [ -n "$q" ] || continue
    [ "$name" != "$(_run_agent_name "$q/orch")" ] || die "cel agent start solo --lane: '$name' is product $q's agent - pick another lane name"
    [ "$name" != "$(_run_agent_name "$q/lead")" ] || die "cel agent start solo --lane: '$name' is product $q's lead - pick another lane name"
  done < <(ws_product_names "$1")
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$name" in
      "$r-direct"|"$r"-pr-*-review|"$r"-pr-*-review-*|"$r"-pr-*-qa-*) die "cel agent start solo --lane: '$name' is the name of $r's $( [ "$name" = "$r-direct" ] && echo direct pane || echo reviewer) - pick another lane name" ;;
    esac
  done < <(ws_repo_names "$1")
  return 0
}

# What a lane is told on top of the solo role: its name, that the product has
# other agents working in the same repos, and how not to collide with them.
_run_lane_brief() { # <product> <lane> <agent-name>
  cat <<EOF

## You are a lane
You are \`$3\`, lane \`$2\` of \`$1\`. The owner runs more than one solo agent
on this product, each on its own goal - yours is the one the owner gives you
in this pane or sends to your mailbox, \`$3\` (read it with \`cel inbox read\`;
a brief may be waiting there from before you started). Wherever the role says
\`$1-orch\`, read \`$3\`: that is your pane name and mailbox. \`$1-orch\` and
any other \`$1-*\` lane are peers working in the same repos.
- Work only through your own branches and worktrees (under
  \`.cel/solo/$1/\`), and only on your goal.
- Before a change that touches files another lane is likely to touch, tell it
  by \`cel inbox send <its name> "..."\`; rebase rather than overwrite.
- Land only your own PRs.
EOF
}

# WHAT A RUN'S SANDBOXED LANE IS TOLD (docs/pipelines.md "Where a step runs"):
# it has no push and no forge, and its work leaves its sandbox only as commits
# on the run's branch, which the engine brings out when the step hands over.
# It overrides the ship steps of the solo role, which are a builder's on this
# host.
_run_sandbox_lane_brief() { # <run's branch>
  cat <<EOF

## Your sandbox
You run in a sandbox, not on this host, for one pipeline step of the owner's run: you have no push and no forge, and no host key or token. Your work leaves the sandbox only as commits on your run's branch \`$1\`, checked out in \`/cel/work\` (the product's repo, at its base). Commit there. Do not push, do not open a PR and do not land: the steps 4 to 6 of "How work ships" above do not apply to you. When your work is committed, hand over the step's fields; the engine brings \`$1\` out of your sandbox and opens or updates its PR.
EOF
}

# A FRESH CLAUDE LANE GETS A FIRST TURN. Claude's mail arrives through its
# UserPromptSubmit hook (tools/hooks/inbox-drain.sh), which runs only when a
# turn is submitted, so a brief sent before the lane started would sit unread.
# This rides on the command line as Claude's first prompt: one line, no option
# syntax, and the hook attaches what is waiting.
_run_lane_kickoff() { # <product> <lane> <agent-name>
  printf 'You have just started as %s, lane %s of %s. Any mail already waiting in your inbox is attached to this message; if it gives your goal, start on it. If nothing is attached, run cel inbox read once, and if there is still no goal, say so in one line and wait for the owner.' "$3" "$2" "$1"
}

# What a lead is told on top of its role (core/roles/lead.md): the product,
# its builder's mailbox and how acceptance and landing go here. The lanes it
# may assign to are read live (`cel agent list`), never frozen in the body.
_run_lead_brief() { # <wsdir> <product>
  local land
  if [ "$(ws_policy "$1" merge)" = self ]; then
    land="the builder lands its own approved, green PRs with \`cel pr land\`"
  else
    land="merging is humans-only here: the builder opens PRs and a person merges them"
  fi
  cat <<EOF

## Your product
- workspace: $(ws_name "$1"); product: \`$2\` (repos: $(ws_product_repos "$1" "$2" | paste -sd, - | sed 's/,/, /g')).
- You are \`$2-lead\`, its lead: that is your pane name and mailbox.
- The builder is \`$2-orch\`, plus any lane the owner runs (\`$2-<lane>\`,
  shown by \`cel agent list\`). Write to it: \`cel inbox send $2-orch "..."\`.
- The backlog is \`cel backlog ... --product $2\`; its verbs check that you
  are this product's lead.
- Landing: $land.
- Acceptance: record. Your accept or reject is kept on the item and does not
  block \`cel pr land\`.
EOF
}

# A FRESH CLAUDE LEAD GETS A FIRST TURN, as a fresh Claude lane does: its mail
# arrives only on a submitted turn.
_run_lead_kickoff() { # <product> <agent-name>
  printf 'You have just started as %s, the lead of %s. Any mail already waiting in your inbox is attached to this message; act on it. If nothing is attached, run cel inbox read and cel backlog list once, say in one line where the backlog stands, and wait.' "$2" "$1"
}

# CLAUDE CODE ASKS BEFORE IT WORKS IN A FOLDER IT HAS NOT SEEN, and a lane's
# directory is always new to it; the prompt's default answer is "No, exit".
# So projects[<dir>].hasTrustDialogAccepted is set in
# ${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json for exactly that directory - as given
# and as resolved - and nothing else in the file changes. Claude serialises its
# writes with the lock DIRECTORY <file>.lock (proper-lockfile), so this takes
# the same lock, writes a private temporary file and renames it over. A lock
# held past the wait, or a file that is not a JSON object, is refused rather
# than overwritten.
_run_claude_config_file() { printf '%s/.claude.json' "${CLAUDE_CONFIG_DIR:-$HOME}"; }

_run_claude_trust_dir() { # <dir>
  local given="$1" real f target lock tmp="" waited=0 wait_ms="${CEL_CLAUDE_LOCK_WAIT_MS:-5000}" rc=0
  real="$(cd "$given" 2>/dev/null && pwd -P)" || return 1
  f="$(_run_claude_config_file)"; lock="$f.lock"; target="$f"
  if [ -L "$f" ]; then target="$(readlink -f -- "$f")" || return 1; fi
  mkdir -p "$(dirname "$f")" || return 1
  until mkdir "$lock" 2>/dev/null; do
    [ "$waited" -lt "$wait_ms" ] || return 1
    _run_ms_sleep 50; waited=$((waited + 50))
  done
  local dirs filter='
    if type != "object" or ((.projects // {}) | type) != "object" then error("not a Claude Code config")
    else .projects = (reduce $dirs[] as $d ((.projects // {}); .[$d] = ((.[$d] // {}) + {hasTrustDialogAccepted: true}))) end'
  dirs="$(jq -cn --arg a "$given" --arg b "$real" '[$a, $b] | unique')"
  if [ ! -e "$target" ]; then
    tmp="$(mktemp "$target.tmp.XXXXXX")" && jq -n --argjson dirs "$dirs" "{} | $filter" > "$tmp" \
      && mv -f -- "$tmp" "$target" || rc=1
  elif jq -e --argjson dirs "$dirs" '. as $c | type == "object" and all($dirs[]; . as $d | $c.projects[$d].hasTrustDialogAccepted? == true)' \
         "$target" >/dev/null 2>&1; then
    : # already trusted: the file is left exactly as it is
  else
    # An empty input gives empty output, which must never replace the file.
    tmp="$(mktemp "$target.tmp.XXXXXX")" && jq --argjson dirs "$dirs" "$filter" "$target" > "$tmp" 2>/dev/null \
      && [ -s "$tmp" ] && chmod --reference="$target" "$tmp" && mv -f -- "$tmp" "$target" || rc=1
  fi
  [ -z "$tmp" ] || rm -f -- "$tmp"
  rmdir "$lock" 2>/dev/null || true
  return "$rc"
}

# THE REVIEWER REGISTRY. A reviewer needs its own record, or nothing can know
# it is finished and its idle pane outlives its PR.
#
# It is box-level state, so it lives
# where the rest of the box's state does, beside gc-kept.json - and because it
# is box-level, a row is keyed by WORKSPACE + repo + PR: two workspaces may
# both hold a `widget` with a #12, and they are two reviews.
_reviewers_state() { printf '%s' "${CEL_REVIEWERS_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/cel/reviewers.json}"; }

# A missing file is an empty registry. A file that does not parse as rows is
# UNKNOWN, not empty: status 2 and nothing printed. Admission refuses on it -
# an empty answer would let a second reviewer in beside one whose row was in
# that file - and only `cel gc`, which rebuilds the index from the live
# roster, writes over it (reviewers_update --recover).
reviewers_rows() { # -> JSON array; 2 = the file exists and is not a registry
  local f
  f="$(_reviewers_state)"
  [ -e "$f" ] || { printf '[]'; return 0; }
  jq -ce 'if type == "array" and all(.[];
      (.repo | type == "string") and (.pane | type == "string") and (.pr != null))
    then . else error("not a reviewer registry") end' "$f" 2>/dev/null || return 2
}

# WHICH WORKSPACE A ROW BELONGS TO. Rows written before the key carried a
# workspace still say where they were cut from: `repodir` is
# <workspace>/repos/<repo>. A row without even that ($here) belongs to the
# asking workspace only when no OTHER registered workspace has the repo: a
# workspace without it cannot have launched the reviewer, and with two
# candidates the row is nobody's - never matched, never replaced by a record,
# left for `cel gc` to attribute from the live process.
# A ROW IS ONE REVIEWER: workspace, repo, PR, focus ("" for the plain
# reviewer, the focus of an extra one - `cel agent start reviewer --focus`) and kind
# (`review`, absent on the row, or `qa` for a QA agent - `--qa`).
_REVIEWERS_JQ_SCOPE='
  def rv_ws: . as $x | ("/repos/" + ($x.repo // "")) as $tail
    | if (($x.workspace // "") | type == "string" and length > 0) then $x.workspace
      elif (($x.repodir // "") | type == "string" and endswith($tail) and length > ($tail | length))
        then ($x.repodir | .[0:(length - ($tail | length))])
      else null end;
  def rv_key($ws; $here; $r; $p; $f; $k): .repo == $r and ((.pr | tostring) == $p) and ((.focus // "") == $f)
    and ((.kind // "review") == $k)
    and (rv_ws as $w | if $w == null then $here else $w == $ws end);'

_reviewers_here() { # <wsdir> <repo> -> true|false: may a workspace-less row be this workspace's?
  local names ws d
  [ -d "$1/repos/$2" ] || { printf false; return 0; }
  # A workspace registry that cannot be read cannot rule the others out.
  names="$(registry_names 2>/dev/null)" || { printf false; return 0; }
  while IFS= read -r ws; do
    [ -n "$ws" ] || continue
    d="$(registry_path "$ws" 2>/dev/null)" || { printf false; return 0; }
    [ -n "$d" ] && ! [ "$d" -ef "$1" ] || continue
    [ ! -d "$d/repos/$2" ] || { printf false; return 0; }
  done <<< "$names"
  printf true
}

# WHAT A HERDR PANE'S AGENT WAS LAUNCHED AS, proven from the process: its
# runtime carries the launch line's env (_run_launch_env) in
# /proc/<pid>/environ, fixed at exec. Only a pid in the pane's foreground group
# that carries this pane's HERDR_PANE_ID and the expected CEL_ROLE counts.
# Prints the named variables' values, tab-separated, when every such pid
# carries all of them and they agree; nothing otherwise (no proof, or two
# different answers). The proc root is CEL_PROC_DIR only under this
# checkout's own suite (cel_under_suite).
_run_pane_launch_env() { # <pane> <role> <VAR...> -> values<TAB>..., or nothing
  local pane="$1" role="$2" info pid item k v line found="" proc=/proc; shift 2
  local -A env
  have herdr || return 0
  info="$(herdr pane process-info --pane "$pane" 2>/dev/null)" || return 0
  if [ -n "${CEL_PROC_DIR:-}" ] && cel_under_suite; then proc="$CEL_PROC_DIR"; fi
  for pid in $(printf '%s' "$info" | jq -r --arg p "$pane" \
      '.result.process_info | select(.pane_id == $p) | .foreground_processes[]?.pid | select(type == "number")' 2>/dev/null); do
    env=()
    while IFS= read -r -d '' item; do
      case "$item" in *=*) env["${item%%=*}"]="${item#*=}" ;; esac
    done < <({ cat "$proc/$pid/environ"; } 2>/dev/null)
    [ "${env[HERDR_PANE_ID]:-}" = "$pane" ] && [ "${env[CEL_ROLE]:-}" = "$role" ] || continue
    line=""
    for k in "$@"; do
      v="${env[$k]:-}"
      [ -n "$v" ] || continue 2
      line="$line${line:+$'\t'}$v"
    done
    [ -z "$found" ] || [ "$found" = "$line" ] || return 0
    found="$line"
  done
  printf '%s' "$found"
}

# WHICH WORKSPACE A LIVE REVIEWER WAS LAUNCHED FOR, proven from the process,
# never guessed from a name or a box-wide checkout path. A Rex reviewer's
# receipt records it (validated by rex_agent_list); a Herdr reviewer's runtime
# carries CEL_WORKSPACE with CEL_ROLE=reviewer (_run_pane_launch_env). No
# proof, or two different answers, prints nothing.
reviewer_pane_workspace() { # <agents-json> <pane> -> workspace directory, or nothing
  local pane="$2" row
  row="$(printf '%s' "$1" | jq -c --arg p "$pane" \
    '[.result.agents[]? | select(.pane_id == $p)] | if length == 1 then .[0] else empty end' 2>/dev/null)" || return 0
  [ -n "$row" ] || return 0
  if [[ "$pane" == rex/* ]] || printf '%s' "$row" | jq -e '.backend == "rex"' >/dev/null 2>&1; then
    printf '%s' "$row" | jq -r 'select(.backend == "rex" and .role == "reviewer"
      and (.workspace | type == "string" and length > 0)) | .workspace' 2>/dev/null
    return 0
  fi
  _run_pane_launch_env "$pane" reviewer CEL_WORKSPACE
}

# A LIVE REVIEWER FOUND BY NAME OR CHECKOUT IS REUSED ONLY WHEN IT IS THIS
# WORKSPACE'S. Its alias and checkout path are box-wide, so another
# workspace's review of the same repo and PR answers to both. Proven to be
# another workspace's: refused. Unproven, while another registered workspace
# also has the repo: refused too - which of them it serves is unknown.
_run_reviewer_owned() { # <agents-json> <pane> <wsdir> <repo> <pr>; dies unless reusable
  local owner
  owner="$(reviewer_pane_workspace "$1" "$2")"
  if [ -n "$owner" ]; then
    [ "$owner" -ef "$3" ] || [ "$owner" = "$3" ] \
      || die "cel agent start reviewer: the live reviewer for $4#$5 in pane $2 belongs to workspace $owner, not this one; no checkout changed"
    return 0
  fi
  [ "$(_reviewers_here "$3" "$4")" = true ] \
    || die "cel agent start reviewer: the live reviewer for $4#$5 in pane $2 cannot be proven to be this workspace's, and another workspace has $4; no checkout changed"
}

# A RECORDED REVIEWER THAT IS NOT LIVE is replaced only when its runtime is
# provably gone: its Rex receipt names its row's pane, its PID generation has
# exited, and the one targeted retirement (`cel gc retire-target`, the same
# `cel agent stop reviewer` and the Rex restore run) reconciles it - Rex says
# its run in its terminal ended and nothing carries it on (rust/crates/cel-gc
# retire.rs). Only its row goes; its receipt, checkout, native session and
# verdicts stay, and the reconcile is recorded. A dry run asks the same and
# changes nothing. Anything else - a live, missing or unreadable receipt, a
# Herdr row, Rex not answering, a terminal still running something, a
# process that outlived the runtime - keeps the row: 1, _RUN_RECONCILE_WHY
# saying why.
_run_reviewer_reconcile() { # <wsdir> <repo> <pr> <focus> <kind> <pane> <agent> <dry-run 0|1> <who>
  local f rr rc=0 status reason terminal evidence
  _RUN_RECONCILE_WHY=""
  f="$(_rex_file "$7")"
  if [[ "$6" != rex/* ]] || [ ! -f "$f" ] || [ -L "$f" ] || ! _rex_receipt_valid "$f" \
     || [ "$(jq -r '.pane_id // ""' "$f" 2>/dev/null)" != "$6" ]; then
    _RUN_RECONCILE_WHY="no Rex receipt of its own shows how it ended"; return 1
  fi
  if _rex_live "$f"; then
    _RUN_RECONCILE_WHY="its runtime still runs (pid $(jq -r .pid "$f"))"; return 1
  fi
  rr="$(_rex_cel gc retire-target "$1" "$2" "$3" "$8" "$4" "$5" 2>/dev/null)" || rc=$?
  IFS=$'\x1f' read -r status reason terminal evidence < <(jq -r 'if type == "object" then [.status, .reason, .terminal, .evidence]
    | map(if type == "string" then . else "" end) else ["", "", "", ""] end | join("\u001f")' <<<"${rr:-null}" 2>/dev/null) || true
  if [ "$rc" = 0 ] && [ "$reason" = runtime_already_ended ] && [ -n "$terminal" ]; then
    case "$terminal" in
      'finished '*) terminal="its terminal shows only its finished program, exit ${terminal#finished }" ;;
      *) terminal="its terminal is $terminal" ;;
    esac
    if [ "$8" = 1 ] && [ "$status" = eligible ]; then
      c_ok "$9 is not live: its runtime already ended ($terminal) - its row would be reconciled (receipt, checkout, native session and verdicts kept) and a fresh one started"
      return 0
    elif [ "$8" != 1 ] && [ "$status" = reconciled ]; then
      c_ok "$9 was not live: its runtime already ended ($terminal) - its row was reconciled (receipt, checkout, native session and verdicts kept; recorded in $evidence); starting a fresh one"
      return 0
    fi
  fi
  _RUN_RECONCILE_WHY="its retirement answered ${status:-nothing}${reason:+: $reason}"
  return 1
}

reviewers_write() { # <json-array> - the whole file, under the lock
  reviewers_update --argjson rows "$1" '$rows'
}

_reviewers_write_raw() { # <json-array> - the write itself; callers hold the lock
  local f tmp
  f="$(_reviewers_state)"
  mkdir -p "$(dirname "$f")" || return 1
  tmp="$(mktemp "$f.tmp.XXXXXX")" || return 1
  printf '%s\n' "$1" > "$tmp" && mv -f -- "$tmp" "$f" || { rm -f -- "$tmp"; return 1; }
}

# EVERY READ-MODIFY-WRITE OF THE REGISTRY HAPPENS HERE, UNDER A LOCK. The
# rename is atomic but the read before it is not, and `cel gc` holds rows for
# seconds of `gh` calls: unlocked, last write wins and a row is lost.
#
# A registry somebody else is holding is REFUSED, never clobbered: the
# caller is told, and the worst case is a reviewer that is not indexed,
# which the gc pass discovers and adopts anyway. So is a registry that does
# not parse - except under --recover, the gc pass that has just read the live
# roster: it moves the unreadable file aside, as evidence, and starts the
# index again from what it found.
reviewers_update() { # [--recover] [jq-args...] <filter>
  local f lock fd="" rows next rc=0 recover=0 aside
  [ "${1:-}" != --recover ] || { recover=1; shift; }
  f="$(_reviewers_state)"; lock="$f.lock"
  mkdir -p "$(dirname "$f")" || return 1
  # The braces scope the silencing to the open: `exec {fd}>"$lock" 2>/dev/null`
  # would point this whole process's stderr at /dev/null from here on.
  if have flock && { exec {fd}>"$lock"; } 2>/dev/null; then
    if ! flock -w "${CEL_REVIEWERS_LOCK_WAIT:-10}" "$fd"; then
      exec {fd}>&-
      c_warn "the reviewer registry is held by another writer - not updated"
      return 1
    fi
  else
    fd=""
  fi
  if rows="$(reviewers_rows)"; then
    :
  elif [ "$recover" = 1 ]; then
    aside="$f.corrupt-$(date -u +%Y%m%dT%H%M%SZ)"
    if mv -f -- "$f" "$aside"; then
      c_warn "the reviewer registry $f did not parse - moved aside to $aside and rebuilt from the live roster"
      rows='[]'
    else
      rc=1
    fi
  else
    c_warn "the reviewer registry $f does not parse - not updated (cel gc rebuilds it from the live roster)"
    rc=1
  fi
  if [ "$rc" = 0 ]; then
    if next="$(printf '%s' "$rows" | jq -c "$@")"; then
      _reviewers_write_raw "$next" || rc=1
    else
      rc=1
    fi
  fi
  if [ -n "$fd" ]; then flock -u "$fd"; exec {fd}>&-; fi
  return "$rc"
}

# 0 with the row; 1 when this workspace has no reviewer recorded for the PR
# (and focus and kind); 2 when the registry cannot be read - which is not "none".
reviewers_find() { # <wsdir> <repo> <pr> [focus] [kind] -> the row
  local rows row
  rows="$(reviewers_rows)" || return 2
  row="$(printf '%s' "$rows" | jq -c --arg ws "$1" --argjson here "$(_reviewers_here "$1" "$2")" \
    --arg r "$2" --arg p "$3" --arg f "${4:-}" --arg k "${5:-review}" "$_REVIEWERS_JQ_SCOPE"'
    [.[] | select(rv_key($ws; $here; $r; $p; $f; $k))][0] // empty')" || return 2
  [ -n "$row" ] || return 1
  printf '%s' "$row"
}

# Replaces any row for the same workspace+repo+PR+focus+kind rather than
# appending: one pull request has one reviewer per focus, and two rows for it
# are two panes nobody can tell apart. A legacy row for the same key is
# replaced too - that is its migration - while another workspace's row is
# never touched.
#
# The checkout, the clone it was cut from and the head it was cut at are
# carried with the row because the sweep that closes the reviewer is the only
# thing left that can remove the worktree, and it knows nothing else about it.
reviewers_record() { # <wsdir> <repo> <pr> <pane> <agent> [checkout] [repodir] [head] [focus] [kind]
  reviewers_update --arg ws "$1" --argjson here "$(_reviewers_here "$1" "$2")" \
    --arg r "$2" --arg p "$3" --arg pane "$4" --arg a "$5" \
    --arg co "${6:-}" --arg rd "${7:-}" --arg head "${8:-}" --arg f "${9:-}" --arg k "${10:-review}" \
    --argjson t "$(date +%s)" \
    "$_REVIEWERS_JQ_SCOPE"'
    map(select(rv_key($ws; $here; $r; $p; $f; $k) | not))
     + [{workspace:$ws, repo:$r, pr:$p, pane:$pane, agent:$a, started_at:$t,
         checkout:$co, repodir:$rd, head:$head} + (if ($pane | startswith("rex/")) then {backend:"rex"} else {} end)
        + (if $f != "" then {focus:$f} else {} end)
        + (if $k != "review" then {kind:$k} else {} end)]'
}

reviewers_drop() { # <wsdir> <repo> <pr> [focus] [kind]
  reviewers_update --arg ws "$1" --argjson here "$(_reviewers_here "$1" "$2")" \
    --arg r "$2" --arg p "$3" --arg f "${4:-}" --arg k "${5:-review}" "$_REVIEWERS_JQ_SCOPE"'
    map(select(rv_key($ws; $here; $r; $p; $f; $k) | not))'
}

# THE REGISTRY IS AN INDEX, NOT THE DEFINITION OF EXISTENCE. A reviewer with no
# row still has the NAME `cel agent start reviewer` gave it (_run_agent_name of
# "<repo>/pr-<n>-review", "<repo>/pr-<n>-review-<focus>" for an extra one,
# "<repo>/pr-<n>-qa-<focus>" for a QA agent), so the roster says which panes
# are reviewers and for which pull request.
#
# The repo comes from the pane's cwd when there is one: the agent name has
# been through the herdr name sanitiser (lowercased, truncated to 32) and is
# not reliably the repo's real name, while a reviewer's cwd is its checkout.
# So does an extra agent's focus, which a cut name may have lost the end of.
# The kind column is empty for the plain reviewer.
reviewers_discover() { # <agents-json> -> repo<TAB>pr<TAB>pane<TAB>agent<TAB>status<TAB>backend<TAB>focus<TAB>kind
  local name pane cwd status pr repo backend focus kind rest
  while IFS=$'\t' read -r name pane cwd status backend; do
    [ -n "$name" ] && [ -n "$pane" ] || continue
    pr="${name##*-pr-}"; pr="${pr%%-*}"
    case "$pr" in ''|*[!0-9]*) continue;; esac
    rest="${name#*-pr-"$pr"-}"
    kind="${rest%%-*}" focus=""
    [ "$rest" = "$kind" ] || focus="${rest#*-}"
    [ -n "$focus" ] || [ "$kind" = qa ] || kind=""
    cwd="$(pane_cwd "$cwd")"
    repo="${cwd##*/}"
    # A reviewer's own checkout is <reviews>/<repo>-pr-<n>, an extra one's
    # <reviews>/<repo>-pr-<n>-<kind>-<focus>: the folder name carries the PR
    # (and kind and focus), and the repo is what precedes it.
    case "$repo" in
      *-pr-"$pr"-review-*|*-pr-"$pr"-qa-*)
        rest="${repo##*-pr-"$pr"-}"; kind="${rest%%-*}"
        focus="${rest#*-}"; focus="${focus%%.round.*}"
        repo="${repo%-pr-"$pr"-"$kind"-*}" ;;
      *-pr-"$pr".round.*) repo="${repo%-pr-"$pr".round.*}" ;;
      *-pr-"$pr") repo="${repo%-pr-"$pr"}" ;;
    esac
    [ -n "$repo" ] || repo="${name%-pr-*}"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$repo" "$pr" "$pane" "$name" "$status" "${backend:-herdr}" "$focus" "$kind"
  done < <(printf '%s' "${1:-}" | jq -r '.result.agents[]?
    | select(((.name // "") | test("^.+-pr-[0-9]+-(review(-[a-z0-9_-]*)?|qa(-[a-z0-9_-]*)?)$")) and ((.pane_id // "") != ""))
    | [(.name // ""), .pane_id, (.cwd // ""), (.agent_status // "unknown"), (.backend // "herdr")] | @tsv' 2>/dev/null)
  return 0
}

# herdr agent names must match [a-z][a-z0-9_-]{0,31} - no slash, no uppercase.
# The readable `repo/role` form survives as the herdr workspace label; this is
# only what the agent answers to.
_run_agent_name() { # <alias>
  cel_alias_norm "$1"   # the one rule, lib/common.sh
}

# WHO IS ALREADY STANDING HERE. An orchestrator's identity in this plane is a
# DIRECTORY, not a name: herdr can lose a name on restart, and a live pane read
# as dead invites a second one on top of it. Status 2 when the roster cannot be
# read: callers refuse admission rather than guess the directory is empty.
#
# A NAMELESS AGENT REPORTS ITS NAME AS `-`, never as an empty field: tab is an
# IFS whitespace character, so a leading empty column collapses under `read`
# and the pane id would arrive in the name's place.
_run_live_agent_in_cwd() { # <cwd> -> name<TAB>pane<TAB>status, or nothing
  local cwd="$1" roster
  have jq || return 0
  roster="$(cel_agent_list 2>/dev/null)" || return 2
  [ -n "$roster" ] || return 0
  printf '%s' "$roster" | jq -r --arg c "$cwd" \
    '[.result.agents[]? | select((.cwd // "") == $c)
      | select((.agent_status // "") != "")][0] // empty
     | [((.name // "") | if . == "" then "-" else . end),
        (.pane_id // ""), (.agent_status // "")] | @tsv' 2>/dev/null || true
}

# Renders AGENT_ARGS for a --dry-run preview: whichever element IS the body
# verbatim is replaced with its length, everything else prints as-is.
_run_dry_agent_args() {
  local out=() a
  for a in "${AGENT_ARGS[@]}"; do
    if [ "$a" = "$RUN_BODY" ]; then
      out+=("<body:${#RUN_BODY} chars>")
    else
      out+=("$a")
    fi
  done
  printf '%s' "${out[*]}"
}

# --- core: the box's coordinator ------------------------------------------
# Core is the one agent that is not IN a workspace. It coordinates across all
# of them, so resolving a workspace for it would be arbitrary: whichever
# directory the operator happened to start it from would silently become the
# default for every command that takes a --workspace. It gets a directory of
# its own instead, outside every checkout, where its notes and its role file
# live and where the guard lets it write. `cel agent start core` and `cel agent start core` start
# the same pane; its alias is `core` and its mailbox is `root` in every
# workspace.
_run_core_dir() { printf '%s' "${CEL_CORE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/cel/core}"; }

# No policy block. Every other role's body ends with the workspace's policy
# because the workspace is the thing it is bound to; core is bound to the box,
# and a policy block from an arbitrary workspace would read as authority it
# does not have.
_run_core_body() { cat "$CEL_ROOT/core/roles/core.md"; }

# CORE'S LAUNCH SETTINGS, key by key: this box's own `core:` block in the box
# config (cel_config_file; keys runtime, model, thinking, via, and - once
# gateway pools are applied - pool and overflow), else agents.yaml
# `defaults.core`. The shipped default is every box's; a box that wants core
# on another runtime or model says so in its own config and moves no other box.
_RUN_CORE_KEYS='runtime model thinking via pool overflow'
_run_core_default() { # <runtime|model|thinking|via>
  local v; v="$(cel_config_get core "$1")"
  [ -n "$v" ] || v="$(manifest_default core | jq -r --arg k "$1" '.[$k] // empty' 2>/dev/null)"
  printf '%s' "$v"
}
_run_core_source() { # <key> -> where core's value for it comes from
  if [ -n "$(cel_config_get core "$1")" ]; then printf '%s core.%s' "$(cel_config_file)" "$1"
  else printf 'agents.yaml defaults.core.%s' "$1"; fi
}

# A CORE THAT CANNOT LAUNCH IS REFUSED BY NAME, before anything moves: a box
# `core:` block that is not a block of the four keys, a runtime this plane
# does not know, or a gateway route on a runtime core has none for (omp and pi
# only: OpenCode's gateway config is per workspace, agy has none, claude and
# codex take no gateway provider). Silent on success; the reason on stdout.
_run_core_check() {
  local f k keys rt via
  f="$(cel_config_file)"
  if [ -f "$f" ]; then
    keys="$(cel_config_yq -r '.core // {} | if type == "object" then keys[] else "!" end' "$f" 2>/dev/null)" || keys=""
    for k in $keys; do
      case " $_RUN_CORE_KEYS " in
        *" $k "*) ;;
        *) [ "$k" = '!' ] && printf 'core: in %s is not a block - give it runtime, model, thinking and via keys' "$f" \
             || printf 'core.%s in %s is not a core setting (have: %s)' "$k" "$f" "${_RUN_CORE_KEYS// /, }"
           return 1 ;;
      esac
    done
  fi
  rt="$(_run_core_default runtime)"
  [ -n "$rt" ] || { printf 'agents.yaml declares no defaults.core.runtime'; return 1; }
  if ! agent_names | grep -qxF -- "$rt"; then
    printf "core's runtime '%s' (%s) is not a runtime this plane knows (have: %s)" \
      "$rt" "$(_run_core_source runtime)" "$(agent_names | tr '\n' ' ' | sed 's/ $//')"
    return 1
  fi
  via="$(_run_core_default via)"
  case "$via" in
    '') ;;
    gateway)
      case "$rt" in
        omp|pi) ;;
        *) printf "core says via: gateway (%s), which core supports on omp and pi only - its runtime is %s (%s)" \
             "$(_run_core_source via)" "$rt" "$(_run_core_source runtime)"
           return 1 ;;
      esac ;;
    *) printf "core's via '%s' (%s) is not a route - say gateway, or leave it out for the runtime's own sign-in" \
         "$via" "$(_run_core_source via)"
       return 1 ;;
  esac
}

# One line for cel doctor: what core launches with and where each setting
# came from, or why it cannot launch (status 1). `cel agent start core --dry-run` shows
# the launch line itself, the model as its gateway route spells it.
run_core_settings_line() {
  local why k v out="" box="" def=""
  if ! why="$(_run_core_check)"; then printf 'core cannot launch: %s' "$why"; return 1; fi
  for k in $_RUN_CORE_KEYS; do
    v="$(_run_core_default "$k")"
    [ -n "$v" ] || continue
    out="$out${out:+, }$k $v"
    if [ -n "$(cel_config_get core "$k")" ]; then box="$box${box:+, }$k"; else def="$def${def:+, }$k"; fi
  done
  printf 'core: %s - %s%s%s' "$out" \
    "${box:+$box from the box config $(cel_config_file) core:}" "${box:+${def:+; }}" \
    "${def:+$def from agents.yaml defaults.core}"
}

# Whether an explicit --model (or a team member's model) takes the gateway route on
# this launch: a gateway Claude spelling, once pools apply, on any launch but a
# reviewer's (which runs on pi). The general launch path gives such a launch
# PROFILE_VIA=gateway, and the member pre-check and the refusal below read the same
# answer from here, so the three cannot drift apart.
_run_model_routes_gateway() { # <role> <model>
  [ -n "$2" ] && [ "$1" != reviewer ] && gateway_pools_applied && gateway_claude_route_p "$2"
}

# THE MODEL A RECEIPT KEEPS (_REX_GATEWAY_MODEL, lib/rex.sh): once pools apply, the id this launch runs on with its pool in
# it, which its words need not name (--model ompgw-claude/<id> runs on the workspace's pool). `cel gateway pools --apply`
# judges the agent by it. Nothing before pools apply, nor for a model that is on no pool.
_run_pooled_model() { # <the model the launch resolved to>
  ! gateway_pools_applied || [ -z "$(gateway_model_pool "$1")" ] || printf '%s' "$1"
}

# CLAUDE ON THE BOX'S OWN LOGIN, REFUSED ONCE POOLS ARE APPLIED. A claude launch
# with no `via: gateway` route runs on the box's own Claude login, which belongs
# to no pool: its agent bills outside every pool, and `cel quota` finds it only
# afterwards ("not in a pool"). Once the pools are applied such a launch is
# refused here, before any role file, session claim, stop or terminal, on a dry
# run too, and the refusal names the fix. Pools not applied: nothing changes.
#   <who>      the agent's name            <role>     solo, orchestrator, lead, member or direct
#   <wsdir>    its workspace               <profile>  the profile it runs on, or "" (the role's default runtime)
#   <runtime>  the runtime it runs on      <via>      the profile's via: gateway, or empty
#   <sandbox>  the sandbox it would run in, or empty
# The last line of the refusal is the fix, on its own: a restart that is refused
# keeps that line as its reason (lib/rex.sh, the steward's owed resumes).
_run_box_login_refuse() { # <who> <role> <wsdir> <profile> <runtime> <via> [sandbox]
  local who="$1" role="$2" wsdir="$3" profile="$4" runtime="$5" via="$6" sandbox="${7:-}"
  [ "$runtime" = claude ] || return 0
  gateway_pools_applied || return 0
  # A WORKSPACE THAT CANNOT BE CHECKED refuses every Claude launch from it, whatever its profile names: the
  # settings that would say which pool it bills are the ones that cannot be read (lib/gateway.sh).
  local unchecked
  if ! unchecked="$(_gateway_settings_why "$wsdir")"; then
    # The sentence that names the workspace and the key is the LAST line: a refused restart keeps only the last line
    # (lib/rex.sh, _steward_launch_quiet).
    die "cel agent start $role: $who cannot launch on claude, and nothing was stopped, claimed, written or started.
$(_gateway_unchecked_line "$(ws_name "$wsdir")" "$unchecked")"
  fi
  [ "$via" != gateway ] || return 0
  local ws settings mapped dp pool from why fix keys
  ws="$(ws_name "$wsdir")"
  settings="$(gateway_pool_settings_json)"
  mapped="$(jq -r --arg w "$ws" '.workspace_pools[$w] // empty' <<<"$settings")"
  dp="$(jq -r '.default_pool // empty' <<<"$settings")"
  pool="$(_gateway_pool_of true "$mapped" "$dp")"
  if [ -n "$mapped" ]; then from="gateway.workspace_pools"
  elif [ -n "$dp" ]; then from="gateway.default_pool"
  else from="neither gateway.workspace_pools nor gateway.default_pool names one"; fi
  if [ -n "$sandbox" ]; then
    why="$who would run claude in sandbox $sandbox, and a claude gateway route cannot run in a sandbox yet"
    fix="run it on another runtime, or on the host with a profile that has via: gateway"
  elif [ -n "$profile" ]; then
    why="$who would run claude on the box's own login: profile $profile has no via: gateway"
    fix="add \`via: gateway\` to profile $profile in $wsdir/$(_run_profile_file "$wsdir" "$profile")"
  else
    # The role-profile keys the launch reads, in order: a product agent takes
    # solo's binding, then its orchestrator's (_cmd_run).
    case "$role" in
      solo|orchestrator) keys="role_profiles.solo or role_profiles.orchestrator" ;;
      lead) keys="role_profiles.lead, role_profiles.solo or role_profiles.orchestrator" ;;
      member) keys="role_profiles.team-$MEMBER_ROLE or role_profiles.member" ;;
      *) keys="role_profiles.$role" ;;
    esac
    why="$who would run claude on the box's own login: it names no profile, and claude is the default runtime for $role"
    fix="bind a profile with via: gateway to it ($keys) in $wsdir/workspace.yaml"
  fi
  die "cel agent start $role: $why - gateway pools are applied, so no pool would bill it.
  workspace $ws bills pool ${pool:-none} ($from)
Nothing was stopped, claimed, written or started. Fix: $fix, then run this again."
}

# The workspace file that names a profile: workspace.yaml, or workspace.local.yaml
# when only the per-box file names it (the refusal's fix points at that file).
_run_profile_file() { # <wsdir> <profile>
  _yaml_with _yaml_json "$1/workspace.yaml" jq -e --arg n "$2" "$_WS_PROFILES | has(\$n)" >/dev/null 2>&1 \
    && printf workspace.yaml || printf workspace.local.yaml
}

# A RUNTIME THAT CANNOT START REFUSES THE LAUNCH BEFORE ANYTHING MOVES. An
# npm-global runtime (pi) whose package is under a node that is no longer
# active leaves a mise shim that resolves on PATH and dies at exec with "No
# version is set for shim". Found only after the fact, a --restart had
# already closed the agent's terminal, and the relaunch's own terminal died
# with it. So it is asked first (lib/common.sh shim_dead), from the launch's
# own cwd - where the runtime really starts, a workspace mise config
# included - and refused with the fix; an absent bin keeps its existing
# refusals. A check that timed out (a hung mise) is a warning and the launch
# goes on: only a shim proven dead refuses.
# WHICH NODE IS BROKEN decides the fix. `cel setup`/`cel update` repair the
# global mise context only ($HOME); when that one runs the agent and only
# the launch directory's own mise config selects a node without it, the
# refusal names that directory and its node and gives the install that works
# there, saying setup would change nothing.
_run_runtime_runnable() { # <runtime> <cwd>
  local bin dir="$2" sd=0 why gd=0 node pkg ver cmd fix
  bin="$(agent_get "$1" bin)"
  [ -n "$bin" ] || return 0
  [ -d "$dir" ] || dir=.
  shim_dead "$bin" "$dir" || sd=$?
  case "$sd" in
    1) return 0 ;;
    2) c_warn "cel agent start: could not tell whether $bin runs ($SHIM_ERR) - launching anyway" >&2; return 0 ;;
  esac
  why="$SHIM_ERR"
  dir="$(cd "$dir" && pwd -P)"
  shim_dead "$bin" "$(shim_global_dir)" || gd=$?
  if [ "$gd" = 1 ] && [ "$dir" != "$(cd "$(shim_global_dir)" && pwd -P)" ]; then
    node="$(shim_mise_node "$dir")"
    pkg="$(agent_get "$1" npm_package)"; cmd="$(agent_get "$1" install)"
    if [ -n "$pkg" ] && [ -n "$cmd" ]; then
      # shellcheck source=lib/install.sh
      . "${BASH_SOURCE[0]%/*}/install.sh"
      ver="$(_install_agent_version "$1")"
      fix="cd $(printf '%q' "$dir") && ${cmd//\$CEL_INSTALL_VERSION/$ver}"
    else
      fix="install $bin for that node, from $dir"
    fi
    die "cel agent start: $1 cannot start in $dir - $bin is a mise shim with no version behind it there ($why): that directory's mise config selects node ${node:-<unknown>}, which lacks it. The global node runs it, and cel setup / cel update repair only the global node, so they would change nothing here. Nothing was stopped, claimed or launched. Fix: $fix (or point that mise config at a node that has it), then run this again"
  fi
  die "cel agent start: $1 cannot start - $bin is a mise shim with no version behind it ($why): its package is not installed under the active node. Nothing was stopped, claimed or launched. Fix: cel setup --agents $1 (or cel update), then run this again"
}

_run_core() { # <profile> <model-opt> <thinking-opt> <dry-run> <restart> <fresh> <force> <pane-opt>
  local profile="$1" model_opt="$2" thinking_opt="$3" dry="$4" restart="$5" fresh="$6" force="$7" pane_opt="$8"
  [ -z "$profile" ] || die "cel agent start core: --profile is meaningless without a workspace (profiles are bound per workspace) - use --model/--thinking"
  have jq || die "cel agent start core: jq is not on PATH"

  local cwd runtime model thinking via why
  cwd="$(_run_core_dir)"
  why="$(_run_core_check)" || die "cel agent start core: $why. Nothing was stopped, claimed or launched"
  runtime="$(_run_core_default runtime)"
  model="$(_run_core_default model)"; thinking="$(_run_core_default thinking)"; via="$(_run_core_default via)"
  [ -z "$model_opt" ]    || model="$model_opt"
  [ -z "$thinking_opt" ] || thinking="$thinking_opt"
  _run_runtime_runnable "$runtime" "$cwd"

  # ONE CORE PER BOX. Two would both drain root's mail and answer it twice.
  # The same refusal as an orchestrator's, on a dry run too.
  if [ "$force" -eq 0 ] && [ "$restart" -eq 0 ]; then
    local occupant oname opane
    occupant="$(_run_live_agent_in_cwd "$cwd")" || die 'cel agent start core: agent inventory is unreadable; refusing duplicate admission'
    # A Rex launch whose receipt pid went stale still occupies the directory (b158).
    [ -n "$occupant" ] || occupant="$(_rex_admission_occupant "$cwd")"
    if [ -n "$occupant" ]; then
      IFS=$'\t' read -r oname opane _ <<< "$occupant"
      [ "$oname" != "-" ] || oname="<unnamed>"
      die "cel agent start core: core is already live (pane ${opane:-?}, name $oname) - there is one per box
  Go to it:        herdr agent focus ${opane:-<pane>}
  Restart it:      cel agent start core --restart
  Or say you mean it: cel agent start core --force"
    fi
  fi

  # THROUGH THE GATEWAY when core's settings say so: the route an
  # orchestrator's `via: gateway` profile takes on the same runtime - omp's
  # scoped pool, or pi's gateway providers (its models.json written and the
  # model's registration checked below, _run_profile_gateway_setup) - fail-
  # closed on a veto. A Claude model is one model in every spelling: the
  # shipped anthropic/<id> reaches pi as ompgw-claude/<id>, omp as celgw/omp/<id>.
  local PROFILE_MODEL="$model" PROFILE_VIA="" PROFILE_VETO="" PROFILE_NOTE=""
  local PROFILE_GATEWAY_ACCOUNTS=0 PROFILE_ISOLATE="" PROFILE_THINKING="" PROFILE_WSDIR=""
  # core belongs to no workspace: PROFILE_POOL_WS "-" is the box, which the map never names,
  # so gateway.default_pool (or core.pool) gives it its pool.
  local PROFILE_POOL_WANT="" PROFILE_OVERFLOW_WANT="" PROFILE_POOL_SOURCE=core.pool PROFILE_POOL_NOTE="" PROFILE_POOL_WS=-
  ! gateway_pools_applied || { PROFILE_POOL_WANT="$(_run_core_default pool)"; PROFILE_OVERFLOW_WANT="$(_run_core_default overflow)"; }
  if [ "$via" = gateway ]; then
    PROFILE_VIA=gateway
    # a pool the model names is kept: it wins over core.pool
    local core_bare core_pool=""
    core_bare="$(gateway_model_bare_id "$model")"
    ! gateway_pools_applied || core_pool="$(gateway_model_pool "$model")"
    case "$core_bare" in claude-*) PROFILE_MODEL="${core_pool:+$core_pool/}$core_bare" ;; esac
    _profile_gateway_route_model core "$runtime"
    [ -z "$PROFILE_VETO" ] || die "cel agent start core: $PROFILE_VETO"
    model="$PROFILE_MODEL"
  fi

  [ "$dry" -eq 1 ] || mkdir -p "$cwd"

  local RUN_BODY; RUN_BODY="$(_run_core_body)"
  local AGENT_ARGS=() AGENT_ROLE_FILE=""
  # The role file keeps the `role-*.md` shape on purpose: `cel gc` tells a
  # long-lived agent from a stray one by that substring in the cmdline, and
  # core is the longest-lived pane on the box.
  _run_agent_args "$runtime" core "$RUN_BODY" "$dry" "$cwd" "$cwd/role-core.md"

  local -a PROFILE_ARGS=()
  profile_launch_args "$runtime" "$model" "$thinking"
  [ "${#PROFILE_ARGS[@]}" -eq 0 ] || AGENT_ARGS=("${PROFILE_ARGS[@]}" "${AGENT_ARGS[@]}")

  # The same guard hook as the orchestrators; lib/guard.sh holds core's rules.
  local gflag gfile
  gflag="$(agent_guard_hook "$runtime" flag)"; gfile="$(agent_guard_hook "$runtime" file)"
  if [ -n "$gflag" ] && [ -n "$gfile" ]; then
    AGENT_ARGS=("$gflag" "$CEL_ROOT/$gfile" "${AGENT_ARGS[@]}")
  fi
  _run_inbox_hook_args "$runtime"
  _run_keep_model_args "$runtime"
  _run_retry_overlay_args "$runtime" core
  _run_subagent_overlay_args "$runtime" core "$PROFILE_POOL_WS" "$model" "$PROFILE_POOL_WANT" "$PROFILE_OVERFLOW_WANT" "$PROFILE_POOL_SOURCE" "$dry"

  local -a launch_args=()
  mapfile -t launch_args < <(agent_launch_args "$runtime")
  [ "${#launch_args[@]}" -eq 0 ] || AGENT_ARGS=("${launch_args[@]}" "${AGENT_ARGS[@]}")

  # b302: the resume decision and a restart end or start what runs; the reads above must all have worked.
  cel_read_gate || return $?
  # Core resumes its conversation across a restart, as the orchestrators do.
  local RESUME_SESSION="" RESTART_PANE=""
  _run_resume_resolve core core "$cwd" "$runtime" "$pane_opt" "$restart" "$fresh" "$force" "$dry" \
    "cel agent start core" "or restart it in place: cel agent start core --restart"

  # Mail: `root` in every workspace (the inbox hook sweeps them all when the
  # identity is explicit).
  local -a GATEWAY_ENV=()
  _run_profile_gateway_setup "$runtime" core "$((1 - dry))" "$((1 - dry))"
  local envprefix dry_envprefix prefix_required=0
  # The line a restart types or scripts is built for its pane's host.
  _run_restart_backend "$RESTART_PANE" || true
  envprefix="$(_run_launch_env core "$cwd" "$AGENT_ROLE_FILE" root "$runtime")"
  dry_envprefix="$envprefix"
  if [ "${#GATEWAY_ENV[@]}" -gt 0 ]; then
    prefix_required=1
    dry_envprefix="$(GATEWAY_ENV=("OMP_GATEWAY_TOKEN=****" "CEL_SESSION_ID=****"); _run_launch_env core "$cwd" "$AGENT_ROLE_FILE" root "$runtime")"
  fi

  local _REX_RELAUNCH _REX_GATEWAY_MODEL
  _REX_RELAUNCH="$(_run_rex_relaunch)"; _REX_GATEWAY_MODEL="$(_run_pooled_model "$model")"
  # b302: the resume and the gateway's words read more; last thing before core is stopped or a pane is opened.
  cel_read_gate || return $?
  local label=celestial/core
  if [ -n "$RESTART_PANE" ]; then
    _run_restart_in_place core "$RESTART_PANE" "$label" "$envprefix" "$dry_envprefix" "$prefix_required" "$dry" core "$runtime" "$cwd"
    return $?
  fi
  if [ "${session_backend:-herdr}" = rex ]; then
    if [ "$dry" = 1 ]; then
      rex_launch_plan core "$cwd" "$label" "$(_rex_launch_line "$runtime" "$dry_envprefix" "$runtime" run)$(_run_dry_agent_args)"
    else
      _rex_launch core "$runtime" "$cwd" "$label" "$envprefix" "${AGENT_ARGS[@]}" || return $?
    fi
    return 0
  fi

  local -a CREATE_ARGS=(workspace create --cwd "$cwd" --label "$label")
  if [ "$dry" -eq 1 ]; then
    printf 'herdr %s\n' "${CREATE_ARGS[*]}"
    printf 'herdr pane send-text <pane> %s\n' "$dry_envprefix"
    printf 'herdr agent start core --kind %s --pane <pane> -- %s\n' \
      "$runtime" "$(_run_dry_agent_args)"
    return 0
  fi

  have herdr || die "cel agent start: herdr is not on PATH"
  local resp ws_id pane_id
  resp="$(herdr "${CREATE_ARGS[@]}")"
  ws_id="$(printf '%s' "$resp" | jq -r '.. | .workspace_id? // empty' | head -1)"
  pane_id="$(printf '%s' "$resp" | jq -r '.. | .pane_id? // empty' | head -1)"
  [ -n "$pane_id" ] && [ "$pane_id" != "null" ] || pane_id="${ws_id}:p1"
  _run_mark_launch "$pane_id" "$envprefix" "$prefix_required"
  _run_agent_start "$pane_id" core "$runtime" "${AGENT_ARGS[@]}"
}

# THE LINE THAT BRINGS AN AGENT BACK, recorded in its Rex receipt: after a Rex
# server restart or a managed rex upgrade (lib/rex.sh) the agent is resumed by
# running exactly this, so it comes back through the same door - same role,
# product, lane and workspace, its saved session (a launch over a dead agent
# resumes the last recorded one) and the profile/model/thinking the owner
# named. Never --restart: if anything is live there by then, the duplicate
# refusal stops the relaunch rather than killing a turn. A lane remembers its
# own profile and model beside its role file, so they are left to that memory.
# Reads the caller's (cmd_run / _run_core) resolved locals; prints a JSON array.
# --- an agent in a sandbox (cel agent start --sandbox) -------------------------------
# docs/sandboxes.md "Agents". The sandbox is the agent's for as long as its
# receipt is live: reconnecting - a Rex restart, a dropped client, the same
# line run again - finds it by owner (the agent's name), workspace and inbox
# name, resumes it if it was stopped, and never makes a second. A new one gets
# cel-agent as $CEL_ROOT/bin/cel (`create --agent` puts it in and checks its
# sha256 against the host's current copy), a git bundle of the checkout at
# /cel/work on its branch, its capped model token in state/model.env (0600,
# put in by `create`: 127.0.0.1:8318, where the host's model link listens
# inside the sandbox), and state/launch.sh, which execs the runtime with the
# agent's arguments - each one naming a host file or folder carries it in,
# as a host launch would use it, unless it would carry the host's keys.
# The runtime runs in the sandbox's tmux session `agent`; the Rex window is
# `cel sandbox attach <id> --window`.
_run_sandbox_fail() { c_err "$*" >&2; exit 1; }

# A SANDBOX THAT IS THE OWNER'S TO RESUME, from its `cel sandbox status`:
# stopped by him (from his own shell, or by its provider on its own: his
# dashboard, or a limit he set), or started at its provider and not taken as
# his. Never this host's to start again (OWNER RULE 2026-12-05). A
# stop at its provider's own lifetime timeout (Daytona v2's longest run,
# `provider_lifetime_stop`, recorded as `stopped_by` `lifetime`) is a limit
# this host set, not his: the launch line resumes it.
# A stop this host is making (`life.host_stop`, within its window) is not his either.
RUN_SANDBOX_OWNERS_JQ='.life.stopped_by == "owner" or .life.provider_stop != null or .life.provider_start != null or (.state == "running" and .provider_state == "stopped" and (.provider_lifetime_stop | not) and (.life.host_stop | not))'

# A SANDBOX RUNS THE IMAGE ITS START NAMES (--sandbox-image: a step started
# from its product's image, docs/agent-images.md "Steps start from it"): why
# it does not, from its `cel sandbox status` - its provider says it runs
# another, or names none (an unreadable status names none) - and nothing,
# failing, when it does or no image is named. Digests are said by their
# first 12 hex digits, so the reason stays one short line (a step's reason
# keeps 200 characters of it).
_run_sandbox_image_mismatch() { # <status json>
  [ -n "${sandbox_image:-}" ] || return 1
  local have want; have="$(jq -r '.provider_image // empty' <<<"$1")"
  [ "$have" != "$sandbox_image" ] || return 1
  want="${sandbox_image#sha256:}"
  if [ -n "$have" ] && [ "${sandbox_image#sha256:}" = "$sandbox_image" ]; then
    # a snapshot's name, said whole. A step asks for the default, so a sandbox
    # made before a refresh or push moved it runs an older one: said, as is
    # what moves it, without claiming the name asked for was a step's
    printf 'its provider says sandbox %s runs image %s, not %s, the image asked for (a step asks for the default, which a refresh or push moves)' "$(jq -r .id <<<"$1")" "$have" "$sandbox_image"
  elif [ -n "$have" ]; then
    have="${have#sha256:}"
    printf 'its provider says sandbox %s runs image %s, not %s' "$(jq -r .id <<<"$1")" "${have:0:12}" "${want:0:12}"
  else
    printf 'its provider names no image for sandbox %s (%s), so it is not shown to run %s' \
      "$(jq -r .id <<<"$1")" "$(jq -r '.provider_state // "not live"' <<<"$1")" "${want:0:12}"
  fi
}

# With --continue (a sandbox it ran in before: reconnected, resumed), the
# runtime takes up its conversation (launch.sh --continue);
# agentlife::relaunch starts it the same way when the lifecycle resumes it.
_run_sandbox_start() { # <id> [--continue] - the runtime, in tmux session `agent`, with the host terminal's terminfo
  "$CEL_ROOT/bin/cel" sandbox exec "$1" --workdir /cel -- \
    sh -c 'if [ -d "$CEL_ROOT/state/terminfo" ]; then export TERMINFO="$CEL_ROOT/state/terminfo"; fi
      exec tmux new-session -d -s agent -x 220 -y 50 bash "$CEL_ROOT/state/launch.sh" "$@"' sh ${2:+"$2"} >/dev/null \
    || _run_sandbox_fail "cel agent start --sandbox: the agent did not start in sandbox $1 (tmux)"
}

# HOST HOOKS STAY ON THE HOST. A runtime's guard and inbox hooks (pi's
# --extension, omp's --hook, claude's --settings that registers hooks) are
# host code: the files they load beside them are not in a sandbox, and
# cel-agent carries the mail there. A sandboxed launch never gets them, and
# says what it left out.
_run_sandbox_left_out() { # <what>
  printf '  cel agent start --sandbox: not passed in: %s (a host hook: host hooks do not run in a sandbox, and cel-agent carries its mail)\n' "$*" >&2
}

# The runtime-wide launch flags of a sandboxed launch: all but a --settings,
# the way claude registers its host hooks. Reads and rewrites the caller's
# launch_args.
_run_sandbox_launch_args() {
  local -a kept=()
  local i=0 n="${#launch_args[@]}"
  while [ "$i" -lt "$n" ]; do
    case "${launch_args[$i]}" in
      --settings) _run_sandbox_left_out "--settings (its hooks)"; i=$((i + 2)); continue ;;
      --settings=*) _run_sandbox_left_out "--settings= (its hooks)" ;;
      *) kept+=("${launch_args[$i]}") ;;
    esac
    i=$((i + 1))
  done
  launch_args=("${kept[@]}")
}

# THE MODEL IN A SANDBOX. The runtime there reaches the model proxy at
# 127.0.0.1:8318 (model.env), not this host's gateway, so a profile's
# gateway model (ompgw-claude/claude-opus-5-5) is the bare id the proxy
# serves, which --sandbox-models must name. pi names it through the provider
# its models config inside gives it (_run_sandbox_pi_models); claude takes
# the id. Refused before anything is made.
_run_sandbox_model() { # <runtime> <model> <sandbox-models> -> the caller's launch_model: the model as the runtime names it inside
  local rt="$1" m="$2" list="$3" id x ok=0
  [ -n "$m" ] || return 0
  # a pool's id is <pool>/<id> at the gateway, and so at the proxy too
  local pool; pool="$(gateway_model_pool "$m")"
  id="${pool:+$pool/}${m##*/}"
  IFS=, read -ra _sbx_ids <<<"$list"
  for x in "${_sbx_ids[@]}"; do x="${x//[[:space:]]/}"; [ "$x" != "$id" ] || ok=1; done
  [ "$ok" = 1 ] || die "cel agent start --sandbox: the model $m is $id at the sandbox's proxy, and --sandbox-models ($list) does not name it: its capped token could not use it - nothing was made"
  case "$rt" in
    pi) if [[ "$id" =~ $GATEWAY_CODEX_ID_RE ]]; then launch_model="cel-proxy-openai/$id"; else launch_model="cel-proxy/$id"; fi ;;
    claude) launch_model="$id" ;;
    *) die "cel agent start --sandbox: runtime $rt has no way to name a model at the sandbox's proxy (pi and claude have) - nothing was made" ;;
  esac
}

# pi's models config in a sandbox ($CEL_ROOT/state/pi, its agent dir): the
# proxy as two providers, Anthropic's messages API at 127.0.0.1:8318 and
# OpenAI's responses API at 127.0.0.1:8318/v1, each with the models
# --sandbox-models names (their sizes and thinking as this host's pi knows
# them). The key is the NAME of model.env's variable, sent as a bearer token;
# the token itself is written nowhere else. The session tag is the agent's name,
# as for one on this host (_run_gateway_env); the proxy passes it on.
_run_sandbox_pi_models() { # <sandbox-models> <agent-name> -> models.json
  local host x
  local -a ids=()
  IFS=, read -ra _sbx_ids <<<"$1"
  for x in "${_sbx_ids[@]}"; do x="${x//[[:space:]]/}"; [ -z "$x" ] || ids+=("$x"); done
  host="$(gateway_pi_dir 2>/dev/null)/models.json"
  [ -s "$host" ] && jq -e 'type == "object"' "$host" >/dev/null 2>&1 || host=/dev/null
  jq -n --arg re "$GATEWAY_CODEX_ID_RE" --arg tag "$2" --slurpfile host "$host" '
    {"x-session-id": $tag} as $headers
    | ([$host[0].providers // {} | .[] | .models[]?]) as $known
    | def entry($id): (($known | map(select(.id == $id)) | .[0]) // {id: $id}) | del(.api);
    ([$ARGS.positional[] | select(test($re) | not) | entry(.)]) as $claude
    | ([$ARGS.positional[] | select(test($re)) | entry(.)]) as $codex
    | {providers: ({}
      + (if ($claude | length) > 0 then {"cel-proxy": {
          name: "cel model proxy (anthropic)", baseUrl: "http://127.0.0.1:8318", api: "anthropic-messages",
          apiKey: "$ANTHROPIC_AUTH_TOKEN", authHeader: true, headers: $headers, models: $claude}} else {} end)
      + (if ($codex | length) > 0 then {"cel-proxy-openai": {
          name: "cel model proxy (openai)", baseUrl: "http://127.0.0.1:8318/v1", api: "openai-responses",
          apiKey: "$OPENAI_API_KEY", authHeader: true, headers: $headers, models: $codex}} else {} end))}' --args "${ids[@]}"
}

# KEYS STAY ON THE HOST: a sandbox is scaling compute, and its agent is
# treated like one on the host - except that no machine away from the host
# holds any of its keys. The places they live, one real path a line: the
# gateway key and Celestial's state (cel state folders, forge tokens), SSH
# and git credentials, the agent runtimes' logins (claude, pi, codex), cloud
# and registry logins (aws, gcloud, docker, 1Password, kube) and package
# registry tokens (npm, PyPI). A workspace's env.local is one by its name.
_run_sandbox_secret_roots() {
  local c="${XDG_CONFIG_HOME:-$HOME/.config}" s
  for s in "$HOME/.ssh" "$HOME/.git-credentials" "$HOME/.netrc" \
    "$c/cel" "${XDG_DATA_HOME:-$HOME/.local/share}/cel" "${XDG_STATE_HOME:-$HOME/.local/state}/cel" \
    ${CEL_GATEWAY_STATE:+"$CEL_GATEWAY_STATE"} \
    "$HOME/.claude/.credentials.json" "$HOME/.claude/credentials.json" "$HOME/.pi/agent" "$HOME/.codex/auth.json" \
    "$HOME/.aws" "$HOME/.docker/config.json" "$HOME/.kube/config" "$HOME/.npmrc" "$HOME/.pypirc" \
    "$c/gh" "$c/gcloud" "$c/op" "$HOME/.config/gh" "$HOME/.config/gcloud" "$HOME/.config/op"; do
    realpath -m -- "$s"
  done
}

_run_sandbox_secret() { # <real path> - is it one of those places, or inside one?
  local p="$1" s
  [ "${p##*/}" != env.local ] || return 0
  [ -n "${_SBX_KEY_ROOTS+x}" ] || mapfile -t _SBX_KEY_ROOTS < <(_run_sandbox_secret_roots)
  for s in "${_SBX_KEY_ROOTS[@]}"; do
    if [ "$p" = "$s" ] || [[ "$p" == "$s"/* ]]; then return 0; fi
  done
  return 1
}

# Each argument naming a host file or folder goes in with the launch (the
# role file, Celestial's own configs, the workspace's skills, the runtime's
# settings) - unless it would carry a key, which refuses the whole launch.
# A folder is refused when a key lives inside it or anything in it leads to
# one (its links are followed, as the copy follows them).
_run_sandbox_arg_file() { # <arg> -> the host file or folder to copy, or nothing; exit on a refused one
  local a="$1" f="" real s
  case "$a" in
    /*) f="$a" ;;
    --*=/*) f="${a#*=}" ;;
  esac
  [ -n "$f" ] && [ -e "$f" ] || return 0
  real="$(realpath -e -- "$f")"
  _run_sandbox_secret "$real" \
    && _run_sandbox_fail "cel agent start --sandbox: the agent's arguments name $f, which holds the host's keys; keys stay on the host - nothing was made"
  if [ -d "$real" ]; then
    while IFS= read -r s; do
      [[ "$s" != "$real"/* ]] \
        || _run_sandbox_fail "cel agent start --sandbox: the agent's arguments name $f, and the host's keys are inside it ($s); keys stay on the host - nothing was made"
    done < <(_run_sandbox_secret_roots)
    # Every path in it, resolved as the copy will follow it (one realpath).
    while IFS= read -r -d '' s; do
      ! _run_sandbox_secret "$s" \
        || _run_sandbox_fail "cel agent start --sandbox: the agent's arguments name $f, and something in it leads to $s, the host's keys; keys stay on the host - nothing was made"
    done < <(find -L "$real" -print0 2>/dev/null | xargs -0r realpath -mz --)
  fi
  printf '%s' "$f"
}

# THE PRODUCT'S REPO A SANDBOXED AGENT WORKS IN (docs/sandboxes.md "Agents"):
# --repo names it, and it must be one of the product's repos; with none
# named, the product's only repo. A product of several repos names one - a
# guess is never made, and nothing is started. Prints the repo's folder.
_run_sandbox_repo() { # <wsdir> <product> <repo|""> -> the repo's folder, or fails saying why
  local wsdir="$1" product="$2" repo="$3" repos list
  repos="$(ws_product_repos "$wsdir" "$product")"
  list="$(paste -sd, - <<<"$repos" | sed 's/,/, /g')"
  if [ -z "$repo" ]; then
    [ "$(grep -c . <<<"$repos")" = 1 ] \
      || { echo "$product has $(grep -c . <<<"$repos") repos ($list): name the one its sandboxed agent works in (--repo)"; return 1; }
    repo="$repos"
  elif ! grep -qxF -- "$repo" <<<"$repos"; then
    echo "$repo is not a repo of $product (its repos: $list)"
    return 1
  fi
  printf '%s' "$wsdir/repos/$repo"
}

# THE BASE A SANDBOXED AGENT STARTS FROM (docs/sandboxes.md "Agents"): the
# branch base_ref names on the repo's origin (a step's intake handed over, or
# a lane's --base-ref; origin/ optional), else the repo's default branch
# (repo_default_ref). Only what origin already has is read - nothing is
# fetched. Prints "<branch> <origin ref>", or fails saying why.
_run_sandbox_base() { # <repo folder> <base_ref|""> -> "<branch> <origin ref>"
  local dir="$1" want="$2" ref top
  # Its own checkout, not one git finds above it: a repos/<name> folder that
  # lost its .git would otherwise resolve to the workspace's repository.
  top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" \
    && [ "$top" = "$(cd "$dir" && pwd -P)" ] \
    || { echo "$dir is not a git checkout"; return 1; }
  if [ -z "$want" ]; then
    ref="$(repo_default_ref "$dir")" \
      || { echo "$(basename "$dir") has no default branch on its origin (origin/HEAD, origin/main or origin/master): name the base with --base-ref"; return 1; }
    printf '%s %s' "${ref#origin/}" "$ref"
    return 0
  fi
  want="${want#origin/}"
  git check-ref-format --branch "$want" >/dev/null 2>&1 \
    || { echo "base_ref '$want' is not a branch name"; return 1; }
  git -C "$dir" rev-parse --verify -q "refs/remotes/origin/$want^{commit}" >/dev/null \
    || { echo "$(basename "$dir") has no origin/$want (base_ref '$want'): fetch it there first"; return 1; }
  printf '%s origin/%s' "$want" "$want"
}

_run_sandbox_up() ( # provider name ws inbox-me repo-dir base-ref runtime env-role models tokens requests ttl args... -> the sandbox id
  local provider="$1" name="$2" ws="$3" me="$4" repo_dir="$5" base_ref="$6" rt="$7" env_role="$8" models="$9" tokens="${10}" requests="${11}" ttl="${12}"
  shift 12
  local cel="$CEL_ROOT/bin/cel" id state out bin tmp base branch work ref sha a want have agent_bin host_repo cont="" st why
  # Refused before anything is made.
  for a in "$@"; do _run_sandbox_arg_file "$a" >/dev/null; done
  bin="$(agent_get "$rt" bin)"
  cel_read_gate || exit $?
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  # THE LAUNCH, written by this cel each time the agent starts - in a new
  # sandbox, and in one resumed or restarted whose tmux session is gone - so
  # a sandbox made by an older cel starts from the current launch. It writes
  # only $CEL_ROOT/state (the host terminal's terminfo, the runtime's models
  # config, the agent's argument files, launch.sh); the checkout and anything
  # else under /cel stay as they are. <fail> says why and stops: a new
  # sandbox is destroyed with it, a resumed one never.
  _launch() { # <fail> <args...>
    local fail="$1" i=0 a f n ti hk
    local -a hook_args=()
    shift
    "$cel" sandbox exec "$id" --workdir /cel -- sh -c 'command -v "$1"' sh "$bin" >/dev/null 2>&1 \
      || "$fail" "cel agent start --sandbox: $provider's sandbox has no $bin for runtime $rt"
    ti="$("$cel" sandbox terminfo "$id" 2>&1)" || "$fail" "cel agent start --sandbox: the terminal could not be given to sandbox $id: $ti"
    if [ "$(jq -r '.term // empty' <<<"$ti")" != "" ] && [ "$(jq -r '.terminfo // empty' <<<"$ti")" = "" ]; then
      printf '  cel agent start --sandbox: TERM %s: %s - the agent'"'"'s terminal is %s in sandbox %s\n' \
        "$(jq -r .term <<<"$ti")" "$(jq -r .why <<<"$ti")" "$(jq -r .fallback <<<"$ti")" "$id" >&2
    fi
    if [ "$rt" = pi ]; then
      _run_sandbox_pi_models "$models" "$name" >"$tmp/models.json" \
        && "$cel" sandbox put "$id" "$tmp/models.json" /cel/state/pi/models.json --mode 0600 >/dev/null \
        || "$fail" "cel agent start --sandbox: pi's models config could not be put in"
    fi
    # THE INBOX WAKE IN THE SANDBOX: the runtime's own hooks, which cel-agent
    # carries (the host's files, byte for byte) and writes under
    # $CEL_ROOT/state/hooks; the arguments that load them come back with
    # paths relative to $CEL_ROOT. A runtime with none reads its mail when it
    # takes a turn, and that is said.
    hk="$("$cel" sandbox exec "$id" --workdir /cel -- ./bin/cel hooks write "$rt" 2>/dev/null | jq -r .stdout)" \
      && mapfile -t hook_args < <(jq -er '.args[]' <<<"$hk" 2>/dev/null) && jq -e '.args' <<<"$hk" >/dev/null 2>&1 \
      || "$fail" "cel agent start --sandbox: cel-agent could not write the in-sandbox hooks for $rt in sandbox $id"
    [ "${#hook_args[@]}" -gt 0 ] \
      || printf '  cel agent start --sandbox: runtime %s has no in-sandbox inbox wake; it reads its mail when it takes a turn\n' "$rt" >&2
    # The launch script: the model token (model.env), then the runtime and
    # its arguments. `launch.sh --continue` (a runtime started again in a
    # sandbox it ran in) passes the runtime's --continue, which takes up the
    # newest conversation in /cel/work - the agent's own, the only one there -
    # and leaves out a lane's first-turn kickoff (_run_lane_kickoff).
    local kick=""
    for a in "$@"; do case "$a" in "You have just started as "*) kick="$a" ;; esac; done
    {
      printf '#!/bin/bash\n# cel agent start --sandbox: the model token, then the runtime.\n'
      printf 'set -a; . "$CEL_ROOT/state/model.env"; set +a\n'
      printf 'export CEL_ROLE=%q CEL_AGENT_NAME=%q\n' "$env_role" "$name"
      printf 'if [ -d "$CEL_ROOT/state/terminfo" ]; then export TERMINFO="$CEL_ROOT/state/terminfo"; fi\n'
      [ "$rt" != pi ] || printf 'export PI_CODING_AGENT_DIR="$CEL_ROOT/state/pi"\n'
      # omp's built-in `timeout` off, as on the host (_run_launch_env)
      [ "$rt" != omp ] || printf 'export PI_DISABLE_TIMEOUT_BUILTIN=1\n'
      printf 'export CEL_IN_SANDBOX=1\n'
      # The runtime's pid, for its hooks: this script becomes it (exec).
      printf 'export CEL_AGENT_PID=$$\n'
      printf 'c=() first=(%q)\n[ "${1:-}" != --continue ] || { c=(--continue); first=(); }\n' "$kick"
      printf 'cd "$CEL_ROOT/work"\nexec %q "${c[@]}"' "$bin"
      for a in "${hook_args[@]}"; do
        case "$a" in state/*) printf ' "$CEL_ROOT"/%q' "$a" ;; *) printf ' %q' "$a" ;; esac
      done
      for a in "$@"; do
        f="$(_run_sandbox_arg_file "$a")"
        if [ -n "$f" ]; then
          n="${f%/}"; n="$i-${n##*/}"
          if [ -d "$f" ]; then
            # A folder goes in as one tar, its links followed, unpacked in place.
            tar -C "$f" -chf "$tmp/$n.tar" . 2>/dev/null || "$fail" "cel agent start --sandbox: $f could not be packed"
            "$cel" sandbox put "$id" "$tmp/$n.tar" "/cel/state/args/$n.tar" >/dev/null \
              && "$cel" sandbox exec "$id" --workdir /cel -- sh -c \
                'rm -rf "state/args/$1" && mkdir -p "state/args/$1" && tar -xf "state/args/$1.tar" -C "state/args/$1" && rm -f "state/args/$1.tar"' \
                sh "$n" >/dev/null || "$fail" "cel agent start --sandbox: $f could not be put in"
          else
            "$cel" sandbox put "$id" "$f" "/cel/state/args/$n" >/dev/null \
              || "$fail" "cel agent start --sandbox: $f could not be put in"
          fi
          printf '  cel agent start --sandbox: copied %s into sandbox %s\n' "$f" "$id" >&2
          if [ "$f" = "$a" ]; then printf ' "$CEL_ROOT"/state/args/%q' "$n"
          else printf ' %q"$CEL_ROOT"/state/args/%q' "${a%%=*}=" "$n"; fi
        elif [ -n "$kick" ] && [ "$a" = "$kick" ]; then
          printf ' "${first[@]}"'
        else
          printf ' %q' "$a"
        fi
        i=$((i + 1))
      done
      printf '\n'
    } >"$tmp/launch.sh"
    "$cel" sandbox put "$id" "$tmp/launch.sh" /cel/state/launch.sh --mode 0755 >/dev/null \
      || "$fail" "cel agent start --sandbox: the launch script could not be put in"
    _run_sandbox_start "$id" ${cont:+--continue}
  }
  id="$("$cel" sandbox list --owner "$name" | jq -r --arg p "$provider" --arg w "$ws" --arg a "$me" \
    '[.[] | select(.provider == $p and .purpose == "agent" and .workspace == $w and .agent == $a
       and (.state == "running" or .state == "stopped"))] | sort_by(.created_at) | last | .id // empty')" \
    || _run_sandbox_fail "cel agent start --sandbox: cannot list $name's sandboxes"
  if [ -n "$id" ]; then
    st="$("$cel" sandbox status "$id")" || _run_sandbox_fail "cel agent start --sandbox: cannot read sandbox $id"
    state="$(jq -r .state <<<"$st")"
    # Stopped by the owner (from his own shell, or by its provider on its
    # own: his dashboard, or a limit he set), or started at its provider by
    # someone not put to him: his to resume - with --owner from his own
    # terminal, or (Daytona v0) at its dashboard - never this line's,
    # --restart or not. On Daytona v2 his dashboard start cannot be known
    # for his (docs/sandboxes.md "Daytona v2"), so only the first is named.
    if jq -e "$RUN_SANDBOX_OWNERS_JQ" <<<"$st" >/dev/null; then
      local how="cel sandbox resume $id --owner from his own terminal"
      if [ "$provider" = daytona ] && [ "$(jq -r '.api // "v0"' <<<"$st")" = v0 ]; then
        how="by its start in the Daytona dashboard, or $how"
      fi
      _run_sandbox_fail "cel agent start --sandbox: sandbox $id was stopped by the owner: it stays stopped until the owner resumes it - $how"
    fi
    # A start that names an image (--sandbox-image): the sandbox found must
    # run it, as its provider says; one running another is refused and left
    # as it is (it may hold work).
    why="$(_run_sandbox_image_mismatch "$st")" \
      && _run_sandbox_fail "cel agent start --sandbox: refused - $why; the sandbox is left as it is"
    # Stopped - by this host, or at its provider's lifetime timeout, which
    # the resume records first: started again.
    if [ "$state" = stopped ] || [ "$(jq -r '.provider_state // ""' <<<"$st")" = stopped ]; then
      "$cel" sandbox resume "$id" >/dev/null || _run_sandbox_fail "cel agent start --sandbox: sandbox $id is stopped and did not resume"
    fi
    # The line's caps apply to the reused sandbox where they are higher than
    # its own (never lower): a token near its cap gets more by running the
    # line again with a bigger --sandbox-max-tokens. The token is unchanged.
    out="$("$cel" sandbox caps "$id" --only-raise --per-day --max-tokens "$tokens" --max-requests "$requests" \
      --token-ttl "$ttl" --ttl "$ttl")" \
      || _run_sandbox_fail "cel agent start --sandbox: the caps of sandbox $id could not be applied"
    if [ "$(jq '.changed | length' <<<"$out")" -gt 0 ]; then
      c_ok "sandbox $id caps raised: $(jq -r '[.changed[] as $k | "\($k) \(.old[$k]) -> \(.new[$k])"] | join(", ")' <<<"$out")" >&2
    fi
    # Its cel-agent is the host's current one, or is put in again and checked.
    agent_bin="${XDG_DATA_HOME:-$HOME/.local/share}/cel/bin/current/cel-agent"
    want="$(sha256sum "$agent_bin" 2>/dev/null | cut -d' ' -f1)"
    have="$("$cel" sandbox exec "$id" --workdir /cel -- sha256sum bin/cel 2>/dev/null | jq -r '.stdout' | cut -d' ' -f1)"
    if [ -n "$want" ] && [ "$have" != "$want" ]; then
      "$cel" sandbox put "$id" "$agent_bin" /cel/bin/cel --mode 0755 >/dev/null \
        || _run_sandbox_fail "cel agent start --sandbox: the current cel-agent could not be put into $id"
      have="$("$cel" sandbox exec "$id" --workdir /cel -- sha256sum bin/cel | jq -r '.stdout' | cut -d' ' -f1)"
      [ "$have" = "$want" ] || _run_sandbox_fail "cel agent start --sandbox: cel-agent in $id does not match the host's after it was put in again"
      "$cel" sandbox exec "$id" --workdir /cel -- ./bin/cel version --json >/dev/null \
        || _run_sandbox_fail "cel agent start --sandbox: the current cel-agent does not answer in $id"
      c_ok "cel-agent in $id brought up to the host's ($want)" >&2
    fi
    # --restart: the runtime in it goes first, so it starts again below.
    if [ "${sandbox_restart:-0}" = 1 ]; then
      "$cel" sandbox exec "$id" --workdir /cel -- tmux kill-session -t agent >/dev/null 2>&1 || true
      printf '  cel agent start --sandbox: stopped the runtime in sandbox %s, to start it again\n' "$id" >&2
    fi
    # The agent is still in its tmux session unless the sandbox restarted;
    # if it is gone, it starts again from the launch this cel writes, taking
    # up its conversation - unless --restart asked for a fresh start.
    [ "${sandbox_restart:-0}" = 1 ] || cont=1
    "$cel" sandbox exec "$id" --workdir /cel -- tmux has-session -t agent >/dev/null 2>&1 \
      || _launch _run_sandbox_fail "$@"
    printf '%s' "$id"
    exit 0
  fi
  # The base the checkout starts from (_run_sandbox_base), checked before the
  # sandbox is made so a refusal leaves nothing behind. Its work is saved into
  # the product's repo - never the workspace's (docs/sandboxes.md "Idle, expiry
  # and resume").
  base="$(_run_sandbox_base "$repo_dir" "$base_ref")" || _run_sandbox_fail "cel agent start --sandbox: $base"
  branch="${base%% *}" ref="${base#* }"
  # THE SANDBOX'S BRANCH (docs/pipelines.md "Where a step runs"): a run's
  # sandbox is on the run's branch, never the base's. A later round starts
  # from that branch where origin has it, so its work continues and its PR is
  # updated; else from the base. Without --sandbox-branch it is the base.
  work="${sandbox_branch:-$branch}"
  # A run's branch that origin does not have yet is cut from the base here (cut_from_base, recorded below); one origin has is continued from there.
  cut_from_base=""
  if [ -n "${sandbox_branch:-}" ] && git -C "$repo_dir" rev-parse --verify -q "refs/remotes/origin/$sandbox_branch^{commit}" >/dev/null; then
    ref="origin/$sandbox_branch"
  elif [ -n "${sandbox_branch:-}" ]; then
    cut_from_base=1
  fi
  host_repo="$(git -C "$repo_dir" rev-parse --show-toplevel)"
  out="$("$cel" sandbox create --provider "$provider" --owner "$name" --workspace "$ws" --agent "$me" --purpose agent \
    --ttl "$ttl" --models "$models" --max-requests "$requests" --max-tokens "$tokens" --per-day \
    --branch "$work" ${host_repo:+--host-repo "$host_repo"} ${sandbox_image:+--image "$sandbox_image"} \
    ${sandbox_size:+--size "$sandbox_size"})" \
    || _run_sandbox_fail "cel agent start --sandbox: no sandbox was made on $provider"
  id="$(jq -r .id <<<"$out")"
  # Anything that fails from here leaves a sandbox no agent runs in: it goes,
  # with nothing of its own to save.
  _gone() { "$cel" sandbox destroy "$id" --discard >/dev/null 2>&1; _run_sandbox_fail "$@ (sandbox $id destroyed)"; }
  # Made from the image it names, as its provider says - before anything
  # goes in.
  if [ -n "${sandbox_image:-}" ]; then
    st="$("$cel" sandbox status "$id")" || _gone "cel agent start --sandbox: refused - sandbox $id could not be read to check its image"
    why="$(_run_sandbox_image_mismatch "$st")" && _gone "cel agent start --sandbox: refused - $why"
  fi
  # The checkout: the start ref as a git bundle, with the base branch too (a
  # later round of a run starts from its own branch, and the bundle's checks
  # read the base). The sandbox gets both as origin/<name> and checks out its
  # work branch at the start commit: the run's branch, else the base branch.
  sha="$(git -C "$repo_dir" rev-parse --verify -q "$ref^{commit}")" || _gone "cel agent start --sandbox: $ref has no commit in $repo_dir"
  local -a refs=("refs/remotes/$ref")
  [ "$ref" = "origin/$branch" ] || refs+=("refs/remotes/origin/$branch")
  git -C "$repo_dir" bundle create -q "$tmp/checkout.bundle" "${refs[@]}" \
    || _gone "cel agent start --sandbox: git bundle of $ref in $repo_dir failed"
  "$cel" sandbox put "$id" "$tmp/checkout.bundle" /cel/in/checkout.bundle >/dev/null \
    || _gone "cel agent start --sandbox: the checkout could not be put in"
  "$cel" sandbox exec "$id" --workdir /cel -- sh -c \
    'git init -q work && git -C work remote add origin "$PWD/in/checkout.bundle" && git -C work fetch -q origin "+refs/remotes/origin/*:refs/remotes/origin/*" && git -C work checkout -q -B "$1" "$2"' \
    sh "$work" "$sha" >/dev/null || _gone "cel agent start --sandbox: the checkout did not start in the sandbox"
  # THE RUN'S BASE, PINNED (lib/pipeline.sh pipeline_bring_out): the commit a run's branch is cut from is recorded under the branch, so its bring-out collects against that commit however far origin/<base> has moved on. Only a branch cut here records it; a later round starts from the branch's own origin and keeps the record.
  if [ -n "$cut_from_base" ]; then
    git -C "$repo_dir" update-ref "refs/cel-sandbox/bases/$work" "$sha" \
      || _gone "cel agent start --sandbox: the base of $work could not be recorded in $repo_dir"
  fi
  _launch _gone "$@"
  printf '%s' "$id"
)

# A Rex receipt's relaunch line: the role, product, lane, workspace, Rex and
# the profile/model/thinking the owner named - for a lane, the profile it
# runs on, named or remembered, so the line says what it runs on (a Rex
# restore runs it; the steward's fix for an agent in a sandbox prints it).
# A lane's model stays with the lane's memory (launch-model): a live switch
# remembered after this line was recorded must not be undone by it.
_run_rex_relaunch() {
  local -a line=(agent start)
  case "$role" in
    core) line+=(core) ;;
    lead) line+=(lead --product "$product") ;;
    *) if [ "${solo_forced:-0}" = 1 ]; then line+=(solo); else line+=(orchestrator); fi
       line+=(--product "$product")
       [ -z "${lane:-}" ] || line+=(--lane "$lane") ;;
  esac
  [ "$role" = core ] || line+=(--workspace "${workspace:-$(ws_name "$wsdir")}")
  line+=(--session-backend rex)
  [ -z "${profile_opt:-}" ] || line+=(--profile "$profile_opt")
  [ -n "${lane:-}" ] || [ -z "${model_opt:-}" ] || line+=(--model "$model_opt")
  [ -z "${thinking_opt:-}" ] || line+=(--thinking "$thinking_opt")
  [ -z "${sandbox:-}" ] || line+=(--sandbox "$sandbox" --sandbox-models "$sandbox_models" \
    --sandbox-max-tokens "$sandbox_tokens" --sandbox-max-requests "$sandbox_requests" --sandbox-ttl "$sandbox_ttl")
  [ -z "${sandbox_image:-}" ] || line+=(--sandbox-image "$sandbox_image")
  [ -z "${sandbox_size:-}" ] || line+=(--sandbox-size "$sandbox_size")
  # A sandboxed agent's repo and base, as named: a restore starts it again on
  # the same checkout (_run_sandbox_repo refuses a product of several without).
  [ -z "${sandbox:-}" ] || [ -z "${repo:-}" ] || line+=(--repo "$repo")
  [ -z "${sandbox:-}" ] || [ -z "${base_ref:-}" ] || line+=(--base-ref "$base_ref")
  [ -z "${sandbox:-}" ] || [ -z "${sandbox_branch:-}" ] || line+=(--sandbox-branch "$sandbox_branch")
  # Not `jq --args`: jq still parses a `--model` after it as its own option.
  printf '%s\0' "${line[@]}" | jq -Rsc 'split("\u0000") | .[:-1]'
}

# --- resuming the orchestrators ----------------------------------------------
# A restart keeps the conversation: a resume always names the exact session
# recorded for the pane, never omp's --continue, which takes the newest
# session in the cwd - not necessarily this agent's.

# The last session seen for each orchestrator DIRECTORY - identity here
# is a directory, not a name (see _run_live_agent_in_cwd) - so an
# orchestrator that died can be brought back into its own conversation.
# Each entry is {session, runtime}: only the runtime that wrote a session can
# resume it. Older entries are a bare session string. Its path:
# _run_sessions_file (lib/rex.sh, which the herdr check reads it through).

_run_sessions_record() ( # <cwd> <session> [runtime]; lock the whole shared map update
  local f tmp cur fd
  [ -n "${1:-}" ] && [ -n "${2:-}" ] || return 0
  ! native_session_is_subagent "$2" || return 0
  f="$(_run_sessions_file)"
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  exec {fd}>"$f.lock" || return 0
  flock -w 10 "$fd" || return 0
  cur="$(jq -c 'if type == "object" then . else {} end' "$f" 2>/dev/null)" || cur='{}'
  [ -n "$cur" ] || cur='{}'
  tmp="$(mktemp "$f.tmp.XXXXXX" 2>/dev/null)" || return 0
  if printf '%s' "$cur" | jq -c --arg c "$1" --arg s "$2" --arg r "${3:-}" '.[$c] = {session: $s, runtime: $r}' > "$tmp"; then
    mv -f -- "$tmp" "$f"
  else
    rm -f -- "$tmp"
  fi
  return 0
)

# An agent that is gone for good leaves no session to resume: its rows - each
# folder given, and any below one - go from the map, under the same lock.
_run_sessions_forget() ( # <dir>...; 0 once no row of them is left
  local f tmp cur fd
  f="$(_run_sessions_file)"
  [ -f "$f" ] || return 0
  exec {fd}>"$f.lock" || return 1
  flock -w 10 "$fd" || return 1
  cur="$(jq -c 'if type == "object" then . else {} end' "$f" 2>/dev/null)" || return 1
  printf '%s' "$cur" | jq -e '[keys[] | select(. as $k | any($ARGS.positional[]; . as $d | $k == $d or ($k | startswith($d + "/"))))] | length == 0' \
    --args "$@" >/dev/null && return 0
  tmp="$(mktemp "$f.tmp.XXXXXX" 2>/dev/null)" || return 1
  printf '%s' "$cur" | jq -c 'with_entries(select(.key as $k | all($ARGS.positional[]; . as $d | $k != $d and ($k | startswith($d + "/") | not))))' \
    --args "$@" > "$tmp" && mv -f -- "$tmp" "$f" || { rm -f -- "$tmp"; return 1; }
)

_run_sessions_last() { # <cwd> -> session, or nothing
  jq -r --arg c "$1" '.[$c] // empty | if type == "object" then (.session // empty) else . end' "$(_run_sessions_file)" 2>/dev/null || true
}

_run_sessions_last_runtime() { # <cwd> -> runtime that recorded it, or nothing
  jq -r --arg c "$1" '.[$c] // empty | if type == "object" then (.runtime // empty) else empty end' "$(_run_sessions_file)" 2>/dev/null || true
}

# Remember the session of every live core/orchestrator/lead in a roster. Cheap, so
# the steward calls it every tick: the record is what makes "resume the last
# session" possible after the agent is gone.
run_sessions_note_roster() { # <agents-json>
  local cwd sess rt
  while IFS=$'\t' read -r cwd sess rt; do
    [ -n "$cwd" ] && [ -n "$sess" ] && _run_sessions_record "$cwd" "$sess" "$rt"
  done < <(printf '%s' "${1:-}" | jq -r '.result.agents[]?
    | select((.name // "") | test("-orch$|-lead$|^core$"))
    | select((.agent_session.value // "") != "")
    | [(.cwd // ""), .agent_session.value, (.agent // "")] | @tsv' 2>/dev/null)
  return 0
}

# The live agent for an orchestrator, BY HERDR NAME. Choosing by cwd alone
# can pick another session in another pane, so cwd+runtime is a fallback ONLY
# when exactly one agent there matches; several is an ambiguity the operator
# settles with --pane. A missing name or session is `-` so tab-splitting keeps columns.
#
# Status: 0 found (one row), 1 none, 3 ambiguous (every candidate row),
# 4 the named --pane holds an agent under ANOTHER name (that row) - which is
# never relaunched: that pane is not this orchestrator.
_run_orch_agent() { # <name> <cwd> <runtime> [pane] -> name<TAB>pane<TAB>status<TAB>session<TAB>runtime
  local roster rows n
  roster="$(cel_agent_list 2>/dev/null)" || return 2
  rows="$(printf '%s' "$roster" | jq -r --arg n "$1" --arg c "$2" --arg r "$3" --arg p "${4:-}" '
    def row: [((.name // "") | if . == "" then "-" else . end), .pane_id,
              (.agent_status // "unknown"),
              ((.agent_session.value // "") | if . == "" then "-" else . end),
              ((.agent // "") | if . == "" then "-" else . end)] | @tsv;
    [.result.agents[]? | select((.pane_id // "") != "")] as $a
    | if $p != "" then ($a[] | select(.pane_id == $p) | row)
      elif ([$a[] | select(.name == $n)] | length) > 0 then ([$a[] | select(.name == $n)][0] | row)
      else ($a[] | select((.cwd // "") == $c and (.agent // "") == $r) | row) end' 2>/dev/null)" || rows=""
  [ -n "$rows" ] || return 1
  printf '%s\n' "$rows"
  if [ -n "${4:-}" ]; then
    n="$(printf '%s' "$rows" | cut -f1)"
    [ "$n" = "-" ] || [ "$n" = "$1" ] || return 4
    return 0
  fi
  [ "$(printf '%s\n' "$rows" | wc -l)" -eq 1 ] || return 3
  return 0
}

_run_resume_identity_check() { # runtime candidate cwd scoped-agent [wsdir]
  # agy given an unknown --conversation warns and starts a new conversation,
  # so the one a restart names must be a real conversation in its store.
  if [ "$1" = agy ] && [ -n "$2" ]; then
    rex_native_session_valid agy "$2" \
      || die "cel agent start: saved context '$2' is not an agy conversation id; use --fresh only when intended"
    [ -f "$(agy_conversation_file "$2")" ] \
      || die "cel agent start: agy conversation $2 is not in $(dirname "$(agy_conversation_file "$2")") - agy would start a new one in its place; use --fresh only when intended"
    return 0
  fi
  [ "$1" = opencode ] && [ -n "$2" ] || return 0
  rex_native_session_valid "$1" "$2" \
    || die 'cel agent start: saved context is not an OpenCode native session; preserve it and use --fresh --handoff for the migration'
  # v2 --session creates an absent ID. Prove this exact existing root in the
  # same store before recording it, claiming it, or stopping a live holder.
  opencode_validate_session "$2" "$3" "$4" "${5:-}" \
    || die 'cel agent start: saved OpenCode context is not a ready matching native v2 root; preserve it and use --fresh --handoff only for an intended migration'
}

# A RUNTIME SWITCH NEVER RESUMES: one runtime cannot resume another's session,
# so the launch starts fresh, says so, and leaves the old session where it is.
# OpenCode is not switched here: its migration is explicit (--fresh --handoff;
# _run_resume_identity_check). The recorded runtime decides; a record without
# one (older map entries, a roster row naming no agent) is judged by the shape
# this runtime resumes - except for agy, which postdates the runtime field:
# an untagged record is never its own (a Claude UUID looks the same).
_run_resume_foreign() { # <runtime> <session> <recorded-runtime|""> <agent-name> -> 0: start fresh
  local rt="$1" s="$2" was="$3"
  [ "$rt" != opencode ] || return 1
  if [ -z "$was" ]; then
    [ -n "$s" ] || return 1
    case "$rt:$(agent_resume "$rt" value)" in
      agy:*) ;;
      *:path) [[ "$s" != /* ]] || return 1 ;;
      *:id) [[ "$s" = */* ]] || { [ "$rt" = claude ] && ! rex_native_session_valid claude "$s"; } || return 1 ;;
      *) return 1 ;;
    esac
    was="another runtime"
  fi
  [ "$was" != "$rt" ] || return 1
  printf '  %s last ran on %s - %s cannot resume that session; starting fresh%s\n' \
    "$4" "$was" "$rt" "${s:+ (it stays at $s)}" >&2
}

# A subagent transcript recorded before capture refused them stands for the
# session that ran it - the file beside its directory.
_run_resume_parent_session() { # <session> -> the session to resume
  if native_session_is_subagent "$1"; then
    printf '  %s is a subagent transcript - using its parent session\n' "$1" >&2
    printf '%s' "${1%/*}.jsonl"
  else
    printf '%s' "$1"
  fi
}

# THE ID A RUNTIME RESUMES, from what was recorded. Herdr's antigravity-cli
# hook can report agy's transcript path beside its conversation id; the id
# is the directory it stands in (<app data>/brain/<id>/...).
_run_resume_native_id() { # <runtime> <session> -> session
  local s="$2" re='/brain/([[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12})/'
  if [ "$1" = agy ] && [[ "$s" =~ $re ]]; then s="${BASH_REMATCH[1]}"; fi
  printf '%s' "$s"
}

# RESUME. Root, core and the product agents carry their conversation across a
# restart; reviewers never do - each is one PR.
# Sets RESUME_SESSION and RESTART_PANE in the caller and appends the resume
# flag to its AGENT_ARGS.
_run_resume_resolve() { # <role> <agent-name> <cwd> <runtime> <pane-opt> <restart> <fresh> <force> <dry-run> <relaunch-cmd> <adopt-hint> [wsdir]
  local role="$1" agent_name="$2" cwd="$3" runtime="$4" pane_opt="$5"
  local restart="$6" fresh="$7" force="$8" dry_run="$9" relaunch="${10}" adopt="${11}" resume_wsdir="${12:-}"
  RESUME_SESSION=""; RESTART_PANE=""
  local live="" lname lpane lstatus lsession lruntime lrc=1
  if have jq; then
    live="$(_run_orch_agent "$agent_name" "$cwd" "$runtime" "$pane_opt")" && lrc=0 || lrc=$?
  fi
  case "$lrc" in
    0) ;;
    2) die "cel agent start $role: agent inventory is unreadable; refusing to infer that the session is absent" ;;
    3)
      if [ "$restart" -eq 1 ]; then
        c_err "cel agent start $role --restart: no agent is named $agent_name and $(printf '%s\n' "$live" | wc -l | tr -d ' ') $runtime agents share $cwd - refusing to guess which is the $role:" >&2
        printf '%s\n' "$live" | awk -F '\t' '{ printf "    pane %s  name %s  status %s  session %s\n", $2, $1, $3, $4 }' >&2
        die "  pass the right one: $relaunch --restart --pane <pane>"
      fi
      live="" ;;
    4)
      die "cel agent start $role --restart: pane $pane_opt runs $(printf '%s' "$live" | cut -f1), not $agent_name - it will not be renamed or relaunched" ;;
    *)
      [ -z "$pane_opt" ] || die "cel agent start $role --restart: no agent is live in pane $pane_opt"
      live="" ;;
  esac
  if [ -n "$live" ]; then
    IFS=$'\t' read -r lname lpane lstatus lsession lruntime <<< "$live"
    [ "$lsession" != "-" ] || lsession=""
    [ "$lruntime" != "-" ] || lruntime=""
    [ -z "$lsession" ] || lsession="$(_run_resume_native_id "$runtime" "$(_run_resume_parent_session "$lsession")")"
    if [ "$fresh" = 0 ] && _run_resume_foreign "$runtime" "$lsession" "$lruntime" "$agent_name"; then fresh=1; fi
    [ "$fresh" = 1 ] || _run_resume_identity_check "$runtime" "$lsession" "$cwd" "cel-$role" "$resume_wsdir"
    [ "$dry_run" = 1 ] || _run_sessions_record "$cwd" "$lsession" "$lruntime"
  fi
  if [ "$restart" -eq 1 ]; then
    if [ -z "$live" ]; then
      printf '  no live agent for %s in %s - launching it\n' "$agent_name" "$cwd" >&2
    else
      # Never kill a turn in progress by default: the owner may be mid-way
      # through something the plane cannot see.
      if [ "$lstatus" = working ] && [ "$force" -eq 0 ]; then
        die "cel agent start $role --restart: $agent_name (pane $lpane) is working - a restart now would kill its turn. Wait for it to go idle, or pass --force"
      fi
      case "$lpane" in rex/*)
        if [ "$fresh" = 0 ] && [ -z "$lsession" ]; then
          die 'cel agent start: Rex runtime has not reported its native session identity; refusing to discard its conversation (use --fresh only when intended)'
        fi ;;
      esac
      RESTART_PANE="$lpane"
      [ "$fresh" -eq 1 ] || RESUME_SESSION="$lsession"
    fi
  fi
  # Over a dead or absent agent, come back into the last recorded session.
  if [ "$fresh" -eq 0 ] && [ -z "$RESUME_SESSION" ] && [ -z "$live" ]; then
    RESUME_SESSION="$(_run_sessions_last "$cwd")"
    [ -z "$RESUME_SESSION" ] || RESUME_SESSION="$(_run_resume_native_id "$runtime" "$(_run_resume_parent_session "$RESUME_SESSION")")"
    if _run_resume_foreign "$runtime" "$RESUME_SESSION" "$(_run_sessions_last_runtime "$cwd")" "$agent_name"; then
      RESUME_SESSION=""; fresh=1
    fi
  fi
  # Both live receipts and dead-registry lookup pass the same native boundary.
  _run_resume_identity_check "$runtime" "$RESUME_SESSION" "$cwd" "cel-$role" "$resume_wsdir"
  # NEVER A SECOND PROCESS ON ONE SESSION FILE, whether or not herdr still has
  # a name for the pane resuming it. The pane being restarted is the expected
  # resumer; a runtime that cannot resume starts fresh and is no second resumer.
  if [ -n "$RESUME_SESSION" ] && [ "$force" -eq 0 ] \
     && [ -n "$(agent_resume "$runtime" flag)" ]; then
    local rs rpid rpane others="" holders
    holders="$(run_session_resumers)" || die 'cel agent start: native session ownership is unreadable; refusing a duplicate writer'
    while IFS=$'\t' read -r rs rpid rpane; do
      [ "$rs" = "$RESUME_SESSION" ] || continue
      [ -n "$RESTART_PANE" ] && [ "$rpane" = "$RESTART_PANE" ] && continue
      others+="    pane $rpane  pid $rpid"$'\n'
    done <<< "$holders"
    if [ -n "$others" ]; then
      c_err "cel agent start $role: another live process is already resuming $RESUME_SESSION:" >&2
      printf '%s' "$others" >&2
      die "  two processes on one session answer mail twice. Close that pane ($adopt), or pass --force"
    fi
    # and claim it, so a launch racing this one before either agent is in
    # /proc is refused too. A preview claims nothing.
    if [ "$dry_run" -eq 0 ]; then
      local crc=0
      _run_session_claim "$RESUME_SESSION" "$RESTART_PANE" || crc=$?
      case "$crc" in
        0) ;;
        1) die "cel agent start $role: another launch claimed $RESUME_SESSION in the last ${CEL_SESSION_CLAIM_SECS:-60}s - two processes on one session answer mail twice. Wait and check the panes, or pass --force" ;;
        *) die "cel agent start $role: the session claim store is unavailable (its lock is held or unwritable) - refusing a possible second writer on $RESUME_SESSION. Retry, or pass --force" ;;
      esac
      _RUN_CLAIMED_SESSION="$RESUME_SESSION" _RUN_CLAIMED_SESSION_TOKEN="$_RUN_SESSION_CLAIM_TOKEN"
      trap '_run_session_release_on_failure $?' EXIT
    fi
  fi
  if [ -n "$RESUME_SESSION" ]; then
    local rflag; rflag="$(agent_resume "$runtime" flag)"
    if [ -n "$rflag" ]; then
      AGENT_ARGS+=("$rflag" "$RESUME_SESSION")
      printf '  resuming %s from %s\n' "$agent_name" "$RESUME_SESSION" >&2
    else
      printf '  runtime %s cannot resume a session - %s is starting fresh\n' "$runtime" "$agent_name" >&2
      RESUME_SESSION=""
    fi
  elif [ "$fresh" -eq 0 ]; then
    printf '  no previous session recorded for %s - starting fresh\n' "$agent_name" >&2
  fi
  return 0
}

# A RESTART KEEPS ITS PANE'S HOST. The backend a launch names (flag, else
# CEL_SESSION_BACKEND, else the workspace's session_backend, else herdr)
# applies to new sessions only, so a restart's line is built for the host of
# the pane it replaces. The two hosts' lines differ: a Herdr pane is typed the
# OpenCode launcher in its env prefix (_run_launch_env), a Rex script adds its
# own (_rex_launch_line). A Rex agent restarted from a workspace defaulting to
# Herdr once got both - `node launch.mjs -- node launch.mjs -- opencode ...`,
# refused by the outer launcher (unsupported_argument) after the agent was
# already stopped. Sets the caller's session_backend; 0 when it changed.
_run_restart_backend() { # <restart-pane>
  local host
  case "$1" in '') return 1 ;; rex/*) host=rex ;; *) host=herdr ;; esac
  [ "${session_backend:-herdr}" != "$host" ] || return 1
  session_backend="$host"
}

# THE LINE THAT BRINGS A STOPPED AGENT BACK: its recorded relaunch line
# (_run_rex_relaunch, the caller's _REX_RELAUNCH). Without one, never a bare
# `cel`: the hand restart, named as far as this launch knows it. An
# orchestrator's line always names its product - one this launch could not
# determine is said so, with a placeholder, never silently left out.
_run_restart_back() { # <role> <agent-name> -> one sentence
  local line r="$1" unknown="" naming=""
  if line="$(jq -er "$REX_RELAUNCH_JQ"' select(type == "array" and length > 0 and all(.[]; type == "string")) | relaunch_words | join(" ")' <<<"${_REX_RELAUNCH:-}" 2>/dev/null)"; then
    printf 'Bring it back with: cel %s' "$line"; return 0
  fi
  if [ "$r" = core ]; then line='cel agent start core'
  else
    if [ "$r" = orchestrator ]; then
      [ -n "${product:-}" ] || { unknown=', and its product could not be determined'; naming='naming its product and '; }
      line=" --product ${product:-<product>}"
    else line="${product:+ --product $product}"
    fi
    [ "${solo_forced:-0}" != 1 ] || r=solo
    line="cel agent start $r$line${lane:+ --lane $lane}${wsdir:+ --workspace $(ws_name "$wsdir")}"
  fi
  printf 'No relaunch line was recorded for %s%s: restart it by hand with %s --session-backend rex, %sadding the profile/model it ran on' "$2" "$unknown" "$line" "$naming"
}

# RESTART IN PLACE: exit the agent in its pane, leaving the pane and its
# shell, and start the current launch line there under the same name.
# A Rex agent is stopped only once its relaunch line has passed its own
# launcher's admission (rex_launch_check): a line that would be refused leaves
# the agent running. It comes back in its own Rex session and window, beside
# its old terminal, which closes once the new one has started (_rex_launch);
# only a session that is gone gets a new one, and says so. A relaunch that
# fails before its old terminal closes leaves the agent running and says so.
# One that still fails after - the runtime died before admission
# (rex_launch_settle) - takes its own terminal with it, and the restart says
# so and how to bring the agent back.
_run_restart_in_place() { # <role> <pane> <label> <envprefix> <dry-envprefix> <prefix-required> <dry-run> <agent-name> <runtime> <cwd>
  local role="$1" pane="$2" label="$3" envprefix="$4" dry_envprefix="$5" prefix_required="$6"
  local dry_run="$7" agent_name="$8" runtime="$9" cwd="${10}"
  case "$pane" in rex/*)
    if [ "$dry_run" = 1 ]; then
      rex_launch_plan "$agent_name" "$cwd" "$label" \
        "$(_rex_launch_line "$runtime" "$dry_envprefix" "$runtime" run)$(_run_dry_agent_args)" "$pane"
      return 0
    fi
    local back src=0
    back="$(_run_restart_back "$role" "$agent_name")"
    rex_launch_check "$agent_name" "$runtime" "$cwd" "$envprefix" "${AGENT_ARGS[@]}" \
      || die "cel agent start $role --restart: the relaunch line of $agent_name was refused by its launcher - $agent_name was NOT stopped and still runs in $pane"
    _REX_REPLACE="$pane" _rex_launch "$agent_name" "$runtime" "$cwd" "$label" "$envprefix" "${AGENT_ARGS[@]}" || src=$?
    [ "$src" != 0 ] || { rex_launch_settle "$agent_name" "$runtime" || src=$?; }
    case "$src" in
      0) return 0 ;;
      75) return 75 ;; # a read that failed (cel_read_gate, which has said so): the agent was not stopped
      1) c_err "cel agent start $role --restart: $agent_name was stopped and its relaunch failed during startup; its Rex terminal was closed and nothing of $agent_name is running. $back" ;;
      *) c_err "cel agent start $role --restart: $agent_name was stopped and its relaunch failed during startup, and its Rex terminal could not be closed - close it (rex ls) first. $back" ;;
    esac
    return 1 ;;
  esac
  if [ "$dry_run" -eq 1 ]; then
    printf 'herdr pane send-keys %s esc ctrl+c ctrl+c\n' "$pane"
    printf 'herdr pane send-text %s %s\n' "$pane" "$dry_envprefix"
    printf 'herdr agent start %s --kind %s --pane %s -- %s\n' \
      "$agent_name" "$runtime" "$pane" "$(_run_dry_agent_args)"
    return 0
  fi
  herdr pane send-keys "$pane" esc ctrl+c ctrl+c >/dev/null 2>&1 \
    || die "cel agent start $role --restart: could not send the exit keys to pane $pane"
  _run_restart_wait "$pane" \
    || die "cel agent start $role --restart: $agent_name is still running in $pane - exit it by hand and re-run"
  pane_label_set "$pane" "$label"
  tab_label_set "$pane" "$label"
  _run_mark_launch "$pane" "$envprefix" "$prefix_required"
  _RUN_AGENT_QUIET=1 _run_agent_start "$pane" "$agent_name" "$runtime" "${AGENT_ARGS[@]}"
  _run_restart_confirm "$pane" "$cwd" "$runtime" "$agent_name" "${AGENT_ARGS[@]}"
}

_run_proc_root() { printf '%s' "${CEL_PROC_ROOT:-/proc}"; }

_run_cmdline() { # <pid> -> argv, one per line
  tr '\0' '\n' < "$(_run_proc_root)/$1/cmdline" 2>/dev/null || true
}

# The runtimes that resume a session: cel_agent_argv_name (lib/rex.sh).
_run_is_agent_argv() { cel_agent_argv_name "$1" >/dev/null; } # <cmdline-file>

# A CONTINUE: a runtime whose -c / --continue resumes the directory's newest
# session (every agent runtime but codex, whose -c is --config, and agy),
# passing it as an option - before `--` and before the first positional. A
# word right after an option is taken for that option's value, not a
# positional (`--model x -c` continues; `opencode run -c` does not), so a
# boolean option followed by a prompt over-counts - the safe direction: a
# resume refused by name, never a second writer admitted.
_run_is_continue_argv() { # <cmdline-file>
  local -a v=() ; local n i start=1 a prev=""
  n="$(cel_agent_argv_name "$1")" || return 1
  case "$n" in codex|agy) return 1 ;; esac
  mapfile -d '' -t v < "$1" 2>/dev/null || return 1
  # a script node or bun runs takes its options after the script
  a="${v[0]##*/}"; [ "${a%% *}" = "$n" ] || start=2
  for ((i = start; i < ${#v[@]}; i++)); do
    a="${v[i]}"
    case "$a" in
      --) return 1 ;;
      -c|--continue) return 0 ;;
      -*) ;;
      *) case "$prev" in -*=*|'') return 1 ;; -*) ;; *) return 1 ;; esac ;;
    esac
    prev="$a"
  done
  return 1
}

# WHO IS RESUMING WHICH SESSION FILE. herdr's roster cannot see a nameless
# pane's session, but /proc can: every live agent whose argv says `--resume
# <file>` (or `--resume=`, `--session`, agy's `--conversation`), with the
# pane it stands in (HERDR_PANE_ID from its environ; `-` when it has none).
# A CONTINUE NAMES ITS SESSION BY ITS DIRECTORY. `claude -c` (omp, pi and
# opencode's -c/--continue alike) takes the newest conversation of the
# directory it starts in - in an agent's own directory, the session recorded
# for it. On 30 Nov 2026 a `claude -c` typed into a shell Rex had restored in
# a lane's old session went on that lane's conversation, invisible here, and
# the lane's own resume started a second writer beside it; it now holds the
# directory's recorded session. One in a directory with none recorded is
# unattributable and is not counted (run_lane_duplicates still names it).
run_session_resumers() { # -> native session<TAB>pid<TAB>pane, one per live holder
  local d pid prev a sess pane item anc hops held cont valid start
  local -A managed=() managed_pane=() cand=() cand_pane=()
  # Native hooks know the current conversation even when a runtime rewrites
  # argv, or Claude clears to a new UUID after its original --resume.
  while IFS=$'\x1f' read -r _ valid pid start _ _ _ _ _ _ _ _ pane sess; do
    [ "$valid" = 1 ] || return 1
    [ -n "$sess" ] && _rex_live_is "$pid" "$start" || continue
    managed[$pid]="$sess" managed_pane[$pid]="$pane"
    printf '%s\t%s\t%s\n' "$sess" "$pid" "$pane"
  done < <(_rex_receipt_lines)
  for d in "$(_run_proc_root)"/[0-9]*; do
    pid="${d##*/}"
    [ -z "${managed[$pid]:-}" ] || continue
    [ -r "$d/cmdline" ] || continue
    sess="" prev="" cont=0
    while IFS= read -r -d '' a; do
      case "$a" in
        --resume=*) sess="${a#--resume=}" ;;
        --session=*) sess="${a#--session=}" ;;
        --conversation=*) sess="${a#--conversation=}" ;;
        -c|--continue) cont=1 ;;
        *) { [ "$prev" = --resume ] || [ "$prev" = --session ] || [ "$prev" = --conversation ]; } && sess="$a" ;;
      esac
      [ -n "$sess" ] && break
      prev="$a"
    done < "$d/cmdline" 2>/dev/null
    if [ -z "$sess" ] && [ "$cont" = 1 ] && [ -O "$d/cmdline" ] && _run_is_continue_argv "$d/cmdline"; then
      sess="$(_run_sessions_last "$(readlink "$d/cwd" 2>/dev/null)")"
    fi
    [ -n "$sess" ] || continue
    # an AGENT resuming it, owned by this user - not a grep or an editor that
    # merely has the path in its argv
    [ -O "$d/cmdline" ] || continue
    _run_is_agent_argv "$d/cmdline" || continue
    pane="-"
    local rex_session="" rex_block="" rex_pane=""
    while IFS= read -r -d '' item; do
      case "$item" in
        HERDR_PANE_ID=*) pane="${item#*=}" ;;
        REX_SESSION=*) rex_session="${item#*=}" ;;
        REX_BLOCK=*) rex_block="${item#*=}" ;;
      esac
    done < "$d/environ" 2>/dev/null
    # By the block, never the session the process started in: a moved window's
    # receipt names its current pane (lib/rex.sh rex_terminal_pane).
    [ -z "$rex_block" ] || rex_pane="$(rex_terminal_pane "$rex_session" "$rex_block")"
    [ -z "$rex_pane" ] || pane="$rex_pane"
    cand[$pid]="$sess" cand_pane[$pid]="$pane"
  done
  # ONE HOLDER, ONE ROW. OpenCode's launcher starts its TUI with the same
  # --session in the same pane, so the child's argv names the session too. A
  # descendant on the same session AND pane is that writer, not a second one;
  # a descendant in another pane (say, a shell tool running `cel agent start`) is not.
  for pid in "${!cand[@]}"; do
    sess="${cand[$pid]}" pane="${cand_pane[$pid]}" anc="$pid" hops=0 held=""
    while _run_ppid "$anc"; anc="$_RUN_PPID"; [ -n "$anc" ] && [ "$anc" -gt 1 ] 2>/dev/null && [ "$hops" -lt 64 ]; do
      if { [ "${managed[$anc]:-}" = "$sess" ] && [ "${managed_pane[$anc]}" = "$pane" ]; } \
        || { [ "${cand[$anc]:-}" = "$sess" ] && [ "${cand_pane[$anc]}" = "$pane" ]; }; then held=1; break; fi
      hops=$((hops+1))
    done
    [ -n "$held" ] || printf '%s\t%s\t%s\n' "$sess" "$pid" "${cand_pane[$pid]}"
  done
  return 0
}

# TWO RUNTIMES FOR ONE AGENT. A live managed Rex launch is the one runtime of
# its directory: any other agent runtime of this user standing there - not a
# managed launch itself, nothing under one - is a second copy the plane did not
# start, acting on the same work (and, for a continue or a resume, the same
# conversation). On 30 Nov 2026 `claude -c`, typed into the shell Rex had
# restored in a lane's old session, ran for hours beside the lane's registered
# runtime. One row per copy (its own children are that copy). Nothing a
# runtime's internal helper started counts (cel_agent_helper_argv): omp's
# worker daemon runs the shared headless browser in the directory of the lane
# that opened it, and that browser is no second runtime of the lane:
#   agent<TAB>directory<TAB>registered pid<TAB>other pid<TAB>other pane|-<TAB>other argv (120 chars)
# rc 1 when a receipt is unreadable. Herdr agents carry no runtime pid in the
# roster, so only Rex launches are checked.
run_lane_duplicates() {
  local valid start name pid cwd d c anc hops top item pane rs rb rp
  local -a procs=()
  local -A owner=() managed=() cand=()
  while IFS=$'\x1f' read -r _ valid pid start _ _ _ _ cwd name _; do
    [ "$valid" = 1 ] || return 1
    _rex_live_is "$pid" "$start" || continue
    managed[$pid]=1
    [ -z "$cwd" ] || [ -n "${owner[$cwd]:-}" ] || owner[$cwd]="$name"$'\t'"$pid"
  done < <(_rex_receipt_lines)
  [ "${#owner[@]}" -gt 0 ] || return 0
  local root; root="$(_run_proc_root)"
  for d in "$root"/[0-9]*; do
    pid="${d##*/}"
    [ -z "${managed[$pid]:-}" ] || continue
    [ -O "$d/cmdline" ] || continue
    procs+=("$d/cwd")
  done
  [ "${#procs[@]}" -gt 0 ] || return 0
  # every folder in one read; a process that has ended by now has no line
  while IFS=$'\t' read -r d c; do
    [ -n "$c" ] && [ -n "${owner[$c]:-}" ] || continue
    d="${d%/cwd}"
    _run_is_agent_argv "$d/cmdline" || continue
    cand[${d##*/}]="$c"
  done < <(find "${procs[@]}" -maxdepth 0 -printf '%p\t%l\n' 2>/dev/null)
  for pid in "${!cand[@]}"; do
    anc="$pid" hops=0 top=1
    while _run_ppid "$anc"; anc="$_RUN_PPID"; [ -n "$anc" ] && [ "$anc" -gt 1 ] 2>/dev/null && [ "$hops" -lt 64 ]; do
      if [ -n "${managed[$anc]:-}" ] || [ -n "${cand[$anc]:-}" ] \
        || cel_agent_helper_argv "$root/$anc/cmdline"; then top=0; break; fi
      hops=$((hops+1))
    done
    [ "$top" = 1 ] || continue
    d="$root/$pid" pane="-" rs="" rb="" rp=""
    while IFS= read -r -d '' item; do
      case "$item" in
        HERDR_PANE_ID=*) pane="${item#*=}" ;;
        REX_SESSION=*) rs="${item#*=}" ;;
        REX_BLOCK=*) rb="${item#*=}" ;;
      esac
    done < "$d/environ" 2>/dev/null
    [ -z "$rb" ] || rp="$(rex_terminal_pane "$rs" "$rb")"
    [ -z "$rp" ] || pane="$rp"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${owner[${cand[$pid]}]%%$'\t'*}" "${cand[$pid]}" "${owner[${cand[$pid]}]#*$'\t'}" "$pid" \
      "$pane" "$(tr '\0\t\n' '   ' < "$d/cmdline" 2>/dev/null | sed 's/ *$//' | cut -c1-120)"
  done
  return 0
}

# AN OMP AGENT WHOSE MODEL CALLS FAIL (b223). omp writes its own log per process
# (~/.omp/logs/omp.<date>.<pid>.log, JSON lines). Two of its lines say the agent
# cannot call a model: omp could not load models.yml - it then turns off EVERY
# custom provider until a good file is read - or a model call found no API key
# for its provider. Named for each Rex-launched omp agent (its receipt's pid is
# live) whose log shows one of them still standing:
#  - a models.yml load failure stands until models.yml is rewritten after its
#    line (mtime newer): omp logs it once per reload, every four hours or when
#    the file changes, and an idle broken agent logs nothing more, so a window
#    would clear it while the agent still has no custom providers;
#  - a "No API key" line stands for _RUN_OMP_FAILURE_WINDOW seconds, so one that
#    stops appearing is not named after that.
# The receipts name the pid; the newest log of that pid is read (a log's date is
# in its name, so the last one sorts newest). Rows:
#   name<TAB>role<TAB>cause<TAB>restart line
# rc 1 when a receipt is unreadable.
_RUN_OMP_FAILURE_WINDOW=1800
run_omp_failures() {
  local f valid pid start agent name role logd log load path at mt key cause provider relaunch restart now
  now="$(date +%s)"
  logd="${CEL_OMP_LOG_DIR:-$HOME/.omp/logs}"
  local -a rows=()
  local row
  mapfile -t rows < <(_rex_receipt_lines)
  for row in ${rows[@]+"${rows[@]}"}; do
    IFS=$'\x1f' read -r f valid pid start _ _ _ _ _ name agent _ <<<"$row"
    [ "$valid" = 1 ] || return 1
    _rex_live_is "$pid" "$start" || continue
    [ "$agent" = omp ] || continue
    # the newest log of this pid is the glob's last name, as `ls -1 | sed -n '$p'` gave it, with no process per
    # agent (b281); a pattern that matched no file is not one
    local -a logs=("$logd"/omp.*."$pid".log)
    log=""
    { [ -e "${logs[0]}" ] || [ -L "${logs[0]}" ]; } && log="${logs[-1]}"
    [ -n "$log" ] || continue
    cause=""
    # the LAST load failure, from the whole log: it may be older than any tail
    load="$({ grep -e 'Failed to parse config file' "$log" || true; } \
      | { jq -Rc 'fromjson? | select(.message == "Failed to parse config file" and ((.path // "") | endswith("models.yml")))' 2>/dev/null || true; } \
      | sed -n '$p')" || load=""
    if [ -n "$load" ]; then
      path="$(jq -r '.path // ""' <<<"$load")"
      at="$(date -d "$(jq -r .timestamp <<<"$load")" +%s 2>/dev/null)" || at=""
      mt="$(stat -c %Y "$path" 2>/dev/null)" || mt=0
      # standing unless the file was rewritten after the line (an unreadable time stands)
      if [ -z "$at" ] || [ "$mt" -le "$at" ]; then
        cause="its models.yml failed to load, so omp turns off every custom provider until a good file is read"
      fi
    fi
    if [ -z "$cause" ]; then
      key="$(tail -c 8000000 "$log" 2>/dev/null \
        | { grep -e 'No API key for provider' || true; } \
        | { jq -Rc 'fromjson? | select(. != null) | select(((.errorMessage // "") + " " + (.message // "")) | contains("No API key for provider"))' 2>/dev/null || true; } \
        | sed -n '$p')" || key=""
      [ -n "$key" ] || continue
      at="$(date -d "$(jq -r .timestamp <<<"$key")" +%s 2>/dev/null)" || continue
      [ $((now - at)) -le "$_RUN_OMP_FAILURE_WINDOW" ] || continue
      provider="$(jq -r '.provider // "?"' <<<"$key")"
      cause="a model call found no API key for provider $provider"
    fi
    role="$(jq -r '.role // "?"' "$f")"
    relaunch="$(jq -r "$REX_RELAUNCH_JQ"' (.relaunch // []) | relaunch_words | join(" ")' "$f")"
    if [ -n "$relaunch" ]; then
      restart="cel $relaunch --restart"
    else
      restart="cel agent start $role --restart (its launch line is not recorded: add the --product and --workspace it was started with)"
    fi
    printf '%s\t%s\t%s\t%s\n' "$name" "$role" "$cause" "$restart"
  done
  return 0
}

# CLAIMING A SESSION. Two launches that overlap both see an empty /proc -
# neither agent has started yet. The check and a short-lived claim are taken
# under one flock, so the second launch inside the window
# (CEL_SESSION_CLAIM_SECS, default 60) sees the first one's claim. A lock that
# cannot be had is a claim store that cannot be read: it refuses (rc 2), never
# claims unlocked.
#
# The claim names the pane it was taken for: `--restart` of that same pane is
# the pane replacing itself, not a second resumer. It also carries a token
# unique to the launch that took it (left in _RUN_SESSION_CLAIM_TOKEN), so a
# release removes that launch's own claim and never a newer one.
_run_session_claim_file() { # <session> -> path of its claim file
  local dir key
  dir="$(dirname "$(_run_sessions_file)")/session-claims"
  key="$(printf '%s' "$1" | sha1sum | cut -c1-16)"
  printf '%s/%s' "$dir" "$key"
}

# Opens and takes the claim directory's lock on fd $_RUN_CLAIM_FD, in THIS
# shell (a command substitution would drop the lock as it returned); 1 when
# the lock cannot be opened or had within CEL_SESSION_CLAIM_LOCK_WAIT seconds.
# A box without flock(1) claims unlocked, as before the lock existed: the
# missing binary is not a held lock.
_RUN_CLAIM_FD=""
_run_session_claim_lock() { # <claim file>
  _RUN_CLAIM_FD=""
  mkdir -p "$(dirname "$1")" 2>/dev/null || return 1
  have flock || return 0
  { exec {_RUN_CLAIM_FD}>"$(dirname "$1")/.lock"; } 2>/dev/null || { _RUN_CLAIM_FD=""; return 1; }
  flock -w "${CEL_SESSION_CLAIM_LOCK_WAIT:-10}" "$_RUN_CLAIM_FD" && return 0
  exec {_RUN_CLAIM_FD}>&-; _RUN_CLAIM_FD=""
  return 1
}
_run_session_claim_unlock() {
  [ -z "$_RUN_CLAIM_FD" ] || { flock -u "$_RUN_CLAIM_FD"; exec {_RUN_CLAIM_FD}>&-; }
  _RUN_CLAIM_FD=""
}

_RUN_SESSION_CLAIM_TOKEN=""
_run_session_claim() { # <session> [pane] -> 0 claimed, 1 claimed by another launch, 2 store unavailable
  local f now held hpane token rc=0 pane="${2:-}"
  f="$(_run_session_claim_file "$1")"
  _run_session_claim_lock "$f" || return 2
  now="$(date +%s)"
  # No claim yet is the common case: stderr is redirected BEFORE the file is
  # opened, or bash reports the absent claim file (which reads as a missing
  # session-claims directory) on every first launch.
  { read -r held hpane; } 2>/dev/null < "$f" || true
  case "${held:-}" in ''|*[!0-9]*) held="" ;; esac
  if [ -n "$held" ] && [ $((now - held)) -lt "${CEL_SESSION_CLAIM_SECS:-60}" ] \
     && ! { [ -n "$pane" ] && [ "${hpane:-}" = "$pane" ]; }; then
    rc=1
  else
    token="$(cat /proc/sys/kernel/random/uuid 2>/dev/null)" || token="$BASHPID.$RANDOM$RANDOM.$now"
    if { printf '%s %s\n%s\n' "$now" "$pane" "$token" > "$f"; } 2>/dev/null; then
      _RUN_SESSION_CLAIM_TOKEN="$token"
    else rc=2; fi
  fi
  _run_session_claim_unlock
  return "$rc"
}

# A LAUNCH THAT FAILS GIVES ITS CLAIM BACK, so the retry is not refused for the
# claim's full minute or pushed to --force, which also skips the check. Only
# its own claim: one a same-pane relaunch refreshed since carries another
# token and stays. A lock that cannot be had removes nothing; the claim expires.
_run_session_release() { # <session> <token>
  local f htoken=""
  f="$(_run_session_claim_file "$1")"
  _run_session_claim_lock "$f" || return 0
  { read -r _; read -r htoken; } 2>/dev/null < "$f" || true
  [ -z "${2:-}" ] || [ "$htoken" != "$2" ] || rm -f "$f" 2>/dev/null || true
  _run_session_claim_unlock
  return 0
}

# Called from the EXIT trap cmd_run sets after claiming: a non-zero exit -
# any die after the claim - releases it; a launch that succeeded keeps it.
_RUN_CLAIMED_SESSION="" _RUN_CLAIMED_SESSION_TOKEN=""
_run_session_release_on_failure() { # <exit status>
  [ "$1" -eq 0 ] || [ -z "$_RUN_CLAIMED_SESSION" ] \
    || _run_session_release "$_RUN_CLAIMED_SESSION" "$_RUN_CLAIMED_SESSION_TOKEN"
  return 0
}

# What a launch line is made of, for comparing two of them: each flag with the
# value that follows it. The role prompt's PATH does not count (a product can
# move its role file without its launch being stale), nor does a resume.
run_launch_items() { # NUL-delimited argv -> losslessly encoded items, one per line
  local -a v; mapfile -d '' -t v
  local i=1 n="${#v[@]}" a b
  while [ "$i" -lt "$n" ]; do
    a="${v[$i]}"; b="${v[$((i+1))]:-}"
    case "$a" in
      # A wrapper hands its runtime the argv after a bare `--` (OpenCode's
      # launcher: node launch.mjs -- opencode --auto ...). The separator and the
      # wrapped executable path are not flags; the wrapped flags still compare.
      --) i=$((i+1)) ;;
      --*)
        if [[ "$a" = *=* ]]; then b=""; i=$((i+1))
        elif [ -n "$b" ] && [ "${b#--}" = "$b" ]; then i=$((i+2)); else b=""; i=$((i+1)); fi
        case "$a" in --resume|--resume=*|--continue|--session|--session=*|--prompt|--prompt=*) continue ;; esac
        case "$b" in *role-*.md|'<body:'*) continue ;; esac
        if [ -n "$b" ]; then printf '%q %q\n' "$a" "$b"; else printf '%q\n' "$a"; fi ;;
      *) i=$((i+1)) ;;
    esac
  done
}

_run_item_label() { # <item> -> how a human names it
  case "$1" in
    *inbox.omp.ts|*inbox*.ts) printf 'inbox hook' ;;
    *orchestrator-guard*) printf 'guard hook' ;;
    *) printf '%s' "$1" ;;
  esac
}

# Expected items the actual argv lacks, as a comma-separated human list.
run_launch_missing() { # <expected-argv-file> <actual-argv-file>
  local item out=""
  local have_items; have_items="$(run_launch_items < "$2")"
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    printf '%s\n' "$have_items" | grep -qxF -- "$item" && continue
    out="${out:+$out, }$(_run_item_label "$item")"
  done < <(run_launch_items < "$1")
  printf '%s' "$out"
}

# Both directions of the difference: a flag the current launch has DROPPED is
# as stale as one it added. Empty when the lines agree.
run_launch_diff() { # <expected-argv-file> <actual-argv-file> -> "missing: ...; extra: ..."
  local missing extra out=""
  missing="$(run_launch_missing "$1" "$2")"
  extra="$(run_launch_missing "$2" "$1")"
  [ -z "$missing" ] || out="missing: $missing"
  [ -z "$extra" ] || out="${out:+$out; }extra: $extra"
  printf '%s' "$out"
}

# The value an argv gives a flag (`--flag value` or `--flag=value`; the last
# wins). Fails when the flag is absent.
_run_argv_flag() { # <NUL-delimited-argv-file> <flag>
  local a prev="" val="" rc=1
  while IFS= read -r -d '' a; do
    if [ "$prev" = "$2" ]; then val="$a"; rc=0; fi
    case "$a" in "$2"=*) val="${a#*=}"; rc=0 ;; esac
    prev="$a"
  done < "$1"
  printf '%s' "$val"
  return "$rc"
}

# The argv file without the flag: `--flag value` and `--flag=value` both go.
_run_argv_drop() { # <NUL-delimited-argv-file> <flag>
  local -a v out=()
  local i=0 n
  mapfile -d '' -t v < "$1"; n="${#v[@]}"
  while [ "$i" -lt "$n" ]; do
    case "${v[$i]}" in
      "$2") i=$((i+2)); continue ;;
      "$2"=*) i=$((i+1)); continue ;;
    esac
    out+=("${v[$i]}"); i=$((i+1))
  done
  printf '%s\0' "${out[@]}" > "$1"
}

# THE MODEL A SAVED SESSION RUNS NOW (omp and pi native JSONL): the later in
# the file of its last model_change and its last assistant message's own
# provider/model - a session can switch model without a model_change. Only
# those two count: a model_usage entry is a helper model's call (omp's find
# and title helpers), never the session's own model. The thinking level is
# the last thinking_level_change: its effective level, and what was
# configured when that is set (`auto`). Three lines - model, level,
# configured - or nothing when no model is recorded or the file is unreadable.
# A torn last line (a session mid-write) is skipped, not fatal.
run_session_model() { # <session-file>
  [ -n "$1" ] && [ -r "$1" ] || return 0
  jq -Rrn '
    reduce (inputs | fromjson? | select(type == "object")) as $e ({};
      if $e.type == "model_change" then
        (if ($e.model | type) == "string" then $e.model
         elif ($e.modelId | type) == "string" then ([($e.provider | strings), $e.modelId] | join("/"))
         else null end) as $m
        | if $m == null then . else .m = $m end
      elif $e.type == "message" then
        if ($e.message | type) == "object" and $e.message.role == "assistant"
           and ($e.message.model | type) == "string"
        then .m = ([($e.message.provider | strings), $e.message.model] | join("/"))
        else . end
      elif $e.type == "thinking_level_change" then
        .t = (($e.thinkingLevel | strings) // "") | .c = (($e.configured | strings) // "")
      else . end)
    | if .m == null then empty else .m, (.t // ""), (.c // "") end' "$1" 2>/dev/null || true
}

# What a session says it runs, as one cache-safe word: s:model|level|configured,
# or s:- when the agent has no session recorded yet.
_run_session_token() { # <session-file|->
  local m="" t="" c=""
  if [ -z "$1" ] || [ "$1" = - ]; then printf 's:-'; return 0; fi
  { IFS= read -r m; IFS= read -r t; IFS= read -r c; } < <(run_session_model "$1") || true
  printf 's:%s|%s|%s' "$m" "$t" "$c"
}

# AN EXPLICIT MODEL THE AGENT ALREADY RUNS IS NOT A LAUNCH DIFFERENCE. An
# orchestrator restarted with --model (and --thinking) naming what its saved
# session runs keeps that model, where a plain restart would take the
# workspace default - "fixing" it would change its model. So when the actual
# argv's model IS the session's current model (run_session_model) - the same
# ROUTE and the same id (gateway_model_route: any gateway spelling is the
# gateway, a direct provider is itself, and no named provider proves no
# route) - both argvs lose their model item, whatever the expected one names,
# and their thinking item too when the actual level is the session's. A model
# the session is not running, or runs over another route, is still a
# difference, and so is every other flag. The session is read only when the
# two lines' model or thinking differ.
# Sets _RUN_SESSION_READ: `-` when the lines' model and thinking agree (the
# session cannot change the verdict), else _run_session_token's answer - s:-
# for no session yet - so a cached verdict is checked against it again.
_run_kept_model() { # <runtime> <session-file|-> <expected-argv-file> <actual-argv-file>
  local rt="$1" sess="$2" exp="$3" act="$4" mflag tflag="" model level r m t c route
  _RUN_SESSION_READ=-
  mflag="$(agent_model_flag "$rt")"
  [ -n "$mflag" ] || return 0
  model="$(_run_argv_flag "$act" "$mflag")" && [ -n "$model" ] || return 0
  [ "$(agent_thinking "$rt" strategy)" != flag ] || tflag="$(agent_thinking "$rt" flag)"
  if [ "$model" = "$(_run_argv_flag "$exp" "$mflag")" ] && { [ -z "$tflag" ] \
       || [ "$(_run_argv_flag "$act" "$tflag")" = "$(_run_argv_flag "$exp" "$tflag")" ]; }; then
    return 0
  fi
  _RUN_SESSION_READ="$(_run_session_token "$sess")"
  [ "$_RUN_SESSION_READ" != s:- ] || return 0
  r="${_RUN_SESSION_READ#s:}"; m="${r%%|*}"; r="${r#*|}"; t="${r%%|*}"; c="${r#*|}"
  [ -n "$m" ] || return 0
  route="$(gateway_model_route "$model")"
  [ "${route%%$'\t'*}" != - ] && [ "$route" = "$(gateway_model_route "$m")" ] || return 0
  _run_argv_drop "$exp" "$mflag"; _run_argv_drop "$act" "$mflag"
  [ -n "$tflag" ] || return 0
  level="$(_run_argv_flag "$act" "$tflag")" && [ -n "$level" ] || return 0
  [ "$level" = "$t" ] || [ "$level" = "$c" ] || return 0
  _run_argv_drop "$exp" "$tflag"; _run_argv_drop "$act" "$tflag"
}

_run_restart_wait() { # <pane>: until no agent is live in it
  local i=0
  while [ "$i" -lt "${CEL_RESTART_WAIT:-20}" ]; do
    cel_agent_list 2>/dev/null | jq -e --arg p "$1" \
      'any(.result.agents[]?; .pane_id == $p)' >/dev/null 2>&1 || return 0
    sleep "${CEL_RESTART_SLEEP:-1}"; i=$((i+1))
  done
  return 1
}

# Did the new process come up with the hooks this launch asked for?
# Found through _run_pane_pid, the same lookup every stale check uses.
_run_restart_confirm() { # <pane> <cwd> <runtime> <name> <argv...>
  local pane="$1" cwd="$2" rt="$3" name="$4"; shift 4
  local i=0 pid="" exp act missing
  while [ "$i" -lt "${CEL_RESTART_WAIT:-20}" ]; do
    if _run_pane_pid "$pane" "$cwd" "$rt"; then pid="$_RUN_PID"; break; fi
    sleep "${CEL_RESTART_SLEEP:-1}"; i=$((i+1))
  done
  if [ -z "$pid" ]; then
    c_warn "$name was started but its process could not be found - check the pane"
    return 0
  fi
  run_runtime_evidence "$rt" "$name" "$pane" "$cwd" "$pid"
  if [ "$RUN_EVIDENCE_ARGV" != observable ]; then
    c_warn "$name restarted (pid $pid); $RUN_EVIDENCE_DETAIL; launch flags unverified"
    return 0
  fi
  exp="$(mktemp)"; act="$(mktemp)"
  printf '%s\0' "$rt" "$@" > "$exp"
  printf '%s\0' "${RUN_EVIDENCE_ARGV_VALUES[@]}" > "$act"
  missing="$(run_launch_missing "$exp" "$act")"
  rm -f -- "$exp" "$act"
  if [ -n "$missing" ]; then
    c_warn "$name restarted (pid $pid) but its process lacks: $missing"
  else
    local hooks="" a
    for a in "$@"; do case "$a" in *.ts) hooks="${hooks:+$hooks, }$(_run_item_label "$a")" ;; esac; done
    c_ok "$name restarted (pid $pid)${hooks:+ with $hooks}"
  fi
  return 0
}

# THE SESSION TAG IS THE LAUNCHED AGENT'S OWN NAME. The gateway keeps one account per tag, so one agent stays on one account and
# the next may land on another; and the name is the same after a restart or a resume. The launcher's own CEL_SESSION_ID is never
# read: an agent starts other agents, and theirs would all be its tag, on its one account.
_run_gateway_env() { # <runtime> <agent-name> [require-key] mutates GATEWAY_ENV
  local runtime="$1" agent_name="$2" require_key="${3:-1}" session_var
  # Both runtimes read the CLIProxyAPI api-key file; the gateway answers omp's
  # own `auth-gateway token` with 401.
  local key_file base tokfile
  key_file="$(_gateway_key_file)"
  printf -v session_var 'CEL_SESSION_ID=%q' "$agent_name"
  base="$(gateway_client_url)"
  if gateway_pools_applied; then
    # THE DOOR. The client's bearer is this launch's workspace door token, read
    # by the pane from its file when it starts: neither the value nor the
    # gateway key is written into a launch word. A launch whose door does not
    # answer is refused before any pane spawns - it never falls back to the key.
    [ -n "${PROFILE_POOL_WS:-}" ] \
      || die "cel run: this launch has no workspace to name its gateway door token - nothing was launched"
    gateway_door_ready \
      || die "the gateway door is not answering on $(gateway_door_url) - cel gateway status (an applied launch goes through it; nothing was launched)"
    tokfile="$(gateway_door_token_file "$PROFILE_POOL_WS")"
    if [ "$require_key" = 1 ] && { [ ! -r "$tokfile" ] || [ ! -s "$tokfile" ]; }; then
      die "the gateway door's token file is missing, empty, or unreadable - cel gateway install (nothing was launched)"
    fi
  else
    if [ "$require_key" = 1 ] && { [ ! -r "$key_file" ] || [ ! -s "$key_file" ]; }; then
      die "gateway API key file is missing, empty, or unreadable - cel gateway install"
    fi
    # K=V words for the launch's `env` prefix, NOT an `export`: the token is a
    # substitution the pane evaluates, scoped to the launched process. The agent
    # root is pinned by _run_launch_env from the same resolvers the models
    # writers use, so the file written and the file loaded cannot disagree.
    tokfile="$key_file"
  fi
  if [ "$runtime" = claude ]; then
    _GATEWAY_SESSION_ID="$agent_name"
    # A CLAUDE LAUNCH SAYS ITS ROUTE IN ITS OWN --settings (_run_claude_settings): the address, an empty token and key, and a
    # helper that prints the token from this file. Nothing of the route is a shell word.
    _GATEWAY_CLAUDE_BASE="$base" _GATEWAY_CLAUDE_TOKEN_FILE="$tokfile"
    GATEWAY_ENV=("$session_var")
    return 0
  fi
  GATEWAY_ENV=("OMP_GATEWAY_TOKEN=\"\$(cat '$tokfile')\"" "$session_var")
}

# Claude Code's route, kept for its settings (_run_claude_settings): the session id for the header, the address, and the file its
# token is read from.
_GATEWAY_SESSION_ID=""
_GATEWAY_CLAUDE_BASE=""
_GATEWAY_CLAUDE_TOKEN_FILE=""

# The dry-run masks of GATEWAY_ENV, per runtime: the same words with the values
# masked, so a dry line shows what is sent without the key.
_run_gateway_env_mask() { # <runtime> mutates GATEWAY_ENV (for a dry launch line)
  if [ "$1" = claude ]; then
    GATEWAY_ENV=("CEL_SESSION_ID=****")
  else
    GATEWAY_ENV=("OMP_GATEWAY_TOKEN=****" "CEL_SESSION_ID=****")
  fi
}

# ONE SETTINGS OBJECT PER CLAUDE LAUNCH. Claude Code reads only the last
# --settings it is given, so a gateway route's env is merged INTO the runtime's
# hooks JSON (agents.yaml launch_args) and never added as a second flag. Only a
# gateway route carries env: any other claude launch keeps its argument
# byte-identical, and a sandbox (which strips the hooks) returns before the
# count. The aliases name the route's own pool, so no alias leaves it; the
# session header is the gateway's balancing key (one agent, one key).
_run_claude_settings() { # <model spelling> <gateway: 1|0> - rewrites AGENT_ARGS' one --settings
  local model="$1" via="$2" pool_prefix="" i n=0 at=-1 env_json
  [ "$via" = 1 ] || return 0
  for i in "${!AGENT_ARGS[@]}"; do
    if [ "${AGENT_ARGS[$i]}" = --settings ]; then n=$((n + 1)); at=$i; fi
  done
  [ "$n" = 1 ] || die "cel agent start: claude's launch carries $n --settings flags, not one - nothing was launched"
  case "$model" in */*) pool_prefix="${model%/*}/" ;; esac
  env_json="$(jq -nc --arg p "$pool_prefix" --arg s "$_GATEWAY_SESSION_ID" --arg opus "$(gateway_claude_alias_id opus)" \
    --arg sonnet "$(gateway_claude_alias_id sonnet)" --arg haiku "$(gateway_claude_alias_id haiku)" --arg fable "$(gateway_claude_alias_id fable)" '{
    ANTHROPIC_DEFAULT_OPUS_MODEL: ($p + $opus),
    ANTHROPIC_DEFAULT_SONNET_MODEL: ($p + $sonnet),
    ANTHROPIC_DEFAULT_HAIKU_MODEL: ($p + $haiku),
    ANTHROPIC_DEFAULT_FABLE_MODEL: ($p + $fable),
    ANTHROPIC_CUSTOM_HEADERS: ("x-session-id: " + $s)}')" \
    || die "cel agent start: could not build claude's gateway env - nothing was launched"
  # THE TASK CLASSES (cel subagents) in Claude Code's own subagent settings, in this route's pool: the routine class is
  # what its subagents run on, and scouting is the model its search subagent (the haiku alias) uses.
  declare -F subagent_models_for >/dev/null || . "${BASH_SOURCE[0]%/*}/subagents.sh"
  local classes bare_id; classes="$(subagent_models_for "${PROFILE_POOL_WS:-$(ws_name "${wsdir:-}" 2>/dev/null)}")"
  bare_id="$(jq -r '.routine // empty' <<<"$classes")"
  [ -z "$bare_id" ] || env_json="$(jq -c --arg v "$pool_prefix$(gateway_model_bare_id "${bare_id%%:*}")" '. + {CLAUDE_CODE_SUBAGENT_MODEL: $v}' <<<"$env_json")"
  bare_id="$(jq -r '.scout // empty' <<<"$classes")"
  [ -z "$bare_id" ] || env_json="$(jq -c --arg v "$pool_prefix$(gateway_model_bare_id "${bare_id%%:*}")" '. + {ANTHROPIC_DEFAULT_HAIKU_MODEL: $v}' <<<"$env_json")"
  # THE ROUTE, IN THIS ONE SETTINGS: Claude Code takes it before every settings file and before the shell, so the owner's file
  # and a project's change none of it (docs/gateway.md). The address the launch sends to; a helper that prints the token from the
  # file the route reads, since an argument is seen by every user of the box; and every other sign-in or provider emptied, which
  # removes one that a file sets. The file's path is quoted strictly: a path the helper cannot quote is refused.
  [ -n "$_GATEWAY_CLAUDE_TOKEN_FILE" ] \
    || die "cel agent start: claude's gateway route has no token file - nothing was launched"
  case "$_GATEWAY_CLAUDE_TOKEN_FILE" in *\'*) die "cel agent start: the gateway token file's path has a quote - nothing was launched" ;; esac
  local helper
  helper="test -r '$_GATEWAY_CLAUDE_TOKEN_FILE' && tr -d '\n' < '$_GATEWAY_CLAUDE_TOKEN_FILE'"
  env_json="$(jq -c --arg base "$_GATEWAY_CLAUDE_BASE" '. + {ANTHROPIC_BASE_URL: $base, ANTHROPIC_AUTH_TOKEN: "", ANTHROPIC_API_KEY: "",
    CLAUDE_CODE_OAUTH_TOKEN: ""} + ($ARGS.positional | map({(.): ""}) | add)' --args "${CLAUDE_ELSEWHERE_ENV[@]}" <<<"$env_json")" \
    || die "cel agent start: could not build claude's gateway env - nothing was launched"
  AGENT_ARGS[$((at + 1))]="$(jq -c --argjson e "$env_json" --arg h "$helper" '. + {env: $e, apiKeyHelper: $h}' <<<"${AGENT_ARGS[$((at + 1))]}")" \
    || die "cel agent start: claude's settings are not JSON - nothing was launched"
}

_run_profile_gateway_setup() { # <runtime> <agent-name> [require-key] [write-models]
  local runtime="$1" agent_name="$2" require_key="${3:-1}" write_models="${4:-1}"
  GATEWAY_ENV=()
  # Applied pools: the launch's door token must be on disk before its pane reads
  # it, and the policy must name it. A dry run writes nothing.
  if gateway_pools_applied && [ "$write_models" = 1 ]; then
    gateway_door_token_ensure "${PROFILE_POOL_WS:-}" \
      || die "cel run: cannot write the gateway door's token and policy (gateway.pools) - nothing was launched"
  fi
  # Before anything is written: pi and omp roots that overlap refuse the launch.
  case "$runtime" in pi|omp) agent_roots_check "$runtime" || die "launch refused: pi and omp agent roots overlap" ;; esac
  if [ "${PROFILE_VIA:-}" != gateway ]; then
    # NATIVE START, GATEWAY LATER. An omp session can switch models in flight,
    # and the launch environment is the only place it reads the gateway client
    # key and session identity - a running process cannot be handed them. So an
    # omp that starts on Codex (or on a direct Anthropic model) still gets
    # them, AND the gateway's providers registered in its models.yml, when this
    # box has a configured gateway with a readable key: a switch to a gateway
    # model is only possible if the model exists in the file omp read at start.
    # Optional, never fatal: a direct-only box (no gateway, no key) is left
    # alone with nothing written, and a gateway that is merely down warns and
    # launches without models - a gateway that is REQUIRED (PROFILE_VIA) takes
    # the branch below and fails closed. pi is unchanged (its provider list is
    # written per gateway launch).
    [ "$runtime" = omp ] || return 0
    gateway_installed || return 0
    local kf; kf="$(_gateway_key_file)"
    [ -r "$kf" ] && [ -s "$kf" ] || return 0
    _run_gateway_env "$runtime" "$agent_name" 0
    [ "$write_models" = 1 ] || return 0
    if ! gateway_ready; then
      c_warn "the gateway is not answering on $(gateway_url): $agent_name starts without gateway models (cel gateway status; restart it to switch to one)"
    elif ! gateway_omp_models_write; then
      c_warn "the gateway registered no model for $agent_name's omp - it starts on its own provider (cel gateway omp-scope --check)"
    fi
    return 0
  fi
  _run_gateway_env "$runtime" "$agent_name" "$require_key"
  if [ "$runtime" = pi ] && [ "$write_models" = 1 ]; then
    gateway_pi_models_write \
      || die "gateway launch: could not read the model list - cel gateway status"
    # FAIL CLOSED: the launch line names <provider>/<id>; a writer that
    # succeeded without registering that model would start a pane that dies
    # with "Unknown model".
    case "${PROFILE_MODEL:-}" in
      ompgw/*|ompgw-claude/*|ompgw-codex/*)
        gateway_pi_registered "$PROFILE_MODEL" \
          || die "gateway launch: pi's models.json does not list ${PROFILE_MODEL} - cel gateway status" ;;
    esac
  fi
  if [ "$runtime" = omp ] && [ "$write_models" = 1 ]; then
    gateway_omp_models_write \
      || die "gateway launch: could not write omp's gateway providers - cel gateway omp-scope --check"
    case "${PROFILE_MODEL:-}" in
      "$GATEWAY_OMP_PROVIDER"/*|"$GATEWAY_OMP_PROVIDER"-codex/*)
        gateway_omp_registered "$PROFILE_MODEL" \
          || die "gateway launch: omp's models.yml does not list ${PROFILE_MODEL} - cel gateway omp-scope --check" ;;
    esac
  fi
}

# The newest Sonnet the gateway serves, as a bare id. Before pools are applied
# only bare ids count - an omp/ or <pool>/ id is not what a bare launch is
# served. Once applied it serves only <pool>/<id>, and the pool is the
# reviewer route's to add back (review.pool, else the box default), so a
# configured pool's segment is dropped - never any other prefix.
_run_reviewer_catalog_model() { # <sonnet|opus> <gateway model catalog JSON>
  case "$1" in
    opus) printf 'claude-opus-5-6' ;;
    sonnet)
      local pools='[]'
      ! gateway_pools_applied || pools="$(_gateway_pool_names_json)"
      jq -r --argjson pools "$pools" '
        [
          .data[]?.id? // empty | split("/")
          | if length == 1 then .[0]
            elif length == 2 and (.[0] as $p | $pools | index($p)) then .[1]
            else empty end
          | select(test("^claude-sonnet-[0-9]+(-[0-9]+)?(-[0-9]{8})?$"))
          | . as $id
          | capture("^claude-sonnet-(?<major>[0-9]+)(-(?<minor>[0-9]+))?(-(?<date>[0-9]{8}))?$") as $v
          | {id: $id, major: ($v.major | tonumber),
             minor: (($v.minor // "0") | tonumber), date: ($v.date // "")}
        ]
        | sort_by([.major, .minor, .date])
        | last.id // empty
      ' <<< "$2"
      ;;
    *) return 1 ;;
  esac
}


# ── team members: the scoped-role launcher behind `cel team add` ────────────
# A team member is a short-lived scoped agent on one feature. It is started
# through ONE door - `cel team add`, which reserves its row in
# <ws>/.cel/teams/<feature>/team.json, writes a one-time launch token and
# calls `cel agent start member` - never by hand: the guard refuses `cel agent start member`
# typed by any agent and refuses every agent a read of the tokens, and this
# launcher starts nothing without a token it can spend.
_RUN_TEAM_FEATURE_RE='^[a-z0-9][a-z0-9-]{1,40}$'
_RUN_TEAM_ROLES=' builder product design qa platform release analyst '

run_team_dir() { printf '%s/.cel/teams/%s' "$1" "$2"; }   # <wsdir> <feature>

# THE TOKEN IS SPENT BEFORE IT IS CHECKED. The rename is atomic, so of two
# launches racing for one token exactly one gets it, and a token that then
# fails a check is gone too: every attempt costs cel team add a fresh one.
# Valid: a regular file (not a link) owned by this user, mode 600, one line of
# 32-128 lowercase hex, written within CEL_TEAM_TOKEN_MAX_AGE seconds (600).
_run_member_token_spend() { # <team-dir> <alias>; dies unless a valid token was spent
  local f="$1/launch/$2.token" spent owner mode mtime tok="" age max="${CEL_TEAM_TOKEN_MAX_AGE:-600}"
  local why="members are started by cel team add only, which writes it"
  [ -e "$f" ] || [ -L "$f" ] || die "cel agent start member: no launch token for $2 - $why"
  [ ! -L "$f" ] && [ -f "$f" ] || die "cel agent start member: the launch token for $2 is not a regular file - refused; $why"
  spent="$f.spent.$BASHPID"
  mv -fT -- "$f" "$spent" 2>/dev/null \
    || die "cel agent start member: the launch token for $2 was taken by another launch - nothing started"
  read -r owner mode mtime < <(stat -c '%u %a %Y' -- "$spent" 2>/dev/null) || true
  IFS= read -r tok < "$spent" || true
  rm -f -- "$spent"
  [ "${owner:-}" = "$(id -u)" ] && [ "${mode:-}" = 600 ] \
    || die "cel agent start member: the launch token for $2 is not this user's mode-600 file (spent, nothing started) - $why"
  [[ "$tok" =~ ^[0-9a-f]{32,128}$ ]] \
    || die "cel agent start member: the launch token for $2 does not hold a token (spent, nothing started) - $why"
  age=$(( EPOCHSECONDS - ${mtime:-0} ))
  [ "$age" -ge -5 ] && [ "$age" -le "$max" ] \
    || die "cel agent start member: the launch token for $2 is ${age}s old, older than ${max}s (spent, nothing started) - cel team add writes a fresh one per launch"
}

# The member row by alias, from a team that is open. Sets MEMBER_* in the
# caller: PRODUCT, ROLE, FOCUS, REPO, BRANCH, WT, BASE, MODEL, DIR.
_run_member_load() { # <wsdir> <feature> <alias>; dies on anything but one valid reserved row
  local wsdir="$1" feature="$2" alias="$3" dir tj row
  dir="$(run_team_dir "$wsdir" "$feature")"
  tj="$(jq -ce --arg f "$feature" 'select(type == "object" and .feature == $f and .state == "open"
          and (.members | type == "array") and (.product | type == "string" and length > 0))' "$dir/team.json" 2>/dev/null)" \
    || die "cel agent start member: $dir/team.json is missing, does not parse, names another feature or is not open"
  row="$(printf '%s' "$tj" | jq -c --arg a "$alias" '[.members[] | select(.alias == $a)] | if length == 1 then .[0] else empty end')"
  [ -n "$row" ] || die "cel agent start member: team $feature has no single member row for $alias"
  MEMBER_DIR="$dir"
  MEMBER_PRODUCT="$(printf '%s' "$tj" | jq -r .product)"
  # grep reads ALL of its input (no -q): under pipefail, -q exiting on the
  # first match SIGPIPEs the second writer and the pipeline reads as a miss.
  { ws_product_names "$wsdir"; ws_repo_names "$wsdir"; } | grep -xF -- "$MEMBER_PRODUCT" >/dev/null \
    || die "cel agent start member: team $feature names product '$MEMBER_PRODUCT', which workspace '$(ws_name "$wsdir")' does not have"
  IFS=$'\t' read -r MEMBER_ROLE MEMBER_FOCUS MEMBER_REPO MEMBER_BRANCH MEMBER_WT MEMBER_BASE MEMBER_MODEL < <(
    printf '%s' "$row" | jq -r '[.role, .focus, .repo, .branch, .worktree, .base_sha, .model]
      | map(if type == "string" and length > 0 then . else "-" end) | @tsv')
  [ "$(printf '%s' "$row" | jq -r '.state // ""')" = reserved ] \
    || die "cel agent start member: $alias is $(printf '%s' "$row" | jq -r '.state // "stateless"'), not reserved - cel team add reserves a row before it launches one"
  local v
  for v in MEMBER_ROLE MEMBER_FOCUS MEMBER_REPO MEMBER_BRANCH MEMBER_WT MEMBER_BASE MEMBER_MODEL; do
    [ "${!v}" != - ] || printf -v "$v" '%s' ""
  done
  case "$_RUN_TEAM_ROLES" in *" $MEMBER_ROLE "*) ;; *) die "cel agent start member: $alias has role '${MEMBER_ROLE:-none}' - want one of:$_RUN_TEAM_ROLES" ;; esac
  [ -f "$dir/members/$alias.md" ] \
    || die "cel agent start member: no scope packet $dir/members/$alias.md - a member is launched with its task, never into an empty pane"
  if [ -n "$MEMBER_REPO" ]; then
    ws_repo_names "$wsdir" | grep -xF -- "$MEMBER_REPO" >/dev/null \
      || die "cel agent start member: $alias names repo '$MEMBER_REPO', which this workspace does not have"
  fi
  [ "$MEMBER_ROLE" = builder ] || return 0
  # A builder writes ONE branch, team/<feature>/<name>, in ONE worktree under
  # the team directory, from the head the lead recorded.
  [ -n "$MEMBER_REPO" ] || die "cel agent start member: builder $alias names no repo"
  [[ "$MEMBER_BRANCH" =~ ^team/"$feature"/[A-Za-z0-9._-]+$ ]] && git check-ref-format --branch "$MEMBER_BRANCH" >/dev/null 2>&1 \
    || die "cel agent start member: builder $alias has branch '$MEMBER_BRANCH' - want team/$feature/<name>"
  [ "$MEMBER_WT" = "$dir/wt/$alias" ] \
    || die "cel agent start member: builder $alias has worktree '$MEMBER_WT' - want $dir/wt/$alias"
  [[ "$MEMBER_BASE" =~ ^[0-9a-f]{40}$ ]] \
    || die "cel agent start member: builder $alias has base_sha '$MEMBER_BASE' - want the lead's 40-hex integration head"
}

# The builder's worktree: a new branch at base_sha. An existing worktree is
# reused only when it is already on that branch (a lead relaunching a member
# whose start was not confirmed); anything else there is refused.
_run_member_worktree() { # <repodir> <worktree> <branch> <base> <dry>
  local repodir="$1" wt="$2" branch="$3" base="$4" dry="$5" on
  if [ "$dry" = 1 ]; then
    printf 'git -C %s worktree add -b %s %s %s\n' "$repodir" "$branch" "$wt" "$base"
    return 0
  fi
  if [ -e "$wt" ]; then
    on="$(git -C "$wt" symbolic-ref -q --short HEAD 2>/dev/null)" || on=""
    [ "$on" = "$branch" ] && [ "$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null)" = "$wt" ] \
      || die "cel agent start member: $wt exists and is not a worktree on $branch - nothing started"
    c_ok "reusing the worktree $wt on $branch"
    return 0
  fi
  # The builder's folder removed behind cel's back leaves its record, which pins the team branch (git branch -D refuses it):
  # that record is cleared and the branch, with the builder's commits, is checked out there again. A branch with no record
  # at this path (a retired member's, another team's) is still refused.
  if git -C "$repodir" worktree list --porcelain 2>/dev/null \
      | awk -v w="$wt" -v b="refs/heads/$branch" '$1 == "worktree" { p = substr($0, 10) } $1 == "branch" && p == w && $2 == b { f = 1 } END { exit !f }'; then
    mkdir -p "$(dirname "$wt")"
    _worktree_record_drop "$repodir" "$wt"
    git -C "$repodir" worktree add -q "$wt" "$branch" >/dev/null 2>&1 \
      || die "cel agent start member: git worktree add $wt $branch failed in $repodir"
    c_ok "the worktree $wt was removed: checked out $branch there again, with its commits"
    return 0
  fi
  git -C "$repodir" show-ref --verify -q "refs/heads/$branch" \
    && die "cel agent start member: branch $branch already exists in $repodir without its worktree - nothing started"
  git -C "$repodir" cat-file -e "$base^{commit}" 2>/dev/null \
    || git -C "$repodir" -c maintenance.auto=false fetch -q origin 2>/dev/null || true # no maintenance: reviewer_checkout_make
  git -C "$repodir" cat-file -e "$base^{commit}" 2>/dev/null \
    || die "cel agent start member: base $base is not in $repodir (fetched origin) - push the integration head first"
  mkdir -p "$(dirname "$wt")"
  _worktree_record_drop "$repodir" "$wt"
  git -C "$repodir" worktree add -q -b "$branch" "$wt" "$base" >/dev/null 2>&1 \
    || die "cel agent start member: git worktree add -b $branch $wt $base failed in $repodir"
}

# THE EXACT NATIVE AGENT IS UP: the inventory shows exactly one agent of that
# name, in the pane it was started in. 1 = not seen within the window.
_run_member_confirm() { # <name> <pane>
  local name="$1" pane="$2" total="${CEL_MEMBER_CONFIRM_MS:-15000}" poll="${CEL_PANE_READY_POLL_MS:-250}" t0 roster
  t0=$((${EPOCHREALTIME/./} / 1000))
  while :; do
    if roster="$(cel_agent_list 2>/dev/null)" \
       && [ "$(printf '%s' "$roster" | jq -r --arg n "$name" --arg p "$pane" \
            '[.result.agents[]? | select(.name == $n)] | if length == 1 and .[0].pane_id == $p then "yes" else "no" end' 2>/dev/null)" = yes ]; then
      return 0
    fi
    [ $(( ${EPOCHREALTIME/./} / 1000 - t0 )) -lt "$total" ] || return 1
    _run_ms_sleep "$poll"
  done
}

# RETIRE ONE MEMBER: close its exact pane, after proving the pane's agent IS
# that member - the inventory names exactly one agent with the alias, and the
# process in that pane carries the launch's CEL_ROLE=member, CEL_WORKSPACE,
# CEL_TEAM and CEL_TEAM_MEMBER (_run_pane_launch_env, the proof a reviewer's
# workspace is read by). A Rex member is proven the same way from its receipt
# and its runtime's own environment (_run_rex_member_proven), and only its own
# window closes - never the lead's session (lib/rex.sh rex_agent_close, which
# protects a window anyone else has a terminal in). A Rex member that already
# exited leaves a finished window, closed only when Rex shows nothing runs in
# it. A builder's worktree is removed only when it is clean
# and holds no commit that origin lacks - its branch pushed, or a launch that
# never got past its base - and its local branch goes with it, so a relaunch
# is not refused for it; otherwise it is kept and said so on stdout. --keep
# keeps it whatever its state. team.json is the caller's (cel team retire):
# this never touches it.
# 0 = closed, or already gone. 1 = refused, nothing closed, reason on stderr.
member_retire() { # <wsdir> <feature> <alias> [--keep]
  local wsdir="${1:-}" feature="${2:-}" alias="${3:-}" keep=0 dir roster rows n pane backend proof pws pteam palias
  local receipt crc
  _mr_refuse() { printf 'member_retire: %s - nothing closed\n' "$1" >&2; return 1; }
  case "${4:-}" in "") ;; --keep) keep=1 ;; *) _mr_refuse "unknown argument '$4' (want --keep)"; return 1 ;; esac
  [[ "$feature" =~ $_RUN_TEAM_FEATURE_RE ]] || { _mr_refuse "feature '$feature' is not a feature id"; return 1; }
  [ -n "$alias" ] && [ "$(cel_alias_norm "$alias")" = "$alias" ] || { _mr_refuse "'$alias' is not an agent alias"; return 1; }
  dir="$(run_team_dir "$wsdir" "$feature")"
  [ -d "$dir" ] || { _mr_refuse "no team directory $dir"; return 1; }
  # Retiring a member cancels a resume still owed to it (only an operator's
  # door does: lib/rex.sh rex_owed_cancel).
  [ ! -f "$(_rex_owed_dir)/$alias.tsv" ] || rex_owed_cancel "$alias" \
    || c_warn "could not cancel the resume owed to $alias - cel agent owed --drop $alias"
  roster="$(cel_agent_list 2>/dev/null)" && printf '%s' "$roster" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 \
    || { _mr_refuse "the live agent inventory is unreadable, so which pane is $alias is unknown"; return 1; }
  rows="$(printf '%s' "$roster" | jq -c --arg a "$alias" '[.result.agents[] | select(.name == $a)]')"
  n="$(printf '%s' "$rows" | jq length)"
  receipt="$(_rex_file "$alias")"
  case "$n" in
    0)
      if [ -f "$receipt" ] && _run_rex_member_proven "$receipt" "$wsdir" "$feature" "$alias" ""; then
        crc=0; rex_agent_close "$receipt" || crc=$?
        if [ "$crc" = 0 ]; then c_ok "$alias had exited - closed its finished Rex window"
        else printf 'kept the Rex terminal %s of the exited %s: Rex does not show it holding only that finished terminal\n' \
          "$(jq -r .pane_id "$receipt")" "$alias"; fi
      else
        c_ok "$alias is not live - no pane to close"
      fi ;;
    1)
      IFS=$'\t' read -r pane backend < <(printf '%s' "$rows" | jq -r '.[0] | [(.pane_id // ""), (.backend // "herdr")] | @tsv')
      [ -n "$pane" ] || { _mr_refuse "the live $alias has no pane id"; return 1; }
      if [ "$backend" = rex ] || [[ "$pane" == rex/* ]]; then
        _run_rex_member_proven "$receipt" "$wsdir" "$feature" "$alias" "$pane" \
          || { _mr_refuse "the agent named $alias in Rex terminal $pane cannot be proven to be member $alias of team $feature in $wsdir"; return 1; }
        crc=0; rex_agent_close "$receipt" || crc=$?
        case "$crc" in
          0) c_ok "closed $alias (its Rex window, terminal $pane)" ;;
          3) _mr_refuse "Rex does not show $alias's window (or session) holding only its own terminal $pane - protected"; return 1 ;;
          *) printf 'member_retire: closed the Rex window of %s but could not see it and its runtime gone - check rex ls\n' "$alias" >&2; return 1 ;;
        esac
      else
        proof="$(_run_pane_launch_env "$pane" member CEL_WORKSPACE CEL_TEAM CEL_TEAM_MEMBER)"
        IFS=$'\t' read -r pws pteam palias <<< "$proof"
        [ -n "$proof" ] && { [ "$pws" = "$wsdir" ] || [ "$pws" -ef "$wsdir" ]; } && [ "$pteam" = "$feature" ] && [ "$palias" = "$alias" ] \
          || { _mr_refuse "the agent named $alias in pane $pane cannot be proven to be member $alias of team $feature in $wsdir"; return 1; }
        herdr pane close "$pane" >/dev/null 2>&1 || { _mr_refuse "herdr could not close pane $pane"; return 1; }
        c_ok "closed $alias (pane $pane)"
      fi ;;
    *) _mr_refuse "$n live agents are named $alias - which one is the member is unknown"; return 1 ;;
  esac
  if [ "$keep" = 1 ]; then
    [ ! -d "$dir/wt/$alias" ] || printf 'kept worktree %s (--keep)\n' "$dir/wt/$alias"
    return 0
  fi
  _run_member_worktree_retire "$wsdir" "$dir" "$alias"
  return 0
}

# A REX MEMBER IS ITS RECEIPT AND ITS RUNTIME'S ENVIRONMENT: the receipt names
# this alias, role member, this team and workspace (and the roster's terminal,
# when given); a live runtime's /proc environ - fixed at exec, the same launch
# env herdr members are proven by - carries CEL_ROLE=member, this team, alias
# and workspace, and points CEL_REX_RECORD at this very receipt. An exited one
# is proven by its receipt alone; rex_agent_close then shows nothing runs.
_run_rex_member_proven() { # <receipt> <wsdir> <feature> <alias> <pane|"">
  local f="$1" wsdir="$2" feature="$3" alias="$4" pane="$5" rws pid item
  local -A env
  [ -f "$f" ] && [ ! -L "$f" ] && _rex_receipt_valid "$f" || return 1
  jq -e --arg a "$alias" --arg t "$feature" --arg p "$pane" \
    '.name == $a and .role == "member" and .team == $t and .backend == "rex" and ($p == "" or .pane_id == $p)' "$f" >/dev/null 2>&1 || return 1
  rws="$(jq -r '.workspace // ""' "$f")"
  [ -n "$rws" ] && { [ "$rws" = "$wsdir" ] || [ "$rws" -ef "$wsdir" ]; } || return 1
  _rex_live "$f" || return 0
  pid="$(jq -r .pid "$f")"
  while IFS= read -r -d '' item; do
    case "$item" in *=*) env["${item%%=*}"]="${item#*=}" ;; esac
  done < <({ cat "/proc/$pid/environ"; } 2>/dev/null)
  [ "${env[CEL_ROLE]:-}" = member ] && [ "${env[CEL_TEAM]:-}" = "$feature" ] && [ "${env[CEL_TEAM_MEMBER]:-}" = "$alias" ] \
    && [ "${env[CEL_REX_RECORD]:-}" = "$f" ] && [ -n "${env[CEL_WORKSPACE]:-}" ] \
    && { [ "${env[CEL_WORKSPACE]}" = "$wsdir" ] || [ "${env[CEL_WORKSPACE]}" -ef "$wsdir" ]; } || return 1
  # Still that generation once its environment was read.
  _rex_live "$f"
}

_run_member_worktree_retire() { # <wsdir> <team-dir> <alias>
  local wsdir="$1" dir="$2" alias="$3" row role repo branch wt dirty ahead repodir
  local -a heads=(HEAD)
  row="$(jq -c --arg a "$alias" '[.members[]? | select(.alias == $a)] | if length == 1 then .[0] else empty end' "$dir/team.json" 2>/dev/null)" || row=""
  [ -n "$row" ] || return 0
  IFS=$'\t' read -r role repo branch < <(printf '%s' "$row" | jq -r '[(.role // "-"), (.repo // "-"), (.branch // "-")] | @tsv')
  wt="$dir/wt/$alias"
  [ "$role" = builder ] && [ -d "$wt" ] || return 0
  if ! dirty="$(git -C "$wt" status --porcelain 2>/dev/null)"; then
    printf 'kept worktree %s (its state cannot be read)\n' "$wt"; return 0
  fi
  if [ -n "$dirty" ]; then printf 'kept worktree %s (uncommitted changes)\n' "$wt"; return 0; fi
  # The checkout and its branch hold nothing origin lacks: pushed, or never
  # moved past the base it was cut from.
  repodir="$wsdir/repos/$repo"
  ! git -C "$repodir" show-ref --verify -q "refs/heads/$branch" || heads+=("refs/heads/$branch")
  ahead="$(git -C "$wt" rev-list --count "${heads[@]}" --not --remotes=origin 2>/dev/null)" || ahead=""
  if [ "$ahead" != 0 ]; then
    printf 'kept worktree %s (%s commit(s) origin does not have)\n' "$wt" "${ahead:-an unknown number of}"; return 0
  fi
  if ! git -C "$repodir" worktree remove "$wt" >/dev/null 2>&1; then
    printf 'kept worktree %s (git worktree remove refused)\n' "$wt"; return 0
  fi
  c_ok "removed worktree $wt (nothing in it origin lacks)"
  if [ "${#heads[@]}" -gt 1 ]; then
    git -C "$repodir" branch -D "$branch" >/dev/null 2>&1 \
      && c_ok "deleted the local branch $branch (origin has every commit on it)" \
      || printf 'kept branch %s (git branch -D refused)\n' "$branch"
  fi
}

# The end of a launch's read note. A launch that failed before it came to a gate (the reader's own status ended it, or a
# setting it needed was missing) still says which file could not be read; a gate (75) has said so itself.
_run_read_note_end() { # <the launch's status>
  if [ "$1" -ne 0 ] && [ "$1" -ne 75 ] && [ -s "$CEL_READ_NOTE" ]; then cel_read_said ''; fi
  rm -f -- "$CEL_READ_NOTE"
}

# One admission boundary for both terminal hosts. The lock spans the final
# roster check and launch, so two concurrent Herdr/Rex starts cannot both
# observe the product absent. A subshell owns the descriptor: every return
# or refusal releases it without inheriting it into a Rex server's child.
cmd_run() (
  local arg
  # THE READ NOTE OF THIS LAUNCH (b302, lib/common.sh cel_read_gate): a file of its own, made before anything is
  # read and removed when the launch ends. Shell variable only: an agent this launch starts does not inherit it.
  CEL_READ_NOTE="${TMPDIR:-/tmp}/cel-read-note.$$.$BASHPID.$SRANDOM"
  { : > "$CEL_READ_NOTE"; } 2>/dev/null || die "cel: nothing was started or ended - could not make the read note in ${TMPDIR:-/tmp}"
  trap '_run_read_note_end "$?"' EXIT
  for arg in "$@"; do
    if [ "$arg" = --dry-run ]; then _cmd_run "$@"; return $?; fi
  done
  # A launch records the receipts, hooks and watcher this checkout's code
  # expects: never through the update window (lib/rt.sh). A dry run starts
  # nothing and is answered.
  # shellcheck source=lib/rt.sh
  . "$CEL_ROOT/lib/rt.sh"
  rt_require_current "cel agent start"
  local d fd
  d="$(_rex_state)"; mkdir -p "$d"; chmod 700 "$d"
  exec {fd}>"$d/launch.lock"
  flock -w 60 "$fd" || die 'cel agent start: another agent launch still owns admission; retry after it finishes'
  local _RUN_ADMISSION_FD="$fd" rc=0
  # Contain die/exit from resolution so the owner always unlocks explicitly,
  # even if a backend CLI happened to inherit a duplicate descriptor.
  ( _cmd_run "$@" ) || rc=$?
  flock -u "$fd"
  return "$rc"
)

# Only successful lane launches pin explicit choices. A new explicit profile
# supersedes its old model override; inherited workspace defaults stay unpinned.
_run_lane_choices_commit() { # cwd explicit-profile explicit-model runtime dry
  local cwd="$1" profile="$2" model="$3" runtime="$4" dry="$5" tmp
  [ "$dry" = 0 ] || return 0
  [ -n "$profile$model" ] || return 0
  mkdir -p "$cwd" || return 1
  if [ -n "$model" ]; then
    tmp="$(mktemp "$cwd/.launch-model.XXXXXX")" || return 1
    jq -n --arg runtime "$runtime" --arg model "$model" '{runtime:$runtime,model:$model}' > "$tmp" \
      && mv "$tmp" "$cwd/launch-model" || { rm -f "$tmp"; return 1; }
  elif [ -n "$profile" ]; then
    rm -f "$cwd/launch-model" || return 1
  fi
  if [ -n "$profile" ]; then
    tmp="$(mktemp "$cwd/.launch-profile.XXXXXX")" || return 1
    printf '%s\n' "$profile" > "$tmp" && mv "$tmp" "$cwd/launch-profile" \
      || { rm -f "$tmp"; return 1; }
  fi
}

_run_lane_model_valid() { # runtime model; offline syntax, never a provider probe
  local m="$2" long=""
  [ -n "$(agent_model_flag "$1")" ] || return 1
  if [ "$1" = claude ]; then
    # once pools apply an id may be marked for the long context, as an alias may, and a model may name its pool; whether
    # this box has it and the workspace bills it, the launch asks
    if gateway_pools_applied; then
      long='(\[1m\])?'
      if [[ "$m" == */* && "${m%%/*}" =~ $_GATEWAY_POOL_NAME_RE ]]; then m="${m#*/}"; fi
    fi
    case "$m" in sonnet|opus|haiku|fable|sonnet\[1m\]|opus\[1m\]) return 0 ;; esac
    [[ "$m" =~ ^claude-(sonnet|opus|haiku|fable)-[0-9]+(-[0-9]+)*${long}$ ]] || return 1
  else
    [[ "$2" =~ ^[a-zA-Z[:digit:]][a-zA-Z[:digit:]_./:+@-]*$ ]] || return 1
  fi
}

_run_lane_remember_current_model() { # cwd name runtime model pid dry
  local cwd="$1" name="$2" runtime="$3" model="$4" pid="$5" dry="$6" f actual=""
  [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] || die 'cel agent start: expected a live runtime PID'
  f="$(_rex_file "$name")"
  [ -f "$f" ] && _rex_receipt_valid "$f" && _rex_live "$f" \
    || die 'cel agent start: no matching live managed Rex lane receipt'
  jq -e --arg cwd "$cwd" --arg name "$name" --arg rt "$runtime" --argjson pid "$pid" \
    '.cwd == $cwd and .name == $name and .agent == $rt and .pid == $pid and .role == "solo" and .backend == "rex"' "$f" >/dev/null \
    || die 'cel agent start: current lane PID/runtime/identity does not match'
  actual="$(_run_argv_flag "$(_run_proc_root)/$pid/cmdline" "$(agent_model_flag "$runtime")")" || true
  [ "$actual" = "$model" ] && _rex_live "$f" \
    || die 'cel agent start: requested model is not the current runtime launch model'
  _run_lane_choices_commit "$cwd" '' "$model" "$runtime" "$dry" || die 'cel agent start: could not remember lane model'
  printf 'Lane model%s: %s (verified live PID %s; no restart)\n' "$([ "$dry" = 0 ] || printf ' preview')" "$model" "$pid"
}

_cmd_run() { # shared role/runtime resolution; cmd_run holds admission for actual starts
  local role="" repo="" product="" workspace="" branch="" pr="" dry_run=0 force=0
  local restart=0 fresh=0 pane_opt="" solo_forced=0 lane=""
  local sandbox="" sandbox_models="" sandbox_tokens=100000000 sandbox_requests=100000 sandbox_ttl=1440 sandbox_restart=0 sandbox_image="" sandbox_size="" base_ref="" sandbox_branch=""
  local profile="" model_opt="" thinking_opt="" remember_model_pid="" handoff=""
  local CEL_OPENCODE_CONFIG_FILE="" CEL_OPENCODE_AGENT=""
  local session_backend="${CEL_SESSION_BACKEND:-}" backend_opt=""
  local team="" member="" MEMBER_DIR="" MEMBER_PRODUCT="" MEMBER_ROLE="" MEMBER_FOCUS=""
  local MEMBER_REPO="" MEMBER_BRANCH="" MEMBER_WT="" MEMBER_BASE="" MEMBER_MODEL=""
  local review_focus="" review_kind="" review_job="" review_inbox="" review_lane="" review_shared=""
  # The call as made: a plain `cel agent start reviewer` relaunches itself once per
  # reviewer the PR needs (_run_reviewer_set).
  local -a _run_argv=("$@")

  if [ $# -gt 0 ]; then
    case "$1" in
      orchestrator|reviewer) role="$1"; shift ;;
      # cel team add's launcher; see _run_member_token_spend.
      member) role=member; shift ;;
      core) role=core; shift ;;
      # SOLO IS THE PRODUCT'S AGENT, not a new kind of pane: same directory,
      # mailbox, alias, resume and one-per-product refusal whether it is
      # started as `cel agent start solo` or `cel agent start orchestrator`.
      solo) role=orchestrator; solo_forced=1; shift ;;
      # A PRODUCT'S LEAD (core/roles/lead.md): a standing agent beside the
      # product's own, which owns the product's backlog and never builds.
      lead) role=lead; shift ;;
      --*) : ;;
      *) die "cel agent start: unknown role '$1' (want core, orchestrator, solo, lead or reviewer; omit for direct)" ;;
    esac
  fi

  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)      repo="$2"; shift 2 ;;
      --product)   product="$2"; shift 2 ;;
      --workspace) workspace="$2"; shift 2 ;;
      --pr)        pr="$2"; shift 2 ;;
      --profile)   profile="$2"; shift 2 ;;
      --model)     model_opt="$2"; shift 2 ;;
      --thinking)  thinking_opt="$2"; shift 2 ;;
      --session-backend) backend_opt="$2"; shift 2 ;;
      --dry-run)   dry_run=1; shift ;;
      --force)     force=1; shift ;;
      --restart)   restart=1; shift ;;
      --fresh)     fresh=1; shift ;;
      --pane)      pane_opt="$2"; restart=1; shift 2 ;;
      --lane)      lane="$2"; shift 2 ;;
      --remember-current-model) remember_model_pid="$2"; shift 2 ;;
      --team)    team="$2"; shift 2 ;;
      --member)  member="$2"; shift 2 ;;
      --handoff) handoff="$2"; shift 2 ;;
      --sandbox) sandbox="$2"; shift 2 ;;
      --sandbox-models) sandbox_models="$2"; shift 2 ;;
      --sandbox-max-tokens) sandbox_tokens="$2"; shift 2 ;;
      --sandbox-max-requests) sandbox_requests="$2"; shift 2 ;;
      --sandbox-ttl) sandbox_ttl="$2"; shift 2 ;;
      --sandbox-image) sandbox_image="$2"; shift 2 ;;
      --sandbox-size) sandbox_size="$2"; shift 2 ;;
      --base-ref) base_ref="$2"; shift 2 ;;
      --sandbox-branch) sandbox_branch="$2"; shift 2 ;;
      --focus)   [ "$review_kind" != qa ] || die "cel agent start reviewer: --focus and --qa name two different agents (an extra reviewer, a QA agent) - start each with its own call"
                 review_focus="$2"; review_kind=review; shift 2 ;;
      --qa)      [ "$review_kind" != review ] || die "cel agent start reviewer: --focus and --qa name two different agents (an extra reviewer, a QA agent) - start each with its own call"
                 review_focus="$2"; review_kind=qa; shift 2 ;;
      --job)     review_job="$2"; shift 2 ;;
      --shared)  review_shared="$2"; shift 2 ;;
      *) die "cel agent start: unknown argument '$1'" ;;
    esac
  done
  [ "$review_kind" != review ] || [ "$role" = reviewer ] \
    || die "cel agent start: --focus names an extra PR reviewer's focus (cel agent start reviewer --repo r --pr n --focus f); a team member's comes from cel team add"
  [ "$review_kind" != qa ] || [ "$role" = reviewer ] \
    || die "cel agent start: --qa names a PR's QA agent (cel agent start reviewer --repo r --pr n --qa f); a team member's comes from cel team add"
  [ -z "$review_job" ] || [ "$role" = reviewer ] \
    || die "cel agent start: --job names the repo reviewer's job (cel agent start reviewer --repo r --pr n --job <id>), which its recurring job starts"
  [ -z "$review_shared" ] || [ "$role" = reviewer ] \
    || die "cel agent start: --shared names a shared agent's job (cel agent start reviewer --repo r --pr n --shared <name>), which the box's dispatcher starts"
  [ -z "$review_job" ] || [ -z "$review_shared" ] \
    || die "cel agent start reviewer: --job and --shared start two different reviewers (a product's repo reviewer, a shared agent) - start each with its own call"
  # What was NAMED, before defaults fill it in: a Rex receipt's relaunch line
  # (_run_rex_relaunch) repeats only the owner's explicit choices.
  local profile_opt="$profile"
  if [ -n "$remember_model_pid" ]; then
    [ "$solo_forced" = 1 ] && [ -n "$lane" ] && [ -n "$model_opt" ] \
      && [ -z "$profile$thinking_opt$backend_opt$repo$pr$pane_opt$handoff" ] \
      && [ "$restart$fresh$force" = 000 ] \
      || die 'cel agent start: --remember-current-model PID requires solo --lane and --model only (plus product/workspace/dry-run)'
  fi
  session_backend="${backend_opt:-${session_backend:-herdr}}"
  case "$session_backend" in herdr|rex) ;; *) die 'cel agent start: --session-backend wants herdr or rex' ;; esac
  # AN AGENT IN A SANDBOX (docs/sandboxes.md "Agents"): a product's
  # agent whose runtime runs in a sandbox, watched through a Rex window. Its
  # conversation lives in the sandbox's tmux session, so it never resumes a
  # native session here; reconnecting reuses the sandbox.
  if [ -n "$sandbox" ]; then
    [ "$role" = orchestrator ] || die "cel agent start --sandbox: only a product's agent runs in a sandbox"
    [ -z "$pane_opt$handoff$remember_model_pid" ] \
      || die 'cel agent start --sandbox: --pane and --handoff are for agents on this host; to start the agent in its sandbox again, stop its Rex window and run the same line'
    # --restart starts the runtime in its sandbox again (its tmux session
    # goes first); nothing on this host is restarted in place.
    sandbox_restart="$restart" restart=0
    [ -z "$backend_opt" ] || [ "$backend_opt" = rex ] || die 'cel agent start --sandbox: an agent in a sandbox is watched through Rex (--session-backend rex)'
    [ -n "$sandbox_models" ] \
      || die 'cel agent start --sandbox: name the models its capped token may use (--sandbox-models a,b): the proxy refuses every other'
    [[ "${sandbox_models//,/}" =~ [^[:space:]] ]] || die 'cel agent start --sandbox: --sandbox-models names no model'
    local _sv
    for _sv in "--sandbox-max-tokens=$sandbox_tokens" "--sandbox-max-requests=$sandbox_requests" "--sandbox-ttl=$sandbox_ttl"; do
      [[ "${_sv#*=}" =~ ^[1-9][0-9]*$ ]] || die "cel agent start --sandbox: ${_sv%%=*} wants a whole number above 0, not '${_sv#*=}'"
    done
    # A STEP STARTED FROM ITS PRODUCT'S IMAGE (docs/agent-images.md "Steps
    # start from it") names that image by its digest: the sandbox is made
    # from it, and refused when its provider says it runs another.
    # On Daytona the image is a snapshot, which Daytona names (cel-agent-<sha256
    # of the recipe>) and reports by that name alone.
    [ -z "$sandbox_image" ] || [[ "$sandbox_image" =~ ^sha256:[0-9a-f]{64}$ ]] \
      || { [ "$sandbox" = daytona ] && [[ "$sandbox_image" =~ ^[A-Za-z0-9][A-Za-z0-9._:/-]*$ ]]; } \
      || die "cel agent start --sandbox: --sandbox-image names an image by its digest (sha256: and 64 hex digits), not '$sandbox_image': the sandbox is checked against it"
    # ITS SIZE (docs/sandboxes.md "Size"), where its provider sets one at
    # create (Daytona v2): a named size, then any part changed
    # (medium,disk=60). cel sandbox create judges the words.
    [ -z "$sandbox_size" ] || [[ "$sandbox_size" =~ ^[a-z0-9.=,-]+$ ]] \
      || die "cel agent start --sandbox: --sandbox-size wants a size (small, medium, large, then cores=N, memory=GIB, memory-max=GIB or disk=GIB), not '$sandbox_size'"
    session_backend=rex backend_opt=rex fresh=1
  elif [ -n "$sandbox_models$sandbox_image$sandbox_size" ]; then
    die 'cel agent start: --sandbox-models, --sandbox-image and --sandbox-size go with --sandbox <provider>'
  fi
  # --base-ref is the sandbox's checkout's base (_run_sandbox_base): nothing
  # else starts from one.
  [ -z "$base_ref" ] || [ -n "$sandbox" ] \
    || die "cel agent start: --base-ref goes with --sandbox (the sandbox's checkout starts from that branch of the repo's origin)"
  # --sandbox-branch is the branch the sandbox's work is on (a pipeline run's):
  # it goes with --sandbox, and must be a branch name.
  [ -z "$sandbox_branch" ] || [ -n "$sandbox" ] \
    || die "cel agent start: --sandbox-branch goes with --sandbox (the sandbox's work is on that branch)"
  [ -z "$sandbox_branch" ] || git check-ref-format --branch "$sandbox_branch" >/dev/null 2>&1 \
    || die "cel agent start --sandbox: --sandbox-branch '$sandbox_branch' is not a branch name"

  # Core resolves NO workspace - see _run_core. It has to return before the
  # resolution below, which would otherwise die for want of one.
  case "$role" in
    orchestrator|core|lead) ;;
    *) [ "$restart" -eq 0 ] && [ "$fresh" -eq 0 ] \
         || die "cel agent start: --restart and --fresh are for core and product agents only - reviewers never resume" ;;
  esac
  if [ "$role" = core ]; then
    [ -z "$repo$product$workspace$pr" ] \
      || die "cel agent start core: core stands in no workspace - --repo/--product/--workspace/--pr do not apply"
    _run_core "$profile" "$model_opt" "$thinking_opt" "$dry_run" "$restart" "$fresh" "$force" "$pane_opt"
    return $?
  fi
  local wsdir
  if [ -n "$workspace" ]; then
    wsdir="$(registry_require "$workspace")" || exit 1
  else
    wsdir="$(ws_current)" || die_err "cel agent start: not inside a workspace (cd into one, or pass --workspace <name>)"
  fi
  if [ -z "$backend_opt" ] && [ -z "${CEL_SESSION_BACKEND:-}" ]; then
    session_backend="$(_wsy "$wsdir" '.session_backend')"
    session_backend="${session_backend:-herdr}"
    case "$session_backend" in herdr|rex) ;; *) die 'workspace session_backend must be herdr or rex' ;; esac
  fi

  # A TEAM MEMBER comes from cel team add only: its token first (spent even
  # when what follows refuses), then its reserved row in team.json, which names
  # the product, the repo and - for a builder - branch, worktree and base. A
  # dry run previews and spends nothing. A member lives where its lead does:
  # a lead running in Rex (cel team add inherits its CEL_SESSION_BACKEND=rex)
  # gets it as a window in the lead's own Rex session; otherwise it joins its
  # feature's herdr tab. A workspace default never moves it off its lead's host.
  if [ "$role" = member ]; then
    [[ "$team" =~ $_RUN_TEAM_FEATURE_RE ]] \
      || die "cel agent start member: --team wants a feature id ([a-z0-9][a-z0-9-]{1,40}), got '$team'"
    [ -n "$member" ] && [ "$(cel_alias_norm "$member")" = "$member" ] \
      || die "cel agent start member: --member wants the alias cel team add gave the member, got '$member'"
    [ -z "$repo$product$pr$lane$pane_opt$handoff$profile$model_opt$thinking_opt$backend_opt" ] && [ "$force" = 0 ] \
      || die "cel agent start member: everything but --workspace, --team and --member comes from the member's row in team.json"
    # b302: the spend is the first thing a member launch does; a read that failed stops it before the token is spent.
    cel_read_gate || return $?
    [ "$dry_run" = 1 ] || _run_member_token_spend "$(run_team_dir "$wsdir" "$team")" "$member"
    _run_member_load "$wsdir" "$team" "$member"
    repo="$MEMBER_REPO"; product="$MEMBER_PRODUCT"; model_opt="$MEMBER_MODEL"
    session_backend=herdr
    [ "${CEL_SESSION_BACKEND:-}" != rex ] || session_backend=rex
  elif [ -n "$team$member" ]; then
    die "cel agent start: --team and --member belong to cel agent start member (cel team add's launcher)"
  fi

  # FAIL CLOSED ON IDENTITY. A pane whose declared GitHub account
  # cannot produce a token would act as whichever account is active - the
  # exact mistake the github: block exists to prevent. Dry runs too: a
  # preview of a launch that would refuse must not look like a success.
  ws_github_ready "$wsdir" \
    || die "cel agent start: refusing to launch for workspace '$(ws_name "$wsdir")': $(ws_github_fix "$(ws_github_user "$wsdir")")"

  # --repo is required for every mode, unless there is exactly one
  # thing to default to. For an orchestrator that thing is a PRODUCT: a
  # workspace of two repos in one declared product has one orchestrator, and
  # making it name a repo would be asking for information it does not have.
  if [ -z "$repo" ] && [ -z "$product" ]; then
    local repos prods; mapfile -t repos < <(ws_repo_names "$wsdir")
    mapfile -t prods < <(ws_product_names "$wsdir")
    if { [ "$role" = orchestrator ] || [ "$role" = lead ]; } && [ "${#prods[@]}" -eq 1 ]; then
      product="${prods[0]}"
    elif [ "${#repos[@]}" -eq 1 ]; then
      repo="${repos[0]}"
    elif [ "$role" = orchestrator ] || [ "$role" = lead ]; then
      die "cel agent start: --product or --repo is required (workspace '$(ws_name "$wsdir")' has ${#prods[@]} products)"
    else
      die "cel agent start: --repo is required (workspace '$(ws_name "$wsdir")' has ${#repos[@]} repos)"
    fi
  fi
  [ -z "$lane" ] || [ "$role" = orchestrator ] \
    || die "cel agent start: --lane names a solo product's extra agent (cel agent start solo --product <p> --lane <name>)"
  # --product is an orchestrator's flag; every other role works in a checkout.
  [ "$role" = "orchestrator" ] || [ "$role" = lead ] || [ -n "$repo" ] || [ "$role" = member ] \
    || die "cel agent start: --repo is required for $role (--product names a product, which has no checkout of its own)"
  # THE LAUNCH'S PRODUCT, decided here for every kind of launch: its skills view
  # (_run_workspace_skills) and its role file follow it. --product names it, and must
  # list --repo when both are given: a declared product's skills must not reach another
  # repo's checkout, so a mismatch is refused before anything starts. Without --product
  # it is the repo's (_run_repo_product). A reviewer is always its repo's product, whatever
  # --product says, and a team member has its product from its row (above).
  if [ -n "$product" ] && [ -n "$repo" ] && [ "$role" != reviewer ] \
    && ws_product_declared "$wsdir" "$product" && ! _run_product_lists_repo "$wsdir" "$product" "$repo"; then
    die "cel agent start: $repo is not one of $product's repos ($(ws_product_repos "$wsdir" "$product" | paste -sd, - | sed 's/,/, /g')) - nothing started"
  fi
  if [ -n "$repo" ] && { [ "$role" = reviewer ] || [ -z "$product" ]; }; then
    product="$(_run_repo_product "$wsdir" "$repo")"
  fi
  # An orchestrator or a lead is a product's agent, and a repo in no product has none.
  if [ -n "$repo" ] && [ -z "$product" ] && { [ "$role" = orchestrator ] || [ "$role" = lead ]; }; then
    die "cel agent start $role: $repo is in no product - no declared product lists it, and its name is another product's; name the product with --product - nothing started"
  fi

  local tag="${role:-direct}" alias_name cwd runtime rolefile="" bind="$repo"
  local review_head="" review_base="" review_path="" repodir="" label solo=0 build_mode="" review_kept=0
  # (the repo reviewer's review of one PR, --job, and a shared agent's job,
  # --shared, are cases of their own)
  case "$role${review_job:+/job}${review_shared:+/shared}" in
    "")
      alias_name="$repo/direct"
      cwd="$wsdir/repos/$repo"
      runtime="$(ws_runtime "$wsdir" orchestrator)"
      ;;
    orchestrator)
      # --repo still works and means "the product this repo belongs to", so a
      # member repo never opens an orchestrator of its own.
      bind="$product"
      alias_name="$product/orch"
      cwd="$(ws_product_dir "$wsdir" "$product")"
      runtime="$(ws_runtime "$wsdir" orchestrator)"
      # Every product's agent is its solo agent: it builds and ships the
      # product itself. Any other mode is refused - guessing would hand a
      # product to the wrong agent.
      build_mode="$(ws_build_mode "$wsdir" "$product")"
      [ "$build_mode" = solo ] \
        || die "cel agent start: product '$product' has mode '$build_mode' - want solo (workspace.yaml; cel mode $product solo)"
      solo=1
      rolefile="$CEL_ROOT/core/roles/solo.md"
      # A LANE is a second (third, ...) solo agent on the same product, for a
      # separate goal: its own pane, name (<product>-<lane>), mailbox,
      # directory and session, working in the product's repos through its
      # own worktrees.
      if [ -n "$lane" ]; then
        [ "$lane" != orch ] || die "cel agent start solo --lane: 'orch' is the product's main agent - leave --lane off for it"
        [ "$lane" != lead ] || die "cel agent start solo --lane: 'lead' is the product's lead (cel agent start lead --product $product) - pick another lane name"
        [[ "$lane" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] \
          || die "cel agent start solo --lane: '$lane' - use lowercase letters and digits, single dashes between them"
        alias_name="$product/$lane"
        _run_lane_name_free "$wsdir" "$product" "$lane"
        cwd="$(ws_solo_dir "$wsdir" "$product")/lane-$lane"
      fi
      # ONE LOGIN RUNS A PRODUCT (products[].home): on a teammate's login its
      # agent - main or lane - would be a second builder over the same repos
      # with review state of its own. Refused here, dry runs too, unless the
      # operator says they mean it. Recording a live lane's model starts
      # nothing, so it is not asked.
      if [ "$force" -eq 0 ] && [ -z "$remember_model_pid" ]; then
        local home_why
        home_why="$(ws_product_home_check "$wsdir" "$product")" \
          || die "cel agent start: $home_why - ask $(ws_product_home "$wsdir" "$product"), or pass --force"
      fi
      ;;
    lead)
      # ONE LEAD PER PRODUCT, AND ONLY WHERE THE PRODUCT ASKS FOR ONE
      # (products[].lead: true, ws_product_lead). It owns the backlog - adds,
      # ranks, signs off and judges items - and never builds, so it stands in
      # a directory of its own under the product's .cel/products/<p>/, never
      # in a checkout. --repo means the product the repo is in, as for the
      # product's agent.
      grep -qxF -- "$product" <<< "$(ws_product_names "$wsdir")" \
        || die "cel agent start lead: '$product' is not a product of workspace '$(ws_name "$wsdir")'"
      bind="$product"
      local lead_opt
      lead_opt="$(ws_product_lead "$wsdir" "$product")"
      case "$lead_opt" in
        true) ;;
        false) die "cel agent start lead: $product has no lead - a product opts in with lead: true in workspace.yaml (products[].lead); nothing started" ;;
        *) die "cel agent start lead: $product declares lead: $lead_opt - want true or false; nothing started" ;;
      esac
      build_mode="$(ws_build_mode "$wsdir" "$product")"
      [ "$build_mode" = solo ] \
        || die "cel agent start lead: product '$product' has mode '$build_mode' - a lead needs a solo product to build its backlog (cel mode $product solo)"
      alias_name="$product/lead"
      [ "$(_run_agent_name "$alias_name")" = "$product-lead" ] \
        || die "cel agent start lead: '$product' makes the agent name '$(_run_agent_name "$alias_name")', not '$product-lead' (names are cut to 32 characters)"
      cwd="$(ws_lead_dir "$wsdir" "$product")"
      runtime="$(ws_runtime "$wsdir" orchestrator)"
      rolefile="$CEL_ROOT/core/roles/lead.md"
      # The lead runs where its product's agent runs (products[].home).
      if [ "$force" -eq 0 ]; then
        local lead_home_why
        lead_home_why="$(ws_product_home_check "$wsdir" "$product")" \
          || die "cel agent start lead: $lead_home_why - ask $(ws_product_home "$wsdir" "$product"), or pass --force"
      fi
      ;;
    # THE REPO REVIEWER'S REVIEW OF ONE PR (docs/pipelines.md "The repo
    # reviewer"): a fresh reviewer session of <product>-job-<id>, started by
    # its recurring job for the PR and head its record is launching now -
    # never another - that signs and reads mail as the PR's review alias,
    # recorded in its Rex receipt (the receipt binds the session to that PR:
    # cel_assert_reviewer_identity). It replaces the last review's runtime,
    # and stands in a checkout of that head made new for this review
    # (_run_repo_review_folder): nothing of another PR's review is left in
    # its folder but the memory file. No pane per PR and no row in the
    # reviewer registry: it is the product's, and outlives its PRs.
    reviewer/job)
      [ -n "$pr" ] || die "cel agent start reviewer: --pr is required"
      [ -z "$review_focus" ] \
        || die "cel agent start reviewer --job: the repo reviewer is a PR's plain reviewer - an extra reviewer or QA agent (--focus, --qa) starts as one of its own"
      [[ "$review_job" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "cel agent start reviewer --job: '$review_job' is not a recurring job's id"
      runtime=pi
      ws_review_declared "$wsdir" \
        || die "cel agent start reviewer: workspace '$(ws_name "$wsdir")' declares no review: block"
      # b302: the reviewer's first side effects (a pane, a recorded review, a stopped predecessor) come after this.
      cel_read_gate || return $?
      local rproduct job_key review_author=""
      rproduct="$product"
      [ -n "$rproduct" ] || die "cel agent start reviewer --job: $repo is no product's repo here"
      alias_name="$rproduct/job-$review_job"
      [ "$(_run_agent_name "$alias_name")" = "$rproduct-job-$review_job" ] \
        || die "cel agent start reviewer --job: its agent would be cut to $(_run_agent_name "$alias_name") (a name is at most 32 characters) - give the job a shorter id"
      review_inbox="$(_run_agent_name "$repo/pr-$pr-review")"
      job_key="$(_run_record_launching "$wsdir/.cel/recurring/$rproduct/$review_job/events.jsonl")" \
        || die "cel agent start reviewer --job: the record of $rproduct's job $review_job cannot be read"
      IFS=$'\t' read -r job_key _ review_author <<<"$job_key"
      case "$job_key" in
        "$repo#$pr@"?*) review_head="${job_key#"$repo#$pr@"}" ;;
        '') die "cel agent start reviewer --job: $rproduct-job-$review_job starts only the review its job record is launching, and it is launching none - ask for one with cel agent start reviewer --repo $repo --pr $pr" ;;
        *) die "cel agent start reviewer --job: $rproduct-job-$review_job's job record is launching $job_key, not $repo#$pr - one review at a time" ;;
      esac
      rolefile="$CEL_ROOT/core/roles/pr-reviewer.md"
      session_backend=rex
      repodir="$wsdir/repos/$repo"
      review_lane="$(ws_solo_dir "$wsdir" "$rproduct")/lane-job-$review_job"
      cwd="$review_lane/review" review_path="$review_lane/review"
      if [ "$dry_run" -eq 0 ]; then
        have jq || die "cel agent start reviewer: jq is not on PATH"
        local facts why roster rf
        # The PR's own reviewer, live from before its product had a repo
        # reviewer, reads the PR's review alias: it reviews the PR until it
        # is retired, and no session reads that mailbox beside it.
        roster="$(cel_agent_list 2>/dev/null)" \
          && printf '%s' "$roster" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 \
          || die "cel agent start reviewer --job: native inventory is unreadable - nothing changed"
        ! printf '%s' "$roster" | jq -e --arg n "$review_inbox" 'any(.result.agents[]; .name == $n)' >/dev/null \
          || die "cel agent start reviewer --job: $repo#$pr's own reviewer $review_inbox is live and reads its mail - it reviews $repo#$pr until it is retired (cel agent stop reviewer $repo#$pr)"
        facts="$(_run_reviewer_pr_facts "$wsdir" "$repo" "$pr")" \
          || die "cel agent start reviewer --job: cannot read $repo#$pr from its forge - nothing changed"
        review_base="${facts#*$'\t'}"
        # A first runtime is admitted against the box agent budget; one that
        # replaces the last review's adds nothing to the box.
        rf="$(_rex_file "$(_run_agent_name "$alias_name")")"
        if ! { [ -f "$rf" ] && _rex_receipt_valid "$rf" && _rex_live "$rf"; }; then
          local budget_why
          budget_why="$(budget_admit reviewer "$roster")" \
            || die "cel agent start reviewer --job: $budget_why - nothing changed"
        fi
        why="$(_run_repo_review_folder "$repodir" "$review_path" "$pr" "$review_head")" \
          || die "cel agent start reviewer --job: $why"
      fi
      ;;
    # A SHARED AGENT'S JOB (docs/shared-agents.md "A job's session"): one
    # fresh session of the box's shared agent <name> for one product, started
    # by the box's dispatcher for the PR and head the product's record of
    # that agent is launching now - never another. Its Rex label is
    # <name>-j<seq>; it reads mail and signs as the PR's review (or QA)
    # alias, recorded in its receipt as the repo reviewer's is. It stands in
    # its job's folder, <ws>/.cel/shared/<name>/<product>/<seq>/job: a
    # checkout of that head (review), pi's own memory (pi-memory, so none
    # carries over) and its brief. The one memory it keeps is the product's
    # MEMORY.md above every job's folder. It runs on this workspace's own
    # reviewer or QA model. No pane per PR and no row in the reviewer
    # registry: it is the run's, and its sweep ends it.
    reviewer/shared)
      [ -n "$pr" ] || die "cel agent start reviewer: --pr is required"
      [ "$review_kind" != review ] \
        || die "cel agent start reviewer --shared: a shared agent is a PR's plain reviewer or its QA agent (--qa) - an extra reviewer (--focus) starts as one of its own"
      [ -z "$profile$model_opt$thinking_opt" ] \
        || die "cel agent start reviewer --shared: a shared agent's job runs on this workspace's own reviewer model (its review: block and role_profiles) - --profile, --model and --thinking do not apply"
      [[ "$review_shared" =~ ^[a-z0-9][a-z0-9_-]{0,19}$ ]] \
        || die "cel agent start reviewer --shared: '$review_shared' is not a shared agent's name"
      runtime=pi
      ws_review_declared "$wsdir" \
        || die "cel agent start reviewer: workspace '$(ws_name "$wsdir")' declares no review: block"
      # b302: the reviewer's first side effects (a pane, a recorded review, a stopped predecessor) come after this.
      cel_read_gate || return $?
      local sproduct sdecl skind sfocus sabout sstopped sdir skey sseq sroster sreader sbudget sfacts swhy
      sproduct="$product"
      [ -n "$sproduct" ] || die "cel agent start reviewer --shared: $repo is no product's repo here"
      sdecl="$(_run_shared_decl "$review_shared")" || die "cel agent start reviewer --shared: $sdecl - nothing started"
      IFS=$'\t' read -r skind sfocus sabout <<<"$sdecl"
      [ "$sfocus" != - ] || sfocus=""
      sstopped="$(_run_shared_stopped "$review_shared")"
      [ -z "$sstopped" ] \
        || die "cel agent start reviewer --shared: shared:$review_shared was stopped by the owner at $sstopped - it takes no job from any product until he starts it again; nothing started"
      case "$skind" in
        reviewer) [ -z "$review_kind" ] || die "cel agent start reviewer --shared: shared:$review_shared is a reviewer: its job takes no --qa" ;;
        qa) [ "$review_kind" = qa ] && [ "$review_focus" = "$sfocus" ] \
              || die "cel agent start reviewer --shared: shared:$review_shared is a QA agent of focus $sfocus: start its job with --qa $sfocus" ;;
        *) die "cel agent start reviewer --shared: shared:$review_shared is of kind '$skind', which this cel cannot start" ;;
      esac
      sdir="$(_run_shared_dir "$wsdir" "$review_shared" "$sproduct")"
      skey="$(_run_record_launching "$sdir/events.jsonl")" \
        || die "cel agent start reviewer --shared: $sproduct's record of shared:$review_shared ($sdir/events.jsonl) cannot be read"
      IFS=$'\t' read -r skey sseq _ <<<"$skey"
      case "$skey" in
        "$repo#$pr@"?*) review_head="${skey#"$repo#$pr@"}" ;;
        '') die "cel agent start reviewer --shared: shared:$review_shared starts only the job $sproduct's record of it ($sdir/events.jsonl) is launching, and it is launching none" ;;
        *) die "cel agent start reviewer --shared: $sproduct's record of shared:$review_shared is launching $skey, not $repo#$pr - one job at a time" ;;
      esac
      [[ "$sseq" =~ ^[1-9][0-9]*$ ]] \
        || die "cel agent start reviewer --shared: $sproduct's record of shared:$review_shared is launching $skey with no job number (seq) - nothing started"
      alias_name="$review_shared/j$sseq"
      [ "$(_run_agent_name "$alias_name")" = "$review_shared-j$sseq" ] \
        || die "cel agent start reviewer --shared: its session would be named $(_run_agent_name "$alias_name"), not $review_shared-j$sseq"
      if [ "$review_kind" = qa ]; then
        review_inbox="$(review_alias "$repo" "$pr" "$review_focus" qa)"
        rolefile="$CEL_ROOT/core/roles/pr-qa.md"
      else
        review_inbox="$(review_alias "$repo" "$pr")"
        rolefile="$CEL_ROOT/core/roles/pr-reviewer.md"
      fi
      # The PR's alias is read by one session at a time: the PR's own reviewer
      # (or QA agent), started before, reviews it until it is retired, and
      # neither a repo reviewer's job nor another shared job reads it beside.
      have jq || die "cel agent start reviewer: jq is not on PATH"
      sroster="$(cel_agent_list 2>/dev/null)" \
        && printf '%s' "$sroster" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 \
        || die "cel agent start reviewer --shared: native inventory is unreadable - nothing started"
      sreader="$(printf '%s' "$sroster" | jq -r --arg n "$review_inbox" 'first(.result.agents[] | select(.name == $n or (.inbox // "") == $n) | .name) // empty')"
      if [ "$sreader" = "$review_inbox" ]; then
        die "cel agent start reviewer --shared: $repo#$pr's own reviewer $review_inbox is live and reads its mail - it reviews $repo#$pr until it is retired (cel agent stop reviewer $repo#$pr); nothing started"
      elif [ -n "$sreader" ]; then
        die "cel agent start reviewer --shared: $sreader is live and reads $repo#$pr's mail as $review_inbox - one session reads it at a time; nothing started"
      fi
      # Each job is a new session: admitted against the box agent budget.
      sbudget="$(budget_admit reviewer "$sroster")" \
        || die "cel agent start reviewer --shared: $sbudget - nothing started"
      session_backend=rex
      repodir="$wsdir/repos/$repo"
      review_lane="$sdir/$sseq/job"
      cwd="$review_lane/review" review_path="$review_lane/review"
      if [ "$dry_run" -eq 0 ]; then
        sfacts="$(_run_reviewer_pr_facts "$wsdir" "$repo" "$pr")" \
          || die "cel agent start reviewer --shared: cannot read $repo#$pr from its forge - nothing started"
        review_base="${sfacts#*$'\t'}"
        swhy="$(_run_repo_review_folder "$repodir" "$review_path" "$pr" "$review_head")" \
          || die "cel agent start reviewer --shared: $swhy"
        _run_shared_memory "$sdir/MEMORY.md" "$review_shared" "$sproduct" \
          || die "cel agent start reviewer --shared: its memory of $sproduct, $sdir/MEMORY.md, could not be made"
        # A QA agent's evidence goes where the PR's QA evidence goes, private.
        if [ "$review_kind" = qa ]; then
          _run_review_evidence_dir "$wsdir" "$pr"
          _run_qa_shots_dir "$wsdir" "$repo" "$pr" "$review_focus" "$review_head"
        fi
      fi
      ;;
    reviewer)
      [ -n "$pr" ] || die "cel agent start reviewer: --pr is required"
      # AN EXTRA REVIEWER (--focus) or QA AGENT (--qa) is one of the packs
      # there are for its kind, under a name no other reviewer of the PR
      # answers to.
      if [ -n "$review_focus" ]; then
        review_focus_valid "$review_focus" "$review_kind" || die "cel agent start reviewer: $(review_focus_refusal "$review_focus" "$review_kind") - nothing started"
        local alias_clash
        alias_clash="$(review_alias_free "$repo" "$pr" "$review_focus" "$review_kind")" || die "cel agent start reviewer: $alias_clash - nothing started"
      fi
      # Reviewers ALWAYS run on pi: its inbox extension wakes an idle session
      # on incoming mail, which is how a re-review request reaches a reviewer
      # nobody is typing to. The workspace review block owns the model only;
      # a `review.runtime` is ignored (cel doctor names it).
      runtime=pi
      ws_review_declared "$wsdir" \
        || die "cel agent start reviewer: workspace '$(ws_name "$wsdir")' declares no review: block"
      # b302: the reviewer's first side effects (a pane, a recorded review, a stopped predecessor) come after this.
      cel_read_gate || return $?
      # A PLAIN `cel agent start reviewer` IS THE PR'S WHOLE SET: the plain reviewer,
      # then each extra one the review policy requires (_run_reviewer_set),
      # every one of them through the single launch below.
      if [ -z "$review_focus" ] && [ -z "${_run_review_one:-}" ]; then
        _run_reviewer_set "$wsdir" "$repo" "$pr" "$dry_run" "${_run_argv[@]:1}"
        return $?
      fi
      # THE REPO REVIEWER TAKES THE PLAIN REVIEW where its product's pipeline
      # declares one: the PR at its head is queued as a job of that reviewer -
      # a fresh session for this PR alone - and no pane opens for it. Extra
      # reviewers and QA agents still start as their own (_run_reviewer_set).
      if [ -z "$review_focus" ]; then
        local ask_rc=0
        _run_repo_review_ask "$wsdir" "$repo" "$pr" "$dry_run" || ask_rc=$?
        [ "$ask_rc" = 3 ] || return "$ask_rc"
      fi
      alias_name="$repo/pr-$pr-review"
      local rv_who="reviewer for $repo#$pr"
      rolefile="$CEL_ROOT/core/roles/pr-reviewer.md"
      if [ "$review_kind" = qa ]; then
        # A QA AGENT does not read the change, it uses it: its own role.
        alias_name="$repo/pr-$pr-$(review_slot "$review_focus" qa)"
        rv_who="$review_focus QA agent for $repo#$pr"
        rolefile="$CEL_ROOT/core/roles/pr-qa.md"
      elif [ -n "$review_focus" ]; then
        alias_name="$repo/pr-$pr-$(review_slot "$review_focus")"
        rv_who="$review_focus reviewer for $repo#$pr"
      fi
      cwd="$wsdir/repos/$repo"
      # ONE PULL REQUEST, ONE REVIEWER. Asking for a reviewer that is already
      # standing gets that one back. Checked before anything is created, so a
      # dry run previews the reuse honestly and no row is written twice.
      local existing
      local reviewer_roster recorded_pane recorded_agent recorded_live reviewer_alias alias_rows alias_count
      reviewer_roster="$(cel_agent_list 2>/dev/null)" || die 'cel agent start reviewer: native inventory is unreadable; no checkout changed'
      printf '%s' "$reviewer_roster" | jq -e '.result.agents | type == "array"' >/dev/null \
        || die 'cel agent start reviewer: native inventory is invalid; no checkout changed'
      local find_rc=0
      existing="$(reviewers_find "$wsdir" "$repo" "$pr" "$review_focus" "$review_kind")" || find_rc=$?
      [ "$find_rc" != 2 ] || die "cel agent start reviewer: the reviewer registry $(_reviewers_state) does not parse - whether $repo#$pr already has a $rv_who is unknown, so none is started; cel gc rebuilds it from the live roster"
      if [ "$find_rc" = 0 ]; then
        recorded_pane="$(printf '%s' "$existing" | jq -r .pane)"
        recorded_agent="$(printf '%s' "$existing" | jq -r '.agent // ""')"
        [ -n "$recorded_agent" ] || die 'cel agent start reviewer: recorded reviewer identity is incomplete'
        recorded_live="$(printf '%s' "$reviewer_roster" | jq -r --arg p "$recorded_pane" --arg a "$recorded_agent" '[.result.agents[] | select(.pane_id == $p and .name == $a)] | length')"
        if [ "$recorded_live" = 1 ]; then
          c_ok "$rv_who is already running as $(printf '%s' "$existing" | jq -r '.agent // "?"') in pane $recorded_pane - reusing it"
          return 0
        fi
        # Not live: a fresh one only when this one's runtime is provably gone.
        _run_reviewer_reconcile "$wsdir" "$repo" "$pr" "$review_focus" "$review_kind" "$recorded_pane" "$recorded_agent" "$dry_run" "$rv_who" \
          || die "cel agent start reviewer: recorded $rv_who is not confirmed live, and it could not be reconciled ($_RUN_RECONCILE_WHY); reconcile its canonical retirement before relaunching"
      fi
      # Registry loss must not create a duplicate when a preserved round uses
      # a non-default checkout pathname. The canonical alias is another key.
      reviewer_alias="$(_run_agent_name "$alias_name")"
      alias_rows="$(printf '%s' "$reviewer_roster" | jq -c --arg n "$reviewer_alias" '[.result.agents[] | select(.name == $n)]')"
      alias_count="$(printf '%s' "$alias_rows" | jq length)"
      [ "$alias_count" -le 1 ] || die 'cel agent start reviewer: multiple live native reviewers match this PR; no checkout changed'
      if [ "$alias_count" = 1 ]; then
        local alias_pane alias_cwd alias_base scoped_alias=0
        IFS=$'\t' read -r alias_pane alias_cwd < <(printf '%s' "$alias_rows" | jq -r '.[0] | [.pane_id,.cwd] | @tsv')
        [ -n "$alias_pane" ] && [ -n "$alias_cwd" ] || die 'cel agent start reviewer: matching native reviewer has incomplete identity'
        alias_cwd="$(pane_cwd "$alias_cwd")"
        alias_base="$(reviewer_checkout_path "$repo" "$pr" "$review_focus" "$review_kind")"
        case "$alias_cwd" in "$alias_base"|"$alias_base".round.*) scoped_alias=1 ;; esac
        if printf '%s' "$alias_rows" | jq -e --arg r "$repo" --arg p "$pr" --arg ws "$wsdir" \
          '.[0] | .backend == "rex" and .role == "reviewer" and .repo == $r and (.pr|tostring) == $p and .workspace == $ws' >/dev/null; then scoped_alias=1; fi
        [ "$scoped_alias" = 1 ] || die 'cel agent start reviewer: matching alias is not bound to this review scope; no checkout changed'
        _run_reviewer_owned "$reviewer_roster" "$alias_pane" "$wsdir" "$repo" "$pr"
        [ "$dry_run" = 1 ] || reviewers_record "$wsdir" "$repo" "$pr" "$alias_pane" "$reviewer_alias" "$alias_cwd" "$cwd" "" "$review_focus" "$review_kind" \
          || die 'cel agent start reviewer: could not retain the existing native reviewer identity'
        c_ok "$rv_who is already running as $reviewer_alias in pane $alias_pane - reusing it"
        return 0
      fi
      # A LIVE REVIEWER WITH NO ROW IS STILL THE REVIEWER: its row may have been
      # pruned or dropped under a stale pane id. The roster finds it by the
      # directory it stands in, and the row is written back.
      local live_path live
      live_path="$(reviewer_checkout_path "$repo" "$pr" "$review_focus" "$review_kind")"
      if live="$(_reviewer_checkout_occupant "$live_path")" \
         && [ "${live%%$'\t'*}" != unknown ]; then
        local lpane lname live_checkout
        IFS=$'\t' read -r lpane lname live_checkout <<< "$live"
        _run_reviewer_owned "$reviewer_roster" "$lpane" "$wsdir" "$repo" "$pr"
        if [ "$dry_run" -eq 0 ]; then
          reviewers_record "$wsdir" "$repo" "$pr" "$lpane" "$lname" "$live_checkout" "$cwd" "" "$review_focus" "$review_kind" \
            || c_warn "could not record the $rv_who"
        fi
        c_ok "$rv_who is already running as $lname in pane $lpane (found by its checkout) - reusing it"
        return 0
      fi
      # A NEW REVIEWER IS ADMITTED against the box agent budget; reusing a
      # live one above never is - it adds nothing to the box.
      local budget_why
      budget_why="$(budget_admit reviewer "$reviewer_roster")" \
        || die "cel agent start reviewer: $budget_why - no checkout changed"
      # AND THE TREE IT READS IS THE PR'S, not this directory's. A dry run
      # asks the forge nothing and creates nothing: it is a preview of a launch,
      # and a preview that fetches is a side effect.
      repodir="$cwd"
      review_path="$(reviewer_checkout_path "$repo" "$pr" "$review_focus" "$review_kind")"
      if [ "$dry_run" -eq 0 ]; then
        have jq || die "cel agent start reviewer: jq is not on PATH"
        local facts
        facts="$(_run_reviewer_pr_facts "$wsdir" "$repo" "$pr")" \
          || die "cel agent start reviewer: cannot read $repo#$pr from its forge - a reviewer without a head SHA would review whatever tree it stood in, which is the bug this refuses"
        IFS=$'\t' read -r review_head review_base <<< "$facts"
        [ -n "$review_head" ] \
          || die "cel agent start reviewer: the forge returned no head SHA for $repo#$pr"
        local kept_path
        if kept_path="$(_run_reviewer_kept_checkout "$repo" "$pr" "$review_focus" "$review_kind")"; then
          # THE KEPT WORKTREE, uncommitted files included: this start's checkout, not a round beside it.
          review_path="$kept_path"
          local kept_by
          ! kept_by="$(_reviewer_checkout_occupant "$review_path")" \
            || die "cel agent start reviewer: the kept checkout $review_path is in use (pane ${kept_by%%$'\t'*}) - nothing was launched"
          _run_reviewer_kept_sync "$review_path" "$pr" "$review_head"
          review_kept=1
        else
          review_path="$(reviewer_checkout_make "$repodir" "$repo" "$pr" "$review_head" "$review_focus" "$review_kind")" \
            || die "cel agent start reviewer: could not check out $repo#$pr at $review_head (is $repodir a clone of $repo?)"
        fi
        cwd="$review_path"
        # The PR's evidence directory (its role files; a QA agent's shots,
        # where it saves the evidence it then records - _run_qa_brief) is
        # private whatever the umask: retire.mjs refuses a reviewer whose
        # evidence a group could write.
        _run_review_evidence_dir "$wsdir" "$pr"
        [ "$review_kind" != qa ] || _run_qa_shots_dir "$wsdir" "$repo" "$pr" "$review_focus" "$review_head"
      fi
      ;;
    member)
      alias_name="$member"
      bind="$product"
      runtime="$(ws_runtime "$wsdir" orchestrator)"
      local member_roster budget_why
      member_roster="$(cel_agent_list 2>/dev/null)" \
        && printf '%s' "$member_roster" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 \
        || die "cel agent start member: the live agent inventory is unreadable - nothing started (fail closed)"
      printf '%s' "$member_roster" | jq -e --arg n "$member" '[.result.agents[] | select(.name == $n)] | length == 0' >/dev/null \
        || die "cel agent start member: an agent named $member is already live - nothing started"
      budget_why="$(budget_admit team-member "$member_roster")" || die "cel agent start member: $budget_why"
      # A CLAUDE MEMBER ON THE BOX'S OWN LOGIN is refused before its worktree is
      # made: the general check below refuses it too, but after that worktree
      # exists. Its profile is the launch's own (role_profiles.team-<role>, else
      # role_profiles.member), read the way the launch reads it.
      local mprofile mrt mvia=""
      mprofile="$(role_profile_for "$wsdir" "team-$MEMBER_ROLE" "$bind")"
      [ -n "$mprofile" ] || mprofile="$(role_profile_for "$wsdir" member "$bind")"
      mrt="$runtime"
      if [ -n "$mprofile" ]; then
        if profile_exists "$wsdir" "$mprofile"; then
          mrt="$(profile_get "$wsdir" "$mprofile" runtime)"; [ -n "$mrt" ] || mrt="$runtime"
          mvia="$(profile_get "$wsdir" "$mprofile" via)"
        else
          mrt=""   # no such profile: the profile resolution below names it
        fi
      fi
      # the member's own gateway model (cel team add --model) takes the route the
      # general path gives it, whatever its profile's via: says
      if _run_model_routes_gateway "$role" "$model_opt"; then mvia=gateway; fi
      _run_box_login_refuse "$(_run_agent_name "$alias_name")" member "$wsdir" "$mprofile" "$mrt" "$mvia"
      if [ "$MEMBER_ROLE" = builder ]; then
        cwd="$MEMBER_WT"
        _run_member_worktree "$wsdir/repos/$repo" "$MEMBER_WT" "$MEMBER_BRANCH" "$MEMBER_BASE" "$dry_run"
      else
        # Every other role reads: it stands in the team directory, the one
        # place the guard lets it write.
        cwd="$MEMBER_DIR"
      fi
      ;;
  esac
  # What the launched process is told it is (CEL_ROLE, read by the guard).
  # Plumbing keeps `$tag` (orchestrator): the role FILE must keep ending in
  # role-orchestrator.md, which `cel gc` reads as "long-lived agent, never
  # reap".
  local env_role="$tag"
  if [ "$solo" -eq 1 ]; then env_role=solo; fi
  case "$role" in
    "")           label="$(pane_label direct "$repo")" ;;
    orchestrator) label="$(pane_label solo "$product${lane:+/$lane}")" ;;
    lead)         label="$(pane_label lead "$product")" ;;
    reviewer)     label="$(pane_label reviewer "$repo" "$pr${review_focus:+ $([ "$review_kind" = qa ] && printf 'qa ')$review_focus}")" ;;
    member)       label="$(_pane_label_cap "$member · $MEMBER_ROLE${MEMBER_FOCUS:+/$MEMBER_FOCUS}")" ;;
  esac

  # ONE ORCHESTRATOR PER PRODUCT, AND THE DUPLICATE IS REFUSED HERE. This is
  # the only door that starts one, so it is the only place the refusal cannot
  # be routed around. A live agent in the product's own directory IS its
  # orchestrator whether or not herdr still knows its name - a nameless one is
  # a fault with a cure (`cel ws up` renames it), never an absence. The check
  # runs on a dry run too: a preview of a launch that would be refused is a
  # preview of something that will not happen.
  if { [ "$role" = orchestrator ] || [ "$role" = lead ]; } && [ "$force" -eq 0 ] && [ "$restart" -eq 0 ] && [ -z "$remember_model_pid" ]; then
    local occupant oname opane
    occupant="$(_run_live_agent_in_cwd "$cwd")" || die 'cel agent start: agent inventory is unreadable; refusing duplicate admission'
    # A Rex launch whose receipt pid went stale still occupies the directory (b158).
    [ -n "$occupant" ] || occupant="$(_rex_admission_occupant "$cwd")"
    if [ -n "$occupant" ]; then
      IFS=$'\t' read -r oname opane _ <<< "$occupant"
      [ "$oname" != "-" ] || oname="<unnamed>"
      die "cel agent start $role: an agent is already live in $cwd (pane ${opane:-?}, name $oname)
  Starting a second $role over a live one is the duplicate this refusal exists to prevent.
  Name it and adopt it:  cel ws up $(ws_name "$wsdir")
  Or say you mean it:    cel agent start $role --product ${product:-$repo} --force"
    fi
  fi

  # PRODUCT AGENTS ARE COUNTED, NEVER BLOCKED: over the box agent budget the
  # product's own agent still starts, and the launch says so. So does its
  # lead - one standing agent per product, never one per task.
  if { [ "$role" = orchestrator ] || [ "$role" = lead ]; } && [ "$restart" -eq 0 ] && [ -z "$remember_model_pid" ]; then
    local budget_note
    budget_note="$(budget_admit product)" || c_warn "cel agent start: $budget_note"
  fi

  # Model and reasoning level, resolved before the role body is rendered
  # because a profile may CHANGE THE RUNTIME - and the runtime decides how the
  # role is injected, so picking it late would inject the role in the
  # wrong shape. Precedence, weakest first: the workspace default level, then
  # the named profile, then explicit flags.
  local model="" thinking
  thinking="$(ws_thinking "$wsdir")"
  # A reviewer's model has always come from the `review:` block, and so does
  # its level when the block sets `thinking:` (over the workspace default); a
  # profile or an explicit --model / --thinking still overrides either, and
  # the level is clamped per runtime like any role's (profile_clamp).
  if [ "$role" = "reviewer" ]; then
    model="$(ws_review "$wsdir" model)"
    local review_thinking; review_thinking="$(ws_review "$wsdir" thinking)"
    [ -z "$review_thinking" ] || thinking="$review_thinking"
  fi

  # No --profile? The workspace may still bind one to this role. That binding
  # is what makes the orchestrators configurable at all: they are not
  # launched by hand, so a flag would never reach them.
  # A repo or product may narrow that binding for itself; see role_profile_for.
  # A solo agent may be bound on its own (`role_profiles: { solo: ... }`), and
  # otherwise takes the orchestrator's binding - it is the same product's agent.
  # A LANE KEEPS THE PROFILE IT WAS LAUNCHED WITH. A lane started with
  # --profile (say, Claude Code for one feature set) and restarted by
  # /cel-restart or `cel agent start solo --lane x --restart` - neither passes the
  # flag - would otherwise come back on the product's default, a different
  # runtime, and its session would not resume. The launch writes the choice
  # beside the lane's role file; a later --profile replaces it, including any
  # old explicit model. Naming the profile it already keeps is no new choice
  # (its Rex relaunch line names it): its remembered model stands. Model
  # overrides are lane-local, never profile edits.
  local lane_profile_file="" lane_profile_explicit="" lane_model_explicit="" lane_profile_kept=""
  [ -z "$lane" ] || lane_profile_file="$cwd/launch-profile"
  [ -z "$lane" ] || lane_model_explicit="$model_opt"
  # Only choices the owner NAMED are remembered, not workspace defaults.
  [ -z "$lane_profile_file" ] || lane_profile_explicit="$profile"
  if [ -n "$lane_profile_file" ] && [ -s "$lane_profile_file" ]; then
    IFS= read -r lane_profile_kept < "$lane_profile_file" || true
  fi
  [ "$lane_profile_explicit" != "$lane_profile_kept" ] || lane_profile_explicit=""
  [ -n "$profile" ] || profile="$lane_profile_kept"
  # A lane's relaunch line names the profile it runs on (_run_rex_relaunch).
  [ -z "$lane" ] || profile_opt="$profile"
  if [ -z "$profile" ] && [ "$solo" -eq 1 ]; then
    profile="$(role_profile_for "$wsdir" solo "$bind")"
  fi
  # A team member: role_profiles.team-<role>, else role_profiles.member (the
  # line below), else the workspace default - no runtime is hard-coded.
  if [ -z "$profile" ] && [ "$role" = member ]; then
    profile="$(role_profile_for "$wsdir" "team-$MEMBER_ROLE" "$bind")"
  fi
  # A QA agent: role_profiles.qa, else role_profiles.reviewer (the line below),
  # else the review: block's model - it runs as a reviewer, on pi.
  if [ -z "$profile" ] && [ "$role" = reviewer ] && [ "$review_kind" = qa ]; then
    profile="$(role_profile_for "$wsdir" qa "$bind")"
  fi
  [ -n "$profile" ] || profile="$(role_profile_for "$wsdir" "$tag" "$bind")"
  # A lead: role_profiles.lead (above, on the product first), else the binding
  # its product's own agent launches on - solo, then orchestrator.
  if [ -z "$profile" ] && [ "$role" = lead ]; then
    profile="$(role_profile_for "$wsdir" solo "$bind")"
    [ -n "$profile" ] || profile="$(role_profile_for "$wsdir" orchestrator "$bind")"
  fi

  local PROFILE_RUNTIME PROFILE_MODEL PROFILE_THINKING PROFILE_NOTE PROFILE_ISOLATE="" PROFILE_VETO=""
  local PROFILE_VIA="" PROFILE_WSDIR="" PROFILE_GATEWAY_ACCOUNTS=0 PROFILE_TOOLS=""
  local PROFILE_POOL_WANT="" PROFILE_OVERFLOW_WANT="" PROFILE_POOL_SOURCE="" PROFILE_POOL_NOTE=""
  # the launch's workspace, which the pool map is read for (read only once pools are applied)
  local PROFILE_POOL_WS=""
  ! gateway_pools_applied || PROFILE_POOL_WS="$(ws_name "$wsdir")"
  if [ -n "$profile" ]; then
    profile_resolve "$wsdir" "$profile" "$runtime"
    [ -z "$PROFILE_VETO" ] || die "cel agent start: profile '$profile' is vetoed - $PROFILE_VETO"
    # Persistence happens after the actual launch, not merely resolution.
    runtime="$PROFILE_RUNTIME"; thinking="$PROFILE_THINKING"
    # A profile that names no model leaves the model alone, so binding a
    # reviewer to a profile for its RUNTIME or effort does not quietly discard
    # the `review:` block's model.
    [ -z "$PROFILE_MODEL" ] || model="$PROFILE_MODEL"
  fi
  # Profiles can change runtime for other roles; reviewer delivery depends on
  # pi's idle inbox extension, so keep pi execution and honor explicit flags.
  [ "$role" != reviewer ] || runtime=pi
  if [ -n "$lane" ] && [ -z "$lane_profile_explicit$model_opt" ] && [ -f "$cwd/launch-model" ]; then
    model_opt="$(jq -er --arg rt "$runtime" 'select(.runtime == $rt) | .model | select(type == "string" and length > 0)' "$cwd/launch-model")" \
      || die 'cel agent start: saved lane model is invalid or belongs to a different runtime; name an explicit --profile or --model'
  fi
  if [ -n "$lane" ] && [ -n "$model_opt" ]; then
    _run_lane_model_valid "$runtime" "$model_opt" || die 'cel agent start: invalid explicit lane model for this runtime'
  fi
  [ -z "$model_opt" ]    || model="$model_opt"
  # ONCE POOLS ARE APPLIED an explicit gateway Claude --model is spelled with
  # its pool (one it names, else the profile's pool:, else the box default),
  # and one naming no pool this box has - a stale celgw/omp/<id> included -
  # is refused by name before anything moves: the gateway would refuse it.
  # Claude Code asks for an id as it is given one, so on its gateway route any
  # --model, a bare id, an alias and a lane's remembered one included, goes the
  # way its profile's model does.
  if [ "$runtime" = claude ] && [ -n "$model_opt" ] && gateway_pools_applied \
    && { [ "${PROFILE_VIA:-}" = gateway ] || gateway_claude_route_p "$model_opt"; }; then
    PROFILE_MODEL="$(gateway_claude_line_model "$model_opt")" PROFILE_VETO="" PROFILE_VIA=gateway
    _profile_gateway_route_claude "${profile:-claude}"
    [ -z "$PROFILE_VETO" ] || die "cel agent start: --model $model_opt is refused - $PROFILE_VETO"
    model="$PROFILE_MODEL"
  elif _run_model_routes_gateway "$role" "$model_opt"; then
    PROFILE_MODEL="$model" PROFILE_VETO="" PROFILE_VIA=gateway
    if [ "$runtime" = omp ]; then _profile_gateway_pool "$GATEWAY_OMP_PROVIDER"; else _profile_gateway_pool ompgw-claude; fi \
      || die "cel agent start: --model $model is refused - $PROFILE_VETO"
    model="$PROFILE_MODEL"
  fi
  [ -z "$thinking_opt" ] || thinking="$thinking_opt"
  if [ -n "$remember_model_pid" ]; then
    _run_lane_remember_current_model "$cwd" "$(_run_agent_name "$alias_name")" "$runtime" "$model" "$remember_model_pid" "$dry_run"
    return $?
  fi
  # ONCE POOLS ARE APPLIED a claude launch on the box's own login is refused
  # here (_run_box_login_refuse), before anything moves: the same refusal for a
  # dry run, a restart and a resume, all of which come through this point.
  local box_role="$tag"
  if [ "$solo_forced" = 1 ]; then box_role=solo; fi
  _run_box_login_refuse "$(_run_agent_name "$alias_name")" "$box_role" "$wsdir" "$profile" "$runtime" "${PROFILE_VIA:-}" "$sandbox"
  # Before any role file, session claim, stop or terminal: a runtime whose
  # bin is a dead mise shim is refused here, not after its terminal closed.
  _run_runtime_runnable "$runtime" "$cwd"
  # Reviewers never let pi infer a provider: aliases resolve from the current
  # gateway catalog, and explicit Claude IDs are routed through that gateway.
  # A Codex-family id (gpt-6.1-sol, ompgw-codex/gpt-6-astra) goes through the
  # gateway's codex provider - the same route and vetoes a profile with that
  # model gets.
  if [ "$role" = reviewer ] && gateway_codex_model_p "$model"; then
    PROFILE_MODEL="$model" PROFILE_WSDIR="$wsdir" PROFILE_VIA=gateway PROFILE_VETO=""
    _profile_gateway_route_codex reviewer pi
    [ -z "$PROFILE_VETO" ] || die "cel agent start reviewer: $PROFILE_VETO"
    model="$PROFILE_MODEL"
  else
  [ "$role" != reviewer ] || {
    local reviewer_model_id reviewer_models=""
    case "$model" in
      sonnet|opus)
        gateway_installed || die "cel agent start reviewer: no gateway on this box - cel gateway install"
        gateway_ready || die "cel agent start reviewer: the gateway is not answering on $(gateway_url) - cel gateway status"
        reviewer_models="$(gateway_models_json)" \
          || die "cel agent start reviewer: cannot read model ids from the configured gateway"
        reviewer_model_id="$(_run_reviewer_catalog_model "$model" "$reviewer_models")"
        [ -n "$reviewer_model_id" ] \
          || die "cel agent start reviewer: gateway catalog advertises no Claude Sonnet model"
        PROFILE_MODEL="ompgw-claude/$reviewer_model_id"
        ;;
      ompgw-claude/*) PROFILE_MODEL="$model" ;;
      ompgw/claude/*) PROFILE_MODEL="ompgw-claude/${model#ompgw/claude/}" ;;
      claude/*) PROFILE_MODEL="${model#claude/}" ;;
      claude-*) PROFILE_MODEL="$model" ;;
      */claude-*) _gateway_is_pool "${model%%/*}" \
          || die "cel agent start reviewer: model '$model' names '${model%%/*}', which is no pool in gateway.pools"
        gateway_pools_applied \
          || die "cel agent start reviewer: model '$model' names pool '${model%%/*}', but pools are not applied on this gateway yet (cel gateway pools --apply) - use sonnet, opus or a bare Claude model id"
        PROFILE_MODEL="ompgw-claude/$model" ;;
      *) die "cel agent start reviewer: model '$model' is unsupported; use sonnet, opus, an advertised Claude model id, or a gateway Codex model (e.g. gpt-6.1-sol)" ;;
    esac
    PROFILE_WSDIR="$wsdir"
    PROFILE_VIA=gateway
    # review.pool / review.overflow, else a bound profile's pool:, else the
    # box default - read only once pools are applied (_profile_gateway_pool)
    local review_pool="" review_overflow=""
    ! gateway_pools_applied || { review_pool="$(ws_review "$wsdir" pool)"; review_overflow="$(ws_review "$wsdir" overflow)"; }
    [ -z "$review_pool" ] || { PROFILE_POOL_WANT="$review_pool"; PROFILE_POOL_SOURCE=review.pool; }
    [ -z "$review_overflow" ] || PROFILE_OVERFLOW_WANT="$review_overflow"
    _profile_gateway_route reviewer
    [ -z "$PROFILE_VETO" ] || die "cel agent start reviewer: $PROFILE_VETO"
    reviewer_model_id="${PROFILE_MODEL#ompgw-claude/}"
    [ -n "$reviewer_model_id" ] \
      || die "cel agent start reviewer: model '$model' has no Claude model id"
    if [ -z "$reviewer_models" ]; then
      reviewer_models="$(gateway_models_json)" \
        || die "cel agent start reviewer: cannot read model ids from the configured gateway"
    fi
    if ! jq -e --arg id "$reviewer_model_id" \
      '[.data[]? | select(.id == $id)] | length > 0' \
      <<< "$reviewer_models" >/dev/null; then
      die "cel agent start reviewer: configured gateway does not advertise Claude model '$reviewer_model_id'"
    fi
    model="$PROFILE_MODEL"
  }
  fi

  local RUN_BODY
  if [ "$role" = member ]; then
    # The scope packet IS a member's role. No workspace policy block: that
    # block hands a product agent's authority (open PRs, land) to its reader.
    RUN_BODY="$(cat -- "$MEMBER_DIR/members/$member.md")" \
      || die "cel agent start member: cannot read the scope packet for $member"
  elif [ "$role" = lead ]; then
    # A lead's body is its role and the facts of its product - never the
    # workspace policy block, which hands its reader a builder's authority
    # (build, open PRs, land).
    RUN_BODY="$(cat -- "$rolefile")
$(_run_lead_brief "$wsdir" "$product")"
  elif [ -n "$rolefile" ]; then
    RUN_BODY="$(ws_render_role "$wsdir" "$rolefile" "${product:-}")"
  else
    RUN_BODY="$(ws_policy_block "$wsdir")"
  fi
  local agent_name; agent_name="$(_run_agent_name "$alias_name")"
  [ -z "$lane" ] || RUN_BODY="$RUN_BODY
$(_run_lane_brief "$product" "$lane" "$agent_name")"
  [ -z "$lane" ] || [ -z "${sandbox_branch:-}" ] || RUN_BODY="$RUN_BODY
$(_run_sandbox_lane_brief "$sandbox_branch")"
  # The facts about THIS pull request ride with the role body rather than
  # waiting for an orchestrator to type them.
  if [ "$role" = "reviewer" ] && [ "$dry_run" -eq 0 ] && [ -n "$review_job" ]; then
    RUN_BODY="$RUN_BODY
$(_run_repo_review_brief "$repo" "$pr" "$review_head" "$review_base" "$review_path" "$agent_name")$(_run_reviewer_solo_brief "$wsdir" "$repo" "$pr" "" "" "$review_author" "$review_inbox")"
  elif [ "$role" = "reviewer" ] && [ "$dry_run" -eq 0 ] && [ -n "$review_shared" ]; then
    RUN_BODY="$RUN_BODY
$(_run_shared_brief "$review_shared" "$sproduct" "$sabout" "$sdir/MEMORY.md" "$repo" "$pr" "$review_head" "$review_base" "$review_path" "$agent_name")$(_run_reviewer_solo_brief "$wsdir" "$repo" "$pr" "$review_focus" "$review_kind" "" "$review_inbox")"
  elif [ "$role" = "reviewer" ] && [ "$dry_run" -eq 0 ]; then
    RUN_BODY="$RUN_BODY
$(_run_reviewer_brief "$repo" "$pr" "$review_head" "$review_base" "$review_path")$(_run_reviewer_solo_brief "$wsdir" "$repo" "$pr" "$review_focus" "$review_kind")"
  fi
  # A reviewer started again in the checkout a deliberate retirement kept is told the verdicts on record.
  if [ "$role" = "reviewer" ] && [ "$dry_run" -eq 0 ] && [ "$review_kept" = 1 ]; then
    RUN_BODY="$RUN_BODY$(_run_reviewer_kept_brief "$review_path" "$review_head")
$(_run_reviewer_earlier_verdicts "$wsdir" "$repo" "$pr")"
  fi
  # An extra reviewer's focus pack rides on the same role, after it: the
  # pack narrows what it judges, never what it may do. A QA agent's brief
  # (how to run this head, where its evidence goes) carries its qa pack.
  if [ "$review_kind" = qa ]; then
    RUN_BODY="$RUN_BODY
$(_run_qa_brief "$wsdir" "$repo" "$pr" "$review_focus" "${review_head:-<the head of $repo#$pr at launch>}")"
  elif [ -n "$review_focus" ]; then
    RUN_BODY="$RUN_BODY
$(_run_reviewer_focus_brief "$repo" "$pr" "$review_focus")"
  fi

  local AGENT_ARGS=() AGENT_ROLE_FILE="" bodyfile
  bodyfile="$(_run_role_file "$wsdir" "$tag" "${product:-}")"
  # A lane's role file stands in its own directory, or it would overwrite the
  # main agent's (role-*.md, the shape `cel gc` recognises).
  [ -z "$lane" ] || bodyfile="$cwd/role-solo.md"
  # ONE ROLE FILE PER PULL REQUEST. The body carries a head SHA, so a shared
  # $ws/.cel/role-reviewer.md would have two reviewers reading each other's
  # brief. The name still ENDS in role-reviewer.md: `cel gc` tells a
  # long-lived agent from a stray one by that substring. A QA agent's is
  # qa-<focus>.role-reviewer.md: it runs as a reviewer.
  if [ "$role" = "reviewer" ]; then
    bodyfile="$wsdir/.cel/reviews/pr-$pr/${review_focus:+$review_focus.}role-reviewer.md"
    [ "$review_kind" != qa ] || bodyfile="$wsdir/.cel/reviews/pr-$pr/$(review_slot "$review_focus" qa).role-reviewer.md"
    # The repo reviewer's stands in its job's folder, this review's brief
    # written over the last one's; a shared agent's job's in that job's own.
    [ -z "$review_job$review_shared" ] || bodyfile="$review_lane/role-reviewer.md"
  fi
  [ "$role" = member ] && bodyfile="$MEMBER_DIR/members/$member.role-member.md"
  # A lead's stands beside its directory: .cel/products/<p>/role-lead.md.
  [ "$role" != lead ] || bodyfile="${cwd%/lead}/role-lead.md"
  if [ "$runtime" = opencode ] && [ "${PROFILE_VIA:-}" = gateway ]; then
    # Do not overwrite another implicit product's shared role file.
    bodyfile="$wsdir/.cel/opencode/$agent_name/role-$tag.md"
    # Admit only the requested tuple in this existing private canonical grant,
    # before role writes or native-holder stop. Selection stays native/TUI-owned.
    opencode_validate_requested_selection "$wsdir" "$tag" "$bodyfile" "${bodyfile%.md}.opencode.json" "$model" "$thinking" \
      || die 'cel agent start: requested OpenCode model/variant is not granted by the private canonical scope'
  fi
  if [ -n "$handoff" ]; then
    [ "$runtime" = opencode ] && [ "$fresh" = 1 ] && [[ "$handoff" = /* ]] && [ -s "$handoff" ] \
      || die 'cel agent start: --handoff requires a fresh OpenCode session and an existing absolute handoff file'
  fi
  # agy reaches a gateway through its own AGY_LLM_GATEWAY_* environment, which
  # cel does not write yet: a `via: gateway` profile would start on agy's own
  # sign-in instead, so it is refused rather than silently rerouted.
  [ "$runtime" != agy ] || [ "${PROFILE_VIA:-}" != gateway ] \
    || die "cel agent start: agy has no gateway route in cel yet - give its profile no via: gateway (it then uses agy's own sign-in)"
  _run_agent_args "$runtime" "$tag" "$RUN_BODY" "$dry_run" "$wsdir" "$bodyfile" "$agent_name" "$product"

  # Tools, model and thinking flags ride ahead of the role injection, spelled
  # the way THIS runtime spells them (agents.yaml tools_flag / model_flag /
  # thinking).
  local -a PROFILE_ARGS=()
  # In a sandbox the model is named as its proxy serves it (_run_sandbox_model).
  local launch_model="$model"
  [ -z "$sandbox" ] || _run_sandbox_model "$runtime" "$model" "$sandbox_models"
  profile_launch_args "$runtime" "$launch_model" "$thinking" "${PROFILE_ISOLATE:-}" "${PROFILE_TOOLS:-}"
  [ "${#PROFILE_ARGS[@]}" -eq 0 ] || AGENT_ARGS=("${PROFILE_ARGS[@]}" "${AGENT_ARGS[@]}")
  if [ -n "$handoff" ]; then
    AGENT_ARGS+=(--prompt "Read the complete migration handoff at $handoff before acting. This is a NEW OpenCode-native session, not a native resume of the archived OMP history. Preserve the model, account route, approvals, data and dirty work in that handoff. Never dump environments, credentials, resolved provider configs or full debug/config responses: use explicit non-secret identity allowlists only. Acknowledge intake through cel inbox, then wait for core to release the migration hold.")
  fi

  # THE GUARD HOOK. Product agents, team members and reviewers get the
  # runtime's guard hook, so a refused command is refused at the tool call
  # (lib/guard.sh: a solo agent may not merge by hand or start other agents, a
  # member stays inside its team's scope, and a reviewer - guarded as `other`
  # - reads no token and runs no `cel agent start member`). Enforced here, not
  # requested in the role text: a prompt is not a guard.
  case "$role" in
    orchestrator|member|reviewer|lead)
      local gflag gfile
      gflag="$(agent_guard_hook "$runtime" flag)"; gfile="$(agent_guard_hook "$runtime" file)"
      if [ -n "$gflag" ] && [ -n "$gfile" ]; then
        if [ -n "$sandbox" ]; then _run_sandbox_left_out "$gflag $CEL_ROOT/$gfile"
        else AGENT_ARGS=("$gflag" "$CEL_ROOT/$gfile" "${AGENT_ARGS[@]}"); fi
      fi
      ;;
  esac
  # Add runtime-specific inbox extension args to every role: reviewers and
  # their authors trade findings by mail. Claude's global UserPromptSubmit and
  # launch-time Stop hooks are configured elsewhere.
  _run_inbox_hook_args "$runtime" "$sandbox"
  _run_keep_model_args "$runtime"
  _run_retry_overlay_args "$runtime" "$role"
  _run_subagent_overlay_args "$runtime" "$agent_name" "$(ws_name "$wsdir")" "$model" "$PROFILE_POOL_WANT" "$PROFILE_OVERFLOW_WANT" "$PROFILE_POOL_SOURCE" "$dry_run" "${sandbox:+1}"

  # Runtime-wide launch flags (agents.yaml launch_args) go ahead of the
  # role-injection args on every launch of that runtime.
  local -a launch_args=()
  mapfile -t launch_args < <(agent_launch_args "$runtime")
  [ -z "$sandbox" ] || _run_sandbox_launch_args
  [ "${#launch_args[@]}" -eq 0 ] || AGENT_ARGS=("${launch_args[@]}" "${AGENT_ARGS[@]}")

  local envprefix; local inbox_me="" ; local -a LAUNCH_ENV_EXTRA=()
  case "$role" in
    orchestrator) inbox_me="$product-orch"; [ -z "$lane" ] || inbox_me="$agent_name"
      # Which product (and lane) the pane belongs to, said outright: a lane's
      # mailbox name does not end in -orch, so nothing can derive it.
      LAUNCH_ENV_EXTRA=("CEL_PRODUCT=$product")
      [ -z "$lane" ] || LAUNCH_ENV_EXTRA+=("CEL_LANE=$lane") ;;
    # A lead: its alias (<product>-lead) is its mailbox, and CEL_PRODUCT names
    # the product whose backlog it holds - cel backlog checks both against
    # this launch.
    lead) inbox_me="$agent_name"; LAUNCH_ENV_EXTRA=("CEL_PRODUCT=$product") ;;
    # Pane alias is the reader identity, passed explicitly so delivery never
    # depends on the pane's cwd. The repo reviewer's session reads its PR's
    # review alias, and its receipt says so (_REX_INBOX): it signs with it.
    # Its checkout is the one directory its git -C may name (lib/guard.sh),
    # and its cargo builds go outside it (_run_reviewer_cargo_target).
    reviewer) inbox_me="${review_inbox:-$agent_name}"
      LAUNCH_ENV_EXTRA=("CEL_REVIEW_CHECKOUT=$(printf '%q' "$cwd")" "CARGO_TARGET_DIR=$(printf '%q' "$(_run_reviewer_cargo_target "$repo")")")
      # A shared agent's job: which agent it is (the guard keeps it to its
      # own product's folder), and pi's own memory in the job's folder, so
      # it starts empty and goes with the job.
      [ -z "$review_shared" ] \
        || LAUNCH_ENV_EXTRA+=("CEL_SHARED_AGENT=$review_shared" "PI_MEMORY_DIR=$(printf '%q' "$review_lane/pi-memory")") ;;
    # A team member: its alias is its mailbox, and the guard reads its team
    # and role from these.
    member) inbox_me="$agent_name"
      LAUNCH_ENV_EXTRA=("CEL_PRODUCT=$product" "CEL_TEAM=$team" "CEL_TEAM_ROLE=$MEMBER_ROLE" "CEL_TEAM_MEMBER=$agent_name")
      # The one branch a builder may push (lib/guard.sh _guard_builder_push).
      [ "$MEMBER_ROLE" != builder ] || LAUNCH_ENV_EXTRA+=("CEL_TEAM_BRANCH=$MEMBER_BRANCH") ;;
  esac
  # agy updates itself at start unless told not to, off the pinned release.
  [ "$runtime" != agy ] || LAUNCH_ENV_EXTRA+=(AGY_CLI_DISABLE_AUTO_UPDATE=true)
  _run_workspace_skills "$runtime" "$wsdir" "$product" "$dry_run" "${sandbox:+1}"
  # A scrubbed helper (_run_launch_scrub) still needs the provider key its
  # profile authenticates with when it reaches a provider directly.
  local -a LAUNCH_ENV_KEEP=()
  local provider_key; provider_key="$(_run_provider_key_env "$model" "${PROFILE_VIA:-}")"
  [ -z "$provider_key" ] || LAUNCH_ENV_KEEP=("$provider_key")
  envprefix="$(_run_launch_env "$env_role" "$wsdir" "$AGENT_ROLE_FILE" "$inbox_me" "$runtime")"
  local dry_envprefix="$envprefix" prefix_required=0

  # b302: the reads so far must all have worked before the resume decision goes by them. It and the gateway's words
  # read more, so the note is asked once more below, last thing before anything is ended or opened.
  local _REX_RELAUNCH=""
  case "$role" in orchestrator|lead) _REX_RELAUNCH="$(_run_rex_relaunch)" ;; esac
  cel_read_gate || return $?
  local resume_session="" restart_pane=""
  if [ "$role" = orchestrator ] || [ "$role" = lead ]; then
    local RESUME_SESSION="" RESTART_PANE=""
    _run_resume_resolve "$role" "$agent_name" "$cwd" "$runtime" "$pane_opt" "$restart" "$fresh" "$force" "$dry_run" \
      "cel agent start $role${product:+ --product $product} --workspace $(ws_name "$wsdir")" \
      "or name and adopt it: cel ws up $(ws_name "$wsdir")" "$wsdir"
    resume_session="$RESUME_SESSION"; restart_pane="$RESTART_PANE"
  fi
  # THE REPO REVIEWER'S NEXT REVIEW REPLACES ITS LAST: the runtime of the
  # job before (idle, its job done) is stopped in place once this one has
  # started, never resumed - this one is a fresh session.
  local _REX_INBOX="$review_inbox"
  if [ -n "$review_job" ]; then
    local job_rf; job_rf="$(_rex_file "$agent_name")"
    if [ -f "$job_rf" ] && _rex_receipt_valid "$job_rf" && _rex_live "$job_rf"; then
      restart_pane="$(jq -r '.pane_id // ""' "$job_rf")"
    fi
  fi
  # The line a restart types or scripts is built for its pane's host.
  if _run_restart_backend "$restart_pane"; then
    envprefix="$(_run_launch_env "$env_role" "$wsdir" "$AGENT_ROLE_FILE" "$inbox_me" "$runtime")"
    dry_envprefix="$envprefix"
  fi
  # A Claude lane: trusted folder and, for a fresh session, a first turn (see
  # _run_claude_trust_dir and _run_lane_kickoff). Trust is recorded before
  # any pane exists, on every path below - new pane, Rex, restart in place -
  # and a failure to record it launches nothing.
  if [ -n "$lane" ] && [ "$runtime" = claude ]; then
    [ -n "$resume_session" ] || AGENT_ARGS+=("$(_run_lane_kickoff "$product" "$lane" "$agent_name")")
    if [ "$dry_run" -eq 1 ]; then
      printf 'set projects[%s].hasTrustDialogAccepted in %s\n' "$cwd" "$(_run_claude_config_file)"
    else
      mkdir -p "$cwd"
      _run_claude_trust_dir "$cwd" \
        || die "cel agent start solo --lane: could not record Claude Code's folder trust for $cwd in $(_run_claude_config_file) (its lock $(_run_claude_config_file).lock is held, or the file is not a JSON object) - nothing was launched; re-run once Claude Code has finished writing it"
    fi
  fi
  # A Claude lead, the same way: its directory is new to Claude Code, and a
  # fresh session takes a first turn that reads what is waiting.
  if [ "$role" = lead ] && [ "$runtime" = claude ]; then
    [ -n "$resume_session" ] || AGENT_ARGS+=("$(_run_lead_kickoff "$product" "$agent_name")")
    if [ "$dry_run" -eq 1 ]; then
      printf 'set projects[%s].hasTrustDialogAccepted in %s\n' "$cwd" "$(_run_claude_config_file)"
    else
      mkdir -p "$cwd"
      _run_claude_trust_dir "$cwd" \
        || die "cel agent start lead: could not record Claude Code's folder trust for $cwd in $(_run_claude_config_file) - nothing was launched; re-run once Claude Code has finished writing it"
    fi
  fi
  # A Claude member too: its directory is new to Claude Code, and its first
  # turn says to acknowledge and start (the scope packet is its role). Other
  # runtimes' inbox extensions wake an idle session on mail.
  if [ "$role" = member ] && [ "$runtime" = claude ]; then
    AGENT_ARGS+=("You have just started as $agent_name, $MEMBER_ROLE on team $team. Your role above is your scope packet and task. Run cel team ack $team now, then start on the task; mail already waiting in your inbox is attached to this message.")
    if [ "$dry_run" -eq 1 ]; then
      printf 'set projects[%s].hasTrustDialogAccepted in %s\n' "$cwd" "$(_run_claude_config_file)"
    else
      _run_claude_trust_dir "$cwd" \
        || die "cel agent start member: could not record Claude Code's folder trust for $cwd in $(_run_claude_config_file) - nothing was launched"
    fi
  fi
  # agy: the global hooks that are its guard, session identity and inbox
  # delivery are in place before it starts, or nothing starts; its folder is
  # trusted for this launch only (no first-run trust prompt); and it always
  # takes a first turn, on which it arms the inbox waiter that is its only
  # wake while idle (lib/agy.sh, tools/hooks/agy-hook.sh).
  if [ "$runtime" = agy ]; then
    if [ "$dry_run" -eq 1 ]; then
      printf 'merge the celestial hooks entry into %s\n' "$(agy_hooks_file)"
    else
      agy_hooks_link >/dev/null \
        || die "cel agent start: agy's guard and inbox hooks are not in $(agy_hooks_file) - nothing was launched"
    fi
    AGENT_ARGS+=(--settings "$(agy_launch_settings "$cwd")")
    if [ "$role" = member ]; then
      AGENT_ARGS+=(-i "You have just started as $agent_name, $MEMBER_ROLE on team $team. Your role is your scope packet and task. Run cel team ack $team now, then start on the task; mail already waiting in your inbox is attached to this message. $(agy_wait_instruction)")
    elif [ -n "$lane" ] && [ -z "$resume_session" ]; then
      AGENT_ARGS+=(-i "$(_run_lane_kickoff "$product" "$lane" "$agent_name") $(agy_wait_instruction)")
    else
      AGENT_ARGS+=(-i "$(agy_kickoff "$agent_name")")
    fi
  fi

  # THROUGH THE GATEWAY. A `via: gateway` profile reaches this box's gateway,
  # which picks a subscription BY SESSION KEY; pi sends no session identity of
  # its own, so a provider `headers` entry reads it from the environment:
  #
  # OMP_GATEWAY_TOKEN is resolved in the pane from the file-backed CLIProxyAPI
  # key, for pi and omp alike (omp: the celgw provider in models.yml).
  # CEL_SESSION_ID is the balancer's key. One agent, one key, one account
  # for its life; the next agent may land on another.
  local -a GATEWAY_ENV=()
  _run_profile_gateway_setup "$runtime" "$agent_name" "$((1 - dry_run))" "$((1 - dry_run))"
  # A claude gateway route: its one --settings carries the route env, and
  # a sandbox cannot run it yet - refused before anything starts.
  local _REX_GATEWAY_MODEL=""
  [ -n "$sandbox" ] || _REX_GATEWAY_MODEL="$(_run_pooled_model "$model")"
  if [ "$runtime" = claude ]; then
    [ "${PROFILE_VIA:-}" != gateway ] || [ -z "$sandbox" ] \
      || die "cel agent start: a claude gateway route cannot run in a sandbox yet - give its profile no via: gateway"
    _run_claude_settings "$model" "$([ "${PROFILE_VIA:-}" = gateway ] && echo 1 || echo 0)"
    # pools applied or not: cel quota tells a claude agent on the gateway from one on the box's own login by it
    [ "${PROFILE_VIA:-}" != gateway ] || _REX_GATEWAY_MODEL="$launch_model"
  fi
  if [ "${#GATEWAY_ENV[@]}" -gt 0 ]; then
    prefix_required=1
    envprefix="$(_run_launch_env "$env_role" "$wsdir" "$AGENT_ROLE_FILE" "$inbox_me" "$runtime")"
    dry_envprefix="$(_run_gateway_env_mask "$runtime"; _run_launch_env "$env_role" "$wsdir" "$AGENT_ROLE_FILE" "$inbox_me" "$runtime")"
  fi

  # A PRODUCT AGENT'S WINDOW OPENS IN ITS PRODUCT'S REX SESSION (lib/rex.sh
  # _rex_product_open): the orchestrator, lead and lanes name their product, a
  # reviewer the product its repo belongs to, a team member its team's product.
  # Core names none and keeps a session of its own. The Rex launch, its restart
  # and its dry run read it; a Herdr launch never does.
  local _REX_PRODUCT="" _REX_TEAM=""
  if [ "$session_backend" = rex ]; then
    case "$role" in
      orchestrator|lead|reviewer) _REX_PRODUCT="$product" ;;
      member) _REX_TEAM="$team"; _REX_PRODUCT="$product" ;;
    esac
  fi
  # A declared product's directory is cel's to make: it is not a checkout, so nothing else ever creates it and herdr
  # would refuse a missing cwd. Asked here, before the check, and made below.
  local make_cwd=0
  if [ "$role" = lead ] || { [ "$role" = orchestrator ] && { [ -n "$lane" ] || ws_product_declared "$wsdir" "$product"; }; }; then
    make_cwd=1
  fi
  # b302: from here on an agent is stopped or a pane, session or sandbox opened. A read that failed since the first
  # gate (how the runtime resumes a session, the gateway's words) stops the launch here, with everything as it was.
  cel_read_gate || return $?
  # The terminal host is independent of runtime/profile/model. Existing
  # sessions keep their host; selecting Rex affects new sessions only.
  if [ -n "$restart_pane" ]; then
    _run_restart_in_place "$role" "$restart_pane" "$label" "$envprefix" "$dry_envprefix" "$prefix_required" \
      "$dry_run" "$agent_name" "$runtime" "$cwd"
    local rc=$?
    [ "$rc" = 0 ] || return "$rc"
    [ -z "$lane" ] || _run_lane_choices_commit "$cwd" "$lane_profile_explicit" "$lane_model_explicit" "$runtime" "$dry_run"
    return $?
  fi
  if [ "$session_backend" = rex ]; then
    # A sandboxed agent's repo: the one named, or the product's only one -
    # refused before anything is made, a dry run included (_run_sandbox_repo).
    local _sbx_repo=""
    if [ -n "$sandbox" ]; then
      _sbx_repo="$(_run_sandbox_repo "$wsdir" "$product" "$repo")" || die "cel agent start --sandbox: $_sbx_repo"
    fi
    if [ "$dry_run" = 1 ]; then
      if [ -n "$sandbox" ]; then
        printf 'the %s sandbox of %s (made if it has none: cel sandbox create --provider %s --owner %s --workspace %s --agent %s --models %s%s%s ...), %s started in its tmux session\n' \
          "$sandbox" "$agent_name" "$sandbox" "$agent_name" "$(ws_name "$wsdir")" "$inbox_me" "$sandbox_models" \
          "${sandbox_image:+ --image $sandbox_image}" "${sandbox_size:+ --size $sandbox_size}" "$runtime"
        rex_launch_plan "$agent_name" "$cwd" "$label" "cel sandbox attach <id> --window"
        return 0
      fi
      # The exact line the private script runs, secret words masked.
      local dry_line; dry_line="$(_rex_launch_line "$runtime" "$dry_envprefix" "$runtime" run)"
      rex_launch_plan "$agent_name" "$cwd" "$label" "$dry_line$(_run_dry_agent_args)"
      return 0
    fi
    # Set before the preflight: the runtime is the sandbox's, not this host's.
    local _REX_SANDBOX="${sandbox:+pending}"
    if [ -n "$sandbox" ]; then
      _rex_preflight "$agent_name" "$runtime"
      _REX_SANDBOX="$(_run_sandbox_up "$sandbox" "$agent_name" "$(ws_name "$wsdir")" "$inbox_me" "$_sbx_repo" "$base_ref" \
        "$runtime" "$env_role" "$sandbox_models" "$sandbox_tokens" "$sandbox_requests" "$sandbox_ttl" \
        "${AGENT_ARGS[@]}")" \
        || return 1
      printf 'Sandbox: %s (%s)\n' "$_REX_SANDBOX" "$sandbox"
    fi
    _rex_preflight "$agent_name" "$runtime"
    mkdir -p "$cwd"
    _rex_launch "$agent_name" "$runtime" "$cwd" "$label" "$envprefix" "${AGENT_ARGS[@]}" || return $?
    [ -z "$lane" ] || _run_lane_choices_commit "$cwd" "$lane_profile_explicit" "$lane_model_explicit" "$runtime" "$dry_run" || return $?
    # A --job or --shared reviewer writes no registry row: the build folder it shares with its repo is kept by
    # the build lock, the holds and the day untouched, which cover it (rust/crates/cel-gc/src/caches.rs). A miss
    # costs a rebuild, never a loss.
    if [ "$role" = reviewer ]; then
      [ -n "$review_job$review_shared" ] || reviewers_record "$wsdir" "$repo" "$pr" "$_REX_PANE" "$agent_name" "$review_path" "$repodir" "$review_head" "$review_focus" "$review_kind"
    fi
    # A member is reported up only once the inventory shows that exact agent
    # in that terminal; exit 3 as for herdr below.
    if [ "$role" = member ]; then
      if ! _run_member_confirm "$agent_name" "$_REX_PANE"; then
        c_err "cel agent start member: $agent_name was started in Rex terminal $_REX_PANE but the agent inventory does not show it there - its launch is unconfirmed; look at it before anything relaunches it"
        return 3
      fi
      printf 'member %s pane %s\n' "$agent_name" "$_REX_PANE"
    fi
    return 0
  fi

  # A team member joins its feature's tab ("team <feature>") in the caller's -
  # the lead's - view, and is reported up only once the inventory shows that
  # exact agent in that pane. Exit 3: started, not confirmed - the caller
  # keeps the member reserved and never relaunches it blindly.
  if [ "$role" = member ]; then
    if [ "$dry_run" -eq 1 ]; then
      printf 'herdr tab "team %s": split its largest pane, or a new tab per %s panes\n' "$team" "$_RUN_REVIEW_TAB_CAP"
      printf 'herdr pane send-text <pane> %s\n' "$dry_envprefix"
      printf 'herdr agent start %s --kind %s --pane <pane> -- %s\n' \
        "$agent_name" "$runtime" "$(_run_dry_agent_args)"
      return 0
    fi
    have herdr || die "cel agent start: herdr is not on PATH"
    have jq    || die "cel agent start: jq is not on PATH"
    local member_pane; member_pane="$(_run_tab_pane "team $team" "$cwd" member)"
    pane_label_set "$member_pane" "$label"
    _run_mark_launch "$member_pane" "$envprefix" "$prefix_required"
    _run_agent_start "$member_pane" "$agent_name" "$runtime" "${AGENT_ARGS[@]}"
    if ! _run_member_confirm "$agent_name" "$member_pane"; then
      c_err "cel agent start member: $agent_name was started in pane $member_pane but the agent inventory does not show it there - its launch is unconfirmed; look at the pane before anything relaunches it"
      return 3
    fi
    printf 'member %s pane %s\n' "$agent_name" "$member_pane"
    return 0
  fi

  # Reviewer panes join the caller's own view instead of creating one.
  if [ "$role" = "reviewer" ]; then
    if [ "$dry_run" -eq 1 ]; then
      printf 'git worktree add --detach %s <head of %s#%s>\n' "$review_path" "$repo" "$pr"
      printf 'herdr tab "PR reviewer": split its largest pane, or a new tab per %s panes\n' "$_RUN_REVIEW_TAB_CAP"
      printf 'herdr pane send-text <pane> %s\n' "$dry_envprefix"
      printf 'herdr agent start %s --kind %s --pane <pane> -- %s\n' \
        "$agent_name" "$runtime" "$(_run_dry_agent_args)"
      return 0
    fi
    have herdr || die "cel agent start: herdr is not on PATH"
    have jq    || die "cel agent start: jq is not on PATH"
    local pane_id; pane_id="$(_run_tab_pane "PR reviewer" "$cwd" reviewer)"
    pane_label_set "$pane_id" "$label"
    _run_mark_launch "$pane_id" "$envprefix" "$prefix_required"
    _run_agent_start "$pane_id" "$agent_name" "$runtime" "${AGENT_ARGS[@]}"
    # Recorded AFTER the launch: a row for a pane that never started is a row
    # `cel gc` would carry forever. A failed record is a warning, not a
    # failure - the reviewer is alive and reviewing either way.
    reviewers_record "$wsdir" "$repo" "$pr" "$pane_id" "$agent_name" "$review_path" "$repodir" "$review_head" "$review_focus" "$review_kind" \
      || c_warn "could not record the $rv_who - cel gc will not close it, and its checkout at $review_path will outlive it"
    return 0
  fi

  if [ "$dry_run" -eq 0 ] && [ "$make_cwd" = 1 ]; then mkdir -p "$cwd"; fi
  local -a CREATE_ARGS=(workspace create --cwd "$cwd" --label "$alias_name")

  if [ "$dry_run" -eq 1 ]; then
    printf 'herdr %s\n' "${CREATE_ARGS[*]}"
    # Values MASKED: the session id is not a secret but the bearer beside it
    # is, and a preview that prints one teaches people to paste both.
    printf 'herdr pane send-text <pane> %s\n' "$dry_envprefix"
    printf 'herdr agent start %s --kind %s --pane <pane> -- %s\n' \
      "$agent_name" "$runtime" "$(_run_dry_agent_args)"
    return 0
  fi

  have herdr || die "cel agent start: herdr is not on PATH"
  have jq    || die "cel agent start: jq is not on PATH"

  local resp ws_id pane_id
  resp="$(herdr "${CREATE_ARGS[@]}")"
  ws_id="$(printf '%s' "$resp" | jq -r '.. | .workspace_id? // empty' | head -1)"
  pane_id="$(printf '%s' "$resp" | jq -r '.. | .pane_id? // empty' | head -1)"
  [ -n "$pane_id" ] && [ "$pane_id" != "null" ] || pane_id="${ws_id}:p1"
  pane_label_set "$pane_id" "$label"
  tab_label_set "$pane_id" "$label"

  # Role and gateway environment are typed on the launch line before Herdr
  # starts the agent, so exports live in the shell that execs the runtime.
  _run_mark_launch "$pane_id" "$envprefix" "$prefix_required"
  _run_agent_start "$pane_id" "$agent_name" "$runtime" "${AGENT_ARGS[@]}" || return $?
  [ -z "$lane" ] || _run_lane_choices_commit "$cwd" "$lane_profile_explicit" "$lane_model_explicit" "$runtime" "$dry_run"
}

# THE PROCESS IN A PANE is found DOWNWARD from the pane's own shell (herdr names
# its pid): the runtime binary as argv[0], standing in the pane's cwd. Nothing
# above the shell is consulted - an ancestor like `systemd --user` is every pane's.
#
# BUILTINS ONLY in the walk. `cel fleet` reads this for every orchestrator on
# every dashboard refresh, within a spawn budget (tests/fleet.test.sh): the cwd is
# compared with `-ef`, argv and PPid are read with `read`.
_run_ppid() { # <pid> -> sets _RUN_PPID
  local k v
  _RUN_PPID=""
  while IFS=$':\t ' read -r k v; do
    if [ "$k" = PPid ]; then _RUN_PPID="${v//[!0-9]/}"; return 0; fi
  done < "${CEL_PROC_ROOT:-/proc}/$1/status" 2>/dev/null || true
}

_run_descends() { # <pid> <ancestor> -> sets _RUN_DEPTH (hops up to it)
  local p="$1" i=0
  _RUN_DEPTH=""
  while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null && [ "$i" -lt 64 ]; do
    if [ "$p" = "$2" ]; then _RUN_DEPTH="$i"; return 0; fi
    _run_ppid "$p"; p="$_RUN_PPID"; i=$((i+1))
  done
  return 1
}

# The pid, in _RUN_PID, or the reason it could not be found, in _RUN_WHY.
# One `herdr pane process-info` is the only process this starts.
#
# THIS IS THE ONE ANSWER to "which process is this pane's orchestrator":
# `cel update --check`, --restart-orchestrators, doctor, the steward's repair
# and the dashboard all ask it. It takes the runtime process NEAREST the pane's
# shell, newest pid only between equals: omp's own helpers are omp too.
_run_pane_pid() { # <pane> <cwd> <runtime>
  local info shell d pid a0 a1 best=""
  _RUN_PID=""; _RUN_WHY=""
  case "$1" in rex/*)
    local start cwd agent backend pane
    while IFS=$'\x1f' read -r _ _ pid start _ _ _ _ cwd _ agent backend pane _; do
      [ "$pane" = "$1" ] && [ "$agent" = "$3" ] && [ "$cwd" = "$2" ] && [ "$backend" = rex ] || continue
      if _rex_live_is "$pid" "$start"; then _RUN_PID="$pid"; return 0; fi
    done < <(_rex_receipt_lines)
    _RUN_WHY="no verified live process for Rex terminal $1"; return 1 ;;
  esac
  info="$(herdr pane process-info --pane "$1" 2>/dev/null)" || info=""
  if [[ "$info" =~ \"shell_pid\"[[:space:]]*:[[:space:]]*([0-9]+) ]]; then shell="${BASH_REMATCH[1]}"; else shell=""; fi
  if [ -z "$shell" ]; then _RUN_WHY="herdr gives no shell pid for pane $1"; return 1; fi
  # the proc root `_run_proc_root` names, read inline: `_run_proc_root` is a subshell, a start per pane looked up
  for d in "${CEL_PROC_ROOT:-/proc}"/[0-9]*; do
    pid="${d##*/}"
    [ "$pid" != "$shell" ] || continue
    [ -r "$d/cmdline" ] || continue
    a0=""; a1=""
    { IFS= read -r -d '' a0; IFS= read -r -d '' a1; } < "$d/cmdline" 2>/dev/null || true
    [ "${a0##*/}" = "$3" ] || continue
    # omp's own helpers (js-eval worker, daemon broker) are omp too, share the
    # cwd and carry no flags. Nearest-wins only protects when the real agent
    # also matches; when it does not, a helper alone read as "missing every
    # flag". A helper is never the orchestrator, so it is never a candidate.
    case "$a1" in __omp_worker*) continue ;; esac
    [ "$d/cwd" -ef "$2" ] || continue
    _run_descends "$pid" "$shell" || continue
    if [ -z "$_RUN_PID" ] || [ "$_RUN_DEPTH" -lt "$best" ] \
       || { [ "$_RUN_DEPTH" -eq "$best" ] && [ "$pid" -gt "$_RUN_PID" ]; }; then
      _RUN_PID="$pid"; best="$_RUN_DEPTH"
    fi
  done
  if [ -z "$_RUN_PID" ]; then _RUN_WHY="no readable $3 process in $2 under pane $1"; return 1; fi
  return 0
}

_run_now() { printf -v _RUN_NOW '%(%s)T' -1; }

# How long an orchestrator has been in its status. herdr says what the status
# is, not since when, so the first read that saw it is remembered. Read and
# rewritten with builtins, for the same budget.
_run_status_since() { # <name> <ws> <status> -> sets _RUN_SINCE
  local f n w st t keep="" found=""
  f="${CEL_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/cel}/orch-status.tsv"; _run_now
  if [ -f "$f" ]; then
    while IFS=$'\t' read -r n w st t; do
      [ -n "$n" ] || continue
      if [ "$n" = "$1" ] && [ "$w" = "$2" ]; then
        [ "$st" = "$3" ] && found="$t"
        continue
      fi
      keep="$keep$n	$w	$st	$t
"
    done < "$f"
  fi
  _RUN_SINCE="${found:-$_RUN_NOW}"
  [ -z "$found" ] || return 0
  [ -d "${f%/*}" ] || mkdir -p "${f%/*}" 2>/dev/null || return 0
  printf '%s%s\t%s\t%s\t%s\n' "$keep" "$1" "$2" "$3" "$_RUN_SINCE" > "$f" 2>/dev/null || true
}

_run_build() { # -> sets _RUN_BUILD once per process
  [ -z "${_RUN_BUILD:-}" ] || return 0
  local h=""
  if [ -f "$CEL_ROOT/.git" ] || [ -d "$CEL_ROOT/.git" ]; then
    _RUN_BUILD="$(git -C "$CEL_ROOT" rev-parse HEAD 2>/dev/null || true)"
  fi
  [ -n "${_RUN_BUILD:-}" ] || { read -r h < "$CEL_ROOT/VERSION" 2>/dev/null || true; _RUN_BUILD="${h:-unknown}"; }
}

# Capture the canonical dry-run's resolved runtime and argv, not its display
# shell syntax. Both terminal renderers call this formatter after role/profile
# resolution; overriding it inside this subshell cannot affect a real launch.
_run_expected_launch() ( # file ws role product backend
  local target="$1" ws="$2" launch_role="$3" product="$4" backend="$5"
  # The shared YAML parser keys on metadata; isolate a plan's parse so a
  # same-size/same-timestamp routing edit cannot survive a verdict cache miss.
  local CEL_YAML_CACHE CEL_MANIFEST_CACHE wsdir
  CEL_YAML_CACHE="$(mktemp -d)" || return 1
  CEL_MANIFEST_CACHE="$CEL_YAML_CACHE/manifest"
  export CEL_YAML_CACHE CEL_MANIFEST_CACHE
  trap 'rm -rf -- "$CEL_YAML_CACHE"' EXIT
  wsdir="$(registry_path "$ws")" || return 1
  if [ "$launch_role" = orchestrator ] && [ "$(ws_build_mode "$wsdir" "$product")" = solo ]; then launch_role=solo; fi
  _run_dry_agent_args() { printf '%s\0' "$runtime" "${AGENT_ARGS[@]}" > "$target"; }
  cmd_run "$launch_role" --product "$product" --workspace "$ws" --fresh --force --dry-run --session-backend "$backend"
)

# A routing edit, argv rewrite or reused PID invalidates a same-build row.
_run_verdict_signature() { # wsdir pid runtime backend
  local -a inputs=("$1/workspace.yaml" "${CEL_MANIFEST:-$CEL_ROOT/agents.yaml}" "$CEL_ROOT/lib/run.sh") pid_fields=()
  [ ! -f "$1/workspace.local.yaml" ] || inputs+=("$1/workspace.local.yaml")
  inputs+=("$(_run_proc_root)/$2/cmdline")
  local checksum stat="" start=unknown
  if IFS= read -r stat < "$(_run_proc_root)/$2/stat" 2>/dev/null; then
    read -r -a pid_fields <<< "${stat##*) }"; start="${pid_fields[19]:-unknown}"
  fi
  checksum="$(cksum "${inputs[@]}" 2>/dev/null)" || return 1
  printf '%s:%s:%s:%s' "$3" "$4" "$start" "${checksum//$'\n'/;}"
}

# b302: a read that failed while an agent was judged is no verdict. It is unknown, with the reason, and it is not
# cached, so the next pass reads it again.
_run_verdict_unread() { # <the gate's words, a file> sets _RUN_DETAIL
  local why; why="$(grep -m1 '^cel: nothing was started or ended' "$1" 2>/dev/null)" || true
  _RUN_DETAIL="could not be judged: ${why#cel: nothing was started or ended - could not read }"
}

# Current describes an observable launch matching the effective product plan,
# not a fresh test of its hooks. Rewritten argv stays explicitly unknown. A
# model the saved session already runs is not a difference (_run_kept_model);
# a cached verdict that read the session holds only while it says the same.
_run_orch_verdict() { # ws role product name pane cwd runtime [session-file|-]
  local ws="$1" role="$2" p="$3" name="$4" pane="$5" cwd="$6" rt="$7" session="${8:--}"
  local -a argv
  local vfile k1 k2 k3 k4 l d saved_signature kept keep="" signature wsdir backend launch_role
  local i exp act missing expected_rt errf erc
  _RUN_LAUNCH=unknown; _RUN_DETAIL=""; _RUN_MODEL="-"
  if ! _run_pane_pid "$pane" "$cwd" "$rt"; then _RUN_DETAIL="$_RUN_WHY"; return 0; fi
  wsdir="$(registry_path "$ws" 2>/dev/null)" || { _RUN_DETAIL="workspace routing is unreadable"; return 0; }
  backend=herdr; case "$pane" in rex/*) backend=rex ;; esac
  launch_role="$role"
  signature="$(_run_verdict_signature "$wsdir" "$_RUN_PID" "$rt" "$backend")" \
    || { _RUN_DETAIL="launch evidence is unreadable"; return 0; }
  run_runtime_evidence "$rt" "$name" "$pane" "$cwd" "$_RUN_PID"
  if [ "$RUN_EVIDENCE_ARGV" != observable ]; then
    _RUN_DETAIL="$RUN_EVIDENCE_DETAIL; pid $_RUN_PID; launch flags and guard registration unverified"
    return 0
  fi
  argv=("${RUN_EVIDENCE_ARGV_VALUES[@]}")
  for ((i = 0; i < ${#argv[@]} - 1; i++)); do
    [ "${argv[$i]}" = --model ] && _RUN_MODEL="${argv[$((i+1))]}"
  done
  if [ "$signature" != "$(_run_verdict_signature "$wsdir" "$_RUN_PID" "$rt" "$backend")" ]; then
    _RUN_DETAIL="routing or process evidence changed during observation"; return 0
  fi
  _run_build
  vfile="${CEL_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/cel}/orch-verdicts.tsv"
  if [ -f "$vfile" ]; then
    while IFS=$'\t' read -r k1 k2 k3 k4 l d saved_signature kept; do
      [ -n "$k1" ] || continue
      if [ "$k2" = "$ws" ] && [ "$k3" = "$name" ]; then
        if [ "$k1" = "$_RUN_BUILD" ] && [ "$k4" = "$_RUN_PID" ] && [ "$saved_signature" = "$signature" ] \
           && { [ "${kept:--}" = - ] || [ "$kept" = "$(_run_session_token "$session")" ]; }; then
          _RUN_LAUNCH="$l"; _RUN_DETAIL="${d#-}"; return 0
        fi
        continue
      fi
      keep="$keep$k1	$k2	$k3	$k4	$l	$d	$saved_signature	${kept:--}
"
    done < "$vfile"
  fi
  exp="$(mktemp)"; act="$(mktemp)"; errf="$exp.err"
  _run_expected_launch "$exp" "$ws" "$launch_role" "$p" "$backend" >/dev/null 2>"$errf"; erc=$?
  if [ "$erc" = 75 ]; then _run_verdict_unread "$errf"; rm -f -- "$exp" "$act" "$errf"; return 0; fi
  if [ "$erc" != 0 ] || [ ! -s "$exp" ]; then
    rm -f -- "$exp" "$act" "$errf"; _RUN_DETAIL="canonical $launch_role/$backend launch plan is unavailable"; return 0
  fi
  IFS= read -r -d '' expected_rt < "$exp"
  printf '%s\0' "${argv[@]}" > "$act"
  _RUN_SESSION_READ=-
  if [ "$expected_rt" != "$rt" ]; then
    missing="runtime $rt differs from configured $expected_rt ($launch_role/$backend)"
  else
    # b302: a kept model is told from a difference by the runtime's model flag, a read of its own
    local CEL_READ_NOTE="$exp.note"; : > "$CEL_READ_NOTE"
    _run_kept_model "$rt" "$session" "$exp" "$act"
    if ! cel_read_gate 2>"$errf"; then
      _run_verdict_unread "$errf"; rm -f -- "$exp" "$act" "$errf" "$CEL_READ_NOTE"; return 0
    fi
    rm -f -- "$CEL_READ_NOTE"; CEL_READ_NOTE=""
    missing="$(run_launch_diff "$exp" "$act")"
  fi
  rm -f -- "$exp" "$act" "$errf"
  if [ "$signature" != "$(_run_verdict_signature "$wsdir" "$_RUN_PID" "$rt" "$backend")" ]; then
    _RUN_DETAIL="routing or process evidence changed during observation"; return 0
  fi
  if [ -n "$missing" ]; then _RUN_LAUNCH=stale; _RUN_DETAIL="$missing; read from pid $_RUN_PID"; else _RUN_LAUNCH=current; fi
  [ -d "${vfile%/*}" ] || mkdir -p "${vfile%/*}" 2>/dev/null || return 0
  printf '%s%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$keep" "$_RUN_BUILD" "$ws" "$name" "$_RUN_PID" "$_RUN_LAUNCH" "${_RUN_DETAIL:--}" "$signature" "$_RUN_SESSION_READ" > "$vfile" 2>/dev/null || true
}

# EVERY ORCHESTRATOR AND ITS LAUNCH LINE. A running orchestrator keeps the
# command line it started with, so hooks and flags `cel update` changes do not
# reach it; each live one's actual argv is compared with what `cel agent start --dry-run`
# would launch now.
#
# The candidates and their live agents come from ONE jq per workspace over the
# workspace's JSON and the roster - the same program `cel fleet` runs, so the
# dashboard and `cel update` cannot disagree about who is which.
#
# One row per orchestrator, live or (for an `auto` product) missing:
#   name ws pane status since model launch detail cmd role product
# launch is current | stale | unknown | missing; detail is the diff, the reason
# it is unknown, or why it is missing. `-` stands for empty. The command is for
# humans to read; callers that run it rebuild the argv from role/ws/product.
run_orchestrator_candidates() { # <ws> <wsdir> <roster-json>
  local yj modes
  _yaml_json "$2/workspace.yaml" >/dev/null || return 0
  # ONE RESOLVER: each product's mode is ws_orchestrator_modes', the answer
  # `cel ws up` and the steward act on (workspace.local.yaml included) - never
  # derived a second time here. One call answers every product, so the cost
  # does not grow with the product count.
  modes="$(ws_orchestrator_modes "$2")" || return 0
  _yaml_with _yaml_json "$2/workspace.yaml" jq -r --arg ws "$1" --arg wsdir "$2" --arg modetsv "$modes" --argjson roster "${3:-null}" '
    def agent_name: ascii_downcase | gsub("[^a-z0-9_-]+"; "-") | sub("^[^a-z]+"; "") | sub("-$"; "") | .[0:32];
    def dash: if . == null or . == "" then "-" else . end;
    ($modetsv | split("\n") | map(select(. != "") | split("\t") | {(.[0]): .[1]}) | add // {}) as $modes
    | . as $y
    | ([$roster.result.agents[]? | select((.pane_id // "") != "")]) as $a
    | ($y.products // []) as $ps
    | ([$ps[].repos // []] | flatten) as $used
    | (($ps | map(.name)) + (($y.repos // [] | map(.name)) - $used)) as $names
    | ([$names[] as $p
       | ($ps | map(select(.name == $p))[0]) as $decl
       | {role: "orchestrator", product: $p, name: ("\($p)/orch" | agent_name),
          cwd: (if $decl then "\($wsdir)/products/\($p)" else "\($wsdir)/repos/\($p)" end),
          rt: ($y.runtime.orchestrator // "claude"),
          mode: ($modes[$p] // "")}])[]
    | . as $c
    | ([$a[] | select(.name == $c.name)]) as $byname
    | ([$a[] | select((.cwd // "") == $c.cwd)]) as $bycwd
    # by name; cwd only when exactly one agent stands there
    | (if ($byname | length) > 0 then $byname[0] elif ($bycwd | length) == 1 then $bycwd[0] else null end) as $l
    | [$c.role, $c.product, $c.name, $c.cwd, $c.mode,
       (if $l then "live" else "-" end),
       ($l.name | dash), ($l.pane_id | dash), (($l.agent_status // "unknown") | dash),
       (($l.agent // $c.rt) | dash), ($l.cwd | dash), ($l.agent_session.value | dash)]
    | @tsv' 2>/dev/null || true
}

run_orchestrator_rows() { # [only-ws] [roster-json] [record-sessions 1|0] [wsdir of only-ws] [its candidates]
  local roster ws wsdir role p name cwd mode live lname lpane lstatus rt lcwd lsession cmd
  have jq || return 0
  roster="${2:-}"
  [ -n "$roster" ] || roster="$(cel_agent_list 2>/dev/null)" || return 0
  [ -n "$roster" ] || return 0
  for ws in ${1:-$(registry_names 2>/dev/null)}; do
    if [ -n "${4:-}" ]; then wsdir="$4"; else wsdir="$(registry_path "$ws" 2>/dev/null)" || continue; fi
    [ -f "$wsdir/workspace.yaml" ] || continue
    while IFS=$'\t' read -r role p name cwd mode live lname lpane lstatus rt lcwd lsession; do
      [ -n "$role" ] || continue
      cmd="cel agent start orchestrator --product $p --workspace $ws --restart"
      if [ "$live" != live ]; then
        # A product that should have an orchestrator and has none is a row
        # too: the view is for "which of mine are not right", and absent is
        # the least right of all. A product another login runs
        # (products[].home) is not missing here: it is not this box's.
        [ "$mode" = auto ] || continue
        ws_product_home_check "$wsdir" "$p" >/dev/null || continue
        printf '%s\t%s\t-\tgone\t0\t-\tmissing\tmode auto, no live agent\t%s\t%s\t%s\n' \
          "$name" "$ws" "cel agent start orchestrator --product $p --workspace $ws" "$role" "$p"
        continue
      fi
      [ "${3:-1}" = 0 ] || [ "$lsession" = "-" ] || _run_sessions_record "$cwd" "$lsession" "${rt#-}"
      [ "$lname" != "-" ] || lname="$name"
      [ "$lcwd" != "-" ] || lcwd="$cwd"
      _run_status_since "$lname" "$ws" "$lstatus"
      _run_orch_verdict "$ws" "$role" "$p" "$lname" "$lpane" "$lcwd" "$rt" "$lsession"
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$lname" "$ws" "$lpane" "$lstatus" \
        "$_RUN_SINCE" "$_RUN_MODEL" "$_RUN_LAUNCH" "${_RUN_DETAIL:--}" "$cmd" "$role" "$p"
    done < <(if [ -n "${5:-}" ]; then printf '%s\n' "$5"; else run_orchestrator_candidates "$ws" "$wsdir" "$roster"; fi)
  done
  return 0
}

# One row per STALE orchestrator, for doctor and the steward:
#   name<TAB>workspace<TAB>diff<TAB>restart-command<TAB>status<TAB>role<TAB>product
# A launch line that could not be judged because a read failed (b302) is one row too, first field "unjudged", for the
# steward's own log line: its detail is the read, not a difference, and it is never a stale row:
#   unjudged<TAB>name<TAB>workspace<TAB>detail          (detail starts "could not be judged:")
# One call answers both, so each verdict is worked out once.
run_stale_orchestrators() {
  local name ws pane status since model launch detail cmd role product
  while IFS=$'\t' read -r name ws pane status since model launch detail cmd role product; do
    case "$launch" in
      stale) printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$ws" "$detail" "$cmd" "$status" "$role" "$product" ;;
      unknown)
        case "$detail" in "could not be judged:"*) printf 'unjudged\t%s\t%s\t%s\n' "$name" "$ws" "$detail" ;; esac ;;
    esac
  done < <(run_orchestrator_rows)
  return 0
}

# herdr relaunches an orchestrator as a bare `omp --resume=<file>` after a
# server restart - no hooks, no CEL_ env - so this uses the pane-shell walk
# above, which needs neither.
# Every live orchestrator and solo lane whose runtime takes an inbox hook, or
# that runs in a sandbox, and whether it can hear its mail. One row each:
#   name<TAB>workspace<TAB>product<TAB>pane<TAB>status<TAB>state<TAB>command<TAB>lane<TAB>sandbox<TAB>why
# On the host, state is ok|stripped|deaf|unknown and command its restart.
# stripped: the observable argv lacks the hook. deaf: the hook is in argv but
# no `cel inbox watch --parent <pid>` child is alive (run_evidence_deaf) - the
# watcher died and the session never brought it back. sandbox and why are `-`.
# In a sandbox, state is sandbox-<verdict> (_run_sandbox_mail), command the
# fix that starts only its runtime again there, sandbox its id and why what
# the verdict rests on. lane is `-` for the product's main agent. A process
# that cannot be found yields no row: no evidence is not a fault.
run_stripped_orchestrators() {
  local roster ws wsdir p name cwd live lane lname lpane lstatus rt lcwd
  have jq || return 0
  roster="$(cel_agent_list 2>/dev/null)" || return 0
  for ws in $(registry_names 2>/dev/null); do
    wsdir="$(registry_path "$ws" 2>/dev/null)" || continue
    [ -f "$wsdir/workspace.yaml" ] || continue
    for p in $(ws_product_names "$wsdir" 2>/dev/null); do
      name="$(_run_agent_name "$p/orch")"; cwd="$(ws_product_dir "$wsdir" "$p")"
      live="$(printf '%s' "$roster" | jq -r --arg n "$name" --arg c "$cwd" '
        [.result.agents[]? | select((.pane_id // "") != "")] as $a
        | [$a[] | select(.name == $n)] as $byname
        | [$a[] | select((.cwd // "") == $c)] as $bycwd
        | (if ($byname | length) > 0 then $byname[0]
           elif ($bycwd | length) == 1 then $bycwd[0] else empty end)
        | [((.name // "") | if . == "" then "-" else . end), .pane_id,
           (.agent_status // "unknown"), (.agent // "" | if . == "" then "-" else . end), (.cwd // "")] | @tsv' 2>/dev/null)" || live=""
      if [ -n "$live" ]; then
        IFS=$'\t' read -r lname lpane lstatus rt lcwd <<< "$live"
        _run_inbox_row "$ws" "$wsdir" "$p" - "$name" "$cwd" "$lname" "$lpane" "$lstatus" "$rt" "$lcwd" \
          "cel agent start orchestrator --product $p --workspace $ws --restart"
      fi
      # Solo lanes: agents standing in .cel/solo/<product>/lane-<lane>.
      while IFS=$'\t' read -r lane lname lpane lstatus rt lcwd; do
        [ -n "$lane" ] || continue
        _run_inbox_row "$ws" "$wsdir" "$p" "$lane" "$(_run_agent_name "$p/$lane")" "$lcwd" "$lname" "$lpane" "$lstatus" "$rt" "$lcwd" \
          "cel agent start solo --product $p --lane $lane --workspace $ws --restart"
      done < <(printf '%s' "$roster" | jq -r --arg b "$(ws_solo_dir "$wsdir" "$p")/lane-" '
        .result.agents[]? | select((.pane_id // "") != "")
        | select((.cwd // "") | startswith($b) and (endswith(" (deleted)") | not))
        | (.cwd | ltrimstr($b)) as $lane | select($lane | test("^[a-z0-9]+(-[a-z0-9]+)*$"))
        | [$lane, ((.name // "") | if . == "" then "-" else . end), .pane_id,
           (.agent_status // "unknown"), ((.agent // "") | if . == "" then "-" else . end), .cwd] | @tsv' 2>/dev/null)
    done
  done
  return 0
}

_run_inbox_row() { # ws wsdir product lane|- name cwd lname lpane lstatus runtime lcwd restart-cmd
  local ws="$1" wsdir="$2" p="$3" lane="$4" name="$5" cwd="$6" lname="$7" lpane="$8" lstatus="$9"
  local rt="${10}" lcwd="${11}" cmd="${12}" hookfile state
  [ -z "$lcwd" ] || cwd="$lcwd"
  [ "$lname" != "-" ] || lname="$name"
  if [[ "$lpane" = rex/* ]] && _run_sandbox_of "$lname"; then
    _run_sandbox_mail "$cmd" || return 0
    printf '%s\t%s\t%s\t%s\t%s\tsandbox-%s\t%s\t%s\t%s\t%s\n' "$lname" "$ws" "$p" "$lpane" "$lstatus" \
      "$_RUN_SBX_VERDICT" "$_RUN_SBX_FIX" "$lane" "$_RUN_SBX_ID" "$_RUN_SBX_WHY"
    return 0
  fi
  { [ -n "$rt" ] && [ "$rt" != - ]; } || rt="$(ws_runtime "$wsdir" orchestrator)"
  hookfile="$(agent_inbox_hook "$rt" file 2>/dev/null)" || hookfile=""
  [ -n "$hookfile" ] || return 0   # Claude uses launch-time UserPromptSubmit/Stop hooks, not this extension file
  _run_pane_pid "$lpane" "$cwd" "$rt" || return 0
  run_runtime_evidence "$rt" "$lname" "$lpane" "$cwd" "$_RUN_PID"
  state="$RUN_EVIDENCE_INBOX"
  # Only an argv-proven hook can be deaf; a bare Pi's ok IS its watcher.
  if [ "$state" = ok ] && [ "$RUN_EVIDENCE_ARGV" = observable ] && run_evidence_deaf "$_RUN_PID"; then
    state=deaf
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t-\t-\n' "$lname" "$ws" "$p" "$lpane" "$lstatus" "$state" "$cmd" "$lane"
}

# AN AGENT IN A SANDBOX (docs/sandboxes.md "Agents"): its Rex window runs
# `cel sandbox attach`, and host hooks never go into a sandbox, so its host
# argv carries none and proves nothing. It is known as the steward knows it
# (rust/crates/cel-steward/src/steps/hooks.rs, sandbox_of): its Rex receipt
# names a sandbox whose own receipt is live (running or stopped), of purpose
# agent, and names this agent. Anything unreadable proves nothing, and the
# host check stands.
_run_sandbox_of() { # <agent name> -> _RUN_SBX_ID _RUN_SBX_REX _RUN_SBX_DIR; 1 when it is not in one
  local id
  _RUN_SBX_ID=""; _RUN_SBX_REX="$(_rex_file "$1")"
  _RUN_SBX_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/cel/sandbox"
  [ -n "$1" ] && [[ "$1" != */* ]] || return 1
  id="$(jq -r 'select(type == "object") | .sandbox | strings' "$_RUN_SBX_REX" 2>/dev/null)" || return 1
  [[ "$id" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
  jq -e --arg id "$id" --arg n "$1" 'type == "object" and .id == $id and .purpose == "agent" and .agent == $n
    and (.state == "running" or .state == "stopped")' "$_RUN_SBX_DIR/receipts/$id.json" >/dev/null 2>&1 || return 1
  _RUN_SBX_ID="$id"
}

# ITS MAIL PATH, read on the host alone: the sandbox's receipt, where the
# lifecycle unit's relay brings up what the sandbox says, and the relay's
# cursor. No provider call and no `cel sandbox exec`, which would count as use
# and hold off its idle stop. The first broken part, in the mail's own order,
# is the verdict:
#   relay  the mail relay passes (`relayed_at` within 3 minutes): mail gets in.
#   hooks  cel-agent's in-sandbox hooks are written and loaded: their inbox
#          wake has said `watching` within 10 minutes (`wake`): mail wakes it.
#   mail   it reads its mail: the newest mail the relay carried down to it (its
#          cursor, this host's clock) is under 10 minutes old, or its runtime
#          has reported a turn since it came (`session`, the sandbox's clock,
#          given a minute's slack), or is in one (it takes mail in at its end).
# ok when none is broken. Not judged: a stopped sandbox (mail waits; after its
# owner's stop, until he resumes it), one started under 3 minutes ago (its new
# runtime has not reported yet), and one started at its provider that cel does
# not take as the owner's (its agent is not started; root is told).
# -> _RUN_SBX_VERDICT ok|stopped|starting|foreign|relay|hooks|mail, _RUN_SBX_WHY,
#    _RUN_SBX_FIX: the steward's fix - its Rex relaunch line with --restart,
#    less what a sandbox takes only when it is made, else the host line with
#    the sandbox's provider and models.
_run_sandbox_mail() { # <host restart command>; reads _run_sandbox_of's answer
  local down now
  local -a out=()
  down="$(jq -r '.down | strings' "$_RUN_SBX_DIR/relay/$_RUN_SBX_ID.json" 2>/dev/null)" || down=""
  printf -v now '%(%s)T' -1
  mapfile -d '' -t out < <(jq -j --slurpfile rex "$_RUN_SBX_REX" --arg host "$1" --arg down "$down" \
    --argjson now "$now" "$REX_RELAUNCH_JQ"'
    def num: if type == "number" then . elif type == "string" then (tonumber? // 0) else 0 end;
    def ago: if . < 120 then "\(.)s" else "\(. / 60 | floor) minutes" end;
    def word: if test("^[A-Za-z0-9._/,:=@+-]+$") then . else @sh end;
    ($rex[0].relaunch // null) as $line
    | (.life // {}) as $life
    | (if ($line | type) == "array" and ($line | length) > 0 and ($line | all(type == "string")) then
         "cel " + ($line | relaunch_words
           | reduce .[] as $w ({out: [], skip: false};
               if .skip then .skip = false
               elif ($w | IN("--sandbox-max-tokens", "--sandbox-max-requests", "--sandbox-ttl")) then .skip = true
               else .out += [$w | word] end)
           | .out | join(" ")) + " --restart"
       else "\($host) --sandbox \(.provider // "" | word) --sandbox-models \([.caps.models[]? | strings] | join(",") | word)" end) as $fix
    | ([$life.history[]? | select(.state == "running") | .at | num] | max // 0) as $since
    | (.relayed_at | num) as $relayed
    | (if .wake | type == "object" then .wake else null end) as $wake
    | (if .session | type == "object" then .session else null end) as $turn
    | (if $down | test("^[0-9]{10,30}$") then $down[:-9] | tonumber else 0 end) as $mail
    | (if .state == "stopped" then
         ["stopped", if $life.stopped_by == "owner" then "it was stopped by its owner and stays stopped until he resumes it"
           elif ($life.retired_at | num) > 0 or ($life.destroy_pending_at | num) > 0 then "it is stopped and kept, and mail does not start it again (root was told)"
           else "it is stopped, and mail to it starts it again" end]
       elif ($life.provider_start | type) == "object" then
         ["foreign", "it was started at its provider, which cel does not take as the owner resuming it, so its agent was not started (root was told)"]
       elif $since > 0 and $now - $since < 180 then
         ["starting", "it started \($now - $since | ago) ago; its mail path is judged once it has run 3 minutes"]
       elif $relayed <= 0 then ["relay", "its mail relay has never passed"]
       elif $now - $relayed > 180 then ["relay", "its mail relay last passed \($now - $relayed | ago) ago"]
       elif $wake == null then ["hooks", "no in-sandbox inbox wake has reported, so cel-agent'"'"'s in-sandbox hooks are not written or not loaded"]
       elif $wake.state != "watching" then ["hooks", "its inbox wake says \($wake.state // "nothing")"]
       elif $now - ($wake.seen_at | num) > 600 then ["hooks", "its inbox wake has not reported for \(($now - ($wake.seen_at | num)) / 60 | floor) minutes"]
       elif $mail > (.created_at | num) and $now - $mail > 600
         and ($turn == null or (($turn.agent_status == "idle" or $turn.agent_status == "error") and ($turn.ts | num) + 60 < $mail)) then
         ["mail", "mail carried to it \($now - $mail | ago) ago is unread: "
           + if $turn == null then "its runtime has reported no turn"
             elif $turn.agent_status == "error" then "its last turn ended on an error before it came"
             else "its runtime has sat idle since before it came" end]
       else
         ["ok", "its mail relay passed \($now - $relayed | ago) ago, its inbox wake is watching, and no mail to it has sat unread"]
       end) as [$verdict, $why]
    | $verdict, "\u0000", $why, "\u0000", $fix, "\u0000"' "$_RUN_SBX_DIR/receipts/$_RUN_SBX_ID.json" 2>/dev/null)
  [ "${#out[@]}" = 3 ] || return 1
  _RUN_SBX_VERDICT="${out[0]}"; _RUN_SBX_WHY="${out[1]}"; _RUN_SBX_FIX="${out[2]}"
}
