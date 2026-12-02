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
. "${BASH_SOURCE[0]%/*}/run.sh"   # the reviewer registry cel run writes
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
  local d="$1" w bin rc=0; shift
  if ! w="$(ws_of_checkout "$d")"; then
    w="$(_gc_clone_wsdir "$d")" || rc=$?
    [ "$rc" -ne 2 ] || return 1
    [ "$rc" -eq 0 ] || w=""
  fi
  if [ -n "$w" ]; then (cd "$d" && ws_gh "$w" "$@"); return; fi
  bin="$(cel_gh_bin)" || return 1
  (cd "$d" && cel_gh_run "$bin" "$@")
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

_gc_landed_clean() { # <dir> [MERGED|CLOSED|NONE]
  local def status head pr
  def="$(repo_default_ref "$1")" || return 1
  git -C "$1" symbolic-ref --quiet HEAD >/dev/null 2>&1 || return 1
  status="$(git -C "$1" status --porcelain --untracked-files=all 2>/dev/null)" || return 1
  [ -z "$status" ] || return 1
  if git -C "$1" merge-base --is-ancestor HEAD "$def" 2>/dev/null; then return 0; fi
  [ "${2:-}" = MERGED ] || return 1
  # Squash merges need not preserve ancestry. A successful GitHub lookup
  # must attest that this EXACT local head was merged; later commits keep it.
  head="$(git -C "$1" rev-parse --verify HEAD 2>/dev/null)" \
    && pr="$(_gc_gh "$1" pr view --json state,headRefOid 2>/dev/null)" || return 1
  printf '%s' "$pr" | jq -e --arg h "$head" '.state == "MERGED" and .headRefOid == $h' >/dev/null 2>&1
}

_gc_flag_unlanded() { # <dir>
  local d="$1" def n status last
  def="$(repo_default_ref "$d")" || { c_warn "UNKNOWN: $d has no verifiable remote default - kept"; return 0; }
  n="$(git -C "$d" rev-list --count "$def..HEAD" 2>/dev/null)" \
    && status="$(git -C "$d" status --porcelain --untracked-files=all 2>/dev/null)" \
    && last="$(git -C "$d" log -1 --format=%ct 2>/dev/null)" \
    || { c_warn "UNKNOWN: cannot inspect $d - kept"; return 0; }
  [[ "$n" =~ ^[0-9]+$ && "$last" =~ ^[0-9]+$ ]] || return 0
  [ "$n" -gt 0 ] || [ -n "$status" ] || return 0
  [ $(( $(date +%s) - last )) -ge 172800 ] || return 0
  c_warn "UNLANDED: $d holds $n commit(s) or uncommitted changes, last commit 2d+ ago - keep or explicitly discard it"
}

_gc_pr_state() { # <worktree-dir> -> MERGED|CLOSED|OPEN|NONE|UNKNOWN
  local branch rows
  branch="$(git -C "$1" symbolic-ref --quiet --short HEAD 2>/dev/null)" \
    || { printf UNKNOWN; return 0; }
  # Unlike pr view, a successful empty list distinguishes no PR from an API
  # outage. A later PR on a reused branch takes precedence over an older one.
  rows="$(_gc_gh "$1" pr list --head "$branch" --state all --limit 100 --json state,updatedAt 2>/dev/null)" \
    || { printf UNKNOWN; return 0; }
  printf '%s' "$rows" | jq -er '
    if type != "array" then "UNKNOWN"
    elif length == 0 then "NONE"
    elif all(.[]; (.state == "MERGED" or .state == "CLOSED" or .state == "OPEN") and (.updatedAt | type == "string"))
    then sort_by(.updatedAt) | last | .state else "UNKNOWN" end' 2>/dev/null || printf UNKNOWN
}

# A SOLO WORKTREE'S PR, BY ITS EXACT HEAD. `cel solo land` deletes the merged
# branch, so an agent that reuses the name for a fresh worktree would inherit
# the old PR's MERGED - and a fresh worktree at an ancestor of main reads as
# landed clean - and gc would remove it from under the agent. Only a PR whose
# head IS this worktree's HEAD speaks for it; anything else is NONE (kept).
_gc_solo_pr_state() { # <worktree-dir> -> MERGED|CLOSED|OPEN|NONE|UNKNOWN
  local branch head rows
  branch="$(git -C "$1" symbolic-ref --quiet --short HEAD 2>/dev/null)" \
    && head="$(git -C "$1" rev-parse --verify HEAD 2>/dev/null)" \
    || { printf UNKNOWN; return 0; }
  rows="$(_gc_gh "$1" pr list --head "$branch" --state all --limit 100 --json state,headRefOid 2>/dev/null)" \
    || { printf UNKNOWN; return 0; }
  printf '%s' "$rows" | jq -er --arg h "$head" '
    if type != "array" then "UNKNOWN"
    else [.[] | select(.headRefOid == $h) | .state] as $s
      | if ($s | index("MERGED")) then "MERGED" elif ($s | index("OPEN")) then "OPEN"
        elif ($s | index("CLOSED")) then "CLOSED" else "NONE" end end' 2>/dev/null || printf UNKNOWN
}

_gc_panes_known() { # <pane-list-json>
  printf '%s' "$1" | jq -e '
    .result.panes | type == "array" and length > 0 and all(.[];
      (.pane_id | type == "string" and length > 0) and
      (.cwd | type == "string" and length > 0) and
      (.agent_status | IN("idle", "done", "working", "blocked", "unknown", "none")))' >/dev/null 2>&1
}

_gc_panes_settled() { # <pane-list-json>
  _gc_panes_known "$1" || return 1
  printf '%s' "$1" | jq -e 'all(.result.panes[]; .agent_status | IN("idle", "done", "none"))' >/dev/null
}

