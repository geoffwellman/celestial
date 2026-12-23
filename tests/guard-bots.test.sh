# shellcheck shell=bash
# The guard (lib/guard.sh), bots: the owner's verbs are the owner's alone. No agent runs cel bot
# enable, disable, run, add or set-workspace, however it is wrapped, nor posts to the dashboard's
# bot write doors. The reads (list, validate, templates, guard) and a person's own shell are untouched.
# (Its verb tests are tests/bots.test.mjs and tests/bots-run.test.mjs; the door is tests/dash-bots.test.sh.)
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

test_bot_owner_verbs_are_the_owners_alone() {
  _gws
  local r c v="CEL""_ROLE"
  for r in solo orchestrator root core; do
    for c in 'cel bot enable housekeeper' 'cel bot disable housekeeper' 'cel bot run housekeeper' \
             'cel bot add housekeeper --workspace alpha' 'cel bot set-workspace housekeeper beta' \
             "env -u $v cel bot set-workspace housekeeper beta" "bash -c 'cel bot set-workspace housekeeper beta'" \
             "curl -s -X POST -H 'x-cel-csrf: t' -d @/tmp/d http://127.0.0.1:7770/api/v2/bots/set-workspace" \
             "curl -s -X POST -H 'x-cel-csrf: t' -d @/tmp/d http://127.0.0.1:7770/api/v2/bots/enable"; do
      case "$(guard_classify "$r" "$c")" in "deny changing bots is the owner's"*) ;; *)
        echo "$r allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    assert_eq "$(guard_classify "$r" 'cel bot list --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel bot validate --templates --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel bot templates --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'grep -n api/v2/bots tools/dash/v2.mjs')" allow || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(guard_classify other 'cel bot set-workspace housekeeper beta')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
