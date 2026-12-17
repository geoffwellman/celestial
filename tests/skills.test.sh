# shellcheck shell=bash
# cel skills (lib/skills.sh, docs/skills.md): the Skills screen's reads and the
# owner-only writes, run through bin/cel as a user runs them, on a temp HOME
# with a fixture of every kind and two registered workspaces. Nothing from the
# live box is read or written. The launch views are asserted through the args
# a launch gets (lib/run.sh _run_workspace_skills, lib/agy.sh agy_agent_args,
# lib/link.sh link_codex_workspace_skills).

# One SKILL.md, in <folder>, named <name>.
_sk_put() { # <folder> <name> <description> [body]
  mkdir -p "$1"
  printf -- '---\nname: %s\ndescription: %s\n---\n%s\n' "$2" "$3" "${4:-body of $2}" > "$1/SKILL.md"
}

# A temp HOME, two registered workspaces (alpha: cloudflare's set on, a product
# widget with a repo; beta: nothing), and one skill of each kind that can
# stand in one folder: box-one (box), ws-one (alpha's own), prod-one (widget's),
# off-one (off), their-one (another agent's). The plane, vendored and set kinds
# are cel's own, in this checkout: linear, frontend-design, wrangler.
_sk_fixture() {
  T="$(mktemp -d)"
  trap 'rm -rf "$T"' EXIT
  export HOME="$T/home"; mkdir -p "$HOME" "$T/alpha/repos/app" "$T/beta/repos/app"
  export CEL_REGISTRY="$T/registry.yaml" CEL_MANIFEST="$CEL_ROOT/agents.yaml" CEL_MANIFEST_CACHE="$T/cache"
  export CEL_DECIDE_TTY=1   # a person at a terminal (the suite's stand-in, as cel decide's tests)
  printf 'name: alpha\nskill_sets: [cloudflare]\nproducts:\n  - name: widget\n    repos: [app]\nrepos:\n  - name: app\n' > "$T/alpha/workspace.yaml"
  printf 'name: beta\nrepos:\n  - name: app\n' > "$T/beta/workspace.yaml"
  printf 'workspaces:\n  alpha: {path: "%s/alpha"}\n  beta: {path: "%s/beta"}\n' "$T" "$T" > "$CEL_REGISTRY"
  _sk_put "$HOME/.omp/agent/managed-skills/box-one" box-one "A box skill."
  _sk_put "$T/alpha/skills/ws-one" ws-one "A workspace skill of alpha."
  _sk_put "$T/alpha/.cel/products/widget/skills/prod-one" prod-one "A product skill of widget."
  _sk_put "$HOME/.local/share/cel/skills/off/off-one" off-one "An off skill."
  # the launch views ws sync builds (lib/workspace.sh ws_link_vendored_skills)
  ( source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/workspace.sh"
    ws_link_vendored_skills "$T/alpha"; ws_link_vendored_skills "$T/beta" ) >/dev/null 2>&1
  _sk_put "$HOME/.agents/skills/their-one" their-one "Another agent's skill."
}

_sk() { "$CEL_ROOT/bin/cel" skills "$@"; }

# The args one launch of <runtime> in <wsdir> [product] gets from the skills
# views (lib/run.sh _run_workspace_skills), one per line.
_sk_launch() {
  (
    source "$CEL_ROOT/lib/common.sh"
    source "$CEL_ROOT/lib/run.sh"
    AGENT_ARGS=(); LAUNCH_ENV_EXTRA=()
    _run_workspace_skills "$1" "$2" "${3:-}"
    printf '%s\n' "${AGENT_ARGS[@]+"${AGENT_ARGS[@]}"}" "${LAUNCH_ENV_EXTRA[@]+"${LAUNCH_ENV_EXTRA[@]}"}"
  )
}

# Whether the view a launch names carries <name>, as a skill folder with a SKILL.md.
_sk_in_view() { # <view dir> <name>
  [ -f "$1/skills/$2/SKILL.md" ]
}

test_list_covers_every_kind_with_the_contract_fields() {
  _sk_fixture
  local rows k
  rows="$(_sk list --json)" || { echo "list --json failed"; return 1; }
  jq -e --argjson f '["name","description","kind","scope","path","editable","deletable","scopable","loaded_by","workspaces","changed_at","bytes","learned","set","last_read"]' \
    'all(.[]; (keys_unsorted | sort) == ($f | sort))' <<< "$rows" >/dev/null \
    || { echo "a row lacks the contract fields"; return 1; }
  for k in learned workspace set plane vendored other; do
    jq -e --arg k "$k" 'any(.[]; .kind == $k)' <<< "$rows" >/dev/null || { echo "no $k row"; return 1; }
  done
  row() { jq -c --arg n "$1" '.[] | select(.name == $n)' <<< "$rows"; }
  # [scope, loaded_by, editable, deletable, scopable, set, workspaces]
  assert_eq "$(row box-one | jq -c '[.scope, .loaded_by, .editable, .deletable, .scopable, .set, .workspaces]')" \
    '["box",["every omp agent"],true,true,true,null,[]]' || return 1
  assert_eq "$(row ws-one | jq -c '[.scope, .loaded_by, .editable, .deletable, .scopable, .set, .workspaces]')" \
    '["workspace:alpha",["agents in alpha"],true,true,true,null,["alpha"]]' || return 1
  assert_eq "$(row prod-one | jq -c '[.scope, .loaded_by, .editable, .deletable, .scopable, .set, .workspaces]')" \
    '["product:alpha/widget",["widget'"'"'s agents"],true,true,true,null,["alpha"]]' || return 1
  assert_eq "$(row off-one | jq -c '[.scope, .loaded_by, .editable, .deletable, .scopable, .set, .workspaces]')" \
    '["off",["nobody (off)"],true,true,true,null,[]]' || return 1
  assert_eq "$(row their-one | jq -c '[.scope, .loaded_by, .editable, .deletable, .scopable, .set, .workspaces]')" \
    '["other",["its own agent (not cel'"'"'s)"],false,false,false,null,[]]' || return 1
  assert_eq "$(row linear | jq -c '[.kind, .scope, .loaded_by, .editable, .deletable, .scopable]')" \
    '["plane","plane",["every agent"],false,false,false]' || return 1
  assert_eq "$(row frontend-design | jq -c '[.kind, .scope, .loaded_by, .editable, .deletable, .scopable]')" \
    '["vendored","vendored",["every agent"],false,false,false]' || return 1
  assert_eq "$(row wrangler | jq -c '[.kind, .scope, .loaded_by, .editable, .set, .workspaces]')" \
    '["set","set",["agents in alpha"],false,"cloudflare",["alpha"]]' || return 1
  assert_eq "$(row ws-one | jq -c '.learned | keys')" '["created","projects","updated"]' || return 1
  assert_eq "$(row linear | jq -c '.learned')" 'null' || return 1
}