# An unregistered worktree can still host a hand-started process. Unknown
# /proc visibility is a veto, not an empty process list.
# ONE /proc PASS PER RUN. The cwd table is read once per run and every
# worktree is matched against it - the fast path, which can only KEEP. A
# table that could not be read is still a veto. Nothing is removed on the
# snapshot's word alone: _gc_has_process_live re-walks /proc for that one
# worktree immediately before any removal, so a process started mid-sweep is
# still seen.
_GC_CWDS="" _GC_CWDS_STATE="" _GC_CWD_SHARES=""
declare -gA _GC_CWD_IDX=()
_gc_cwd_reset() { _GC_CWDS="" _GC_CWDS_STATE="" _GC_CWD_SHARES="" _GC_SMB_STATE="" _GC_SMB_SHARES=""; _GC_CWD_IDX=(); }
# ONE LOOKUP, NOT A SCAN PER ROW. Every path in <paths> (and itself too, with
# <with-self> 1) and every prefix of it that ends where it has a '/' - exactly
# the <x> for which `case "$p" in "$x"/*)` (with self: `"$x"|"$x"/*`) matches
# one of them. The row checks below ask the index the question they asked of
# every path in turn.
_gc_index_paths() { # <assoc-name> <with-self 0|1> <paths, one per line>
  local -n _gc_ix="$1"; local p q
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ "$2" = 0 ] || _gc_ix["$p"]=1
    q="$p"
    while [[ "$q" == */* ]]; do q="${q%/*}"; [ -z "$q" ] || _gc_ix["$q"]=1; done
  done <<< "$3"
}
# realpath -m of each path, asked once per gc run: cmd_gc sets _GC_RUN and
# fills _GC_REALM for every row in one call (_gc_realpath_prefill); a path it
# does not hold is asked on its own, as before.
_gc_realpath_prefill() { # <paths, one per line>
  local p i; local -a ps=() rs=()
  while IFS= read -r p; do [ -z "$p" ] || ps+=("$p"); done <<< "$1"
  [ "${#ps[@]}" -gt 0 ] || return 0
  mapfile -t rs < <(realpath -m -- "${ps[@]}" 2>/dev/null)
  [ "${#rs[@]}" -eq "${#ps[@]}" ] || return 0
  for i in "${!ps[@]}"; do [ -z "${rs[$i]}" ] || _GC_REALM["${ps[$i]}"]="${rs[$i]}"; done
}
_gc_realpath_m_var() { # <var> <path>: <var> = realpath -m <path>, or fail
  local -n _gc_rv="$1"
  if [ -n "${_GC_RUN:-}" ] && [ -n "$2" ] && [ -n "${_GC_REALM[$2]+x}" ]; then _gc_rv="${_GC_REALM[$2]}"; return 0; fi
  _gc_rv="$(realpath -m -- "$2" 2>/dev/null)"
}
# AN UNREADABLE cwd IS A VETO - EXCEPT FOR A FIXED SET OF SYSTEM PROCESSES,
# AND SAMBA, WHICH OCCUPIES ONLY WHAT IT EXPORTS.
# Our own uid runs privilege-separated or non-dumpable processes whose cwd the
# kernel will not show us: the user systemd manager and its (sd-pam),
# ssh-agent, sshd-session, sftp-server. Left as vetoes, any one of them would
# keep EVERY worktree live. These are matched by
# exact comm and none of them is an agent, a runtime or a tool that could sit
# in a worktree. A zombie or dead (X) pid is skipped too: it runs nothing, its
# cwd is gone for good, and one unreaped defunct child kept all 306 worktrees.
# Kernel threads never appear: pgrep -u lists only our own uid.
# Anything else unreadable, an agent included, still vetoes.
# Chosen over an environ PWD fallback: environ is unreadable for exactly the
# same processes, and PWD is only where the process started, not where it is now.
_gc_unreadable_is_system() { # <comm>
  case "$1" in systemd|'(sd-pam)'|ssh-agent|sshd-session|sftp-server) return 0;; esac
  return 1
}
# smbd forks one server per client that runs as the connecting user, so a
# Samba share served to the owner is an own-uid process with an unreadable cwd
# and fd table - and it can hold files open anywhere under the shares it
# exports, a shared checkout included. It is not ignored: it occupies every
# exported path, so a worktree inside, equal to or containing one is kept, and
# nothing else is. When the exports cannot be named it vetoes, as before.
# Its comm is `smbd` or, once it names its client, `smbd[<client ip>`
# (truncated); its argv `smbd: client [<ip>]`.
_gc_argv0_of() { local a=""; { IFS= read -r -d '' a < "/proc/$1/cmdline"; } 2>/dev/null; [ -n "$a" ] && printf '%s' "$a"; }
_gc_is_smbd() { # <pid>
  case "$(_gc_comm_of "$1")" in smbd|smbd\[*) return 0;; esac
  case "$(_gc_argv0_of "$1")" in smbd|smbd:*|*/smbd) return 0;; esac
  return 1
}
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
# THE ONE RULE both passes apply to a live own-uid pid whose cwd or files
# cannot be read: 0 when it can be tolerated, with the paths it may still
# occupy in _GC_OCCUPIES (none for a system process, the shares for smbd);
# 1 when it must keep everything.
_GC_OCCUPIES=""
_gc_unreadable_occupies() { # <pid>
  _GC_OCCUPIES=""
  _gc_unreadable_is_system "$(_gc_comm_of "$1")" && return 0
  _gc_is_smbd "$1" && _gc_samba_shares || return 1
  _GC_OCCUPIES="$_GC_SMB_SHARES"
}
# 0 when <dir> is one of <paths>, inside one, or contains one.
_gc_overlaps() { # <dir> <paths, one per line>
  local p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ "$p" = / ] && return 0
    case "$p" in "$1"|"$1"/*) return 0;; esac
    case "$1" in "$p"/*) return 0;; esac
  done <<< "$2"
  return 1
}
_gc_cwd_of() { readlink "/proc/$1/cwd" 2>/dev/null; }
_gc_pid_exists() { [ -d "/proc/$1" ]; }
_gc_comm_of() { local c=""; read -r c < "/proc/$1/comm" 2>/dev/null; printf '%s' "$c"; }
_gc_cwd_load() { # fills _GC_CWDS with "pid<TAB>cwd" lines, _GC_CWD_SHARES, _GC_CWD_IDX; state ok|none|unknown
  local pids pid cwd rc out="" occ="" cwds=""
  if pids="$(pgrep -u "$(id -u)" 2>/dev/null)"; then :; else
    rc=$?; [ "$rc" -eq 1 ] && { _GC_CWDS_STATE=none; return 0; }
    _GC_CWDS_STATE=unknown; return 0
  fi
  for pid in $pids; do
    if cwd="$(_gc_cwd_of "$pid")"; then
      out="$out$pid"$'\t'"$cwd"$'\n' cwds="$cwds$cwd"$'\n'
    elif _gc_pid_exists "$pid" && _gc_alive "$pid"; then
      _gc_unreadable_occupies "$pid" || { _GC_CWDS_STATE=unknown; return 0; }
      occ="$occ$_GC_OCCUPIES"
    fi
  done
  _GC_CWD_IDX=()
  _gc_index_paths _GC_CWD_IDX 1 "$cwds"
  _GC_CWDS="$out" _GC_CWD_SHARES="$occ" _GC_CWDS_STATE=ok
}
_gc_has_process() { # <worktree-dir> -> 0 present/unknown, 1 absent
  [ -n "$_GC_CWDS_STATE" ] || _gc_cwd_load
  case "$_GC_CWDS_STATE" in none) return 1;; unknown) return 0;; esac
  local line cwd
  if [ -n "$1" ]; then
    # a cwd that is the worktree or below it (_gc_index_paths)
    [ -z "${_GC_CWD_IDX[$1]+x}" ] || return 0
  else
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      cwd="${line#*$'\t'}"
      case "$cwd" in "$1"|"$1"/*) return 0;; esac
    done <<< "$_GC_CWDS"
  fi
  _gc_overlaps "$1" "$_GC_CWD_SHARES" && return 0
  return 1
}

# The live check, run only right before a removal: a fresh /proc walk.
_gc_has_process_live() { # <worktree-dir> -> 0 present/unknown, 1 absent
  local _GC_CWDS="" _GC_CWDS_STATE="" _GC_CWD_SHARES="" _GC_SMB_STATE="" _GC_SMB_SHARES=""
  local -A _GC_CWD_IDX=()
  _gc_has_process "$1"
}

# The variables `cel run` puts in every agent's environment (lib/run.sh).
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
  # A root or orchestrator pane is identified and deliberately NOT removable,
  # exactly as its argv form has always been.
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
      case "$item" in *role-root.md*|*role-orchestrator.md*) return 1;; esac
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

_gc_kept_save() {
  local f r json='{}' tmp=""
  f="$(_gc_kept_state)"
  for r in "${_GC_KEPT_REASONS[@]}"; do
    json="$(printf '%s' "$json" | jq --arg k "$r" --argjson n "${GC_KEPT[$r]:-0}" '.[$k] = $n')" || return 0
  done
  json="$(printf '%s' "$json" | jq --argjson repos "${GC_REPOS_JSON:-[]}" --argjson at "$(date +%s)" \
    --argjson dry "${dry:-0}" '.repos = $repos | .at = $at | .dry = ($dry == 1)')" || return 0
  mkdir -p "$(dirname "$f")" && tmp="$(mktemp "$f.tmp.XXXXXX")" || return 0
  printf '%s\n' "$json" > "$tmp" && mv -f -- "$tmp" "$f" || rm -f -- "$tmp"
  return 0
}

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

# THE STATE OF ONE PULL REQUEST, asked of its forge directly rather than
# inferred from a branch: a reviewer has no worktree and no branch of its
# own, only the PR number it was started for. Anything that is not one of the
# three states the forge actually returns is UNKNOWN, and unknown is never
# closed - this file's whole history is bugs where "could not tell" was
# treated as "nothing there".
_gc_reviewer_pr_state() { # <repo> <pr> [cwd] [repodir] -> MERGED|CLOSED|OPEN|UNKNOWN
  local out state
  out="$(_gc_reviewer_pr_json "$1" "$2" "${3:-}" "${4:-}" state)" || { printf UNKNOWN; return 0; }
  state="$(printf '%s' "$out" | jq -r 'if (.state | type) == "string" then .state else "UNKNOWN" end' 2>/dev/null)" \
    || state=UNKNOWN
  case "$state" in MERGED|CLOSED|OPEN) printf '%s' "$state";; *) printf UNKNOWN;; esac
}

_gc_reviewer_pr_json() { # <repo> <pr> <cwd> <repodir> <fields> -> PR JSON in gh's words, or fail
  local cwd wsdir="" rd=""
  cwd="$(pane_cwd "${3:-}")"
  # THE REPO IS ASKED OF THE FORGE ITS WORKSPACE DECLARES, by owner/name, or
  # not at all. Its forge is forge_repo's answer for the reviewer's workspace
  # (its checkout's, else the row's recorded clone's): a Forgejo repo's PR
  # is asked of Forgejo, a GitHub repo's of gh by its declared slug. A repo
  # no workspace resolves - forge_repo refused it, or the workspace is not
  # known - is never guessed at by name: GitHub's same-named repo (the old
  # mirror of a repo that moved to Forgejo) numbers other PRs the same, and
  # a merged mirror PR would close the reviewer of an open one. Unresolved
  # is a failure, which every caller reads as UNKNOWN: kept.
  if [ -n "$cwd" ] && [ -d "$cwd" ]; then wsdir="$(ws_of_checkout "$cwd")" || wsdir=""; fi
  [ -n "$wsdir" ] || IFS=$'\t' read -r wsdir rd < <(_gc_reviewer_ws "$1" "${4:-}") || true
  [ -n "$wsdir" ] || return 1
  _gc_forge_pr_json "$wsdir" "$1" "${rd:-${4:-$wsdir/repos/$1}}" "$2" "$5"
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

# Which workspace a reviewer's repo belongs to, and the clone to read it
# from: the row's recorded clone first, else the first registered workspace
# with that repo.
_gc_reviewer_ws() { # <repo> [repodir] -> wsdir<TAB>repodir, or fail
  local repo="$1" repodir="${2:-}" wsdir="" ws
  if [ -n "$repodir" ] && [ -d "$repodir" ]; then wsdir="$(ws_of_checkout "$repodir")" || wsdir=""; fi
  if [ -z "$wsdir" ]; then
    repodir=""
    while IFS= read -r ws; do
      [ -n "$ws" ] || continue
      ws="$(registry_path "$ws" 2>/dev/null)" || continue
      if [ -n "$ws" ] && [ -d "$ws/repos/$repo" ]; then wsdir="$ws"; repodir="$ws/repos/$repo"; break; fi
    done < <(registry_names 2>/dev/null || true)
  fi
  [ -n "$wsdir" ] || return 1
  printf '%s\t%s\n' "$wsdir" "$repodir"
}

# KEPT AS UNKNOWN FOR A DAY IS A BLOCKER. The fail-safe keeps a reviewer
# whose PR cannot be read; warning every steward tick is noise. Past 24h the
# pane is reported to root once, keyed by a condition fp so a repeat
# supersedes rather than stacks, and marked reported so later ticks stay quiet.
_gc_unknown_file() { printf '%s' "${CEL_GC_UNKNOWN_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-reviewer-unknown.json}"; }

# ONE WRITER OF A GC STATE FILE AT A TIME. `cel gc` and `cel solo land` both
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

# Keyed by pane AND reviewer: herdr reuses pane ids, and a reused pane is a
# different reviewer whose clock starts fresh.
_gc_unknown_note() { _gc_state_locked "$(_gc_unknown_file)" _gc_unknown_note_locked "$@"; }
_gc_unknown_note_locked() { # <pane> <repo> <pr> <wsdir-or-empty>
  local f now cur since reported ws="" key="$1 $2#$3"
  f="$(_gc_unknown_file)"; now="$(date +%s)"
  cur="$(jq -c . "$f" 2>/dev/null)" || cur='{}'
  [ -n "$cur" ] || cur='{}'
  since="$(printf '%s' "$cur" | jq -r --arg p "$key" '.[$p].since // empty')"
  reported="$(printf '%s' "$cur" | jq -r --arg p "$key" '.[$p].reported // false')"
  [[ "$since" =~ ^[0-9]+$ ]] || since="$now"
  if [ "$reported" != true ] && [ $((now - since)) -ge 86400 ]; then
    [ -n "${4:-}" ] && ws="$(ws_name "$4" 2>/dev/null)" || true
    cmd_inbox send root "reviewer pane $1 for $2#$3 has been kept as UNKNOWN for over 24h - its PR state cannot be read; close it by hand or fix the lookup" \
      --from gc ${ws:+--workspace "$ws"} --kind blocked --fp "gc-reviewer-unknown-$1-$2-$3" >/dev/null 2>&1 9>&- \
      && reported=true   # a send that failed was not a report; the next tick retries
  fi
  printf '%s' "$cur" | jq --arg p "$key" --argjson s "$since" --argjson r "$reported" \
    '.[$p] = {since:$s, reported:$r}' 2>/dev/null | _gc_state_write "$f"
  return 0
}

_gc_unknown_clear() { # <pane> <repo> <pr>
  [ -f "$(_gc_unknown_file)" ] || return 0
  _gc_state_locked "$(_gc_unknown_file)" _gc_unknown_clear_locked "$@"
}
_gc_unknown_clear_locked() {
  local f; f="$(_gc_unknown_file)"
  [ -f "$f" ] || return 0
  jq --arg p "$1 $2#$3" 'del(.[$p])' "$f" 2>/dev/null | _gc_state_write "$f"
  return 0
}

# A RETIREMENT THAT KEEPS FAILING IS SAID, ONCE. A Rex reviewer whose
# retirement answers `unknown` - no proof either way: a footer this code
# cannot read, a forge that does not answer, a roster or registry that cannot
# be read, two reviewers where one was expected - is tried again by every
# sweep, and `cel solo land`'s own attempt after its merge is the first try.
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
# the registry nor the roster any more (_gc_retire_prune).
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

# A reviewer that went some other way - its row dropped, its pane closed by
# hand - is never retired by gc, so its entry would stay forever. Each gc pass
# keeps only the entries of reviewers still on the registry or the roster
# (<candidates>: the pane/agent/repo/pr of every one it saw); an unidentified
# entry stays while its PR still has a reviewer.
_gc_retire_prune() { # <candidates-json-array>
  [ -f "$(_gc_retire_file)" ] || return 0
  _gc_state_locked "$(_gc_retire_file)" _gc_retire_prune_locked "$1"
}
_gc_retire_prune_locked() {
  local f cur next; f="$(_gc_retire_file)"
  cur="$(jq -c 'if type == "object" then . else {} end' "$f" 2>/dev/null)" || return 0
  next="$(printf '%s' "$cur" | jq -c --argjson c "$1" '
    with_entries(select((.value | type) == "object" and (.value.pane | type) == "string") | .value as $e
      | select(any($c[]; .repo == $e.repo and (.pr | tostring) == ($e.pr | tostring)
          and ($e.pane == "-" or (.pane == $e.pane and (.agent // "") == ($e.agent // ""))))))')" || return 0
  [ "$next" = "$cur" ] || printf '%s\n' "$next" | _gc_state_write "$f"
  return 0
}

# The reviewers this sweep kept, each with why (reviewers_protected, set by
# _gc_reviewers): `, N reviewer(s) kept (<repo>#<pr>: <reason>; ...)`.
_gc_reviewers_protected_fragment() {
  local n="${#reviewers_protected[@]}" out
  [ "$n" -gt 0 ] || return 0
  printf -v out '%s; ' "${reviewers_protected[@]}"
  printf ', %d reviewer%s kept (%s)' "$n" "$([ "$n" -eq 1 ] || printf s)" "${out%; }"
}

# cel doctor: every Rex reviewer the last attempt kept as protected, with its
# reason and since when - a reason that never clears is otherwise only a line
# in gc's log. Warning lines; nothing when none.
gc_doctor_reviewer_lines() {
  local f; f="$(_gc_retire_file)"
  [ -r "$f" ] || return 0
  jq -r '.[]? | select(type == "object" and .status == "protected")
    | "Rex reviewer \(.agent // .pane) for \(.repo)#\(.pr) kept since \(.since | strftime("%d %b %H:%M")) UTC: \(.reason) - cel gc retires it once that clears; by hand: cel sessions retire-reviewer \(.repo)#\(.pr) --dry-run"' \
    "$f" 2>/dev/null || true
}

# Everything this sweep can see, from both directions: the rows `cel run`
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

# A reviewer exists to review one pull request, and when that pull request
# closes the reviewer is done. Not idle-for-a-while, not probably-finished -
# done, by a fact about the world. The vetoes are the worktree pass's own:
# a reviewer mid-sentence on a PR that merged a second ago keeps its pane,
# and a PR whose state cannot be read keeps its reviewer and says so.
#
# A reviewer that survives is WRITTEN BACK, recorded or not: the index
# catches up with the box, so the next `cel run reviewer` for that PR reuses
# the pane instead of splitting another one beside it.
#
# THE WRITE BACK IS A MERGE, NOT A SNAPSHOT. This sweep reads the rows once
# and then spends seconds in `gh` per reviewer; a snapshot write would erase
# a `cel run reviewer` landing in that window, and the next call for its PR
# would split a duplicate pane. So the sweep carries only the two facts it
# actually established - which panes it closed or found gone, and which live
# panes had no row - and applies them under the registry lock to whatever
# the file says by then. A row this sweep never saw is never touched.
_gc_reviewers() { # <dry> <agents-json>; sets reviewers_closed
  local dry="$1" agents="$2" rows cand drop='[]' adopt='[]' attrib='[]' repo pr pane agent status cwd state repodir backend focus kind who recover=() seen=""
  reviewers_closed=0
  printf '%s' "$agents" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 || return 0
  local rv_what="" rv_prev='{}' rv_next='{}' rv_file
  rv_file="$(_gc_reviewer_stop_state)"
  [ -f "$rv_file" ] && rv_prev="$(jq -c 'if type == "object" then . else {} end' "$rv_file" 2>/dev/null || printf '{}')"
  # An unreadable registry refuses `cel run reviewer`; this pass is what
  # recovers it. Every live reviewer is then unrecorded, so the ones this
  # sweep keeps are adopted, and the write below rebuilds the index from them.
  rows="$(reviewers_rows)" || { rows='[]'; recover=(--recover); }
  while IFS= read -r cand; do
    [ -n "$cand" ] || continue
    seen="$seen$cand"$'\n'
    IFS=$'\t' read -r repo pr pane agent status cwd < <(printf '%s' "$cand" \
      | jq -r '[.repo, .pr, .pane, .agent, .status, .cwd] | @tsv')
    backend="$(printf '%s' "$cand" | jq -r '.backend // "herdr"')"
    repodir="$(printf '%s' "$cand" | jq -r '.repodir // ""')"
    # An extra reviewer (`cel run reviewer --focus`) or QA agent (`--qa`) is
    # closed by the same facts as the plain one; only its verdict and its
    # checkout are its own - and a QA agent's preview, which goes with it.
    focus="$(printf '%s' "$cand" | jq -r '.focus // ""')"
    kind="$(printf '%s' "$cand" | jq -r '.kind // "review"')"
    who="reviewer"
    if [ "$kind" = qa ]; then who="$focus QA agent"; elif [ -n "$focus" ]; then who="$focus reviewer"; fi
    if [ "$backend" = rex ] || [[ "$pane" == rex/* ]]; then
      local retirement retirement_rc=0 retirement_status retirement_reason retirement_detail
      retirement="$(rex_reviewer_retire "$repo" "$pr" "$pane" "$agent" "$dry" "$repodir")" || retirement_rc=$?
      retirement_status="$(printf '%s' "$retirement" | jq -er '.status | select(type == "string")' 2>/dev/null)" || retirement_status=unknown
      if [ "$retirement_rc" = 0 ] && [ "$dry" = 1 ] && [ "$retirement_status" = retired ]; then
        c_ok "would reconcile completed native retirement for $repo#$pr (pane $pane; no runtime close)"
        continue
      fi
      if [ "$retirement_rc" = 0 ] && [ "$dry" = 1 ] && [ "$retirement_status" = eligible ]; then
        c_ok "would retire completed native reviewer for $repo#$pr (pane $pane; evidence and checkout kept)"
      elif [ "$retirement_rc" = 0 ] && [ "$dry" = 0 ] && [ "$retirement_status" = retired ]; then
        drop="$(printf '%s' "$drop" | jq -c --arg p "$pane" '. + [$p]')"
        reviewers_closed=$((reviewers_closed + 1))
        # The runtime is retired. A QA agent's preview has nobody driving it
        # and its checkout is not its evidence (that was copied with its
        # verdict): both go the way the Herdr paths take them
        # (reviewer_checkout_release), the checkout still subject to the
        # retained-native-evidence and occupant vetoes.
        if [ "$kind" = qa ]; then
          reviewer_checkout_release "$repo" "$pr" "$pane"
          c_ok "retired native $who for $repo#$pr (pane $pane; native evidence kept, preview stopped, checkout released)"
        else
          c_ok "retired native $who for $repo#$pr (pane $pane; native evidence and checkout kept)"
        fi
        _gc_retire_note "" "$repo" "$pr" "$pane" "$agent" retired ""
      elif [ "$status" = gone ] && _gc_rex_row_runtime_gone "$agent" "$pane" "$retirement"; then
        # Gone by other means, with no retirement of ours in flight: the row
        # is bookkeeping, and keeping it would refuse every relaunch for the
        # PR. Only the row goes - receipt, checkout and native log stay.
        if [ "$dry" -eq 1 ]; then
          c_ok "would drop the stale row for $repo#$pr (Rex pane $pane gone, runtime exited; evidence kept)"
        else
          drop="$(printf '%s' "$drop" | jq -c --arg p "$pane" '. + [$p]')"
          c_ok "dropped the stale row for $repo#$pr (Rex pane $pane gone, runtime exited; evidence kept)"
          _gc_retire_note "" "$repo" "$pr" "$pane" "$agent" gone ""
        fi
      else
        _gc_reviewers_adopt
        retirement_reason="$(printf '%s' "$retirement" | jq -r '.reason // "native retirement proof unavailable"' 2>/dev/null)" || retirement_reason='native retirement proof unavailable'
        if [ "$retirement_status" = protected ]; then
          # Never silent: a reason that does not clear keeps a reviewer for
          # good, so the log, the summary and cel doctor all name it.
          c_warn "kept the native $who for $repo#$pr: $retirement_reason - gc retires it once that clears"
          reviewers_protected+=("$repo#$pr: $retirement_reason")
        else
          retirement_detail="$(printf '%s' "$retirement" | jq -r '.detail // ""' 2>/dev/null)" || retirement_detail=''
          c_warn "native reviewer retirement incomplete for $repo#$pr: $retirement_reason${retirement_detail:+ ($retirement_detail)}"
        fi
        if [ "$dry" -eq 0 ]; then
          local retire_ws; retire_ws="$(printf '%s' "$cand" | jq -r '.workspace // ""')"
          [ -n "$retire_ws" ] || retire_ws="$(_gc_reviewer_ws "$repo" "$repodir" | cut -f1)"
          if [ "$retirement_status" = protected ]; then
            _gc_retire_note "$retire_ws" "$repo" "$pr" "$pane" "$agent" protected "$retirement_reason"
          else
            _gc_retire_note "$retire_ws" "$repo" "$pr" "$pane" "$agent" unknown "$retirement_reason"
          fi
        fi
      fi
      continue
    fi
    if [ "$status" = gone ]; then
      # A recorded pane that is no longer on the roster has gone by other
      # means. Dropping the row is bookkeeping, not a closure - but its
      # checkout is now owned by nobody, so it goes too.
      [ "$dry" -eq 1 ] || { reviewer_checkout_release "$repo" "$pr" "$pane"
        drop="$(printf '%s' "$drop" | jq -c --arg p "$pane" '. + [$p]')"; }
      continue
    fi
    state="$(_gc_reviewer_pr_state "$repo" "$pr" "$cwd" "$repodir")"
    if [ "$state" = UNKNOWN ]; then
      [ "$dry" -eq 1 ] || _gc_unknown_note "$pane" "$repo" "$pr" \
        "$(_gc_reviewer_ws "$repo" "$repodir" | cut -f1)"
    else
      [ "$dry" -eq 1 ] || _gc_unknown_clear "$pane" "$repo" "$pr"
    fi
    case "$state" in
      OPEN)
        # FINISHED IS A FACT TOO: idle, an approved verdict recorded for
        # the head GitHub shows now, and quiet for the window. A reviewer's
        # checkout is kept - `cel run reviewer --repo --pr` brings it back; a
        # QA agent's preview is stopped and its checkout removed, since a
        # re-test is a new head and a new preview anyway.
        if _gc_reviewer_finished "$repo" "$pr" "$cwd" "$repodir" "$pane" "$status" "$focus" "$kind"; then
          if [ "$dry" -eq 1 ]; then
            c_ok "would close the finished $who for $repo#$pr (verdict recorded, pane $pane)"
          elif lock_spawn "${lock_fd:-}" herdr pane close "$pane" >/dev/null 2>&1; then
            local mbr; mbr="$(mem_tree_rss_mb "$cwd" 2>/dev/null || printf 0)"; [[ "$mbr" =~ ^[0-9]+$ ]] || mbr=0
            if [ "$kind" = qa ]; then
              reviewer_checkout_release "$repo" "$pr" "$pane"
              c_ok "closed the $who for $repo#$pr (verdict recorded for the current head, pane $pane, freed ~${mbr}M; preview stopped, checkout removed)"
            else
              c_ok "closed the $who for $repo#$pr (verdict recorded for the current head, pane $pane, freed ~${mbr}M; checkout kept)"
            fi
            drop="$(printf '%s' "$drop" | jq -c --arg p "$pane" '. + [$p]')"
            reviewers_closed=$((reviewers_closed + 1))
            rv_what="$rv_what${rv_what:+, }$repo#$pr $who ~${mbr}M"
            continue
          else
            c_warn "could not close pane $pane for $repo#$pr - kept"
          fi
        fi
        _gc_reviewers_adopt; continue ;;
      UNKNOWN)
        _gc_reviewers_adopt
        c_warn "UNKNOWN: cannot read the state of $repo#$pr - its reviewer is kept"; continue ;;
    esac
    case "$status" in
      idle|done|none) ;;
      *) _gc_reviewers_adopt
         c_warn "reviewer for $repo#$pr is $status on a $state PR - kept until it is idle"; continue ;;
    esac
    if [ "$dry" -eq 1 ]; then
      c_ok "would close the reviewer for $repo#$pr (PR $state, pane $pane)"
      continue
    fi
    if ! lock_spawn "${lock_fd:-}" herdr pane close "$pane" >/dev/null 2>&1; then
      _gc_reviewers_adopt
      c_warn "could not close pane $pane for $repo#$pr - kept"
      continue
    fi
    drop="$(printf '%s' "$drop" | jq -c --arg p "$pane" '. + [$p]')"
    # The pane is gone; its checkout goes with it - a reviewer checkout that
    # outlives its reviewer is litter. Released before the row is dropped,
    # because the row is where the path is written down.
    reviewer_checkout_release "$repo" "$pr" "$pane"
    c_ok "closed the $who for $repo#$pr (PR $state, pane $pane)"
    reviewers_closed=$((reviewers_closed + 1))
  done < <(_gc_reviewer_candidates "$rows" "$agents")
  # A dry run establishes nothing to write: it closes no pane, drops no
  # stale row and adopts nothing.
  [ "$dry" -eq 1 ] && return 0
  # Every reviewer on the registry or the roster was seen above; a retire
  # count for any other has nobody left to retire. An unreadable registry,
  # an empty roster (a momentary one would reset every 24h clock), or rows
  # that produced no candidate at all prove nothing about who is gone.
  if [ "${#recover[@]}" -eq 0 ] && printf '%s' "$agents" | jq -e '.result.agents | length > 0' >/dev/null 2>&1 \
    && { [ -n "$seen" ] || [ "$(printf '%s' "$rows" | jq 'length' 2>/dev/null)" = 0 ]; }; then
    _gc_retire_prune "$(printf '%s' "$seen" | jq -sc 'map({repo, pr, pane, agent})')"
  fi
  mkdir -p "$(dirname "$rv_file")" 2>/dev/null && printf '%s\n' "$rv_next" > "$rv_file" 2>/dev/null || true
  # The steward's pressure warning names what this sweep stopped; an empty
  # file says nothing was. Best effort: stderr is redirected before the file
  # is opened, so a write that cannot open it stays quiet.
  local idle_last; idle_last="$(_gc_idle_stop_last)"
  mkdir -p "$(dirname "$idle_last")" 2>/dev/null || true
  if [ -n "$rv_what" ]; then printf '%s\n' "$rv_what" 2>/dev/null > "$idle_last" || true
  else : 2>/dev/null > "$idle_last" || true; fi
  [ "${#recover[@]}" -gt 0 ] || printf '%s' "$drop$adopt$attrib" | grep -q '[^][]' || return 0
  reviewers_update "${recover[@]}" --argjson drop "$drop" --argjson adopt "$adopt" --argjson attrib "$attrib" \
    'map(select((.pane as $p | $drop | index($p)) == null))
     | map(. as $row | ([$attrib[] | select(.pane == $row.pane)][0]) as $a
           | if $a != null and (($row.workspace // "") == "") then .workspace = $a.workspace else . end)
     | . as $cur
     | $cur + [$adopt[] | select((.pane as $p | $cur | map(.pane) | index($p)) == null)]' \
    || c_warn "could not update the reviewer registry - stale rows remain"
  return 0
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

# THE ONE TARGETED RETIREMENT: `cel sessions retire-reviewer` and `cel solo
# land` (after its merge) share it, with the same proof the GC sweep uses.
# It never releases a checkout or native log. Prints the result JSON; returns
# 0 retired (eligible on a dry run), 3 protected, 2 unknown, and 4 when this
# PR has no Rex reviewer to retire - none at all, or a Herdr one, which keeps
# its canonical GC path.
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
  local usage='usage: cel sessions retire-reviewer <repo>#<pr> [--focus F | --qa F] [--workspace W] [--dry-run]'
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
  printf '%s\n' "$result"
  return "$rc"
}

# THE FINISHED REVIEWER. A reviewer whose approved verdict is recorded (the
# solo verdict file) for the PR's CURRENT head has nothing left to do until the
# author pushes again - and a push is a new head, which its recorded verdict
# no longer covers. N minutes quiet (gc.reviewer_stop_minutes, default 30;
# ~5 under memory pressure) and its pane goes.
_gc_reviewer_stop_state() { printf '%s' "${CEL_GC_REVIEWER_STOP_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-reviewer-stop.json}"; }

gc_reviewer_stop_minutes() {
  local n="${CEL_GC_REVIEWER_STOP_MIN:-}"
  [[ "$n" =~ ^[0-9]+$ ]] || n="$(cel_config_get gc reviewer_stop_minutes 2>/dev/null || true)"
  [[ "$n" =~ ^[0-9]+$ ]] || n=30
  if boxguard_pressure; then
    local p="${CEL_GC_REVIEWER_STOP_PRESSURE_MIN:-5}"
    [ "$p" -lt "$n" ] && n="$p"
  fi
  printf '%s' "$n"
}

# Reads/writes rv_prev/rv_next from _gc_reviewers. The clock is keyed by pane
# AND head, so a push restarts it.
_gc_reviewer_finished() { # <repo> <pr> <cwd> <repodir> <pane> <status> [focus] [kind]
  local repo="$1" pr="$2" cwd="$3" repodir="$4" pane="$5" now since key out head mins
  case "$6" in idle|done) ;; *) return 1 ;; esac
  out="$(_gc_reviewer_pr_json "$repo" "$pr" "$cwd" "$repodir" headRefOid)" || return 1
  head="$(printf '%s' "$out" | jq -r '.headRefOid // empty' 2>/dev/null)"
  [ -n "$head" ] || return 1
  _gc_verdict_recorded "$repo" "$pr" "$head" "${7:-}" "${8:-}" || return 1
  now="${CEL_GC_NOW:-$(date +%s)}"; key="$pane@$head"
  since="$(printf '%s' "$rv_prev" | jq -r --arg k "$key" '.[$k] // empty')"
  [[ "$since" =~ ^[0-9]+$ ]] && [ "$since" -le "$now" ] || since="$now"
  mins="$(gc_reviewer_stop_minutes)"
  if [ $(( now - since )) -lt $(( mins * 60 )) ]; then
    rv_next="$(printf '%s' "$rv_next" | jq -c --arg k "$key" --argjson n "$since" '.[$k] = $n')"
    return 1
  fi
  return 0
}

# An APPROVED verdict for exactly this head, in any workspace, as `cel solo
# review` records it (solo_review_get, lib/solo.sh) - a finished reviewer
# must not wait for the merge to be closed. An extra agent's is its own
# slot's (`<repo>#<n>/review-<focus>`, `<repo>#<n>/qa-<focus>`). A CHANGES
# verdict is a reviewer waiting on a re-push, and a QA agent's BLOCKED one is
# waiting for what stopped it: closing either would leave the next "pushed -
# re-test" with nobody to read it.
_gc_verdict_recorded() { # <repo> <pr> <head> [focus] [kind]
  local ws wsdir slot=""
  [ -z "${4:-}" ] || slot="$(review_slot "$4" "${5:-review}")"
  while IFS= read -r ws; do
    [ -n "$ws" ] || continue
    wsdir="$(registry_path "$ws" 2>/dev/null)" || continue
    solo_review_get "$wsdir" "$1" "$2" "$slot" | jq -e --arg h "$3" \
      'type == "object" and .verdict == "approved" and .head == $h' >/dev/null 2>&1 && return 0
  done < <(registry_names 2>/dev/null || true)
  return 1
}

# A reviewer that is staying and has no row gets one, with the facts the
# roster gave us and the workspace its live process proves, if any - a row
# without one belongs to no workspace while another also has the repo
# (lib/run.sh _reviewers_here). A recorded one is left exactly as it is: its
# started-at is when it started, not when a sweep noticed it - except that a
# row with no workspace gets the one its process proved.
_gc_reviewers_adopt() { # reads repo/pr/pane/agent/cand from its caller
  [ "$dry" -eq 0 ] || return 0
  if printf '%s' "$cand" | jq -e '.recorded' >/dev/null 2>&1; then
    printf '%s' "$cand" | jq -e '.attributed == true' >/dev/null 2>&1 || return 0
    attrib="$(printf '%s' "$attrib" | jq -c --argjson c "$cand" '. + [{pane:$c.pane, workspace:$c.workspace}]')"
    return 0
  fi
  local ws; ws="$(printf '%s' "$cand" | jq -r '.workspace // ""')"
  local checkout base suffix
  checkout="$(printf '%s' "$cand" | jq -r '.cwd // ""')"
  checkout="$(pane_cwd "$checkout")"
  base="$(reviewer_checkout_path "$repo" "$pr" "${focus:-}" "${kind:-review}")"
  case "$checkout" in
    "$base") ;;
    "$base".round.*)
      suffix="${checkout#"$base.round."}"; suffix="${suffix%%/*}"
      checkout="$base.round.$suffix" ;;
    *) checkout="" ;;
  esac
  adopt="$(printf '%s' "$adopt" | jq -c --arg r "$repo" --arg p "$pr" --arg pane "$pane" --arg f "${focus:-}" --arg k "${kind:-review}" \
    --arg a "$agent" --arg b "${backend:-herdr}" --arg co "$checkout" --arg rd "${repodir:-}" --arg ws "$ws" --argjson t "$(date +%s)" \
    '. + [{repo:$r, pr:$p, pane:$pane, agent:$a, backend:$b, started_at:$t}
      + (if $f != "" then {focus:$f} else {} end)
      + (if $k != "review" then {kind:$k} else {} end)
      + (if $ws != "" then {workspace:$ws} else {} end)
      + (if $co != "" then {checkout:$co} else {} end)
      + (if $rd != "" then {repodir:$rd} else {} end)]')"
  return 0
}

# THE EMPTY PANES. An agent that already QUIT leaves its shell
# behind. Agentless panes also host proxies, scripts, editors and the owner's
# own shells - so "no agent" alone is never enough. A pane is empty only when herdr reports no
# agent, its foreground is a bare interactive shell with no child, it sits in
# a checkout under ~/.herdr/worktrees (or a directory
# that no longer exists), that checkout holds nothing uncommitted or unpushed
# beyond .pi/ and .agent/ scratch, and no layout declared it. Closing a pane
# never removes its worktree; that stays the worktree pass's own decision.
_gc_idle_kept() { # <reason>; reads why/idle_kept/dry/pane from its caller
  why[$1]=$(( ${why[$1]:-0} + 1 )); idle_kept=$((idle_kept + 1))
  [ "$dry" -eq 1 ] && printf '  kept pane %s (%s): %s\n' "$pane" "$cwd" "$1"
  return 0
}

_gc_worktree_clean() { # <dir> -> 0 when nothing but .pi/.agent scratch is unsaved
  local st up
  st="$(git -C "$1" status --porcelain --untracked-files=all 2>/dev/null)" || return 1
  st="$(printf '%s\n' "$st" | grep -Ev '^.. "?\.(pi|agent)/' | grep . || true)"
  up="$(git -C "$1" rev-list HEAD --not --remotes 2>/dev/null)" || return 1
  [ -z "$st" ] && [ -z "$up" ]
}

_gc_shell_children() { # <shell-pid> -> one command name per child process
  [[ "$1" =~ ^[0-9]+$ ]] && [ -d "/proc/$1" ] || return 1
  ps -o comm= --ppid "$1" 2>/dev/null || true
}

_gc_idle_panes() { # <dry> <pane-list-json>; sets idle_closed
  local dry="$1" panes="$2" row pane cwd label info name inwt n
  local -A why=()
  idle_closed=0
  local idle_kept=0
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS=$'\x1f' read -r pane cwd label \
      <<< "$(printf '%s' "$row" | jq -r '[.pane_id, (.cwd // ""), (.label // "")] | join("\u001f")')" || true
    [ -n "$pane" ] || continue
    case "$pane" in rex/*) _gc_idle_kept unknown; continue;; esac
    cwd="$(pane_cwd "$cwd")"
    # A layout names the panes it owns (services, dash, pr-watch, notes);
    # herdr carries that name as the label. A named pane was meant to stay.
    if [ -n "$label" ]; then _gc_idle_kept declared; continue; fi
    case "$cwd" in "$HOME"/.herdr/worktrees/*) inwt=1 ;; *) inwt=0 ;; esac
    info="$(lock_spawn "${lock_fd:-}" herdr pane process-info --pane "$pane" 2>/dev/null)" \
      && name="$(printf '%s' "$info" | jq -er '.result.process_info
        | if (.foreground_processes | length) == 1
             and .foreground_processes[0].pid == .shell_pid
             and (.foreground_processes[0].name | IN("zsh", "bash", "sh", "fish"))
          then "" else ([.foreground_processes[]?.name] | first // "unknown") end')" \
      || { _gc_idle_kept unknown; continue; }
    # The foreground group misses a background or stopped job ('sleep 100 &',
    # a suspended editor): the shell is in front, but it is not idle.
    if [ -z "$name" ]; then
      name="$(_gc_shell_children "$(printf '%s' "$info" | jq -r '.result.process_info.shell_pid')")" \
        || { _gc_idle_kept unknown; continue; }
      name="${name%%$'\n'*}"
    fi
    if [ -n "$name" ]; then
      if [ "$inwt" -eq 1 ]; then _gc_idle_kept "running $name"; else _gc_idle_kept service; fi
      continue
    fi
    [ "$inwt" -eq 1 ] || { _gc_idle_kept "owner shell"; continue; }
    if [ -d "$cwd" ] && ! _gc_worktree_clean "$cwd"; then _gc_idle_kept dirty; continue; fi
    if [ "$dry" -eq 1 ]; then
      printf '  would close empty pane %s (%s)\n' "$pane" "$cwd"
      idle_closed=$((idle_closed + 1)); continue
    fi
    if lock_spawn "${lock_fd:-}" herdr pane close "$pane" >/dev/null 2>&1; then
      c_ok "closed empty pane $pane ($cwd)"
      idle_closed=$((idle_closed + 1))
    else
      c_warn "could not close pane $pane - kept"; _gc_idle_kept refused
    fi
  done < <(printf '%s' "$panes" | jq -c '.result.panes[]? | select((.agent // "") == "")')
  local parts="" r
  for r in "${!why[@]}"; do parts="${parts:+$parts, }${why[$r]} $r"; done
  printf 'gc: %s %d empty panes, kept %d%s\n' "$([ "$dry" -eq 1 ] && printf 'would close' || printf closed)" \
    "$idle_closed" "$idle_kept" "${parts:+: $parts}"
  return 0
}

# The last sweep's stops, one line - the finished reviewers it closed - read
# by the steward's pressure warning so it can name what was done rather than
# promise it.
_gc_idle_stop_last() { printf '%s' "${CEL_GC_IDLE_STOP_LAST:-${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-idle-stop-last.txt}"; }

# REVIEWER CHECKOUTS, LONG AFTER THEIR REVIEW. A finished reviewer's checkout
# is kept on purpose (`cel run reviewer` for its PR brings it back) and a live
# reviewer's is never touched, so the checkouts under <reviews> (lib/run.sh
# reviewer_checkout_path) only ever grew - by the hundred. One goes when every
# one of these is a fact:
#   - gc can name it: a directory directly under <reviews>, not a symlink, a
#     git checkout (linked worktree or private clone) of a repo a registered
#     workspace declares, named <repo>-pr-<n>[-<kind>-<focus>][.round.<x>];
#   - no reviewer of that PR is recorded (reviewers.json), and no pane, and no
#     process of this user - its cwd or an open file - is in it (only this
#     user's processes are visible in /proc; one whose cwd or files cannot be
#     read keeps every checkout, bar a zombie, a system process
#     _gc_unreadable_is_system names, and smbd, which keeps only a checkout
#     inside, equal to or containing a share it exports: _gc_unreadable_occupies);
#   - its PR is merged or closed, asked of the repo's own forge as the
#     reviewer pass asks (GitHub by its declared owner/name, Forgejo through
#     forge_pr_view), the answer naming exactly that PR, and closed - an
#     ISO-8601 instant from 2000 on (_gc_rc_epoch) - more than
#     CEL_REVIEW_CHECKOUT_KEEP_DAYS days ago (default 3); unreadable is kept;
#   - nothing in it is its own: no untracked or modified file (ignored build
#     output is not), no commit only it has, and a private clone proves it is
#     the PR's - one that cannot is kept and named;
#   - no retained Rex retirement packet cites it (#284's evidence rule,
#     rex_reviewer_checkout_preserved).
# The pass reads all this once to choose; then, under the agent launch lock
# a reviewer's start holds, _gc_rc_final asks every question again right
# before the remove. A linked worktree goes by a plain `git worktree remove`,
# which itself refuses one that changed since; a private clone by rm. The
# verdicts and evidence in the workspace (.cel/reviews, .cel/solo-reviews.json)
# are never touched.
# ONE PASS IS BOUNDED: at most CEL_GC_REVIEW_CHECKOUT_CAP (default 30)
# checkouts are asked of the forge per pass, oldest first. What the forge said
# is remembered (gc-review-checkouts.json) only to skip asking again - an open
# PR for an hour, a recent close until its window ends; a removal always rests
# on a fresh answer.
_gc_rc_state() { printf '%s' "${CEL_GC_REVIEW_CHECKOUT_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-review-checkouts.json}"; }

# Every path under <prefix> that a process of this user has as its cwd or holds
# open, one find over /proc. A pid that has gone is nothing; a zombie has no
# files; any other process whose cwd or files cannot be read fails the read,
# unless _gc_unreadable_occupies tolerates it - unknown is never "unused". The
# paths a tolerated one may occupy (smbd's shares) that overlap <prefix> come
# out as "smbd:<pid><TAB><share>" lines: one may be above <prefix>.
_gc_open_paths() { # <prefix> -> "<proc link><TAB><target>" lines, or fail
  local pids pid err out line pat="$1" rc args=() s occ=""
  # Called right before a removal too: the shares are read afresh.
  local -A seen=()
  local _GC_SMB_STATE="" _GC_SMB_SHARES=""
  if pids="$(pgrep -u "$(id -u)" 2>/dev/null)"; then :; else
    rc=$?; [ "$rc" -eq 1 ] && return 0
    return 1
  fi
  for pid in $pids; do args+=("/proc/$pid/cwd" "/proc/$pid/fd"); done
  # -lname takes a glob: the prefix is matched literally.
  pat="${pat//\\/\\\\}"; pat="${pat//\*/\\*}"; pat="${pat//\?/\\?}"; pat="${pat//\[/\\[}"
  err="$(mktemp)" || return 1
  out="$(LC_ALL=C find "${args[@]}" -maxdepth 1 \( -lname "$pat" -o -lname "$pat/*" -o -lname "$pat (deleted)" \) \
    -printf '%p\t%l\n' 2>"$err")"
  while IFS= read -r line; do
    [[ "$line" =~ /proc/([0-9]+)/ ]] || { rm -f -- "$err"; return 1; }
    pid="${BASH_REMATCH[1]}"
    case "$line" in *'No such file or directory'*) continue ;; esac
    [ -z "${seen[$pid]:-}" ] || continue
    seen[$pid]=1
    _gc_pid_exists "$pid" && _gc_alive "$pid" || continue
    _gc_unreadable_occupies "$pid" || { rm -f -- "$err"; return 1; }
    while IFS= read -r s; do
      [ -n "$s" ] && _gc_overlaps "$1" "$s" && occ="${occ}smbd:$pid"$'\t'"$s"$'\n'
    done <<< "$_GC_OCCUPIES"
  done < "$err"
  rm -f -- "$err"
  [ -z "$out" ] || printf '%s\n' "$out"
  [ -z "$occ" ] || printf '%s' "$occ"
}

_gc_rc_in() { # <dir> <paths, one per line> -> 0 when one is <dir> or below it
  local p
  while IFS= read -r p; do
    p="${p% (deleted)}"
    case "$p" in "$1"|"$1"/*) return 0 ;; esac
  done <<< "$2"
  return 1
}

# Every repo every registered workspace declares, by the real path of its
# clone (repos/<r> may be a symlink to a clone elsewhere).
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

# Whose checkout this is: the one declared repo whose clone it is a worktree
# of (a private clone: whose name it carries), and the PR its name gives.
# Anything else - not a checkout's top level, no repo or two of them, a name
# that is not <repo>-pr-<n>... - fails, and is kept.
_gc_rc_identify() { # <checkout> <clones> -> wsdir<US>repo<US>pr<US>common-git-dir ("" for a private clone)
  local d="$1" b="${1##*/}" gitdir common real="" cl ws r rest n=0 hit=""
  gitdir="$(git -C "$d" rev-parse --absolute-git-dir 2>/dev/null)" \
    && common="$(git -C "$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    && [ "$(git -C "$d" rev-parse --show-toplevel 2>/dev/null)" = "$d" ] || return 1
  if [ "$gitdir" = "$common" ]; then
    [ "$gitdir" = "$d/.git" ] || return 1
  else
    real="$(readlink -f -- "$(dirname "$common")" 2>/dev/null)" || return 1
  fi
  while IFS=$'\t' read -r cl ws r; do
    [ -n "$r" ] || continue
    case "$b" in "$r"-pr-*) ;; *) continue ;; esac
    [ -z "$real" ] || [ "$cl" = "$real" ] || continue
    rest="${b#"$r"-pr-}"
    [[ "$rest" =~ ^([1-9][0-9]*)($|-(review|qa)-.|\.round\.) ]] || continue
    n=$((n + 1)); hit="$ws"$'\x1f'"$r"$'\x1f'"${BASH_REMATCH[1]}"
  done <<< "$2"
  [ "$n" -eq 1 ] || return 1
  printf '%s\x1f%s\n' "$hit" "$([ -z "$real" ] || printf '%s' "$common")"
}

