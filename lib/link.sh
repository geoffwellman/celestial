# shellcheck shell=bash
# The symlink layer. This is where the boundary between contexts is enforced:
# a scoped skill is ABSENT from a foreign repo rather than merely discouraged.
#
# Core skills are symlinked, never copied, so editing one is live everywhere
# immediately.
[ -n "${_CEL_LINK:-}" ] && return 0
_CEL_LINK=1
# shellcheck source=lib/manifest.sh
. "${BASH_SOURCE[0]%/*}/manifest.sh"
# shellcheck source=lib/agy.sh
. "${BASH_SOURCE[0]%/*}/agy.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"

# A link into core/skills/ whose skill was retired (fanout, pr-loop) is
# removed: a dangling skill link is listed by some runtimes and read as an
# instruction to use a tool that no longer exists.
#
# The plane once linked omp's and pi's skills into ~/.omp/skills and
# ~/.pi/skills, which neither reads (both read <agent root>/skills). Its links
# left there are removed; anything else there is the user's and stays.
_CEL_UNREAD_SKILLS_DIRS=(.omp/skills .pi/skills)
link_core_skills() {
  local a sd s l d linked=" "
  for a in $(agent_names); do
    sd="$(agent_skills_dir "$a")"
    [ -z "$sd" ] && continue
    mkdir -p "$sd"
    linked+="$sd "
    for s in "$CEL_ROOT"/core/skills/*/; do
      [ -d "$s" ] || continue
      ln -sfn "${s%/}" "$sd/$(basename "${s%/}")"
    done
    for l in "$sd"/*; do
      [ -L "$l" ] && [ ! -e "$l" ] || continue
      case "$(readlink "$l")" in
        "$CEL_ROOT"/core/skills/*) rm -f "$l"; c_warn "removed retired skill link: $l" ;;
      esac
    done
    c_ok "$a skills -> $sd"
  done
  for d in "${_CEL_UNREAD_SKILLS_DIRS[@]}"; do
    case "$linked" in *" $HOME/$d "*) continue ;; esac
    for l in "$HOME/$d"/*; do
      [ -L "$l" ] || continue
      case "$(readlink "$l")" in "$CEL_ROOT"/core/skills/*) rm -f "$l" ;; esac
    done
  done
  return 0
}

# A vendored skill's npm inputs (vendored-skills.yaml) are not committed; they
# are fetched here, from the pinned tarball, into the skill's own directory.
# Files already present with their pinned sha256 are kept, so once a box has
# them this needs no network. A failed fetch leaves the skill linked and the
# rest of the plane working, and says what is missing.
fetch_vendored_skills() {
  [ -f "$CEL_ROOT/vendored-skills.yaml" ] || return 0
  local out l
  if out="$(python3 "$CEL_ROOT/tools/skills/vendor.py" fetch 2>&1)"; then
    while IFS= read -r l; do [ -z "$l" ] || c_ok "$l"; done <<< "$out"
  else
    c_warn "vendored skill inputs not fetched (${out##*vendor.py: }); rerun \`cel update\` online"
  fi
  return 0
}

# CODEX AND WORKSPACE-SCOPED SKILLS. Codex finds skills only in the repo (cwd up
# to the git root), ~/.agents/skills (which omp, pi and OpenCode read too) and its
# own skills dir; it has no per-launch skill directory. So every workspace-scoped
# skill is linked into codex's skills dir - which no other runtime reads - and
# DISABLED in its config.toml, in one marked block (tools/skills/vendor.py
# codex-config). Those are the vendored sets a workspace opts into
# (vendored-skills.yaml `set:`), each registered workspace's own skills
# (<ws>/skills/<name>) and each product's (<ws>/.cel/products/<p>/skills/<name>).
# A launch enables exactly the names of its own view (lib/run.sh
# _run_workspace_skills) with `-c skills.config=[...]`, which codex merges over
# this block per path, so no codex agent of another workspace or product gets one.
# Codex resolves a skill's path before matching an entry (0.166, proved with the
# link path and the resolved one), and both sides write the resolved path. The
# block is written before a link appears and outlives it, so a scoped skill is
# never enabled everywhere. A config.toml vendor.py will not edit (one of the
# user's own skills settings in any spelling, an incomplete block of ours, invalid
# TOML) is left alone and codex gets none of them: their links are removed.

# The registered workspaces' directories, one per line.
_codex_ws_dirs() {
  local ws p
  while IFS= read -r ws; do
    [ -n "$ws" ] || continue
    p="$(registry_path "$ws" 2>/dev/null)"
    [ -n "$p" ] && [ -f "$p/workspace.yaml" ] && printf '%s\n' "$p"
  done < <(registry_names 2>/dev/null)
  return 0
}

# "<name>\t<target>" for every workspace-scoped skill: the vendored sets, then
# each workspace's own skills and each product's (names are unique across
# scopes, lib/skills.sh). Fails with vendor.py's message when it cannot tell.
_codex_scoped_lines() { # <workspace dirs, one per line>
  local names n wp d
  names="$(python3 "$CEL_ROOT/tools/skills/vendor.py" scoped 2>&1)" || { printf '%s' "$names"; return 1; }
  for n in $names; do printf '%s\t%s\n' "$n" "$CEL_ROOT/core/workspace-skills/$n"; done
  while IFS= read -r wp; do
    [ -n "$wp" ] || continue
    for d in "$wp"/skills/*/ "$wp"/.cel/products/*/skills/*/; do
      [ -f "$d/SKILL.md" ] || continue
      d="${d%/}"; printf '%s\t%s\n' "${d##*/}" "$d"
    done
  done <<< "$1"
  return 0
}

