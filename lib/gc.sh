# shellcheck shell=bash
# cel gc reclaims only positively identified, settled worktrees and panes.
# A closed PR, a missing pane, or elapsed process lifetime is not proof that
# work is disposable. Unknown discovery, process, or Git state always keeps it.
[ -n "${_CEL_GC:-}" ] && return 0
_CEL_GC=1
# shellcheck source=lib/common.sh
. "${BASH_SOURCE[0]%/*}/common.sh"
# shellcheck source=lib/registry.sh
. "${BASH_SOURCE[0]%/*}/registry.sh"
# shellcheck source=lib/solo.sh
. "${BASH_SOURCE[0]%/*}/solo.sh"   # solo_review_get: the recorded reviewer verdicts
# shellcheck source=lib/manifest.sh
. "${BASH_SOURCE[0]%/*}/manifest.sh"
# shellcheck source=lib/orphans.sh
. "${BASH_SOURCE[0]%/*}/orphans.sh"   # cel gc --orphans
# shellcheck source=lib/box.sh
. "${BASH_SOURCE[0]%/*}/box.sh"   # cel gc --box
# shellcheck source=lib/run.sh
. "${BASH_SOURCE[0]%/*}/run.sh"   # the reviewer registry cel agent start writes
# shellcheck source=lib/memory.sh
. "${BASH_SOURCE[0]%/*}/memory.sh"   # what an idle agent was holding

# WHOSE ACCOUNT ASKS ABOUT A CHECKOUT. ws_of_checkout names the
# workspace a worktree belongs to, and a workspace with `github.user` must be asked about
# as that account; a clone outside every workspace (repos/<r> a symlink to it)
# is the registering workspace's (_gc_clone_wsdir), and a clone two
# workspaces with different accounts register is nobody's: the call fails. A declared account that is not logged in makes the call
# fail, which every caller here already reads as UNKNOWN: kept, never closed.
# Without a workspace it is plain gh - the box's (cel_gh_bin), never one the
# caller's PATH offers.
_gc_gh() { # <dir> <gh args...> - run in <dir>, as its workspace's account
  local d="$1" w bin; shift
  w="$(_gc_gh_ws "$d")" || return 1
  if [ -n "$w" ]; then (cd "$d" && ws_gh "$w" "$@"); return; fi
  bin="$(cel_gh_bin)" || return 1
  (cd "$d" && cel_gh_run "$bin" "$@")
}

# The workspace _gc_gh asks about <dir> as: "" when none; fails when two
# workspaces with different accounts register its clone.
_gc_gh_ws() { # <dir> -> wsdir
  local w rc=0
  if w="$(ws_of_checkout "$1")"; then printf '%s' "$w"; return 0; fi
  w="$(_gc_clone_wsdir "$1")" || rc=$?
  [ "$rc" -ne 2 ] || return 1
  [ "$rc" -ne 0 ] || printf '%s' "$w"
  return 0
}

# The workspace that registers the clone <dir> is a checkout of, by the real
# path of its repos/<r>. _GC_CLONES is the sweep's one reading of them. 2:
# registered by workspaces declaring different GitHub accounts.
_gc_clone_wsdir() { # <dir> -> wsdir, or fail (1 none, 2 ambiguous)
  local c real cl ws r hit="" user="" u
  c="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    && real="$(readlink -f -- "$(dirname "$c")" 2>/dev/null)" || return 1
  while IFS=$'\t' read -r cl ws r; do
    [ -n "$cl" ] && [ "$cl" = "$real" ] || continue
    u="$(ws_github_user "$ws" 2>/dev/null)" || return 2
    if [ -z "$hit" ]; then hit="$ws" user="$u"
    elif [ "$u" != "$user" ]; then return 2; fi
  done <<< "${_GC_CLONES-$(_gc_rc_clones)}"
  [ -n "$hit" ] || return 1
  printf '%s' "$hit"
}