# What only this checkout holds: an untracked or modified file (ignored build
# output is not its own), or a retained Rex retirement packet citing it.
# Prints "<reason><US><what it holds>" and succeeds when either vetoes; an
# unreadable status is a veto too. GIT_OPTIONAL_LOCKS=0: reading the status
# must not write the index.
_gc_rc_holds() { # <checkout>
  local st n first
  st="$(GIT_OPTIONAL_LOCKS=0 git -C "$1" status --porcelain --untracked-files=all 2>/dev/null)" \
    || { printf 'unknown\x1f\n'; return 0; }
  if [ -n "$st" ]; then
    n="$(printf '%s\n' "$st" | grep -c .)"
    first="$(printf '%s\n' "$st" | head -3 | cut -c4- | paste -sd, - | sed 's/,/, /g')"
    printf 'unique\x1f%s (%s untracked or modified: %s%s)\n' "$1" "$n" "$first" "$([ "$n" -le 3 ] || printf ', ...')"
    return 0
  fi
  if rex_reviewer_checkout_preserved "$1"; then printf 'evidence\x1f\n'; return 0; fi
  return 1
}

# A commit only this checkout has. A reviewer runs read-only git, so this is
# the belt to that brace: HEAD that no branch, tag or remote reaches and that
# is not the PR's head, made here (its reflog says commit/merge/...); and in a
# private clone, any branch commit no remote has. 0 has, 1 not, 2 unknown.
_gc_rc_own_commits() { # <checkout> <pr head> <common git dir, "" for a private clone>
  local head out gitdir
  head="$(git -C "$1" rev-parse --verify -q HEAD 2>/dev/null)" || return 2
  if [ -z "$3" ]; then
    out="$(git -C "$1" rev-list -n1 --branches --tags --not --remotes 2>/dev/null)" || return 2
    [ -z "$out" ] || return 0
  fi
  [ "$head" != "$2" ] || return 1
  out="$(git -C "$1" rev-list -n1 HEAD --not --branches --tags --remotes 2>/dev/null)" || return 2
  [ -n "$out" ] || return 1
  gitdir="$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null)" || return 2
  [ -f "$gitdir/logs/HEAD" ] || return 1
  grep -qE $'\t''(commit|merge|cherry-pick|rebase|revert|am)' "$gitdir/logs/HEAD"
}

