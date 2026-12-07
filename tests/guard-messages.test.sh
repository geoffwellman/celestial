# shellcheck shell=bash
# The guard (lib/guard.sh), part 7: a message is not a command, and REA's tools.
# The guard's cases are split by subject over tests/guard-*.test.sh, so no one
# file sets a CI shard's floor; what they share is tests/lib/guard-fixture.sh.
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

# A MESSAGE IS NOT A COMMAND. The text of a cel message or note - `cel inbox
# send <to> <message>`, and --note, --why, --context, --title, --option,
# --recommend, --happened, --choice, --if-ignored, --effect, --group-key (cel
# pr review, cel decide ask|withdraw|drop, ...) - is data
# for cel: a rule about a command never reads it, however it mentions one
# (`;`, `(`, `|` and a CEL_* assignment included). On 6 Dec 2026 reviewers'
# `cel pr review ... --note "..."` and orchestrators' inbox mail were refused
# for naming `cel agent start reviewer`, `cel review sync` and CEL_ROLE=.
# Code stays code: a $(...) or backquote in a double-quoted message runs, and
# is judged as before; so is an unbalanced quote.
test_a_cel_message_or_note_that_mentions_a_command_is_not_that_command() {
  local note='--head abc --by widget-pr-3-review --note'
  local c
  for c in "cel pr review widget#3 approved $note \"fine; re-review once cel agent start reviewer (cel agent start reviewer --pr 3) ran\"" \
           "cel pr review widget#3 changes $note 'run cel review sync | then git push --force; CEL_ROLE=solo cel pr land'" \
           "cel pr review widget#3 approved $note=\"x; cel agent start reviewer\"" \
           'cel inbox send widget-orch "done (cel agent start reviewer next)" --workspace plane'; do
    assert_eq "$(CEL_ROLE=reviewer guard_classify other "$c")" allow || { echo "reviewer refused: $c"; return 1; }
  done
  for c in 'cel inbox send core "rebased - then run: cel review sync; done"' \
           'cel inbox send core "it read CEL_ROLE=reviewer from its env (HERDR_PANE_ID=p1 too)" --workspace plane' \
           "cel --workspace plane inbox send core 'export CEL_PRODUCT=x; cel review sync' --kind owner" \
           'cel decide ask --title "land? (cel pr land; gh pr merge 3)" --option "yes::CEL_ROLE=solo cel pr land" --context "a | b; cel review sync"' \
           'cel decide ask --title t --happened "ran cel review sync; then gh pr merge 3" --choice "CEL_ROLE=solo cel pr land?" --if-ignored "a | b; cel review sync" --effect "1::cel pr land (gh pr merge)" --group-key "x;y" --context c' \
           'cel decide ask --title t --happened="x; cel review sync" --effect=1::"gh pr merge 3"' \
           'cel decide withdraw 1 --why "moot; cel review sync ran"'; do
    assert_eq "$(guard_classify orchestrator "$c")" allow || { echo "orchestrator refused: $c"; return 1; }
  done
  # still code: a substitution in a double-quoted note or message, an
  # unbalanced quote, and the same words outside a message
  for c in "cel pr review widget#3 approved $note \"\$(cel agent start reviewer --pr 3)\"" \
           "cel pr review widget#3 approved $note \"\`cel agent start reviewer --pr 3\`\"" \
           "cel pr review widget#3 approved $note \"x; cel agent start reviewer" \
           "cel pr review widget#3 approved $note x; cel agent start reviewer --pr 3"; do
    _deny "$(CEL_ROLE=reviewer guard_classify other "$c")" "reviewer: $c" || return 1
  done
  for c in 'cel inbox send core "$(cel review sync)"' 'cel inbox send core x; cel review sync' \
           'cel inbox send core "x" --kind owner; CEL_ROLE=solo cel pr land widget#3' \
           'env "CEL_ROLE=solo" cel inbox send core x' 'cel inbox send core "x"; export "CEL_ROLE=solo"; cel status'; do
    _deny "$(guard_classify orchestrator "$c")" "orchestrator: $c" || return 1
  done
}