test_show_returns_the_text_and_lists_the_other_files() {
  _sk_fixture
  echo helper > "$T/alpha/skills/ws-one/notes.md"
  assert_contains "$(_sk show ws-one)" "body of ws-one" || return 1
  assert_eq "$(_sk show ws-one --json | jq -c '[.name, .files]')" '["ws-one",[{"path":"notes.md","bytes":7}]]' || return 1
  _sk show nosuch >/dev/null 2>&1 && { echo "show of a missing skill succeeded"; return 1; }
  return 0
}

test_edit_writes_a_valid_text_and_refuses_a_renamed_or_invalid_one_writing_nothing() {
  _sk_fixture
  local f="$T/alpha/skills/ws-one/SKILL.md" before out
  printf -- '---\nname: ws-one\ndescription: Rewritten by the owner.\n---\nnew body\n' > "$T/good.md"
  _sk edit ws-one --file "$T/good.md" >/dev/null || { echo "a valid edit was refused"; return 1; }
  assert_contains "$(cat "$f")" "new body" || return 1
  # the list reads the new description, not the one it had (the description index is per version)
  assert_eq "$(_sk list --json | jq -r '.[] | select(.name == "ws-one") | .description')" "Rewritten by the owner." || return 1
  before="$(cat "$f")"
  printf -- '---\nname: renamed-one\ndescription: Renamed.\n---\nrenamed\n' > "$T/renamed.md"
  out="$(_sk edit ws-one --file "$T/renamed.md" 2>&1)" && { echo "a renamed skill was written"; return 1; }
  assert_contains "$out" "a skill keeps its folder's name" || return 1
  printf -- '---\nname: ws-one\ndescription:\n---\nno description\n' > "$T/nodesc.md"
  out="$(_sk edit ws-one --file "$T/nodesc.md" 2>&1)" && { echo "a skill with no description was written"; return 1; }
  assert_contains "$out" "description must be 1-1024 characters" || return 1
  printf 'no frontmatter at all\n' > "$T/nofm.md"
  out="$(_sk edit ws-one --file "$T/nofm.md" 2>&1)" && { echo "a skill with no frontmatter was written"; return 1; }
  assert_contains "$out" "no YAML frontmatter" || return 1
  assert_eq "$(cat "$f")" "$before" || { echo "a refused edit changed the file"; return 1; }
  out="$(_sk edit ws-one --file "$T/renamed.md" --json)" && { echo "a refused JSON edit exited 0"; return 1; }
  assert_eq "$(jq -r '.ok' <<< "$out")" false || return 1
  assert_eq "$(wc -l < "$HOME/.local/share/cel/skills/audit.jsonl")" 1 || { echo "refusals were audited"; return 1; }
}

test_edit_refuses_plane_vendored_set_and_other_skills_with_the_reason() {
  _sk_fixture
  printf -- '---\nname: linear\ndescription: y\n---\nx\n' > "$T/x.md"
  local n out
  for n in linear frontend-design wrangler their-one; do
    _sk edit "$n" --file "$T/x.md" >/dev/null 2>&1 && { echo "edit of $n was written"; return 1; }
  done
  out="$(_sk edit frontend-design --file "$T/x.md" 2>&1)" || true
  assert_contains "$out" "refreshed from its pinned source by cel update, so an edit here would be lost - change it by PR" || return 1
  out="$(_sk edit their-one --file "$T/x.md" 2>&1)" || true
  assert_contains "$out" "not cel's" || return 1
}

test_rm_moves_to_trash_and_restore_puts_it_back() {
  _sk_fixture
  _sk rm ws-one >/dev/null || { echo "rm refused"; return 1; }
  [ ! -e "$T/alpha/skills/ws-one" ] || { echo "rm left it in place"; return 1; }
  local t; t="$(ls -d "$HOME"/.local/share/cel/skills/trash/ws-one.* 2>/dev/null | head -1)"
  [ -n "$t" ] && [ -f "$t/SKILL.md" ] || { echo "no trash folder holds its SKILL.md"; return 1; }
  [ -f "${t}.json" ] || { echo "no trash record"; return 1; }
  assert_eq "$(_sk list --json | jq 'any(.[]; .name == "ws-one")')" false || return 1
  _sk restore ws-one >/dev/null || { echo "restore refused"; return 1; }
  [ -f "$T/alpha/skills/ws-one/SKILL.md" ] || { echo "restore did not put it back where it was"; return 1; }
  [ -z "$(ls -d "$HOME"/.local/share/cel/skills/trash/ws-one.* 2>/dev/null)" ] || { echo "trash still holds it"; return 1; }
  _sk restore ws-one >/dev/null 2>&1 && { echo "a second restore with nothing in trash succeeded"; return 1; }
  return 0
}

test_rm_refuses_plane_vendored_set_and_other_and_moves_none_of_a_mixed_list() {
  _sk_fixture
  local n out
  for n in linear frontend-design wrangler their-one; do
    _sk rm "$n" >/dev/null 2>&1 && { echo "rm of $n was done"; return 1; }
  done
  out="$(_sk rm ws-one linear 2>&1)" && { echo "a mixed rm was done"; return 1; }
  assert_contains "$out" "refreshed from its pinned source" || return 1
  [ -f "$T/alpha/skills/ws-one/SKILL.md" ] || { echo "ws-one moved by a refused mixed rm"; return 1; }
  [ ! -e "$HOME/.local/share/cel/skills/trash" ] || { echo "a refused rm made a trash folder"; return 1; }
}