# A PRIVATE CLONE IS NAMED BY ITS DIRECTORY ALONE, so before it goes it must
# also prove it is that PR's: its HEAD is the PR's head or an ancestor of it,
# or its origin is the repo's (the url the workspace declares, or its clone's
# origin).
_gc_rc_clone_is_pr() { # <checkout> <wsdir> <repo> <pr head>
  local u want
  if [ -n "$4" ] && git -C "$1" merge-base --is-ancestor HEAD "$4" 2>/dev/null; then return 0; fi
  u="$(git -C "$1" remote get-url origin 2>/dev/null)" && [ -n "$u" ] || return 1
  want="$(ws_repo_get "$2" "$3" url 2>/dev/null)" || want=""
  [ -n "$want" ] && [ "$u" = "$want" ] && return 0
  want="$(git -C "$2/repos/$3" remote get-url origin 2>/dev/null)" || want=""
  [ -n "$want" ] && [ "$u" = "$want" ]
}

# WHEN THE PR CLOSED, as an instant the forge stated: an ISO-8601 date-time
# (Z or a numeric offset) from 2000 on. `date -d` reads "now", "@0" and
# "1 year ago" too, and Forgejo's zero time (0001-01-01) parses as ancient -
# each would read as closed long ago. Anything else fails: kept.
_gc_rc_epoch() { # <timestamp> -> seconds since the epoch, or fail
  local e
  [[ "$1" =~ ^([0-9]{4})-[0-9]{2}-[0-9]{2}T[0-9:]{8}(\.[0-9]+)?(Z|[+-][0-9:]{5})$ ]] || return 1
  [ "$((10#${BASH_REMATCH[1]}))" -ge 2000 ] || return 1
  e="$(date -d "$1" +%s 2>/dev/null)" && [[ "$e" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$e"
}

# THE LAST WORD, run right before the removal and adjacent to it - nothing
# else runs between these checks and the remove. Every veto of the pass is
# taken again here: the directory is still itself (no symlink, the same
# checkout of the same repo and PR), no reviewer of the PR is recorded, no
# pane stands in it (a fresh roster), no process has its cwd or an open file
# in it (a fresh /proc walk - of this user's processes only: another uid's
# are not visible, and are not ours to wait on), it holds nothing of its own,
# no commit only it has, and a private clone proves it is the PR's. A dry run
# stops before the remove. Prints "<reason><US><detail>" and fails on a keep.
# The caller holds the agent launch lock around it (_gc_review_checkouts).
_gc_rc_final() { # <checkout> <identity> <clones> <pr head> <dry>
  local d="$1" ident="$2" wsdir repo pr common rows out oc=0
  IFS=$'\x1f' read -r wsdir repo pr common <<< "$ident"
  [ -d "$d" ] && [ ! -L "$d" ] && [ "$(readlink -f -- "$d" 2>/dev/null)" = "$d" ] \
    || { printf 'unresolved\x1f\n'; return 1; }
  [ "$(_gc_rc_identify "$d" "$3")" = "$ident" ] || { printf 'unresolved\x1f\n'; return 1; }
  rows="$(reviewers_rows 2>/dev/null)" || { printf 'unknown\x1f\n'; return 1; }
  if printf '%s' "$rows" | jq -e --arg r "$repo" --arg p "$pr" 'any(.[]; .repo == $r and (.pr | tostring) == $p)' >/dev/null 2>&1; then
    printf 'reviewer\x1f\n'; return 1
  fi
  if _reviewer_checkout_occupant "$d" >/dev/null; then printf 'live\x1f\n'; return 1; fi
  out="$(_gc_open_paths "$d")" && [ -z "$out" ] || { printf 'live\x1f\n'; return 1; }
  if out="$(_gc_rc_holds "$d")"; then printf '%s\n' "$out"; return 1; fi
  _gc_rc_own_commits "$d" "$4" "$common" || oc=$?
  case "$oc" in
    0) printf 'unique\x1f%s (commits no branch, tag or remote has)\n' "$d"; return 1 ;;
    2) printf 'unknown\x1f\n'; return 1 ;;
  esac
  if [ -z "$common" ] && ! _gc_rc_clone_is_pr "$d" "$wsdir" "$repo" "$4"; then
    printf 'unproven\x1f%s (a private clone neither at %s#%s'"'"'s head nor cloned from %s)\n' "$d" "$repo" "$pr" "$repo"
    return 1
  fi
  [ "$5" -eq 0 ] || return 0
  if [ -n "$common" ]; then
    git --git-dir="$common" worktree remove "$d" >/dev/null 2>&1 || { printf 'refused\x1f\n'; return 1; }
  else
    rm -rf -- "$d" || { printf 'refused\x1f\n'; return 1; }
  fi
}

