# shellcheck shell=bash
# The list editors of lib/yaml.sh (_yaml_set_item_key, _yaml_set_top_key), run directly on a hand-written
# workspace.yaml: they add or remove one name in a key's list and keep every comment and every other line.
# The skills verbs (cel skills off|on, set-on|set-off) are the callers; their tests are in skills.test.sh.

_yl_setup() { # a temp dir T with HOME, and the libraries sourced
  T="$(mktemp -d)"
  trap 'rm -rf "$T"' EXIT
  export RUSTUP_HOME="${RUSTUP_HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)/.rustup}"
  export CARGO_HOME="${CARGO_HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)/.cargo}"
  export HOME="$T/home"; mkdir -p "$HOME"
  source "$CEL_ROOT/lib/common.sh"; source "$CEL_ROOT/lib/workspace.sh"
}

# The comments of a file, one per line, in order: the text from each "#" that starts a comment.
_yl_comments() { # <file>
  grep -o '\(^\|[[:space:]]\)#.*' "$1" | sed 's/^[[:space:]]*//'
}

_yl_names() { # <file> <jq path over the document> -> the list, one per line
  yq -r "$2 // [] | .[]" "$1"
}

test_add_and_remove_in_a_block_list_keep_every_comment() {
  _yl_setup
  cat > "$T/w.yaml" <<'YAML'
# top
name: alpha
products:
  # above widget
  - name: widget   # beside name
    repos: [app]
    skills_off:
      # above the first
      - box-one   # trailing on box-one
      # commented out:
      # - old-one
      - prod-two
    # inside widget
    mode: solo
repos:
  - name: app
YAML
  local want_all='# top
# above widget
# beside name
# above the first
# trailing on box-one
# commented out:
# - old-one
# inside widget'
  _yaml_set_item_key "$T/w.yaml" products widget skills_off '["box-one","prod-two","new-one"]' || { echo "add refused"; return 1; }
  assert_eq "$(_yl_comments "$T/w.yaml")" "$want_all" || return 1
  assert_eq "$(_yl_names "$T/w.yaml" '.products[0].skills_off')" "$(printf 'box-one\nprod-two\nnew-one')" || return 1
  _yaml_set_item_key "$T/w.yaml" products widget skills_off '["prod-two","new-one"]' || { echo "remove refused"; return 1; }
  # the removed name's own trailing comment goes with its line; every other comment stays, in order
  assert_eq "$(_yl_comments "$T/w.yaml")" "$(printf '%s\n' "$want_all" | grep -vxF '# trailing on box-one')" || return 1
  assert_eq "$(_yl_names "$T/w.yaml" '.products[0].skills_off')" "$(printf 'prod-two\nnew-one')" || return 1
  return 0
}

test_the_top_level_list_adds_and_removes_with_its_comments_kept() {
  _yl_setup
  cat > "$T/w.yaml" <<'YAML'
# top
name: alpha
# above the list
skill_sets:
  - set-one   # the set
  # not yet:
  # - set-three
skills_off: [box-one]  # keep
repos:
  - name: app
YAML
  _yaml_set_top_key "$T/w.yaml" skill_sets '["set-one","set-two"]' || { echo "top add refused"; return 1; }
  assert_eq "$(_yl_comments "$T/w.yaml")" "$(printf '# top\n# above the list\n# the set\n# not yet:\n# - set-three\n# keep')" || return 1
  assert_eq "$(_yl_names "$T/w.yaml" '.skill_sets')" "$(printf 'set-one\nset-two')" || return 1
  _yaml_set_top_key "$T/w.yaml" skills_off '[]' || { echo "top empty refused"; return 1; }
  assert_eq "$(_yl_comments "$T/w.yaml")" "$(printf '# top\n# above the list\n# the set\n# not yet:\n# - set-three\n# keep')" || return 1
  assert_eq "$(yq -r 'has("skills_off")' "$T/w.yaml")" "false" || return 1
  return 0
}

test_a_second_yaml_document_is_refused_in_words() {
  _yl_setup
  printf 'products:\n  - name: widget\n    repos: [app]\n---\nproducts: []\n' > "$T/w.yaml"
  cp "$T/w.yaml" "$T/before"
  local out
  out="$(_yaml_set_item_key "$T/w.yaml" products widget skills_off '["set-one"]' 2>&1)" && { echo "a two-document file was edited"; return 1; }
  assert_contains "$out" "more than one YAML document" || { echo "the refusal does not say so: $out"; return 1; }
  case "$out" in *Traceback*) echo "a traceback reached the user: $out"; return 1;; esac
  cmp -s "$T/before" "$T/w.yaml" || return 1
  return 0
}