test_scope_moves_a_skill_through_every_scope_and_each_launch_gets_it_only_in_its_scope() {
  _sk_fixture
  _sk_put "$HOME/.omp/agent/managed-skills/mover" mover "A skill that moves."
  local ws="$T/alpha" prod="$T/alpha/.cel/products/widget/launch-skills" args
  # box: omp reads its managed folder; no launch view names it
  _sk_in_view "$ws/.cel/skills" mover && { echo "a box skill is in alpha's view"; return 1; }
  # -> workspace: alpha's launches name the view with it; so does widget's (it inherits the workspace's)
  _sk scope mover workspace:alpha >/dev/null || { echo "scope to workspace refused"; return 1; }
  [ -f "$ws/skills/mover/SKILL.md" ] || { echo "the folder did not move into alpha"; return 1; }
  args="$(_sk_launch omp "$ws")"
  assert_eq "$(printf '%s\n' "$args" | sed -n 1p)" "--plugin-dir" || return 1
  assert_eq "$(printf '%s\n' "$args" | sed -n 2p)" "$ws/.cel/skills" || return 1
  _sk_in_view "$ws/.cel/skills" mover || { echo "alpha's launch view lacks mover"; return 1; }
  _sk_in_view "$prod" mover || { echo "widget's launch view lacks alpha's workspace skill"; return 1; }
  args="$(_sk_launch claude "$ws")"
  assert_eq "$(printf '%s\n' "$args" | sed -n 1p)" "--add-dir" || return 1
  assert_eq "$(printf '%s\n' "$args" | sed -n 2p)" "$ws/.cel/skills" || return 1
  # -> product: widget's launches name its view; alpha's and beta's do not carry it
  _sk scope mover product:alpha/widget >/dev/null || { echo "scope to product refused"; return 1; }
  [ -f "$ws/.cel/products/widget/skills/mover/SKILL.md" ] || { echo "the folder did not move into widget"; return 1; }
  args="$(_sk_launch omp "$ws" widget)"
  assert_eq "$(printf '%s\n' "$args" | sed -n 2p)" "$prod" || { echo "widget's launch names $(printf '%s' "$args" | sed -n 2p)"; return 1; }
  _sk_in_view "$prod" mover || { echo "widget's launch view lacks mover: $(ls -l "$prod/skills" 2>&1 | tr '\n' ' ') product dir: $(ls -l "$ws/.cel/products/widget/skills" 2>&1 | tr '\n' ' ')"; return 1; }
  _sk_in_view "$ws/.cel/skills" mover && { echo "alpha's view still has mover"; return 1; }
  [ -z "$(_sk_launch omp "$T/beta")" ] || { echo "beta's launch got a skill"; return 1; }
  _sk_in_view "$prod" prod-one || { echo "widget's launch lost its own prod-one"; return 1; }
  # -> off: no launch names it
  _sk scope mover off >/dev/null || { echo "scope to off refused"; return 1; }
  [ -f "$HOME/.local/share/cel/skills/off/mover/SKILL.md" ] || { echo "the folder did not move to off"; return 1; }
  _sk_in_view "$prod" mover && { echo "widget's view still has an off skill"; return 1; }
  _sk_in_view "$ws/.cel/skills" mover && { echo "alpha's view still has an off skill"; return 1; }
  # -> box again: back in managed-skills, out of every view
  _sk scope mover box >/dev/null || { echo "scope to box refused"; return 1; }
  [ -f "$HOME/.omp/agent/managed-skills/mover/SKILL.md" ] || { echo "the folder did not return to box"; return 1; }
  _sk_in_view "$prod" mover && { echo "a box skill is in widget's view"; return 1; }
  return 0
}

test_scope_refuses_a_taken_name_a_same_scope_and_a_missing_product() {
  _sk_fixture
  _sk_put "$T/beta/skills/ws-one" ws-one "The same name, in beta."
  local out
  out="$(_sk scope ws-one box 2>&1)" && { echo "a move onto a taken name was done"; return 1; }
  assert_contains "$out" "is in 2 places" || return 1
  out="$(_sk scope prod-one product:alpha/nosuch 2>&1)" && { echo "a move to a missing product was done"; return 1; }
  assert_contains "$out" "no product nosuch" || return 1
  out="$(_sk scope box-one box 2>&1)" && { echo "a move to the same scope was done"; return 1; }
  assert_contains "$out" "already box" || return 1
  [ -f "$HOME/.omp/agent/managed-skills/box-one/SKILL.md" ] || { echo "box-one moved by a refused scope"; return 1; }
}

test_add_from_a_file_writes_only_a_valid_skill_and_a_check_writes_nothing() {
  _sk_fixture
  local out
  printf -- '---\nname: fresh-one\ndescription: A new skill.\n---\nfresh body\n' > "$T/fresh.md"
  _sk add --file "$T/fresh.md" --check >/dev/null || { echo "--check refused a valid skill"; return 1; }
  [ ! -e "$HOME/.omp/agent/managed-skills/fresh-one" ] || { echo "--check wrote"; return 1; }
  _sk add --file "$T/fresh.md" --scope workspace:beta >/dev/null || { echo "a valid add was refused"; return 1; }
  [ -f "$T/beta/skills/fresh-one/SKILL.md" ] || { echo "add did not write"; return 1; }
  printf 'no frontmatter\n' > "$T/nofm.md"
  out="$(_sk add --file "$T/nofm.md" --scope workspace:alpha 2>&1)" && { echo "a skill without frontmatter was added"; return 1; }
  assert_contains "$out" "no YAML frontmatter" || return 1
  [ ! -e "$T/alpha/skills/nofm" ] || return 1
  printf -- '---\nname: Bad_Name\ndescription: Not lowercase.\n---\n' > "$T/badname.md"
  out="$(_sk add --file "$T/badname.md" --scope workspace:alpha 2>&1)" && { echo "a bad name was added"; return 1; }
  assert_contains "$out" "lowercase-hyphenated" || return 1
  [ ! -e "$T/alpha/skills/Bad_Name" ] || return 1
  out="$(_sk add --file "$T/fresh.md" --scope box 2>&1)" && { echo "a name taken in beta was added again"; return 1; }
  assert_contains "$out" "taken" || return 1
  assert_eq "$(wc -l < "$HOME/.local/share/cel/skills/audit.jsonl")" 1 || { echo "the audit does not hold exactly the one add"; return 1; }
}

# A stub curl (CEL_SKILLS_CURL, honoured under the suite only): it serves the
# fixture for the URL it is given, and logs every URL it is asked for.
_sk_stub_curl() {
  mkdir -p "$T/stub"
  cat > "$T/stub/curl" <<'SH'
#!/bin/bash
out=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    --proto|--max-time|--max-filesize) shift ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
echo "$url" >> "$STUB_LOG"
case "$url" in
  */good/SKILL.md) src="$STUB_GOOD" ;;
  */bad/SKILL.md) src="$STUB_BAD" ;;
  *) exit 22 ;;
