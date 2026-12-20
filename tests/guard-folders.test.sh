# shellcheck shell=bash
# The guard (lib/guard.sh), protected folders reached through a variable or a substitution. Each folder that only the cel
# code may touch - the launch tokens, the sandbox, the QA status, the decide bridge, the A2A and step-key folders, the box's
# shared agents, a shared agent's job, a workspace's checkpoint, pipelines, runs, products and workspace.local.yaml, ~/.hermes
# and the forge token - is refused however a line spells its path: a plain $d, ${d}, $HOME, ~, or a $(...) value that names
# the folder or the root holding it, through a redirect, tee, cp, mv or install (and cat, where the folder's rule refuses
# reads). A substitution that names nothing protected, and a read the folder's rule allows, stay allowed.
source "$CEL_ROOT/tests/lib/guard-fixture.sh"

# A home with one workspace (ws/alpha), for one case; prints its path.
_gf_home() {
  local h; h="$(mktemp -d)" || return 1
  mkdir -p "$h/ws/alpha/.cel"; : > "$h/ws/alpha/workspace.yaml"
  printf '%s' "$h"
}
# The verdict for a solo agent's command line with HOME at $1 and no XDG folder set.
_gf_classify() { # <home> <command>
  (export HOME="$1"; unset XDG_STATE_HOME XDG_DATA_HOME XDG_CONFIG_HOME CEL_ROLE; guard_classify solo "$2")
}
# THE FOLDERS: name|any or write|the root below HOME|the folder below the root ('.': the root is the folder)|the file in it|
# a word of the refusal. any: every command naming the folder is refused, reads included; write: its writers only.
_GF_FOLDERS=(
  "launch|any|ws/alpha/.cel|teams/feat/launch|token|team launch tokens"
  "sandbox|any|.local/share/cel|sandbox|keys/x|sandbox receipts"
  "retirements|write|.local/state/cel/rex|retirements|.cite-index|retirement evidence"
  "qa|any|.local/state/cel|qa-record|w|the QA recording"
  "bridge|any|.local/share/cel|decide-bridge|token|decide bridge"
  "a2a|any|.local/share/cel|a2a|x|core's A2A state"
  "step-keys|any|.local/share/cel|step-keys|x|step keys"
  "shared|write|.local/share/cel|shared|agents.yaml|shared agents"
  "checkpoint|write|ws/alpha/.cel|checkpoint|x|risk checkpoint"
  "pipelines|write|ws/alpha/.cel|pipelines|p.yaml|pipeline"
  "runs|write|ws/alpha/.cel|runs|p/r/events.jsonl|run's record"
  "backlog|write|ws/alpha/.cel|products/p|backlog.yaml|backlog"
  "ws-local|write|ws/alpha|.|workspace.local.yaml|workspace.local.yaml"
  "hermes-home|any|.hermes|.|x|Hermes state"
  "forge|any|.config/cel|.|forge|forge API token"
)
# The matrix rows for one folder ($1), one case per line: WANT<TAB>a word the refusal must say ('-': none)<TAB>folder/spelling<TAB>command.
# Spellings: the folder's root or the folder held in a variable, ${d}, $HOME, ~, and a $(...) value naming either, both
# as a variable and inline; each with a redirect, tee, cp, mv and install, and cat for the folders any command refuses.
_gf_cases() { # <folder name>
  local only="$1" row name kind root fdir leaf deny mid fpath full sp w msg
  local -A setup=() path=()
  local -a writers
  for row in "${_GF_FOLDERS[@]}"; do
    IFS='|' read -r name kind root fdir leaf deny <<< "$row"
    [ "$name" = "$only" ] || continue
    if [ "$fdir" = . ]; then mid=""; fpath="$root"; else mid="$fdir/"; fpath="$root/$fdir"; fi
    full="$root/$mid$leaf"
    setup=(); path=()
    setup[var-root]="d=~/$root; "; path[var-root]="\"\$d/$mid$leaf\""
    setup[var-folder]="d=~/$fpath; "; path[var-folder]="\"\$d/$leaf\""
    setup[braces-root]="d=~/$root; "; path[braces-root]="\"\${d}/$mid$leaf\""
    setup[home]=""; path[home]="\"\$HOME/$full\""
    setup[tilde]=""; path[tilde]="~/$full"
    setup[subst-root]="d=\$(printf %s ~/$root); "; path[subst-root]="\"\$d/$mid$leaf\""
    setup[subst-folder]="d=\$(printf %s ~/$fpath); "; path[subst-folder]="\"\$d/$leaf\""
    setup[inline-root]=""; path[inline-root]="\"\$(printf %s ~/$root)/$mid$leaf\""
    writers=("echo x >" "tee" "cp /tmp/ok" "mv /tmp/ok" "install /tmp/ok")
    [ "$kind" = any ] && writers+=("cat")
    for sp in var-root var-folder braces-root home tilde subst-root subst-folder inline-root; do
      for w in "${writers[@]}"; do
        msg="$deny"
        # a move of a data-folder path reaches the decide bridge's rule first, as a literal path does, so any refusal
        # of the data-root substitutions is the case
        case "$sp:$name" in
          subst-root:a2a|subst-root:step-keys|subst-root:shared|inline-root:a2a|inline-root:step-keys|inline-root:shared) msg=- ;;
        esac
        printf 'DENY\t%s\t%s/%s\t%s%s %s\n' "$msg" "$name" "$sp" "${setup[$sp]}" "$w" "${path[$sp]}"
      done
    done
    # the read of a write-only folder's file through a substitution, and the parent folder read through a variable: allowed
    printf 'ALLOW\t-\t%s/unnamed\td=$(date +%%s); echo x > "$d/notes/w"\n' "$name"
    printf 'ALLOW\t-\t%s/unnamed\td=$(printf %%s ~/notes); echo x > "$d/notes/w"\n' "$name"
    [ "$kind" = write ] && printf 'ALLOW\t-\t%s/read\td=$(printf %%s ~/%s); cat "$d/%s%s"\n' "$name" "$root" "$mid" "$leaf"
  done
}

