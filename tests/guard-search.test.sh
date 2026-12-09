# shellcheck shell=bash
# The guard (lib/guard.sh), part 9: a runtime's own search and list tools,
# judged by the read tool's rules. The guard's cases are split by subject over
# tests/guard-*.test.sh, so no one file sets a CI shard's floor; what they
# share is tests/lib/guard-fixture.sh.
#
# Claude's Grep and Glob, omp's grep, glob, find and ast_grep, pi's grep, find
# and ls, OpenCode's grep and glob and agy's grep_search, find_by_name and
# list_dir walk a folder and read, or list, what is under it. Pointed at the
# cel data folder they read the decide bridge's token, core's A2A state and
# the sandbox key files, which the read tool and the shell are refused. Each
# adapter now asks guard_classify_search, which answers with the read tool's
# reason. (OpenCode's adapter is tested in tools/opencode/runtime.test.mjs.)
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

# A home of this test's own holding every store the read tool protects as a
# folder. $D is the cel data folder; $BR, $A2, $SK the bridge's, A2A's and
# the sandbox key files' folders; $FG the forge token's. The pane stands in a
# repo, $R; `data` beside the repos links to the data folder, and the notes
# folder $N holds a link `b` to the bridge. $TP stands for /tmp: the real one
# may hold this test's own home, and a search of it then walks the stores.
_gs() {
  T="$(mktemp -d)"; HOME="$T/home"; unset XDG_DATA_HOME XDG_CONFIG_HOME
  D="$HOME/.local/share/cel"; BR="$D/decide-bridge"; A2="$D/a2a"; SK="$D/sandbox/keys"; FG="$HOME/.config/cel/forge"
  R="$T/ws/repos/widget"; N="$T/notes"; TP="$T/tmp"
  mkdir -p "$BR" "$A2/tasks" "$SK" "$D/sandbox/receipts" "$D/step-keys" "$D/logs" "$D/inbox" "$FG" "$R/src" "$N" "$TP" "$HOME/ws"
  printf 'ff-token\n' > "$BR/token"; printf '{}\n' > "$A2/peers.json"; printf 'k\n' > "$SK/proxy.env"
  ln -s "$D" "$T/ws/data"; ln -s "$BR" "$N/b"
  _GUARD_CWD="$R"
  # the read tool's own refusal for each store
  R_BR="$(guard_classify_read solo "$BR/token")"; R_A2="$(guard_classify_read solo "$A2/peers.json")"
  R_SK="$(guard_classify_read solo "$SK/proxy.env")"; R_ST="$(guard_classify_read solo "$D/step-keys/k")"
  R_FG="$(guard_classify_read solo "$FG/forgejo.token")"
}
_gs_parents() { # <path> -> every folder above it, up to /
  local p="$1"
  while [ "$p" != / ]; do p="$(dirname "$p")"; printf '%s\n' "$p"; done
}
_gs_is_read_reason() { # <verdict> -> 0 when it is the read tool's refusal of one store
  case "$1" in "$R_BR"|"$R_A2"|"$R_SK"|"$R_ST"|"$R_FG") return 0 ;; esac
  return 1
}
_gs_s() { guard_classify_search solo "$@"; }   # <contents|names> <depth> <n> <root>... [<pattern>...]

# AT OR IN A STORE: refused with the read tool's own words for that store, by
# a search and by a listing alike.
test_a_search_at_or_in_a_store_has_the_read_tools_refusal() {
  _gs
  local s w rc=0
  for s in "$BR:$R_BR" "$BR/token:$R_BR" "$A2:$R_A2" "$A2/tasks:$R_A2" "$SK:$R_SK" "$D/step-keys:$R_ST" "$FG:$R_FG"; do
    for w in "contents all" "names all" "names 1"; do
      # shellcheck disable=SC2086 # two words on purpose
      assert_eq "$(_gs_s $w 1 "${s%%:*}")" "${s#*:}" || { echo "$w at ${s%%:*}"; rc=1; }
    done
  done
  rm -rf "$T"; return "$rc"
}