esac
if [ -n "$out" ]; then cp "$src" "$out"; else cat "$src"; fi
SH
  chmod +x "$T/stub/curl"
  export CEL_SKILLS_CURL="$T/stub/curl" STUB_LOG="$T/fetched.log" STUB_GOOD="$T/good-fixture.md" STUB_BAD="$T/bad-fixture.md"
  printf -- '---\nname: from-url\ndescription: Fetched from GitHub.\n---\nfrom url body\n' > "$STUB_GOOD"
  printf 'no frontmatter here\n' > "$STUB_BAD"
  : > "$STUB_LOG"
}

test_add_from_a_github_url_fetches_over_https_and_validates_it() {
  _sk_fixture; _sk_stub_curl
  _sk add --url https://github.com/acme/skills/blob/main/skills/good/SKILL.md --scope workspace:alpha >/dev/null \
    || { echo "a valid blob URL was refused"; return 1; }
  [ -f "$T/alpha/skills/from-url/SKILL.md" ] || { echo "the URL's skill was not written"; return 1; }
  assert_eq "$(tail -1 "$STUB_LOG")" "https://raw.githubusercontent.com/acme/skills/main/skills/good/SKILL.md" || return 1
  local out
  out="$(_sk add --url https://github.com/acme/skills/tree/main/skills/good --check 2>&1)" \
    || { echo "a tree URL's --check was refused"; return 1; }
  assert_contains "$out" "name: from-url" || return 1
  assert_contains "$out" "nothing written" || return 1
  [ "$(tail -1 "$STUB_LOG")" = "https://raw.githubusercontent.com/acme/skills/main/skills/good/SKILL.md" ] || return 1
  out="$(_sk add --url https://github.com/acme/skills/blob/main/skills/bad/SKILL.md --scope box 2>&1)" \
    && { echo "an invalid SKILL.md from a URL was added"; return 1; }
  assert_contains "$out" "no YAML frontmatter" || return 1
  [ ! -e "$HOME/.omp/agent/managed-skills/from-url" ] || return 1
  local before; before="$(wc -l < "$STUB_LOG")"
  out="$(_sk add --url http://github.com/acme/skills/blob/main/skills/good/SKILL.md 2>&1)" \
    && { echo "a plain http URL was fetched"; return 1; }
  assert_contains "$out" "only https URLs are fetched" || return 1
  out="$(_sk add --url https://example.com/skills/good/SKILL.md 2>&1)" \
    && { echo "a non-GitHub URL was fetched"; return 1; }
  assert_contains "$out" "give a GitHub blob, tree or raw URL" || return 1
  assert_eq "$(wc -l < "$STUB_LOG")" "$before" || { echo "a refused URL reached the fetch"; return 1; }
}

test_set_on_and_off_edit_the_workspaces_skill_sets() {
  _sk_fixture
  _sk set-on expo --ws beta >/dev/null || { echo "set-on refused"; return 1; }
  assert_eq "$(yq -r '.skill_sets | join(",")' "$T/beta/workspace.yaml")" "expo" || return 1
  [ -L "$T/beta/.cel/skills/skills/expo-ui" ] || { echo "set-on linked nothing"; return 1; }
  assert_eq "$(_sk sets --json | jq -c '[.[] | select(.set == "expo") | .workspaces_on]')" '[["beta"]]' || return 1
  _sk set-off expo --ws beta >/dev/null || { echo "set-off refused"; return 1; }
  assert_eq "$(yq -r '.skill_sets | length' "$T/beta/workspace.yaml")" "0" || return 1
  [ ! -e "$T/beta/.cel/skills/skills/expo-ui" ] || { echo "set-off left its link"; return 1; }
  local out
  out="$(_sk set-on nosuchset --ws beta 2>&1)" && { echo "an unknown set was turned on"; return 1; }
  assert_contains "$out" "no skill set nosuchset" || return 1
  assert_eq "$(yq -r '.skill_sets | join(",")' "$T/alpha/workspace.yaml")" "cloudflare" || return 1
}

# An agent gets no write at all, by any mark of its launch; a read stays open.
test_an_agent_is_refused_every_write_and_its_reads_stay_open() {
  _sk_fixture
  printf -- '---\nname: x-one\ndescription: Y.\n---\nz\n' > "$T/x.md"
  local role c out cel="$CEL_ROOT/bin/cel"
  for role in solo orchestrator core; do
    for c in "edit ws-one --file $T/x.md" "rm ws-one" "restore ws-one" "scope ws-one box" \
             "add --file $T/x.md" "set-on expo --ws beta" "set-off cloudflare --ws alpha"; do
      out="$(CEL_ROLE=$role "$cel" skills $c 2>&1)" && { echo "$role was allowed: skills $c"; return 1; }
      assert_contains "$out" "an agent does not change skills" || return 1
    done
  done
  out="$(CEL_INBOX_ME=some-agent "$cel" skills rm ws-one 2>&1)" && { echo "a process with an agent's mail identity was allowed"; return 1; }
  [ -f "$T/alpha/skills/ws-one/SKILL.md" ] || { echo "an agent's refused rm moved ws-one"; return 1; }
  [ ! -e "$HOME/.local/share/cel/skills/audit.jsonl" ] || { echo "a refused agent write was audited"; return 1; }
  # a check is a preview: an agent may run it (it writes nothing), and no write it stands for is let through
  CEL_ROLE=solo "$cel" skills add --file "$T/x.md" --check >/dev/null 2>&1 \
    || { echo "an agent's add --check was refused"; return 1; }
  [ ! -e "$HOME/.local/share/cel/skills/audit.jsonl" ] || { echo "an agent's check was audited"; return 1; }
  CEL_ROLE=solo "$cel" skills list --json >/dev/null || { echo "an agent could not list"; return 1; }
  CEL_ROLE=solo "$cel" skills show ws-one >/dev/null || { echo "an agent could not show"; return 1; }
  return 0
}