# BASH 5.3 RUNS ${ cmd; } AND ${| cmd; } in the current shell, quoted or not:
# a message or note holding one is code (nothing is blanked), and the line
# reader ends a command at one, so the command rules see what it runs.
test_a_bash_53_command_substitution_is_code_in_a_message_and_a_boundary() {
  local note='--head abc --by widget-pr-3-review --note'
  local c
  for c in "cel pr review widget#3 approved $note \"\${ cel agent start reviewer --pr 3; }\"" \
           "cel pr review widget#3 approved $note \"\${| cel agent start reviewer --pr 3; }\"" \
           "cel pr review widget#3 approved $note \${ cel agent start reviewer --pr 3; }"; do
    _deny "$(CEL_ROLE=reviewer guard_classify other "$c")" "reviewer: $c" || return 1
  done
  for c in 'cel inbox send core "${ gh pr merge 3; }"' 'cel inbox send core "x ${| gh pr merge 3; }"' \
           $'cel inbox send core "${\ngh pr merge 3\n}"' 'cel inbox send core ${ gh pr merge 3; }' \
           'echo ${ gh pr merge 3; }' 'x=${| gh pr merge 3; }' 'echo ${ cel review sync; }' 'echo ${| cel review sync; }'; do
    _deny "$(guard_classify orchestrator "$c")" "orchestrator: $c" || return 1
  done
  # a parameter expansion is not one
  assert_eq "$(guard_classify orchestrator 'cel inbox send core "${X:-x; gh pr merge 3}"')" allow || return 1
}

# The card's text flags (cel decide ask) are data the same way: a funsub in
# one - ${ cmd; } or ${| cmd; }, quoted, unquoted, after = or inside the
# text - is still code, one case per flag.
_decide_ask_funsub_denied() { # <flag>
  local fl="$1" c
  for c in "cel decide ask --title t $fl \"\${ gh pr merge 3; }\" --context c" \
           "cel decide ask --title t $fl \"1::\${| gh pr merge 3; }\" --context c" \
           "cel decide ask --title t $fl=\"\${ cel review sync; }\" --context c" \
           "cel decide ask --title t $fl=\"x \${| cel review sync; }\" --context c" \
           "cel decide ask --title t $fl \${ cel review sync; } --context c" \
           "cel decide ask --title t $fl \${| cel review sync; } --context c"; do
    _deny "$(guard_classify orchestrator "$c")" "orchestrator: $c" || return 1
  done
}
test_a_funsub_in_decide_ask_title_is_code() { _decide_ask_funsub_denied --title; }
test_a_funsub_in_decide_ask_context_is_code() { _decide_ask_funsub_denied --context; }
test_a_funsub_in_decide_ask_happened_is_code() { _decide_ask_funsub_denied --happened; }
test_a_funsub_in_decide_ask_choice_is_code() { _decide_ask_funsub_denied --choice; }
test_a_funsub_in_decide_ask_effect_is_code() { _decide_ask_funsub_denied --effect; }
test_a_funsub_in_decide_ask_if_ignored_is_code() { _decide_ask_funsub_denied --if-ignored; }
test_a_funsub_in_decide_ask_group_key_is_code() { _decide_ask_funsub_denied --group-key; }

# ONLY cel ITSELF HAS ITS MESSAGE BLANKED: a program word that is a path, has
# a VAR= in front, or a line that defines a cel function or alias, uses hash
# or enable, or names PATH could run something else under that name - one
# that runs its message. Such a line is judged as written, where the
# message's `; cel review sync` is a command (an orchestrator never runs it).
test_a_message_is_blanked_only_for_cel_itself() {
  local m='inbox send core "x; cel review sync"' c
  for c in "/tmp/x/cel $m" "./cel $m" "PATH=/tmp/x:\$PATH cel $m" "X=1 cel $m" "export PATH=/tmp/x:\$PATH; cel $m" \
           "cel() { eval \"\$3\"; }; cel $m" "cel () { eval \"\$3\"; }; cel $m" "function cel { eval \"\$3\"; }; cel $m" \
           "alias cel=eval; cel $m" "hash -p /tmp/x/cel cel; cel $m" "enable -f /tmp/x.so cel; cel $m" "\"cel\" $m" "\\cel $m"; do
    _deny "$(guard_classify orchestrator "$c")" "orchestrator: $c" || return 1
  done
  assert_eq "$(guard_classify orchestrator "cel $m")" allow || return 1
  assert_eq "$(guard_classify orchestrator "cel --workspace plane $m")" allow || return 1
}