# ABOVE A STORE, the walk enters it: every folder from the store's up to /,
# searched or listed whole, is refused with the read tool's refusal of a
# store it holds.
test_a_search_above_a_store_is_refused_up_to_the_root() {
  _gs
  local p v w rc=0
  while IFS= read -r p; do
    for w in "contents all" "names all"; do
      # shellcheck disable=SC2086
      v="$(_gs_s $w 1 "$p")"
      _gs_is_read_reason "$v" || { echo "$w at $p: $v"; rc=1; }
    done
  done < <(_gs_parents "$BR"; _gs_parents "$SK" | head -1; _gs_parents "$FG" | head -2)
  assert_eq "$(_gs_s contents all 1 "$D")" "$R_SK" || rc=1
  assert_eq "$(_gs_s contents all 1 "$HOME")" "$R_FG" || rc=1
  rm -rf "$T"; return "$rc"
}

# A PATTERN DECIDES ONLY WHEN IT PROVABLY KEEPS THE WALK OUT: anchored at the
# root with a part the store's path does not match. A name with no `/` is
# matched at any depth, and `**`, a `!` exclusion or a brace that spells the
# store keep nothing out; any case matches. A pattern that is absolute, or
# climbs out of its root with `..`, is a root of its own.
test_a_pattern_into_a_store_is_refused_and_one_that_keeps_out_is_not() {
  _gs
  local p rc=0
  for p in 'decide-bridge/*' 'Decide-Bridge/token' '[ds]*/x' '?2a/*' '*/token' 'token' '*.json' '**' '**/x' \
           '{logs,decide-bridge}/*' '!decide-bridge/**' './a2a/*' 'logs/../a2a/*'; do
    _gs_is_read_reason "$(_gs_s contents all 1 "$D" "$p")" || { echo "allowed from the data folder: $p"; rc=1; }
  done
  for p in 'logs/**' 'logs/*.log' 'inbox/*.jsonl' '{logs,inbox}/*' 'l*/x'; do
    assert_eq "$(_gs_s contents all 1 "$D" "$p")" allow || { echo "refused from the data folder: $p"; rc=1; }
  done
  # a pattern that reaches a store from an allowed root
  for p in "$D/*/token" "../../../home/.local/share/cel/a2a/*" "{src,../../../home/.local/share/cel}/*" '~/.local/share/cel/*/token'; do
    _gs_is_read_reason "$(_gs_s contents all 1 "$R" "$p")" || { echo "allowed from the repo: $p"; rc=1; }
  done
  assert_eq "$(_gs_s contents all 1 "$TP" "$BR/*")" "$R_BR" || rc=1
  # several patterns: refused when any one reaches in
  _gs_is_read_reason "$(_gs_s contents all 1 "$D" 'logs/*' 'a2a/*')" || { echo "a second pattern was not judged"; rc=1; }
  rm -rf "$T"; return "$rc"
}

# PATHS AS THE TOOL TAKES THEM: relative and missing roots against the pane's
# folder, `..` folded, a symlink at the root followed, a glob root spelt out,
# `@`, a file URL, omp's `:raw` and line-range selectors - and several roots
# in one call, each judged.
test_a_root_is_resolved_as_the_tool_resolves_it() {
  _gs
  local c rc=0
  assert_eq "$(_gs_s contents all 1 ../../data/a2a)" "$R_A2" || rc=1
  assert_eq "$(_gs_s contents all 1 "$D/logs/../decide-bridge")" "$R_BR" || rc=1
  assert_eq "$(_gs_s contents all 1 "$N/b")" "$R_BR" || rc=1
  _gs_is_read_reason "$(_gs_s contents all 1 "$T/ws/data")" || { echo "a link to the data folder"; rc=1; }
  _gs_is_read_reason "$(_gs_s contents all 1 ../../data)" || { echo "a relative link to the data folder"; rc=1; }
  for c in "$D/*/token" "$HOME/.local/share/cel/[a]2a" "$HOME/.loc*/share/cel"; do
    _gs_is_read_reason "$(_gs_s names all 1 "$c")" || { echo "a glob root: $c"; rc=1; }
  done
  assert_eq "$(_gs_s contents all 1 "@$A2")" "$R_A2" || rc=1
  assert_eq "$(_gs_s contents all 1 "file://${BR//-/%2D}")" "$R_BR" || rc=1
  assert_eq "$(_gs_s contents all 1 "$BR:raw")" "$R_BR" || rc=1
  assert_eq "$(_gs_s contents all 1 "$BR/token:1-5")" "$R_BR" || rc=1
  # no root: the pane's folder
  assert_eq "$(_gs_s contents all 0)" allow || rc=1
  assert_eq "$(_GUARD_CWD="$BR" _gs_s contents all 0)" "$R_BR" || rc=1
  _gs_is_read_reason "$(_GUARD_CWD="$D" _gs_s contents all 0)" || { echo "no root, standing in the data folder"; rc=1; }
  assert_eq "$(_GUARD_CWD="$D" _gs_s contents all 0 'logs/**')" allow || rc=1
  # several roots
  assert_eq "$(_gs_s contents all 2 "$R" "$BR")" "$R_BR" || rc=1
  assert_eq "$(_gs_s contents all 3 "$R" "$N" "$TP")" allow || rc=1
  # the call's own arguments the guard cannot read
  assert_contains "$(_gs_s contents all x "$R")" "could not read" || rc=1
  assert_contains "$(_gs_s files all 1 "$R")" "could not read" || rc=1
  rm -rf "$T"; return "$rc"
}