# SAMBA'S EXPORTS. smbd forks one server per client that runs as the
# connecting user, so a Samba share served to the owner is an own-uid process
# whose cwd and fd table cannot be read - and it can hold files open anywhere
# under the shares it exports. `cel gc` (rust/crates/cel-gc/src/procs.rs)
# lets such an smbd occupy every exported path, and nothing else; when the
# exports cannot be named it keeps everything. The readers below name them
# (gc_bridge_samba_shares).
_gc_testparm() { have testparm || return 1; timeout 20 testparm -s 2>/dev/null; }
_gc_smb_conf() { printf /etc/samba/smb.conf; }
# smb.conf with continuation lines joined and every `include` inlined where it
# stands, as Samba reads it; fails on a file it cannot read, an include it
# cannot name (relative, or with a per-connection %-macro), or a
# `config file` that moves the configuration elsewhere.
_gc_smb_conf_text() { # <file> [depth]
  local f="$1" n="${2:-0}" text line key val
  [ "$n" -lt 8 ] && [ -f "$f" ] && [ -r "$f" ] || return 1
  text="$(cat -- "$f" 2>/dev/null)" || return 1
  text="${text//$'\\\n'/}"
  while IFS= read -r line; do
    key=""
    if [[ "$line" == *=* ]]; then key="${line%%=*}"; key="${key//[[:space:]]/}"; key="${key,,}"; fi
    case "$key" in
      include)
        val="${line#*=}"; val="${val#"${val%%[![:space:]]*}"}"; val="${val%"${val##*[![:space:]]}"}"
        case "$val" in /*) ;; *) return 1;; esac
        case "$val" in *%*) return 1;; esac
        _gc_smb_conf_text "$val" $((n + 1)) || return 1 ;;
      configfile) return 1 ;;
      *) printf '%s\n' "$line" ;;
    esac
  done <<< "$text"
}
# Every share's path from smb.conf text (testparm -s or the file itself): a
# share without one takes [global]'s; [homes] without one is this user's
# passwd home (Samba's pw_dir, not $HOME). A header is `[name]` with anything
# after the `]` ignored, as Samba does. Fails when one cannot be named - none
# at all, relative, a %-macro - or when a line is neither a comment, a header
# nor `key = value`: text it cannot parse may hide a share.
_gc_pw_home() { local e; e="$(getent passwd "$(id -un)" 2>/dev/null)" || return 1; e="$(printf '%s' "$e" | cut -d: -f6)"; [ -n "$e" ] && printf '%s' "$e"; }
_gc_smb_share_paths() { # stdin: smb.conf text -> one path per line
  awk -v home="$(_gc_pw_home)" '
    function flush() {
      if (sec == "" || sec == "global") return
      p = (path != "") ? path : (sec == "homes" ? home : gpath)
      if (p == "" || p !~ /^\// || p ~ /%/) bad = 1; else print p
    }
    { sub(/^[ \t]+/, ""); sub(/[ \t\r]+$/, "") }
    /^[#;]/ || $0 == "" { next }
    /^\[[^]]*\]/ { flush(); sec = tolower(substr($0, 2, index($0, "]") - 2)); gsub(/^[ \t]+|[ \t]+$/, "", sec); path = ""; next }
    index($0, "=") {
      k = tolower(substr($0, 1, index($0, "=") - 1)); gsub(/[ \t]/, "", k)
      v = substr($0, index($0, "=") + 1); gsub(/^[ \t]+|[ \t]+$/, "", v)
      if (k == "path" || k == "directory") { if (sec == "global") gpath = v; else path = v }
      next
    }
    { bad = 1 }
    END { flush(); exit bad }'
}
# A [global] parameter: testparm's answer when it runs (defaults included),
# else the value in <text>, else <default>.
_gc_testparm_param() { have testparm || return 1; timeout 20 testparm -s --parameter-name="$1" 2>/dev/null; }
_gc_smb_param() { # <name> <text> <default>
  local v
  if v="$(_gc_testparm_param "$1")" && [ -n "$v" ]; then printf '%s' "$v"; return 0; fi
  v="$(printf '%s\n' "$2" | awk -v want="$(printf '%s' "$1" | tr -d ' \t' | tr '[:upper:]' '[:lower:]')" '
    { sub(/^[ \t]+/, ""); sub(/[ \t\r]+$/, "") }
    /^\[[^]]*\]/ { s = tolower(substr($0, 2, index($0, "]") - 2)); gsub(/^[ \t]+|[ \t]+$/, "", s); g = (s == "global"); next }
    g && index($0, "=") { k = tolower(substr($0, 1, index($0, "=") - 1)); gsub(/[ \t]/, "", k)
      if (k == want) { v = substr($0, index($0, "=") + 1); gsub(/^[ \t]+|[ \t]+$/, "", v); out = v } }
    END { if (out != "") print out }')"
  printf '%s' "${v:-$3}"
}
# `net usershare` exports live outside smb.conf: one file per share under
# `usershare path`, a `path=` line in each. With usershares disabled
# (`usershare max shares` 0, the default) there are none. Enabled, every
# file must be read and name one absolute path, and the directory must be
# listable; anything less fails.
_gc_usershare_paths() { # <smb.conf text> -> one path per line
  local max dir f p n line
  max="$(_gc_smb_param 'usershare max shares' "$1" 0)"
  [[ "$max" =~ ^[0-9]+$ ]] || return 1
  dir="$(_gc_smb_param 'usershare path' "$1" /var/lib/samba/usershares)"
  [ -d "$dir" ] || return 0
  if ! [ -r "$dir" ] || ! [ -x "$dir" ]; then [ "$max" -eq 0 ] && return 0; return 1; fi
  for f in "$dir"/* "$dir"/.[!.]*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    [ -f "$f" ] && [ -r "$f" ] || return 1
    n=0 p=""
    while IFS= read -r line; do
      case "$line" in path=*) p="${line#path=}"; n=$((n + 1)) ;; esac
    done < "$f" || true
    [ "$n" -eq 1 ] || return 1
    case "$p" in /*) ;; *) return 1 ;; esac
    case "$p" in *%*) return 1 ;; esac
    printf '%s\n' "$p"
  done
}
# The exported directories, symlinks resolved, into _GC_SMB_SHARES (one per
# line); fails when they cannot be determined. Read once per run - except by
# the live check right before a removal, which reads them afresh.
_GC_SMB_STATE="" _GC_SMB_SHARES=""
_gc_samba_shares() {
  case "$_GC_SMB_STATE" in ok) return 0;; unknown) return 1;; esac
  local text raw us p r out=""
  _GC_SMB_STATE=unknown
  if text="$(_gc_testparm)" && [ -n "$text" ]; then :
  else text="$(_gc_smb_conf_text "$(_gc_smb_conf)")" || return 1; fi
  raw="$(printf '%s\n' "$text" | _gc_smb_share_paths)" || return 1
  us="$(_gc_usershare_paths "$text")" || return 1
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    r="$(readlink -f -- "$p" 2>/dev/null)" && [ -n "$r" ] || r="$p"
    [ "$r" = / ] || r="${r%/}"
    out="$out$r"$'\n'
  done <<< "$raw"$'\n'"$us"
  _GC_SMB_SHARES="$out" _GC_SMB_STATE=ok
}
_gc_pid_exists() { [ -d "/proc/$1" ]; }

# The variables `cel agent start` puts in every agent's environment (lib/run.sh).
# /proc/<pid>/environ is fixed at exec, so they survive a runtime that
# rewrites its own argv - which is the whole reason they exist: pi sets
# process.title, so a live pi agent's cmdline is `pi` plus padding and the
# role path the argv scan below looks for is never in it.

# A readable-looking /proc/<pid>/environ can still refuse to open - a setuid
# process, or one that exited between the check and the read. Failing quietly
# is right; printing "Permission denied" over every GC summary is not.
_gc_environ_lines() { # <pid> -> NUL-separated environ on stdout, or fail
  { cat "/proc/$1/environ"; } 2>/dev/null
}

_gc_env_role() { # <pid> <registry-names> -> role file path, or fail
  local pid="$1" names="$2" item role="" wsvar="" ws wsdir
  while IFS= read -r -d '' item; do
    case "$item" in
      CEL_ROLE_FILE=*) role="${item#*=}";;
      CEL_WORKSPACE=*) wsvar="${item#*=}";;
    esac
  done < <(_gc_environ_lines "$pid")
  [ -n "$role" ] && [ -n "$wsvar" ] || return 1
  # An orchestrator pane is identified and deliberately NOT removable, exactly
  # as its argv form has always been.
  while IFS= read -r ws; do
    [ -n "$ws" ] || continue
    wsdir="$(registry_path "$ws")" || return 1
    [ "$wsdir" = "$wsvar" ] || continue
    case "$role" in
      "$wsdir/.cel/role-reviewer.md")
        [ -f "$role" ] || return 1
        printf '%s' "$role"; return 0 ;;
    esac
    return 1
  done <<< "$names"
  return 1
}

# --- foreground group ownership --------------------------------------------
# A verified root may carry helpers it launched (e.g. Claude's Hindsight MCP
# server, a direct child in the same foreground group). The root is still
# proven by the exact checks in _gc_process_identity (pid, birth, pane, role,
# session, comm); every OTHER foreground process must be a declared
# helper (agents.yaml `owned_children`) that is
#   - exactly the declared path under $HOME (no suffix trust),
#   - a DIRECT child of the verified root pid (a grandchild is not owned),
#   - born after the root (its start tick is not earlier),
#   - in the same herdr pane (HERDR_PANE_ID inherited),
#   - exactly `<argv0 basename> <argv[1] ending in the declared suffix>`.
# Anything else - a preview server, a test run, a tool child, an unreadable
# process - is a veto. Never "any child".
_gc_ppid_of() { # <pid> -> parent pid
  local line; line="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1
  local -a f; read -r -a f <<< "${line##*) }"
  [[ "${f[1]:-}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${f[1]}"
}
_gc_start_of() { # <pid> -> start tick
  local line; line="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1
  local -a f; read -r -a f <<< "${line##*) }"
  [[ "${f[19]:-}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${f[19]}"
}
# The root of a pane's foreground group: the one member whose parent is not
# another member. More than one such member (two unrelated groups' worth of
# processes) is no root at all.
_gc_fg_root() { # <process-info json> -> root pid
  local info="$1" pids pid par root="" member
  pids="$(printf '%s' "$info" | jq -er '[.result.process_info.foreground_processes[]?.pid | select(type == "number")] | if length > 0 then join(" ") else empty end')" || return 1
  for pid in $pids; do
    par="$(_gc_ppid_of "$pid")" || return 1
    member=0
    case " $pids " in *" $par "*) member=1 ;; esac
    [ "$member" -eq 1 ] && continue
    [ -z "$root" ] || return 1
    root="$pid"
  done
  [ -n "$root" ] || return 1
  printf '%s' "$root"
}
_gc_fg_helpers_owned() { # <root-pid> <runtime> <process-info json> <pane>
  local root="$1" rt="$2" info="$3" pane="$4" pids pid par rstart cstart item envpane matched comm_ argv0 suffix
  local -a args
  pids="$(printf '%s' "$info" | jq -er '[.result.process_info.foreground_processes[]?.pid] | map(tostring) | join(" ")')" || return 1
  rstart="$(_gc_start_of "$root")" || return 1
  for pid in $pids; do
    [ "$pid" != "$root" ] || continue
    par="$(_gc_ppid_of "$pid")" || return 1
    [ "$par" = "$root" ] || return 1
    cstart="$(_gc_start_of "$pid")" || return 1
    [ "$cstart" -ge "$rstart" ] || return 1
    envpane=""
    while IFS= read -r -d '' item; do
      case "$item" in HERDR_PANE_ID=*) envpane="${item#*=}";; esac
    done < <(_gc_environ_lines "$pid")
    [ "$envpane" = "$pane" ] || return 1
    args=(); mapfile -d '' -t args < "/proc/$pid/cmdline" 2>/dev/null || return 1
    [ "${#args[@]}" -eq 2 ] || return 1
    matched=0
    while IFS=$'\t' read -r argv0 suffix; do
      [ -n "$argv0" ] && [ -n "$suffix" ] || continue
      [ "${args[0]##*/}" = "$argv0" ] || continue
      # EXACT PROVENANCE, not a suffix: the declared path anchored at this
      # user's home (or its realpath). `node /tmp/.hindsight/.../mcp-server.js`
      # ends with the same suffix and is some other program.
      if [ "${args[1]}" = "$HOME$suffix" ] \
         || { [ -e "${args[1]}" ] && [ "$(readlink -f "${args[1]}")" = "$(readlink -f "$HOME$suffix" 2>/dev/null)" ]; }; then
        matched=1; break
      fi
    done < <(agent_owned_children "$rt")
    [ "$matched" -eq 1 ] || return 1
  done
  return 0
}