# A name YAML would read as something else (on, 123, yes) is written quoted, so it reads back as the name.
test_names_yaml_would_read_as_something_else_are_written_quoted() {
  _yl_setup
  printf 'products:\n  - name: widget\n    repos: [app]\n' > "$T/w.yaml"
  _yaml_set_item_key "$T/w.yaml" products widget skills_off '["on","123","yes"]' || { echo "block add refused"; return 1; }
  assert_eq "$(yq -c '.products[0].skills_off' "$T/w.yaml")" '["on","123","yes"]' || return 1
  _yaml_set_item_key "$T/w.yaml" products widget skills_off '["set-one","no"]' || { echo "flow add refused"; return 1; }
  assert_eq "$(yq -c '.products[0].skills_off' "$T/w.yaml")" '["set-one","no"]' || return 1
  return 0
}

test_a_one_line_flow_list_stays_flow_with_only_the_name_changed() {
  _yl_setup
  cat > "$T/w.yaml" <<'YAML'
products:
  - name: widget
    repos: [app]
    skills_off: [box-one, prod-two]  # keep this
YAML
  _yaml_set_item_key "$T/w.yaml" products widget skills_off '["box-one","prod-two","new-one"]' || return 1
  assert_eq "$(sed -n 4p "$T/w.yaml")" '    skills_off: [box-one, prod-two, new-one]  # keep this' || return 1
  _yaml_set_item_key "$T/w.yaml" products widget skills_off '["prod-two","new-one"]' || return 1
  assert_eq "$(sed -n 4p "$T/w.yaml")" '    skills_off: [prod-two, new-one]  # keep this' || return 1
  return 0
}

test_removing_the_last_name_keeps_the_standalone_comments_and_the_key_comment() {
  _yl_setup
  cat > "$T/w.yaml" <<'YAML'
products:
  - name: widget
    repos: [app]
    # above the list
    skills_off:  # the switch
      - box-one
    # below the list
    mode: solo
YAML
  _yaml_set_item_key "$T/w.yaml" products widget skills_off '[]' || { echo "emptying refused"; return 1; }
  assert_eq "$(_yl_comments "$T/w.yaml")" "$(printf '# above the list\n# the switch\n# below the list')" || return 1
  assert_eq "$(yq -r '.products[0] | has("skills_off")' "$T/w.yaml")" "false" || return 1
  return 0
}

test_a_multi_line_flow_list_is_refused_and_nothing_is_written() {
  _yl_setup
  printf 'products:\n  - name: widget\n    skills_off: [box-one,  # why\n      prod-two]\n' > "$T/w.yaml"
  cp "$T/w.yaml" "$T/before"
  ! _yaml_set_item_key "$T/w.yaml" products widget skills_off '["box-one","new-one"]' 2>/dev/null || { echo "a multi-line flow list was edited"; return 1; }
  cmp -s "$T/before" "$T/w.yaml" || { echo "a refused edit changed the file"; return 1; }
  return 0
}

test_a_crlf_file_is_refused_with_the_reason_and_nothing_is_written() {
  _yl_setup
  printf 'products:\r\n  - name: widget\r\n    repos: [app]\r\n' > "$T/w.yaml"
  cp "$T/w.yaml" "$T/before"
  local out
  out="$(_yaml_set_item_key "$T/w.yaml" products widget skills_off '["new-one"]' 2>&1)" && { echo "a CRLF file was edited"; return 1; }
  assert_contains "$out" "CRLF" || return 1
  cmp -s "$T/before" "$T/w.yaml" || { echo "a refused CRLF edit changed the file"; return 1; }
  return 0
}

test_the_name_need_not_be_the_items_first_key() {
  _yl_setup
  cat > "$T/w.yaml" <<'YAML'
products:
  - repos: [app]
    name: widget
    mode: solo
YAML
  _yaml_set_item_key "$T/w.yaml" products widget skills_off '["new-one"]' || { echo "the item with name second was not found"; return 1; }
  assert_eq "$(_yl_names "$T/w.yaml" '.products[0].skills_off')" "new-one" || return 1
  assert_eq "$(yq -r '.products[0].name' "$T/w.yaml")" "widget" || return 1
  return 0
}

test_a_flow_item_is_refused_and_the_message_says_what_to_write_by_hand() {
  _yl_setup
  printf 'products:\n  - { name: gadget, repos: [gizmo] }\n' > "$T/w.yaml"
  cp "$T/w.yaml" "$T/before"
  local out
  out="$(_yaml_set_item_key "$T/w.yaml" products gadget skills_off '["new-one"]' 2>&1)" && { echo "a flow item was edited"; return 1; }
  assert_contains "$out" "by hand" || return 1
  assert_contains "$out" "products" || return 1
  assert_contains "$out" "gadget" || return 1
  cmp -s "$T/before" "$T/w.yaml" || return 1
  return 0
}

test_a_quoted_key_name_is_refused() {
  _yl_setup
  printf 'products:\n  - name: widget\n    "skills_off": [box-one]\n' > "$T/w.yaml"
  cp "$T/w.yaml" "$T/before"
  ! _yaml_set_item_key "$T/w.yaml" products widget skills_off '["new-one"]' 2>/dev/null || { echo "a quoted key was edited"; return 1; }
  cmp -s "$T/before" "$T/w.yaml" || return 1
  return 0
}
