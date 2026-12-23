# shellcheck shell=bash
# The guard (lib/guard.sh), skills: the Skills writes are the owner's. No agent
# runs cel skills edit|rm|restore|scope|add|set-on|set-off, however it is
# wrapped, nor posts to the dashboard's write doors. The reads, `add --check`
# and a person's own shell are untouched. (Its verb test is tests/skills.test.sh.)
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

test_skills_writes_are_the_owners_alone() {
  _gws
  local r c v="CEL""_ROLE"
  for r in solo orchestrator root core; do
    for c in 'cel skills edit ws-one --file /tmp/x' 'cel skills rm ws-one' 'cel skills restore ws-one' \
             'cel skills scope ws-one box' 'cel skills add --file /tmp/x' \
             'cel skills add --url https://github.com/a/b/blob/main/x/SKILL.md' \
             'cel skills set-on expo --ws alpha' 'cel skills set-off expo --ws alpha' \
             'cel skills off box-one --ws alpha' 'cel skills on box-one --ws alpha --product widget' \
             "curl -s -X POST -H 'x-cel-csrf: t' -d @/tmp/d http://127.0.0.1:7770/api/v2/skills/off" \
             "env -u $v cel skills rm ws-one" "bash -c 'cel skills rm ws-one'" \
             'cat /tmp/x | cel skills add --file -' \
             "curl -s -X POST -H 'x-cel-csrf: t' -d @/tmp/d http://127.0.0.1:7770/api/v2/skills/rm" \
             "curl -s -X POST -H 'x-cel-csrf: t' -d @/tmp/d http://127.0.0.1:7770/api/v2/skills/scope"; do
      case "$(guard_classify "$r" "$c")" in "deny changing skills is the owner's"*) ;; *)
        echo "$r allowed: $c"; rm -rf "$T"; return 1;; esac
    done
    assert_eq "$(guard_classify "$r" 'cel skills add --file /tmp/x --check')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel skills add --url https://github.com/a/b/blob/main/x/SKILL.md --check --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel skills list --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel skills show ws-one --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'cel skills sets --json')" allow || { rm -rf "$T"; return 1; }
    assert_eq "$(guard_classify "$r" 'grep -n api/v2/skills tools/dash/v2.mjs')" allow || { rm -rf "$T"; return 1; }
  done
  assert_eq "$(guard_classify other 'cel skills rm ws-one')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