# Every write appends one audit line (at, by, verb, name, scopes, source URL);
# a refusal appends none.
test_every_write_appends_one_audit_line_and_a_refusal_appends_none() {
  _sk_fixture; _sk_stub_curl
  _sk set-on expo --ws beta >/dev/null || return 1
  _sk scope ws-one box >/dev/null || return 1
  _sk rm box-one >/dev/null || return 1
  _sk restore box-one >/dev/null || return 1
  _sk add --url https://github.com/acme/skills/blob/main/skills/good/SKILL.md --scope off >/dev/null || return 1
  _sk edit off-one --file "$T/good-fixture.md" >/dev/null 2>&1 && { echo "an edit of an off skill with a foreign name was written"; return 1; }
  local log="$HOME/.local/share/cel/skills/audit.jsonl"
  assert_eq "$(wc -l < "$log")" 5 || { echo "expected five audit lines"; cat "$log"; return 1; }
  assert_eq "$(jq -r '.verb' "$log" | paste -sd' ' -)" "set-on scope rm restore add" || return 1
  assert_eq "$(jq -c 'select(.verb == "scope") | [.name, .from_scope, .to_scope]' "$log")" '["ws-one","workspace:alpha","box"]' || return 1
  assert_eq "$(jq -r 'select(.verb == "add") | .source_url' "$log")" "https://github.com/acme/skills/blob/main/skills/good/SKILL.md" || return 1
  assert_eq "$(jq -s 'all(.[]; (.at | length > 0) and (.by | length > 0))' "$log")" "true" || return 1
}

test_trash_older_than_thirty_days_is_pruned_by_the_next_write() {
  _sk_fixture
  local tr="$HOME/.local/share/cel/skills/trash" now fresh
  now="$(date +%s)"; fresh=$((now - 5 * 86400))
  mkdir -p "$tr/old-one.1000" "$tr/fresh-one.$fresh"
  _sk_put "$tr/old-one.1000" old-one "Old."
  _sk_put "$tr/fresh-one.$fresh" fresh-one "Fresh."
  jq -nc '{name: "old-one", epoch: 1000, deleted_at: "2020-01-01T00:00:00Z", scope: "box"}' > "$tr/old-one.1000.json"
  jq -nc --argjson e "$fresh" '{name: "fresh-one", epoch: $e, deleted_at: "x", scope: "box"}' > "$tr/fresh-one.$fresh.json"
  _sk rm off-one >/dev/null || { echo "rm refused"; return 1; }
  [ ! -e "$tr/old-one.1000" ] && [ ! -e "$tr/old-one.1000.json" ] || { echo "trash older than 30 days was kept"; return 1; }
  [ -f "$tr/fresh-one.$fresh/SKILL.md" ] && [ -f "$tr/fresh-one.$fresh.json" ] || { echo "fresh trash was pruned"; return 1; }
}

# The agent-side launch args: agy's agent file names the product's view (its
# own skills and the workspace's), and codex enables a launch's own scope only.
test_agy_and_codex_launches_name_only_their_own_scope() {
  _sk_fixture
  local agy_file names
  (
    source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/run.sh"
    agy_agent_args widget-lead "body" 0 "$T/alpha" widget
  ) || { echo "agy_agent_args failed"; return 1; }
  agy_file="$(ls "$HOME"/.*/*/*/cel-widget-lead.md 2>/dev/null | head -1)"
  [ -n "$agy_file" ] || agy_file="$(find "$HOME" -name cel-widget-lead.md | head -1)"
  [ -n "$agy_file" ] || { echo "no agy agent file was written"; return 1; }
  names="$(cat "$agy_file")"
  assert_contains "$names" "prod-one" || return 1
  assert_contains "$names" "ws-one" || return 1
  (
    source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/run.sh"
    agy_agent_args beta-lead "body" 0 "$T/beta" ""
  ) || return 1
  agy_file="$(find "$HOME" -name cel-beta-lead.md | head -1)"
  case "$(cat "$agy_file")" in *prod-one*|*ws-one*) echo "beta's agy file names alpha's skills"; return 1;; esac
  (
    source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/link.sh"
    link_codex_workspace_skills
  ) >/dev/null 2>&1 || { echo "codex links failed"; return 1; }
  [ -L "$HOME/.codex/skills/prod-one" ] || { echo "codex did not link prod-one"; return 1; }
  [ -L "$HOME/.codex/skills/ws-one" ] || { echo "codex did not link ws-one"; return 1; }
  assert_contains "$(cat "$HOME/.codex/config.toml")" "$T/alpha/.cel/products/widget/skills/prod-one/SKILL.md" || return 1
  local codex
  codex="$(_sk_launch codex "$T/alpha" widget)"
  assert_contains "$codex" "prod-one/SKILL.md" || { echo "widget's codex launch does not enable prod-one"; return 1; }
  codex="$(_sk_launch codex "$T/beta")"
  case "$codex" in *prod-one*|*ws-one*) echo "beta's codex launch enables alpha's skills"; return 1;; esac
  return 0
}

# A list over ~1,600 skills answers well under a second (the screen loads it on
# every open). The bound is the lead's: under one second, measured here.
test_list_over_1600_skills_answers_within_a_second() {
  _sk_fixture
  local i d
  for i in $(seq 1 1600); do
    d="$HOME/.omp/agent/managed-skills/bulk-$i"
    mkdir -p "$d"
    printf -- '---\nname: bulk-%s\ndescription: Bulk skill %s for the list timing.\n---\nbody\n' "$i" "$i" > "$d/SKILL.md"
  done
  local start end cold warm
  # The first list of a fresh registry converts it once (cached by its text, as
  # every read of a workspace file here is); the bound is the list a box answers
  # with that cache warm, which is what the screen sees on every open.
  start="$(date +%s%N)"
  _sk list --json > "$T/cold.json" || { echo "list failed"; return 1; }
  end="$(date +%s%N)"; cold=$(( (end - start) / 1000000 ))
  start="$(date +%s%N)"
  _sk list --json > "$T/list.json" || { echo "list failed"; return 1; }
  end="$(date +%s%N)"; warm=$(( (end - start) / 1000000 ))
  [ "$(jq 'length' "$T/list.json")" -ge 1600 ] || { echo "list has $(jq 'length' "$T/list.json") rows"; return 1; }
  echo "list --json over $(jq 'length' "$T/list.json") skills: cold ${cold} ms, warm ${warm} ms" >&2
  [ "$warm" -lt 1000 ] || { echo "warm list took ${warm} ms (bound 1000 ms)"; return 1; }
}

