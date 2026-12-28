# shellcheck shell=bash
# A LAUNCH READS, THEN CHECKS, THEN ACTS (b302). tests/read-fence.test.sh names a read that goes round the noting
# readers. This names the other way to miss one: a noting read made after the launch's last cel_read_gate, whose
# failure is noted and which nobody asks about. The readers and the gate are wrapped to write their order down;
# a launch is run; read_order_late prints what was read after the last gate.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
_READ_ORDER_READERS=(_mq _yqr _yqr_ws _yaml_with cel_config_yq)
# Not a late read: _run_restart_confirm looks at the agent this restart has already started, to say whether it came up
# as asked. Nothing is started, stopped or set by what it reads.
_READ_ORDER_AFTER='_run_restart_confirm'

read_order_watch() { # <trace file>
  local f
  READ_ORDER_TRACE="$1"; : > "$1"
  for f in "${_READ_ORDER_READERS[@]}" cel_read_gate; do
    declare -F "$f" >/dev/null || { echo "read_order_watch: no function $f"; return 1; }
    declare -F "_ro_real_$f" >/dev/null || eval "_ro_real_$f() $(declare -f "$f" | sed 1d)"
    eval "$f() { _read_order_note $f \"\$@\"; _ro_real_$f \"\$@\"; }"
  done
}

_read_order_note() { # <function> <its arguments...>
  local fn="$1" args; shift
  args="$*"; args="${args//$'\n'/ }"
  case "$fn" in
    cel_read_gate) printf 'gate\n' ;;
    *) printf 'read %s %s (from %s)\n' "$fn" "${args:0:120}" "${FUNCNAME[*]:2:5}" ;;
  esac >> "$READ_ORDER_TRACE"
}

# The reads after the last gate, one per line; fails when the launch never came to a gate.
read_order_late() { # <trace file>
  awk -v after="$_READ_ORDER_AFTER" '$0 == "gate" { seen = 1; late = ""; next } $0 !~ after { late = late $0 "\n" }
    END { if (!seen) { print "no gate was reached"; exit 1 } printf "%s", late }' "$1"
}
