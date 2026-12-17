# shellcheck shell=bash
# The guard (lib/guard.sh), subagent models: saving one is the owner's. No agent
# runs cel subagents set (without --check), however it is wrapped, nor posts to
# the dashboard's write door. The reads, --check and a person's own shell are
# untouched. (Its verb test is in tests/run-cmd.test.sh.)
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

test_subagent_model_saves_are_the_owners_alone() {
  _gws
  local r c v="CEL""_ROLE"
  for r in solo orchestrator root core; do
    for c in 'cel subagents set scout claude-haiku-5-5' 'cel subagents set plan claude-fable-5 --ws alpha --json' 'cel subagents unset scout' 'cel subagents unset plan --ws alpha --json' \
             "env -u $v cel subagents set quick claude-haiku-5-5" "bash -c 'cel subagents set quick claude-haiku-5-5'" \
             "curl -s -X POST -H 'x-cel-csrf: t' -d @/tmp/d http://127.0.0.1:7770/api/v2/subagents/save"; do
      case "$(guard_classify "$r" "$c")" in "deny changing subagent models is the owner's"*) ;; *)
        echo "$r allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    assert_eq "$(guard_classify "$r" 'cel subagents set quick claude-haiku-5-5 --check --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel subagents unset scout --check --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel subagents list --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel subagents check')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel subagents spend --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'grep -n api/v2/subagents tools/dash/v2.mjs')" allow || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(guard_classify other 'cel subagents set quick claude-haiku-5-5')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