# Exact binding supported for runtimes launched with a plane role-file flag.
# cwd/comm alone never establishes ownership. Root/orchestrator roles and
# runtimes without that verifiable launch stamp are deliberately retained.
_gc_process_identity() { # <pid> <agents-json> <registry-names>
  local pid="$1" agents="$2" names="$3" pane="" item cwd row rt flag ws wsdir role="" statline start info proof=false
  [ -r "/proc/$pid/environ" ] && [ -r "/proc/$pid/cmdline" ] || return 1
  while IFS= read -r -d '' item; do
    case "$item" in HERDR_PANE_ID=*) pane="${item#*=}";; esac
  done < <(_gc_environ_lines "$pid")
  [ -n "$pane" ] && [[ "$pane" != rex/* ]] || return 1
  cwd="$(readlink "/proc/$pid/cwd" 2>/dev/null)" || return 1
  # An agent_session of null is a herdr-side gap, not evidence that the pid is
  # a stranger: two live omp panes on this box carry one. It disqualifies a
  # process only when nothing else proves whose it is.
  if role="$(_gc_env_role "$pid" "$names")"; then proof=true; else role=""; fi
  row="$(printf '%s' "$agents" | jq -ce --arg p "$pane" --arg d "$cwd" --argjson proof "$proof" '
    [.result.agents[] | select(.pane_id == $p and .cwd == $d and (.backend // "herdr") != "rex")] |
    if length == 1 and (.[0].agent_status | IN("idle", "done")) and
      (.[0].state_change_seq | type == "number") and
      (.[0].terminal_id | type == "string") and
      (.[0].name | type == "string" and length > 0) and
      ((.[0].agent_session.value | type == "string" and length > 0)
       or ($proof and (.[0].agent_session.value == null)))
    then .[0] else empty end')" || return 1
  # The inherited pane id alone could also belong to a descendant. Herdr's
  # current foreground process group must independently bind this exact PID.
  info="$(herdr pane process-info --pane "$pane" 2>/dev/null)" \
    && printf '%s' "$info" | jq -e --arg p "$pane" --argjson pid "$pid" '
      .result.process_info | .pane_id == $p and
      (.shell_pid | type == "number") and .shell_pid != $pid and
      (.foreground_process_group_id | type == "number") and
      (.foreground_processes | type == "array" and length >= 1 and any(.[]; .pid == $pid))' >/dev/null || return 1
  rt="$(printf '%s' "$row" | jq -r .agent)"
  [ "$(cat "/proc/$pid/comm" 2>/dev/null)" = "$rt" ] || return 1
  # The foreground group is this pid ALONE or this pid plus declared helpers
  # that are its own direct children. The pid must also be the group's root.
  [ "$(_gc_fg_root "$info")" = "$pid" ] || return 1
  _gc_fg_helpers_owned "$pid" "$rt" "$info" "$pane" || return 1
  local -a fields=()
  # ONLY when the launcher left no variables: an omp or claude pane started by
  # an older build carries the role path in argv and nothing else, and must
  # keep working until it restarts.
  if [ "$proof" != true ]; then
    [ "$(agent_injection "$rt" strategy)" = append_flag_file ] || return 1
    flag="$(agent_injection "$rt" flag)" || return 1
    [ -n "$flag" ] || return 1
    local -a args=()
    mapfile -d '' -t args < "/proc/$pid/cmdline"
    for item in "${args[@]}"; do
      case "$item" in *role-orchestrator.md*) return 1;; esac
    done
    while IFS= read -r ws; do
      [ -n "$ws" ] || continue
      wsdir="$(registry_path "$ws")" || return 1
      local i
      for ((i=0; i+1<${#args[@]}; i++)); do
        [ "${args[i]}" = "$flag" ] || continue
        case "${args[i+1]}" in
          "$wsdir/.cel/role-reviewer.md") role="${args[i+1]}";;
        esac
      done
    done <<< "$names"
  fi
  [ -n "$role" ] && [ -f "$role" ] || return 1
  statline="$(cat "/proc/$pid/stat" 2>/dev/null)" || return 1
  read -r -a fields <<< "${statline##*) }"
  start="${fields[19]:-}"
  [[ "$start" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$row" | jq -c --arg pid "$pid" --arg start "$start" --arg role "$role" --arg rt "$rt" \
    '{pid:$pid,start:$start,role:$role,runtime:$rt,name:.name,pane:.pane_id,terminal:.terminal_id,session:.agent_session,seq:.state_change_seq,cwd:.cwd}'
}

# Why a kept row was kept, in the order the checks run. One number for every
# kept worktree meant a GC that could identify NOTHING printed the same line
# as one with nothing to do - which is how the pi blindness above went
# unnoticed for weeks.
_GC_KEPT_REASONS=(owner "follow-main owned" claimed busy symlink live unlanded detached open-pr no-pr unidentified refused stale parent-missing stubborn)

_gc_keep_reset() {
  unset GC_KEPT GC_UNIDENTIFIED GC_OUTCOME
  declare -gA GC_KEPT=() GC_OUTCOME=()
  declare -ga GC_UNIDENTIFIED=()
}

_gc_keep() { # <reason> [dir]
  local r="$1" d="${2:-}"
  [ -n "${GC_KEPT[*]+set}" ] || _gc_keep_reset
  GC_KEPT["$r"]=$(( ${GC_KEPT["$r"]:-0} + 1 ))
  if [ "$r" = unidentified ] && [ -n "$d" ]; then GC_UNIDENTIFIED+=("$d"); fi
  # What became of each worktree, for the per-repo lines (_gc_repo_report).
  [ -z "${gc_row:-}" ] || GC_OUTCOME["$gc_row"]="$r"
  kept=$(( ${kept:-0} + 1 ))
  # A dry run says why, row by row: a bare total says nothing about which
  # worker is holding what.
  if [ "${dry:-0}" -eq 1 ] && [ -n "${cwd:-}" ]; then printf '  kept %s: %s\n' "$cwd" "$r"; fi
  return 0
}

_gc_kept_line() { # <summary|doctor>
  local r n parts=() out=""
  case "$1" in
    summary)
      for r in "${_GC_KEPT_REASONS[@]}"; do
        n="${GC_KEPT[$r]:-0}"
        [ "$n" -gt 0 ] || continue
        parts+=("$n $r")
      done
      [ "${#parts[@]}" -gt 0 ] || return 0
      printf -v out '%s, ' "${parts[@]}"
      printf ' (%s)' "${out%, }"
      ;;
    doctor)
      n="${GC_KEPT[unidentified]:-0}"
      [ "$n" -gt 0 ] || return 0
      printf 'gc: %d worktrees unidentified - cel gc --dry-run to see them' "$n"
      ;;
  esac
  return 0
}

# cel doctor reports the LAST sweep's blindness rather than running its own:
# a doctor that swept would take the registry lock every time anyone ran it.
_gc_kept_state() { printf '%s' "${CEL_GC_KEPT_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-kept.json}"; }

gc_doctor_line() { # the one line cel doctor prints, from the same renderer
  local f r n
  f="$(_gc_kept_state)"
  _gc_keep_reset
  [ -r "$f" ] || return 0
  for r in "${_GC_KEPT_REASONS[@]}"; do
    n="$(jq -r --arg k "$r" '.[$k] // 0 | tostring' "$f" 2>/dev/null)" || return 0
    [[ "$n" =~ ^[0-9]+$ ]] && GC_KEPT["$r"]="$n"
  done
  _gc_kept_line doctor
}

# The last sweep's line per repo, as gc printed it, for cel doctor: how many
# worktrees each registered clone has, what went and why the rest stayed.
gc_doctor_repo_lines() {
  local f at now obj when
  f="$(_gc_kept_state)"
  [ -r "$f" ] || return 0
  at="$(jq -r '.at // empty | numbers | floor | tostring' "$f" 2>/dev/null)" || return 0
  [[ "$at" =~ ^[0-9]+$ ]] || return 0
  now="$(date +%s)"
  when="last gc sweep $(( (now - at) / 60 ))m ago"
  jq -e '.dry == true' "$f" >/dev/null 2>&1 && when="$when, a dry run"
  while IFS= read -r obj; do
    [ -n "$obj" ] && printf '%s: %s\n' "$when" "$(_gc_repo_render "$obj")"
  done < <(jq -c '.repos // [] | .[]? | objects' "$f" 2>/dev/null)
  return 0
}

# A zombie still has a /proc directory until its launcher waits for it, so
# "the directory exists" is not "still running". X (dead) is the same. But a
# thread-group leader that called pthread_exit is Z while its other threads
# run: a Z pid with any task that is not Z/X is live.
_gc_state_of() { # <pid> -> one-letter state from /proc/<pid>/stat, or fail
  local line state
  line="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1
  state="${line##*) }"; printf '%s' "${state%% *}"
}
_gc_task_states() { # <pid> -> one state letter per thread, one per line
  local f line
  for f in /proc/"$1"/task/*/stat; do
    line="$(cat "$f" 2>/dev/null)" || continue
    line="${line##*) }"; printf '%s\n' "${line%% *}"
  done
}
# 0 running, 1 gone, zombie or dead. A pid that still exists but whose state
# cannot be read counts as running (fail closed): the unreadable-cwd rule then
# keeps everything, and a reap wait runs out its grace and reports it kept.
_gc_alive() { # <pid>
  local state t
  if ! state="$(_gc_state_of "$1")"; then
    _gc_pid_exists "$1" && return 0
    return 1
  fi
  case "$state" in
    X) return 1 ;;
    Z) for t in $(_gc_task_states "$1"); do
         case "$t" in Z|X) ;; *) return 0 ;; esac
       done
       return 1 ;;
  esac
}

