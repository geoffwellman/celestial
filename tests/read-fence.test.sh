# shellcheck shell=bash
# b302 (a4): a read of agents.yaml, workspace.yaml, workspace.local.yaml or config.yaml that goes round the
# noting readers (lib/manifest.sh _mq, lib/yaml.sh _yqr/_yqr_ws/_yaml_with, lib/config.sh cel_config_yq) is named
# here. A raw `yq` on one of those files, in lib/ or bin/cel, is a violation unless it is in the list below with
# the reason it may stay raw. The list is kept honest the other way too: an entry that matches nothing fails.
#
# What this sees: a `yq` command (not a function such as _yqr, whose name ends in yq) whose own line names one
# of the four files, CEL_MANIFEST, or a config.yaml section a launch reads (subagents, core). A read through a
# variable the line does not name is not seen: a line scan's limit. The noting readers are the rule for those.
source "$CEL_ROOT/lib/common.sh"

# name | the text a line must contain | why the read may stay raw
_RF_EXCEPT=(
  "lib/manifest.sh|yq \"\$@\" \"\$CEL_MANIFEST\"|the fallback of _mq itself: it notes its own failure"
  "lib/install.sh|.base_tools|install reads its tool list to install tools; no launch and no judgement of an agent depends on it"
  "lib/ws.sh|.tools // []|the workspace's tool install list, read by ws sync; not a launch setting"
  "lib/doctor.sh|.setup[]?|doctor's setup check: names the commands a workspace declares; no launch reads it"
  "lib/doctor.sh|select(.name == \\\$n)|doctor's check that a named repo or product exists; it prints a finding, it launches nothing"
  "lib/doctor.sh|yq . \"\$path/workspace.yaml\"|doctor's parse check of a workspace file; it prints a finding, it launches nothing"
)

# The violations under <root>: "file:line:text" for each raw yq on a launch file that no entry above allows.
_rf_violations() { # <root>
  local root="$1" f rel n text ex hit
  local -a files=("$root"/lib/*.sh "$root"/bin/cel)
  for f in "${files[@]}"; do
    [ -f "$f" ] || continue
    rel="${f#"$root"/}"
    while IFS= read -r hit; do
      n="${hit%%:*}"; text="${hit#*:}"
      [[ "$text" =~ ^[[:space:]]*# ]] && continue
      case "$text" in
        *agents.yaml*|*CEL_MANIFEST*|*workspace.yaml*|*workspace.local.yaml*|*config.yaml*) ;;
        *subagents*|*'.core //'*) ;;
        *) continue ;;
      esac
      local allowed=0
      for ex in "${_RF_EXCEPT[@]}"; do
        [ "${ex%%|*}" = "$rel" ] || continue
        local want="${ex#*|}"; want="${want%|*}"
        case "$text" in *"$want"*) allowed=1; break ;; esac
      done
      [ "$allowed" = 1 ] || printf '%s:%s:%s\n' "$rel" "$n" "$text"
    done < <(grep -nE '(^|[^A-Za-z0-9_./-])yq[[:space:]]' "$f" || true)
  done
}

# The entries that match no line under <root>: a list that names what is gone is a list nobody trusts.
_rf_stale() { # <root>
  local ex rel want f text
  for ex in "${_RF_EXCEPT[@]}"; do
    rel="${ex%%|*}"; want="${ex#*|}"; want="${want%|*}"
    f="$1/$rel"
    grep -qF -- "$want" "$f" 2>/dev/null || printf '%s: %s\n' "$rel" "$want"
  done
}

test_b302_every_raw_yq_read_of_a_launch_file_is_listed_with_its_reason() {
  local v; v="$(_rf_violations "$CEL_ROOT")"
  [ -z "$v" ] || { echo "raw reads of launch files that go round the noting readers:"; printf '%s\n' "$v"; return 1; }
}

test_b302_every_entry_in_the_raw_read_list_still_names_a_line() {
  local s; s="$(_rf_stale "$CEL_ROOT")"
  [ -z "$s" ] || { echo "entries in the raw read list that name no line:"; printf '%s\n' "$s"; return 1; }
}

# Shown to work: a raw read planted in a copy of lib/ is named, and it is the only thing named.
test_b302_the_fence_names_a_planted_raw_read() {
  local tree; tree="$(mktemp -d)" || return 1
  mkdir -p "$tree/lib" "$tree/bin"
  printf '#!/bin/bash\nplanted() { yq -r ".agents" "$CEL_MANIFEST"; }\n' > "$tree/lib/planted.sh"
  local v; v="$(_rf_violations "$tree")"
  rm -rf "$tree"
  case "$v" in *"lib/planted.sh:2:"*) : ;; *) echo "the planted read was not named:"; printf '%s\n' "$v"; return 1 ;; esac
  [ "$(printf '%s\n' "$v" | grep -c .)" = 1 ] || { echo "more than the planted read was named:"; printf '%s\n' "$v"; return 1; }
}
