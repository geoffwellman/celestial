# shellcheck shell=bash
# cel ws up|down|reset|status - a workspace has a declared shape, and the
# plane can put it back.
#
#   - `layout:` in workspace.yaml says what should be running in it
#     (lib/workspace.sh: ws_layout_declared, ws_layout_panes).
#   - `up` RECONCILES - idempotent, never destructive - and `down` closes the
#     panes it owns.
#   - herdr can clear a live orchestrator's name on restart, and every surface
#     resolves an agent by its roster alias, so a nameless live agent reads as
#     dead. `up` renames it rather than starting a second one on top of it,
#     which is why this is a reconcile and not a launcher.
#
# WHAT THIS FILE NEVER DOES: remove a worktree. `down` is about PANES; work is
# landed by its solo agent, and gc retires worktrees with its own refusals.
[ -n "${_CEL_WSLIFE:-}" ] && return 0
_CEL_WSLIFE=1
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/workspace.sh
. "${BASH_SOURCE[0]%/*}/workspace.sh"
# shellcheck source=lib/run.sh
. "${BASH_SOURCE[0]%/*}/run.sh"      # cmd_run, _run_agent_name, _run_live_agent_in_cwd
# shellcheck source=lib/stall.sh
. "${BASH_SOURCE[0]%/*}/stall.sh"    # stall_work_at_risk

# One line per action taken AND per thing already right. A reconcile that only
# printed what it changed would look like it had done nothing on the run that
# matters most - the second one.
_wslife_say() { # <what> <action>
  printf '  %-30s %s\n' "$1" "$2"
}

_wslife_ws_json() { herdr workspace list 2>/dev/null || printf ''; }

_wslife_ws_id() { # <workspace-list-json> <label>
  [ -n "$1" ] || return 0
  printf '%s' "$1" | jq -r --arg l "$2" \
    '[.result.workspaces[]? | select((.label // "") == $l) | .workspace_id][0] // empty' 2>/dev/null || true
}

_wslife_tab_labels() { # <ws_id>
  [ -n "$1" ] || return 0
  herdr tab list --workspace "$1" 2>/dev/null \
    | jq -r '.result.tabs[]? | .label // ""' 2>/dev/null || true
}

# The herdr workspace that stands for the cel workspace itself: its label is
# the workspace's name, so `up` can find the one it made last time rather than
# making a second one beside it.
_wslife_label() { printf '%s' "$1"; }

# WHICH PRODUCTS WANT AN ORCHESTRATOR. One resolver answers, per product:
# `layout.orchestrators` is the workspace-wide switch (auto | manual | none),
# `products[].orchestrator` overrides it in EITHER direction, and silence -
# in any of its three shapes - means manual, which starts nothing (see
# ws_orchestrator_mode in lib/workspace.sh). An auto product whose home is
# another login (products[].home, ws_product_home_check) is not this login's
# to start, and is left out without a word.
wslife_orchestrators() { # <wsdir>
  local p mode
  for p in $(ws_product_names "$1"); do
    IFS=$'\t' read -r mode _ <<< "$(ws_orchestrator_mode "$1" "$p")"
    [ "$mode" = auto ] || continue
    ws_product_home_check "$1" "$p" >/dev/null || continue
    printf '%s\n' "$p"
  done
}

# The solo worktrees under this workspace that still hold something unpushed
# or unlanded (lib/stall.sh stall_work_at_risk), one line per worktree at
# risk; empty when nothing is held.
_wslife_held_work() { # <wsdir> -> lines
  local p wt risk branch
  for p in $(ws_product_names "$1"); do
    while IFS= read -r wt; do
      [ -n "$wt" ] || continue
      risk="$(stall_work_at_risk "$wt" 2>/dev/null || true)"
      [ -n "$risk" ] || continue
      branch="$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
      printf '    %s (%s) at %s\n' "${branch:-?}" "$risk" "$wt"
    done < <(ws_solo_worktrees "$1" "$p")
  done
  return 0
}