# pi IGNORES SIGTERM, so the old single TERM reported a reap that never
# happened. A runtime declaring `signal: int` in agents.yaml gets SIGINT
# first, then CEL_GC_GRACE seconds, then TERM, then it is reported and kept.
# GC never sends -9: a worker holding an unfinished commit is worth more than
# a tidy process list.
_gc_reap_signal() { # <pid> <runtime> -> 0 exited, 1 still alive
  local pid="$1" rt="$2" grace="${CEL_GC_GRACE:-10}" i
  if [ "$(agent_get "$rt" signal)" != int ]; then
    kill -TERM "$pid" 2>/dev/null
    return
  fi
  kill -INT "$pid" 2>/dev/null || return 1
  for ((i=0; i<grace*10; i++)); do _gc_alive "$pid" || return 0; sleep 0.1; done
  kill -TERM "$pid" 2>/dev/null || return 1
  for ((i=0; i<grace*10; i++)); do _gc_alive "$pid" || return 0; sleep 0.1; done
  return 1
}

_gc_agents_removable() { # <agents-json> <dir> <registry-names>
  local agents="$1" rows row pane info pid
  rows="$(printf '%s' "$agents" | jq -ce --arg d "$2" '
    .result.agents | if type == "array" and all(.[];
      (.cwd | type == "string" and length > 0) and (.pane_id | type == "string" and length > 0))
    then [.[] | select(.cwd == $d or (.cwd | startswith($d + "/")))]
    else error("invalid agent roster") end')" || return 1
  while IFS= read -r row; do
    # Presence is a veto until Rex has a backend-specific retirement proof.
    printf '%s' "$row" | jq -e '.backend == "rex" or (.pane_id | startswith("rex/"))' >/dev/null && return 1
    pane="$(printf '%s' "$row" | jq -r .pane_id)"
    info="$(lock_spawn "${lock_fd:-} ${fd:-}" herdr pane process-info --pane "$pane" 2>/dev/null)" \
      && pid="$(_gc_fg_root "$info")" \
      && _gc_process_identity "$pid" "$agents" "$3" >/dev/null || return 1
  done < <(printf '%s' "$rows" | jq -c '.[]')
  return 0
}

_gc_reap() { # <hours> <dry> <agents-json> <registry-names>; sets reaped
  local hours="$1" dry="$2" agents="$3" names="$4"
  local file="${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-idle.json" fd previous='{}' next='{}' tmp="" boot now ignored pids pid identity key since fresh current identities='[]'
  boot="$(cat /proc/sys/kernel/random/boot_id)" && read -r now ignored < /proc/uptime || return 0
  now="${now%%.*}"
  [[ "$now" =~ ^[0-9]+$ ]] || return 0
  if [ "$dry" -eq 0 ]; then
    mkdir -p "$(dirname "$file")" || return 0
    # Held on an inherited descriptor, so every spawn below goes through
    # lock_spawn: a child that outlives this sweep would hold the lock with
    # it (see lib/registry.sh).
    exec {fd}>"$file.lock" && flock -n "$fd" || return 0
  fi
  if [ -e "$file" ]; then
    previous="$(jq -ce --arg boot "$boot" 'if .boot == $boot and (.idle | type == "object") then .idle else {} end' "$file" 2>/dev/null)" || previous='{}'
  fi
  pids="$(pgrep -u "$(id -u)" 2>/dev/null)" || return 0
  for pid in $pids; do
    identity="$(_gc_process_identity "$pid" "$agents" "$names")" || continue
    identities="$(printf '%s' "$identities" | jq --argjson item "$identity" '. + [$item]')"
  done
  while IFS= read -r identity; do
    pid="$(printf '%s' "$identity" | jq -r .pid)"
    key="$identity"
    since="$(printf '%s' "$previous" | jq -r --arg k "$key" '.[$k] // empty')"
    [[ "$since" =~ ^[0-9]+$ ]] && [ "$since" -le "$now" ] || since="$now"
    if [ $((now - since)) -ge $((hours * 3600)) ]; then
      fresh="$(lock_spawn "${fd:-} ${lock_fd:-}" cel_agent_list 2>/dev/null)" || continue
      current="$(_gc_process_identity "$pid" "$fresh" "$names")" || continue
      [ "$identity" = "$current" ] || continue
      if [ "$dry" -eq 1 ]; then
        c_ok "would reap idle plane pid $pid after $((now-since)) observed idle seconds"
      elif _gc_reap_signal "$pid" "$(printf '%s' "$identity" | jq -r .runtime)"; then
        c_ok "reaped idle plane pid $pid after $((now-since)) observed idle seconds"
      else
        c_warn "idle plane pid $pid did not exit - kept"
        _gc_keep stubborn
        continue
      fi
      reaped=$((reaped+1))
    else
      next="$(printf '%s' "$next" | jq --arg k "$key" --argjson n "$since" '.[$k] = $n')"
    fi
  done < <(printf '%s' "$identities" | jq -c 'group_by(.pane)[] | select(length == 1) | .[0]')
  # Snapshot only still-eligible identities. Working, resumed, replaced,
  # unobserved, and unknown agents lose their prior idle clocks.
  if [ "$dry" -eq 0 ]; then
    tmp="$(mktemp "$file.tmp.XXXXXX")" || return 0
    if ! printf '%s' "$next" | jq --arg boot "$boot" '{boot:$boot,idle:.}' > "$tmp" \
      || ! mv -f -- "$tmp" "$file"; then rm -f -- "$tmp"; fi
    flock -u "$fd"
    exec {fd}>&-
  fi
  return 0
}

# One PR of a repo a workspace declares, asked of that repo's forge by
# forge_repo's owner/name: gh's own fields for GitHub, the Forgejo answer
# translated into them. Fails on anything else. With `verify`, a GitHub answer
# must also be exactly this PR - its number, and a url ending in
# /<owner>/<name>/pull/<n> (case aside) - as a Forgejo one always must.
_gc_forge_pr_json() { # <wsdir> <repo> <repodir> <pr> <gh fields> [verify] -> PR JSON in gh's words, or fail
  local out desc provider slug
  desc="$(forge_repo "$1" "$2" "$3" 2>/dev/null)" || return 1
  provider="$(printf '%s' "$desc" | jq -r '.provider // empty' 2>/dev/null)"
  slug="$(printf '%s' "$desc" | jq -er '"\(.owner | strings)/\(.repo | strings)"' 2>/dev/null)" || return 1
  case "$provider" in
    forgejo) _gc_reviewer_forgejo_pr "$1" "$2" "$4" "$desc"; return ;;
    github)
      if [ "${6:-}" = verify ]; then
        [[ "$4" =~ ^[1-9][0-9]*$ ]] || return 1
        out="$(ws_gh "$1" pr view "$4" --repo "$slug" --json "$5,number,url" 2>/dev/null)" || return 1
        printf '%s' "$out" | jq -ec --argjson n "$4" --arg tail "/$slug/pull/$4" \
          'select(type == "object" and .number == $n and (.url | type == "string")
             and (.url | ascii_downcase | endswith($tail | ascii_downcase)))' 2>/dev/null
        return
      fi
      out="$(ws_gh "$1" pr view "$4" --repo "$slug" --json "$5" 2>/dev/null)" || return 1 ;;
    *)       return 1 ;;
  esac
  printf '%s' "$out"
}

