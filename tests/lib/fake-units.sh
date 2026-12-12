# shellcheck shell=bash
# A fake `systemctl --user show` for the units cel decide identifies its own
# callers by (lib/decide.sh _decide_unit_props): the cel-dash unit and the
# cel-decide-bridge unit. Under the suite cel_tool_bin answers a bare
# `systemctl`, so the one first on PATH answers; outside it only the
# system's runs. Each unit is a folder of one-line files under <state>:
#   <unit>/pid        its MainPID
#   <unit>/cg         its ControlGroup (default: the cgroup this test runs in)
#   <unit>/exec       the program its ExecStart runs (default: this checkout's bin/cel)
#   <unit>/path       the PATH in its Environment (default: this test's PATH)
#   <unit>/transient  yes|no (default: no)
#   <unit>/cwd        its WorkingDirectory (default: this test's)
# A unit with no folder is not running: MainPID=0, no cgroup.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
fake_units_install() { # <bin-dir> <state-dir>
  mkdir -p "$1" "$2"
  cat > "$1/systemctl" <<EOF
#!/usr/bin/env bash
state='$2'
unit="\${*: -1}"
d="\$state/\$unit"
r() { [ -f "\$d/\$1" ] && cat "\$d/\$1" || printf '%s' "\$2"; }
case " \$* " in
  *" show "*)
    printf 'MainPID=%s\n' "\$(r pid 0)"
    printf 'ControlGroup=%s\n' "\$(r cg '')"
    printf 'Transient=%s\n' "\$(r transient no)"
    printf 'ExecStart={ path=%s ; argv[]=%s ; ignore_errors=no }\n' "\$(r exec '')" "\$(r exec '')"
    printf 'WorkingDirectory=%s\n' "\$(r cwd /)"
    printf 'Environment=PATH=%s\n' "\$(r path '')" ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$1/systemctl"
}
fake_unit() { # <state-dir> <unit> <main-pid>
  local d="$1/$2" cg="" l
  mkdir -p "$d"
  while IFS= read -r l; do case "$l" in 0::*) cg="${l#0::}" ;; esac; done < /proc/self/cgroup
  printf '%s' "$3" > "$d/pid"
  printf '%s' "$cg" > "$d/cg"
  printf '%s' "$CEL_ROOT/bin/cel" > "$d/exec"
  printf '%s' "$PATH" > "$d/path"
  printf no > "$d/transient"
  printf '%s' "$PWD" > "$d/cwd"
}