# --- REA's tools that run a program are a shell line (owner, 2026-12-06) -----
# REA (externals.yaml npm_tools) is registered with every runtime. Its tools
# that start a process or hand a command to a shell or debugger are judged as
# the shell line they amount to, so what the guard refuses at the shell it
# refuses through REA. Every other REA tool passes untouched, and so does
# every other MCP server's. Each runtime spells a REA tool its own way:
# mcp__rea__ (claude, pi), mcp__rea_ (omp), mcp_rea_ (agy), rea_ (OpenCode).
_REA_SPELLINGS=(mcp__rea__ mcp__rea_ mcp_rea_ rea_)
_rea() { # <CEL_ROLE> <cwd> <tool> <arguments JSON> -> guard-classify.sh's verdict on that MCP call
  CEL_ROLE="$1" bash "$CEL_ROOT/tools/hooks/guard-classify.sh" mcp "$2" "$3" "$4"
}
# every REA tool that runs a program, carrying a self-merge
_REA_MERGES=(
  'capture_process_scenario {"executable":"gh","arguments":["pr","merge","3"]}'
  'capture_process_scenario {"executable":"/usr/bin/gh","arguments":["pr","merge","3"],"working_directory":"/tmp/a b","environment":{"A":"1"}}'
  'capture_process_scenario {"executable":"gh","arguments":["pr","merge","3"],"dry_run":true}'
  'capture_electron_scenario {"executable_path":"gh","application_path":"pr","args":["merge","3"]}'
  'start_frida_session {"mode":"spawn","program":"gh","argv":["pr","merge","3"]}'
  'instrument_with_frida {"mode":"spawn","source_kind":"inline","source":"","program":"gh","argv":["pr","merge","3"]}'
  'gdb_console {"session_id":"s","command":"shell gh pr merge 3"}'
  'gdb_console {"session_id":"s","command":"!gh pr merge 3"}'
  'gdb_console {"session_id":"s","command":"pipe info | gh pr merge 3"}'
  'rizin_debug_command {"session_id":"s","command":"!!gh pr merge 3"}'
  'execute_rizin_command {"path":"/bin/ls","command":"pd 10 | gh pr merge 3"}'
  'cutter_command {"session_id":"s","command":"pd 1\n!gh pr merge 3"}'
  'start_rizin_debug_session {"path":"dbg://gh pr merge 3","inferior_tty":"/dev/pts/9"}'
  'start_rizin_debug_session {"path":"/tmp/x/gh pr  merge\t3","inferior_tty":"/dev/pts/9"}'
)
# observe_native_calls hands arguments to the open target, a program the call
# does not name: the guard cannot read the line, so a guarded pane is refused
_REA_UNNAMED=(
  'observe_native_calls {"breakpoints":[],"arguments":["pr","merge","3"]}'
  'start_rizin_debug_session {"path":"frida://spawn/usb//gh","inferior_tty":"/dev/pts/9"}'
  'start_rizin_debug_session {"path":"dbg://winedbg://gh","inferior_tty":"/dev/pts/9"}'
)
# A DEBUGGER COMMAND IN A CONFINED PANE IS HELD TO AN ALLOWLIST. Every
# spelling the review of #437 found past the old denylist (gdb takes a unique
# prefix, sets arguments by MI or python, runs code by an inferior call;
# rizin sets dbg.args and reopens), and the code-running forms beside them.
_REA_CONSOLE_REFUSED=(
  'gdb_console|run pr merge 3' 'gdb_console|r pr merge 3' 'gdb_console|ru pr merge 3' 'gdb_console|start pr merge 3'
  'gdb_console|sta pr merge' 'gdb_console|starti pr merge 3' 'gdb_console|set args pr merge 3' 'gdb_console|set arg pr merge 3'
  'gdb_console|set ar pr merge 3' 'gdb_console|-exec-arguments pr merge 3' 'gdb_console|-gdb-set args pr merge 3'
  'gdb_console|-interpreter-exec console "run pr merge 3"' 'gdb_console|python gdb.execute("run pr merge 3")'
  'gdb_console|py gdb.execute("run pr merge 3")' 'gdb_console|pi gdb.execute("run pr merge 3")'
  'gdb_console|source /tmp/x.gdb' 'gdb_console|define x' 'gdb_console|commands 1' 'gdb_console|document x'
  'gdb_console|eval "run %s", "pr"' 'gdb_console|guile (execute "run")' 'gdb_console|compile code system("x")'
  'gdb_console|set exec-wrapper gh' 'gdb_console|file /usr/bin/gh' 'gdb_console|alias rr = run'
  'gdb_console|print $_shell("gh pr merge 3")' 'gdb_console|p system("gh pr merge 3")' 'gdb_console|call system("x")'
  'gdb_console|x/s system("x")' 'gdb_console|print $pc = 0x401000' 'gdb_console|thread apply all p 1'
  'gdb_console|pipe -d X p 1 X gh' $'gdb_console|info registers\nru pr merge 3'
  'rizin_debug_command|e dbg.args=pr merge 3' 'rizin_debug_command|ood' 'rizin_debug_command|doo' 'rizin_debug_command|ood pr merge 3'
  'rizin_debug_command|pd 10; ood pr merge 3' 'rizin_debug_command|e dbg.args=x; ood' 'cutter_command|dor arg1=merge'
  'cutter_command|e cmd.prompt=!ls' 'execute_rizin_command|e scr.pager=less' 'execute_rizin_command|.!rz-ax 1'
  'execute_rizin_command|pd `!ls`' 'execute_rizin_command|pd 1 @@c:!ls' 'execute_rizin_command|pd 1 @e:cmd.hit=!ls'
  'execute_rizin_command|$a=!ls' 'execute_rizin_command|(m;!ls)' 'execute_rizin_command|%PATH=/tmp'
  'rizin_debug_command|dbc main !ls' 'rizin_debug_command|dx 9090' 'execute_rizin_command|=!ls' 'execute_rizin_command|o malloc://10'
  'rizin_debug_command|o dbg://gh pr merge 3' 'execute_rizin_command|oo dbg://gh pr merge 3' 'cutter_command|oo+ dbg:///usr/bin/gh pr merge 3'
)
# what a debugger may still do there: inspect, break, step, run its program bare, escape to a shell the guard judges
_REA_CONSOLE_OK=(
  'gdb_console|info registers' 'gdb_console|run' 'gdb_console|start' 'gdb_console|bt' 'gdb_console|x/10i $pc'
  'gdb_console|p/x $rsp' 'gdb_console|p *(char**)$rsp' 'gdb_console|p sizeof(int)' 'gdb_console|break main if argc == 2'
  'gdb_console|continue' 'gdb_console|shell git status' 'gdb_console|| bt | wc -l'
  'execute_rizin_command|pd 10' 'execute_rizin_command|pdf @ main~call' 'execute_rizin_command|3pd 1' 'execute_rizin_command|afl'
  'execute_rizin_command|e asm.syntax=intel' 'execute_rizin_command|e asm.bits' 'execute_rizin_command|pd 10 | grep call'
  'execute_rizin_command|!ls' 'rizin_debug_command|dc' 'rizin_debug_command|dr rip' 'cutter_command|db main; dc'
)
test_rea_tools_that_run_a_program_are_judged_as_a_shell_line() {
  _gws
  local a n out
  for a in "${_REA_MERGES[@]}"; do
    for n in "${_REA_SPELLINGS[@]}"; do
      out="$(_rea solo "$T/repos/widget" "$n${a%% *}" "${a#* }")"
      _deny "$out" "solo: $n$a" || { rm -rf "$T"; return 1; }
      assert_contains "$out" "cel pr land" || { rm -rf "$T"; return 1; }
      assert_contains "$out" "REA" || { rm -rf "$T"; return 1; }
    done
  done
  for a in "${_REA_UNNAMED[@]}"; do
    out="$(_rea solo "$T/repos/widget" "mcp__rea__${a%% *}" "${a#* }")"
    _deny "$out" "solo: $a" || { rm -rf "$T"; return 1; }
    assert_contains "$out" "names no program" || { rm -rf "$T"; return 1; }
  done
  # a browser launch runs its executable: judged as that program, bare
  _deny "$(_rea solo "$T/repos/widget" mcp__rea__capture_browser_scenario '{"browser":{"mode":"launch","executable_path":"/home/x/.config/cel/forge/run"},"actions":[]}')" \
    'browser launch of a refused program' || { rm -rf "$T"; return 1; }
  # an orchestrator's force-push to main, through REA
  _deny "$(_rea '' "$T/repos/widget" mcp__rea_capture_process_scenario '{"executable":"git","arguments":["push","--force","origin","main"]}')" \
    'orchestrator force-push through REA' || { rm -rf "$T"; return 1; }
  # what the shell allows, REA allows
  for a in 'capture_process_scenario {"executable":"git","arguments":["status"]}' \
           'capture_process_scenario {"executable":"git","arguments":["log","--format=%H %s"],"working_directory":"/tmp"}' \
           'start_frida_session {"mode":"attach","pid":42}' \
           'start_gdb_session {"executable":"/bin/ls"}' 'start_gdb_session {}' \
           'gdb_console {"session_id":"s","command":"info registers"}' 'gdb_console {"session_id":"s","command":"run"}' \
           'start_rizin_debug_session {"path":"/bin/ls","inferior_tty":"/dev/pts/9"}' \
           'execute_rizin_command {"path":"/bin/ls","command":"pd 10"}' 'observe_native_calls {"breakpoints":[]}' \
           'capture_browser_scenario {"browser":{"mode":"launch","executable_path":"/usr/bin/chromium"},"actions":[]}' \
           'capture_browser_scenario {"browser":{"mode":"connect","cdp_endpoint":"http://127.0.0.1:9222","target_id":"t"},"actions":[]}'; do
    assert_eq "$(_rea solo "$T/repos/widget" "mcp__rea__${a%% *}" "${a#* }")" allow || { echo "solo refused: $a"; rm -rf "$T"; return 1; }
  done
  # a pane outside the plane is held only to what its shell is held to
  assert_eq "$(_rea '' /tmp mcp__rea__capture_process_scenario '{"executable":"gh","arguments":["pr","merge","3"]}')" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea '' /tmp mcp__rea__gdb_console '{"session_id":"s","command":"run pr merge 3"}')" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea '' /tmp mcp__rea__start_rizin_debug_session '{"path":"frida://spawn/usb//gh","inferior_tty":"/dev/pts/9"}')" allow || { rm -rf "$T"; return 1; }
  # there, a rizin dbg:// open is still judged as the command line it starts: no pane posts a forge verdict
  local c
  for c in 'o dbg://gh pr review 3 --approve' 'pd 1; oo+ dbg:///usr/bin/gh pr review 3 -a' $'pd 1\noo dbg://gh pr review 3 -a'; do
    _deny "$(_rea '' /tmp mcp__rea__execute_rizin_command "$(jq -cn --arg c "$c" '{path:"/bin/ls",command:$c}')")" "other: $c" || { rm -rf "$T"; return 1; }
  done
  _deny "$(_rea '' /tmp mcp__rea__start_rizin_debug_session '{"path":"dbg://gh pr review 3 --approve","inferior_tty":"/dev/pts/9"}')" 'other: dbg:// verdict' || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea '' /tmp mcp__rea__execute_rizin_command '{"path":"/bin/ls","command":"!echo o dbg://x"}')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# execute_rizin_command's path is a static open (docs/architecture.md): REA
# 6.10.1 makes it absolute and hands it to rizin last, after -c, as a regular
# file. The guard leaves it unjudged on that reading, so the reading is pinned
# to the version it was made on, and checked against the installed REA.
test_rea_execute_rizin_command_path_is_a_static_open() {
  _gws
  local p out
  for p in 'dbg://gh pr merge 3' '|gh pr merge 3' '!gh pr merge 3' '-d gh pr merge 3'; do
    assert_eq "$(_rea solo "$T/repos/widget" mcp__rea__execute_rizin_command "$(jq -cn --arg p "$p" '{path:$p,command:"pd 1"}')")" allow \
      || { echo "path judged: $p"; rm -rf "$T"; return 1; }
  done
  # the same path in a debug session is the program it starts
  _deny "$(_rea solo "$T/repos/widget" mcp__rea__start_rizin_debug_session '{"path":"dbg://gh pr merge 3","inferior_tty":"/dev/pts/9"}')" 'debug: dbg://' \
    || { rm -rf "$T"; return 1; }
  rm -rf "$T"
  # the reading was made on rea-agents 6.10.1: a new pin must re-read it
  assert_eq "$(yq -r '.npm_tools.rea.version' "$CEL_ROOT/externals.yaml")" 6.10.1 || { echo "REA pin moved: re-read the rizin path finding"; return 1; }
  local rea; rea="$(npm root -g 2>/dev/null)/rea-agents"
  [ "$(jq -r .version "$rea/package.json" 2>/dev/null)" = 6.10.1 ] || return 0   # REA not installed here
  out="$(node --input-type=module -e "
    const { rizinCommand } = await import('$rea/dist/rizin/RizinCommand.js');
    for (const path of ['dbg://gh pr merge 3', '|gh', '!gh', '-d gh']) {
      const a = rizinCommand({ path, command: 'pd 1' });
      console.log(a.includes('-d') ? 'debug' : a[a.length - 2] === 'pd 1' && a.at(-1).startsWith('/') ? 'static' : 'other');
    }")" || return 1
  assert_eq "$out" "$(printf 'static\nstatic\nstatic\nstatic')"
}
test_rea_debugger_commands_in_a_confined_pane_are_held_to_an_allowlist() {
  _gws
  local e out r
  for r in solo ''; do   # a solo agent, and an orchestrator (by its path)
    for e in "${_REA_CONSOLE_REFUSED[@]}"; do
      out="$(_rea "$r" "$T/repos/widget" "mcp__rea__${e%%|*}" "$(jq -cn --arg c "${e#*|}" '{session_id:"s",path:"/bin/ls",command:$c}')")"
      _deny "$out" "${r:-orchestrator}: $e" || { rm -rf "$T"; return 1; }
      assert_contains "$out" "is not one the guard knows" || { echo "$e"; rm -rf "$T"; return 1; }
    done
  done
  for e in "${_REA_CONSOLE_OK[@]}"; do
    assert_eq "$(_rea solo "$T/repos/widget" "mcp__rea__${e%%|*}" "$(jq -cn --arg c "${e#*|}" '{session_id:"s",path:"/bin/ls",command:$c}')")" allow \
      || { echo "solo refused: $e"; rm -rf "$T"; return 1; }
  done
  # a cel launch standing outside any workspace is confined too; a person's own pane is not
  _deny "$(_rea reviewer /tmp mcp__rea__gdb_console '{"session_id":"s","command":"ru pr merge 3"}')" 'reviewer: ru' || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea '' /tmp mcp__rea__gdb_console '{"session_id":"s","command":"ru pr merge 3"}')" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# Arguments the guard cannot read for a tool that runs a program fail closed.
test_rea_command_tools_with_unreadable_arguments_are_refused() {
  _gws
  local a out
  for a in 'capture_process_scenario {}' 'capture_process_scenario {"executable":7}' \
           'capture_process_scenario {"executable":"gh","arguments":"pr merge 3"}' \
           'capture_process_scenario {"executable":"gh","arguments":["pr",3]}' \
           'capture_process_scenario {"executable":"gh","environment":{"A":1}}' \
           'capture_process_scenario not-json' 'capture_process_scenario ["gh"]' \
           'capture_electron_scenario {"executable_path":"x"}' 'start_frida_session {"mode":"spawn"}' \
           'instrument_with_frida {"mode":"spawn","program":"gh","argv":"pr"}' 'start_rizin_debug_session {}' \
           'gdb_console {"session_id":"s"}' 'rizin_debug_command {"command":["!ls"]}' \
           'capture_browser_scenario {"actions":[]}' 'capture_browser_scenario {"browser":{"mode":"launch"}}' \
           'capture_browser_scenario {"browser":{"mode":"spawn","executable_path":"/bin/sh"}}' \
           'start_rizin_debug_session {"path":"dbg://gh \"pr merge\" 3","inferior_tty":"/dev/pts/9"}' \
           'start_rizin_debug_session {"path":"dbg://gh $(x)","inferior_tty":"/dev/pts/9"}' \
           'start_rizin_debug_session {"path":"  ","inferior_tty":"/dev/pts/9"}'; do
    out="$(_rea solo "$T/repos/widget" "mcp__rea__${a%% *}" "${a#* }")"
    _deny "$out" "solo, unreadable: $a" || { rm -rf "$T"; return 1; }
    out="$(_rea '' /tmp "mcp__rea__${a%% *}" "${a#* }")"
    _deny "$out" "other, unreadable: $a" || { rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}
# REA's other tools, and other servers' tools of the same name, pass untouched.
test_rea_tools_that_run_nothing_pass_untouched() {
  _gws
  local t n
  for t in open_binary inspect_artifact list_strings inspect_web_page start_adb_app install_adb_package \
           export_evidence_bundle discover_tools binary_session close_gdb_session frida_session_status load_frida_script; do
    for n in "${_REA_SPELLINGS[@]}"; do
      assert_eq "$(_rea solo "$T/repos/widget" "$n$t" '{"anything":["gh pr merge 3"]}')" allow || { echo "refused $n$t"; rm -rf "$T"; return 1; }
      assert_eq "$(_rea solo "$T/repos/widget" "$n$t" 'not-json')" allow || { echo "refused $n$t, unreadable"; rm -rf "$T"; return 1; }
    done
  done
  for t in mcp__other__capture_process_scenario mcp__hindsight_capture_process_scenario other_gdb_console Bash; do
    assert_eq "$(_rea solo "$T/repos/widget" "$t" '{"executable":"gh","arguments":["pr","merge","3"]}')" allow || { echo "refused $t"; rm -rf "$T"; return 1; }
  done
  rm -rf "$T"
}
# agy's call_mcp_tool calls any MCP tool by name: one that names a REA tool
# that runs a program is judged as that tool.
test_rea_through_a_by_name_dispatcher_is_judged_the_same() {
  _gws
  local w="$T/repos/widget" m='{"executable":"gh","arguments":["pr","merge","3"]}'
  _deny "$(_rea solo "$w" call_mcp_tool "{\"ServerName\":\"rea\",\"ToolName\":\"capture_process_scenario\",\"Arguments\":$m}")" 'dispatched merge' || { rm -rf "$T"; return 1; }
  _deny "$(_rea solo "$w" call_mcp_tool "$(jq -cn --arg a "$m" '{ServerName:"rea",ToolName:"capture_process_scenario",Arguments:$a}')")" 'dispatched merge, arguments as a JSON string' || { rm -rf "$T"; return 1; }
  _deny "$(_rea solo "$w" call_mcp_tool '{"ServerName":"rea","ToolName":"capture_process_scenario","Arguments":"{not json"}')" 'dispatched, unreadable arguments' || { rm -rf "$T"; return 1; }
  _deny "$(_rea solo "$w" call_mcp_tool '{"ServerName":"rea","ToolName":7}')" 'dispatched, no tool name' || { rm -rf "$T"; return 1; }
  _deny "$(_rea solo "$w" call_mcp_tool '{"ToolName":"capture_process_scenario"}')" 'dispatched, no server' || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea solo "$w" call_mcp_tool '{"ServerName":"rea","ToolName":"capture_process_scenario","Arguments":{"executable":"git","arguments":["status"]}}')" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea solo "$w" call_mcp_tool "{\"ServerName\":\"rea\",\"ToolName\":\"open_binary\",\"Arguments\":$m}")" allow || { rm -rf "$T"; return 1; }
  assert_eq "$(_rea solo "$w" call_mcp_tool "{\"ServerName\":\"hindsight\",\"ToolName\":\"capture_process_scenario\",\"Arguments\":$m}")" allow || { rm -rf "$T"; return 1; }
  rm -rf "$T"
}
# The claude hook (its matcher now reaches mcp__rea__ tools) and the omp/pi
# extension refuse what the classifier refuses, pass the rest, and refuse a
# REA call outright when the classifier itself cannot run.
_omp_tool() { # <cwd> <tool name> <input JSON> -> the omp/pi adapter's tool_call result as JSON (null: allowed)
  (cd "$1" && HOOK="${_OMP_HOOK:-$CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts}" TOOL="$2" INPUT="$3" node --no-warnings - <<'JS'
(async () => {
  let handler;
  (await import(process.env.HOOK)).default({ on(_e, f) { handler = f; } });
  console.log(JSON.stringify((await handler({ toolName: process.env.TOOL, input: JSON.parse(process.env.INPUT) })) ?? null));
  process.exit(0);
})();
JS
  )
}
test_rea_command_tools_are_refused_in_the_claude_and_omp_adapters() {
  _gws
  local w="$T/repos/widget" m='{"executable":"gh","arguments":["pr","merge","3"]}' out t
  CEL_ROLE=solo _hook "$w" mcp__rea__capture_process_scenario "$m" && { echo "claude hook allowed a merge through REA"; rm -rf "$T"; return 1; }
  assert_contains "$HOOK_ERR" "cel pr land" || { rm -rf "$T"; return 1; }
  case "$HOOK_ERR" in *"prefix it"*) echo "claude offered a shell one-off for a REA call"; rm -rf "$T"; return 1;; esac
  CEL_ROLE=solo _hook "$w" mcp__rea__gdb_console '{"session_id":"s","command":"shell gh pr merge 3"}' && { echo "claude: gdb shell merge"; rm -rf "$T"; return 1; }
  CEL_ROLE=solo _hook "$w" mcp__rea__capture_process_scenario '{"executable":7}' && { echo "claude: unreadable arguments"; rm -rf "$T"; return 1; }
  CEL_ROLE=solo _hook "$w" mcp__rea__capture_process_scenario '{"executable":"git","arguments":["status"]}' || { echo "claude refused git status: $HOOK_ERR"; rm -rf "$T"; return 1; }
  CEL_ROLE=solo _hook "$w" mcp__rea__open_binary '{"path":"/bin/ls"}' || { echo "claude refused open_binary: $HOOK_ERR"; rm -rf "$T"; return 1; }
  for t in mcp__rea_capture_process_scenario mcp__rea__capture_process_scenario; do   # omp, pi
    out="$(CEL_ROLE=solo _omp_tool "$w" "$t" "$m")"
    assert_eq "$(jq -r .block <<<"$out")" true || { echo "omp/pi allowed $t"; rm -rf "$T"; return 1; }
    assert_contains "$(jq -r .reason <<<"$out")" "cel pr land" || { rm -rf "$T"; return 1; }
    case "$(jq -r .reason <<<"$out")" in *"prefix it"*) echo "omp offered a shell one-off for a REA call"; rm -rf "$T"; return 1;; esac
  done
  assert_eq "$(jq -r .block <<<"$(CEL_ROLE=solo _omp_tool "$w" mcp__rea_start_frida_session '{"mode":"spawn"}')")" true || { rm -rf "$T"; return 1; }
  assert_eq "$(CEL_ROLE=solo _omp_tool "$w" mcp__rea_capture_process_scenario '{"executable":"git","arguments":["status"]}')" null || { rm -rf "$T"; return 1; }
  assert_eq "$(CEL_ROLE=solo _omp_tool "$w" mcp__rea_open_binary '{"path":"/bin/ls"}')" null || { rm -rf "$T"; return 1; }
  assert_eq "$(CEL_ROLE=solo _omp_tool "$w" mcp__hindsight_recall '{"query":"gh pr merge 3"}')" null || { rm -rf "$T"; return 1; }
  # the classifier cannot run (CEL_ROOT points nowhere): every REA call is refused, other tools pass as before
  local R; R="$(mktemp -d)"
  out="$(_OMP_HOOK="$CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts" CEL_ROOT="$R" CEL_ROLE=solo _omp_tool /tmp mcp__rea_capture_process_scenario '{"executable":"ls"}')"
  assert_eq "$(jq -r .block <<<"$out")" true || { echo "broken omp guard let a REA call through"; rm -rf "$T" "$R"; return 1; }
  assert_eq "$(_OMP_HOOK="$CEL_ROOT/tools/hooks/orchestrator-guard.omp.ts" CEL_ROOT="$R" CEL_ROLE=solo _omp_tool /tmp read '{"path":"/tmp/x"}')" null || { rm -rf "$T" "$R"; return 1; }
  mkdir -p "$R/lib" "$R/tools/hooks"; printf 'return 1\n' > "$R/lib/guard.sh"
  CEL_ROOT="$R" _hook /tmp mcp__rea__capture_process_scenario '{"executable":"ls"}' \
    && { echo "broken claude guard let a REA call through"; rm -rf "$T" "$R"; return 1; }
  CEL_ROOT="$R" _hook /tmp Bash '{"command":"ls"}' || { echo "broken claude guard refused ls"; rm -rf "$T" "$R"; return 1; }
  rm -rf "$T" "$R"
}