# A Forgejo repo's PR (forge_pr_view, as the workspace) in the gh words this
# pass reads: {state: MERGED|CLOSED|OPEN, headRefOid, closedAt, mergedAt}.
# The answer must be exactly this PR of this owner/name - its number, and a
# url ending in /<owner>/<name>/pulls/<n> - with a full head; anything else
# fails, which every caller reads as UNKNOWN: kept.
_gc_reviewer_forgejo_pr() { # <wsdir> <repo> <pr> <forge_repo descriptor>
  local out tail
  [[ "$3" =~ ^[1-9][0-9]*$ ]] || return 1
  tail="$(printf '%s' "$4" | jq -er '"/\(.owner | strings)/\(.repo | strings)/pulls/"' 2>/dev/null)$3" || return 1
  out="$(forge_pr_view "$1" "$2" "$3" 2>/dev/null)" || return 1
  printf '%s' "$out" | jq -ec --argjson n "$3" --arg tail "$tail" '
    select(type == "object" and .number == $n and (.state | IN("open", "merged", "closed"))
      and (.head_sha | type == "string" and test("^[a-f0-9]{40}$"))
      and (.url | type == "string" and endswith($tail)))
    | {state: (.state | ascii_upcase), headRefOid: .head_sha, closedAt: (.closed_at // null), mergedAt: (.merged_at // null)}' 2>/dev/null
}

# ONE WRITER OF A GC STATE FILE AT A TIME. `cel gc` and `cel pr land` both
# read-modify-write the same file; each runs its whole look-then-write under
# an exclusive flock on a sidecar `<file>.lock`, and the new contents go to a
# private temp in the same directory renamed over the file, so neither loses
# the other's update nor reads a half-written one. A lock not had within
# CEL_GC_STATE_LOCK_WAIT seconds skips this update: the next attempt redoes it.
# Anything spawned inside closes fd 9 (lib/registry.sh: a child holding the
# descriptor would hold the lock after this process is gone).
_gc_state_locked() { # <file> <cmd...>
  local f="$1"; shift
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  ( flock -w "${CEL_GC_STATE_LOCK_WAIT:-30}" 9 || exit 0; "$@" ) 9>>"$f.lock"
  return 0
}

_gc_state_write() { # <file>; new contents on stdin
  local tmp
  tmp="$(mktemp "$(dirname "$1")/.$(basename "$1").XXXXXX" 2>/dev/null)" || { cat >/dev/null; return 1; }
  if cat > "$tmp" && [ -s "$tmp" ] && mv -f -- "$tmp" "$1"; then return 0; fi
  rm -f -- "$tmp"; return 1
}

# A RETIREMENT THAT KEEPS FAILING IS SAID, ONCE. A Rex reviewer whose
# retirement answers `unknown` - no proof either way: a footer this code
# cannot read, a forge that does not answer, a roster or registry that cannot
# be read, two reviewers where one was expected - is tried again by every
# sweep, and `cel pr land`'s own attempt after its merge is the first try.
# Each is counted here, keyed by pane, reviewer alias and PR (an attempt that
# could not tell which reviewer it was counts under pane and alias `-`). At
# the Nth (CEL_GC_RETIRE_ALERT_ATTEMPTS, default 6) or a day after the first,
# the product agent that owns the repo hears it once, naming the reviewer and
# the reason: a reason that retrying does not clear has nobody else to notice
# it, and the warning each sweep prints goes to a log. Any other answer -
# retired, gone, protected (waiting on something real, which it is retired
# after) - ends the run, and the PR's unidentified count with it.
# A pane id that now carries another reviewer starts afresh: its old entries
# go. Every gc pass also drops the entries of reviewers that are on neither
# the registry nor the roster any more (cel gc's reviewer pass,
# rust/crates/cel-gc/src/reviewers.rs).
_gc_retire_file() { printf '%s' "${CEL_GC_RETIRE_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-reviewer-retire.json}"; }

_gc_retire_note() { _gc_state_locked "$(_gc_retire_file)" _gc_retire_note_locked "$@"; }
_gc_retire_note_locked() { # <wsdir-or-empty> <repo> <pr> <pane> <agent> <status> <reason>
  local f now cur pane="${4:--}" key since attempts reported limit product to=root ws="" when who look
  key="$pane ${5:--} $2#$3"
  f="$(_gc_retire_file)"; now="$(date +%s)"
  cur="$(jq -c 'if type == "object" then . else {} end' "$f" 2>/dev/null)" || cur='{}'
  [ -n "$cur" ] || cur='{}'
  # Another reviewer at this pane id, or an entry from before entries named
  # their reviewer, is not this one's history.
  cur="$(printf '%s' "$cur" | jq -c --arg k "$key" --arg p "$pane" \
    'with_entries(select(.key == $k or ((.value | type) == "object" and (.value.pane | type) == "string" and (.value.pane != $p or $p == "-"))))')" || return 0
  if [ "$6" = protected ]; then
    # Kept for a reason, not a failed attempt: no count, no report - but the
    # reason stays, with when it was first kept for it, for cel doctor
    # (gc_doctor_reviewer_lines). Retired or gone ends it.
    printf '%s' "$cur" | jq --arg k "$key" --arg u "- - $2#$3" --arg p "$pane" --arg a "${5:-}" --arg repo "$2" --arg pr "$3" \
      --arg r "${7:-protected}" --argjson now "$now" \
      '(if .[$k].status == "protected" and .[$k].reason == $r and (.[$k].since | type) == "number" then .[$k].since else $now end) as $s
       | del(.[$u]) | .[$k] = {pane:$p, agent:$a, repo:$repo, pr:$pr, status:"protected", since:$s, reason:$r}' | _gc_state_write "$f"
    return 0
  fi
  if [ "$6" != unknown ]; then
    printf '%s' "$cur" | jq --arg k "$key" --arg u "- - $2#$3" 'del(.[$k], .[$u])' | _gc_state_write "$f"
    return 0
  fi
  # No field is ever empty: read collapses the tabs around an empty one.
  # A protected entry is no earlier failed attempt: a run starts afresh.
  IFS=$'\t' read -r since attempts reported < <(printf '%s' "$cur" | jq -r --arg k "$key" \
    '.[$k] // {} | if .status == "protected" then {} else . end | [(.since // 0 | tostring), (.attempts // 0 | tostring), (.reported // false | tostring)] | @tsv')
  [[ "${since:-}" =~ ^[1-9][0-9]*$ ]] || since="$now"
  [[ "${attempts:-}" =~ ^[0-9]+$ ]] || attempts=0
  [ "${reported:-}" = true ] || reported=false
  attempts=$((attempts + 1))
  limit="${CEL_GC_RETIRE_ALERT_ATTEMPTS:-6}"
  [[ "$limit" =~ ^[1-9][0-9]*$ ]] || limit=6
  if [ "$reported" != true ] && { [ "$attempts" -ge "$limit" ] || [ $((now - since)) -ge 86400 ]; }; then
    if [ -n "$1" ]; then
      ws="$(ws_name "$1" 2>/dev/null)" || ws=""
      product="$(ws_product_of_repo "$1" "$2" 2>/dev/null)" || product=""
      [ -z "$product" ] || to="$(_run_agent_name "$product-orch")"
    fi
    when="$(date -d "@$since" '+%F %H:%M' 2>/dev/null)" || when="$since"
    who="${5:-in pane $pane}" look="look at its pane ($pane)"
    [ "$pane" != - ] || { who="${5:-}"; look="look at the PR's reviewer panes"; }
    cmd_inbox send "$to" "gc: the Rex reviewer${who:+ $who} for $2#$3 could not be retired: $7 - $attempts attempts since $when. \`cel gc\` retries it every tick, but this reason has not cleared on its own: $look, then fix the cause or retire it by hand. Until then it keeps its memory." \
      --from gc ${ws:+--workspace "$ws"} --kind blocked --fp "gc-reviewer-retire-${5:-$pane}-$2-$3" >/dev/null 2>&1 9>&- \
      && reported=true   # a send that failed was not a report; the next attempt retries it
  fi
  printf '%s' "$cur" | jq --arg k "$key" --arg p "$pane" --arg a "${5:-}" --arg repo "$2" --arg pr "$3" --arg r "$7" \
    --argjson s "$since" --argjson n "$attempts" --argjson rep "$reported" \
    '.[$k] = {pane:$p, agent:$a, repo:$repo, pr:$pr, since:$s, attempts:$n, reason:$r, reported:$rep}' | _gc_state_write "$f"
  return 0
}

# cel doctor: every Rex reviewer the last attempt kept as protected, with its
# reason and since when - a reason that never clears is otherwise only a line
# in gc's log. Warning lines; nothing when none.
gc_doctor_reviewer_lines() {
  local f; f="$(_gc_retire_file)"
  [ -r "$f" ] || return 0
  jq -r '.[]? | select(type == "object" and .status == "protected")
    | "Rex reviewer \(.agent // .pane) for \(.repo)#\(.pr) kept since \(.since | strftime("%d %b %H:%M")) UTC: \(.reason) - cel gc retires it once that clears; by hand: cel agent stop reviewer \(.repo)#\(.pr) --dry-run"' \
    "$f" 2>/dev/null || true
}

# Everything this sweep can see, from both directions: the rows `cel agent start`
# recorded, and the reviewer panes on the roster that nobody recorded. A pane
# in both is ONE reviewer - keyed by pane id, so it is never closed or
# counted twice.
_gc_reviewer_candidates() { # <rows> <agents-json> -> one JSON object per line
  local out='[]' repo pr pane agent status rd backend observed ws attributed focus kind
  while IFS=$'\x1f' read -r repo pr pane agent rd backend ws focus kind; do
    [ -n "$repo" ] && [ -n "$pane" ] || continue
    # A recorded pane that is not on the roster has gone by other means.
    # `gone` is a stale row, dropped as bookkeeping rather than closed.
    status="$(printf '%s' "$2" | jq -r --arg p "$pane" \
      '[.result.agents[]? | select(.pane_id == $p)][0].agent_status // "gone"' 2>/dev/null)" || status=unknown
    observed="$(printf '%s' "$2" | jq -r --arg p "$pane" '[.result.agents[]? | select(.pane_id == $p)][0].backend // empty' 2>/dev/null)"
    backend="${observed:-${backend:-herdr}}"
    # A row with no workspace of its own gets the one its live process
    # proves (reviewer_pane_workspace); the write-back records it.
    attributed=false
    if [ -z "$ws" ] && [ "$status" != gone ]; then
      ws="$(reviewer_pane_workspace "$2" "$pane")"
      [ -z "$ws" ] || attributed=true
    fi
    out="$(printf '%s' "$out" | jq -c --arg r "$repo" --arg p "$pr" --arg pane "$pane" \
      --arg a "$agent" --arg s "$status" --arg c "$(_gc_reviewer_cwd "$2" "$pane")" --arg rd "$rd" --arg b "$backend" --arg ws "$ws" \
      --arg f "$focus" --arg k "${kind:-review}" --argjson attributed "$attributed" \
      '. + [{repo:$r, pr:$p, focus:$f, kind:$k, pane:$pane, agent:$a, status:$s, cwd:$c, repodir:$rd, backend:$b, workspace:$ws, recorded:true, attributed:$attributed}]')"
  done < <(printf '%s' "$1" | jq -r "$_REVIEWERS_JQ_SCOPE"'.[] | [.repo, (.pr | tostring), .pane, (.agent // ""), (.repodir // ""), (.backend // "herdr"), (rv_ws // ""), (.focus // ""), (.kind // "review")] | join("\u001f")')
  while IFS=$'\t' read -r repo pr pane agent status backend focus kind; do
    [ -n "$pane" ] || continue
    printf '%s' "$out" | jq -e --arg p "$pane" 'any(.[]; .pane == $p)' >/dev/null 2>&1 && continue
    out="$(printf '%s' "$out" | jq -c --arg r "$repo" --arg p "$pr" --arg pane "$pane" \
      --arg a "$agent" --arg s "$status" --arg c "$(_gc_reviewer_cwd "$2" "$pane")" --arg b "${backend:-herdr}" \
      --arg ws "$(reviewer_pane_workspace "$2" "$pane")" --arg f "$focus" --arg k "${kind:-review}" \
      '. + [{repo:$r, pr:$p, focus:$f, kind:$k, pane:$pane, agent:$a, status:$s, cwd:$c, backend:$b, workspace:$ws, recorded:false}]')"
  done < <(reviewers_discover "$2")
  printf '%s' "$out" | jq -c '.[]'
}

_gc_reviewer_cwd() { # <agents-json> <pane> -> the pane's cwd, or empty
  printf '%s' "$1" | jq -r --arg p "$2" \
    '[.result.agents[]? | select(.pane_id == $p)][0].cwd // ""' 2>/dev/null | { IFS= read -r c || true; pane_cwd "${c:-}"; }
}

# A recorded Rex reviewer whose pane left the roster is gone only when all of
# these are facts: the retirement attempt answered with valid JSON and names
# no retirement proof of ours (prepared/exit debt is settled by replay, never
# dropped), no launch for the alias is unresolved, and the receipt is absent,
# belongs to another pane, or records a PID generation that has exited.
_gc_rex_row_runtime_gone() { # <agent> <pane> <retirement-json>
  local agent="$1" pane="$2" f
  [ -n "$agent" ] || return 1
  printf '%s' "$3" | jq -e 'type == "object" and (has("proof") | not)' >/dev/null 2>&1 || return 1
  f="$(_rex_file "$agent")"
  [ ! -e "$f.pending" ] && [ ! -e "$f.pid" ] && [ ! -L "$f" ] || return 1
  [ -e "$f" ] || return 0
  _rex_receipt_valid "$f" || return 1
  [ "$(jq -r '.pane_id // ""' "$f")" = "$pane" ] || return 0
  ! _rex_live "$f"
}

# An unknown answer before the retirement ran - the roster or registry could
# not be read, two reviewers matched, the one found has no alias, the answer
# was not JSON - is a failed attempt like any other, counted by the same note
# (under whatever pane and alias are known by then), so land's "tells the
# product agent if it keeps failing" holds for every unknown. Uses the
# caller's wsdir, repo, pr, dry, pane and agent.
_gc_retire_target_unknown() { # <reason>
  jq -cn --arg r "$1" '{status:"unknown", reason:$r}'
  [ "$dry" != 0 ] || _gc_retire_note "$wsdir" "$repo" "$pr" "$pane" "$agent" unknown "$1"
}

# A REVIEWER WHOSE RUNTIME HAS ALREADY ENDED - a Rex server restart, a crash -
# cannot be retired: there is nothing left to shut down, and the native proof
# refuses it (runtime_generation_exited, or before that). Its registry row
# would still refuse every relaunch for its PR ("not confirmed live"). It is
# RECONCILED instead when all of these are facts, the last ones checked under
# its receipt's lock: the retirement answered, naming no retirement proof of
# ours; no launch for its alias is unresolved; its receipt is this row's
# (name, pane, repo, PR, a Rex reviewer); the PID generation it records (pid
# and start time) has exited; no retirement of that generation has begun; and
# Rex says its terminal is gone (lib/rex.sh rex_pane_block_gone). Then the
# row - only the row - goes (not on a dry run): the receipt, checkout, native
# session and verdicts stay, and the PR can be reviewed again. 0 reconciled
# (reconcilable on a dry run); 1 not provably ended, which keeps the
# retirement's own answer; 2 provably ended but the registry was not updated.
_gc_rex_reviewer_reconcile() { # <agent> <pane> <repo> <pr> <retirement-json> <dry 0|1>
  local agent="$1" pane="$2" f fd pid start rc=1
  [ -n "$agent" ] && [[ "$pane" == rex/?*/?* ]] || return 1
  printf '%s' "$5" | jq -e 'type == "object" and (.status | IN("unknown", "protected")) and (has("proof") | not)' >/dev/null 2>&1 || return 1
  f="$(_rex_file "$agent")"
  [ -f "$f" ] && [ ! -L "$f" ] && [ ! -L "$f.lock" ] || return 1
  exec {fd}>"$f.lock" || return 1
  if flock -n "$fd" && [ ! -e "$f.pending" ] && [ ! -e "$f.pid" ] && [ ! -e "$f.replacing" ] \
     && _rex_receipt_valid "$f" \
     && jq -e --arg n "$agent" --arg p "$pane" --arg r "$3" --arg pr "$4" \
          '.name == $n and .pane_id == $p and .backend == "rex" and .role == "reviewer" and .repo == $r and (.pr | tostring) == $pr' "$f" >/dev/null 2>&1 \
     && ! _rex_live "$f"; then
    IFS=$'\t' read -r pid start < <(jq -r '[(.pid | tostring), .pid_start] | @tsv' "$f")
    if ! compgen -G "$(_rex_state)/retirements/$agent-$pid-$start-*.json" >/dev/null \
       && rex_pane_block_gone "$pane" && ! _rex_live "$f"; then
      rc=0
      [ "$6" = 1 ] || reviewers_update --arg r "$3" --arg p "$4" --arg pane "$pane" \
        'map(select(.repo != $r or (.pr|tostring) != $p or .pane != $pane))' >&2 || rc=2
    fi
  fi
  exec {fd}>&-
  return "$rc"
}

# THE ONE TARGETED RETIREMENT: `cel agent stop reviewer` and `cel pr
# land` (after its merge) share it, with the same proof the GC sweep uses.
# It never releases a checkout or native log. Prints the result JSON; returns
# 0 retired (eligible on a dry run), or reconciled - a reviewer whose runtime
# had already ended (_gc_rex_reviewer_reconcile) -, 3 protected, 2 unknown,
# and 4 when this PR has no Rex reviewer to retire - none at all, or a Herdr
# one, which keeps its canonical GC path.
# An extra reviewer is targeted by its focus (and a QA agent by its focus and
# kind `qa`); with none, the plain reviewer. A retired QA agent's preview is
# stopped with it (lib/preview.sh preview_qa_stop).
reviewer_retire_target() { # <wsdir> <repo> <pr> <dry 0|1> [focus] [kind]
  local wsdir="$1" repo="$2" pr="$3" dry="$4" focus="${5:-}" kind="${6:-review}" roster rows selected pane="" agent="" backend result rc=0 status
  roster="$(cel_agent_list 2>/dev/null)" \
    && printf '%s' "$roster" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 \
    || { _gc_retire_target_unknown native_inventory_unreadable; return 2; }
  rows="$(reviewers_rows)" || { _gc_retire_target_unknown reviewer_registry_unreadable; return 2; }
  # Another workspace's row for the same repo and PR is another review, and a
  # row with no proven workspace is this one's only by the registry key's own
  # rule (lib/run.sh rv_key: no other workspace has the repo).
  selected="$(_gc_reviewer_candidates "$rows" "$roster" \
    | jq -sc --arg r "$repo" --arg p "$pr" --arg f "$focus" --arg k "$kind" --arg ws "$wsdir" --argjson here "$(_reviewers_here "$wsdir" "$repo")" \
      '[.[] | select(.repo == $r and (.pr|tostring) == $p and (.focus // "") == $f and (.kind // "review") == $k
          and (if (.workspace // "") == "" then $here else .workspace == $ws end))]')" \
    || { _gc_retire_target_unknown candidate_inventory_invalid; return 2; }
  case "$(printf '%s' "$selected" | jq length)" in
    0) printf '%s\n' '{"status":"absent","reason":"no_reviewer_for_pull_request"}'; return 4 ;;
    1) ;;
    *) _gc_retire_target_unknown multiple_reviewers_for_pull_request; return 2 ;;
  esac
  IFS=$'\t' read -r pane agent backend < <(printf '%s' "$selected" | jq -r '.[0] | [.pane, (if (.agent // "") == "" then "-" else .agent end), (.backend // "herdr")] | @tsv')
  [ "$agent" != - ] || agent=""
  { [ "$backend" = rex ] || [[ "$pane" = rex/* ]]; } \
    || { printf '%s\n' '{"status":"absent","reason":"herdr_reviewer_keeps_gc_path"}'; return 4; }
  [ -n "$agent" ] || { _gc_retire_target_unknown reviewer_identity_missing; return 2; }
  result="$(rex_reviewer_retire "$repo" "$pr" "$pane" "$agent" "$dry" "$wsdir/repos/$repo")" || rc=$?
  status="$(printf '%s' "$result" | jq -er '.status | select(type == "string")' 2>/dev/null)" \
    || { _gc_retire_target_unknown 'invalid native retirement response'; return 2; }
  # NOTHING LEFT TO RETIRE: a runtime that had already ended is reconciled,
  # and the count of failed attempts ends with it.
  if [ "$status" != retired ] && [ "$status" != eligible ]; then
    local recon=0
    _gc_rex_reviewer_reconcile "$agent" "$pane" "$repo" "$pr" "$result" "$dry" || recon=$?
    case "$recon" in
      0) [ "$dry" = 1 ] || _gc_retire_note "$wsdir" "$repo" "$pr" "$pane" "$agent" retired ""
         jq -cn --arg s "$([ "$dry" = 1 ] && printf eligible || printf reconciled)" --arg f "$(_rex_file "$agent")" --arg pane "$pane" \
           '{status:$s, reason:"runtime_already_ended", receipt:$f, pane:$pane}'
         return 0 ;;
      2) [ "$dry" = 1 ] || _gc_retire_note "$wsdir" "$repo" "$pr" "$pane" "$agent" unknown "runtime already ended; reviewer registry cleanup remains owed"
         jq -cn --arg pane "$pane" '{status:"unknown", reason:"runtime already ended; reviewer registry cleanup remains owed", pane:$pane}'
         return 2 ;;
    esac
  fi
  # The same count gc keeps (_gc_retire_note): land's attempt is its first.
  if [ "$dry" = 0 ]; then
    case "$rc:$status" in
      0:retired) _gc_retire_note "$wsdir" "$repo" "$pr" "$pane" "$agent" retired "" ;;
      3:protected) _gc_retire_note "$wsdir" "$repo" "$pr" "$pane" "$agent" protected \
           "$(printf '%s' "$result" | jq -r '.reason // "protected"' 2>/dev/null)" ;;
      *) _gc_retire_note "$wsdir" "$repo" "$pr" "$pane" "$agent" unknown \
           "$(printf '%s' "$result" | jq -r '.reason // "native retirement proof unavailable"' 2>/dev/null)" ;;
    esac
  fi
  if [ "$rc" = 0 ] && [ "$dry" = 0 ] && [ "$status" = retired ]; then
    # A QA agent's preview and checkout go with it, released while its row
    # still names them (reviewer_checkout_release, as gc's Herdr paths do).
    [ "$kind" != qa ] || reviewer_checkout_release "$repo" "$pr" "$pane" >&2
    if ! reviewers_update --arg r "$repo" --arg p "$pr" --arg pane "$pane" \
      'map(select(.repo != $r or (.pr|tostring) != $p or .pane != $pane))'; then
      printf '%s' "$result" | jq -c '.status="unknown" | .reason="native runtime retired; reviewer registry cleanup remains owed"'
      return 2
    fi
  elif [ "$rc" = 0 ]; then
    case "$dry:$status" in
      1:eligible|1:retired) : ;;
      *) printf '%s\n' '{"status":"unknown","reason":"native retirement phase did not match its result"}'; return 2 ;;
    esac
  fi
  printf '%s\n' "$result" | jq -c --arg pane "$pane" '. + {pane:$pane}'
  return "$rc"
}

cmd_reviewer_retire() { # repo#pr [--focus F | --qa F] [--workspace W] [--dry-run]
  local usage='usage: cel agent stop reviewer <repo>#<pr> [--focus F | --qa F] [--workspace W] [--dry-run]'
  [ $# -ge 1 ] || die "$usage"
  local ref="$1" workspace="" dry=0 wsdir repo pr result rc=0 focus="" kind=review
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --workspace) [ $# -ge 2 ] || die "$usage"; workspace="$2"; shift 2 ;;
      --focus) [ $# -ge 2 ] && [ -z "$focus" ] || die "$usage"; focus="$2"; kind=review; shift 2 ;;
      --qa)    [ $# -ge 2 ] && [ -z "$focus" ] || die "$usage"; focus="$2"; kind=qa; shift 2 ;;
      --dry-run) dry=1; shift ;;
      *) die "$usage" ;;
    esac
  done
  [[ "$ref" = *#* ]] || die "$usage"
  repo="${ref%%#*}"; pr="${ref#*#}"
  [ -n "$repo" ] && [[ "$pr" =~ ^[0-9]+$ ]] || die "$usage"
  [ -z "$focus" ] || review_focus_valid "$focus" "$kind" || die "reviewer retirement: $(review_focus_refusal "$focus" "$kind")"
  if [ -n "$workspace" ]; then wsdir="$(registry_require "$workspace")"
  else wsdir="$(ws_current)" || die 'reviewer retirement requires --workspace outside a registered workspace'; fi
  ws_repo_names "$wsdir" | grep -qxF "$repo" || die "reviewer retirement: repo is not in the requested workspace"
  if [ -n "$focus" ]; then result="$(reviewer_retire_target "$wsdir" "$repo" "$pr" "$dry" "$focus" "$kind")" || rc=$?
  else result="$(reviewer_retire_target "$wsdir" "$repo" "$pr" "$dry")" || rc=$?; fi
  if [ "$rc" = 4 ]; then
    case "$(printf '%s' "$result" | jq -r .reason)" in
      herdr_reviewer_keeps_gc_path) die 'targeted native retirement supports Rex reviewers; Herdr reviewers retain their canonical GC path' ;;
      *) die 'reviewer retirement: no unique recorded reviewer target' ;;
    esac
  fi
  case "$(printf '%s' "$result" | jq -r '[.status, .reason] | join(" ")' 2>/dev/null)" in
    'reconciled runtime_already_ended')
      c_ok "reconciled: runtime already ended - the reviewer for $ref (pane $(printf '%s' "$result" | jq -r .pane)) had no runtime left to retire and its terminal is gone; its registry row was dropped, its receipt, checkout, native session and verdicts are kept, and cel agent start reviewer can start a fresh one" >&2 ;;
    'eligible runtime_already_ended')
      c_ok "would reconcile: runtime already ended - the reviewer for $ref (pane $(printf '%s' "$result" | jq -r .pane)) has no runtime left and its terminal is gone; only its registry row would go" >&2 ;;
  esac
  printf '%s\n' "$result"
  return "$rc"
}

# Every repo every registered workspace declares, by the real path of its
# clone (repos/<r> may be a symlink to a clone elsewhere). `cel gc` reads them
# once a sweep (gc_bridge_init's _GC_CLONES) for its repo and review-checkout
# passes; _gc_clone_wsdir here.
_gc_rc_clones() { # -> "<real clone path><TAB><wsdir><TAB><repo>" lines
  local ws wsdir r real
  while IFS= read -r ws; do
    [ -n "$ws" ] || continue
    wsdir="$(registry_path "$ws" 2>/dev/null)" && [ -n "$wsdir" ] && [ -f "$wsdir/workspace.yaml" ] || continue
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      real="$(readlink -f -- "$wsdir/repos/$r" 2>/dev/null)" && [ -d "$real" ] || continue
      printf '%s\t%s\t%s\n' "$real" "$wsdir" "$r"
    done < <(ws_repo_names "$wsdir" 2>/dev/null)
  done < <(registry_names 2>/dev/null)
}

# cel doctor's line per repo (gc_doctor_repo_lines), from the last sweep's
# gc-kept.json. `cel gc` (rust/crates/cel-gc) prints the same line as it sweeps.
_gc_repo_render() { # <repo json> -> its one line
  printf '%s' "$1" | jq -r '
    (if .dry then "would be " else "" end) as $w
    | "\(.label) (\(.clone)): \(.total) worktree\(if .total == 1 then "" else "s" end), \(.removed) \($w)removed"
      + (if .pruned > 0 then ", \(.pruned) stale entr\(if .pruned == 1 then "y" else "ies" end) \($w)pruned" else "" end)
      + (if .review > 0 then ", \(.review) left to the review-checkout pass" else "" end)
      + (if (.kept | length) > 0 then "; kept " + ([.kept[] | "\(.n) \(.r)"] | join(", ")) else "" end)'
}

# ── what `cel gc` still asks of bash ─────────────────────────────────────────
#
# `cel gc` is Rust (rust/crates/cel-gc). It runs the functions in this file
# that are still bash - the pass not yet ported (_gc_reap) and the rules
# other libraries own - through its bridge shell (lib/bridge.sh), which has
# this file sourced. These few set up and read what those functions shared
# with the bash sweep.

# The sweep's state the bridged passes read and set, as the bash sweep began it.
gc_bridge_init() { # <dry 0|1>
  dry="$1" kept=0 reaped=0
  _gc_keep_reset
  _GC_SMB_STATE="" _GC_SMB_SHARES=""
  _GC_CLONES="$(_gc_rc_clones)"
}

# herdr's worktree folders, one per line, in the glob's (locale) order.
gc_bridge_worktree_dirs() {
  local d
  for d in "$HOME"/.herdr/worktrees/*/*; do [ ! -d "$d" ] || printf '%s\n' "$d"; done
}

# A SOLO AGENT'S OWN WORKTREES (<ws>/.cel/solo/<product>/<branch>), one per line.
gc_bridge_solo_worktrees() { # <registry names, one per line>
  local ws wsdir sp sd
  while IFS= read -r ws; do
    [ -n "$ws" ] || continue
    wsdir="$(registry_path "$ws" 2>/dev/null)" || continue
    for sp in $(ws_product_names "$wsdir" 2>/dev/null); do
      while IFS= read -r sd; do
        [ -z "$sd" ] || printf '%s\n' "$sd"
      done < <(ws_solo_worktrees "$wsdir" "$sp")
    done
  done <<< "$1"
}

# THE ONE FORGE QUERY PER ACCOUNT (rust/crates/cel-gc forge.rs) asks these
# what to ask and as whom; anything they leave out is asked as before.
#
# For each "<dir>\t<remote url>" line: "<dir><US><wsdir><US><gh account><US><owner/name>"
# - the workspace _gc_gh would ask as, and the url's GitHub slug under that
# workspace's ssh alias ("" when not GitHub). A dir with no workspace, or two
# that disagree, is left out.
gc_bridge_gh_accounts() { # <lines>
  local d url w slug
  while IFS=$'\t' read -r d url; do
    [ -n "$d" ] || continue
    w="$(_gc_gh_ws "$d")" && [ -n "$w" ] || continue
    slug="$(github_slug_from_url "$url" "$(ws_github_ssh_host "$w" 2>/dev/null)")" || slug=""
    printf '%s\x1f%s\x1f%s\x1f%s\n' "$d" "$w" "$(ws_github_user "$w" 2>/dev/null)" "$slug"
  done <<< "$1"
  return 0
}

# For each "<wsdir>\t<repo>\t<repodir>" line, forge_repo's answer as
# "<provider>\t<owner>/<name>\t<gh account>", or an empty line when it refuses.
gc_bridge_forge_of() { # <lines>
  local w r rd desc
  while IFS=$'\t' read -r w r rd; do
    [ -n "$w" ] || continue
    if desc="$(forge_repo "$w" "$r" "$rd" 2>/dev/null)"; then
      printf '%s' "$desc" | jq -r --arg u "$(ws_github_user "$w" 2>/dev/null)" \
        'if (.owner | type) == "string" and (.repo | type) == "string"
         then [(.provider // "" | tostring), "\(.owner)/\(.repo)", $u] | @tsv else "" end' 2>/dev/null || printf '\n'
    else
      printf '\n'
    fi
  done <<< "$1"
  return 0
}

# The PR of every reviewer the sweep will ask the forge about - a Herdr one,
# recorded or not, whose pane is on the roster (a gone row is dropped
# unasked; a Rex one is rex_reviewer_retire's to read):
# "<repo>\t<pr>\t<recorded repodir>".
gc_bridge_reviewer_prs() { # <agents-json>
  local rows
  rows="$(reviewers_rows 2>/dev/null)" \
    && printf '%s' "$rows" | jq -r --argjson a "$1" '
      ($a.result.agents // []) as $ag | .[]?
      | . as $r | ([$ag[] | select(.pane_id == $r.pane)][0]) as $live
      | select($live != null and ($live.backend // $r.backend // "herdr") != "rex" and ($r.pane | startswith("rex/") | not))
      | [.repo, (.pr | tostring), (.repodir // "")] | @tsv' 2>/dev/null
  reviewers_discover "$1" 2>/dev/null | awk -F'\t' '$6 != "rex" && $3 !~ /^rex\// { print $1 "\t" $2 }'
  return 0
}

# Samba's exported directories, read afresh, one per line; fails when they
# cannot be named (cel gc's one /proc pass asks it for an smbd it cannot read).
gc_bridge_samba_shares() {
  local _GC_SMB_STATE="" _GC_SMB_SHARES=""
  _gc_samba_shares || return 1
  printf '%s' "$_GC_SMB_SHARES"
}