# Whether a link's target is one cel links as a scoped skill (the prune's test).
_codex_owned_target() { # <target> <workspace dirs, one per line>
  local wp
  case "$1" in "$CEL_ROOT"/core/workspace-skills/*) return 0 ;; esac
  while IFS= read -r wp; do
    [ -n "$wp" ] || continue
    case "$1" in "$wp"/skills/*|"$wp"/.cel/products/*/skills/*) return 0 ;; esac
  done <<< "$2"
  return 1
}

link_codex_workspace_skills() {
  local a sd f lines n t l tmp keep refused wsdirs
  local -a paths
  [ -f "$CEL_ROOT/vendored-skills.yaml" ] || return 0
  wsdirs="$(_codex_ws_dirs)"
  for a in $(agent_names); do
    [ "$(agent_workspace_skills "$a" strategy)" = codex_config ] || continue
    sd="$(agent_skills_dir "$a")"
    [ -n "$sd" ] || continue
    f="${sd%/*}/config.toml"
    if ! lines="$(_codex_scoped_lines "$wsdirs")"; then
      c_warn "$a: workspace-scoped skills not linked (${lines##*vendor.py: })"; continue
    fi
    paths=() keep=" " refused=0
    while IFS=$'\t' read -r n t; do
      [ -n "$n" ] || continue
      paths+=("$(readlink -f -- "$t")/SKILL.md")
    done <<< "$lines"
    mkdir -p "${f%/*}" || return
    tmp="$(mktemp "$f.cel-XXXXXX")" || return
    if python3 "$CEL_ROOT/tools/skills/vendor.py" codex-config "$f" ${paths[@]+"${paths[@]}"} > "$tmp" 2> "$tmp.err"; then
      while IFS=$'\t' read -r n t; do [ -n "$n" ] && keep+="$n "; done <<< "$lines"
    else
      c_warn "$a: workspace-scoped skills not linked for $a ($(sed -n 's/^vendor.py: //p' "$tmp.err" | head -1))"
      refused=1
    fi
    rm -f "$tmp.err"
    # Unlink what is no longer scoped (or everything, on a refusal) before
    # its entry goes; add entries before their links appear.
    for l in "$sd"/*; do
      [ -L "$l" ] || continue
      t="$(readlink "$l")"
      if _codex_owned_target "$t" "$wsdirs"; then
        case "$keep" in *" ${l##*/} "*) ;; *) rm -f "$l" ;; esac
      fi
    done
    if [ "$refused" = 1 ] || { [ -f "$f" ] && cmp -s "$tmp" "$f"; } || { [ ! -f "$f" ] && [ ! -s "$tmp" ]; }; then
      rm -f "$tmp"
    else
      [ ! -f "$f" ] || chmod --reference="$f" "$tmp"
      mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
    fi
    [ "$refused" = 0 ] || continue
    mkdir -p "$sd"
    while IFS=$'\t' read -r n t; do
      [ -n "$n" ] || continue
      ln -sfn "$t" "$sd/$n"
    done <<< "$lines"
    c_ok "$a workspace-scoped skills -> $sd (disabled unless a launch enables them)"
  done
  return 0
}