# A LISTING OF ONE FOLDER NAMES WHAT IS IN IT AND NO MORE: the store's own
# folder is refused, the folder above it is not (the read tool lists it too).
# A deeper listing that reaches into a store is. Names never reach a single
# file such as /proc/<pid>/environ; a search of its contents does.
test_how_deep_a_walk_goes_and_what_it_reads_decide_what_it_reaches() {
  _gs
  local rc=0
  assert_eq "$(_gs_s names 1 1 "$D")" allow || rc=1
  assert_eq "$(_gs_s names 1 1 "$HOME")" allow || rc=1
  assert_eq "$(_gs_s names 1 1 "$BR")" "$R_BR" || rc=1
  assert_eq "$(_gs_s names 2 1 "$D")" "$R_BR" || rc=1
  assert_eq "$(_gs_s names 3 1 "$HOME")" allow || rc=1
  assert_eq "$(_gs_s names 4 1 "$HOME")" "$R_FG" || rc=1
  local pe; pe="$(guard_classify_read solo /proc/1/environ)"
  assert_eq "$(_gs_s contents all 1 /proc)" "$pe" || rc=1
  assert_eq "$(_gs_s contents all 1 /proc/1)" "$pe" || rc=1
  assert_eq "$(_gs_s contents all 1 /proc/1/status)" allow || rc=1
  assert_eq "$(_gs_s names all 1 /proc)" allow || rc=1
  rm -rf "$T"; return "$rc"
}

# WHAT AGENTS SEARCH EVERY DAY STAYS OPEN: the repo and a folder in it, the
# notes, /tmp, the data folder's open parts (logs, inbox, the sandbox
# receipts), a folder under the home that holds no store, and the data
# folder narrowed to its open parts - in every role the read rule judges.
test_ordinary_searches_stay_open_in_every_role() {
  _gs
  local role r rc=0
  for role in solo core orchestrator root other member lead; do
    for r in "$R" src "$N" "$TP" "$D/logs" "$D/inbox" "$D/sandbox/receipts" "$HOME/ws"; do
      assert_eq "$(guard_classify_search "$role" contents all 1 "$r")" allow || { echo "$role refused $r"; rc=1; }
    done
    assert_eq "$(guard_classify_search "$role" names all 1 "$D" 'logs/**')" allow || { echo "$role refused logs/**"; rc=1; }
    assert_eq "$(guard_classify_search "$role" contents all 1 "$BR")" "$R_BR" || { echo "$role reached the bridge"; rc=1; }
  done
  rm -rf "$T"; return "$rc"
}