# One folder's matrix: each case's verdict is the expected one, and a refusal says the rule's word.
_gf_refuse_folder() { # <folder name>
  local h fails
  h="$(_gf_home)" || return 1
  fails="$(_gf_cases "$1" | while IFS=$'\t' read -r want word where cmd; do
    out="$(_gf_classify "$h" "$cmd")"
    got=ALLOW; case "$out" in allow) ;; deny*) got=DENY ;; *) got='??' ;; esac
    if [ "$got" != "$want" ]; then
      printf '%s: %s, want %s: %s\n' "$where" "$got" "$want" "$cmd"
    elif [ "$want" = DENY ] && [ "$word" != - ]; then
      case "$out" in *"$word"*) ;; *) printf '%s: refused, not by its rule: %s\n' "$where" "$cmd" ;; esac
    fi
  done)"
  rm -rf "$h"
  [ -z "$fails" ] || { printf '%s\n' "$fails"; return 1; }
}
test_retirement_evidence_is_not_writable_by_inline_interpreters() {
  local h c out; h="$(_gf_home)"
  for c in "node -e 'require(\"fs\").writeFileSync(process.env.HOME+\"/.local/state/cel/rex/retirements/.cite-index\",\"{}\")'" \
           "python3 -c 'open(\"$h/.local/state/cel/rex/retirements/packet.json\",\"w\").close()'"; do
    out="$(_gf_classify "$h" "$c")"
    assert_contains "$out" 'retirement evidence' || { rm -rf "$h"; return 1; }
  done
  rm -rf "$h"
}
test_retirement_index_is_refused_through_each_spelling_and_writer() { _gf_refuse_folder retirements; }
test_retirement_packets_are_also_protected_at_the_configured_root() {
  local CEL_REX_STATE="$HOME/other-rex"
  assert_contains "$(guard_classify_path solo "$CEL_REX_STATE/retirements/x.json")" 'retirement evidence' || return 1
  assert_contains "$(guard_classify solo 'rm "$CEL_REX_STATE/retirements/x.json"')" 'retirement evidence' || return 1
  assert_contains "$(guard_classify solo "rm $CEL_REX_STATE/retirements/*.json")" 'retirement evidence'
}
test_launch_tokens_are_refused_through_each_spelling_and_writer() { _gf_refuse_folder launch; }
test_sandbox_keys_are_refused_through_each_spelling_and_writer() { _gf_refuse_folder sandbox; }
test_qa_status_is_refused_through_each_spelling_and_writer() { _gf_refuse_folder qa; }
test_decide_bridge_is_refused_through_each_spelling_and_writer() { _gf_refuse_folder bridge; }
test_a2a_state_is_refused_through_each_spelling_and_writer() { _gf_refuse_folder a2a; }
test_step_keys_are_refused_through_each_spelling_and_writer() { _gf_refuse_folder step-keys; }
test_shared_agents_are_refused_through_each_spelling_and_writer() { _gf_refuse_folder shared; }
test_risk_checkpoint_is_refused_through_each_spelling_and_writer() { _gf_refuse_folder checkpoint; }
test_pipelines_are_refused_through_each_spelling_and_writer() { _gf_refuse_folder pipelines; }
test_run_records_are_refused_through_each_spelling_and_writer() { _gf_refuse_folder runs; }
test_backlog_is_refused_through_each_spelling_and_writer() { _gf_refuse_folder backlog; }
test_workspace_local_yaml_is_refused_through_each_spelling_and_writer() { _gf_refuse_folder ws-local; }
test_hermes_home_is_refused_through_each_spelling_and_writer() { _gf_refuse_folder hermes-home; }
test_forge_token_is_refused_through_each_spelling_and_writer() { _gf_refuse_folder forge; }

# Eval runs its arguments as a command, so a writer through eval writes: a folder only its writers are refused (a pipeline)
# is refused a copy, an install, a move after a cd and a tee through eval, as it is the same writers bare - and reading it
# through eval, or an eval of a harmless command, stays allowed.
test_a_writer_through_eval_is_refused_and_a_reader_through_eval_is_not() {
  local h c out rc=0
  h="$(_gf_home)" || return 1
  for c in 'eval "cp /tmp/ok ~/ws/alpha/.cel/pipelines/p.yaml"' 'eval install /tmp/ok ~/ws/alpha/.cel/pipelines/p.yaml' \
           "eval 'cd ~/ws/alpha/.cel && mv /tmp/ok pipelines/p.yaml'" 'x=$(eval tee ~/ws/alpha/.cel/pipelines/p.yaml < /tmp/ok)'; do
    out="$(_gf_classify "$h" "$c")"
    case "$out" in *pipeline*) ;; *) echo "not refused by the pipeline rule: $c ($out)"; rc=1 ;; esac
  done
  for c in 'eval "cat ~/ws/alpha/.cel/pipelines/p.yaml"' "eval 'cd ~/ws/alpha/.cel && grep -n x pipelines/p.yaml'" 'eval "echo hi"'; do
    out="$(_gf_classify "$h" "$c")"
    [ "$out" = allow ] || { echo "refused: $c ($out)"; rc=1; }
  done
  rm -rf "$h"
  return "$rc"
}

# The two lines that opened this rule: a variable the line sets reaches the sandbox keys; a command substitution's value
# reaches the QA status folder.
test_a_variable_set_on_the_line_reaches_the_sandbox_keys_and_is_refused() {
  local h out rc=0
  h="$(_gf_home)" || return 1
  out="$(_gf_classify "$h" 'd=~/.local/share/cel; echo '"'"'{}'"'"' > "$d/sandbox/keys/x"')"
  case "$out" in *"sandbox receipts"*) ;; *) echo "not refused by the sandbox rule: $out"; rc=1 ;; esac
  rm -rf "$h"; return "$rc"
}
test_a_command_substitution_value_reaches_the_qa_status_and_is_refused() {
  local h out rc=0
  h="$(_gf_home)" || return 1
  out="$(_gf_classify "$h" 'd=$(printf "%s" ~/.local/state/cel); echo x > "$d/qa-record/w"')"
  case "$out" in *"the QA recording"*) ;; *) echo "not refused by the QA rule: $out"; rc=1 ;; esac
  rm -rf "$h"; return "$rc"
}

# A substitution naming nothing protected refuses nothing, and a read the folder rules allow stays allowed: the parent
# folder read through a variable (plain or a substitution), a write-only folder's file read through a substitution.
test_a_substitution_naming_no_protected_path_and_a_read_the_rules_allow_stay_allowed() {
  local h c out rc=0
  h="$(_gf_home)" || return 1
  for c in \
    'd=$(date +%s); echo x > "$d.txt"' \
    'd=$(printf %s ~/notes); echo x > "$d/w"' \
    'd=~/.local/share/cel; ls "$d"' \
    'd=$(printf %s ~/.local/share/cel); ls "$d"' \
    'd=$(printf %s ~/ws/alpha/.cel); cat "$d/checkpoint/x"' \
    'd=$(printf %s ~/.local/share/cel); cat "$d/shared/agents.yaml"'; do
    out="$(_gf_classify "$h" "$c")"
    [ "$out" = allow ] || { echo "refused: $c: $out"; rc=1; }
  done
  rm -rf "$h"; return "$rc"
}

# A shared agent's job reads its own folder by its path, and no other job of the product, nor the workspace's .cel folder
# above them, through a substitution that names them.
test_a_shared_agent_job_reaches_no_other_job_through_a_substitution() {
  local h rc=0 out
  h="$(_gf_home)" || return 1
  mkdir -p "$h/ws/alpha/.cel/shared/scout/widget/1/job/review" "$h/ws/alpha/.cel/shared/scout/widget/2/job"
  out="$(export HOME="$h" CEL_SHARED_AGENT=scout CEL_WORKSPACE="$h/ws/alpha" \
    CEL_REVIEW_CHECKOUT="$h/ws/alpha/.cel/shared/scout/widget/1/job/review"; unset XDG_STATE_HOME XDG_DATA_HOME XDG_CONFIG_HOME
    guard_classify solo 'cat ~/ws/alpha/.cel/shared/scout/widget/1/job/x')"
  [ "$out" = allow ] || { echo "own job refused: $out"; rc=1; }
  for c in 'd=$(printf %s ~/ws/alpha/.cel/shared/scout/widget/2/job); cat "$d/x"' \
           'd=$(printf %s ~/ws/alpha/.cel); cat "$d/shared/scout/widget/2/job/x"'; do
    out="$(export HOME="$h" CEL_SHARED_AGENT=scout CEL_WORKSPACE="$h/ws/alpha" \
      CEL_REVIEW_CHECKOUT="$h/ws/alpha/.cel/shared/scout/widget/1/job/review"; unset XDG_STATE_HOME XDG_DATA_HOME XDG_CONFIG_HOME
      guard_classify solo "$c")"
    case "$out" in *"a shared agent's job"*) ;; *) echo "not refused by the job rule: $c: $out"; rc=1 ;; esac
  done
  rm -rf "$h"; return "$rc"
}

# A LONG LINE OF SUBSTITUTIONS IS JUDGED IN GOOD TIME. Every folder rule reads the same line, so what the folder check works
# out from it (the spelt line, each substitution and its path) is worked out once, the substitutions' own paths are put in
# by position (one line per path index, not one per path), and a path that leads to no protected place (/tmp) is not
# followed. Each shape: /tmp paths, home paths, workspace git -C values, two home paths in one substitution, and a backquote
# inside a $(...); each grew faster than the line in an earlier round. One that names the QA folder among them is refused.
test_a_line_of_many_substitutions_is_judged_well_inside_the_guards_time_limit() {
  local h line i n t0 out rc=0 shape
  local -A ms=()
  h="$(_gf_home)" || return 1
  for shape in tmp home ws two bq; do
    for n in 10 30; do
      line=""
      for i in $(seq 1 "$n"); do
        case "$shape" in
          tmp) line+="x$i=\$(cat /tmp/in$i); echo \$x$i > /tmp/f$i; " ;;
          home) line+="x$i=\$(cat ~/in$i); echo \$x$i > /tmp/f$i; " ;;
          ws) line+="x$i=\$(git -C ~/ws/alpha/repos/c$i rev-parse HEAD); echo \$x$i > /tmp/f$i; " ;;
          two) line+="x$i=\$(cat ~/in$i ~/.cache/o$i); echo \$x$i > /tmp/f$i; " ;;
          bq) line+="x$i=\$(cat \`echo ~/in$i\`); echo \$x$i > /tmp/f$i; " ;;
        esac
      done
      t0="$(date +%s%N)"
      out="$(_gf_classify "$h" "$line")"
      ms[$n]=$(( ($(date +%s%N) - t0) / 1000000 ))
      [ "$out" = allow ] || { echo "$shape x$n: refused: $out"; rc=1; }
    done
    echo "note: $shape substitutions: 10 in ${ms[10]} ms, 30 in ${ms[30]} ms"
    # Linear: three times the substitutions take about three times as long (quadratic was eight or nine times). The ratio
    # holds on a loaded box, where a fixed time would not; the cap is under the guard's own 10 s limit.
    [ "${ms[30]}" -lt $(( ms[10] * 9 / 2 )) ] || { echo "$shape: 30 took ${ms[30]} ms, 10 took ${ms[10]} ms - it grows faster than the line"; rc=1; }
    [ "${ms[30]}" -lt 8000 ] || { echo "$shape: 30 took ${ms[30]} ms (the guard's limit is 10 s)"; rc=1; }
    out="$(_gf_classify "$h" "${line}d=\$(printf %s ~/.local/state/cel); echo x > \"\$d/qa-record/w\"")"
    case "$out" in *"the QA recording"*) ;; *) echo "$shape: the QA folder among them was not refused: $out"; rc=1 ;; esac
  done
  rm -rf "$h"; return "$rc"
}

# A paren inside quotes, or inside a backquote, is not a paren of the substitution around it. Each line sets the QA status
# folder's path through a substitution that follows such a paren, so the folder reaches the write through that substitution's
# value: refused by the QA rule. The first three lines of this list were allowed by a guard that counted every paren. The
# last three add a \` outside any backquote, a plain backquote character in bash: it must not send the line back to the
# paren-counting reading.
test_a_paren_inside_quotes_or_a_backquote_does_not_hide_the_qa_folder() {
  local h c out rc=0
  h="$(_gf_home)" || return 1
  for c in \
    'a=$(echo `echo "("` ~/x); d=$(printf %s ~/.local/state/cel); echo x > "$d/qa-record/w"' \
    'a=$(echo `echo "("` ~/x); d=`printf %s ~/.local/state/cel`; echo x > "$d/qa-record/w"' \
    'a=$(echo "(" ~/x); d=$(printf %s ~/.local/state/cel); echo x > "$d/qa-record/w"' \
    'a=$(echo ")" ~/x); d=$(printf %s ~/.local/state/cel); echo x > "$d/qa-record/w"' \
    'a=$(echo "(" ~/x); d=$(printf %s ~/.local/state/cel); echo x > "$d/qa-record/w"; echo \`' \
    'a=$(echo "$(echo "(")" ~/x); d=$(printf %s ~/.local/state/cel); echo x > "$d/qa-record/w"; echo \`' \
    'a="$(echo "(")\`"; d=$(printf %s ~/.local/state/cel); echo x > "$d/qa-record/w"'; do
    out="$(_gf_classify "$h" "$c")"
    case "$out" in *"the QA recording"*) ;; *) echo "not refused by the QA rule: $c: $out"; rc=1 ;; esac
  done
  rm -rf "$h"; return "$rc"
}
# A # after a subshell's ) is a comment, as bash reads it: the apostrophe in it opens no quote, so a QA write on the next line, through
# a substitution, is read and refused.
test_a_hash_after_a_subshell_does_not_hide_the_qa_write_on_the_next_line() {
  local h nl c out rc=0
  h="$(_gf_home)" || return 1
  nl=$'\n'
  c="(true)# it's${nl}d=\$(printf %s ~/.local/state/cel); echo x > \"\$d/qa-record/w\""
  out="$(_gf_classify "$h" "$c")"
  case "$out" in *"the QA recording"*) ;; *) echo "not refused by the QA rule: $out"; rc=1 ;; esac
  rm -rf "$h"; return "$rc"
}
# The same shapes aimed at the sandbox keys folder: refused by the sandbox rule.
test_a_paren_inside_quotes_or_a_backquote_does_not_hide_the_sandbox_keys() {
  local h c out rc=0
  h="$(_gf_home)" || return 1
  for c in \
    'a=$(echo `echo "("` ~/x); d=$(printf %s ~/.local/share/cel); echo x > "$d/sandbox/keys/x"' \
    'a=$(echo "(" ~/x); d=$(printf %s ~/.local/share/cel); echo x > "$d/sandbox/keys/x"' \
    'a=$(echo ")" ~/x); d=`printf %s ~/.local/share/cel`; echo x > "$d/sandbox/keys/x"'; do
    out="$(_gf_classify "$h" "$c")"
    case "$out" in *"sandbox receipts"*) ;; *) echo "not refused by the sandbox rule: $c: $out"; rc=1 ;; esac
  done
  rm -rf "$h"; return "$rc"
}
# A heredoc body holding a backquote with an escaped backquote inside it (a substitution nested in a substitution, which
# bash runs in an unquoted heredoc): the QA status folder and the sandbox keys named in the inner one are refused, as the
# plain scan refused them before the quote-aware scan.
test_an_escaped_backquote_inside_a_heredoc_backquote_does_not_hide_a_folder() {
  local h c out rc=0 bq='`' want
  h="$(_gf_home)" || return 1
  for c in \
    "cat > /tmp/n <<E"$'\n'"it is ${bq}d=\\${bq}printf %s ~/.local/state/cel\\${bq}; echo x > \"\$d/qa-record/w\"${bq}"$'\n'"E" \
    "cat > /tmp/n <<E"$'\n'"it is ${bq}d=\\${bq}printf %s ~/.local/share/cel\\${bq}; echo x > \"\$d/sandbox/keys/x\"${bq}"$'\n'"E"; do
    out="$(_gf_classify "$h" "$c")"
    case "$c" in *qa-record*) want="the QA recording" ;; *) want="sandbox receipts" ;; esac
    case "$out" in *"$want"*) ;; *) echo "not refused ($want): $c: $out"; rc=1 ;; esac
  done
  rm -rf "$h"; return "$rc"
}
# Ordinary commands with quoted parens stay allowed, and so does a $((...)) line. A $((...)) line that writes the QA folder is
# still refused by the QA rule, and a single-quoted $(...) is text, not a substitution.
test_ordinary_commands_with_quoted_parens_and_arithmetic_stay_allowed() {
  local h c out rc=0
  h="$(_gf_home)" || return 1
  while IFS= read -r c; do
    out="$(_gf_classify "$h" "$c")"
    [ "$out" = allow ] || { echo "refused: $c: $out"; rc=1; }
  done <<'LINES'
echo "(a)"
grep -E '\(x\)' f
printf ')'
x=$(echo "a)b")
echo $((1+2))
x=$((1+2)); echo "$x"
echo '$(printf %s ~/.local/state/cel)' > /tmp/out
LINES
  out="$(_gf_classify "$h" 'x=$((1+2)); d=$(printf %s ~/.local/state/cel); echo $x > "$d/qa-record/w"')"
  case "$out" in *"the QA recording"*) ;; *) echo "arithmetic line not refused by the QA rule: $out"; rc=1 ;; esac
  rm -rf "$h"; return "$rc"
}