# ONLY core/agents/ - genuine in-session subagents a worker calls mid-task.
# core/roles/ is deliberately absent: those are prompt bodies injected at launch
# while anything in an agents dir becomes globally dispatchable.
link_core_agents() {
  local a ad r linked
  for a in $(agent_names); do
    ad="$(agent_agents_dir "$a")"
    [ -z "$ad" ] && continue
    mkdir -p "$ad"; linked=0
    for r in "$CEL_ROOT"/core/agents/*.md; do
      [ -f "$r" ] || continue
      ln -sfn "$r" "$ad/$(basename "$r")"; linked=$((linked+1))
    done
    [ "$linked" -gt 0 ] && c_ok "$a subagents -> $ad ($linked)"
  done
  return 0
}

# Role bodies must never sit in an agents dir, where they become globally
# dispatchable subagents. Remove any link into core/roles/ or a fleet-agents
# checkout.
unlink_stale_roles() {
  local a ad l target
  for a in $(agent_names); do
    ad="$(agent_agents_dir "$a")"
    [ -z "$ad" ] || [ ! -d "$ad" ] && continue
    for l in "$ad"/*.md; do
      [ -L "$l" ] || continue
      target="$(readlink -f "$l" 2>/dev/null || true)"
      case "$target" in
        */core/roles/*|*/fleet-agents/agents/*)
          rm -f "$l"; c_warn "removed stale role link: $l" ;;
      esac
    done
  done
  return 0
}

# herdr-plugin-workspace-manager reads config.yml from its own config
# directory (`herdr plugin config-dir`) and nowhere else.
link_herdr_layouts() {
  local cfg="$CEL_ROOT/tools/herdr/layouts/config.yml"
  [ -f "$cfg" ] || return 0
  have herdr || { c_warn "herdr not installed; layout not linked"; return 0; }
  local dir
  dir="$(herdr plugin config-dir herdr-plugin-workspace-manager 2>/dev/null)"
  [ -n "$dir" ] || { c_warn "workspace-manager not installed; layout not linked"; return 0; }
  mkdir -p "$dir"
  ln -sfn "$cfg" "$dir/config.yml"
  c_ok "herdr layout linked into $dir"
}


# Box-wide Claude Code preferences the plane asserts everywhere. Objects are
# deep-merged; the plane's UserPromptSubmit hook is appended once, preserving
# the user's handlers. Its script path is resolved here so Claude need not
# inherit CEL_ROOT in unrelated sessions. The guard entry is link_claude_guard's.
link_claude_prefs() {
  local prefs="$CEL_ROOT/tools/claude/settings-prefs.json"
  local settings="$HOME/.claude/settings.json"
  if [ -f "$prefs" ]; then
    mkdir -p "$HOME/.claude"
    [ -f "$settings" ] || echo '{}' > "$settings"
    local hook_command merged
    printf -v hook_command 'bash %q' "$CEL_ROOT/tools/hooks/inbox-drain.sh"
    merged="$(jq -S --arg hook_command "$hook_command" --slurpfile p "$prefs" '
      def append_unique:
        reduce .[] as $item
          ([]; if any(.[]; . == $item) then . else . + [$item] end);
      . as $current
      | ($p[0] | .hooks.UserPromptSubmit[0].hooks[0].command = $hook_command) as $plane
      | ($current * $plane)
      # An entry an older install wrote with the placeholder unresolved runs a
      # command that does not exist on every prompt; the plane wrote it, so it
      # goes.
      | .hooks.UserPromptSubmit =
          ((($current.hooks.UserPromptSubmit // [])
              | map(.hooks = [(.hooks // [])[] | select(((.command // "") | test("^__CEL_[A-Z_]+__$")) | not)])
              | map(select((.hooks | length) > 0)) +
            ($plane.hooks.UserPromptSubmit // [])) | append_unique)
    ' "$settings")" || return 1
    if [ "$merged" != "$(jq -S . "$settings")" ]; then
      printf '%s\n' "$merged" > "$settings"
      c_ok "claude settings merged ($(jq -r 'keys|join(", ")' "$prefs"))"
    else
      c_ok "claude settings already carry the plane prefs"
    fi
    link_claude_guard || return 1
  fi
  link_claude_extras
}

# CLAUDE'S GUARD HOOK, AND NOTHING ELSE: one PreToolUse entry naming the
# INSTALLED plane's tools/hooks/orchestrator-guard.sh (installed_plane_root,
# lib/common.sh), never a worktree or review checkout - with no installed plane,
# or one without the script, it is skipped with a warning and any existing
# entry is left alone. Every other key and hook in ~/.claude/settings.json
# stays as it is, in its order; only a hook of exactly the shape this writes
# - our matcher (or one before it), command `bash <path>/tools/hooks/
# orchestrator-guard.sh` and nothing else - naming another path is replaced,
# and a file that already carries the entry is not written. The matcher is
# the native shell, read, search, edit and write tools (Bash, Read, Grep,
# Glob, Edit, Write, MultiEdit, NotebookEdit) plus REA's MCP tools
# (mcp__rea__<tool>), whose calls that run a program the guard judges as a
# shell line. Codex has no guard (docs/runtimes.md). `cel update` runs
# this on every update, --skip-agents included (_update_safety_settings).
link_claude_guard() {
  local settings="$HOME/.claude/settings.json" guard_command groot merged
  if ! groot="$(installed_plane_root)" || [ ! -f "$groot/tools/hooks/orchestrator-guard.sh" ]; then
    c_warn "claude guard: no installed plane with tools/hooks/orchestrator-guard.sh (the cel on PATH, not a worktree) - guard entry not registered; cel update from the installed plane"
    return 0
  fi
  printf -v guard_command 'bash %q' "$groot/tools/hooks/orchestrator-guard.sh"
  mkdir -p "$HOME/.claude"
  [ -f "$settings" ] || echo '{}' > "$settings"
  merged="$(jq --arg guard_command "$guard_command" '
      {matcher: "^(Bash|Read|Grep|Glob|Edit|Write|MultiEdit|NotebookEdit|mcp__rea__.*)$",
       hooks: [{type: "command", command: $guard_command, timeout: 10}]} as $guard
      | [$guard.matcher, "^(Bash|Edit|Write|MultiEdit|NotebookEdit|mcp__rea__.*)$", "Bash|Edit|Write|MultiEdit|NotebookEdit"] as $ours
      # A stale hook is one of exactly our shape in an entry with our matcher
      # (or one before it); it is dropped from its entry and an entry
      # left empty goes. ONE-TIME REORDER: when a stale guard shared an entry
      # with a user hook, that user hook keeps its entry and place, and the
      # new guard entry is appended at the end - after that, a re-run moves
      # nothing.
      | .hooks.PreToolUse =
          ((.hooks.PreToolUse // [])
            | map(if . == $guard or (.matcher | IN($ours[]) | not) then . else
                .hooks = [(.hooks // [])[] | select(((.command // "") | test("^bash (\u0027[^\u0027]*/tools/hooks/orchestrator-guard\\.sh\u0027|([^\\s\\\\\u0027]|\\\\.)+/tools/hooks/orchestrator-guard\\.sh)$")) | not)] end)
            | map(select((.hooks | length) > 0))
            | if any(.[]; . == $guard) then . else . + [$guard] end)
  ' "$settings")" || return 1
  if [ "$merged" != "$(jq . "$settings")" ]; then
    printf '%s\n' "$merged" > "$settings"
    c_ok "claude guard hook registered in $settings"
  else
    c_ok "claude guard hook already registered"
  fi
}

