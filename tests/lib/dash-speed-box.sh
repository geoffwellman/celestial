# shellcheck shell=bash
# The fixture box the dashboard's speed and box-size tests read (tests/lib/dash-fixture-box.mjs), made for one test in $T:
# the runtime installed into the box's own XDG folder (what cel update leaves), and the stand-in for systemd that lets the
# measured server be the owner's dashboard (asTheDashboard in dash-speed.mjs). The caller sources rt-fixture.sh and
# fake-units.sh first.
[ "${BASH_SOURCE[0]}" = "$0" ] || source "${BASH_SOURCE[0]%/*}/suite-only.sh" || return 2
_speed_box() {
  T="$(mktemp -d)"
  mkdir -p "$T/box"
  node "$CEL_ROOT/tests/lib/dash-fixture-box.mjs" "$T/box" >/dev/null || return 1
  export DASH_SPEED_UNITS="$T/units"; fake_units_install "$T/box/bin" "$DASH_SPEED_UNITS"
  export XDG_DATA_HOME="$T/box/home/.local/share"
  rt_fixture_install || return 1
}