# A link in a runtime's skills dir into a celestial checkout's core/skills is that
# plane or vendored skill, not a second skill: the installed plane's links on the
# box are listed once, and show names them. A real folder or a link elsewhere is
# still another agent's skill.
test_a_celestial_link_in_a_runtime_dir_is_the_skill_it_names_not_another() {
  _sk_fixture
  local P="$T/plane" out kinds
  mkdir -p "$P/bin" "$HOME/.claude/skills" "$T/elsewhere"
  : > "$P/bin/cel"
  _sk_put "$P/core/skills/linear" linear "Linear, as the installed plane ships it."
  _sk_put "$P/core/skills/review" review "Review, as the installed plane ships it."
  _sk_put "$P/core/skills/planeonly" planeonly "Planeonly, as the installed plane ships it."
  _sk_put "$T/elsewhere/x" x "A skill of another tool."
  _sk_put "$HOME/.claude/skills/mine" mine "A skill the owner wrote."
  ln -s "$P/core/skills/linear" "$HOME/.claude/skills/linear"
  ln -s "$P/core/skills/review" "$HOME/.claude/skills/review"
  ln -s "$P/core/skills/planeonly" "$HOME/.claude/skills/planeonly"
  ln -s "$T/elsewhere/x" "$HOME/.claude/skills/x"
  _sk list --json > "$T/rows.json" || { echo "list failed"; return 1; }
  kinds() { jq -r --arg n "$1" '[.[] | select(.name == $n) | .kind] | join(",")' "$T/rows.json"; }
  assert_eq "$(kinds linear)" "plane" || return 1
  assert_eq "$(kinds review)" "plane" || return 1
  assert_eq "$(kinds x)" "other" || return 1
  assert_eq "$(kinds mine)" "other" || return 1
  assert_eq "$(kinds planeonly)" "plane" || return 1
  out="$(_sk show planeonly --json 2>&1)" || { echo "show planeonly refused: $out"; return 1; }
  assert_eq "$(jq -r '.kind' <<< "$out")" "plane" || return 1
  assert_contains "$(jq -r '.text' <<< "$out")" "as the installed plane ships it" || return 1
}

# A name two real skills hold (the owner's own folder and cel's plane skill) is
# refused, and the refusal names --kind and --path; either one picks a place.
test_a_name_two_real_skills_hold_is_refused_until_kind_or_path_picks_one() {
  _sk_fixture
  local out path
  _sk_put "$HOME/.claude/skills/linear" linear "A linear skill of the owner's own."
  if out="$(_sk show linear 2>&1)"; then echo "show of a two-place name was not refused"; return 1; fi
  assert_contains "$out" "--kind" || return 1
  if out="$(_sk rm linear 2>&1)"; then echo "rm of a two-place name was not refused"; return 1; fi
  [ -d "$HOME/.claude/skills/linear" ] || { echo "a refused rm moved the owner's skill"; return 1; }
  out="$(_sk show linear --kind other --json 2>&1)" || { echo "show --kind other refused: $out"; return 1; }
  assert_eq "$(jq -r '.kind' <<< "$out")" "other" || return 1
  assert_contains "$(jq -r '.text' <<< "$out")" "owner's own" || return 1
  out="$(_sk show linear --kind plane --json 2>&1)" || { echo "show --kind plane refused: $out"; return 1; }
  assert_eq "$(jq -r '.kind' <<< "$out")" "plane" || return 1
  path="$HOME/.claude/skills/linear"
  out="$(_sk show linear --path "$path" --json 2>&1)" || { echo "show --path refused: $out"; return 1; }
  assert_eq "$(jq -r '.kind' <<< "$out")" "other" || return 1
}

# One real folder that two runtime dirs reach (one a link to the other) is one
# other skill: the list and show never refuse it as two places.
test_a_runtime_link_to_another_runtimes_folder_is_one_skill() {
  _sk_fixture
  local out
  mkdir -p "$HOME/.claude/skills"
  _sk_put "$HOME/.agents/skills/shared" shared "One folder that two runtimes reach."
  ln -s "$HOME/.agents/skills/shared" "$HOME/.claude/skills/shared"
  out="$(_sk list --json)" || { echo "list failed"; return 1; }
  assert_eq "$(jq -r '[.[] | select(.name == "shared") | .kind] | join(",")' <<< "$out")" "other" || return 1
  out="$(_sk show shared --json 2>&1)" || { echo "show shared refused: $out"; return 1; }
  assert_eq "$(jq -r '.kind' <<< "$out")" "other" || return 1
  assert_contains "$(jq -r '.text' <<< "$out")" "One folder that two runtimes reach." || return 1
}

# A learned skill's SKILL.md records its provenance in x-omp-provenance (as omp's
# manage_skill writes it, projects as a block list); the row and show carry those
# projects and dates, not an empty list.
test_a_learned_skill_carries_the_projects_and_dates_its_provenance_records() {
  _sk_fixture
  local out prov
  mkdir -p "$HOME/.omp/agent/managed-skills/prov-one"
  printf '%s\n' '---' 'name: prov-one' 'description: "A learned skill with provenance."' \
    'x-omp-provenance:' '  generator: manage_skill' '  created: 2026-12-11T04:12:31.011Z' \
    '  updated: 2026-12-12T09:00:00.000Z' '  sessions:' '    - 01a24d78-7fd5-723e-bb6c-650c54a80442' \
    '  projects:' '    - /home/geoff/ws/plane/.cel/products/celestial/lead' '---' '' 'body' \
    > "$HOME/.omp/agent/managed-skills/prov-one/SKILL.md"
  out="$(_sk list --json)" || { echo "list failed"; return 1; }
  prov="$(jq -c '.[] | select(.name == "prov-one") | .learned' <<< "$out")"
  assert_eq "$(jq -r '.projects | join(",")' <<< "$prov")" "/home/geoff/ws/plane/.cel/products/celestial/lead" || return 1
  assert_eq "$(jq -r '.created' <<< "$prov")" "2026-12-11T04:12:31Z" || return 1
  assert_eq "$(jq -r '.updated' <<< "$prov")" "2026-12-12T09:00:00Z" || return 1
  out="$(_sk show prov-one --json 2>&1)" || { echo "show prov-one refused: $out"; return 1; }
  assert_eq "$(jq -r '.learned.projects | join(",")' <<< "$out")" "/home/geoff/ws/plane/.cel/products/celestial/lead" || return 1
}