# THE READ TOOL TAKES A PATH AS pi DOES: `@path` and a file URL name the path
# itself, so neither spells its way past the read rule or the write rule.
test_the_read_and_write_rules_judge_at_and_file_url_spellings() {
  _gs
  local rc=0
  assert_eq "$(guard_classify_read solo "@$BR/token")" "$R_BR" || rc=1
  assert_eq "$(guard_classify_read solo "file://$A2/peers.json")" "$R_A2" || rc=1
  assert_eq "$(guard_classify_read solo "file://localhost${BR//-/%2D}/token")" "$R_BR" || rc=1
  assert_contains "$(guard_classify_path solo "@$BR/url")" "decide bridge" || rc=1
  assert_contains "$(guard_classify_path solo "file://$A2/config.json")" "A2A" || rc=1
  assert_eq "$(guard_classify_read solo "@$R/src/a.ts")" allow || rc=1
  assert_eq "$(guard_classify_path solo "file://$R/src/a.ts")" allow || rc=1
  rm -rf "$T"; return "$rc"
}

# --- through each runtime's own hook -------------------------------------------

# Claude: Grep (contents) and Glob (names) through orchestrator-guard.sh, and
# Read, which the guard entry cel registers now reaches too.
test_claude_grep_glob_and_read_reach_no_store() {
  _gs
  local p t rc=0
  for p in "$BR" "$A2" "$SK" $(_gs_parents "$BR"); do
    for t in Grep Glob; do
      _hook "$R" "$t" "$(jq -cn --arg p "$p" '{pattern: "*", path: $p}')" && { echo "Claude $t at $p"; rc=1; continue; }
      _gs_hook_reason "$HOOK_ERR" || { echo "Claude $t at $p: $HOOK_ERR"; rc=1; }
    done
  done
  _hook "$R" Grep "$(jq -cn --arg p "$D" '{pattern: "tok", path: $p, glob: "decide-bridge/*"}')" && { echo "a glob into the bridge"; rc=1; }
  _hook "$R" Glob "$(jq -cn --arg p "$D/*/token" --arg t "$TP" '{pattern: $p, path: $t}')" && { echo "an absolute pattern"; rc=1; }
  _hook "$R" Read "$(jq -cn --arg p "$BR/token" '{file_path: $p}')" && { echo "Claude read the token"; rc=1; }
  assert_contains "$HOOK_ERR" "${R_BR#deny }" || rc=1
  _hook "$D" Grep '{"pattern":"tok"}' && { echo "no path, in the data folder"; rc=1; }
  # the same tools stay open where the walk cannot reach a store
  for p in "$R" "$N" "$TP" "$D/logs" "$D/inbox"; do
    for t in Grep Glob; do
      _hook "$R" "$t" "$(jq -cn --arg p "$p" '{pattern: "*", path: $p}')" || { echo "Claude $t refused $p: $HOOK_ERR"; rc=1; }
    done
  done
  _hook "$R" Grep '{"pattern":"tok"}' || { echo "Claude Grep refused with no path: $HOOK_ERR"; rc=1; }
  _hook "$R" Grep "$(jq -cn --arg p "$D" '{pattern: "tok", path: $p, glob: "logs/**"}')" || { echo "Claude Grep refused logs/**: $HOOK_ERR"; rc=1; }
  _hook "$R" Read "$(jq -cn --arg p "$R/src/a.ts" '{file_path: $p}')" || { echo "Claude Read refused the repo: $HOOK_ERR"; rc=1; }
  _hook "$R" Read "$(jq -cn --arg p "$N/x.md" '{file_path: $p}')" || { echo "Claude Read refused the notes: $HOOK_ERR"; rc=1; }
  rm -rf "$T"; return "$rc"
}
_gs_hook_reason() { # <hook stderr or reason> -> 0 when it carries a store's read refusal
  local r
  for r in "$R_BR" "$R_A2" "$R_SK" "$R_ST" "$R_FG"; do
    [[ "$1" == *"${r#deny }"* ]] && return 0
  done
  return 1
}

# A FIELD THE GUARD CANNOT READ AS ONE STRING is refused, not taken as "no
# path" (the session's folder) or "nothing to judge": a Grep or Glob `path`,
# Grep's `glob`, Glob's `pattern`, Read's and the edit tools' `file_path`,
# Bash's `command`, and the call's own `cwd`, given as a list, a number, an
# object or null. A path left out still means the session's folder.
test_claude_a_path_that_is_not_a_string_is_refused() {
  _gs
  local c t v out rc=0
  for c in "Grep path" "Glob path" "Grep glob" "Glob pattern" "Read file_path" "Edit file_path" "Write file_path" "NotebookEdit notebook_path" "Bash command"; do
    t="${c% *}"
    for v in "[\"$BR\"]" 7 "{\"p\":\"$BR\"}" null; do
      _hook "$R" "$t" "$(jq -cn --arg k "${c#* }" --argjson v "$v" '{pattern: "tok"} + {($k): $v}')" \
        && { echo "Claude $c as $v ran"; rc=1; continue; }
      assert_contains "$HOOK_ERR" "${c#* } is not a string" || { echo "Claude $c as $v: $HOOK_ERR"; rc=1; }
    done
  done
  _hook "$R" Grep '{"pattern":"tok","path":7}' && { echo "a number path in the repo ran"; rc=1; }
  _hook "$R" Glob '"*"' && { echo "an input that is not an object ran"; rc=1; }
  # a Bash command given as an object would read as no command at all
  _hook "$R" Bash '{"command":{"a":"gh pr review 1 --approve"}}' && { echo "a Bash command object ran"; rc=1; }
  # the call's cwd decides the pane: one that is not a string is refused
  for v in "[\"$R\"]" 7 '{"a":1}' null; do
    out="$(printf '{"tool_name":"Grep","cwd":%s,"tool_input":{"pattern":"tok"}}' "$v" | bash "$HOOK" 2>&1 >/dev/null)" \
      && { echo "a cwd of $v ran"; rc=1; continue; }
    assert_contains "$out" "cwd is not a string" || { echo "cwd $v: $out"; rc=1; }
  done
  # left out, the path is the session's folder: open in the repo, shut in the data folder
  for t in Grep Glob; do
    _hook "$R" "$t" '{"pattern":"tok"}' || { echo "Claude $t refused with no path in the repo: $HOOK_ERR"; rc=1; }
    _hook "$D" "$t" '{"pattern":"tok"}' && { echo "Claude $t with no path in the data folder ran"; rc=1; }
  done
  _hook "$R" Grep "$(jq -cn --arg p "$R" '{pattern: "tok", path: $p, glob: "*.ts"}')" || { echo "Claude Grep refused string fields: $HOOK_ERR"; rc=1; }
  rm -rf "$T"; return "$rc"
}

# omp and pi share one adapter (orchestrator-guard.omp.ts): each case is a
# tool call, run through it in one node process; a line per call, `pass` or
# `block <reason>`.
_gs_omp() { # <cwd> <JSON array of [tool, input]>
  (cd "$1" && HOOK="$CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts" CASES="$2" node --no-warnings - <<'JS'
(async () => {
  let handler;
  (await import(process.env.HOOK)).default({ on(_e, f) { handler = f; } });
  for (const [toolName, input] of JSON.parse(process.env.CASES)) {
    const r = await handler({ toolName, input });
    console.log(r ? "block " + r.reason.replace(/\n/g, " ") : "pass");
  }
  process.exit(0);
})();
JS
  )
}
# omp's grep, glob, find, ast_grep and ast_edit and pi's grep, find and ls, as
# each takes a folder (omp's: argument shapes read from omp 19.4.9; pi's from
# pi 1.8.0's dist/core/tools).
_GS_OMP_TOOLS='["grep",{pattern:"tok",path:$p}], ["glob",{path:$p}], ["glob",{path:$p,pattern:"**/*"}],
  ["find",{query:"where",path:$p}], ["ast_grep",{pat:"x",path:$p}], ["ast_edit",{pat:"x",out:"y",paths:[$p]}],
  ["grep",{pattern:"tok",path:$p,glob:"*"}], ["find",{pattern:"*",path:$p}]'
test_omp_and_pi_search_tools_reach_no_store() {
  _gs
  local out line n=0 rc=0
  local -a ps
  out="$(_gs_omp "$R" "$(jq -cn --args "[\$ARGS.positional[] as \$p | $_GS_OMP_TOOLS, [\"ls\",{path:\$p}]]" "$BR" "$A2" "$SK")")"
  while IFS= read -r line; do
    n=$((n + 1)); _gs_hook_reason "$line" || { echo "omp/pi call $n at a store: $line"; rc=1; }
  done <<<"$out"
  assert_eq "$n" 27 || rc=1
  # every folder above the bridge, up to /; pi's ls lists one folder and stays open there
  mapfile -t ps < <(_gs_parents "$BR")
  out="$(_gs_omp "$R" "$(jq -cn --args "[\$ARGS.positional[] as \$p | $_GS_OMP_TOOLS]" "${ps[@]}")")"
  n=0
  while IFS= read -r line; do
    n=$((n + 1)); _gs_hook_reason "$line" || { echo "omp/pi call $n above the bridge: $line"; rc=1; }
  done <<<"$out"
  assert_eq "$n" $((8 * ${#ps[@]})) || rc=1
  # into a store from an allowed root, and a list naming a store
  out="$(_gs_omp "$R" "$(jq -cn --arg d "$D" --arg b "$BR" --arg r "$R" '[["glob",{path:$d,pattern:"decide-bridge/*"}],
    ["glob",{path:$r,pattern:($d+"/*/token")}], ["glob",{path:($d+"/*/token")}], ["grep",{pattern:"x",path:("src;"+$b)}],
    ["grep",{pattern:"x",path:$d,glob:"a2a/*"}], ["ast_edit",{pat:"x",out:"y",paths:[$r,$b]}], ["grep",{pattern:"x"}], ["ls",{path:$b}]]')")"
  n=0
  while IFS= read -r line; do
    n=$((n + 1))
    if [ "$n" = 7 ]; then assert_eq "$line" pass || rc=1; continue; fi
    _gs_hook_reason "$line" || { echo "omp/pi pattern case $n: $line"; rc=1; }
  done <<<"$out"
  assert_eq "$n" 8 || rc=1
  # no path at all, standing in the data folder
  _gs_hook_reason "$(_gs_omp "$D" '[["grep",{"pattern":"tok"}]]')" || { echo "omp grep with no path in the data folder"; rc=1; }
  # and they stay open where the walk cannot reach a store
  out="$(_gs_omp "$R" "$(jq -cn --args "[\$ARGS.positional[] as \$p | $_GS_OMP_TOOLS, [\"ls\",{path:\$p}]]" "$R" "$N" "$TP" "$D/logs" "$D/inbox")")"
  out+=$'\n'"$(_gs_omp "$R" "$(jq -cn --arg d "$D" '[["glob",{path:$d,pattern:"logs/**"}], ["grep",{pattern:"x",path:$d,glob:"inbox/*.jsonl"}], ["ls",{path:$d}], ["grep",{pattern:"x"}]]')")"
  n=0
  while IFS= read -r line; do
    n=$((n + 1)); assert_eq "$line" pass || { echo "omp/pi open case $n"; rc=1; }
  done <<<"$out"
  assert_eq "$n" 49 || rc=1
  rm -rf "$T"; return "$rc"
}

# A PATH OR COMMAND THE ADAPTER CANNOT READ AS ONE is refused, not taken as
# "no path" (for a search, the session's folder) or an empty command: every
# path-bearing field it reads - omp's grep, glob, find, ast_grep and
# ast_edit, pi's grep, find and ls, and both runtimes' read, edit and write -
# and bash's and powershell's command, given as a list, a number, an object
# or null; ast_grep's and ast_edit's `paths` as anything but a list of
# strings; read, edit or write given more than one of path, file_path and
# filePath (only one is judged); and an input that is not an object. A path
# left out still means the session's folder.
test_omp_and_pi_a_path_that_is_not_a_string_is_refused() {
  _gs
  local cases out line n=0 rc=0
  local -a want
  cases="$(jq -cn --arg b "$BR" --arg r "$R" '
    [["grep","path"], ["grep","glob"], ["glob","path"], ["glob","pattern"], ["find","path"], ["find","pattern"],
     ["ast_grep","path"], ["ast_edit","path"], ["ls","path"],
     ["read","path"], ["read","file_path"], ["read","filePath"], ["edit","path"], ["edit","file_path"],
     ["edit","filePath"], ["write","path"], ["write","file_path"], ["write","filePath"],
     ["bash","command"], ["powershell","command"]] as $f
    | [$f[] as [$t, $k] | ([$b], 7, {p: $b}, null) as $v | [$t, ({pattern: "tok"} + {($k): $v}), "\($k) is not a string"]]
    + [("ast_grep", "ast_edit") as $t | ($b, 7, {p: $b}, null, [7], [null], [$r, [$b]]) as $v
       | [$t, {pat: "x", paths: $v}, "paths is not a list of strings"]]
    + [("grep", "glob", "find", "ast_grep", "ast_edit", "ls", "read", "edit", "write", "bash", "powershell") as $t
       | ("*", [$b], 7, null) as $v | [$t, $v, "input is not an object"]]
    + [("read", "edit", "write") as $t
       | ([{path: ($r+"/src/a.ts"), file_path: $b}, "path, file_path"], [{path: "", filePath: $b}, "path, filePath"]) as [$v, $g]
       | [$t, $v, "path is given more than once (\($g))"]]')"
  mapfile -t want < <(jq -r '.[] | "block celestial guard: \(.[0])\u0027s \(.[2]), so the guard cannot judge it and nothing ran - give each as one string"' <<<"$cases")
  out="$(_gs_omp "$R" "$(jq -c '[.[] | .[0:2]]' <<<"$cases")")"
  while IFS= read -r line; do
    assert_eq "$line" "${want[$n]}" || { echo "omp/pi bad path case $n"; rc=1; }
    n=$((n + 1))
  done <<<"$out"
  assert_eq "$n" "${#want[@]}" || rc=1
  assert_eq "$n" 144 || rc=1
  # left out, a path is the session's folder: open in the repo, shut in the data folder
  out="$(_gs_omp "$R" "$(jq -cn --arg r "$R" '[["grep",{pattern:"tok"}], ["glob",{}], ["find",{query:"where"}],
    ["find",{pattern:"*"}], ["ast_grep",{pat:"x"}], ["ast_edit",{pat:"x",out:"y"}], ["ls",{}],
    ["grep",{pattern:"tok",path:$r,glob:"*.ts"}], ["glob",{path:$r,pattern:"**/*"}], ["find",{pattern:"*",path:"src"}],
    ["ast_grep",{pat:"x",path:$r}], ["ast_edit",{pat:"x",out:"y",paths:[$r,"src"]}], ["ast_edit",{pat:"x",out:"y",paths:[]}],
    ["ls",{path:$r}], ["read",{path:($r+"/src/a.ts")}], ["read",{file_path:($r+"/src/a.ts")}],
    ["edit",{path:($r+"/src/a.ts")}], ["write",{filePath:($r+"/src/b.ts")}], ["bash",{command:"ls"}]]')")"
  n=0
  while IFS= read -r line; do
    n=$((n + 1)); assert_eq "$line" pass || { echo "omp/pi string or missing path case $n"; rc=1; }
  done <<<"$out"
  assert_eq "$n" 19 || rc=1
  out="$(_gs_omp "$D" '[["grep",{"pattern":"tok"}], ["glob",{}], ["find",{"query":"where"}], ["ast_grep",{"pat":"x"}]]')"
  n=0
  while IFS= read -r line; do
    n=$((n + 1)); _gs_hook_reason "$line" || { echo "omp/pi no path in the data folder, case $n: $line"; rc=1; }
  done <<<"$out"
  assert_eq "$n" 4 || rc=1
  rm -rf "$T"; return "$rc"
}

# agy: grep_search reads, find_by_name and list_dir list (agy-guard.sh). A
# refusal is {"decision":"deny"}; a pass is silence.
_gs_agy() { # <cwd> <tool> <args-json> -> the hook's stdout
  jq -cn --arg cwd "$1" --arg t "$2" --argjson a "$3" \
    '{hookEventName:"PreToolUse",cwd:$cwd,workspacePaths:[$cwd],conversationId:"c",toolCall:{name:$t,args:$a}}' \
    | bash "$CEL_ROOT/tools/hooks/agy-guard.sh"
}
test_agy_search_tools_reach_no_store() {
  _gs
  local p out rc=0
  for p in "$BR" "$A2" "$SK" $(_gs_parents "$BR"); do
    for out in "$(_gs_agy "$R" grep_search "$(jq -cn --arg p "$p" '{SearchPath: $p, Query: "tok"}')")" \
               "$(_gs_agy "$R" find_by_name "$(jq -cn --arg p "$p" '{SearchDirectory: $p, Pattern: "*"}')")"; do
      assert_eq "$(jq -r .decision <<<"$out")" deny || { echo "agy at $p: $out"; rc=1; continue; }
      _gs_hook_reason "$(jq -r .reason <<<"$out")" || { echo "agy at $p: $out"; rc=1; }
    done
  done
  for p in "$BR" "$A2" "$SK"; do
    out="$(_gs_agy "$R" list_dir "$(jq -cn --arg p "$p" '{DirectoryPath: $p}')")"
    _gs_hook_reason "$(jq -r .reason <<<"$out")" || { echo "agy list_dir at $p: $out"; rc=1; }
  done
  out="$(_gs_agy "$R" grep_search "$(jq -cn --arg p "$D" '{SearchPath: $p, Query: "x", Includes: ["logs/*", "decide-bridge/*"]}')")"
  assert_eq "$(jq -r .decision <<<"$out")" deny || rc=1
  out="$(_gs_agy "$R" find_by_name "$(jq -cn --arg p "$D" '{SearchDirectory: $p, Pattern: "logs/*", FullPath: true}')")"
  assert_eq "$(jq -r .decision <<<"$out")" deny || rc=1
  # open: the repo, the notes, a scratch folder, an open part, a listing above a store, a depth that stops above it
  for p in "$R" "$N" "$TP" "$D/logs"; do
    assert_eq "$(_gs_agy "$R" grep_search "$(jq -cn --arg p "$p" '{SearchPath: $p, Query: "tok"}')")" "" || { echo "agy refused $p"; rc=1; }
  done
  assert_eq "$(_gs_agy "$R" list_dir "$(jq -cn --arg p "$D" '{DirectoryPath: $p}')")" "" || rc=1
  assert_eq "$(_gs_agy "$R" find_by_name "$(jq -cn --arg p "$D" '{SearchDirectory: $p, Pattern: "*", MaxDepth: 1}')")" "" || rc=1
  assert_eq "$(_gs_agy "$R" grep_search "$(jq -cn --arg p "$D" '{SearchPath: $p, Query: "x", Includes: ["logs/*"]}')")" "" || rc=1
  rm -rf "$T"; return "$rc"
}