_gc_rc_size() { # <KiB> -> human size
  numfmt --to=iec --from-unit=1024 "$1" 2>/dev/null || printf '%sK' "$1"
}

_gc_rc_keep() { # <reason>; reads d/dry, counts into rc_why
  rc_why[$1]=$(( ${rc_why[$1]:-0} + 1 ))
  [ "$dry" -eq 1 ] && printf '  kept review checkout %s: %s\n' "$d" "$1"
  return 0
}

# A keep the final check or _gc_rc_holds printed: "<reason><US><detail>";
# a detail names something the owner may want, and is listed at the end.
_gc_rc_note() { # <result>; reads d/dry, writes rc_why/rc_own
  local reason detail
  IFS=$'\x1f' read -r reason detail <<< "$1"
  [ -n "$detail" ] && rc_own+=("$detail")
  _gc_rc_keep "${reason:-unknown}"
}

_gc_rc_blind() { # <reason>: nothing could be proven this pass
  c_warn "review checkouts: $1 - every one kept"
  rc_fragment=", review checkouts kept ($1)"
}

# THE SAME LOCK A REVIEWER'S LAUNCH HOLDS. `cel run` (lib/run.sh cmd_run)
# holds <rex state>/launch.lock from its roster check through
# reviewer_checkout_make to the agent standing in its pane, so a reviewer
# being started for this PR right now either finishes first - and the final
# check sees its row, its pane or its process - or waits until the remove is
# done and makes a fresh checkout. Not had within CEL_GC_LAUNCH_LOCK_WAIT
# seconds (default 10): the checkout is kept as busy. Opened here, released by
# _gc_rc_unlock; never inherited by what the final check spawns (lock_spawn).
_gc_rc_lock() { # sets rc_lfd, or fails
  local ld
  ld="$(_rex_state)" && (umask 077 && mkdir -p -- "$ld") 2>/dev/null || return 1
  exec {rc_lfd}>>"$ld/launch.lock" || return 1
  flock -w "${CEL_GC_LAUNCH_LOCK_WAIT:-10}" "$rc_lfd" && return 0
  exec {rc_lfd}>&-; rc_lfd=""
  return 1
}
_gc_rc_unlock() { [ -z "${rc_lfd:-}" ] || { flock -u "$rc_lfd"; exec {rc_lfd}>&-; rc_lfd=""; }; }

_gc_review_checkouts() { # <dry>; sets rc_removed rc_kib rc_fragment
  local dry="$1" dir rows roster panes open shares clones cache='{}' now days cap looked=0 f
  local d ident wsdir repo pr common cstate cached_at cclosed old out state ts head closed kib age res frc rc_lfd=""
  local -A rc_why=()
  local -a rc_own=() items=()
  rc_removed=0 rc_kib=0 rc_fragment=", 0 review checkouts removed"
  dir="$(_run_review_dir)"
  [ -d "$dir" ] || return 0
  dir="$(readlink -f -- "$dir")" || return 0
  days="${CEL_REVIEW_CHECKOUT_KEEP_DAYS:-3}"; [[ "$days" =~ ^[0-9]+$ ]] || days=3
  cap="${CEL_GC_REVIEW_CHECKOUT_CAP:-30}"; [[ "$cap" =~ ^[1-9][0-9]*$ ]] || cap=30
  now="$(date +%s)"
  rows="$(reviewers_rows 2>/dev/null)" || { _gc_rc_blind "the reviewer registry is unreadable"; return 0; }
  roster="$(lock_spawn "${lock_fd:-}" cel_agent_list 2>/dev/null)" \
    && printf '%s' "$roster" | jq -e '.result.agents | type == "array"' >/dev/null 2>&1 \
    && panes="$(printf '%s' "$roster" | jq -r '.result.agents[] | .cwd // "" | strings')" \
    || { _gc_rc_blind "the agent roster is unreadable"; return 0; }
  open="$(_gc_open_paths "$dir")" || { _gc_rc_blind "cannot read every process's cwd and open files"; return 0; }
  # smbd's shares overlap the reviews dir, so one may contain a checkout.
  shares="$(printf '%s' "$open" | awk -F'\t' '$1 ~ /^smbd:/' | cut -f2-)"
  open="$(printf '%s' "$open" | awk -F'\t' '$1 !~ /^smbd:/' | cut -f2-)"
  clones="$(_gc_rc_clones)"
  f="$(_gc_rc_state)"
  if [ -s "$f" ]; then cache="$(jq -c 'if type == "object" then . else {} end' "$f" 2>/dev/null)" || cache='{}'; fi
  [ -n "$cache" ] || cache='{}'
  # Oldest first: the longest-settled checkouts go first under the cap.
  mapfile -t items < <(stat -c $'%Y\t%n' -- "$dir"/*/ 2>/dev/null | sort -n | cut -f2-)
  for d in "${items[@]}"; do
    d="${d%/}"
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    ident="$(_gc_rc_identify "$d" "$clones")" || { _gc_rc_keep unresolved; continue; }
    IFS=$'\x1f' read -r wsdir repo pr common <<< "$ident"
    if printf '%s' "$rows" | jq -e --arg r "$repo" --arg p "$pr" 'any(.[]; .repo == $r and (.pr | tostring) == $p)' >/dev/null 2>&1; then
      _gc_rc_keep reviewer; continue
    fi
    if _gc_rc_in "$d" "$panes" || _gc_rc_in "$d" "$open" || _gc_overlaps "$d" "$shares"; then _gc_rc_keep live; continue; fi
    cstate=- cached_at=0 cclosed=0
    IFS=$'\x1f' read -r cstate cached_at cclosed < <(printf '%s' "$cache" | jq -r --arg k "$d" \
      '.[$k] // {} | [(.state // "-"), (.at // 0 | tostring), (.closed // 0 | tostring)] | join("\u001f")')
    [[ "$cached_at" =~ ^[0-9]+$ ]] || cached_at=0
    [[ "$cclosed" =~ ^[0-9]+$ ]] || cclosed=0
    if [ "$cstate" = OPEN ] && [ "$cached_at" -le "$now" ] && [ $((now - cached_at)) -lt 3600 ]; then _gc_rc_keep open-pr; continue; fi
    old=0
    case "$cstate" in
      MERGED|CLOSED) [ $((now - cclosed)) -lt $((days * 86400)) ] && { _gc_rc_keep recent; continue; }; old=1 ;;
    esac
    # Known settled long ago: what it holds is read before the forge is asked
    # again, so a checkout kept for its own files spends no lookup per pass.
    if [ "$old" -eq 1 ] && res="$(_gc_rc_holds "$d")"; then _gc_rc_note "$res"; continue; fi
    if [ "$looked" -ge "$cap" ]; then _gc_rc_keep deferred; continue; fi
    looked=$((looked + 1))
    state=UNKNOWN ts="" head=""
    if out="$(_gc_forge_pr_json "$wsdir" "$repo" "$wsdir/repos/$repo" "$pr" state,closedAt,mergedAt,headRefOid verify)"; then
      IFS=$'\x1f' read -r state ts head < <(printf '%s' "$out" | jq -r \
        'def s: if type == "string" then . else "" end;
         [(.state | s), ((.closedAt | s) as $c | if $c != "" then $c else (.mergedAt | s) end), (.headRefOid | s)] | join("\u001f")' 2>/dev/null) \
        || state=UNKNOWN
    fi
    case "$state" in
      OPEN)
        cache="$(printf '%s' "$cache" | jq -c --arg k "$d" --argjson at "$now" '.[$k] = {state:"OPEN", at:$at}')"
        _gc_rc_keep open-pr; continue ;;
      MERGED|CLOSED)
        closed="$(_gc_rc_epoch "$ts")" || { _gc_rc_keep unknown; continue; }
        cache="$(printf '%s' "$cache" | jq -c --arg k "$d" --arg s "$state" --argjson at "$now" --argjson c "$closed" \
          '.[$k] = {state:$s, at:$at, closed:$c}')" ;;
      *) _gc_rc_keep unknown; continue ;;
    esac
    [ $((now - closed)) -ge $((days * 86400)) ] || { _gc_rc_keep recent; continue; }
    kib="$(du -sk -- "$d" 2>/dev/null | cut -f1)"; [[ "$kib" =~ ^[0-9]+$ ]] || kib=0
    age=$(( (now - closed) / 86400 ))
    # Every veto again, adjacent to the remove (_gc_rc_final). A real removal
    # holds the launch lock around it; a dry run takes no lock and removes
    # nothing, but asks the same questions.
    frc=0
    if [ "$dry" -eq 1 ]; then
      res="$(lock_spawn "${lock_fd:-}" _gc_rc_final "$d" "$ident" "$clones" "$head" 1)" || frc=$?
    elif _gc_rc_lock; then
      res="$(lock_spawn "${lock_fd:-} $rc_lfd" _gc_rc_final "$d" "$ident" "$clones" "$head" 0)" || frc=$?
      _gc_rc_unlock
    else
      res=$'busy\x1f' frc=1
    fi
    if [ "$frc" -ne 0 ]; then
      case "$res" in refused*) c_warn "$d: git worktree remove refused - kept" ;; esac
      _gc_rc_note "$res"; continue
    fi
    if [ "$dry" -eq 1 ]; then
      c_ok "would remove review checkout $d ($repo#$pr $state ${age}d ago, ~$(_gc_rc_size "$kib"))"
    else
      c_ok "removed review checkout $d ($repo#$pr $state ${age}d ago, ~$(_gc_rc_size "$kib") freed)"
    fi
    rc_removed=$((rc_removed + 1)) rc_kib=$((rc_kib + kib))
  done
  if [ "$dry" -eq 0 ]; then
    # Only the answers about checkouts still here are worth remembering.
    local keep; keep="$(for d in "${items[@]}"; do d="${d%/}"; [ -d "$d" ] && printf '%s\n' "$d"; done | jq -Rsc 'split("\n") | map(select(length > 0))')"
    mkdir -p "$(dirname "$f")" 2>/dev/null \
      && printf '%s' "$cache" | jq -c --argjson e "$keep" 'with_entries(select(.key as $k | $e | index($k)))' | _gc_state_write "$f" \
      || true
  fi
  local r parts="" kept=0
  for r in reviewer live busy open-pr recent unknown unique unproven evidence deferred refused unresolved; do
    [ "${rc_why[$r]:-0}" -gt 0 ] || continue
    parts="${parts:+$parts, }${rc_why[$r]} $r"; kept=$((kept + rc_why[$r]))
  done
  printf 'gc: review checkouts: %s %d (~%s), kept %d%s\n' "$([ "$dry" -eq 1 ] && printf 'would remove' || printf removed)" \
    "$rc_removed" "$(_gc_rc_size "$rc_kib")" "$kept" "${parts:+ ($parts)}"
  for r in "${rc_own[@]}"; do c_warn "review checkout kept - look at it: $r"; done
  if [ "$dry" -eq 1 ]; then rc_fragment=", $rc_removed review checkouts would be removed (~$(_gc_rc_size "$rc_kib"))"
  else rc_fragment=", $rc_removed review checkouts removed (~$(_gc_rc_size "$rc_kib") freed)"; fi
  return 0
}

# EVERY REGISTERED REPO, WHEREVER ITS CLONE AND ITS WORKTREES LIVE. A
# workspace's repos/<r> may be a symlink to a clone elsewhere (~/code/<r>), and
# that clone's worktrees may sit beside it, in /tmp, anywhere - the herdr and
# solo passes never look there. So every repo every registered workspace
# declares is taken by the REAL path of its clone (one clone once, however
# many workspaces name it), and every linked worktree `git worktree list`
# records for it that no other pass owns is a candidate under the solo rules:
# a MERGED or CLOSED PR for its exact head, clean and landed, no live process
# and no agent. Before those rules, whatever a tree holds, these keep it - in
# every pass, herdr and solo trees too, unless marked (repo):
#   owner              it is under ~/orca/workspaces, the owner's own tool's;
#                      gc never removes anything there (any pass, any record)
#   follow-main owned  a local-* tree: a product's follow-main loop makes one
#                      per main commit and retires them itself
#   claimed            something else has it: it CONTAINS the owner root,
#                      another worktree, a clone, a workspace or its
#                      registered repos/<r>, or the review checkouts (ignored
#                      files are not "dirty", so a remove would take them);
#                      it IS a registered checkout; git has it locked; or
#                      (repo) a pane or agent sits in it - all paths compared
#                      as given and resolved, and an unreadable pane list
#                      claims every repo tree
#   detached           no branch: no PR can speak for its head
# A record whose directory is gone is stale: `git worktree prune --expire`
# clears it once its git admin files are _GC_PRUNE_GRACE old, and a dry run
# names it. A stale record whose parent directory is missing too is kept (an
# unmounted disk or share, a dangling symlink: the tree may come back), as is
# an owner's. Prune clears every due record of a clone at once, so a due
# record of either kind keeps all of that clone's.
_GC_PRUNE_GRACE=7.days.ago
_gc_owner_roots() { printf '%s\n' "$HOME/orca/workspaces"; }
_gc_is_owner() { # <dir>
  local root rr real
  real="$(readlink -f -- "$1" 2>/dev/null)" || real="$1"
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    if [ -n "${_GC_RUN:-}" ] && [ -n "${_GC_OWNER_RR[$root]+x}" ]; then rr="${_GC_OWNER_RR[$root]}"
    else
      rr="$(readlink -f -- "$root" 2>/dev/null)" || rr="$root"
      [ -z "${_GC_RUN:-}" ] || _GC_OWNER_RR["$root"]="$rr"   # one resolution per gc run
    fi
    case "$1" in "$root"|"$root"/*|"$rr"|"$rr"/*) return 0;; esac
    case "$real" in "$root"|"$root"/*|"$rr"|"$rr"/*) return 0;; esac
  done < <(_gc_owner_roots)
  return 1
}
_gc_is_follow_main() { case "${1##*/}" in local-?*) return 0;; esac; return 1; }

# One realpath for the whole list; per path when its answer does not line up.
_gc_paths_both() { # paths on stdin -> each as given and resolved, one per line
  local p r i
  local -a ps=() rs=()
  while IFS= read -r p; do [ -z "$p" ] || ps+=("$p"); done
  [ "${#ps[@]}" -gt 0 ] || return 0
  mapfile -t rs < <(realpath -m -- "${ps[@]}" 2>/dev/null)
  for i in "${!ps[@]}"; do
    p="${ps[$i]}"
    printf '%s\n' "$p"
    if [ "${#rs[@]}" -eq "${#ps[@]}" ]; then r="${rs[$i]}"
    else r="$(realpath -m -- "$p" 2>/dev/null)" || continue; fi
    [ "$r" != "$p" ] && printf '%s\n' "$r"
  done
  return 0
}

# The lists _gc_contains_other and _gc_occupied read, as _gc_index_paths
# lookups; rebuilt whenever a list changed since the last build.
_gc_claim_index() {
  local src="${gc_checkouts:-}"$'\x1e'"${gc_inner:-}"$'\x1e'"${gc_claims:-}"
  [ "${_GC_IX_SRC-$'\x1d'}" != "$src" ] || return 0
  declare -gA _GC_IX_CO=() _GC_IX_IN=() _GC_IX_CL=()
  _gc_index_paths _GC_IX_CO 1 "${gc_checkouts:-}"
  _gc_index_paths _GC_IX_IN 0 "${gc_inner:-}"
  _gc_index_paths _GC_IX_CL 1 "${gc_claims:-}"
  _GC_IX_SRC="$src"
}

# 0 when <dir> (as given or resolved) is something else's: equal to or above a
# registered checkout, strictly above any other path gc knows of. Reads
# gc_checkouts/gc_inner from cmd_gc (_gc_repo_discover). Every row.
_gc_contains_other() { # <dir>
  local d="$1" r p x
  _gc_realpath_m_var r "$d" || r="$d"
  if [ -n "$d" ] && [ -n "$r" ]; then
    _gc_claim_index
    for x in "$d" "$r"; do
      [ -z "${_GC_IX_CO[$x]+x}" ] && [ -z "${_GC_IX_IN[$x]+x}" ] || return 0
    done
    return 1
  fi
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    for x in "$d" "$r"; do case "$p" in "$x"|"$x"/*) return 0;; esac; done
  done <<< "${gc_checkouts:-}"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    for x in "$d" "$r"; do case "$p" in "$x"/*) return 0;; esac; done
  done <<< "${gc_inner:-}"
  return 1
}

# 0 when a pane or agent sits in <dir>, or nobody can say. Reads
# gc_claims/gc_claims_known from cmd_gc. Repo rows.
_gc_occupied() { # <dir>
  local d="$1" r p x
  [ "${gc_claims_known:-0}" = 1 ] || return 0
  _gc_realpath_m_var r "$d" || r="$d"
  if [ -n "$d" ] && [ -n "$r" ]; then
    _gc_claim_index
    [ -z "${_GC_IX_CL[$d]+x}" ] && [ -z "${_GC_IX_CL[$r]+x}" ] || return 0
    return 1
  fi
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    for x in "$d" "$r"; do case "$p" in "$x"|"$x"/*) return 0;; esac; done
  done <<< "${gc_claims:-}"
  return 1
}

# Every LINKED worktree git records for a clone (the first record is the main
# working tree, the clone itself) as "<path><US><locked 0|1><US><stale 0|1>",
# each NUL-terminated, then "ok". No "ok": git could not say - which is not a
# clone with no worktrees.
_gc_repo_list() { # <common-git-dir>
  local -a f=()
  local x path="" locked=0 stale=0 n=0
  mapfile -d '' -t f < <(git --git-dir="$1" worktree list --porcelain -z 2>/dev/null && printf 'ok\0')
  [ "${#f[@]}" -gt 0 ] && [ "${f[-1]}" = ok ] || return 1
  unset 'f[-1]'
  for x in "${f[@]}" ""; do
    case "$x" in
      "worktree "*) path="${x#worktree }" locked=0 stale=0 ;;
      locked|"locked "*) locked=1 ;;
      prunable|"prunable "*) stale=1 ;;
      "") [ -n "$path" ] || continue
          n=$((n + 1))
          [ "$n" -eq 1 ] || printf '%s\x1f%s\x1f%s\0' "$path" "$locked" "$stale"
          path="" ;;
    esac
  done
  printf 'ok\0'
}

_gc_repo_clones() { # reads _GC_CLONES -> "<common git dir><TAB><ws>/<repo><TAB><clone>" per clone, once
  local cl wsdir r c label seen=$'\n'
  while IFS=$'\t' read -r cl wsdir r; do
    [ -n "$cl" ] || continue
    c="$(git -C "$cl" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
      && c="$(readlink -f -- "$c" 2>/dev/null)" || c=""
    label="$(ws_name "$wsdir" 2>/dev/null)" || label=""
    label="${label:-${wsdir##*/}}/$r"
    if [ -n "$c" ]; then
      case "$seen" in *$'\n'"$c"$'\n'*) continue;; esac
      seen="$seen$c"$'\n'
    fi
    printf '%s\t%s\t%s\n' "$c" "$label" "$cl"
  done <<< "${_GC_CLONES:-}"
}