# a1: a refused write touches nothing on disk. The 30-day trash prune runs only once
# a write is going ahead, and a refused add leaves no .incoming file behind.
test_a_refused_write_prunes_no_trash_and_leaves_no_incoming_file() {
  _sk_fixture
  local tr="$HOME/.local/share/cel/skills/trash" out
  mkdir -p "$tr/ancient.1" && printf -- '---\nname: ancient\ndescription: Old.\n---\nold\n' > "$tr/ancient.1/SKILL.md"
  printf '{"name":"ancient","epoch":1,"deleted_at":"1970-01-01T00:00:01Z","scope":"box"}' > "$tr/ancient.1.json"
  printf -- '---\nname: ws-one\ndescription: Y.\n---\nz\n' > "$T/taken.md"
  if out="$(_sk add --file "$T/taken.md" 2>&1)"; then echo "a taken name was added"; return 1; fi
  [ -f "$tr/ancient.1.json" ] || { echo "a refused add pruned the trash: $out"; return 1; }
  if out="$(_sk rm linear 2>&1)"; then echo "a plane skill was removed"; return 1; fi
  [ -f "$tr/ancient.1.json" ] || { echo "a refused rm pruned the trash: $out"; return 1; }
  printf -- '---\nname: broken\n---\n' > "$T/broken.md"
  if out="$(_sk add --file "$T/broken.md" 2>&1)"; then echo "an invalid SKILL.md was added"; return 1; fi
  ! ls -A "$HOME/.local/share/cel/skills" | grep -q '^\.incoming' || { echo "a refused add left a .incoming file"; return 1; }
}

# a1: a trash note whose JSON does not read is kept, and the prune names it.
test_a_trash_note_that_does_not_read_is_kept_and_named() {
  _sk_fixture
  local tr="$HOME/.local/share/cel/skills/trash" out
  mkdir -p "$tr/broken.2" && printf -- '---\nname: broken\ndescription: B.\n---\nb\n' > "$tr/broken.2/SKILL.md"
  printf '{not json' > "$tr/broken.2.json"
  out="$(_sk rm ws-one 2>&1)" || { echo "rm refused: $out"; return 1; }
  [ -f "$tr/broken.2.json" ] && [ -d "$tr/broken.2" ] || { echo "a trash note that does not read was deleted"; return 1; }
  assert_contains "$out" "broken.2.json" || return 1
}

# a2: a delete stopped between its steps leaves the skill in place or a trash entry
# that restore puts back. CEL_SKILLS_STOP_AT stops a write after a named step (under
# the suite only): "noted" once the trash note is written, "moved" once the folder is.
test_a_delete_stopped_between_its_steps_leaves_the_skill_or_a_restorable_entry() {
  local step out
  for step in noted moved; do
    _sk_fixture
    if out="$(CEL_SKILLS_STOP_AT=$step "$CEL_ROOT/bin/cel" skills rm ws-one 2>&1)"; then
      echo "a delete stopped at $step finished: $out"; return 1
    fi
    [ -f "$T/alpha/skills/ws-one/SKILL.md" ] && continue
    _sk restore ws-one >/dev/null 2>&1 \
      || { echo "a delete stopped at $step left neither the skill nor a restorable entry"; return 1; }
    [ -f "$T/alpha/skills/ws-one/SKILL.md" ] || { echo "restore after $step did not put ws-one back"; return 1; }
  done
}