# The claude-hud config and the in-agent /cel-* commands, as links into the plane.
link_claude_extras() {
  local hud="$CEL_ROOT/tools/claude/claude-hud.json"
  if [ -f "$hud" ]; then
    mkdir -p "$HOME/.claude/plugins/claude-hud"
    ln -sfn "$hud" "$HOME/.claude/plugins/claude-hud/config.json"
    c_ok "claude-hud config -> plane copy"
  fi
  # The in-agent commands (/cel-mode, /cel-status, ... - lib/here.sh), one
  # link per file so the user's own commands stay theirs. A link into a plane
  # commands dir whose file is gone is pruned, so a retired command goes too.
  local cmds="$CEL_ROOT/tools/claude/commands" dest="$HOME/.claude/commands" f l n=0
  if [ -d "$cmds" ]; then
    mkdir -p "$dest"
    for l in "$dest"/cel-*.md; do
      [ -L "$l" ] && [ ! -e "$l" ] || continue
      case "$(readlink "$l")" in */tools/claude/commands/*) rm -f "$l" ;; esac
    done
    for f in "$cmds"/cel-*.md; do
      [ -f "$f" ] || continue
      ln -sfn "$f" "$dest/$(basename "$f")"; n=$((n + 1))
    done
    c_ok "claude commands -> plane copies ($n: /cel-*)"
  fi
}

link_all() {
  if declare -F generate_skills >/dev/null; then generate_skills || return; fi
  fetch_vendored_skills
  c_hd "Linking core"
  unlink_stale_roles
  link_core_skills
  link_codex_workspace_skills
  link_core_agents
  link_herdr_layouts
  link_claude_prefs
  # agy's guard, session and inbox hooks (lib/agy.sh); `cel agent start` installs
  # them too and refuses an agy launch without them.
  if have agy; then agy_hooks_link || c_warn "agy: celestial hooks not installed - agy launches are refused until they are"; fi
}