# Appends every repo worktree no other pass owns to cmd_gc's candidates, and
# records each repo's worktrees as "<kind><US><path><US><outcome key>" lines:
# row (this pass), seen (the herdr or solo pass's, under its dir), review (the
# review-checkout pass's) or stale. Fills the claim lists _gc_contains_other
# and _gc_occupied read.
_gc_repo_discover() { # reads/writes cmd_gc's candidates, managed, repo_*, gc_*
  local -A seen=()
  local -a recs=()
  local d r rd common label clone rec p lk st i kind key cw all="" cl wsdir rp ws
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    seen["$d"]="$d"
    r="$(readlink -f -- "$d" 2>/dev/null)" && seen["$r"]="$d"
  done < <(_gc_cand_dirs; printf '%s' "$managed")
  rd="$(readlink -f -- "$(_run_review_dir)" 2>/dev/null)" || rd=""
  # Registered checkouts: each clone, by its real path and as repos/<r>.
  gc_checkouts="$(while IFS=$'\t' read -r cl wsdir rp; do
      [ -n "$cl" ] && printf '%s\n%s\n' "$cl" "$wsdir/repos/$rp"
    done <<< "${_GC_CLONES:-}" | _gc_paths_both)"
  gc_claims="" gc_claims_known=0
  if [ "${all_panes_ok:-0}" = 1 ] \
    && cw="$(printf '%s' "$all_panes" | jq -r '.result.panes[]?.cwd | strings')" \
    && gc_claims="$cw" \
    && cw="$(printf '%s' "$agents" | jq -r '.result.agents[]?.cwd | strings')"; then
    gc_claims="$(printf '%s\n%s\n' "$gc_claims" "$cw" | _gc_paths_both)" gc_claims_known=1
  fi
  while IFS=$'\t' read -r common label clone; do
    [ -n "$label" ] || continue
    recs=()
    [ -z "$common" ] || mapfile -d '' -t recs < <(_gc_repo_list "$common")
    if [ "${#recs[@]}" -eq 0 ] || [ "${recs[-1]}" != ok ]; then
      c_warn "$label: cannot list the worktrees of $clone - none of them looked at"
      continue
    fi
    unset 'recs[-1]'
    i="${#repo_label[@]}"
    repo_label+=("$label") repo_clone+=("$clone") repo_common+=("$common") repo_wts+=("")
    for rec in "${recs[@]}"; do
      IFS=$'\x1f' read -r p lk st <<< "$rec"
      all="$all$p"$'\n'
      r="$(readlink -f -- "$p" 2>/dev/null)" || r="$p"
      key="$p"
      if [ "$st" = 1 ]; then kind=stale
      elif [ -n "${seen[$p]+x}" ]; then kind=seen key="${seen[$p]}"
      elif [ -n "${seen[$r]+x}" ]; then kind=seen key="${seen[$r]}"
      elif [ -n "$rd" ] && [[ "$r" == "$rd"/* ]]; then kind=review
      else
        kind=row; seen["$p"]="$p"; seen["$r"]="$p"
        candidates+="$p"$'\x1f\x1f'true$'\x1f'true$'\n'
      fi
      repo_wts[i]+="$kind"$'\x1f'"$p"$'\x1f'"$key"$'\n'
    done
  done < <(_gc_repo_clones)
  # What no tree may contain: every other worktree and candidate, the owner
  # roots, the review checkouts and every registered workspace.
  gc_inner="$( { printf '%s' "$all"; _gc_cand_dirs; printf '%s' "$managed"
      _gc_owner_roots; _run_review_dir; printf '\n'
      while IFS= read -r ws; do [ -z "$ws" ] || registry_path "$ws" 2>/dev/null; printf '\n'; done < <(registry_names 2>/dev/null)
    } | _gc_paths_both)"
  return 0
}

# What `git worktree prune --expire` would clear in a clone, by recorded path,
# one per line; a record whose path git does not say is "?<id>".
_gc_prune_due() { # <common-git-dir>
  local out line id g
  out="$(git --git-dir="$1" worktree prune -n -v --expire "$_GC_PRUNE_GRACE" 2>&1)" || return 1
  while IFS= read -r line; do
    case "$line" in "Removing worktrees/"*) ;; *) continue;; esac
    id="${line#Removing worktrees/}"; id="${id%%: *}"
    if g="$(cat -- "$1/worktrees/$id/gitdir" 2>/dev/null)" && [ -n "$g" ]; then printf '%s\n' "${g%/.git}"
    else printf '?%s\n' "$id"; fi
  done <<< "$out"
  return 0
}
_gc_prune_held() { # <due list> -> 0 when a due record is an owner's, lost its parent, or is unnamed
  local p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$p" in "?"*) return 0;; esac
    _gc_is_owner "$p" && return 0
    [ -d "$(dirname -- "$p")" ] || return 0
  done <<< "$1"
  return 1
}

# Stale records go with `git worktree prune --expire`, which re-checks each
# itself, and clears every due record of a clone at once - so what is due is
# asked of git right before, and a due record that must stay keeps them all.
# A record counts as pruned only once git no longer lists it.
_gc_repo_prune() { # reads cmd_gc's dry and repo_*; sets pruned
  local i kind p key lk st cwd gc_row rec due
  local -a stale=() recs=()
  local -A listed=() isdue=()
  pruned=0
  for i in "${!repo_common[@]}"; do
    stale=()
    while IFS=$'\x1f' read -r kind p key; do
      [ "$kind" = stale ] || continue
      cwd="$p" gc_row="$p"
      if _gc_is_owner "$p"; then _gc_keep owner
      elif [ ! -d "$(dirname -- "$p")" ]; then _gc_keep parent-missing
      else stale+=("$p"); fi
    done <<< "${repo_wts[$i]}"
    [ "${#stale[@]}" -gt 0 ] || continue
    if ! due="$(_gc_prune_due "${repo_common[$i]}")" || _gc_prune_held "$due"; then
      c_warn "${repo_label[$i]}: ${#stale[@]} stale worktree record(s) kept - prune would also clear an owner's record or one whose parent directory is missing (or git cannot say)"
      for p in "${stale[@]}"; do cwd="$p" gc_row="$p"; _gc_keep stale; done
      continue
    fi
    isdue=()
    while IFS= read -r p; do [ -z "$p" ] || isdue["$p"]=1; done <<< "$due"
    if [ "$dry" -eq 1 ]; then
      for p in "${stale[@]}"; do
        if [ -n "${isdue[$p]+x}" ]; then printf '  would prune stale entry %s\n' "$p"; GC_OUTCOME["$p"]=pruned; pruned=$((pruned + 1))
        else cwd="$p" gc_row="$p"; _gc_keep stale; fi   # younger than the grace
      done
      continue
    fi
    [ "${#isdue[@]}" -eq 0 ] || git --git-dir="${repo_common[$i]}" worktree prune --expire "$_GC_PRUNE_GRACE" 2>/dev/null \
      || c_warn "${repo_label[$i]}: git worktree prune failed"
    recs=() listed=()
    mapfile -d '' -t recs < <(_gc_repo_list "${repo_common[$i]}")
    if [ "${#recs[@]}" -gt 0 ] && [ "${recs[-1]}" = ok ]; then
      unset 'recs[-1]'
      for rec in "${recs[@]}"; do IFS=$'\x1f' read -r p lk st <<< "$rec"; listed["$p"]=1; done
    else
      for p in "${stale[@]}"; do listed["$p"]=1; done   # cannot tell: none counted
    fi
    for p in "${stale[@]}"; do
      if [ -n "${listed[$p]+x}" ]; then cwd="$p" gc_row="$p"; _gc_keep stale
      else GC_OUTCOME["$p"]=pruned; pruned=$((pruned + 1)); c_ok "pruned stale worktree record $p"; fi
    done
  done
}

_gc_repo_render() { # <repo json> -> its one line
  printf '%s' "$1" | jq -r '
    (if .dry then "would be " else "" end) as $w
    | "\(.label) (\(.clone)): \(.total) worktree\(if .total == 1 then "" else "s" end), \(.removed) \($w)removed"
      + (if .pruned > 0 then ", \(.pruned) stale entr\(if .pruned == 1 then "y" else "ies" end) \($w)pruned" else "" end)
      + (if .review > 0 then ", \(.review) left to the review-checkout pass" else "" end)
      + (if (.kept | length) > 0 then "; kept " + ([.kept[] | "\(.n) \(.r)"] | join(", ")) else "" end)'
}

# One line per repo with any worktree besides its clone: how many, what went,
# and why each of the rest stayed - and the same, as JSON, for cel doctor.
_gc_repo_report() { # reads cmd_gc's dry and repo_*; sets GC_REPOS_JSON
  local i kind p key o obj r total kept none=0
  local -A n=()
  GC_REPOS_JSON='[]'
  for i in "${!repo_common[@]}"; do
    n=() total=0
    while IFS=$'\x1f' read -r kind p key; do
      [ -n "$kind" ] || continue
      total=$((total + 1))
      if [ "$kind" = review ]; then o=review; else o="${GC_OUTCOME[$key]:-unknown}"; fi
      n["$o"]=$(( ${n["$o"]:-0} + 1 ))
    done <<< "${repo_wts[$i]}"
    [ "$total" -gt 0 ] || { none=$((none + 1)); continue; }
    kept='[]'
    for r in "${_GC_KEPT_REASONS[@]}" unknown; do
      [ "${n["$r"]:-0}" -gt 0 ] || continue
      kept="$(printf '%s' "$kept" | jq -c --arg r "$r" --argjson n "${n["$r"]}" '. + [{r:$r, n:$n}]')"
    done
    obj="$(jq -cn --arg l "${repo_label[$i]}" --arg c "${repo_clone[$i]}" --argjson t "$total" \
      --argjson rm "${n[removed]:-0}" --argjson pr "${n[pruned]:-0}" --argjson rv "${n[review]:-0}" \
      --argjson k "$kept" --argjson dry "$dry" \
      '{label:$l, clone:$c, total:$t, removed:$rm, pruned:$pr, review:$rv, kept:$k, dry:($dry == 1)}')"
    GC_REPOS_JSON="$(printf '%s' "$GC_REPOS_JSON" | jq -c --argjson o "$obj" '. + [$o]')"
    printf 'gc: %s\n' "$(_gc_repo_render "$obj")"
  done
  [ "$none" -eq 0 ] || printf 'gc: %d more registered repo(s) with no worktree besides the clone\n' "$none"
  return 0
}

# cmd_gc's candidates: one "<dir>\x1f<workspace>\x1f<solo true|false>\x1f<repo
# true|false>" record per line, built in bash - a jq per worktree to append to
# a JSON array cost hundreds of process starts a tick.
_gc_cand_dirs() { # reads cmd_gc's candidates -> one dir per line
  local d rest
  while IFS=$'\x1f' read -r d rest; do [ -z "$d" ] || printf '%s\n' "$d"; done <<< "${candidates:-}"
}

# ── the keep-decision cache ──────────────────────────────────────────────────
#
# A KEPT WORKTREE IS NOT RE-ASKED WHAT CANNOT HAVE CHANGED. Most of a sweep's
# cost was asking GitHub, for every one of ~165 worktrees every tick, about
# PRs that had not moved. The cache keeps what the keep rule read for a
# worktree it KEPT as open-pr, no-pr or unlanded, and reuses it only while
# every input it was derived from is unchanged:
#   - path, and whether it is a solo/repo worktree (which PR rule applies)
#   - the branch (symbolic-ref --short HEAD) and HEAD's commit
#   - the remote default's commit (repo_default_ref): ancestry and the
#     unlanded count are relative to it
#   - the PR state, which lives on the forge: one listing per clone per sweep
#     of its most recently updated PRs (any open, close, merge, reopen or push
#     bumps updated_at) must show NO PR for the branch updated since the
#     entry was read, and must reach back past that moment; a listing that
#     fails, or a forge gh cannot list, means no entry of that clone is used.
#   - and the entry is at most _GC_CACHE_MAX_AGE old, whatever else holds.
# What is cached: the PR state, HEAD's ancestry of the default, whether the
# forge attested this exact head merged, the unlanded commit count and the
# last commit time. NOT cached, read every sweep as before: ownership,
# claims, symlinks, processes, the gitdir and its lock, detached HEAD, and
# the working tree's status (an edit or an untracked file changes no ref and
# no index, so nothing cheaper can stand for it). The 2-day UNLANDED warning
# is judged against the clock every sweep.
# NEVER A REMOVAL ON THE CACHE'S WORD: an entry is only ever written for a
# row that was kept, and a row the cached facts would let through to the
# removal checks is re-read in full - PR state and all - first.
_GC_CACHE_MAX_AGE="${CEL_GC_CACHE_MAX_AGE:-21600}"
_GC_CACHE_SKEW=600   # seconds of clock and listing lag allowed for
_gc_cache_file() { printf '%s' "${CEL_GC_CACHE_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/cel/gc-cache.json}"; }
_gc_cache_load() { # fills _GC_CACHE (path -> record) from the file; an unreadable one is empty
  local f p rec
  declare -gA _GC_CACHE=() _GC_CACHE_NEW=() _GC_FEED=() _GC_FEED_OK=() _GC_DEF=()
  f="$(_gc_cache_file)"
  [ -s "$f" ] || return 0
  while IFS=$'\t' read -r p rec; do
    [ -n "$p" ] && _GC_CACHE["$p"]="$rec"
  done < <(jq -r '(.rows // {}) | to_entries[]
      | [.key, ([.value.solo, .value.branch, .value.head, .value.defsha, .value.state, .value.at,
                 .value.anc, .value.merged, .value.n, .value.last] | map(tostring) | join("\u001f"))]
      | @tsv' "$f" 2>/dev/null)
  return 0
}
_gc_cache_save() { # writes the rows this sweep kept and read (_GC_CACHE_NEW), atomically
  local f tmp="" p
  f="$(_gc_cache_file)"
  mkdir -p "$(dirname "$f")" && tmp="$(mktemp "$f.tmp.XXXXXX")" || return 0
  if for p in "${!_GC_CACHE_NEW[@]}"; do printf '%s\t%s\n' "$p" "${_GC_CACHE_NEW[$p]}"; done \
      | jq -Rn '{version: 1, rows: ([inputs | split("\t") | {key: .[0], value: (.[1] | split("\u001f")
          | {solo: .[0], branch: .[1], head: .[2], defsha: .[3], state: .[4], at: .[5],
             anc: .[6], merged: .[7], n: .[8], last: .[9]})}] | from_entries)}' > "$tmp"; then
    mv -f -- "$tmp" "$f" || rm -f -- "$tmp"
  else
    rm -f -- "$tmp"
  fi
  return 0
}
# The remote default of a clone and its commit, once per sweep: refs/remotes
# are the clone's, shared by all its worktrees. Empty when it cannot be said.
_gc_cache_def() { # <common> <dir> -> sets r_def r_defsha
  if [ -z "${_GC_DEF[$1]+x}" ]; then
    local def sha=""
    def="$(repo_default_ref "$2")" && sha="$(git -C "$2" rev-parse --verify --quiet "$def^{commit}" 2>/dev/null)" || def=""
    _GC_DEF["$1"]="$def"$'\x1f'"$sha"
  fi
  IFS=$'\x1f' read -r r_def r_defsha <<< "${_GC_DEF[$1]}"
}
# The clone's PRs by last update, once per sweep: "<head branch>\t<epoch>" lines.
_gc_feed() { # <common> <dir> -> 0 with _GC_FEED[common] read, 1 when the forge did not answer
  if [ -z "${_GC_FEED_OK[$1]+x}" ]; then
    local out
    if out="$(_gc_gh "$2" api graphql -F owner='{owner}' -F name='{repo}' -f query='query($owner: String!, $name: String!) {
        repository(owner: $owner, name: $name) { pullRequests(first: 100, orderBy: {field: UPDATED_AT, direction: DESC}) {
          nodes { headRefName updatedAt } } } }' \
        --jq '.data.repository.pullRequests.nodes[] | [.headRefName, (.updatedAt | fromdateiso8601)] | @tsv' 2>/dev/null)"; then
      _GC_FEED_OK["$1"]=1 _GC_FEED["$1"]="$out"
    else
      _GC_FEED_OK["$1"]=0
    fi
  fi
  [ "${_GC_FEED_OK[$1]}" = 1 ]
}
# 0 when no PR of <branch> can have changed since <at>.
_gc_feed_quiet() { # <common> <dir> <branch> <at>
  local ref t n=0 oldest="" since=$(( $4 - _GC_CACHE_SKEW ))
  # an entry dated in the future (a clock that stepped back) is no entry
  [ "$4" -le "$EPOCHSECONDS" ] && [ $(( EPOCHSECONDS - $4 )) -lt "$_GC_CACHE_MAX_AGE" ] || return 1
  _gc_feed "$1" "$2" || return 1
  while IFS=$'\t' read -r ref t; do
    [ -n "$ref" ] || continue
    [[ "$t" =~ ^[0-9]+$ ]] || return 1
    n=$((n + 1)) oldest="$t"
    [ "$ref" = "$3" ] && [ "$t" -ge "$since" ] && return 1
  done <<< "${_GC_FEED[$1]}"
  # a full page that does not reach back to <at> may have missed the branch's PR
  [ "$n" -lt 100 ] || [ "$oldest" -lt "$since" ] || return 1
  return 0
}
# The row's key facts and, when every one of them matches a cached entry whose
# PRs are quiet, that entry's facts. Sets r_branch r_head r_def r_defsha, the
# c_* facts (empty: not known) and r_hit 1|0; r_key 1 when the row can be cached.
_gc_cache_row() { # <dir> <common> <solo true|false>
  local rec solo branch head defsha
  r_hit=0 r_key=0 r_branch="" r_head="" r_def="" r_defsha=""
  c_state="" c_at="" c_anc="" c_merged="" c_n="" c_last="" c_status="" c_status_ok=""
  r_branch="$(git -C "$1" symbolic-ref --quiet --short HEAD 2>/dev/null)" \
    && r_head="$(git -C "$1" rev-parse --verify HEAD 2>/dev/null)" || return 0
  _gc_cache_def "$2" "$1"
  [ -n "$r_def" ] && [ -n "$r_defsha" ] || return 0
  r_key=1
  rec="${_GC_CACHE[$1]:-}"
  [ -n "$rec" ] || return 0
  IFS=$'\x1f' read -r solo branch head defsha c_state c_at c_anc c_merged c_n c_last <<< "$rec"
  if [ "$solo" = "$3" ] && [ "$branch" = "$r_branch" ] && [ "$head" = "$r_head" ] && [ "$defsha" = "$r_defsha" ] \
    && [[ "$c_state" =~ ^(MERGED|CLOSED|OPEN|NONE)$ && "$c_at" =~ ^[0-9]+$ ]] \
    && _gc_feed_quiet "$2" "$1" "$r_branch" "$c_at"; then
    r_hit=1
  else
    c_state="" c_at="" c_anc="" c_merged="" c_n="" c_last=""
  fi
}
_gc_cache_keep() { # <dir> <solo true|false>: the row was kept; remember what was read
  [ "$r_key" = 1 ] && [[ "$c_state" =~ ^(MERGED|CLOSED|OPEN|NONE)$ ]] || return 0
  _GC_CACHE_NEW["$1"]="$2"$'\x1f'"$r_branch"$'\x1f'"$r_head"$'\x1f'"$r_defsha"$'\x1f'"$c_state"$'\x1f'"$c_at"$'\x1f'"$c_anc"$'\x1f'"$c_merged"$'\x1f'"$c_n"$'\x1f'"$c_last"
}
_gc_cache_status() { # <dir> -> the porcelain status, read once per row
  if [ -z "$c_status_ok" ]; then
    if c_status="$(git -C "$1" status --porcelain --untracked-files=all 2>/dev/null)"; then c_status_ok=1; else c_status_ok=0; fi
  fi
  [ "$c_status_ok" = 1 ]
}
# _gc_landed_clean on a row with key facts, filling the c_* facts it reads.
_gc_cache_landed_clean() { # <dir> <state>
  local pr rc=0
  _gc_cache_status "$1" || return 1
  [ -z "$c_status" ] || return 1
  if [ -z "$c_anc" ]; then
    git -C "$1" merge-base --is-ancestor HEAD "$r_def" 2>/dev/null || rc=$?
    case "$rc" in 0) c_anc=1;; 1) c_anc=0;; esac
  fi
  [ "$c_anc" = 1 ] && return 0
  [ "$2" = MERGED ] || return 1
  if [ -z "$c_merged" ]; then
    pr="$(_gc_gh "$1" pr view --json state,headRefOid 2>/dev/null)" || return 1
    rc=0
    printf '%s' "$pr" | jq -e --arg h "$r_head" '.state == "MERGED" and .headRefOid == $h' >/dev/null 2>&1 || rc=$?
    case "$rc" in 0) c_merged=1;; 1) c_merged=0;; *) return 1;; esac
  fi
  [ "$c_merged" = 1 ]
}
# _gc_flag_unlanded on a row with key facts.
_gc_cache_flag_unlanded() { # <dir>
  local d="$1"
  [[ "$c_n" =~ ^[0-9]+$ ]] || c_n="$(git -C "$d" rev-list --count "$r_def..HEAD" 2>/dev/null)" || c_n="?"
  [[ "$c_last" =~ ^[0-9]+$ ]] || c_last="$(git -C "$d" log -1 --format=%ct 2>/dev/null)" || c_last="?"
  [ "$c_status_ok" = 1 ] || { c_status_ok=""; _gc_cache_status "$d"; }
  if [ "$c_n" = "?" ] || [ "$c_last" = "?" ] || [ "$c_status_ok" != 1 ]; then
    [ "$c_n" != "?" ] || c_n=""
    [ "$c_last" != "?" ] || c_last=""
    c_warn "UNKNOWN: cannot inspect $d - kept"; return 0
  fi
  [[ "$c_n" =~ ^[0-9]+$ && "$c_last" =~ ^[0-9]+$ ]] || return 0
  [ "$c_n" -gt 0 ] || [ -n "$c_status" ] || return 0
  [ $(( EPOCHSECONDS - c_last )) -ge 172800 ] || return 0
  c_warn "UNLANDED: $d holds $c_n commit(s) or uncommitted changes, last commit 2d+ ago - keep or explicitly discard it"
}

cmd_gc() ( # [--reap <hours>] [--orphans] [--box] [--dry-run]; subshell owns lock descriptors
  local reap_hours="" dry=0 orphans=0 box=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --reap)
        [ $# -ge 2 ] && [[ "$2" =~ ^[1-9][0-9]*$ ]] || die "cel gc: --reap requires a positive whole number of hours"
        reap_hours="$2"; shift 2 ;;
      --orphans) orphans=1; shift ;;
      --box) box=1; shift ;;
      --dry-run) dry=1; shift ;;
      *) die "cel gc: unknown argument '$1' (want --reap <hours>, --orphans, --box, --dry-run)" ;;
    esac
  done

  # THE PROCESS SWEEP IS ITS OWN VERB, deliberately not a stage of the
  # worktree GC. The worktree GC needs herdr, gh and the registry lock, and
  # skips itself entirely when any of them is unavailable - which is
  # the state a box is in precisely when it is covered in orphans. A sweep of
  # processes nobody owns needs none of that, so it must not inherit the
  # reasons not to run.
  if [ "$orphans" -eq 1 ]; then
    local out
    out="$(orphans_reap "$([ "$dry" -eq 1 ] && printf -- --dry-run)")"
    if [ -z "$out" ]; then printf 'no orphans\n'; return 0; fi
    printf '%s\n' "$out"
    return 0
  fi

  # The Rust build cache needs nothing the worktree pass needs, so it is not
  # skipped with it (lib/rt.sh rt_gc_target).
  # shellcheck source=lib/rt.sh
  . "${BASH_SOURCE[0]%/*}/rt.sh"
  rt_gc_target "$dry"

  have herdr && have jq && have gh && have flock || die "cel gc: herdr, jq, gh and flock are required"

  # A missing registry or failed roster is not an empty fleet. The registry
  # lock is held on an inherited descriptor for the whole of this
  # subshell, so anything spawned from here - every herdr call, any of which
  # may start a daemon that never exits - is spawned through lock_spawn.
  local lock_fd names ws wsdir roster ids agents panes ws_id cwd state row
  [ -f "$CEL_REGISTRY" ] && [ -r "$CEL_REGISTRY" ] || { c_warn "registry unavailable - GC skipped"; return 0; }
  exec {lock_fd}>"$CEL_REGISTRY.lock" || { c_warn "registry lock unavailable - GC skipped"; return 0; }
  flock -n "$lock_fd" || { c_warn "registry busy - GC skipped"; return 0; }
  names="$(registry_names 2>/dev/null)" || { c_warn "registry unreadable - GC skipped"; return 0; }
  roster="$(lock_spawn "${lock_fd:-}" herdr workspace list 2>/dev/null)" \
    && ids="$(printf '%s' "$roster" | jq -er '.result.workspaces | if type == "array" and all(.[]; .workspace_id | type == "string" and length > 0) then map(.workspace_id) | join("\n") else error("invalid workspace list") end')" \
    && agents="$(lock_spawn "${lock_fd:-}" cel_agent_list 2>/dev/null)" \
    && printf '%s' "$agents" | jq -e '.result.agents | type == "array" and all(.[]; (.cwd | type == "string") and (.pane_id | type == "string") and (.agent_status | type == "string"))' >/dev/null \
    || { c_warn "herdr discovery unavailable - GC skipped"; return 0; }

  local removed=0 reaped=0 kept=0 reviewers_closed=0 managed=$'\n' candidates=''
  local -a reviewers_protected=()
  local gc_row="" gc_claims="" gc_claims_known=0 gc_checkouts="" gc_inner="" all_panes_ok=0 pruned=0
  local -a repo_label=() repo_clone=() repo_common=() repo_wts=()
  _gc_keep_reset; _gc_cwd_reset
  _GC_CLONES="$(_gc_rc_clones)"
  # NEVER SILENT: announce the sweep up front, so a slow run is
  # distinguishable from a hung one.
  printf 'gc: sweeping %d workspace(s)%s\n' "$(printf '%s\n' "$names" | grep -c . || true)" \
    "$([ "$dry" -eq 1 ] && printf ' (dry run)')" >&2
  # The panes whose agent is gone entirely. Its own roster read: the
  # agent list omits exactly the panes this pass is for.
  local all_panes idle_closed=0
  if all_panes="$(lock_spawn "${lock_fd:-}" herdr pane list 2>/dev/null)" \
    && printf '%s' "$all_panes" | jq -e '.result.panes | type == "array"' >/dev/null; then
    all_panes_ok=1
    _gc_idle_panes "$dry" "$all_panes"
  else
    c_warn "pane list unavailable - empty panes kept"
  fi
  # Complete discovery BEFORE removing anything. A failed pane read must not
  # make its worktree look orphaned to a later pass.
  while IFS= read -r ws_id; do
    [ -n "$ws_id" ] || continue
    panes="$(lock_spawn "${lock_fd:-}" herdr pane list --workspace "$ws_id" 2>/dev/null)" && _gc_panes_known "$panes" \
      || { c_warn "pane discovery unavailable - GC skipped"; return 0; }
    cwd="$(printf '%s' "$panes" | jq -r '.result.panes[0].cwd')"
    case "$cwd" in "$HOME"/.herdr/worktrees/*) ;; *) continue;; esac
    managed="$managed$cwd"$'\n'
    _gc_panes_settled "$panes" || { gc_row="$cwd"; _gc_keep busy; gc_row=""; continue; }
    candidates+="$cwd"$'\x1f'"$ws_id"$'\x1f'false$'\x1f'false$'\n'
  done <<< "$ids"
  local d
  for d in "$HOME"/.herdr/worktrees/*/*; do
    [ -d "$d" ] || continue
    case "$managed" in *$'\n'"$d"$'\n'*) continue;; esac
    candidates+="$d"$'\x1f\x1f'false$'\x1f'false$'\n'
  done
  # A SOLO AGENT'S OWN WORKTREES (<ws>/.cel/solo/<product>/<branch>). They
  # must show a MERGED or CLOSED PR for their exact head: a clean worktree
  # with no PR yet may be one the agent has only just made.
  local sp sd
  while IFS= read -r ws; do
    [ -n "$ws" ] || continue
    wsdir="$(registry_path "$ws" 2>/dev/null)" || continue
    for sp in $(ws_product_names "$wsdir" 2>/dev/null); do
      while IFS= read -r sd; do
        [ -n "$sd" ] && candidates+="$sd"$'\x1f\x1f'true$'\x1f'false$'\n'
      done < <(ws_solo_worktrees "$wsdir" "$sp")
    done
  done <<< "$names"
  # EVERY OTHER WORKTREE OF EVERY REGISTERED REPO, wherever it lives (above
  # _gc_owner_roots).
  _gc_repo_discover

  local solo_wt repo_wt
  local r_hit r_key r_branch r_head r_def r_defsha c_state c_at c_anc c_merged c_n c_last c_status c_status_ok
  # one realpath and one owner-root resolution per run, not per row
  local _GC_RUN=1; local -A _GC_REALM=() _GC_OWNER_RR=()
  _gc_realpath_prefill "$(_gc_cand_dirs)"
  _gc_cache_load
  while IFS=$'\x1f' read -r cwd ws_id solo_wt repo_wt; do
    [ -n "$cwd" ] || continue
    gc_row="$cwd"
    # Before any other rule, whatever the tree holds and whichever pass found
    # it: the owner's, follow-main's, and what something else claims.
    if _gc_is_owner "$cwd"; then _gc_keep owner; continue; fi
    if _gc_is_follow_main "$cwd"; then _gc_keep "follow-main owned"; continue; fi
    if _gc_contains_other "$cwd"; then _gc_keep claimed; continue; fi
    if [ "$repo_wt" = true ] && _gc_occupied "$cwd"; then _gc_keep claimed; continue; fi
    [ "$(readlink -f "$cwd" 2>/dev/null)" = "$cwd" ] || { _gc_keep symlink; continue; }
    if [ -z "$ws_id" ] && _gc_has_process "$cwd"; then _gc_keep live; continue; fi
    # No force removal: Git/herdr must still refuse newly dirty work. Only
    # linked Git worktrees qualify, never an ordinary repository in this dir.
    local gitdir common
    gitdir="$(git -C "$cwd" rev-parse --absolute-git-dir 2>/dev/null)" \
      && common="$(git -C "$cwd" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
      && [ "$gitdir" != "$common" ] || { _gc_keep unlanded; continue; }
    # A lock is someone's claim, whatever would do the removing.
    if [ -e "$gitdir/locked" ]; then _gc_keep claimed; continue; fi
    if ! git -C "$cwd" symbolic-ref --quiet HEAD >/dev/null 2>&1; then _gc_keep detached; continue; fi
    # The PR state and what follows from it: from the keep cache while every
    # input it was read from is unchanged (_gc_cache_row), else asked afresh.
    _gc_cache_row "$cwd" "$common" "$solo_wt"
    if [ "$r_hit" = 1 ]; then
      state="$c_state"
    else
      c_at="$EPOCHSECONDS"
      if [ "$solo_wt" = true ]; then state="$(_gc_solo_pr_state "$cwd")"; else state="$(_gc_pr_state "$cwd")"; fi
      c_state="$state"
    fi
    case "$state" in MERGED|CLOSED|NONE) ;; *) _gc_cache_keep "$cwd" "$solo_wt"; _gc_keep open-pr; continue;; esac
    [ "$solo_wt" != true ] || [ "$state" != NONE ] || { _gc_cache_keep "$cwd" "$solo_wt"; _gc_keep no-pr; continue; }
    if [ "$r_key" != 1 ]; then
      _gc_landed_clean "$cwd" "$state" || { _gc_flag_unlanded "$cwd"; _gc_keep unlanded; continue; }
    elif ! _gc_cache_landed_clean "$cwd" "$state"; then
      _gc_cache_flag_unlanded "$cwd"; _gc_cache_keep "$cwd" "$solo_wt"; _gc_keep unlanded; continue
    elif [ "$r_hit" = 1 ]; then
      # NEVER A REMOVAL ON THE CACHE'S WORD: everything it supplied is read
      # again before the removal checks below.
      if [ "$solo_wt" = true ]; then state="$(_gc_solo_pr_state "$cwd")"; else state="$(_gc_pr_state "$cwd")"; fi
      case "$state" in MERGED|CLOSED|NONE) ;; *) _gc_keep open-pr; continue;; esac
      [ "$solo_wt" != true ] || [ "$state" != NONE ] || { _gc_keep no-pr; continue; }
      _gc_landed_clean "$cwd" "$state" || { _gc_flag_unlanded "$cwd"; _gc_keep unlanded; continue; }
    fi
    # Re-read the exact managed workspace; an orphan must have NO live agent
    # at its path. Unknown/blocked/working never age out of either veto.
    if [ -n "$ws_id" ]; then
      panes="$(lock_spawn "${lock_fd:-}" herdr pane list --workspace "$ws_id" 2>/dev/null)" \
        && _gc_panes_settled "$panes" \
        && [ "$(printf '%s' "$panes" | jq -r '.result.panes[0].cwd')" = "$cwd" ] \
        || { _gc_keep busy; continue; }
    fi
    agents="$(lock_spawn "${lock_fd:-}" cel_agent_list 2>/dev/null)" \
      && _gc_agents_removable "$agents" "$cwd" "$names" \
      || { _gc_keep unidentified "$cwd"; continue; }
    if [ -z "$ws_id" ] && _gc_has_process_live "$cwd"; then _gc_keep live; continue; fi
    if [ "$dry" -eq 1 ]; then
      c_ok "would remove ${ws_id:-orphan} ($cwd, PR $state, settled and landed clean)"
    elif [ -n "$ws_id" ]; then
      lock_spawn "${lock_fd:-}" herdr worktree remove --workspace "$ws_id" >/dev/null \
        || { c_warn "$ws_id: worktree remove refused"; _gc_keep refused; continue; }
      c_ok "removed $ws_id ($cwd)"
    else
      git --git-dir="$common" worktree remove "$cwd" 2>/dev/null \
        || { c_warn "$cwd: worktree remove refused"; _gc_keep refused; continue; }
      c_ok "removed orphan $cwd"
    fi
    removed=$((removed+1)) GC_OUTCOME["$cwd"]=removed
  done <<< "$candidates"
  gc_row=""
  _gc_cache_save
  _gc_repo_prune
  _gc_repo_report
  [ -z "$reap_hours" ] || _gc_reap "$reap_hours" "$dry" "$agents" "$names"
  # THE REVIEWERS, which no pass here ever looked at: a reviewer runs in the
  # orchestrator's own checkout, so the worktree filter above skips it, and
  # the orphan reaper does not want it either - it has a live owner. Seven of
  # them, six for merged PRs, were most of a `box memory low` warning.
  _gc_reviewers "$dry" "$agents"
  # Their checkouts, once the PR is long settled: after the reviewer pass,
  # so a reviewer it closed has no row or pane left to keep one.
  local rc_removed=0 rc_kib=0 rc_fragment=""
  _gc_review_checkouts "$dry"
  # AFTER the worktree pass, deliberately: a freed worktree may have been the
  # last reference to a cache entry, and sweeping first would leave that entry
  # behind for another fortnight. `cel gc` is unchanged without --box.
  local box_line="" box_rc=0
  if [ "$box" -eq 1 ]; then box_sweep "$dry" || box_rc=$?; box_line="$(box_summary_fragment)"; fi
  local stale_fragment=""
  [ "$pruned" -eq 0 ] || stale_fragment=", $pruned stale worktree records $([ "$dry" -eq 0 ] || printf 'would be ')pruned"
  printf 'gc: %d worktrees removed, %d reviewers closed%s, %d agents reaped, %d kept%s%s%s%s%s\n' \
    "$removed" "$reviewers_closed" "$(_gc_reviewers_protected_fragment)" "$reaped" "$kept" "$(_gc_kept_line summary)" "$stale_fragment" "$rc_fragment" "$box_line" \
    "$([ "$dry" -eq 1 ] && printf ' (dry run)')"
  # A BLIND GC MUST NOT LOOK LIKE AN IDLE ONE. Naming the directories is the
  # difference between "nothing to do" and "I cannot see anything".
  if [ "${GC_KEPT[unidentified]:-0}" -gt 0 ]; then
    c_warn "unidentified agents kept: ${GC_UNIDENTIFIED[*]}"
  fi
  _gc_kept_save
  return "$box_rc"
)
