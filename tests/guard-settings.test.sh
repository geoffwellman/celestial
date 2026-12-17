# shellcheck shell=bash
# The guard (lib/guard.sh), settings: saving a setting is the owner's. No agent
# runs cel settings set (without --check), however it is wrapped, nor posts to
# the dashboard's write door. The reads, --check and a person's own shell are
# untouched. (Its verb test is tests/settings.test.sh.)
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

test_settings_saves_are_the_owners_alone() {
  _gws
  local r c v="CEL""_ROLE"
  for r in solo orchestrator root core; do
    for c in 'cel settings set box.min_available_mb 4500' 'cel settings set update.channel main --json' \
             "env -u $v cel settings set box.max_swap_pct 70" "bash -c 'cel settings set box.max_swap_pct 70'" \
             "curl -s -X POST -H 'x-cel-csrf: t' -d @/tmp/d http://127.0.0.1:7770/api/v2/settings/save"; do
      case "$(guard_classify "$r" "$c")" in "deny changing settings is the owner's"*) ;; *)
        echo "$r allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    assert_eq "$(guard_classify "$r" 'cel settings set box.max_swap_pct 70 --check --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel settings list --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel settings unused --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'grep -n api/v2/settings tools/dash/v2.mjs')" allow || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(guard_classify other 'cel settings set box.max_swap_pct 70')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