_wslife_name_tabs() { # <ws_id> <dry>
  local ws="$1" dry="$2" tabs panes agents tab name
  tabs="$(herdr tab list --workspace "$ws" 2>/dev/null \
    | jq -r '.result.tabs[]? | select(((.label // "") == "") or ((.label // "") | test("^[0-9]+$"))) | .tab_id' 2>/dev/null || true)"
  [ -n "$tabs" ] || return 0
  panes="$(herdr pane list --workspace "$ws" 2>/dev/null || true)"
  agents="$(herdr agent list 2>/dev/null || true)"
  while read -r tab; do
    [ -n "$tab" ] || continue
    name="$(jq -rn --argjson p "${panes:-null}" --argjson a "${agents:-null}" --arg t "$tab" '
      [($p.result.panes // [])[] | select(.tab_id == $t)] as $mine
      | ([$mine[] | (.label // .pane_label) // empty | select(. != "")][0]
         // ([($a.result.agents // [])[] | select(.pane_id as $x | $mine | any(.pane_id == $x)) | .name // empty][0])
         // empty)' 2>/dev/null || true)"
    [ -n "$name" ] || continue
    name="$(_pane_label_cap "$name")"
    if [ "$dry" -eq 1 ]; then
      _wslife_say "tab $tab" "would name '$name'"
    elif herdr tab rename "$tab" "$name" >/dev/null 2>&1; then
      _wslife_say "tab $tab" "named '$name'"
    else
      c_warn "could not name tab $tab '$name'"
    fi
  done <<< "$tabs"
}

# --------------------------------------------------------------------- up
cmd_ws_up() { # <name> [--dry-run]
  local name="" dry=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) dry=1; shift ;;
      -*) die "cel ws up: unknown argument '$1'" ;;
      *) name="$1"; shift ;;
    esac
  done
  [ -n "$name" ] || die_err "cel ws up: a workspace name is required - type cel ws up <name> ('cel ws list' shows the names)"
  local wsdir; wsdir="$(registry_require "$name")" || return 1
  have herdr || die "cel ws up: herdr is not on PATH"
  have jq    || die "cel ws up: jq is not on PATH"

  local label ws_id
  label="$(_wslife_label "$name")"
  ws_id="$(_wslife_ws_id "$(_wslife_ws_json)" "$label")"
  if [ -n "$ws_id" ]; then
    _wslife_say "workspace $name" "already right ($ws_id)"
  elif [ "$dry" -eq 1 ]; then
    _wslife_say "workspace $name" "would create (cwd $wsdir)"
  else
    local resp
    resp="$(herdr workspace create --cwd "$wsdir" --label "$label")" \
      || die "cel ws up: herdr workspace create failed"
    ws_id="$(printf '%s' "$resp" | jq -r '.. | .workspace_id? // empty' | head -1)"
    _wslife_say "workspace $name" "created ($ws_id)"
  fi

  # The declared panes, in declared order: the order IS the declaration.
  local labels pane_label pane_cwd pane_cmd
  labels="$(_wslife_tab_labels "$ws_id")"
  while IFS=$'\t' read -r pane_label pane_cwd pane_cmd; do
    [ -n "$pane_label" ] || continue
    if printf '%s\n' "$labels" | grep -qxF "$pane_label"; then
      _wslife_say "pane $pane_label" "already right"
      continue
    fi
    if [ "$dry" -eq 1 ]; then
      _wslife_say "pane $pane_label" "would open${pane_cmd:+ ($pane_cmd)}"
      continue
    fi
    local cwd resp pane
    cwd="$wsdir/${pane_cwd#./}"; cwd="${cwd%/.}"
    resp="$(herdr tab create --workspace "$ws_id" --cwd "$cwd" --label "$pane_label" --no-focus)" \
      || die "cel ws up: herdr tab create failed for pane '$pane_label'"
    pane="$(printf '%s' "$resp" | jq -r '.. | .pane_id? // empty' | head -1)"
    # An empty pane when no cmd is declared: a scratch pane is a valid
    # declaration.
    [ -z "$pane_cmd" ] || herdr pane run "$pane" "$pane_cmd" >/dev/null 2>&1 \
      || c_warn "pane '$pane_label' opened but '$pane_cmd' could not be typed into it"
    _wslife_say "pane $pane_label" "created${pane_cmd:+ ($pane_cmd)}"
  done < <(ws_layout_panes "$wsdir")

  # NUMBERED TABS. herdr names a tab with a bare number;
  # name each from what is in it - a pane's label, else its agent's name.
  [ -z "$ws_id" ] || _wslife_name_tabs "$ws_id" "$dry"

  # The orchestrators. A live agent in the product's own directory IS its
  # orchestrator, named or not - see _run_live_agent_in_cwd.
  #
  # THE RENAME IS NOT GATED ON THE AUTO SWITCH. `orchestrators: manual` says
  # the plane does not START them; it does not say a live one should stay
  # invisible. A workspace that launches its orchestrators by hand is exactly
  # the workspace where herdr losing a name goes unnoticed longest.
  local p alias dir occupant oname opane wanted mode src
  wanted="$(wslife_orchestrators "$wsdir")"
  for p in $(ws_product_names "$wsdir"); do
    alias="$(_run_agent_name "$p-orch")"
    dir="$(ws_product_dir "$wsdir" "$p")"
    IFS=$'\t' read -r mode src <<< "$(ws_orchestrator_mode "$wsdir" "$p")"
    occupant="$(_run_live_agent_in_cwd "$dir")"
    if [ -z "$occupant" ] && ! printf '%s\n' "$wanted" | grep -qxF "$p"; then
      # A dry run is where the operator goes to ask why nothing starts, so it
      # says the mode AND where the mode came from rather than saying nothing -
      # or whose login runs the product. A real `up` says nothing of either.
      if [ "$dry" -eq 1 ]; then
        local home_why
        if home_why="$(ws_product_home_check "$wsdir" "$p")"; then
          _wslife_say "orchestrator $alias" "$mode via $src - nothing starts it"
        else
          _wslife_say "orchestrator $alias" "$home_why - not started here"
        fi
      fi
      continue
    fi
    if [ -n "$occupant" ]; then
      IFS=$'\t' read -r oname opane _ <<< "$occupant"
      if [ "$oname" = "$alias" ]; then
        _wslife_say "orchestrator $alias" "already live ($opane)"
      elif [[ "$opane" == rex/* ]]; then
        # Rex receipt identities are not Herdr names and cannot be renamed here.
        _wslife_say "orchestrator $alias" "live in Rex as $oname ($opane); restart it to change its identity"
      elif [ "$dry" -eq 1 ]; then
        _wslife_say "orchestrator $alias" "would rename ${oname/#-/<unnamed>} in $opane"
      else
        herdr agent rename "$opane" "$alias" >/dev/null 2>&1 \
          || { c_warn "could not rename $opane to $alias"; continue; }
        _wslife_say "orchestrator $alias" "renamed from ${oname/#-/<unnamed>} ($opane)"
      fi
      continue
    fi
    if [ "$dry" -eq 1 ]; then
      _wslife_say "orchestrator $alias" "would start ($mode via $src, cwd $dir)"
      continue
    fi
    cmd_run orchestrator --product "$p" --workspace "$name" >/dev/null \
      || { c_warn "orchestrator $alias did not start"; continue; }
    _wslife_say "orchestrator $alias" "started ($mode via $src)"
  done

  # THE LEADS (products[].lead: true), beside the product agents `up` starts
  # (ws_lead_wanted: the steward keeps the same ones up). A live agent in a
  # lead's directory IS that lead, named or not, as for an orchestrator.
  for p in $(ws_product_names "$wsdir"); do
    ws_lead_wanted "$wsdir" "$p" || continue
    alias="$(_run_agent_name "$p-lead")"
    dir="$(ws_lead_dir "$wsdir" "$p")"
    occupant="$(_run_live_agent_in_cwd "$dir")"
    if [ -n "$occupant" ]; then
      IFS=$'\t' read -r oname opane _ <<< "$occupant"
      if [ "$oname" = "$alias" ]; then
        _wslife_say "lead $alias" "already live ($opane)"
      elif [[ "$opane" == rex/* ]]; then
        _wslife_say "lead $alias" "live in Rex as $oname ($opane); restart it to change its identity"
      elif [ "$dry" -eq 1 ]; then
        _wslife_say "lead $alias" "would rename ${oname/#-/<unnamed>} in $opane"
      else
        herdr agent rename "$opane" "$alias" >/dev/null 2>&1 \
          || { c_warn "could not rename $opane to $alias"; continue; }
        _wslife_say "lead $alias" "renamed from ${oname/#-/<unnamed>} ($opane)"
      fi
      continue
    fi
    if [ "$dry" -eq 1 ]; then
      _wslife_say "lead $alias" "would start (lead: true, cwd $dir)"
      continue
    fi
    cmd_run lead --product "$p" --workspace "$name" >/dev/null \
      || { c_warn "lead $alias did not start"; continue; }
    _wslife_say "lead $alias" "started"
  done
}

# ------------------------------------------------------------------- down
cmd_ws_down() { # <name> [--force]
  local name="" force=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --force) force=1; shift ;;
      -*) die "cel ws down: unknown argument '$1'" ;;
      *) name="$1"; shift ;;
    esac
  done
  [ -n "$name" ] || die_err "cel ws down: a workspace name is required - type cel ws down <name> ('cel ws list' shows the names)"
  local wsdir; wsdir="$(registry_require "$name")" || return 1
  have herdr || die "cel ws down: herdr is not on PATH"
  have jq    || die "cel ws down: jq is not on PATH"

  # NAME THE WORK AT RISK. Closing a pane does not destroy a worktree, but it
  # takes away the agent that was about to push it.
  local held
  held="$(_wslife_held_work "$wsdir")"
  if [ -n "$held" ] && [ "$force" -eq 0 ]; then
    die "cel ws down: $name still has work that is neither pushed nor landed:
$held
  Closing the panes strands it. Land it, push it, or say you mean it:
    cel ws down $name --force
  (nothing here removes a worktree)"
  elif [ -n "$held" ]; then
    c_warn "cel ws down --force over unlanded work:
$held"
  fi

  # Rex sessions are not children of Herdr workspaces. Close only live records
  # created for this exact workspace, never somebody's similarly named session
  # or the box-wide core (which may have been launched from this directory).
  local rex agents pane agent
  rex="$(rex_agent_list)" || die "cel ws down: Rex discovery unavailable - nothing closed"
  agents="$(printf '%s' "$rex" | jq -ce --arg ws "$wsdir" '
    .result.agents | if type != "array" then error("invalid Rex roster") else
      [.[] | select(.backend == "rex" and .workspace == $ws)
       | select(.role | IN("orchestrator", "solo", "lane", "lead", "reviewer", "worker"))]
      | if all(.[]; (.pane_id | type == "string" and startswith("rex/"))
                     and (.name | type == "string" and length > 0))
        then . else error("invalid Rex identity") end end')" \
    || die "cel ws down: Rex identities unreadable - nothing closed"
  while IFS=$'\t' read -r pane agent; do
    [ -n "$pane" ] || continue
    rex_agent_stop "$pane" \
      || { c_warn "could not stop Rex agent $agent ($pane) - workspace teardown incomplete"; return 1; }
    _wslife_say "agent $agent" "closed ($pane)"
  done < <(printf '%s' "$agents" | jq -r '.[] | [.pane_id, .name] | @tsv')
  # Down means down: none of this workspace's agents is resumed after it.
  local owed
  owed="$(rex_owed_names_in "$wsdir")"
  if [ -n "$owed" ]; then
    # shellcheck disable=SC2086 # names are [A-Za-z0-9._-]
    if rex_owed_cancel $owed; then _wslife_say "owed resumes" "cancelled ($(printf '%s' "$owed" | tr '\n' ' ' | sed 's/ $//'))"
    else c_warn "could not cancel the owed resumes of $(printf '%s' "$owed" | tr '\n' ' ')- a steward pass holds the Rex generation lock; cel agent owed --drop <name>"; fi
  fi

  local list p alias id closed=0
  list="$(_wslife_ws_json)"
  # The agents go with their panes: herdr closes a workspace by closing the
  # panes in it, and an orchestrator is a process in a pane.
  for p in $(ws_product_names "$wsdir"); do
    alias="$(_run_agent_name "$p-orch")"
    id="$(_wslife_ws_id "$list" "$p/orch")"
    [ -n "$id" ] || { _wslife_say "orchestrator $alias" "not open"; continue; }
    herdr workspace close "$id" >/dev/null 2>&1 \
      || { c_warn "could not close $id ($alias)"; continue; }
    _wslife_say "orchestrator $alias" "closed ($id)"
    closed=$((closed + 1))
  done
  # A product's lead has a herdr workspace of its own (`<product>/lead`).
  for p in $(ws_product_names "$wsdir"); do
    id="$(_wslife_ws_id "$list" "$p/lead")"
    [ -n "$id" ] || continue
    alias="$(_run_agent_name "$p-lead")"
    herdr workspace close "$id" >/dev/null 2>&1 \
      || { c_warn "could not close $id ($alias)"; continue; }
    _wslife_say "lead $alias" "closed ($id)"
    closed=$((closed + 1))
  done
  id="$(_wslife_ws_id "$list" "$(_wslife_label "$name")")"
  if [ -n "$id" ]; then
    herdr workspace close "$id" >/dev/null 2>&1 \
      || die "cel ws down: could not close the herdr workspace $id"
    _wslife_say "workspace $name" "closed ($id)"
  else
    _wslife_say "workspace $name" "not open"
  fi
  return 0
}

# ------------------------------------------------------------------ reset
# Down then up, with the same refusals: a reset that skipped the unlanded
# check would be the destructive path with a friendlier name.
cmd_ws_reset() { # <name> [--force]
  local name="" force=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --force) force=(--force); shift ;;
      -*) die "cel ws reset: unknown argument '$1'" ;;
      *) name="$1"; shift ;;
    esac
  done
  [ -n "$name" ] || die_err "cel ws reset: a workspace name is required - type cel ws reset <name> ('cel ws list' shows the names)"
  cmd_ws_down "$name" "${force[@]}" || return $?
  cmd_ws_up "$name"
}

# ----------------------------------------------------------------- status
# `up --dry-run` in table form, and the two are one computation on purpose: a
# status that disagreed with what `up` would do is worse than no status.
_wslife_members() { # <wsdir> <name> -> kind\tname\tdeclared\tlive\taction\tsource
  local wsdir="$1" name="$2" list ws_id labels
  list="$(_wslife_ws_json)"
  ws_id="$(_wslife_ws_id "$list" "$(_wslife_label "$name")")"
  printf 'workspace\t%s\tyes\t%s\t%s\t-\n' "$name" \
    "$([ -n "$ws_id" ] && printf yes || printf no)" \
    "$([ -n "$ws_id" ] && printf '-' || printf 'would create')"

  labels="$(_wslife_tab_labels "$ws_id")"
  local pane_label pane_cwd pane_cmd live
  while IFS=$'\t' read -r pane_label pane_cwd pane_cmd; do
    [ -n "$pane_label" ] || continue
    if printf '%s\n' "$labels" | grep -qxF "$pane_label"; then live=yes; else live=no; fi
    printf 'pane\t%s\tyes\t%s\t%s\t-\n' "$pane_label" "$live" \
      "$([ "$live" = yes ] && printf '-' || printf 'would open')"
  done < <(ws_layout_panes "$wsdir")

  local p alias dir occupant oname
  for p in $(ws_product_names "$wsdir"); do
    alias="$(_run_agent_name "$p-orch")"
    dir="$(ws_product_dir "$wsdir" "$p")"
    # ONE RESOLVER (ws_orchestrator_mode), so `status` and the steward cannot
    # disagree about the mode, and it says where the answer came from.
    local declared source
    IFS=$'\t' read -r declared source <<< "$(ws_orchestrator_mode "$wsdir" "$p")"
    occupant="$(_run_live_agent_in_cwd "$dir")"
    oname=""; [ -z "$occupant" ] || IFS=$'\t' read -r oname _ <<< "$occupant"
    if [ -z "$occupant" ]; then
      live=no
    elif [ "$oname" = "$alias" ]; then
      live=yes
    else
      live=unnamed
    fi
    # A rename is offered whatever the switch says (see cmd_ws_up); only the
    # START belongs to `auto`.
    local action='-'
    case "$live" in
      unnamed) action='would rename' ;;
      no) if [ "$declared" = auto ]; then
            if ws_product_home_check "$wsdir" "$p" >/dev/null; then action='would start'
            else action="runs on $(ws_product_home "$wsdir" "$p")'s login"; fi
          fi ;;
    esac
    printf 'orchestrator\t%s\t%s\t%s\t%s\t%s\n' "$alias" "$declared" "$live" "$action" "$source"
  done
}

cmd_ws_status() { # [<name>] [--json]
  local name="" json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      -*) die "cel ws status: unknown argument '$1'" ;;
      *) name="$1"; shift ;;
    esac
  done
  have jq || die "cel ws status: jq is not on PATH"
  local names; if [ -n "$name" ]; then names="$name"; else names="$(registry_names)"; fi

  local n wsdir rows kind mname declared live action source blocks=""
  for n in $names; do
    wsdir="$(registry_require "$n")" || return 1
    rows="$(_wslife_members "$wsdir" "$n")"
    if [ "$json" -eq 1 ]; then
      blocks="$blocks$(printf '%s\n' "$rows" | jq -R -s --arg name "$n" \
        'split("\n") | map(select(length > 0) | split("\t"))
         | map({kind: .[0], name: .[1], declared: .[2], live: .[3], action: .[4], source: .[5]})
         | {name: $name, members: .}')
"
      continue
    fi
    printf '%s\n' "$n"
    while IFS=$'\t' read -r kind mname declared live action source; do
      [ -n "$kind" ] || continue
      # The SOURCE rides beside the mode, in the same column, so the reader
      # sees which file declared it.
      local shown="$declared"
      [ "$source" = '-' ] || shown="$declared via $source"
      printf '  %-12s %-22s declared %-18s live %-8s %s\n' \
        "$kind" "$mname" "$shown" "$live" \
        "$([ "$action" = '-' ] && printf '' || printf '(%s)' "$action")"
    done <<< "$rows"
  done
  [ "$json" -eq 0 ] || printf '%s' "$blocks" | jq -sc '{workspaces: .}'
  return 0
}

# ------------------------------------------------------- the doctor's line
# A nameless agent is a FAULT, not an absence, and the fault has a cure that
# fits on one line. Silent when there is nothing to say: a doctor that prints
# a paragraph about every healthy workspace is a doctor people stop reading.
wslife_doctor_lines() {
  have herdr && have jq || return 0
  local n wsdir p dir occupant oname
  for n in $(registry_names); do
    wsdir="$(registry_path "$n")"
    [ -f "$wsdir/workspace.yaml" ] || continue
    for p in $(ws_product_names "$wsdir" 2>/dev/null); do
      dir="$(ws_product_dir "$wsdir" "$p")"
      occupant="$(_run_live_agent_in_cwd "$dir")"
      [ -n "$occupant" ] || continue
      IFS=$'\t' read -r oname _ <<< "$occupant"
      [ "$oname" = "-" ] || continue
      printf '%s: an agent is running in %s with no herdr name - cel ws up %s renames it\n' \
        "$n" "${dir#"$wsdir"/}" "$n"
    done
  done
}