# a3: a URL whose response is over the cap is cut off when it passes the cap, even
# with no Content-Length. The stub sends 20 caps (STUB_BYTES) and touches STUB_DONE
# only if it sent all of it.
test_a_url_over_the_size_cap_is_cut_off_even_when_the_server_sends_no_content_length() {
  _sk_fixture
  mkdir -p "$T/stub"
  cat > "$T/stub/curl" <<'SH'
#!/bin/bash
out=""
while [ $# -gt 0 ]; do [ "$1" = -o ] && out="$2"; shift; done
yes "a line of a skill that never ends" | { if [ -n "$out" ]; then head -c "$STUB_BYTES" > "$out"; else head -c "$STUB_BYTES"; fi; } || exit 1
touch "$STUB_DONE"
SH
  chmod +x "$T/stub/curl"
  local out
  if out="$(STUB_BYTES=$((20 * 262144)) STUB_DONE="$T/stub/done" CEL_SKILLS_CURL="$T/stub/curl" \
      "$CEL_ROOT/bin/cel" skills add --url https://github.com/acme/skills/blob/main/skills/big/SKILL.md 2>&1)"; then
    echo "an over-cap URL was added"; return 1
  fi
  assert_contains "$out" "larger than" || return 1
  [ ! -e "$T/stub/done" ] || { echo "the fetch read the whole over-cap response (no Content-Length)"; return 1; }
  [ ! -e "$HOME/.omp/agent/managed-skills/big" ] || { echo "a refused URL was written"; return 1; }
}

# a1: an add stopped by a signal while it fetches leaves no .incoming file behind. The stub
# writes part of the body, says so, and hangs until the add is stopped.
test_an_add_stopped_while_it_fetches_leaves_no_incoming_file() {
  _sk_fixture
  mkdir -p "$T/stub"
  cat > "$T/stub/curl" <<'SH'
#!/bin/bash
printf -- '---\nname: half\n'
touch "$STUB_STARTED"
sleep 30
SH
  chmod +x "$T/stub/curl"
  local pid i
  # in its own process group, so the stop reaches the fetch too, as Ctrl-C in a terminal does
  STUB_STARTED="$T/stub/started" CEL_SKILLS_CURL="$T/stub/curl" \
    setsid "$CEL_ROOT/bin/cel" skills add --url https://github.com/acme/skills/blob/main/skills/half/SKILL.md >/dev/null 2>&1 &
  pid=$!
  for i in $(seq 1 50); do [ -e "$T/stub/started" ] && break; sleep 0.1; done
  [ -e "$T/stub/started" ] || { kill -- "-$pid" 2>/dev/null; echo "the stub never started"; return 1; }
  ls -A "$HOME/.local/share/cel/skills" | grep -q '^\.incoming' || { kill -- "-$pid" 2>/dev/null; echo "no .incoming file while fetching (the test proves nothing)"; return 1; }
  kill -TERM -- "-$pid"; wait "$pid" 2>/dev/null || true
  ! ls -A "$HOME/.local/share/cel/skills" | grep -q '^\.incoming' || { echo "an add stopped while fetching left a .incoming file"; return 1; }
}

# ---- b138: when each skill was last read, and the monthly clear-out card ----------------------

# Session logs of the three runtimes, in the shape each writes a tool call. $1 is a stand-in
# for a skill path; a read of box-one by omp on 12-10, of ws-one by Claude's Skill tool on 12-02,
# of prod-one's text by a WRITE (never a read) on 12-12, and a mention in plain text on 12-13.
_sk_logs() {
  local o="$T/logs/.omp/agent/sessions/p" c="$T/logs/.claude/projects/p" i="$T/logs/.pi/agent/sessions/p"
  mkdir -p "$o" "$c" "$i"
  printf '%s\n' \
    '{"type":"session","timestamp":"2026-11-20T08:00:00.000Z"}' \
    '{"type":"message","timestamp":"2026-12-10T09:00:00.000Z","message":{"role":"assistant","content":[{"type":"toolCall","name":"read","arguments":{"path":"/home/x/.omp/agent/managed-skills/box-one/SKILL.md"}}]}}' \
    '{"type":"message","timestamp":"2026-12-12T09:00:00.000Z","message":{"role":"assistant","content":[{"type":"toolCall","name":"write","arguments":{"path":"/x/skills/prod-one/SKILL.md","content":"new text"}}]}}' \
    '{"type":"message","timestamp":"2026-12-13T09:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"see prod-one/SKILL.md"}]}}' > "$o/a.jsonl"
  printf '%s\n' \
    '{"type":"assistant","timestamp":"2026-12-02T10:00:00.000Z","message":{"content":[{"type":"tool_use","name":"Skill","input":{"skill":"ws-one"}}]}}' > "$c/b.jsonl"
  printf '%s\n' \
    '{"type":"message","timestamp":1796428800000,"message":{"role":"assistant","content":[{"type":"toolCall","name":"read","arguments":{"path":"skill://their-one"}}]}}' > "$i/c.jsonl"
  export CEL_SKILLS_LOG_ROOTS="$T/logs/.omp/agent/sessions:$T/logs/.claude/projects:$T/logs/.pi/agent/sessions"
}
_sk_age() { # <name> <date>: its SKILL.md is that old (a learned skill's created date is its file's when no provenance says)
  touch -d "$2" "$(_sk list --json | jq -r --arg n "$1" '.[] | select(.name == $n) | .path')/SKILL.md"
}
_sk_now() { export CEL_SKILLS_NOW; CEL_SKILLS_NOW="$(date -u -d "${1:-2026-12-17}" +%s)"; }

# a1: reads in the logs of omp, Claude and Pi are recorded; a write, a mention and a list are not
test_the_last_read_of_each_skill_comes_from_the_session_logs_of_every_runtime() {
  _sk_fixture; _sk_logs
  assert_eq "$(_sk list --json | jq -r '.[] | select(.name == "box-one") | .last_read')" "null" || return 1
  _sk reads --scan --json >/dev/null || { echo "scan failed"; return 1; }
  local rows; rows="$(_sk list --json)"
  row() { jq -r --arg n "$1" '.[] | select(.name == $n) | .last_read' <<< "$rows"; }
  assert_eq "$(row box-one)" "2026-12-10T09:00:00Z" || return 1
  assert_eq "$(row ws-one)" "2026-12-02T10:00:00Z" || return 1
  assert_eq "$(row their-one)" "2026-12-05T00:00:00Z" || return 1
  assert_eq "$(row prod-one)" "null" || { echo "a write or a mention counted as a read"; return 1; }
  assert_eq "$(_sk reads --json | jq -r .since)" "2026-11-20T08:00:00Z" || return 1
}

# a1: a scan reads only what was added since the last one, and keeps the later date
test_a_second_scan_reads_what_was_added_and_keeps_the_latest_read() {
  _sk_fixture; _sk_logs
  _sk reads --scan >/dev/null
  printf '%s\n' '{"type":"message","timestamp":"2026-12-15T09:00:00.000Z","message":{"role":"assistant","content":[{"type":"toolCall","name":"read","arguments":{"path":"/x/box-one/SKILL.md"}}]}}' >> "$T/logs/.omp/agent/sessions/p/a.jsonl"
  printf '%s' '{"type":"message","timestamp":"2026-12-16T09:00:00.000Z","message":{"role":"assistant","content":[{"type":"toolCall","name":"read","arguments":{"path":"/x/ws-one/SKILL.md"' >> "$T/logs/.omp/agent/sessions/p/a.jsonl"
  _sk reads --scan >/dev/null
  local rows; rows="$(_sk list --json)"
  assert_eq "$(jq -r '.[] | select(.name == "box-one") | .last_read' <<< "$rows")" "2026-12-15T09:00:00Z" || return 1
  assert_eq "$(jq -r '.[] | select(.name == "ws-one") | .last_read' <<< "$rows")" "2026-12-02T10:00:00Z" || { echo "a line still being written counted"; return 1; }
}

# a1, a3: the audit lists learned skills not read for 60 days and costs the list in tokens
test_the_audit_lists_the_learned_skills_not_read_in_sixty_days_and_their_token_cost() {
  _sk_fixture; _sk_logs
  _sk_age box-one 2026-01-01; _sk_age ws-one 2026-01-01; _sk_age prod-one 2026-12-01
  _sk reads --scan >/dev/null; _sk_now 2026-12-17
  local a; a="$(_sk audit --json)" || { echo "audit failed"; return 1; }
  # box-one was read 12-10 (kept), ws-one 12-02 (kept), prod-one is new: none unread yet
  assert_eq "$(jq -r .count <<< "$a")" "0" || return 1
  _sk_now 2027-03-01
  a="$(_sk audit --json)"
  assert_eq "$(jq -r '[.unread[].name] | sort | join(",")' <<< "$a")" "box-one,prod-one,ws-one" || return 1
  _sk_now 2027-02-05
  a="$(_sk audit --json)"
  assert_eq "$(jq -r '[.unread[].name] | sort | join(",")' <<< "$a")" "prod-one,ws-one" || return 1
  assert_eq "$(jq -r .days <<< "$a")" "60" || return 1
  # tokens: a skill costs its name and description, four characters a token
  assert_eq "$(jq -r '.unread[] | select(.name == "ws-one") | .tokens' <<< "$a")" "$(( ( $(printf 'ws-oneA workspace skill of alpha.' | wc -c) + 3 ) / 4 ))" || return 1
  local now after; now="$(jq -r .cost.box.now.tokens <<< "$a")"; after="$(jq -r .cost.box.after.tokens <<< "$a")"
  [ "$now" -gt 0 ] && [ "$after" = "$now" ] || { echo "box tokens $now -> $after: box-one was read, so the box list is unchanged"; return 1; }
  assert_eq "$(jq -r '.cost.workspaces.alpha | [.now.count, .after.count] | @csv' <<< "$a")" "2,0" || return 1
  [ "$(jq -r '.cost.agent.after' <<< "$a")" -lt "$(jq -r '.cost.agent.now' <<< "$a")" ] || { echo "a clear-out does not lower the agent's tokens"; return 1; }
  # the day count is the owner's to change
  assert_eq "$(CEL_SKILLS_UNREAD_DAYS=30 _sk audit --json | jq -r '.days')" "30" || return 1
}
